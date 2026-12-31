import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'error.dart';
import 'json.dart';
import 'live.dart';
import 'models.dart';
import 'offline.dart';
import 'session_store.dart';

/// Talks to one Baclet project and keeps its session fresh.
class BacletClient {
  BacletClient({
    required String apiUrl,
    required this.publishableKey,
    this.storageBucket,
    SessionStore? store,
    http.Client? httpClient,
    bool offline = false,
  })  : apiUrl = _normalize(apiUrl),
        projectId = _projectId(publishableKey),
        store = store ?? MemorySessionStore(),
        http_ = httpClient ?? http.Client() {
    if (offline) this.offline = Offline(this);
  }

  final String apiUrl;
  final String publishableKey;
  final String projectId;
  final String? storageBucket;
  final SessionStore store;

  /// The HTTP client used for every request.
  final http.Client http_;

  /// Keeps rows and changes on the device. Null unless the app asked for it.
  Offline? offline;

  final List<Live> _live = [];

  final StreamController<BacletSession?> _changes = StreamController.broadcast();
  BacletSession? _session;
  Future<BacletSession>? _refreshing;

  static const _timeout = Duration(seconds: 30);

  String get _sessionKey => 'baclet:$projectId:session';

  /// The session as last known, without checking the server.
  BacletSession? get currentSession => _session;

  Stream<BacletSession?> get sessionChanges => _changes.stream;

  static String _projectId(String key) {
    final match = RegExp(r'^pb_([0-9a-fA-F-]{36})_').firstMatch(key);
    if (match == null) {
      throw const BacletException('Use the publishable key (pb_...) from the Baclet dashboard. Never ship a secret key in an app.');
    }
    return match.group(1)!;
  }

  static String _normalize(String url) {
    var value = url.trim();
    if (value.isEmpty) throw const BacletException('An API URL is required.');
    if (!value.contains('://')) value = 'https://$value';
    value = value.replaceAll(RegExp(r'/+$'), '');
    return value.endsWith('/v1') ? value.substring(0, value.length - 3) : value;
  }

  /// A small value that Baclet's packages keep on this device, such as the push token.
  Future<String?> saved(String name) => store.read('baclet:$projectId:$name');

  Future<void> save(String name, String? value) {
    final key = 'baclet:$projectId:$name';
    return value == null ? store.delete(key) : store.write(key, value);
  }

  /// Loads the session saved by an earlier launch.
  Future<void> restore() async {
    final saved = await store.read(_sessionKey);
    if (saved == null) return;
    try {
      _session = BacletSession.fromJson(jsonDecode(saved) as Map<String, dynamic>);
    } catch (_) {
      await store.delete(_sessionKey);
    }
  }

  Future<BacletSession> saveSession(Map<String, dynamic> json) async {
    final session = BacletSession.fromJson(json);
    _session = session;
    await store.write(_sessionKey, jsonEncode(session.toJson()));
    _changes.add(session);
    return session;
  }

  /// Puts newer details of the signed-in user into the session.
  Future<BacletUser?> saveUser(Map<String, dynamic> user) async {
    final session = _session;
    if (session == null) return null;
    return (await saveSession({...session.toJson(), 'user': user})).user;
  }

  Future<void> clearSession() async {
    final hadSession = _session != null;
    _session = null;
    await store.delete(_sessionKey);
    if (hadSession) _changes.add(null);
  }

  /// The session with a working access token, or null when signed out.
  /// Stays signed in while offline.
  Future<BacletSession?> getSession() async {
    final session = _session;
    if (session == null || !session.isStale) return session;
    try {
      return await refresh();
    } on BacletException catch (error) {
      if (!error.isRejected) return session;
      return null;
    }
  }

  /// Renews the session once, however many callers ask at the same time.
  Future<BacletSession> refresh() {
    return _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  }

  Future<BacletSession> _refresh() async {
    final session = _session;
    if (session == null) throw const BacletException('Nobody is signed in.', status: 401);
    try {
      final json = await send('POST', '/v1/auth/$projectId/refresh', body: {'refresh_token': session.refreshToken});
      return await saveSession(json as Map<String, dynamic>);
    } on BacletException catch (error) {
      if (error.isRejected) await clearSession();
      rethrow;
    }
  }

  Uri uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse('$apiUrl$path');
    return query == null || query.isEmpty ? base : base.replace(queryParameters: query);
  }

  Map<String, String> headers({String? accessToken, bool json = false}) => {
        'Accept': 'application/json',
        'X-Baclet-Publishable-Key': publishableKey,
        if (json) 'Content-Type': 'application/json',
        if (accessToken != null) 'Authorization': 'Bearer $accessToken',
      };

  /// Sends one request without a session, unless [accessToken] is given.
  Future<dynamic> send(String method, String path, {Object? body, Map<String, String>? query, String? accessToken}) async {
    final request = http.Request(method, uri(path, query))
      ..headers.addAll(headers(accessToken: accessToken, json: body != null));
    if (body != null) request.body = encodeJson(body);
    final http.Response response;
    try {
      response = await http.Response.fromStream(await http_.send(request).timeout(_timeout)).timeout(_timeout);
    } on TimeoutException {
      throw const BacletException('The server took too long to answer.');
    } on Exception catch (error) {
      // SocketException on phones and ClientException elsewhere: there was no answer.
      throw BacletException('Could not reach the server: $error');
    }
    return decode(response);
  }

  /// Sends a request as the signed-in user, renewing the session when needed.
  Future<dynamic> sendAsUser(String method, String path, {Object? body, Map<String, String>? query}) async {
    final session = await getSession();
    try {
      return await send(method, path, body: body, query: query, accessToken: session?.accessToken);
    } on BacletException catch (error) {
      if (error.status != 401 || session == null) rethrow;
      final current = _session;
      final fresh = current != null && current.accessToken != session.accessToken ? current : await refresh();
      return send(method, path, body: body, query: query, accessToken: fresh.accessToken);
    }
  }

  /// Follows something through the app's shared connection, until the returned function is called.
  void Function() follow(Json what, LiveFollower follower) {
    final name = jsonEncode(what);
    for (final live in _live) {
      if (live.hasRoomFor(name)) return live.follow(what, follower);
    }
    _live.add(Live(this));
    return _live.last.follow(what, follower);
  }

  static dynamic decode(http.Response response) {
    dynamic json;
    try {
      json = response.body.isEmpty ? null : jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      json = null;
    }
    if (response.statusCode >= 200 && response.statusCode < 300) return json;
    final detail = json is Map ? (json['detail'] ?? json['message'] ?? json['title']) : null;
    throw BacletException(
      detail is String ? detail : 'The request failed with status ${response.statusCode}.',
      status: response.statusCode,
    );
  }

  void close() {
    offline?.close();
    for (final live in _live) {
      live.close();
    }
    _changes.close();
    http_.close();
  }
}

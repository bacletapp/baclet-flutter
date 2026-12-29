import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'client.dart';
import 'error.dart';

typedef Json = Map<String, dynamic>;

/// The most rows the API returns in one request.
const _pageSize = 1000;

class BacletDatabase {
  BacletDatabase(this._client);

  final BacletClient _client;

  /// A table, such as `products`.
  BacletTable table(String name) => BacletTable._(_client, name, const {});
}

/// A table, optionally narrowed by [orderBy], [where] and [limit].
class BacletTable {
  const BacletTable._(this._client, this.name, this._query);

  final BacletClient _client;
  final String name;
  final Map<String, String> _query;

  String get _rows => '/v1/projects/${_client.projectId}/database/rows';

  BacletTable _with(Map<String, String> more) => BacletTable._(_client, name, {..._query, ...more});

  /// Sorts by a field. Set [descending] for the largest or newest rows first.
  BacletTable orderBy(String field, {bool descending = false}) =>
      _with({'orderBy': field, if (descending) 'desc': 'true'});

  /// Rows where [field] has this value.
  BacletTable where(String field, {required Object isEqualTo}) => _with({'orderBy': field, 'equalTo': '$isEqualTo'});

  BacletTable limit(int count) => _with({'limit': '$count'});

  /// One row by its key.
  BacletRow row(String key) => BacletRow._(_client, name, key);

  /// Every matching row. Each one has its key under `key`.
  Future<List<Json>> get() async {
    final rows = <Json>[];
    while (true) {
      final json = await _client.sendAsUser('GET', _rows, query: {
        'path': name,
        ..._query,
        if (!_query.containsKey('limit')) ...{'limit': '$_pageSize', 'offset': '${rows.length}'},
      }) as Json;
      final page = (json['records'] as List).cast<Json>();
      rows.addAll(page);
      if (_query.containsKey('limit') || page.length < _pageSize) return rows;
    }
  }

  /// Adds a row and returns its key.
  Future<String> add(Json value) async {
    final key = _uuid();
    await row(key)._insert(value);
    return key;
  }

  /// The rows now, then again after every change.
  Stream<List<Json>> snapshots() => _watch(_client, name, _query, (rows) async {
        // The stream carries one page. A bigger table is read in full instead.
        return !_query.containsKey('limit') && rows.length >= _pageSize ? get() : rows;
      }, get);

  static String _uuid() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }
}

class BacletRow {
  const BacletRow._(this._client, this.table, this.key);

  final BacletClient _client;
  final String table;
  final String key;

  String get _rows => '/v1/projects/${_client.projectId}/database/rows';
  String get _path => '$_rows/${Uri.encodeComponent(key)}';

  /// The row, or null when it does not exist or belongs to someone else.
  Future<Json?> get() async {
    try {
      final json = await _client.sendAsUser('GET', _path, query: {'path': table}) as Json;
      return json['record'] as Json;
    } on BacletException catch (error) {
      if (error.status == 404) return null;
      rethrow;
    }
  }

  /// Creates the row, or changes the given fields when it exists.
  Future<void> set(Json value) async {
    try {
      await update(value);
    } on BacletException catch (error) {
      if (error.status != 404) rethrow;
      await _insert(value);
    }
  }

  Future<void> _insert(Json value) =>
      _client.sendAsUser('POST', _rows, body: {'path': table, 'key': key, 'value': value});

  /// Changes the given fields of an existing row.
  Future<void> update(Json value) => _client.sendAsUser('PATCH', _path, body: {'path': table, 'value': value});

  Future<void> delete() => _client.sendAsUser('DELETE', _path, body: {'path': table});

  /// The row now, then again after every change. Null means it does not exist.
  Stream<Json?> snapshots() => _watch<Json?>(_client, '$table/$key', const {}, (rows) => rows.isEmpty ? null : rows.first, get);
}

/// Streams a table, and polls only while the stream is down.
Stream<T> _watch<T>(
  BacletClient client,
  String path,
  Map<String, String> query,
  FutureOr<T> Function(List<Json> rows) parse,
  Future<T> Function() fetch,
) {
  late final StreamController<T> controller;
  StreamSubscription<String>? lines;
  Timer? retry;
  Timer? poll;
  var closed = false;
  var wait = const Duration(seconds: 1);
  String? last;

  void deliver(T value) {
    final encoded = jsonEncode(value);
    if (closed || encoded == last) return;
    last = encoded;
    controller.add(value);
  }

  Future<void> refetch() async {
    try {
      deliver(await fetch());
    } catch (error, stack) {
      if (!closed) controller.addError(error, stack);
    }
  }

  late final Future<void> Function() connect;

  void disconnected() {
    lines?.cancel();
    lines = null;
    if (closed || (retry?.isActive ?? false)) return;
    if (wait > const Duration(seconds: 1) && poll == null) {
      unawaited(refetch());
      poll = Timer.periodic(const Duration(milliseconds: 2500), (_) => unawaited(refetch()));
    }
    retry = Timer(wait, () => unawaited(connect()));
    wait = Duration(seconds: min(wait.inSeconds * 2, 30));
  }

  connect = () async {
    try {
      final session = await client.getSession();
      if (closed) return;
      final request = http.Request(
        'GET',
        client.uri('/v1/projects/${client.projectId}/database/events', {'path': path, ...query}),
      )..headers.addAll({...client.headers(accessToken: session?.accessToken), 'Accept': 'text/event-stream'});
      final response = await client.http_.send(request).timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        BacletClient.decode(await http.Response.fromStream(response));
        throw BacletException('The change stream returned ${response.statusCode}.');
      }
      if (closed) {
        unawaited(response.stream.listen(null).cancel());
        return;
      }
      lines = response.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
        (line) async {
          if (!line.startsWith('data: ')) return;
          wait = const Duration(seconds: 1);
          poll?.cancel();
          poll = null;
          try {
            deliver(await parse((jsonDecode(line.substring(6)) as List).cast<Json>()));
          } catch (error, stack) {
            if (!closed) controller.addError(error, stack);
          }
        },
        onError: (_) => disconnected(),
        onDone: disconnected,
        cancelOnError: true,
      );
    } on BacletException catch (error, stack) {
      // A refused table stays refused, so tell the app instead of retrying in silence.
      if (error.isRejected && !closed) controller.addError(error, stack);
      disconnected();
    } catch (_) {
      disconnected();
    }
  };

  controller = StreamController<T>(
    onListen: () => unawaited(connect()),
    onCancel: () async {
      closed = true;
      retry?.cancel();
      poll?.cancel();
      await lines?.cancel();
    },
  );
  return controller.stream;
}

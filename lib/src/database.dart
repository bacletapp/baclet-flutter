import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'client.dart';
import 'error.dart';
import 'json.dart';
import 'offline.dart';

export 'json.dart' show Json;
export 'offline.dart' show RejectedWrite, WriteType;

/// The most rows the API returns in one request.
const _pageSize = 1000;

class BacletDatabase {
  BacletDatabase(this._client);

  final BacletClient _client;

  /// A table, such as `products`.
  BacletTable table(String name) => BacletTable._(_client, name, const {});

  Offline get _offline {
    final offline = _client.offline;
    if (offline == null) throw const BacletException('Pass offline: true to Baclet.initialize() first.');
    return offline;
  }

  /// How many of the signed-in person's changes still wait for a connection. Ask before signing out.
  int get pendingWrites => _client.offline?.waiting(_client.offline?.user ?? '').length ?? 0;

  /// Changes made offline that the server refused later, for example because the person lost access
  /// meanwhile. They are no longer shown, but kept until you call `retry()` or `discard()`.
  /// Refusals from before you listen come first.
  Stream<RejectedWrite> rejectedWrites() => _offline.rejected();

  /// Sends the changes that wait for a connection now. This also happens by itself.
  Future<void> sendPendingWrites() => _offline.flush();

  /// Forgets the rows and changes that are kept on this device, also the ones that were not sent.
  Future<void> clearOfflineData() => _offline.clear();
}

/// The server's time, as the value of a field: `{'paidAt': serverTimestamp}`.
const serverTimestamp = {'.sv': 'timestamp'};

/// What a live list or row holds at one moment.
class BacletSnapshot<T> {
  const BacletSnapshot(this.value, {this.fromCache = false, this.hasPendingWrites = false});

  final T value;

  /// True while it shows what was saved on the device, before the server answered.
  final bool fromCache;

  /// True while it includes changes that the server has not confirmed yet.
  final bool hasPendingWrites;
}

/// A table, optionally narrowed by [orderBy], [where] and [limit].
class BacletTable {
  const BacletTable._(this._client, this.name, this._query);

  final BacletClient _client;
  final String name;
  final Map<String, String> _query;

  String get _rows => '/v1/projects/${_client.projectId}/database/rows';

  BacletTable _with(Map<String, String> more) => BacletTable._(_client, name, {..._query, ...more});

  BacletTable _filter(List<List<Object?>> conditions) {
    final before = _query['where'];
    return _with({
      'where': jsonEncode([if (before != null) ...jsonDecode(before) as List, ...conditions]),
    });
  }

  /// Sorts by a field. Set [descending] for the largest or newest rows first.
  BacletTable orderBy(String field, {bool descending = false}) =>
      _with({'orderBy': field, 'desc': '$descending'});

  /// Keeps rows whose [field] matches every given comparison. Call it again for another field.
  /// Combine it with [orderBy] to sort by any field.
  BacletTable where(
    String field, {
    Object? isEqualTo,
    Object? isNotEqualTo,
    Object? isGreaterThan,
    Object? isGreaterThanOrEqualTo,
    Object? isLessThan,
    Object? isLessThanOrEqualTo,
    List<Object>? whereIn,
    bool? isNull,
  }) {
    final conditions = <List<Object?>>[
      if (isEqualTo != null) [field, '==', _plain(isEqualTo)],
      if (isNotEqualTo != null) [field, '!=', _plain(isNotEqualTo)],
      if (isGreaterThan != null) [field, '>', _plain(isGreaterThan)],
      if (isGreaterThanOrEqualTo != null) [field, '>=', _plain(isGreaterThanOrEqualTo)],
      if (isLessThan != null) [field, '<', _plain(isLessThan)],
      if (isLessThanOrEqualTo != null) [field, '<=', _plain(isLessThanOrEqualTo)],
      if (whereIn != null) [field, 'in', whereIn.map(_plain).toList()],
      if (isNull != null) [field, isNull ? '==' : '!=', null],
    ];
    // A missing value must not silently widen the query.
    if (conditions.isEmpty) throw ArgumentError('where("$field") needs a value to compare with.');
    return _filter(conditions);
  }

  static Object _plain(Object value) => value is DateTime ? value.toUtc().toIso8601String() : value;

  /// Continues after this value of the field in [orderBy], for the next page.
  BacletTable startAfter(Object value) {
    if (!_query.containsKey('orderBy')) throw ArgumentError('startAfter() needs orderBy() first.');
    return _with({'cursor': '${_plain(value)}'});
  }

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
  Future<String> add(Json value) => row(newKey())._insert(value);

  /// The rows now, then again after every change.
  Stream<List<Json>> snapshots() => detailedSnapshots().map((snapshot) => snapshot.value);

  /// Like [snapshots], and says whether the rows are saved ones and whether changes still wait.
  Stream<BacletSnapshot<List<Json>>> detailedSnapshots() {
    final live = _watch<List<Json>>(_client, name, _query, (rows) async {
      // The stream carries one page. A bigger table is read in full instead.
      return !_query.containsKey('limit') && rows.length >= _pageSize ? get() : rows;
    }, get);
    return _withOffline(_client, name, null, _query, live);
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
    final offline = _client.offline;
    if (offline != null) {
      await offline.write(WriteType.set, table, key, value);
      return;
    }
    try {
      await update(value);
    } on BacletException catch (error) {
      if (error.status != 404) rethrow;
      await _insert(value);
    }
  }

  Future<String> _insert(Json value) async {
    final offline = _client.offline;
    if (offline != null) return offline.write(WriteType.add, table, key, value);
    final made = await _client.sendAsUser('POST', _rows, body: {'path': table, 'key': key, 'value': value});
    // A table that counts its keys up chooses the key itself.
    return (made is Map ? made['key'] as String? : null) ?? key;
  }

  /// Changes the given fields of an existing row.
  Future<void> update(Json value) async {
    final offline = _client.offline;
    if (offline != null) {
      await offline.write(WriteType.update, table, key, value);
      return;
    }
    await _client.sendAsUser('PATCH', _path, body: {'path': table, 'value': value});
  }

  /// Reads the row, lets [change] decide its new fields, and saves them only if nobody else changed
  /// the row meanwhile. Otherwise it starts again, so keep [change] free of other effects. The row is
  /// null when there is none yet. It needs a connection. Returns the row's key.
  ///
  /// ```dart
  /// await products.row(id).transaction((row) => {'stock': (row?['stock'] as int? ?? 0) - 1});
  /// ```
  Future<String> transaction(FutureOr<Json> Function(Json? row) change) async {
    for (var attempt = 0; attempt < 5; attempt++) {
      final row = await get();
      final value = await change(row == null ? null : Map.of(row));
      try {
        final saved = row == null
            ? await _client.sendAsUser('POST', _rows, body: {'path': table, 'key': key, 'value': value})
            : await _client.sendAsUser('POST', '/v1/projects/${_client.projectId}/database/transactions',
                body: {'path': table, 'key': key, 'value': value, 'ifVersion': row['_version']});
        return (saved is Map ? saved['key'] as String? : null) ?? key;
      } on BacletException catch (error) {
        if (error.status != 409) rethrow;
      }
    }
    throw const BacletException('The row changed too often at the same time. Try again.', status: 409);
  }

  /// Records that the signed-in user has seen this row, such as a chat, up to now. The time appears
  /// in the row's `readBy` for every participant. Needs a table with the participants rule.
  Future<void> markRead() => _client.sendAsUser('POST', '$_path/read', body: {'path': table});

  /// Shows who else is online and typing in this row, such as a chat. People count as online while
  /// their app follows any row or table.
  BacletPresence presence() => BacletPresence._(_client, '$table/$key');

  Future<void> delete() async {
    final offline = _client.offline;
    if (offline != null) {
      await offline.write(WriteType.delete, table, key);
      return;
    }
    await _client.sendAsUser('DELETE', _path, body: {'path': table});
  }

  /// The row now, then again after every change. Null means it does not exist.
  Stream<Json?> snapshots() => detailedSnapshots().map((snapshot) => snapshot.value);

  /// Like [snapshots], and says whether the row is a saved one and whether changes still wait.
  Stream<BacletSnapshot<Json?>> detailedSnapshots() {
    final live = _watch<List<Json>>(_client, '$table/$key', const {}, (rows) => rows, () async {
      final row = await get();
      return [if (row != null) row];
    });
    return _withOffline(_client, table, key, const {}, live).map((snapshot) => BacletSnapshot(
          snapshot.value.isEmpty ? null : snapshot.value.first,
          fromCache: snapshot.fromCache,
          hasPendingWrites: snapshot.hasPendingWrites,
        ));
  }
}

/// Somebody else in a row that several people share.
class BacletPerson {
  const BacletPerson({required this.userId, required this.online, required this.typing});

  factory BacletPerson._fromJson(Json json) => BacletPerson(
        userId: json['userId'] as String,
        online: json['online'] as bool,
        typing: json['typing'] as bool,
      );

  final String userId;
  final bool online;
  final bool typing;

  Json toJson() => {'userId': userId, 'online': online, 'typing': typing};
}

/// Who is online and typing in one row. Create it once, for example in `initState`.
class BacletPresence {
  BacletPresence._(this._client, this._path);

  final BacletClient _client;
  final String _path;
  Timer? _idle;
  DateTime? _sentAt;

  String get _endpoint => '/v1/projects/${_client.projectId}/presence';

  /// Everybody else, now and after every change. Listen to it to be able to use [setTyping].
  late final Stream<List<BacletPerson>> people = _watch<List<BacletPerson>>(
    _client,
    _path,
    const {},
    _parse,
    () async {
      final json = await _client.sendAsUser('GET', _endpoint, query: {'path': _path}) as Json;
      return _parse((json['people'] as List).cast<Json>());
    },
    endpoint: 'presence/events',
  );

  static List<BacletPerson> _parse(List<Json> people) => people.map(BacletPerson._fromJson).toList();

  /// Call it on every keystroke. It tells the others at most every few seconds, and typing ends
  /// by itself when the calls stop.
  void setTyping(bool typing) {
    _idle?.cancel();
    if (!typing) {
      if (_sentAt != null) _send(false);
      return;
    }
    _idle = Timer(const Duration(seconds: 4), () => setTyping(false));
    final sentAt = _sentAt;
    if (sentAt == null || DateTime.now().difference(sentAt) >= const Duration(seconds: 3)) _send(true);
  }

  void _send(bool typing) {
    _sentAt = typing ? DateTime.now() : null;
    // Typing is only a hint. Failing to send it must never disturb the app.
    unawaited(_client
        .sendAsUser('POST', _endpoint, body: {'path': _path, 'typing': typing})
        .then<void>((_) {}, onError: (Object _) {}));
  }
}

/// Shows saved rows first, and changes that wait for a connection, when the app keeps them.
Stream<BacletSnapshot<List<Json>>> _withOffline(
  BacletClient client,
  String table,
  String? rowKey,
  Map<String, String> query,
  Stream<List<Json>> live,
) {
  final offline = client.offline;
  if (offline == null) return live.map(BacletSnapshot.new);
  late final StreamController<BacletSnapshot<List<Json>>> controller;
  StreamSubscription<List<Json>>? rows;
  OfflineView? view;
  var fresh = false;
  var closed = false;

  Future<void> start() async {
    await offline.load();
    if (closed) return;
    late final OfflineView mine;
    void show() {
      final (value, waiting) = offline.shown(mine);
      controller.add(BacletSnapshot(value, fromCache: !fresh, hasPendingWrites: waiting));
    }

    view = mine = OfflineView(user: offline.user ?? '', table: table, rowKey: rowKey, query: query, show: show);
    offline.watch(mine);
    if (mine.rows != null) show();
    rows = live.listen(
      (value) {
        // Somebody else signed in, so these rows must not reach the last person's saved ones.
        if ((offline.user ?? '') != mine.user) return controller.add(BacletSnapshot(value));
        fresh = true;
        offline.received(mine, value);
        show();
      },
      onError: (Object error, StackTrace stack) {
        // Without a connection the saved rows are the answer.
        if (error is BacletException && error.status == 0 && mine.rows != null) return;
        controller.addError(error, stack);
      },
    );
  }

  controller = StreamController(
    onListen: () => unawaited(start()),
    onCancel: () async {
      closed = true;
      final mine = view;
      if (mine != null) offline.unwatch(mine);
      await rows?.cancel();
    },
  );
  return controller.stream;
}

/// Puts changed rows at their new positions. The others keep their order.
List<Json> _applyChanges(List<Json> rows, Json changes) {
  final changed = (changes['set'] as List).cast<Json>();
  final positions = (changes['at'] as List).cast<int>();
  final gone = {...(changes['remove'] as List).cast<String>(), ...changed.map((row) => row['key'] as String)};
  final next = rows.where((row) => !gone.contains(row['key'])).toList();
  for (var i = 0; i < changed.length; i++) {
    next.insert(positions[i], changed[i]);
  }
  return next;
}

/// Streams a table, and polls only while the stream is down.
Stream<T> _watch<T>(
  BacletClient client,
  String path,
  Map<String, String> query,
  FutureOr<T> Function(List<Json> rows) parse,
  Future<T> Function() fetch, {
  String endpoint = 'database/events',
}) {
  late final StreamController<T> controller;
  StreamSubscription<String>? lines;
  Timer? retry;
  Timer? poll;
  var closed = false;
  var wait = const Duration(seconds: 1);
  String? last;
  // The rows as last streamed. A message with only the changed rows builds on them.
  var rows = <Json>[];
  var event = '';
  // One message at a time and in order, for the same reason.
  var queue = Future<void>.value();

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
        client.uri('/v1/projects/${client.projectId}/$endpoint', {'path': path, 'changes': '1', ...query}),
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
        (line) {
          if (line.startsWith('event: ')) event = line.substring(7);
          if (!line.startsWith('data: ')) return;
          wait = const Duration(seconds: 1);
          poll?.cancel();
          poll = null;
          final onlyChanges = event == 'changes';
          queue = queue.then((_) async {
            try {
              final message = jsonDecode(line.substring(6));
              rows = onlyChanges ? _applyChanges(rows, message as Json) : (message as List).cast<Json>();
              // A copy, because apps may sort or change the list they get.
              deliver(await parse(List.of(rows)));
            } catch (error, stack) {
              if (!closed) controller.addError(error, stack);
            }
          });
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

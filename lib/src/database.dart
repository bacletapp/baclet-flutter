import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'error.dart';
import 'json.dart';
import 'live.dart';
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

  /// Collects changes that happen together, or not at all. Give your own [requestId], such as the ID of
  /// the tap or the payment, and the same request happens once for 30 days, also after the app was
  /// closed in between.
  ///
  /// ```dart
  /// final batch = db.batch(requestId: 'order-$orderId');
  /// batch.update(stock.row(id), {'left': increment(-1, min: 0)});
  /// batch.add(db.table('orders'), {'product': id});
  /// await batch.commit();
  /// ```
  BacletBatch batch({String? requestId}) => BacletBatch._(_client, requestId ?? newKey());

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

/// Adds to a number that is in the database, so that two people who do it at once both count. Takes
/// away with a negative number. With [min], nothing happens if the result would be lower, and the
/// error has status 412. Use text, such as `'0.1'`, for amounts that a double cannot hold exactly.
///
/// ```dart
/// await db.table('posts').row(id).update({'likes': increment(1)});
/// ```
Json increment(Object by, {Object? min}) => {
      '.sv': {'increment': by, if (min != null) 'min': min},
    };

bool _hasIncrement(Json value) => value.values.any((field) => field is Map && field['.sv'] is Map);

/// What a batch did.
class BacletBatchResult {
  const BacletBatchResult(this.keys, {required this.repeated});

  /// The row of each change, in the order you made them.
  final List<String> keys;

  /// The same request was done before, so nothing happened now. [keys] are the rows from then.
  final bool repeated;
}

/// Up to 100 changes that happen together, or not at all. Make one with [BacletDatabase.batch].
class BacletBatch {
  BacletBatch._(this._client, this._requestId);

  final BacletClient _client;
  final String _requestId;
  final _writes = <Json>[];

  /// Adds a row and returns its key, so that other rows of the batch can point at it.
  String add(BacletTable table, Json value, {String? key}) {
    final chosen = key ?? newKey();
    _writes.add({'op': 'add', 'path': table.name, 'key': chosen, 'value': value});
    return chosen;
  }

  /// Changes the given fields of an existing row.
  void update(BacletRow row, Json value, {String? ifVersion}) =>
      _writes.add({'op': 'update', 'path': row.table, 'key': row.key, 'value': value, if (ifVersion != null) 'ifVersion': ifVersion});

  void delete(BacletRow row) => _writes.add({'op': 'remove', 'path': row.table, 'key': row.key});

  /// Sends the changes. It needs a connection and never waits offline. Calling it again after an error
  /// is safe: the changes never happen twice.
  Future<BacletBatchResult> commit() async {
    if (_writes.isEmpty) return const BacletBatchResult([], repeated: false);
    const waits = [400, 1200, 3000];
    for (var attempt = 0;; attempt++) {
      try {
        final done = await _client.sendAsUser('POST', '/v1/projects/${_client.projectId}/database/batch',
            body: {'requestId': _requestId, 'writes': _writes}) as Json;
        return BacletBatchResult([for (final key in done['keys'] as List) '$key'], repeated: done['repeated'] == true);
      } on BacletException catch (error) {
        // No answer does not mean that nothing happened. The request ID makes asking again safe.
        if (!const [0, 502, 503, 504].contains(error.status) || attempt >= waits.length) rethrow;
        await Future<void>.delayed(Duration(milliseconds: waits[attempt]));
      }
    }
  }
}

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
    if (_hasIncrement(value)) throw const BacletException('Use update() with increment(), on a row that exists.', status: 400);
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
    if (_hasIncrement(value)) {
      // Sent twice, it would add twice. A batch has a request ID, so it cannot.
      await (BacletBatch._(_client, newKey())..update(this, value)).commit();
      return;
    }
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
    kind: 'presence',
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

/// Follows a table, a row or a room through the app's shared connection.
Stream<T> _watch<T>(
  BacletClient client,
  String path,
  Map<String, String> query,
  FutureOr<T> Function(List<Json> rows) parse,
  Future<T> Function() fetch, {
  String kind = 'rows',
}) {
  late final StreamController<T> controller;
  void Function()? leave;
  var closed = false;
  String? last;
  String? complaint;
  // One at a time and in order, because reading a big table takes a while.
  var queue = Future<void>.value();

  void fail(Object error, StackTrace stack) {
    // The same trouble again and again is told once.
    if (closed || '$error' == complaint) return;
    complaint = '$error';
    last = null;
    controller.addError(error, stack);
  }

  Future<void> add(FutureOr<T> Function() load) => queue = queue.then((_) async {
        if (closed) return;
        try {
          final value = await load();
          complaint = null;
          final encoded = jsonEncode(value);
          if (closed || encoded == last) return;
          last = encoded;
          controller.add(value);
        } catch (error, stack) {
          fail(error, stack);
        }
      });

  final limit = query['limit'];
  controller = StreamController<T>(
    onListen: () => leave = client.follow({
      'kind': kind,
      'path': path,
      for (final name in const ['where', 'orderBy', 'cursor'])
        if (query[name] != null) name: query[name],
      if (query['desc'] == 'true') 'desc': true,
      if (limit != null) 'limit': int.parse(limit),
    }, LiveFollower(onData: (rows) => unawaited(add(() => parse(rows))), onError: fail, poll: () => add(fetch))),
    onCancel: () {
      closed = true;
      leave?.call();
    },
  );
  return controller.stream;
}

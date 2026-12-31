import 'dart:async';
import 'dart:convert';

import 'client.dart';
import 'error.dart';
import 'json.dart';

enum WriteType { add, set, update, delete }

/// A change to one row, as it waits for a connection.
class PendingWrite {
  PendingWrite({
    required this.id,
    required this.user,
    required this.type,
    required this.table,
    required this.key,
    required this.createdAt,
    this.value,
    this.status,
    this.message,
  });

  factory PendingWrite.fromJson(Json json) => PendingWrite(
        id: json['id'] as String,
        user: json['user'] as String,
        type: WriteType.values.byName(json['type'] as String),
        table: json['table'] as String,
        key: json['key'] as String,
        createdAt: DateTime.fromMillisecondsSinceEpoch(json['at'] as int),
        value: json['value'] as Json?,
        status: json['status'] as int?,
        message: json['message'] as String?,
      );

  final String id;

  /// Whose change it is. Nobody else's account may send it.
  final String user;
  final WriteType type;
  final String table;
  final String key;
  final DateTime createdAt;
  final Json? value;

  /// Set when the server refused it.
  final int? status;
  final String? message;

  bool get rejected => status != null;

  /// Whether it makes the row when there is none.
  bool get creates => type == WriteType.add || type == WriteType.set;

  PendingWrite copy({String? key, Json? value, int? status, String? message, bool again = false}) => PendingWrite(
        id: id,
        user: user,
        type: type,
        table: table,
        key: key ?? this.key,
        createdAt: createdAt,
        value: value ?? this.value,
        status: again ? null : status ?? this.status,
        message: again ? null : message ?? this.message,
      );

  Json toJson() => {
        'id': id,
        'user': user,
        'type': type.name,
        'table': table,
        'key': key,
        'at': createdAt.millisecondsSinceEpoch,
        if (value != null) 'value': value,
        if (status != null) 'status': status,
        if (message != null) 'message': message,
      };
}

/// A change made offline that the server refused later.
class RejectedWrite {
  RejectedWrite._(this._offline, this._write);

  final Offline _offline;
  final PendingWrite _write;

  WriteType get type => _write.type;
  String get table => _write.table;
  String get key => _write.key;

  /// What the app tried to save. Null for a delete.
  Json? get value => _write.value;

  /// Why the server refused it.
  BacletException get error => BacletException(_write.message ?? '', status: _write.status ?? 0);
  DateTime get createdAt => _write.createdAt;

  /// Sends it again. Pass a value to send that instead.
  Future<void> retry([Json? value]) => _offline._retry(_write, value);

  /// Forgets it.
  Future<void> discard() => _offline._discard(_write);
}

/// What a live list or row looks at, so that waiting changes can be shown in it.
class OfflineView {
  OfflineView({required this.user, required this.table, required this.rowKey, required this.query, required this.show});

  final String user;
  final String table;
  final String? rowKey;
  final Map<String, String> query;

  /// Shows it again after the waiting changes became different.
  final void Function() show;

  /// The rows as the server last sent them.
  List<Json>? rows;

  String get id => '$user|$table/${rowKey ?? ''}|${jsonEncode(query)}';
}

/// Keeps rows and changes on the phone, and sends the changes once there is a connection.
class Offline {
  Offline(this._client);

  final BacletClient _client;
  final Set<OfflineView> _views = {};
  final StreamController<RejectedWrite> _rejections = StreamController.broadcast();
  final Map<String, List<Json>> _rows = {};
  List<PendingWrite> _writes = [];
  Future<void>? _loading;
  Future<void> _saving = Future.value();
  Future<void>? _sending;
  bool _askedAgain = false;
  bool _closed = false;
  Timer? _resend;
  Duration _wait = _firstWait;

  static const _firstWait = Duration(seconds: 5);
  static const _lastWait = Duration(seconds: 60);

  /// Refused changes that nobody handles, and old lists, must not fill the phone.
  static const _mostRejected = 100;
  static const _mostLists = 50;

  String get _writesKey => 'baclet:${_client.projectId}:offline:writes';
  String get _rowsKey => 'baclet:${_client.projectId}:offline:rows';

  String? get user => _client.currentSession?.user.id;

  /// Reads what an earlier launch saved.
  Future<void> load() => _loading ??= () async {
        try {
          final writes = jsonDecode(await _client.store.read(_writesKey) ?? '[]') as List;
          _writes = [...writes.cast<Json>().map(PendingWrite.fromJson), ..._writes];
          final rows = jsonDecode(await _client.store.read(_rowsKey) ?? '{}') as Json;
          rows.forEach((id, list) => _rows.putIfAbsent(id, () => (list as List).cast<Json>()));
        } catch (_) {
          // Damaged or from another version. The server still has the rows.
        }
      }();

  Future<void> _save(String key, Object value) {
    final text = jsonEncode(value);
    // In order, so that an old state never lands after a new one.
    return _saving = _saving.then((_) => _client.store.write(key, text)).catchError((Object _) {});
  }

  Future<void> _saveWrites() => _save(_writesKey, [for (final write in _writes) write.toJson()]);

  List<PendingWrite> waiting(String user, [String? table, String? key]) => [
        for (final write in _writes)
          if (!write.rejected && write.user == user && (table == null || write.table == table) && (key == null || write.key == key)) write,
      ];

  // ---- What people see

  void watch(OfflineView view) {
    view.rows = _rows[view.id];
    _views.add(view);
  }

  void unwatch(OfflineView view) => _views.remove(view);

  /// The server sent these rows.
  void received(OfflineView view, List<Json> rows) {
    view.rows = rows;
    _keep(view.id, rows);
    unawaited(_save(_rowsKey, _rows));
    // It just answered, so waiting changes can go out.
    if (waiting(view.user).isNotEmpty) unawaited(flush());
  }

  void _keep(String id, List<Json> rows) {
    _rows
      ..remove(id)
      ..[id] = rows;
    while (_rows.length > _mostLists) {
      _rows.remove(_rows.keys.first);
    }
  }

  /// The rows of a view with the waiting changes in them, and whether there are any.
  (List<Json>, bool) shown(OfflineView view) {
    final writes = waiting(view.user, view.table, view.rowKey);
    final rows = view.rows ?? const [];
    return (writes.isEmpty ? List.of(rows) : _withWrites(view, rows, writes), writes.isNotEmpty);
  }

  List<Json> _withWrites(OfflineView view, List<Json> rows, List<PendingWrite> writes) {
    if (view.rowKey == null) return changeRows(rows, writes, view.query, view.user);
    final row = changeRow(rows.isEmpty ? null : rows.first, writes, view.user);
    return [if (row != null) row];
  }

  void _showAgain(String user, String table) {
    for (final view in _views.toList()) {
      if (view.user == user && view.table == table && view.rows != null) view.show();
    }
  }

  // ---- Changes

  /// Makes a change now, or keeps it when there is no connection. Returns the row's key.
  Future<String> write(WriteType type, String table, String key, [Json? value]) async {
    final user = this.user;
    PendingWrite change(String user) => PendingWrite(
          id: newKey(),
          user: user,
          type: type,
          table: table,
          key: key,
          createdAt: DateTime.now(),
          value: value == null ? null : plainJson(value),
        );
    if (user == null) return _send(change(''));
    await load();
    Future<String> wait() async {
      _writes.add(change(user));
      await _saveWrites();
      _showAgain(user, table);
      _sendLater();
      return key;
    }

    // Changes to one row go out in the order they were made, or an older one would win.
    if (waiting(user, table, key).isNotEmpty) {
      await flush();
      if (this.user == user && waiting(user, table, key).isNotEmpty) return wait();
    }
    try {
      final made = await _send(change(user));
      if (waiting(user).isNotEmpty) unawaited(flush());
      return made;
    } on BacletException catch (error) {
      if (error.status != 0 || this.user != user) rethrow;
      return wait();
    }
  }

  Future<String> _send(PendingWrite write) async {
    final rows = '/v1/projects/${_client.projectId}/database/rows';
    final path = '$rows/${Uri.encodeComponent(write.key)}';
    Future<String> create() async {
      try {
        final made = await _client.sendAsUser('POST', rows, body: {'path': write.table, 'key': write.key, 'value': write.value});
        return (made is Map ? made['key'] as String? : null) ?? write.key;
      } on BacletException catch (error) {
        if (error.status != 409) rethrow;
        // It may have arrived the first time, with only the answer lost on the way.
        try {
          await _client.sendAsUser('GET', path, query: {'path': write.table});
        } on BacletException catch (missing) {
          if (missing.status == 404) throw error;
          rethrow;
        }
        return write.key;
      }
    }

    if (write.type == WriteType.add) return create();
    try {
      await _client.sendAsUser(write.type == WriteType.delete ? 'DELETE' : 'PATCH', path,
          body: {'path': write.table, if (write.value != null) 'value': write.value});
    } on BacletException catch (error) {
      // set() makes the row when there is none. A row that is gone already is what a waiting delete wants.
      if (error.status != 404 || write.type == WriteType.update) rethrow;
      if (write.type == WriteType.set) return create();
      if (!_writes.any((one) => one.id == write.id)) rethrow;
    }
    return write.key;
  }

  /// Trouble that passes by itself. Anything else is the server's answer.
  static bool _isPassing(BacletException error) =>
      const {0, 401, 408, 429}.contains(error.status) || error.status >= 500;

  void _sendLater() {
    if (_closed || (_resend?.isActive ?? false)) return;
    _resend = Timer(_wait, () {
      _wait = _wait * 2 > _lastWait ? _lastWait : _wait * 2;
      unawaited(flush());
    });
  }

  /// Sends the changes of the signed-in person that wait for a connection.
  Future<void> flush() {
    final running = _sending;
    if (running != null) {
      _askedAgain = true;
      return running;
    }
    _askedAgain = false;
    return _sending = _sendWaiting().whenComplete(() => _sending = null);
  }

  Future<void> _sendWaiting() async {
    await load();
    while (!_closed) {
      final user = this.user;
      final write = user == null ? null : waiting(user).firstOrNull;
      if (user == null || write == null) return;
      try {
        final key = await _send(write);
        _resend?.cancel();
        _wait = _firstWait;
        await _confirm(write, key);
      } on BacletException catch (error) {
        if (this.user != user) return;
        if (_isPassing(error)) {
          // The connection may have come back while this attempt was failing.
          if (_askedAgain) {
            _askedAgain = false;
            continue;
          }
          return _sendLater();
        }
        await _reject(write, error);
      }
    }
  }

  /// The server has the change now, so it becomes part of the rows until the next ones arrive.
  Future<void> _confirm(PendingWrite write, String key) async {
    for (final view in _views) {
      final rows = view.rows;
      if (rows == null || view.user != write.user || view.table != write.table) continue;
      if (view.rowKey != null && view.rowKey != write.key) continue;
      view.rows = _withWrites(view, rows, [write]);
      _keep(view.id, view.rows!);
    }
    _writes.removeWhere((one) => one.id == write.id);
    // A table that counts its keys up gives the row another key than the app chose.
    if (key != write.key) {
      _writes = [for (final one in _writes) one.user == write.user && one.table == write.table && one.key == write.key ? one.copy(key: key) : one];
    }
    unawaited(_save(_rowsKey, _rows));
    await _saveWrites();
    _showAgain(write.user, write.table);
  }

  Future<void> _reject(PendingWrite write, BacletException error) async {
    // Later changes to a row that was never made cannot work either.
    final lost = {
      write.id,
      if (write.creates)
        for (final one in waiting(write.user, write.table, write.key))
          if (!one.createdAt.isBefore(write.createdAt)) one.id,
    };
    final refused = <PendingWrite>[];
    _writes = [
      for (final one in _writes)
        if (lost.contains(one.id)) (refused..add(one.copy(status: error.status, message: error.message))).last else one,
    ];
    final surplus = _writes.where((one) => one.rejected).toList();
    if (surplus.length > _mostRejected) {
      final old = surplus.take(surplus.length - _mostRejected).toSet();
      _writes.removeWhere(old.contains);
    }
    await _saveWrites();
    for (final one in refused) {
      _rejections.add(RejectedWrite._(this, one));
    }
    _showAgain(write.user, write.table);
  }

  /// Changes that the server refused: the ones from before, and then every new one.
  Stream<RejectedWrite> rejected() async* {
    await load();
    final before = [
      for (final write in _writes)
        if (write.rejected && write.user == user) RejectedWrite._(this, write),
    ];
    final next = StreamController<RejectedWrite>();
    final listening = _rejections.stream.where((one) => one._write.user == user).listen(next.add, onDone: next.close);
    try {
      yield* Stream.fromIterable(before);
      yield* next.stream;
    } finally {
      await listening.cancel();
    }
  }

  Future<void> _retry(PendingWrite write, Json? value) async {
    if (!_writes.any((one) => one.id == write.id && one.rejected)) return;
    final again = write.copy(value: value == null ? null : plainJson(value), again: true);
    _writes = [for (final one in _writes) one.id == write.id ? again : one];
    await _saveWrites();
    _showAgain(write.user, write.table);
    await flush();
  }

  Future<void> _discard(PendingWrite write) async {
    _writes.removeWhere((one) => one.id == write.id && one.rejected);
    await _saveWrites();
  }

  /// Forgets saved rows and every change, also the ones that were not sent.
  Future<void> clear() async {
    await load();
    _writes = [];
    _rows.clear();
    await _saving;
    await _client.store.delete(_writesKey);
    await _client.store.delete(_rowsKey);
  }

  void close() {
    _closed = true;
    _resend?.cancel();
    unawaited(_rejections.close());
  }
}

final _time = RegExp(r'^\d{4}-\d\d-\d\d[T ]\d\d:');

/// Below zero when a comes first. Missing values come last, as in PostgreSQL.
int _compare(Object? a, Object? b) {
  if (a == null || b == null) return (a == null ? 1 : 0) - (b == null ? 1 : 0);
  if (a is String && b is String && _time.hasMatch(a) && _time.hasMatch(b)) {
    final (left, right) = (DateTime.tryParse(a), DateTime.tryParse(b));
    if (left != null && right != null) return left.compareTo(right);
  }
  if (a is num || b is num) {
    final (left, right) = (num.tryParse('$a'), num.tryParse('$b'));
    if (left != null && right != null) return left.compareTo(right);
  }
  return '$a'.compareTo('$b');
}

bool _matches(Json row, Map<String, String> query) {
  final conditions = jsonDecode(query['where'] ?? '[]') as List;
  return conditions.cast<List<dynamic>>().every((condition) {
    final value = row[condition[0]];
    final wanted = condition[2];
    if (condition[1] == 'in') return (wanted as List).any((one) => _compare(value, one) == 0);
    if (condition[1] == '==') return wanted == null ? value == null : value != null && _compare(value, wanted) == 0;
    if (condition[1] == '!=') return wanted == null ? value != null : value == null || _compare(value, wanted) != 0;
    if (value == null) return false;
    final order = _compare(value, wanted);
    return switch (condition[1]) { '>' => order > 0, '>=' => order >= 0, '<' => order < 0, _ => order <= 0 };
  });
}

/// The row after a change, or null when there is none.
Json? _change(Json? row, PendingWrite write, String user, [String? orderBy]) {
  if (write.type == WriteType.delete) return null;
  // update() changes a row that is there. add() and set() may make it.
  if (row == null && !write.creates) return null;
  final time = write.createdAt.toUtc().toIso8601String();
  final given = {
    for (final MapEntry(:key, :value) in (write.value ?? const {}).entries)
      key: value is Map && value['.sv'] == 'timestamp' ? time : value,
  };
  return {
    // The server fills these in. Until then a new row still needs its place in the list.
    ...row ?? {'ownerId': user, if (orderBy == 'createdAt' || orderBy == 'updatedAt') orderBy!: time},
    ...given,
    'key': write.key,
  };
}

Json? changeRow(Json? row, List<PendingWrite> writes, String user) =>
    writes.fold(row, (current, write) => _change(current, write, user));

/// Shows waiting changes in a list as the server would: filtered, in order, and within the limit.
List<Json> changeRows(List<Json> rows, List<PendingWrite> writes, Map<String, String> query, String user) {
  final next = List.of(rows);
  final orderBy = query['orderBy'];
  final descending = query['desc'] == 'true';
  final cursor = query['cursor'];
  int compare(Object? a, Object? b) => descending ? -_compare(a, b) : _compare(a, b);
  for (final write in writes) {
    final at = next.indexWhere((row) => '${row['key']}' == write.key);
    final before = at < 0 ? null : next.removeAt(at);
    final row = _change(before, write, user, orderBy);
    if (row == null || !_matches(row, query)) continue;
    if (orderBy == null) {
      next.insert(at < 0 ? next.length : at, row);
      continue;
    }
    final value = row[orderBy];
    if (before != null && _compare(before[orderBy], value) == 0) {
      next.insert(at, row);
      continue;
    }
    if (cursor != null && compare(value, cursor) <= 0) continue;
    // Of two rows made at the same moment, the later one counts as newer.
    final place = next.indexWhere((other) {
      final order = compare(other[orderBy], value);
      return order > 0 || order == 0 && descending;
    });
    next.insert(place < 0 ? next.length : place, row);
  }
  final limit = int.tryParse(query['limit'] ?? '');
  return limit == null ? next : next.take(limit).toList();
}

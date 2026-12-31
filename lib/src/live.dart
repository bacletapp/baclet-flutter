import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'client.dart';
import 'error.dart';
import 'json.dart';

/// Somebody who follows a list, a row or a room.
class LiveFollower {
  LiveFollower({required this.onData, required this.onError, required this.poll});

  /// Gets everything there is, each time that something changed.
  final void Function(List<Json> data) onData;
  final void Function(Object error, StackTrace stack) onError;

  /// Asks for the data once. Used while there is no connection.
  final Future<void> Function() poll;
}

class _Subscription {
  _Subscription(this.id, this.what);

  final String id;

  /// What is followed, as the server wants to hear it.
  final Json what;
  final Set<LiveFollower> followers = {};
  List<Json>? data;

  /// Names what [data] holds, so the server does not send it again.
  String? hash;

  /// The connection that brought [data]. A change from another one would not fit.
  int? from;
  String trouble = '';
}

const _firstRetry = Duration(seconds: 1);

/// Screens open several lists at the same moment. They go into one request.
const _gather = Duration(milliseconds: 30);

/// A list that nobody follows any more costs little, so nothing is opened again for it at once.
const _tidy = Duration(seconds: 20);

/// Widgets let go of a list and take it up again when they are built.
const _linger = Duration(milliseconds: 300);

/// The server says something every 25 seconds.
const _silence = Duration(seconds: 45);

/// The most that one connection follows.
const _most = 100;

/// One connection for everything that an app follows. Phones open only a few connections to one
/// address, and one for each list would use them up.
///
/// The app says what it follows when it connects. To follow something else it connects again, says
/// what it has already, and gets only what is new.
class Live {
  Live(this._client);

  final BacletClient _client;
  final Map<String, _Subscription> _subscriptions = {};
  final String _device = List.generate(4, (_) => Random().nextInt(1 << 32).toRadixString(16)).join();
  StreamSubscription<String>? _lines;
  StreamSubscription<Object?>? _people;
  Timer? _opening;
  DateTime _openAt = DateTime.now();
  Timer? _polling;
  Timer? _quiet;
  Duration _wait = _firstRetry;
  int _count = 0;
  int _attempt = 0;
  bool _connected = false;
  String? _user;

  bool hasRoomFor(String name) => _subscriptions.containsKey(name) || _subscriptions.length < _most;

  /// Follows [what] until the returned function is called.
  void Function() follow(Json what, LiveFollower follower) {
    final name = jsonEncode(what);
    final mine = _subscriptions.putIfAbsent(name, () {
      _open(_connected ? _gather : Duration.zero);
      return _Subscription('${++_count}', what);
    });
    mine.followers.add(follower);
    if (mine.data != null) {
      scheduleMicrotask(() {
        final data = mine.data;
        if (data != null && mine.followers.contains(follower)) follower.onData(data);
      });
    }
    _people ??= _client.sessionChanges.listen((session) => _signedInAs(session?.user.id));
    if (_polling != null) unawaited(follower.poll());
    return () {
      if (!mine.followers.remove(follower) || mine.followers.isNotEmpty) return;
      Timer(_linger, () {
        if (mine.followers.isNotEmpty || _subscriptions[name] != mine) return;
        _subscriptions.remove(name);
        if (_subscriptions.isEmpty) {
          close();
        } else {
          _open(_tidy);
        }
      });
    };
  }

  void _signedInAs(String? user) {
    if (user == _user) return;
    _user = user;
    // Nothing of the last person may stay, and nothing more of theirs may arrive.
    for (final subscription in _subscriptions.values) {
      subscription
        ..data = null
        ..hash = null
        ..from = null;
    }
    _drop();
    _wait = _firstRetry;
    _open(Duration.zero);
  }

  void _open(Duration delay) {
    final at = DateTime.now().add(delay);
    if (_opening != null && !_openAt.isAfter(at)) return;
    _opening?.cancel();
    _openAt = at;
    _opening = Timer(delay, () {
      _opening = null;
      unawaited(_connect());
    });
  }

  Future<void> _connect() async {
    if (_subscriptions.isEmpty) return;
    final attempt = ++_attempt;
    bool current() => attempt == _attempt && _subscriptions.isNotEmpty;
    final last = _lines;
    _expectWithin(attempt, _silence ~/ 2);
    try {
      final session = await _client.getSession();
      if (!current()) return;
      _user = session?.user.id;
      final asked = {for (final one in _subscriptions.values) one.id: (one, one.hash)};
      final request = http.Request('POST', _client.uri('/v1/projects/${_client.projectId}/live'))
        ..headers.addAll({..._client.headers(accessToken: session?.accessToken, json: true), 'Accept': 'text/event-stream'})
        ..body = jsonEncode({
          'connection': _device,
          'follow': [
            for (final (one, hash) in asked.values) {...one.what, 'id': one.id, if (hash != null) 'have': hash},
          ],
        });
      final response = await _client.http_.send(request);
      if (response.statusCode != 200 || !current()) {
        unawaited(response.stream.listen(null).cancel());
        if (current()) _failed();
        return;
      }
      await last?.cancel();
      if (!current()) {
        unawaited(response.stream.listen(null).cancel());
        return;
      }
      _connected = true;
      _polling?.cancel();
      _polling = null;
      var event = '';
      _lines = response.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
        (line) {
          if (attempt != _attempt) return;
          _expectWithin(attempt, _silence);
          if (line.startsWith('event: ')) event = line.substring(7);
          if (!line.startsWith('data: ')) return;
          final message = jsonDecode(line.substring(6)) as Json;
          _wait = _firstRetry;
          final (one, had) = asked[message['id']] ?? (null, null);
          if (one != null && one.followers.isNotEmpty) _receive(attempt, event, one, had, message);
        },
        onError: (_) => attempt == _attempt ? _failed() : null,
        onDone: () => attempt == _attempt ? _failed() : null,
        cancelOnError: true,
      );
    } catch (_) {
      if (current()) _failed();
    }
  }

  void _receive(int attempt, String event, _Subscription one, String? had, Json message) {
    void deliver(List<Json> data, String? hash) {
      one
        ..data = data
        ..hash = hash
        ..from = attempt
        ..trouble = '';
      for (final follower in one.followers.toList()) {
        // A copy, because apps may sort or change the list they get.
        follower.onData(List.of(data));
      }
    }

    void again() {
      one.hash = null;
      _open(Duration.zero);
    }

    final data = one.data;
    switch (event) {
      case 'rows':
        deliver((message['rows'] as List).cast<Json>(), message['hash'] as String?);
      case 'presence':
        deliver((message['people'] as List).cast<Json>(), null);
      case 'same':
        // The last connection may have brought something newer while this one was on its way.
        data == null || one.hash != had ? again() : deliver(data, one.hash);
      case 'changes':
        data == null || one.from != attempt
            ? again()
            : deliver(_applyChanges(data, message['changes'] as Json), message['hash'] as String?);
      case 'refused':
        final detail = '${message['detail']}';
        one
          ..data = null
          ..hash = null;
        if (one.trouble == detail) return;
        one.trouble = detail;
        final error = BacletException(detail, status: message['status'] as int);
        for (final follower in one.followers.toList()) {
          follower.onError(error, StackTrace.current);
        }
    }
  }

  /// A connection that says nothing for this long is dead, whatever the network claims.
  void _expectWithin(int attempt, Duration time) {
    _quiet?.cancel();
    _quiet = Timer(time, () => attempt == _attempt ? _failed() : null);
  }

  void _drop() {
    _attempt++;
    _connected = false;
    _quiet?.cancel();
    unawaited(_lines?.cancel());
    _lines = null;
  }

  void _failed() {
    _drop();
    if (_subscriptions.isEmpty) return;
    void poll({bool everything = true}) {
      for (final one in _subscriptions.values.toList()) {
        if (!everything && one.data != null) continue;
        for (final follower in one.followers.toList()) {
          unawaited(follower.poll());
        }
      }
    }

    // A session ends its connection when it is renewed. That is routine, and over before asking is worth it.
    if (_wait == _firstRetry) {
      poll(everything: false);
    } else if (_polling == null) {
      poll();
      _polling = Timer.periodic(const Duration(seconds: 5), (_) => poll());
    }
    _open(_wait);
    _wait = Duration(seconds: min(_wait.inSeconds * 2, 30));
  }

  void close() {
    _drop();
    _opening?.cancel();
    _opening = null;
    _polling?.cancel();
    _polling = null;
    unawaited(_people?.cancel());
    _people = null;
    _wait = _firstRetry;
  }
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

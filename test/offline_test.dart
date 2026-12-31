import 'dart:async';
import 'dart:convert';

import 'package:baclet/baclet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const project = '11111111-1111-1111-1111-111111111111';
const key = 'pb_${project}_abcdef1234567890';

/// A server with one table, whose connection can be cut.
class Server {
  final Map<String, Json> rows = {};
  final List<String> log = [];
  final List<StreamController<List<int>>> streams = [];
  bool online = true;
  int Function(String method, String key)? answer;

  /// The rows as the live list gets them: newest first.
  List<Json> get list => rows.values.toList()..sort((a, b) => (b['n'] as int? ?? 0).compareTo(a['n'] as int? ?? 0));

  List<String> following = [];

  /// The rows, for everything that is followed.
  String get _rows =>
      following.map((id) => 'event: rows\ndata: ${jsonEncode({'id': id, 'hash': jsonEncode(list), 'rows': list})}\n\n').join();

  void push() {
    for (final stream in streams) {
      if (!stream.isClosed) stream.add(utf8.encode(_rows));
    }
  }

  void cut() {
    online = false;
    for (final stream in streams) {
      stream.close();
    }
    streams.clear();
  }

  http.Client get client => MockClient.streaming((request, body) async {
        final text = await body.bytesToString();
        if (!online) throw http.ClientException('offline');
        http.StreamedResponse json(Object value, [int status = 200]) =>
            http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(value))), status);
        final path = request.url.path;
        if (path.endsWith('/live')) {
          following = [for (final one in (jsonDecode(text) as Json)['follow'] as List) (one as Json)['id'] as String];
          final stream = StreamController<List<int>>();
          streams.add(stream);
          stream.add(utf8.encode(_rows));
          return http.StreamedResponse(stream.stream, 200);
        }
        final sent = text.isEmpty ? const <String, dynamic>{} : jsonDecode(text) as Json;
        final id = sent['key'] as String? ?? Uri.decodeComponent(path.split('/').last);
        if (path.endsWith('/transactions')) {
          final row = rows[id]!;
          if (row['_version'] != sent['ifVersion']) return json({'detail': 'conflict'}, 409);
          rows[id] = {...row, ...sent['value'] as Json, '_version': '${int.parse(row['_version'] as String) + 1}'};
          return json({'key': id});
        }
        if (request.method == 'GET') {
          if (path.endsWith('/rows')) return json({'records': list});
          return rows[id] == null ? json({'detail': 'none'}, 404) : json({'record': rows[id]!});
        }
        log.add('${request.method} $id');
        final refused = answer?.call(request.method, id) ?? 200;
        if (refused != 200) return json({'detail': 'refused'}, refused);
        switch (request.method) {
          case 'POST':
            if (rows.containsKey(id)) return json({'detail': 'exists'}, 409);
            rows[id] = {...sent['value'] as Json, 'key': id};
          case 'PATCH':
            if (!rows.containsKey(id)) return json({'detail': 'none'}, 404);
            rows[id] = {...rows[id]!, ...sent['value'] as Json};
          case 'DELETE':
            if (rows.remove(id) == null) return json({'detail': 'none'}, 404);
        }
        return json({'key': id});
      });
}

Json session(String id) => {
      'user': {'id': id, 'display_name': id, 'status': 'active'},
      'tokens': {'access_token': 'a-$id', 'refresh_token': 'r', 'expires_in': 3600},
    };

Future<BacletClient> connect(Server server, SessionStore store, {String user = 'ada'}) async {
  final client = BacletClient(apiUrl: 'api.baclet.app', publishableKey: key, httpClient: server.client, store: store, offline: true);
  await client.restore();
  if (client.currentSession?.user.id != user) await client.saveSession(session(user));
  return client;
}

Future<void> settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  late Server server;
  late SessionStore store;
  setUp(() {
    server = Server();
    store = MemorySessionStore();
  });

  test('changes made offline show at once and go out in order later', () async {
    server.rows['a'] = {'key': 'a', 'n': 1, 'text': 'one'};
    server.rows['b'] = {'key': 'b', 'n': 2, 'text': 'two'};
    final client = await connect(server, store);
    final db = BacletDatabase(client);
    final notes = db.table('notes').where('n', isGreaterThan: 0).orderBy('n', descending: true).limit(3);
    final seen = <BacletSnapshot<List<Json>>>[];
    final errors = <Object>[];
    final listening = notes.detailedSnapshots().listen(seen.add, onError: errors.add);
    await settle();
    expect(seen.last.value.map((row) => row['key']), ['b', 'a']);
    expect([seen.last.fromCache, seen.last.hasPendingWrites], [false, false]);

    server.cut();
    final id = await db.table('notes').add({'n': 3, 'text': 'three', 'at': DateTime.utc(2026)});
    await db.table('notes').row('a').update({'n': 9});
    await db.table('notes').row('b').delete();
    await db.table('notes').add({'n': 0, 'text': 'filtered out'});
    expect(seen.last.value.map((row) => row['key']), ['a', id]);
    expect(seen.last.value.last['ownerId'], 'ada');
    expect(seen.last.hasPendingWrites, isTrue);
    expect(db.pendingWrites, 4);

    server.online = true;
    await db.sendPendingWrites();
    expect(server.log.take(3), ['POST $id', 'PATCH a', 'DELETE b']);
    expect(server.rows[id]!['at'], '2026-01-01T00:00:00.000Z');
    expect(db.pendingWrites, 0);
    await settle();
    expect(seen.last.value.map((row) => row['key']), ['a', id]);
    expect(seen.last.hasPendingWrites, isFalse);
    expect(errors, isEmpty);
    await listening.cancel();
    client.close();
  });

  test('saved rows and waiting changes survive a restart', () async {
    server.rows['a'] = {'key': 'a', 'n': 1};
    var client = await connect(server, store);
    await BacletDatabase(client).table('notes').snapshots().first;
    server.cut();
    await BacletDatabase(client).table('notes').row('a').set({'n': 5});
    await settle();
    client.close();

    client = await connect(server, store);
    final db = BacletDatabase(client);
    final first = await db.table('notes').detailedSnapshots().first;
    expect(first.value.single['n'], 5);
    expect([first.fromCache, first.hasPendingWrites], [true, true]);
    server.online = true;
    await db.sendPendingWrites();
    expect(server.rows['a']!['n'], 5);
    client.close();
  });

  test('a refused change is reported, taken back, and can be sent again', () async {
    server.rows['a'] = {'key': 'a', 'n': 1};
    final client = await connect(server, store);
    final db = BacletDatabase(client);
    final seen = <List<Json>>[];
    final listening = db.table('notes').snapshots().listen(seen.add);
    await settle();
    server.cut();
    final id = await db.table('notes').add({'n': 2});
    await db.table('notes').row(id).update({'n': 3});
    await db.table('notes').row('a').update({'n': 4});
    server
      ..online = true
      ..answer = (_, key) => key == id ? 403 : 200;
    await db.sendPendingWrites();
    expect(server.log, ['POST $id', 'PATCH a']); // The update of a row that was never made is not sent.
    expect(seen.last.map((row) => row['key']), ['a']);

    final refused = await db.rejectedWrites().take(2).toList(); // listening came later
    expect(refused.map((one) => [one.type, one.error.status, one.value!['n']]), [
      [WriteType.add, 403, 2],
      [WriteType.update, 403, 3],
    ]);
    server.answer = null;
    await refused.last.discard();
    await refused.first.retry({'n': 7});
    expect(server.rows[id]!['n'], 7);
    expect(db.pendingWrites, 0);
    await listening.cancel();
    client.close();
  });

  test('a server in trouble, and an answer that got lost, lose nothing', () async {
    final client = await connect(server, store);
    final db = BacletDatabase(client);
    server.cut();
    final id = await db.table('notes').add({'n': 1});
    server
      ..online = true
      ..answer = (_, __) => 503;
    await db.sendPendingWrites();
    expect(db.pendingWrites, 1);
    server
      ..answer = null
      ..rows[id] = {'key': id, 'n': 1}; // it had arrived
    await db.sendPendingWrites();
    expect(db.pendingWrites, 0);
    client.close();
  });

  test('nobody sends or sees the changes of somebody else', () async {
    server.rows['a'] = {'key': 'a', 'n': 1};
    final client = await connect(server, store);
    final db = BacletDatabase(client);
    await db.table('notes').snapshots().first;
    server.cut();
    await db.table('notes').row('a').update({'n': 5});
    await client.saveSession(session('ben'));
    server.online = true;
    await db.sendPendingWrites();
    expect(server.log, isEmpty);
    expect(db.pendingWrites, 0);
    expect((await db.table('notes').snapshots().first).single['n'], 1);
    await client.saveSession(session('ada'));
    await db.sendPendingWrites();
    expect(server.log, ['PATCH a']);
    client.close();
  });

  test('a refusal while online is an error, and without offline so is a missing connection', () async {
    final client = await connect(server, store);
    server.answer = (_, __) => 403;
    await expectLater(
      BacletDatabase(client).table('notes').add({'n': 1}),
      throwsA(isA<BacletException>().having((error) => error.status, 'status', 403)),
    );
    expect(BacletDatabase(client).pendingWrites, 0);
    client.close();
    server.cut();
    final plain = BacletClient(apiUrl: 'api.baclet.app', publishableKey: key, httpClient: server.client);
    await expectLater(BacletDatabase(plain).table('notes').add({'n': 1}), throwsA(isA<BacletException>()));
    expect(() => BacletDatabase(plain).rejectedWrites(), throwsA(isA<BacletException>()));
  });

  test('a transaction starts again when somebody else was faster', () async {
    server.rows['a'] = {'key': 'a', 'stock': 5, '_version': '1'};
    final client = await connect(server, store);
    final row = BacletDatabase(client).table('products').row('a');
    var tries = 0;
    await row.transaction((current) {
      if (tries++ == 0) server.rows['a'] = {...server.rows['a']!, 'stock': 4, '_version': '2'};
      return {'stock': (current!['stock'] as int) - 1};
    });
    expect([tries, server.rows['a']!['stock']], [2, 3]);
    await BacletDatabase(client).table('products').row('new').transaction((current) {
      expect(current, isNull);
      return {'stock': 1};
    });
    expect(server.rows['new']!['stock'], 1);
    client.close();
  });
}

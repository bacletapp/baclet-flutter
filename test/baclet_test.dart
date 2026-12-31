import 'dart:async';
import 'dart:convert';

import 'package:baclet/baclet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const project = '11111111-1111-1111-1111-111111111111';
const key = 'pb_${project}_abcdef1234567890';

http.Response json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

Map<String, dynamic> session(String token, {int expiresIn = 3600}) => {
      'user': {'id': 'u1', 'display_name': 'Ada', 'status': 'active', 'email': 'ada@example.com'},
      'tokens': {'access_token': token, 'refresh_token': 'refresh-$token', 'expires_in': expiresIn},
    };

BacletClient clientWith(MockClientHandler handler) =>
    BacletClient(apiUrl: 'api.baclet.app/v1/', publishableKey: key, httpClient: MockClient(handler));

BacletAuth authFor(BacletClient client, {UrlOpener? open, Stream<Uri>? links}) =>
    BacletAuth(client, openUrl: open ?? (_) async => true, links: () => links ?? const Stream.empty());

/// A server for the shared connection. It answers each list with [answer], and other requests with [other].
class FakeLive {
  FakeLive(this.answer, {this.other});

  final Iterable<String> Function(Map<String, dynamic> follow) answer;
  final http.Response Function(http.BaseRequest request, String body)? other;
  final List<Map<String, dynamic>> asked = [];
  final List<StreamController<List<int>>> streams = [];

  static String event(String name, Object id, Map<String, Object?> message) =>
      'event: $name\ndata: ${jsonEncode({'id': id, ...message})}\n\n';

  void say(String text) => streams.last.add(utf8.encode(text));

  http.Client get client => MockClient.streaming((request, body) async {
        final text = await body.bytesToString();
        if (!request.url.path.endsWith('/live')) {
          final response = other!(request, text);
          return http.StreamedResponse(Stream.value(response.bodyBytes), response.statusCode);
        }
        expect(request.headers['X-Baclet-Publishable-Key'], key);
        final asks = jsonDecode(text) as Map<String, dynamic>;
        asked.add({...asks, 'token': request.headers['Authorization']});
        final stream = StreamController<List<int>>();
        streams.add(stream);
        for (final one in (asks['follow'] as List).cast<Map<String, dynamic>>()) {
          answer(one).forEach(say);
        }
        return http.StreamedResponse(stream.stream, 200);
      });
}

Future<void> soon([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test('refuses a secret key', () {
    expect(() => BacletClient(apiUrl: 'x.app', publishableKey: 'sk_secret'), throwsA(isA<BacletException>()));
  });

  test('signs in, reports the state and signs out offline', () async {
    var offline = false;
    final client = clientWith((request) async {
      if (offline) throw http.ClientException('offline');
      expect(request.url.toString(), 'https://api.baclet.app/v1/auth/$project/login');
      return json(session('a'));
    });
    final auth = authFor(client);
    final seen = <String?>[];
    final states = auth.authStateChanges().listen((user) => seen.add(user?.id));
    await auth.signInWithEmailAndPassword(email: 'ada@example.com', password: 'secret');
    offline = true;
    await auth.signOut();
    await Future<void>.delayed(Duration.zero);
    expect(seen, [null, 'u1', null]);
    await states.cancel();
  });

  test('refreshes once for many requests', () async {
    var refreshes = 0;
    final client = clientWith((request) async {
      if (request.url.path.endsWith('/refresh')) {
        refreshes++;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return json(session('b'));
      }
      expect(request.headers['Authorization'], 'Bearer b');
      return json({'records': <Object>[]});
    });
    await client.saveSession(session('a', expiresIn: 0));
    final table = BacletDatabase(client).table('notes');
    await Future.wait([table.get(), table.get(), table.get()]);
    expect(refreshes, 1);
  });

  test('stays signed in while offline, and signs out when refused', () async {
    var status = 0;
    final client = clientWith((_) async {
      if (status == 0) throw http.ClientException('offline');
      return json({'detail': 'no'}, status);
    });
    await client.saveSession(session('a', expiresIn: 0));
    expect((await client.getSession())?.user.id, 'u1');
    status = 401;
    expect(await client.getSession(), isNull);
    expect(client.currentSession, isNull);
  });

  test('provider sign-in swaps the code from the app link', () async {
    final links = StreamController<Uri>.broadcast();
    late Map<String, dynamic> exchanged;
    final client = clientWith((request) async {
      if (request.url.path.endsWith('/providers/github/url')) {
        expect(request.url.queryParameters['code_challenge'], hasLength(43));
        return json({'url': 'https://github.com/login'});
      }
      exchanged = jsonDecode(request.body) as Map<String, dynamic>;
      return json(session('a'));
    });
    final auth = authFor(client, links: links.stream, open: (_) async {
      scheduleMicrotask(() => links.add(Uri.parse('com.example.shop://callback#auth=success&code=once')));
      return true;
    });
    final user = await auth.signInWithProvider(AuthProvider.github, redirectTo: 'com.example.shop://callback');
    expect(user.id, 'u1');
    expect(exchanged['code'], 'once');
    expect(exchanged['code_verifier'], hasLength(43));
    await links.close();
  });

  test('explains a failed provider sign-in', () async {
    final links = StreamController<Uri>.broadcast();
    final client = clientWith((_) async => json({'url': 'https://github.com/login'}));
    final auth = authFor(client, links: links.stream, open: (_) async {
      scheduleMicrotask(() => links.add(Uri.parse('com.example.shop://callback#auth=error&reason=account_exists')));
      return true;
    });
    await expectLater(
      auth.signInWithProvider(AuthProvider.github, redirectTo: 'com.example.shop://callback'),
      throwsA(isA<BacletException>().having((error) => error.reason, 'reason', 'account_exists')),
    );
    await links.close();
  });

  test('reads every page, and a missing row is null', () async {
    final client = clientWith((request) async {
      if (!request.url.path.endsWith('/rows')) return json({'detail': 'record not found'}, 404);
      final offset = int.parse(request.url.queryParameters['offset']!);
      final count = offset >= 2000 ? 300 : 1000;
      return json({'records': List.generate(count, (index) => {'key': '${offset + index}'})});
    });
    final table = BacletDatabase(client).table('items');
    expect(await table.get(), hasLength(2300));
    expect(await table.row('nope').get(), isNull);
  });

  test('everything an app follows shares one connection', () async {
    final server = FakeLive((one) => [
          FakeLive.event('rows', one['id'] as String, {'hash': 'h${one['limit']}', 'rows': [{'key': 'n${one['limit']}'}]}),
          ': ping\n\n',
        ]);
    final client = BacletClient(apiUrl: 'https://api.baclet.app', publishableKey: key, httpClient: server.client);
    final items = BacletDatabase(client).table('items');
    final seen = <String, String>{};
    void show(String name, List<Map<String, dynamic>> rows) => seen[name] = rows.map((row) => row['key']).join();
    final all = [
      for (var i = 1; i <= 20; i++) items.limit(i).snapshots().listen((rows) => show('q$i', rows)),
      items.limit(1).snapshots().listen((rows) => show('twin', rows)),
    ];
    await soon();
    expect(server.asked, hasLength(1));
    expect(server.asked.single['follow'], hasLength(20));
    expect([seen['q1'], seen['twin'], seen['q20']], ['n1', 'n1', 'n20']);

    // One more list says what the app has already.
    all.add(items.limit(99).snapshots().listen((rows) => show('late', rows)));
    await soon(120);
    expect(server.asked, hasLength(2));
    expect((server.asked.last['follow'] as List).firstWhere((one) => (one as Map)['limit'] == 5), containsPair('have', 'h5'));
    expect(server.asked.last['connection'], server.asked.first['connection']);
    expect(server.streams.first.hasListener, isFalse);
    expect(seen['late'], 'n99');
    for (final one in all) {
      await one.cancel();
    }
    await soon(400);
    expect(server.streams.last.hasListener, isFalse);
  });

  test('another person signing in starts anew', () async {
    final server = FakeLive((one) => [FakeLive.event('rows', one['id'] as String, {'hash': 'h', 'rows': <Object>[]})]);
    final client = BacletClient(apiUrl: 'https://api.baclet.app', publishableKey: key, httpClient: server.client);
    await client.saveSession(session('a'));
    final listening = BacletDatabase(client).table('items').snapshots().listen((_) {});
    await soon();
    await client.saveSession({...session('b'), 'user': {'id': 'u2', 'display_name': 'Eve'}});
    await soon();
    expect(server.streams.first.hasListener, isFalse);
    expect(server.asked.last['token'], 'Bearer b');
    expect((server.asked.last['follow'] as List).single, isNot(contains('have')));
    await listening.cancel();
    await soon(400);
  });

  test('a refused list says so once', () async {
    final server = FakeLive((one) => [
          for (var i = 0; i < 3; i++) FakeLive.event('refused', one['id'] as String, {'status': 403, 'detail': 'No rule'}),
        ]);
    final client = BacletClient(apiUrl: 'https://api.baclet.app', publishableKey: key, httpClient: server.client);
    final errors = <Object>[];
    final listening = BacletDatabase(client).table('items').snapshots().listen((_) {}, onError: errors.add);
    await soon();
    expect(errors.single, isA<BacletException>().having((error) => error.status, 'status', 403));
    await listening.cancel();
    await soon(400);
  });

  test('people manage their own account', () async {
    final sent = <String>[];
    final client = clientWith((request) async {
      sent.add('${request.method} ${request.url.path.split('/').last} ${request.body}');
      return json(request.method == 'PATCH'
          ? {'user': {'id': 'u1', 'display_name': 'New', 'role': 'admin'}}
          : {'message': 'ok'});
    });
    await client.saveSession(session('a'));
    final auth = authFor(client);
    final user = await auth.updateProfile(displayName: 'New');
    expect(user?.displayName, 'New');
    expect(auth.currentUser?.isAdmin, isTrue);
    await auth.changePassword(currentPassword: 'old', newPassword: 'new');
    await auth.deleteAccount(password: 'new');
    expect(auth.currentUser, isNull);
    expect(sent, [
      'PATCH me {"display_name":"New"}',
      'POST change-password {"current_password":"old","new_password":"new"}',
      'POST delete-account {"password":"new"}',
    ]);
  });

  test('filters and sorts together', () async {
    late Map<String, String> sent;
    final client = clientWith((request) async {
      sent = request.url.queryParameters;
      return json({'records': <Object>[]});
    });
    final messages = BacletDatabase(client).table('messages');
    await messages
        .where('chatId', isEqualTo: 'c1')
        .where('n', isGreaterThan: 2, isLessThan: 9)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .get();
    expect(jsonDecode(sent['where']!), [
      ['chatId', '==', 'c1'],
      ['n', '>', 2],
      ['n', '<', 9],
    ]);
    expect(sent['orderBy'], 'createdAt');
    expect(sent['desc'], 'true');
    expect(() => messages.where('chatId'), throwsArgumentError);
  });

  test('applies only the changed rows', () async {
    final server = FakeLive((one) => [
          FakeLive.event('rows', one['id'] as String, {'hash': '1', 'rows': [{'key': 'c'}, {'key': 'b'}, {'key': 'a'}]}),
          FakeLive.event('changes', one['id'] as String, {'hash': '2', 'changes': {'set': [{'key': 'd'}], 'at': [0], 'remove': ['a']}}),
          FakeLive.event('changes', one['id'] as String, {'hash': '3', 'changes': {'set': [{'key': 'b', 'n': 2}, {'key': 'e'}], 'at': [0, 2], 'remove': ['c']}}),
        ]);
    final client = BacletClient(apiUrl: 'https://api.baclet.app', publishableKey: key, httpClient: server.client);
    final seen = <String>[];
    await BacletDatabase(client).table('messages').snapshots().take(3).forEach((rows) {
      seen.add(rows.map((row) => row['key']).join());
      rows.clear(); // must not disturb later changes
    });
    expect(seen, ['cba', 'dcb', 'bde']);
  });

  test('shows who is online, and sends typing sparingly', () async {
    final typing = <Object?>[];
    final server = FakeLive(
      (one) => [FakeLive.event('presence', one['id'] as String, {'people': [{'userId': 'u2', 'online': true, 'typing': true}]})],
      other: (request, body) {
        typing.add((jsonDecode(body) as Map)['typing']);
        return json({'key': 'x'});
      },
    );
    final client = BacletClient(apiUrl: 'https://api.baclet.app', publishableKey: key, httpClient: server.client);
    await client.saveSession(session('a'));
    final presence = BacletDatabase(client).table('chats').row('c1').presence();
    final people = await presence.people.first;
    expect(people.single.userId, 'u2');
    expect(people.single.typing, isTrue);
    for (var i = 0; i < 20; i++) {
      presence.setTyping(true);
    }
    presence.setTyping(false);
    presence.setTyping(false);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(typing, [true, false]);
  });

  test('calls a function by name', () async {
    final client = clientWith((request) async {
      expect(request.url.path, '/v1/projects/$project/functions/greet');
      expect(jsonDecode(request.body), {'data': {'name': 'Ada'}});
      return json({'result': 'Hello Ada'});
    });
    expect(await BacletFunctions(client).call<String>('greet', {'name': 'Ada'}), 'Hello Ada');
  });

  test('manages files', () async {
    final sent = <String>[];
    var links = 0;
    final file = {'key': 'a.png', 'size_bytes': 3, 'content_type': 'image/png', 'visibility': 'private'};
    final client = BacletClient(
      apiUrl: 'https://api.baclet.app',
      publishableKey: key,
      storageBucket: 'files',
      httpClient: MockClient((request) async {
        final path = request.url.path.split('/storage').last;
        sent.add('${request.method} $path ${request.url.query}${request.body}');
        if (path == '/objects/list') {
          return json({'objects': [file], 'next_cursor': request.url.queryParameters.containsKey('cursor') ? '' : 'c2'});
        }
        if (path == '/objects' && request.method == 'GET') {
          return json({'url': 'https://files/${links++}', 'expires_at': DateTime.now().add(const Duration(hours: 1)).toUtc().toIso8601String()});
        }
        return json(file);
      }),
    );
    final storage = BacletStorage(client);
    final page = await storage.list(prefix: 'avatars/', limit: 1);
    expect([page.files.single.path, page.files.single.size, page.nextCursor], ['a.png', 3, 'c2']);
    expect((await storage.list(cursor: page.nextCursor)).nextCursor, isNull);
    final picture = storage.ref('/a.png');
    expect((await picture.getInfo()).contentType, 'image/png');
    expect(await picture.getDownloadURL(), await picture.getDownloadURL());
    await picture.copyTo('b.png');
    await picture.moveTo('/c.png');
    expect(sent.last, 'POST /objects/move {"bucket":"files","from":"a.png","to":"c.png"}');
    expect(await picture.getDownloadURL(), 'https://files/1');
  });

  test('verifies, resets, reloads and lists sign-in methods', () async {
    final sent = <String>[];
    final client = clientWith((request) async {
      sent.add(request.url.path.split('/').last);
      if (request.url.path.endsWith('/me')) {
        return json({'user': {'id': 'u1', 'display_name': 'Ada L', 'status': 'active', 'email_verified_at': '2026-01-01'}});
      }
      if (request.url.path.endsWith('/capabilities')) return json({'providers': ['email', 'google']});
      return json({'message': 'ok'});
    });
    final auth = authFor(client);
    await auth.verifyEmail('t');
    await auth.resetPassword(token: 't', password: 'new-password');
    expect((await auth.capabilities()).has('google'), isTrue);
    expect(await auth.reloadUser(), isNull);
    await client.saveSession(session('a'));
    expect((await auth.reloadUser())!.emailVerified, isTrue);
    expect(auth.currentUser!.displayName, 'Ada L');
    expect(client.currentSession!.accessToken, 'a');
    expect(sent, ['verify-email', 'reset-password', 'capabilities', 'me']);
  });

  test('a website finishes a sign-in after it was left', () async {
    final client = clientWith((request) async => request.url.path.endsWith('/url')
        ? json({'url': 'https://github.com/login'})
        : json(session((jsonDecode(request.body) as Map)['code_verifier'] as String)));
    final auth = authFor(client);
    expect(await auth.handleRedirect(Uri.parse('https://shop.example/#/home')), isNull);
    final page = await auth.getSignInUrl(AuthProvider.github, redirectTo: 'https://shop.example/');
    expect(page.host, 'github.com');
    final back = Uri.parse('https://shop.example/#auth=success&code=once');
    expect((await auth.handleRedirect(back))!.id, 'u1');
    expect(client.currentSession!.accessToken, hasLength(43));
    expect(await auth.handleRedirect(back), isNull); // the code works once
  });

  test('pages, dates and the server time', () async {
    late http.Request last;
    final client = clientWith((request) async {
      last = request;
      return json(request.method == 'GET' ? {'records': <Object>[]} : {'key': '7'});
    });
    final orders = BacletDatabase(client).table('orders');
    await orders.orderBy('createdAt').startAfter(DateTime.utc(2026)).limit(5).get();
    expect(last.url.queryParameters['cursor'], '2026-01-01T00:00:00.000Z');
    expect(() => orders.startAfter(1), throwsArgumentError);
    // A table that counts its keys up answers with the real one.
    expect(await orders.add({'at': DateTime.utc(2026), 'paidAt': serverTimestamp}), '7');
    expect((jsonDecode(last.body) as Map)['value'], {'at': '2026-01-01T00:00:00.000Z', 'paidAt': {'.sv': 'timestamp'}});
  });

  test('sign-out removes the phone while the session still works', () async {
    final sent = <String>[];
    final client = clientWith((request) async {
      sent.add('${request.method} ${request.url.path.split('/').last} ${request.headers['Authorization']}');
      return json({'message': 'ok'});
    });
    await client.saveSession(session('a'));
    await client.save('push_token', 'token');
    await authFor(client).signOut();
    expect(sent, ['DELETE devices Bearer a', 'POST logout Bearer a']);
    expect(await client.saved('push_token'), isNull);
  });
}

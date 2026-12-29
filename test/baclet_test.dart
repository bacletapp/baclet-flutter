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

  test('streams changes', () async {
    final client = BacletClient(
      apiUrl: 'https://api.baclet.app',
      publishableKey: key,
      httpClient: MockClient.streaming((request, _) async {
        expect(request.headers['X-Baclet-Publishable-Key'], key);
        return http.StreamedResponse(
          Stream.value(utf8.encode('event: snapshot\ndata: [{"key":"a","n":1}]\n\n: ping\n\n')),
          200,
        );
      }),
    );
    final rows = await BacletDatabase(client).table('items').snapshots().first;
    expect(rows.single['n'], 1);
  });

  test('calls a function by name', () async {
    final client = clientWith((request) async {
      expect(request.url.path, '/v1/projects/$project/functions/greet');
      expect(jsonDecode(request.body), {'data': {'name': 'Ada'}});
      return json({'result': 'Hello Ada'});
    });
    expect(await BacletFunctions(client).call<String>('greet', {'name': 'Ada'}), 'Hello Ada');
  });
}

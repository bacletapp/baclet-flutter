import 'dart:convert';

import 'package:baclet/baclet.dart';
import 'package:baclet_push/baclet_push.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const project = '11111111-1111-1111-1111-111111111111';
const channel = MethodChannel('baclet_push');

/// The native side of a phone.
class Phone {
  Phone({this.android = true});

  final bool android;
  final List<String> calls = [];
  bool ready = false;
  bool granted = true;
  bool canAskAgain = false;
  String token = 'token-1';
  Object? setup;
  Map<String, String>? tapped;
  PlatformException? noToken;

  Future<Object?> answer(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'info':
        return {'package': 'com.example.shop', 'name': 'My phone', if (android) 'ready': ready};
      case 'start':
        setup = call.arguments;
        ready = true;
      case 'token':
        if (noToken case final error?) throw error;
        return token;
      case 'listen':
        final first = tapped;
        tapped = null;
        return first;
      case 'permission':
        return {'granted': granted, 'canAskAgain': canAskAgain};
      case 'openSettings':
        return true;
    }
    return null;
  }

  Future<Object?> send(String method, Object? arguments) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    ByteData? reply;
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      (data) => reply = data,
    );
    return reply == null ? null : channel.codec.decodeEnvelope(reply!);
  }
}

Map<String, String> message(String id, {String data = '{"url":"/orders/42","orderId":"42"}'}) =>
    {'id': id, 'title': 'New order', 'body': 'Rice', 'data': data};

Map<String, dynamic> session(String id) => {
      'user': {'id': id, 'display_name': id, 'status': 'active'},
      'tokens': {'access_token': id, 'refresh_token': 'r', 'expires_in': 3600},
    };

const setupFile = {
  'project_info': {'project_number': '99', 'project_id': 'baclet-push'},
  'client': [
    {
      'client_info': {
        'mobilesdk_app_id': 'app-other',
        'android_client_info': {'package_name': 'com.example.other'},
      },
      'api_key': [
        {'current_key': 'no'}
      ],
    },
    {
      'client_info': {
        'mobilesdk_app_id': 'app-shop',
        'android_client_info': {'package_name': 'com.example.shop'},
      },
      'api_key': [
        {'current_key': 'key'}
      ],
    },
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Phone phone;
  late List<String> sent;
  late SessionStore store;
  var online = true;
  var registered = true;

  BacletClient connect() => BacletClient(
        apiUrl: 'api.baclet.app',
        publishableKey: 'pb_${project}_abcdef1234567890',
        store: store,
        httpClient: MockClient((request) async {
          if (!online) throw http.ClientException('offline');
          sent.add('${request.method} ${request.url.path.split('/').last} ${request.headers['Authorization'] ?? '-'} ${request.body}'.trim());
          if (request.url.path.endsWith('/push/setup')) {
            expect(request.url.queryParameters['package'], 'com.example.shop');
            return http.Response(jsonEncode(registered ? setupFile : {'detail': 'none'}), registered ? 200 : 404);
          }
          return http.Response('{}', 200);
        }),
      );

  void use(Phone next) {
    phone = next;
    debugDefaultTargetPlatformOverride = next.android ? TargetPlatform.android : TargetPlatform.iOS;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, next.answer);
  }

  setUp(() {
    sent = [];
    online = registered = true;
    store = MemorySessionStore();
    use(Phone());
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('Android: reads the setup once, registers once, and moves with the token', () async {
    final client = connect();
    final push = BacletPush.of(client);
    expect((await push.enable()).problem, PushProblem.signedOut);
    expect(phone.calls, isEmpty);

    await client.saveSession(session('ada'));
    expect((await push.enable()).enabled, isTrue);
    expect(phone.calls, ['info', 'channel', 'start', 'token', 'listen', 'permission']);
    expect(phone.setup, {'appId': 'app-shop', 'apiKey': 'key', 'projectId': 'baclet-push', 'senderId': '99'});
    expect(sent, [
      'GET setup -',
      'POST devices Bearer ada {"token":"token-1","package":"com.example.shop","platform":"android","name":"My phone"}',
    ]);
    await push.enable();
    expect(sent, hasLength(2));
    await phone.send('onToken', 'token-2');
    expect(sent.last, contains('"token":"token-2"'));
    expect(await client.saved('push_token'), 'token-2');
  });

  test('Android: an app that is not registered, and one without Google Play', () async {
    final client = connect();
    await client.saveSession(session('ada'));
    registered = false;
    var result = await BacletPush.of(client).enable();
    expect(result.problem, PushProblem.unsupported);
    expect(result.reason, contains('Baclet dashboard, under Push'));
    registered = true;
    phone.noToken = PlatformException(code: 'no_token', message: 'It needs Google Play');
    result = await BacletPush.of(client).enable();
    expect(result.reason, 'It needs Google Play');
    // A setup from an earlier start is read again once.
    expect(phone.calls.where((call) => call == 'start'), hasLength(1));
    expect(sent.where((line) => line.contains('devices')), isEmpty);
  });

  test('iPhone: asks first, and needs no setup', () async {
    use(Phone(android: false)..granted = false);
    final client = connect();
    await client.saveSession(session('ada'));
    final push = BacletPush.of(client);
    final result = await push.enable();
    expect([result.problem, result.canAskAgain], [PushProblem.denied, false]);
    expect(phone.calls, ['info', 'listen', 'permission']);
    expect(sent, isEmpty);
    phone.granted = true;
    expect((await push.enable()).enabled, isTrue);
    expect(sent.single, contains('"platform":"ios"'));
    expect(await push.openSettings(), isTrue);
  });

  test('gives each tap once, also the one that started the app', () async {
    phone.tapped = message('m1');
    var client = connect();
    await client.saveSession(session('ada'));
    final opened = <PushNotification>[];
    await BacletPush.of(client).enable(onOpen: opened.add);
    await pumpEventQueue();
    expect([opened.single.title, opened.single.body, opened.single.url], ['New order', 'Rice', '/orders/42']);
    expect(opened.single.data, {'orderId': '42'});
    await phone.send('onTap', message('m1'));
    expect(opened, hasLength(1));
    await phone.send('onTap', message('m2', data: 'not json'));
    expect([opened.last.url, opened.last.data], ['/', isEmpty]);

    // Android brings the app back with the tap that it already had.
    client = connect();
    await client.restore();
    phone.tapped = message('m2');
    await BacletPush.of(client).enable(onOpen: opened.add);
    await pumpEventQueue();
    expect(opened, hasLength(2));
  });

  test('shouldShow decides, and a mistake in it shows the notification', () async {
    final client = connect();
    await client.saveSession(session('ada'));
    final push = BacletPush.of(client);
    await push.enable();
    expect(await phone.send('shouldShow', message('m')), isTrue);
    await push.enable(shouldShow: (notification) => notification.url != '/orders/42');
    expect(await phone.send('shouldShow', message('m')), isFalse);
    final report = FlutterError.onError;
    final reported = <Object>[];
    FlutterError.onError = (details) => reported.add(details.exception);
    await push.enable(shouldShow: (_) => throw StateError('oops'));
    expect(await phone.send('shouldShow', message('m')), isTrue);
    FlutterError.onError = report;
    expect(reported.single, isStateError);
  });

  test('a session that ends without a sign-out ends the token', () async {
    final client = connect();
    await client.saveSession(session('ada'));
    final push = BacletPush.of(client);
    await push.enable();
    await client.clearSession();
    await pumpEventQueue();
    expect(phone.calls.last, 'deleteToken');
    expect(await client.saved('push_token'), isNull);
    // A token that changes afterwards belongs to nobody.
    final before = sent.length;
    await phone.send('onToken', 'token-3');
    expect(sent, hasLength(before));
    await client.saveSession(session('ben'));
    await push.enable();
    expect(sent.last, startsWith('POST devices Bearer ben'));
  });

  test('offline: a phone that is known stays on, a new one gets the error', () async {
    phone.ready = true;
    var client = connect();
    await client.saveSession(session('ada'));
    online = false;
    await expectLater(BacletPush.of(client).enable(), throwsA(isA<BacletException>()));
    online = true;
    await BacletPush.of(client).enable();
    online = false;
    client = connect();
    await client.restore();
    expect((await BacletPush.of(client).enable()).enabled, isTrue);
  });

  test('explains a build without the plugin, and other systems', () async {
    final client = connect();
    await client.saveSession(session('ada'));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    expect((await BacletPush.of(client).enable()).reason, contains('run it again'));
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect((await BacletPush.of(client).enable()).problem, PushProblem.unsupported);
  });
}

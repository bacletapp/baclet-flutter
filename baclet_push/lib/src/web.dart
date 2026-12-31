import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:web/web.dart';

import 'push.dart';

/// Browsers, with their own push service.
class WebPush implements PushPlatform {
  static void registerWith(Registrar registrar) => PushPlatform.instance = WebPush();

  static const _worker = 'assets/packages/baclet_push/assets/baclet-push.js';

  /// A scope of its own, so that it does not replace Flutter's service worker or yours.
  static const _scope = 'assets/packages/baclet_push/assets/baclet-push/';
  static const _tap = '/baclet-push/tap';

  /// A tap that nobody picked up is old news after this time.
  static const _tapAge = Duration(minutes: 5);

  BacletPush? _push;

  static PushResult _unsupported(String reason) => PushResult.off(PushProblem.unsupported, reason);
  static String _address(String path) => Uri.parse(document.baseURI).resolve(path).toString();

  @override
  Future<PushResult> enable(BacletPush push) async {
    if (!window.isSecureContext) return _unsupported('Browsers allow them only on https addresses, and on localhost.');
    final navigator = window.navigator;
    if (!navigator.has('serviceWorker') || !globalContext.has('PushManager') || !globalContext.has('Notification')) {
      return _unsupported(RegExp('iPhone|iPad').hasMatch(navigator.userAgent)
          ? 'On an iPhone they work only after the person adds the site to the Home Screen and opens it from there. It needs iOS 16.4.'
          : 'This browser has no push notifications.');
    }
    if (Notification.permission == 'default') {
      // Browsers ignore the question, or hide it, unless it answers a click.
      if (navigator.has('userActivation') && !navigator.userActivation.isActive) {
        return const PushResult.off(PushProblem.needsClick, 'A browser asks only after a click. Show a button such as "Turn on notifications" and call enable() from it.');
      }
      await Notification.requestPermission().toDart;
    }
    if (Notification.permission != 'granted') {
      return PushResult.off(
        PushProblem.denied,
        "The person does not allow notifications. They can change it in the browser's settings for this site.",
        canAskAgain: Notification.permission == 'default',
      );
    }
    await push.ready;
    if (_push == null) _listen();
    _push = push;
    await _openWaiting(push);

    final client = push.client;
    final answer = await client.sendAsUser('GET', '/v1/projects/${client.projectId}/push/web') as Map<String, dynamic>;
    final key = base64Url.decode(base64Url.normalize(answer['public_key'] as String));
    final icon = push.options.webIcon;
    // Hash addresses do not reach the server, so a tap opens the app's first page, and onOpen does the rest.
    final worker = Uri.parse(_address(_worker)).replace(queryParameters: {'home': _address(''), if (icon != null) 'icon': _address(icon)});
    final ServiceWorkerRegistration registration;
    try {
      registration = await navigator.serviceWorker.register('$worker'.toJS, RegistrationOptions(scope: _address(_scope))).toDart;
    } catch (error) {
      return _unsupported('The browser could not load $worker. $error');
    }
    await _active(registration);
    var subscription = await registration.pushManager.getSubscription().toDart;
    if (subscription != null && !_same(subscription.options.applicationServerKey?.toDart.asUint8List(), key)) {
      await subscription.unsubscribe().toDart;
      subscription = null;
    }
    try {
      subscription ??= await registration.pushManager
          .subscribe(PushSubscriptionOptionsInit(userVisibleOnly: true, applicationServerKey: Uint8List.fromList(key).toJS))
          .toDart;
    } catch (error) {
      return _unsupported("The browser's push service did not answer. Brave and some company networks turn it off. $error");
    }
    String secret(String name) => base64UrlEncode(subscription!.getKey(name)!.toDart.asUint8List()).replaceAll('=', '');
    await push.register(subscription.endpoint, {
      'platform': 'web',
      'keys': {'p256dh': secret('p256dh'), 'auth': secret('auth')},
      'name': _browser(navigator.userAgent),
    });
    return const PushResult.on();
  }

  void _listen() {
    void onMessage(MessageEvent event) {
      final push = _push;
      final question = event.data.dartify();
      final ports = event.ports.toDart;
      if (push == null || ports.isEmpty || question is! Map || question['message'] is! Map) return;
      final message = _message(question['message'] as Map);
      switch (question['baclet']) {
        case 'open':
          ports.first.postMessage(true.toJS);
          unawaited(push.open(message));
        case 'show':
          unawaited(push.shouldShow(message).then((show) => ports.first.postMessage(show.toJS)));
      }
    }

    window.navigator.serviceWorker
      ..addEventListener('message', onMessage.toJS)
      ..startMessages();
  }

  static RawMessage _message(Map<Object?, Object?> message) => RawMessage(
        id: message['id'] as String?,
        title: message['title'] as String?,
        body: message['body'] as String?,
        data: jsonEncode(message['data'] ?? const <String, Object?>{}),
      );

  /// A tap that opened the site came before any page listened.
  static Future<void> _openWaiting(BacletPush push) async {
    try {
      final cache = await window.caches.open('baclet-push').toDart;
      final kept = await cache.match(_tap.toJS).toDart;
      // Only one of several tabs gets to delete it.
      if (kept == null || !(await cache.delete(_tap.toJS).toDart).toDart) return;
      final tap = jsonDecode((await kept.text().toDart).toDart) as Map<String, dynamic>;
      final at = DateTime.fromMillisecondsSinceEpoch((tap['at'] as num).toInt());
      if (DateTime.now().difference(at) < _tapAge) unawaited(push.open(_message(tap['message'] as Map)));
    } catch (_) {
      // Private windows can have no cache.
    }
  }

  static Future<void> _active(ServiceWorkerRegistration registration) async {
    final worker = registration.installing ?? registration.waiting;
    if (registration.active != null || worker == null) return;
    final done = Completer<void>();
    void changed(Event _) {
      if ((worker.state == 'activated' || worker.state == 'redundant') && !done.isCompleted) done.complete();
    }

    worker.addEventListener('statechange', changed.toJS);
    await done.future;
  }

  static bool _same(Uint8List? a, List<int> b) => a != null && base64Encode(a) == base64Encode(b);

  /// Enough for the owner to tell browsers apart in the dashboard.
  static String _browser(String agent) {
    String first(Map<String, String> names, String other) =>
        names.entries.where((entry) => RegExp(entry.key).hasMatch(agent)).map((entry) => entry.value).firstOrNull ?? other;
    final browser = first(const {
      'Edg': 'Edge',
      'OPR': 'Opera',
      'SamsungBrowser': 'Samsung Internet',
      'Firefox|FxiOS': 'Firefox',
      'Chrome|CriOS': 'Chrome',
      'Safari': 'Safari',
    }, 'Browser');
    final system = first(const {'iPhone|iPad': 'iPhone', 'Android': 'Android', 'Windows': 'Windows', 'Mac OS': 'Mac', 'Linux': 'Linux'}, '');
    return system.isEmpty ? browser : '$browser on $system';
  }

  @override
  Future<void> deleteToken() async {
    final registration = await window.navigator.serviceWorker.getRegistration(_address(_scope)).toDart;
    final subscription = await registration?.pushManager.getSubscription().toDart;
    await subscription?.unsubscribe().toDart;
  }

  @override
  Future<bool> openSettings() async => false;
}

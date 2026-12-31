import 'dart:async';
import 'dart:convert';

import 'package:baclet/baclet.dart';
import 'package:flutter/foundation.dart';

import 'native.dart';

/// A notification, as your app gets it.
class PushNotification {
  const PushNotification({required this.title, required this.body, required this.url, required this.data});

  final String title;
  final String body;

  /// Where the tap leads, such as `/orders/42`. It is `/` when the message has no url.
  final String url;

  /// What your rule or server put into the message.
  final Map<String, dynamic> data;
}

enum PushProblem {
  /// The person said no.
  denied,

  /// Nobody is signed in. Call `enable` after sign-in.
  signedOut,

  /// This app, phone or browser cannot get notifications. [PushResult.reason] says why.
  unsupported,

  /// A website may ask only after a click, so call `enable` from a button.
  needsClick,
}

/// Whether notifications are on, and what to do when they are not.
class PushResult {
  const PushResult.on()
      : problem = null,
        canAskAgain = false,
        reason = '';
  const PushResult.off(PushProblem this.problem, this.reason, {this.canAskAgain = false});

  bool get enabled => problem == null;

  /// Null when notifications are on.
  final PushProblem? problem;

  /// After [PushProblem.denied]: false when the app cannot ask again. Then show a button that calls
  /// `openSettings`.
  final bool canAskAgain;

  /// Why they are off, in words for a developer.
  final String reason;

  @override
  String toString() => enabled ? 'PushResult(on)' : 'PushResult(${problem!.name}: $reason)';
}

extension BacletPushExtension on Baclet {
  /// Push notifications for the person who is signed in.
  BacletPush get push => BacletPush.of(client);
}

class BacletPush {
  BacletPush._(this._client) {
    _client.sessionChanges.listen((session) {
      if (session == null) _ended = _signedOut();
    });
  }

  static final Expando<BacletPush> _made = Expando();

  static BacletPush of(BacletClient client) => _made[client] ??= BacletPush._(client);

  final BacletClient _client;
  PushOptions _options = const PushOptions();
  Future<void> _ended = Future.value();

  /// The person and the token that the server knows.
  String? _registered;
  final Set<String> _opened = {};

  /// Turns on notifications for the person who is signed in on this phone or browser. Call it after
  /// sign-in and each time the app starts. Calling it again is safe.
  ///
  /// [onOpen] runs once for each notification that the person taps, also when the tap started the app.
  /// [shouldShow] decides about one that arrives while the app is open: an open chat can return false for
  /// its own messages. [channelName] is the name in Android's settings, and [webIcon] the picture that a
  /// browser shows. Throws a [BacletException] when the server cannot be reached the first time.
  Future<PushResult> enable({
    void Function(PushNotification notification)? onOpen,
    FutureOr<bool> Function(PushNotification notification)? shouldShow,
    String channelName = 'Notifications',
    String? webIcon = 'icons/Icon-192.png',
  }) async {
    // Nothing is awaited before a browser's question, which has to answer a click.
    if (_client.currentSession == null) {
      return const PushResult.off(PushProblem.signedOut, 'Nobody is signed in. Call enable() after sign-in.');
    }
    _options = PushOptions(onOpen: onOpen, shouldShow: shouldShow, channelName: channelName, webIcon: webIcon);
    final result = await PushPlatform.instance.enable(this);
    if (result.problem == PushProblem.unsupported) debugPrint('Baclet push notifications are off: ${result.reason}');
    return result;
  }

  /// Opens this app's page in the phone's settings. Returns false where there is none, as in a browser.
  Future<bool> openSettings() => PushPlatform.instance.openSettings();

  Future<void> _signedOut() async {
    _registered = null;
    // The session ended without a sign-out, or the sign-out had no connection. A token that stops working
    // is the only way left to keep one person's messages from the next.
    if (await _client.saved('push_token') == null) return;
    await _client.save('push_token', null);
    try {
      await PushPlatform.instance.deleteToken();
    } catch (error) {
      debugPrint('Baclet could not end the push token. $error');
    }
  }
}

class PushOptions {
  const PushOptions({this.onOpen, this.shouldShow, this.channelName = 'Notifications', this.webIcon});

  final void Function(PushNotification notification)? onOpen;
  final FutureOr<bool> Function(PushNotification notification)? shouldShow;
  final String channelName;
  final String? webIcon;
}

/// A notification as a phone or browser hands it over. [data] is JSON text.
class RawMessage {
  const RawMessage({this.id, this.title, this.body, this.data});

  final String? id;
  final String? title;
  final String? body;
  final String? data;

  PushNotification read() {
    var data = <String, dynamic>{};
    try {
      final json = jsonDecode(this.data ?? '{}');
      if (json is Map<String, dynamic>) data = json;
    } on FormatException {
      // Not sent by Baclet. The text still shows.
    }
    final url = data.remove('url');
    return PushNotification(title: title ?? '', body: body ?? '', url: url is String && url.isNotEmpty ? url : '/', data: data);
  }
}

/// What a platform needs to know from [BacletPush].
extension PushInternals on BacletPush {
  BacletClient get client => _client;
  PushOptions get options => _options;

  /// Done when the last person's token is gone.
  Future<void> get ready => _ended;

  Future<bool> shouldShow(RawMessage message) async {
    try {
      return await _options.shouldShow?.call(message.read()) ?? true;
    } catch (error, stack) {
      _report(error, stack, 'shouldShow failed, so the notification is shown');
      return true;
    }
  }

  Future<void> open(RawMessage message) async {
    final id = message.id;
    if (id != null) {
      if (!_opened.add(id)) return;
      // Android gives the same tap again when it brings back an app that it had closed.
      if (await _client.saved('push_opened') == id) return;
      await _client.save('push_opened', id);
    }
    try {
      _options.onOpen?.call(message.read());
    } catch (error, stack) {
      _report(error, stack, 'onOpen failed');
    }
  }

  /// Tells the server about this phone or browser.
  Future<void> register(String token, Map<String, Object?> device) async {
    final session = _client.currentSession;
    if (session == null) return;
    final id = '${session.user.id} $token';
    if (_registered == id) return;
    final known = await _client.saved('push_token') == token;
    // Saved first, so that a sign-out in the meantime removes it too.
    await _client.save('push_token', token);
    try {
      await _client.sendAsUser('POST', '/v1/projects/${_client.projectId}/push/devices', body: {'token': token, ...device});
    } on BacletException catch (error) {
      // The server has it from an earlier start of the app, so being offline now changes nothing.
      if (known && error.status == 0) return;
      rethrow;
    }
    _registered = id;
  }

  void _report(Object error, StackTrace stack, String what) => FlutterError.reportError(
        FlutterErrorDetails(exception: error, stack: stack, library: 'baclet_push', context: ErrorDescription(what)),
      );
}

abstract class PushPlatform {
  static PushPlatform instance = NativePush();

  Future<PushResult> enable(BacletPush push);
  Future<void> deleteToken();
  Future<bool> openSettings();
}

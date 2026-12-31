import 'dart:async';

import 'package:baclet/baclet.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'push.dart';

/// Android and iPhone.
class NativePush implements PushPlatform {
  static const _channel = MethodChannel('baclet_push');

  BacletPush? _push;
  Map<String, Object?> _device = const {};

  @override
  Future<PushResult> enable(BacletPush push) async {
    final android = defaultTargetPlatform == TargetPlatform.android;
    if (!android && defaultTargetPlatform != TargetPlatform.iOS) {
      return const PushResult.off(PushProblem.unsupported, 'They work on Android, on iPhones and in browsers.');
    }
    final Map<String, Object?> info;
    try {
      info = (await _channel.invokeMapMethod<String, Object?>('info'))!;
    } on MissingPluginException {
      return const PushResult.off(PushProblem.unsupported, 'This build has no push notifications yet. Stop the app and run it again, a hot restart is not enough.');
    }
    await push.ready;
    _push = push;
    _device = {'package': info['package'], 'platform': android ? 'android' : 'ios', if (info['name'] != null) 'name': info['name']};
    _channel.setMethodCallHandler(_called);

    try {
      String? token;
      if (android) {
        // Android asks for permission only once there is a channel.
        await _channel.invokeMethod<void>('channel', push.options.channelName);
        token = await _androidToken(push, info);
      }
      final waiting = await _channel.invokeMapMethod<String, Object?>('listen');
      if (waiting != null) unawaited(push.open(_message(waiting)));
      final permission = (await _channel.invokeMapMethod<String, Object?>('permission'))!;
      if (permission['granted'] != true) {
        return PushResult.off(
          PushProblem.denied,
          "The person does not allow notifications. They can turn them on in the phone's settings.",
          canAskAgain: permission['canAskAgain'] == true,
        );
      }
      token ??= await _token();
      await push.register(token, _device);
      return const PushResult.on();
    } on PlatformException catch (error) {
      return PushResult.off(PushProblem.unsupported, error.message ?? error.code);
    }
  }

  Future<String> _androidToken(BacletPush push, Map<String, Object?> info) async {
    if (info['ready'] == true) {
      try {
        return await _token();
      } on PlatformException {
        // The setup on this phone may be out of date, so it is read again once.
      }
    }
    await _channel.invokeMethod<void>('start', await _setup(push.client, info['package'] as String));
    return _token();
  }

  /// What Google needs to know about this app. Baclet has it, so the app needs no google-services.json.
  Future<Map<String, String>> _setup(BacletClient client, String package) async {
    final Object? file;
    try {
      file = await client.send('GET', '/v1/projects/${client.projectId}/push/setup', query: {'package': package});
    } on BacletException catch (error) {
      if (error.status != 404) rethrow;
      throw PlatformException(code: 'no_app', message: '$package is not registered for push notifications. Add it in the Baclet dashboard, under Push.');
    }
    if (file case {'project_info': {'project_number': final String sender, 'project_id': final String project}, 'client': final List<dynamic> apps}) {
      for (final app in apps) {
        if (app
            case {
              'client_info': {'mobilesdk_app_id': final String id, 'android_client_info': {'package_name': final String name}},
              'api_key': [{'current_key': final String key}, ...],
            } when name == package) {
          return {'appId': id, 'apiKey': key, 'projectId': project, 'senderId': sender};
        }
      }
    }
    throw PlatformException(code: 'no_setup', message: 'The setup from Baclet is not for $package.');
  }

  Future<String> _token() async => (await _channel.invokeMethod<String>('token').timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw PlatformException(code: 'no_token', message: 'This phone gave no push token in time. Check its connection.'),
      ))!;

  Future<Object?> _called(MethodCall call) async {
    final push = _push;
    if (push == null) return null;
    switch (call.method) {
      case 'onTap':
        await push.open(_message(call.arguments as Map));
      case 'shouldShow':
        return push.shouldShow(_message(call.arguments as Map));
      case 'onToken':
        if (push.client.currentSession == null || await push.client.saved('push_token') == null) return null;
        try {
          await push.register(call.arguments as String, _device);
        } catch (error) {
          debugPrint('Baclet could not register the new push token. $error');
        }
    }
    return null;
  }

  static RawMessage _message(Map<Object?, Object?> message) => RawMessage(
        id: message['id'] as String?,
        title: message['title'] as String?,
        body: message['body'] as String?,
        data: message['data'] as String?,
      );

  @override
  Future<void> deleteToken() => _channel.invokeMethod<void>('deleteToken');

  @override
  Future<bool> openSettings() async => await _channel.invokeMethod<bool>('openSettings') ?? false;
}

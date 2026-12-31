import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'auth.dart';
import 'client.dart';
import 'database.dart';
import 'error.dart';
import 'functions.dart';
import 'session_store.dart';
import 'storage.dart';

/// Your app's connection to Baclet. Call [initialize] once in `main`, then use [instance].
class Baclet {
  Baclet._(this.client)
      : auth = BacletAuth(
          client,
          openUrl: (url) => launchUrl(url, mode: LaunchMode.externalApplication),
          links: () => AppLinks().uriLinkStream,
        ),
        database = BacletDatabase(client),
        storage = BacletStorage(client),
        functions = BacletFunctions(client);

  final BacletClient client;
  final BacletAuth auth;
  final BacletDatabase database;
  final BacletStorage storage;
  final BacletFunctions functions;

  static const _main = 'DEFAULT';
  static final Map<String, Baclet> _apps = {};

  static Baclet get instance => app(_main);

  /// A connection that was made with a name, for apps that use several projects.
  static Baclet app(String name) =>
      _apps[name] ?? (throw const BacletException('Call Baclet.initialize() before using Baclet.'));

  /// With [offline], live lists show saved rows without a connection, and changes wait on the device until
  /// they can be sent. Give a [name] only to connect to more than one project.
  static Future<Baclet> initialize({
    required String apiUrl,
    required String publishableKey,
    String? storageBucket,
    SessionStore? store,
    http.Client? httpClient,
    bool offline = false,
    String name = _main,
  }) async {
    final existing = _apps[name];
    if (existing != null) return existing;
    WidgetsFlutterBinding.ensureInitialized();
    final client = BacletClient(
      apiUrl: apiUrl,
      publishableKey: publishableKey,
      storageBucket: storageBucket,
      store: store ?? _PreferencesStore(),
      httpClient: httpClient,
      offline: offline,
    );
    await client.restore();
    final waiting = client.offline;
    if (waiting != null) {
      // Changes from before the app was closed go out now, and again whenever somebody comes back to it.
      unawaited(waiting.flush());
      AppLifecycleListener(onResume: () => unawaited(waiting.flush()));
    }
    return _apps[name] = Baclet._(client);
  }
}

class _PreferencesStore implements SessionStore {
  final SharedPreferencesAsync _preferences = SharedPreferencesAsync();

  @override
  Future<String?> read(String key) => _preferences.getString(key);

  @override
  Future<void> write(String key, String value) => _preferences.setString(key, value);

  @override
  Future<void> delete(String key) => _preferences.remove(key);
}

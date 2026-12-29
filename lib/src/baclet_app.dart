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

  static Baclet? _instance;

  static Baclet get instance {
    final app = _instance;
    if (app == null) throw const BacletException('Call Baclet.initialize() before using Baclet.');
    return app;
  }

  static Future<Baclet> initialize({
    required String apiUrl,
    required String publishableKey,
    String? storageBucket,
    SessionStore? store,
    http.Client? httpClient,
  }) async {
    final existing = _instance;
    if (existing != null) return existing;
    WidgetsFlutterBinding.ensureInitialized();
    final client = BacletClient(
      apiUrl: apiUrl,
      publishableKey: publishableKey,
      storageBucket: storageBucket,
      store: store ?? _PreferencesStore(),
      httpClient: httpClient,
    );
    await client.restore();
    return _instance = Baclet._(client);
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

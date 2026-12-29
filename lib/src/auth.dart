import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'client.dart';
import 'error.dart';
import 'models.dart';

/// Services people can sign in with. Turn each one on in the dashboard first.
enum AuthProvider { google, apple, facebook, github, microsoft, twitter, yahoo, oidc }

/// Opens a sign-in page in the browser.
typedef UrlOpener = Future<bool> Function(Uri url);

const _reasons = {
  'access_denied': 'Sign-in was cancelled.',
  'account_exists': 'An account with this email already exists. Sign in the way you did before.',
  'email_not_verified': 'Verify your email with this provider first, then try again.',
  'registration_disabled': 'New accounts are not open right now.',
  'user_disabled': 'This account is turned off.',
};

class BacletAuth {
  BacletAuth(this._client, {required UrlOpener openUrl, required Stream<Uri> Function() links})
      : _openUrl = openUrl,
        _links = links;

  final BacletClient _client;
  final UrlOpener _openUrl;
  final Stream<Uri> Function() _links;

  String get _base => '/v1/auth/${_client.projectId}';

  BacletUser? get currentUser => _client.currentSession?.user;

  /// The current user right away, then every change. Null means signed out.
  Stream<BacletUser?> authStateChanges() {
    late final StreamController<BacletUser?> controller;
    StreamSubscription<BacletSession?>? changes;
    controller = StreamController(
      onListen: () {
        controller.add(currentUser);
        changes = _client.sessionChanges.listen((session) => controller.add(session?.user));
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }

  Future<BacletUser> _signIn(String path, [Object? body]) async {
    final json = await _client.send('POST', '$_base$path', body: body);
    return (await _client.saveSession(json as Map<String, dynamic>)).user;
  }

  Future<BacletUser> createUserWithEmailAndPassword({required String email, required String password, String? displayName}) {
    final name = displayName?.trim() ?? '';
    return _signIn('/signup', {
      'email': email,
      'password': password,
      'full_name': name.isNotEmpty ? name : email.split('@').first,
    });
  }

  Future<BacletUser> signInWithEmailAndPassword({required String email, required String password}) =>
      _signIn('/login', {'email': email, 'password': password});

  Future<BacletUser> signInAnonymously() => _signIn('/anonymous');

  /// Texts a sign-in code to a number such as +2348012345678.
  Future<void> sendPhoneCode(String phone) => _client.send('POST', '$_base/phone/start', body: {'phone': phone});

  Future<BacletUser> signInWithPhone({required String phone, required String code}) =>
      _signIn('/phone/verify', {'phone': phone, 'code': code});

  /// Signs in with Google, Apple, GitHub and others in the phone's browser.
  ///
  /// [redirectTo] must open your app, such as `com.example.shop://callback`, and must be
  /// one of the project's allowed redirect URLs.
  Future<BacletUser> signInWithProvider(
    AuthProvider provider, {
    required String redirectTo,
    Duration timeout = const Duration(minutes: 5),
  }) async {
    final verifier = _randomText();
    final challenge = base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');
    final json = await _client.send('GET', '$_base/providers/${provider.name}/url', query: {
      'redirect_to': redirectTo,
      'code_challenge': challenge,
    });
    final target = Uri.parse(redirectTo);
    final answer = Completer<Uri>();
    // Listen before the browser opens, so a quick return is not missed.
    final links = _links().listen((link) {
      final matches = link.scheme == target.scheme && link.host == target.host && link.path == target.path;
      if (matches && link.fragment.contains('auth=') && !answer.isCompleted) answer.complete(link);
    });
    try {
      if (!await _openUrl(Uri.parse((json as Map<String, dynamic>)['url'] as String))) {
        throw const BacletException('The sign-in page could not be opened.');
      }
      final link = await answer.future.timeout(
        timeout,
        onTimeout: () => throw const BacletException('Sign-in was not finished in time.', reason: 'timeout'),
      );
      final result = Uri.splitQueryString(link.fragment);
      final code = result['code'];
      if (result['auth'] != 'success' || code == null) {
        final reason = result['reason'] ?? 'sign_in_failed';
        throw BacletException(_reasons[reason] ?? 'Sign-in did not finish.', status: 400, reason: reason);
      }
      return await _signIn('/exchange', {'code': code, 'code_verifier': verifier});
    } finally {
      await links.cancel();
    }
  }

  static String _randomText() {
    final random = Random.secure();
    return base64Url.encode(List.generate(32, (_) => random.nextInt(256))).replaceAll('=', '');
  }

  Future<void> sendPasswordResetEmail(String email) =>
      _client.send('POST', '$_base/forgot-password', body: {'email': email});

  Future<void> sendEmailVerification(String email) =>
      _client.send('POST', '$_base/resend-verification', body: {'email': email});

  /// A valid access token for your own server, or null when signed out.
  Future<String?> getIdToken() async => (await _client.getSession())?.accessToken;

  /// Signs out on this device, even when the server cannot be reached.
  Future<void> signOut() async {
    final session = _client.currentSession;
    if (session == null) return;
    try {
      await _client.send('POST', '$_base/logout',
          body: {'refresh_token': session.refreshToken}, accessToken: session.accessToken);
    } on BacletException {
      // The session still ends here. The server drops it when it expires.
    } finally {
      await _client.clearSession();
    }
  }
}

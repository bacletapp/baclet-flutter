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

  /// What people can sign in with in this project, as set in the dashboard.
  Future<BacletCapabilities> capabilities() async =>
      BacletCapabilities.fromJson(await _client.send('GET', '/v1/projects/${_client.projectId}/auth/capabilities') as Map<String, dynamic>);

  /// Reads the signed-in user from the server again, for example after the email was verified.
  /// Returns null when nobody is signed in anymore.
  Future<BacletUser?> reloadUser() async {
    if (_client.currentSession == null) return null;
    try {
      final json = await _client.sendAsUser('GET', '$_base/me') as Map<String, dynamic>;
      return await _client.saveUser(json['user'] as Map<String, dynamic>);
    } on BacletException catch (error) {
      if (error.status != 401) rethrow;
      await _client.clearSession();
      return null;
    }
  }

  /// Signs in with Google, Apple, GitHub and others in the phone's browser.
  ///
  /// [redirectTo] must open your app, such as `com.example.shop://callback`, and must be
  /// one of the project's allowed redirect URLs.
  Future<BacletUser> signInWithProvider(
    AuthProvider provider, {
    required String redirectTo,
    Duration timeout = const Duration(minutes: 5),
  }) async {
    final (page, verifier) = await _signInPage(provider, redirectTo);
    final target = Uri.parse(redirectTo);
    final answer = Completer<Uri>();
    // Listen before the browser opens, so a quick return is not missed.
    final links = _links().listen((link) {
      final matches = link.scheme == target.scheme && link.host == target.host && link.path == target.path;
      if (matches && link.fragment.contains('auth=') && !answer.isCompleted) answer.complete(link);
    });
    try {
      if (!await _openUrl(page)) {
        throw const BacletException('The sign-in page could not be opened.');
      }
      final link = await answer.future.timeout(
        timeout,
        onTimeout: () => throw const BacletException('Sign-in was not finished in time.', reason: 'timeout'),
      );
      return await _finish(link, verifier);
    } finally {
      await links.cancel();
    }
  }

  Future<(Uri, String)> _signInPage(AuthProvider provider, String redirectTo) async {
    final verifier = _randomText();
    final challenge = base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');
    final json = await _client.send('GET', '$_base/providers/${provider.name}/url', query: {
      'redirect_to': redirectTo,
      'code_challenge': challenge,
    }) as Map<String, dynamic>;
    return (Uri.parse(json['url'] as String), verifier);
  }

  /// Swaps the one-time code in the address for a session.
  Future<BacletUser> _finish(Uri link, String verifier) {
    final result = Uri.splitQueryString(link.fragment);
    final code = result['code'];
    if (result['auth'] != 'success' || code == null) {
      final reason = result['reason'] ?? 'sign_in_failed';
      throw BacletException(_reasons[reason] ?? 'Sign-in did not finish.', status: 400, reason: reason);
    }
    return _signIn('/exchange', {'code': code, 'code_verifier': verifier});
  }

  /// The address of a provider's sign-in page, for a website that opens it itself. The person comes back
  /// to [redirectTo], where [handleRedirect] finishes the sign-in. In an app, use [signInWithProvider].
  Future<Uri> getSignInUrl(AuthProvider provider, {required String redirectTo}) async {
    final (page, verifier) = await _signInPage(provider, redirectTo);
    await _client.save('oauth_verifier', verifier);
    return page;
  }

  /// Finishes a sign-in that started with [getSignInUrl]. Call it when your website starts. Returns null
  /// when the address holds no sign-in.
  Future<BacletUser?> handleRedirect([Uri? address]) async {
    final link = address ?? Uri.base;
    if (!link.fragment.contains('auth=')) return null;
    final verifier = await _client.saved('oauth_verifier');
    if (verifier == null) return null;
    await _client.save('oauth_verifier', null);
    return _finish(link, verifier);
  }

  static String _randomText() {
    final random = Random.secure();
    return base64Url.encode(List.generate(32, (_) => random.nextInt(256))).replaceAll('=', '');
  }

  Future<void> sendPasswordResetEmail(String email) =>
      _client.send('POST', '$_base/forgot-password', body: {'email': email});

  Future<void> sendEmailVerification(String email) =>
      _client.send('POST', '$_base/resend-verification', body: {'email': email});

  /// Confirms an email address with the token from the email.
  Future<void> verifyEmail(String token) => _client.send('POST', '$_base/verify-email', body: {'token': token});

  /// Sets a new password with the token from the email.
  Future<void> resetPassword({required String token, required String password}) =>
      _client.send('POST', '$_base/reset-password', body: {'token': token, 'password': password});

  /// A valid access token for your own server, or null when signed out.
  Future<String?> getIdToken() async => (await _client.getSession())?.accessToken;

  /// Changes the signed-in person's name or picture. An empty [avatarUrl] removes the picture.
  Future<BacletUser?> updateProfile({String? displayName, String? avatarUrl}) async {
    final json = await _client.sendAsUser('PATCH', '$_base/me', body: {
      if (displayName != null) 'display_name': displayName,
      if (avatarUrl != null) 'avatar_url': avatarUrl,
    }) as Map<String, dynamic>;
    return _client.saveUser(json['user'] as Map<String, dynamic>);
  }

  /// Changes the signed-in person's password. Their other devices are signed out.
  Future<void> changePassword({required String currentPassword, required String newPassword}) =>
      _client.sendAsUser('POST', '$_base/change-password', body: {'current_password': currentPassword, 'new_password': newPassword});

  /// Deletes the signed-in person's account and signs them out. App stores ask for a way to do this in
  /// the app. Pass the [password] if the account has one. Rows and files stay, so remove what is theirs first.
  Future<void> deleteAccount({String? password}) async {
    await _client.sendAsUser('POST', '$_base/delete-account', body: {if (password != null) 'password': password});
    await _client.save('push_token', null);
    await _client.clearSession();
  }

  /// Signs out on this device, even when the server cannot be reached.
  Future<void> signOut() async {
    if (_client.currentSession == null) return;
    await _forgetPhone();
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

  /// Stops this person's notifications on this phone, while the session still allows it.
  Future<void> _forgetPhone() async {
    final token = await _client.saved('push_token');
    if (token == null) return;
    try {
      // A slow connection must not keep a person signed in.
      await _client
          .sendAsUser('DELETE', '/v1/projects/${_client.projectId}/push/devices', body: {'token': token})
          .timeout(const Duration(seconds: 4));
      await _client.save('push_token', null);
    } on Exception {
      // baclet_push ends the token on the phone instead.
    }
  }
}

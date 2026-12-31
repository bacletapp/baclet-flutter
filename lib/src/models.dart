/// A person signed in to your app.
class BacletUser {
  const BacletUser({
    required this.id,
    required this.displayName,
    required this.status,
    this.email,
    this.phone,
    this.avatarUrl,
    this.emailVerified = false,
    this.phoneVerified = false,
    this.role,
  });

  factory BacletUser.fromJson(Map<String, dynamic> json) => BacletUser(
        id: json['id'] as String,
        displayName: json['display_name'] as String? ?? '',
        status: json['status'] as String? ?? 'active',
        email: json['email'] as String?,
        phone: json['phone'] as String?,
        avatarUrl: json['avatar_url'] as String?,
        emailVerified: json['email_verified_at'] != null,
        phoneVerified: json['phone_verified_at'] != null,
        role: json['role'] as String?,
      );

  final String id;
  final String displayName;
  final String status;
  final String? email;
  final String? phone;
  final String? avatarUrl;
  final bool emailVerified;
  final bool phoneVerified;

  /// `admin` for the people who run the app. You choose them in the dashboard.
  final String? role;

  bool get isAdmin => role == 'admin';

  bool get isAnonymous => status == 'anonymous';
}

/// A signed-in user and the tokens that prove it.
class BacletSession {
  const BacletSession({
    required this.user,
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.userJson,
  });

  factory BacletSession.fromJson(Map<String, dynamic> json) {
    final tokens = json['tokens'] as Map<String, dynamic>;
    final user = json['user'] as Map<String, dynamic>;
    final saved = json['expires_at'] as int?;
    return BacletSession(
      user: BacletUser.fromJson(user),
      accessToken: tokens['access_token'] as String,
      refreshToken: tokens['refresh_token'] as String,
      expiresAt: saved != null
          ? DateTime.fromMillisecondsSinceEpoch(saved)
          : DateTime.now().add(Duration(seconds: (tokens['expires_in'] as num).toInt())),
      userJson: user,
    );
  }

  final BacletUser user;
  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  /// The user exactly as the server sent it.
  final Map<String, dynamic> userJson;

  /// True from one minute before the access token ends.
  bool get isStale => DateTime.now().isAfter(expiresAt.subtract(const Duration(minutes: 1)));

  Map<String, dynamic> toJson() => {
        'user': userJson,
        'tokens': {'access_token': accessToken, 'refresh_token': refreshToken},
        'expires_at': expiresAt.millisecondsSinceEpoch,
      };
}

/// What people can sign in with.
class BacletCapabilities {
  const BacletCapabilities({required this.providers});

  factory BacletCapabilities.fromJson(Map<String, dynamic> json) =>
      BacletCapabilities(providers: {...(json['providers'] as List? ?? const []).cast<String>()});

  /// Names such as `email`, `phone`, `anonymous` and `google`.
  final Set<String> providers;

  bool has(String provider) => providers.contains(provider);
}

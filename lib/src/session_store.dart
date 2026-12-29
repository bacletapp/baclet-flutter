/// Where the session is kept between launches. Implement it with
/// `flutter_secure_storage` to keep tokens in the Keychain or Keystore.
abstract interface class SessionStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Forgets everything when the app closes. Useful in tests.
class MemorySessionStore implements SessionStore {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async => _values[key] = value;

  @override
  Future<void> delete(String key) async => _values.remove(key);
}

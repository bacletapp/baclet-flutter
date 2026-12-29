/// A request that Baclet refused, or that could not be sent.
class BacletException implements Exception {
  const BacletException(this.message, {this.status = 0, this.reason});

  final String message;

  /// The HTTP status, or 0 when there was no answer.
  final int status;

  /// Why a provider sign-in failed, such as `account_exists`.
  final String? reason;

  /// True when the server refused the session itself, rather than failing to answer.
  bool get isRejected => status == 401 || status == 403;

  @override
  String toString() => 'BacletException($status): $message';
}

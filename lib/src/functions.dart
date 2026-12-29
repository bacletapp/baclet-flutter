import 'client.dart';

class BacletFunctions {
  BacletFunctions(this._client);

  final BacletClient _client;

  /// Runs one of your backend functions by name, as the signed-in user, and returns its result.
  Future<T> call<T>(String name, [Object? data]) async {
    final json = await _client.sendAsUser(
      'POST',
      '/v1/projects/${_client.projectId}/functions/${Uri.encodeComponent(name)}',
      body: {'data': data},
    );
    return (json as Map<String, dynamic>)['result'] as T;
  }
}

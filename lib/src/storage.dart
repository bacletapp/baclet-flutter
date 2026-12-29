import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'client.dart';
import 'error.dart';

class BacletStorage {
  BacletStorage(this._client);

  final BacletClient _client;

  /// A file, such as `avatars/ada.png`.
  BacletFile ref(String path, {String? bucket}) {
    final name = bucket ?? _client.storageBucket;
    if (name == null || name.isEmpty) {
      throw const BacletException('Pass storageBucket to Baclet.initialize, or bucket to ref().');
    }
    return BacletFile._(_client, name, path.replaceAll(RegExp(r'^/+|/+$'), ''));
  }
}

class BacletFile {
  const BacletFile._(this._client, this.bucket, this.path);

  final BacletClient _client;
  final String bucket;
  final String path;

  String get _base => '/v1/projects/${_client.projectId}/storage';

  /// Uploads a file. Files are private unless [isPublic] is true.
  Future<void> putData(Uint8List data, {String contentType = 'application/octet-stream', bool isPublic = false}) async {
    final upload = await _client.sendAsUser('POST', '$_base/uploads', body: {
      'bucket': bucket,
      'key': path,
      'size_bytes': data.length,
      'content_type': contentType,
      'visibility': isPublic ? 'public' : 'private',
    }) as Map<String, dynamic>;
    final target = Uri.parse(upload['upload_url'] as String);
    final method = upload['method'] as String;
    final fields = upload['fields'] as Map<String, dynamic>?;
    final http.BaseRequest request;
    if (fields != null) {
      request = http.MultipartRequest(method, target)
        ..fields.addAll(fields.map((key, value) => MapEntry(key, '$value')))
        ..files.add(http.MultipartFile.fromBytes('file', data, filename: path.split('/').last));
    } else {
      final headers = upload['headers'] as Map<String, dynamic>? ?? const {};
      request = http.Request(method, target)
        ..headers.addAll(headers.map((key, value) => MapEntry(key, '$value')))
        ..bodyBytes = data;
    }
    final http.Response response;
    try {
      response = await http.Response.fromStream(await _client.http_.send(request));
    } on Exception catch (error) {
      throw BacletException('The upload could not be sent: $error');
    }
    if (response.statusCode >= 300) {
      throw BacletException('The storage provider refused the upload.', status: response.statusCode);
    }
    await _client.sendAsUser('POST', '$_base/uploads/complete', body: {'token': upload['token']});
  }

  /// A link to the file. Links to private files stop working after [expiresIn].
  Future<String> getDownloadURL({Duration? expiresIn}) async {
    final json = await _client.sendAsUser('GET', '$_base/objects', query: {
      'bucket': bucket,
      'key': path,
      if (expiresIn != null) 'expires_in': '${expiresIn.inSeconds}',
    });
    return (json as Map<String, dynamic>)['url'] as String;
  }

  Future<void> delete() => _client.sendAsUser('DELETE', '$_base/objects', query: {'bucket': bucket, 'key': path});
}

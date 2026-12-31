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
    return BacletFile._(this, name, path.replaceAll(RegExp(r'^/+|/+$'), ''));
  }

  /// The files whose path starts with [prefix], such as `avatars/`. Pass [BacletFilePage.nextCursor]
  /// as [cursor] for the next page.
  Future<BacletFilePage> list({String? prefix, String? cursor, int? limit, String? bucket}) async {
    final name = ref('', bucket: bucket).bucket;
    final json = await _client.sendAsUser('GET', '/v1/projects/${_client.projectId}/storage/objects/list', query: {
      'bucket': name,
      if (prefix != null && prefix.isNotEmpty) 'prefix': prefix,
      if (cursor != null) 'cursor': cursor,
      if (limit != null) 'limit': '$limit',
    }) as Map<String, dynamic>;
    final next = json['next_cursor'] as String?;
    return BacletFilePage(
      files: [for (final file in json['objects'] as List) BacletFileInfo.fromJson(file as Map<String, dynamic>)],
      nextCursor: next == null || next.isEmpty ? null : next,
    );
  }

  /// Links to private files, so that a list of pictures does not ask for each one again and again.
  final Map<String, (DateTime, String)> _links = {};
}

class BacletFilePage {
  const BacletFilePage({required this.files, this.nextCursor});

  final List<BacletFileInfo> files;

  /// Null on the last page.
  final String? nextCursor;
}

/// What Baclet knows about a file.
class BacletFileInfo {
  const BacletFileInfo({
    required this.path,
    required this.size,
    required this.isPublic,
    this.contentType,
    this.ownerId,
    this.etag,
  });

  factory BacletFileInfo.fromJson(Map<String, dynamic> json) => BacletFileInfo(
        path: json['key'] as String,
        size: (json['size_bytes'] as num? ?? 0).toInt(),
        isPublic: json['visibility'] == 'public',
        contentType: json['content_type'] as String?,
        ownerId: json['owner_user_id'] as String?,
        etag: json['etag'] as String?,
      );

  final String path;

  /// In bytes.
  final int size;
  final bool isPublic;
  final String? contentType;
  final String? ownerId;
  final String? etag;
}

class BacletFile {
  const BacletFile._(this._storage, this.bucket, this.path);

  final BacletStorage _storage;
  final String bucket;
  final String path;

  BacletClient get _client => _storage._client;
  String get _base => '/v1/projects/${_client.projectId}/storage';

  /// Uploads a file. Files are private unless [isPublic] is true.
  Future<BacletFileInfo> putData(Uint8List data, {String contentType = 'application/octet-stream', bool isPublic = false}) async {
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
    _forgetLinks();
    return BacletFileInfo.fromJson(
      await _client.sendAsUser('POST', '$_base/uploads/complete', body: {'token': upload['token']}) as Map<String, dynamic>,
    );
  }

  /// A link to the file. Links to private files stop working after [expiresIn].
  Future<String> getDownloadURL({Duration? expiresIn}) async {
    final id = '${_client.currentSession?.user.id}|$bucket|$path|${expiresIn?.inSeconds}';
    final kept = _storage._links[id];
    if (kept != null && DateTime.now().isBefore(kept.$1)) return kept.$2;
    final json = await _client.sendAsUser('GET', '$_base/objects', query: {
      'bucket': bucket,
      'key': path,
      if (expiresIn != null) 'expires_in': '${expiresIn.inSeconds}',
    }) as Map<String, dynamic>;
    final url = json['url'] as String;
    final ends = DateTime.tryParse(json['expires_at'] as String? ?? '');
    if (ends != null) {
      final soon = DateTime.now().add(const Duration(minutes: 5));
      final safe = ends.subtract(const Duration(minutes: 1));
      if (_storage._links.length >= 500) _storage._links.clear();
      _storage._links[id] = (safe.isBefore(soon) ? safe : soon, url);
    }
    return url;
  }

  /// The file's size, type and owner.
  Future<BacletFileInfo> getInfo() async => BacletFileInfo.fromJson(
        await _client.sendAsUser('GET', '$_base/objects/info', query: {'bucket': bucket, 'key': path}) as Map<String, dynamic>,
      );

  /// Copies the file inside its bucket.
  Future<BacletFileInfo> copyTo(String path) => _transfer('copy', path);

  /// Moves or renames the file inside its bucket.
  Future<BacletFileInfo> moveTo(String path) => _transfer('move', path);

  Future<BacletFileInfo> _transfer(String action, String to) async {
    final json = await _client.sendAsUser('POST', '$_base/objects/$action',
        body: {'bucket': bucket, 'from': path, 'to': to.replaceAll(RegExp(r'^/+|/+$'), '')});
    _forgetLinks();
    return BacletFileInfo.fromJson(json as Map<String, dynamic>);
  }

  Future<void> delete() async {
    await _client.sendAsUser('DELETE', '$_base/objects', query: {'bucket': bucket, 'key': path});
    _forgetLinks();
  }

  void _forgetLinks() => _storage._links.removeWhere((id, _) => id.contains('|$bucket|'));
}

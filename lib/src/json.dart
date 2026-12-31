import 'dart:convert';
import 'dart:math';

typedef Json = Map<String, dynamic>;

/// Dates become text that the server reads as a time.
Object? _encodeSpecial(Object? value) => value is DateTime ? value.toUtc().toIso8601String() : (value as dynamic).toJson();

String encodeJson(Object? value) => jsonEncode(value, toEncodable: _encodeSpecial);

/// A copy with only what JSON has.
Json plainJson(Json value) => jsonDecode(encodeJson(value)) as Json;

/// A new random UUID.
String newKey() {
  final random = Random.secure();
  final bytes = List.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

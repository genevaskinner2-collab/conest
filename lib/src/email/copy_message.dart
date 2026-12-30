import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'carrier_mail.dart' show isPlausibleMailAddress;

/// One already sealed block between two personal mailboxes. The ordinary
/// carrier searches for multipart/encrypted. This message never carries a
/// carrier frame, a filename, a file key or a transfer identifier.
final class MailCopyMessage {
  MailCopyMessage({
    required this.from,
    required this.to,
    required String object,
    required this.length,
  }) : messageId = '<$object@${from.split('@').last}>' {
    if (!isPlausibleMailAddress(from) ||
        !isPlausibleMailAddress(to) ||
        from == to ||
        !validObject(object) ||
        length <= 16 ||
        length > 128 * 1024 + 16) {
      throw const FormatException('Invalid mail copy.');
    }
  }

  static const headerLimit = 16 * 1024;
  final String from;
  final String to;
  final String messageId;
  final int length;

  static String newObject() {
    final random = Random.secure();
    return base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
  }

  static bool validObject(String value) =>
      value.length == 32 && RegExp(r'^[A-Za-z0-9_-]{32}$').hasMatch(value);

  int get _encoded => ((length + 2) ~/ 3) * 4;
  int get maxBytes => headerLimit + _encoded + ((_encoded + 75) ~/ 76) * 2;

  Map<String, String> get _headers => {
    'from': '<$from>',
    'to': '<$to>',
    'message-id': messageId,
    'mime-version': '1.0',
    'content-type': 'application/octet-stream',
    'content-transfer-encoding': 'base64',
  };

  Future<Uint8List> encode(Uint8List sealed, DateTime date) async {
    if (sealed.length != length) {
      throw const FormatException('Wrong mail size.');
    }
    return length < 16384
        ? _encode(sealed, date)
        : Isolate.run(() => _encode(sealed, date));
  }

  Uint8List _encode(Uint8List sealed, DateTime date) {
    final headers = _headers;
    final result = StringBuffer()
      ..write(
        'Date: ${HttpDate.format(date.toUtc()).replaceFirst(" GMT", " +0000")}\r\n',
      );
    for (final entry in headers.entries) {
      result.write('${entry.key}: ${entry.value}\r\n');
    }
    final encoded = base64.encode(sealed);
    for (var start = 0; start < encoded.length; start += 76) {
      result
        ..write('\r\n')
        ..write(encoded.substring(start, min(start + 76, encoded.length)));
    }
    return ascii.encode(result.toString());
  }

  /// Mail servers can prepend trace headers. Each identifying field must
  /// occur exactly once, with its entire value on one line.
  bool matchesHeaders(Uint8List bytes) {
    if (bytes.length > headerLimit) return false;
    final text = latin1.decode(bytes);
    if (text.indexOf('\r\n\r\n') != text.length - 4 || text.length < 4) {
      return false;
    }
    final required = _headers;
    final seen = <String>{};
    var identifying = false;
    for (final line in text.substring(0, text.length - 4).split('\r\n')) {
      if (line.startsWith(' ') || line.startsWith('\t')) {
        if (identifying) return false;
        continue;
      }
      final separator = line.indexOf(':');
      if (separator <= 0) return false;
      final name = line.substring(0, separator).toLowerCase();
      final expected = required[name];
      identifying = expected != null;
      if (expected == null) continue;
      final value = line.substring(separator + 1).trim();
      if (!seen.add(name) ||
          (name.startsWith('content-') ? value.toLowerCase() : value) !=
              expected) {
        return false;
      }
    }
    return seen.length == required.length;
  }

  Future<Uint8List?> decode(Uint8List raw) async {
    if (raw.length > maxBytes || raw.length < _encoded) return null;
    return length < 16384 ? _decode(raw) : Isolate.run(() => _decode(raw));
  }

  Uint8List? _decode(Uint8List raw) {
    final text = latin1.decode(raw);
    final end = text.indexOf('\r\n\r\n');
    if (end < 0 || !matchesHeaders(Uint8List.sublistView(raw, 0, end + 4))) {
      return null;
    }
    final encoded = text.substring(end + 4).replaceAll('\r\n', '');
    if (encoded.length != _encoded) return null;
    try {
      final value = base64.decode(encoded);
      return value.length == length && base64.encode(value) == encoded
          ? value
          : null;
    } on FormatException {
      return null;
    }
  }
}

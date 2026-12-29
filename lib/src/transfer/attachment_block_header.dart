import 'dart:convert';
import 'dart:typed_data';

import '../models.dart' show AttachmentDescriptor;

/// Non-secret v2 framing shared only by the active transfer. Each worker
/// handoff gets its own bytes. Neither a key nor the descriptor is retained.
final class AttachmentBlockHeader {
  AttachmentBlockHeader(AttachmentDescriptor file)
    : _prefix = utf8.encode(
        jsonEncode(<String, Object>{
          'version': 2,
          'attachmentId': file.id,
          'fileHashBase64': file.fileHashBase64,
          'sizeBytes': file.sizeBytes,
          'blockSize': file.chunkSize,
        }),
      ),
      _nonce = base64Decode(file.noncePrefixBase64) {
    if (_nonce.length != 16) {
      throw const FormatException('Attachment v2 nonce geometry is invalid.');
    }
  }

  final Uint8List _prefix;
  final Uint8List _nonce;

  Uint8List nonce(int index) {
    if (index < 0) {
      throw const FormatException('Attachment v2 nonce geometry is invalid.');
    }
    final value = Uint8List(24)..setRange(0, 16, _nonce);
    ByteData.sublistView(value).setUint64(16, index, Endian.big);
    return value;
  }

  Uint8List associatedData(int index, int plaintextLength) {
    // Keep jsonEncode's escaping, order and UTF-8 bytes for every string.
    // Replace only the final closing brace with the two decimal fields.
    final end = _prefix.length - 1;
    final tail = ',"index":$index,"plaintextLength":$plaintextLength}';
    return Uint8List(end + tail.length)
      ..setRange(0, end, _prefix)
      ..setAll(end, tail.codeUnits);
  }
}

import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../native_attachment_crypto.dart';

/// One lowercase SHA-256 name for the sealed bytes on all providers.
/// Old native builds without piece hashing retain the same names.
abstract final class ProviderDigest {
  static const inlineLimit = 64 * 1024;
  static final _native = NativeAttachmentCrypto.tryCreate();

  static String name(Uint8List bytes) {
    if (bytes.length > inlineLimit && bytes.length <= 4 * 1024 * 1024) {
      final digest = _native?.hashPiece(bytes);
      if (digest != null) return Digest(digest).toString();
    }
    return sha256.convert(bytes).toString();
  }

  /// Transfer only this piece even when it is a view into a larger file.
  /// The calling session keeps its own verified snapshot for the handoff.
  static Future<String> onWorker(Uint8List bytes) {
    final piece = TransferableTypedData.fromList([bytes]);
    return Isolate.run(() => name(piece.materialize().asUint8List()));
  }
}

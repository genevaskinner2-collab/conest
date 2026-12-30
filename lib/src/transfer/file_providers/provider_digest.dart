import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../native_attachment_crypto.dart';
import 'provider.dart';

/// One lowercase SHA-256 name for the sealed bytes on all providers.
/// Old native builds without piece hashing retain the same names.
abstract final class ProviderDigest {
  static const inlineLimit = 64 * 1024;
  static final _native = NativeAttachmentCrypto.tryCreate();

  static String name(Uint8List bytes) {
    if (bytes.length > inlineLimit &&
        bytes.length <= ProviderDescriptor.maxBytes) {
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

  /// Own the bytes before yielding. The worker returns its verified copy
  /// on exit, avoiding a second full copy on the caller's isolate.
  static Future<Uint8List?> verifiedSnapshot(Uint8List bytes, String digest) {
    if (bytes.isEmpty || bytes.length > ProviderDescriptor.maxBytes) {
      return Future.value(null);
    }
    if (bytes.length <= inlineLimit) {
      final copy = Uint8List.fromList(bytes);
      return Future.value(
        name(copy) == digest ? copy.asUnmodifiableView() : null,
      );
    }
    final snapshot = TransferableTypedData.fromList([bytes]);
    return Isolate.run(() {
      final data = snapshot.materialize().asUint8List();
      return name(data) == digest ? data.asUnmodifiableView() : null;
    });
  }

  /// Verify an ordered object in one worker turn, without starting a new
  /// isolate or copying the complete object for each position.
  static Future<bool> matchesPieces(
    Uint8List bytes,
    String objectDigest,
    List<({int length, String digest})> parts,
  ) {
    if (bytes.isEmpty ||
        bytes.length > ProviderDescriptor.maxBytes ||
        parts.isEmpty ||
        parts.length > 32) {
      return Future.value(false);
    }
    final snapshot = TransferableTypedData.fromList([bytes]);
    return Isolate.run(() {
      final data = snapshot.materialize().asUint8List();
      if (name(data) != objectDigest) return false;
      var offset = 0;
      for (final part in parts) {
        if (part.length < 1 || part.length > data.length - offset) return false;
        final end = offset + part.length;
        if (name(Uint8List.sublistView(data, offset, end)) != part.digest) {
          return false;
        }
        offset = end;
      }
      return offset == data.length;
    });
  }
}

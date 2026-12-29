import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/owned_piece.dart';
import 'package:conest/src/transfer/file_providers/provider_digest.dart';
import 'package:conest/src/transfer/relay_blobs.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('relay, local and worker digest the same sealed slice', () async {
    final backing = Uint8List(512 * 1024);
    for (var i = 0; i < backing.length; i++) {
      backing[i] = (i * 13 + 19) & 255;
    }
    for (final length in [1, 65536, 65537, 131088]) {
      final piece = Uint8List.sublistView(backing, 127, 127 + length);
      final expected = sha256.convert(piece).toString();
      expect(blobHashOf(piece), expected);
      expect(await PieceAttempt.digest(piece), expected);
      expect(isBlobHash(expected), isTrue);
    }
    final piece = Uint8List.sublistView(backing, 99, 99 + 131088);
    final expected = blobHashOf(piece);
    final pending = ProviderDigest.onWorker(piece);
    piece[0] ^= 255;
    expect(await pending, expected);
    expect(blobHashOf(piece), isNot(expected));
  });
}

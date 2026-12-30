import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/owned_piece.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_digest.dart';
import 'package:conest/src/transfer/relay_blobs.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a verified snapshot owns exactly the selected sealed bytes', () async {
    for (final length in [
      1,
      65536,
      65537,
      131088,
      ProviderDescriptor.maxBytes,
    ]) {
      final backing = Uint8List(length + 4)..fillRange(0, length + 4, 17);
      final slice = Uint8List.sublistView(backing, 2, length + 2)..last = 29;
      final expected = sha256.convert(slice).toString();
      final pending = ProviderDigest.verifiedSnapshot(slice, expected);
      backing.fillRange(0, backing.length, 0);
      final verified = (await pending)!;
      expect(verified.length, length);
      expect(verified.last, 29);
      expect(sha256.convert(verified).toString(), expected);
      expect(() => verified[0] = 9, throwsUnsupportedError);
      expect(await ProviderDigest.verifiedSnapshot(slice, expected), isNull);
    }
    for (final size in [0, ProviderDescriptor.maxBytes + 1]) {
      final input = Uint8List(size);
      final hash = sha256.convert(input).toString();
      expect(await ProviderDigest.verifiedSnapshot(input, hash), isNull);
    }
  });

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

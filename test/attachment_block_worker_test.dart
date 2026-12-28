import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/attachment_block_worker.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'worker packs the exact ciphertext and tag for a short final block',
    () async {
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      final input = Uint8List(1031)..fillRange(0, 1031, 0xee);
      final tail = Uint8List.sublistView(input, 3, 1028)..[1024] = 0x7f;
      final key = Uint8List(32);
      final nonce = Uint8List(24);
      final aad = Uint8List.fromList([0x42, 0x61]);
      final expected = await Xchacha20.poly1305Aead().encrypt(
        tail,
        secretKey: SecretKey(key),
        nonce: nonce,
        aad: aad,
      );
      final block = await worker.encrypt(
        key: key,
        nonce: nonce,
        aad: aad,
        plaintext: tail,
      );
      expect(block.ciphertext.length, tail.length + 16);
      expect(
        Uint8List.sublistView(block.ciphertext, 0, tail.length),
        expected.cipherText,
      );
      expect(
        Uint8List.sublistView(block.ciphertext, tail.length),
        expected.mac.bytes,
      );
      expect(block.hash, (await Sha256().hash(tail)).bytes);
      expect(
        await worker.decrypt(
          key: key,
          nonce: nonce,
          aad: aad,
          ciphertext: block.ciphertext,
          expectedHash: block.hash,
        ),
        tail,
      );
    },
  );

  test(
    'block workers keep the event loop responsive and reject tampering',
    () async {
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      final key = Uint8List(32);
      final nonce = Uint8List(24);
      final aad = Uint8List.fromList([1, 2, 3]);
      final bytes = Uint8List.fromList(
        List<int>.generate(4 * 1024 * 1024, (i) => i % 251),
      );
      var ticks = 0;
      final timer = Timer.periodic(
        const Duration(milliseconds: 5),
        (_) => ticks++,
      );
      final encrypted = await Future.wait(
        List.generate(
          4,
          (_) => worker.encrypt(
            key: key,
            nonce: nonce,
            aad: aad,
            plaintext: bytes,
          ),
        ),
      );
      timer.cancel();
      expect(ticks, greaterThan(2));
      final block = encrypted.first;
      expect(
        await worker.decrypt(
          key: key,
          nonce: nonce,
          aad: aad,
          ciphertext: block.ciphertext,
          expectedHash: block.hash,
        ),
        bytes,
      );
      final corrupt = Uint8List.fromList(block.ciphertext)..[42] ^= 1;
      await expectLater(
        worker.decrypt(
          key: key,
          nonce: nonce,
          aad: aad,
          ciphertext: corrupt,
          expectedHash: block.hash,
        ),
        throwsStateError,
      );
      final wrongHash = Uint8List.fromList(block.hash)..[0] ^= 1;
      await expectLater(
        worker.decrypt(
          key: key,
          nonce: nonce,
          aad: aad,
          ciphertext: block.ciphertext,
          expectedHash: wrongHash,
        ),
        throwsStateError,
      );
      expect(
        await worker.decrypt(
          key: key,
          nonce: nonce,
          aad: aad,
          ciphertext: block.ciphertext,
          expectedHash: block.hash,
        ),
        bytes,
      );
      worker.close();
      await expectLater(
        worker.encrypt(key: key, nonce: nonce, aad: aad, plaintext: bytes),
        throwsStateError,
      );
    },
  );
}

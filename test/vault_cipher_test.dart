import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/native_attachment_crypto.dart';
import 'package:conest/src/vault_cipher.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final key = Uint8List.fromList(List.generate(32, (i) => 255 - i));
  final native = VaultCipher.platform;
  final portable = VaultCipher.portable;

  test('vault acceleration is bounded and optional', () {
    final required = Platform.environment['CONEST_VAULT_ACCELERATION'];
    if (required != null) {
      expect(native.accelerates(512), required == '1');
    }
    expect(portable.accelerates(512), isFalse);
    expect(native.accelerates(0), isFalse);
    expect(
      native.accelerates(NativeAttachmentCrypto.maxFramePayload + 1),
      isFalse,
    );
  });

  for (final n in [
    1,
    257,
    256 * 1024,
    NativeAttachmentCrypto.maxFramePayload,
  ]) {
    test('V1 vault ciphertext and tag match Dart for $n bytes', () async {
      final data = Uint8List(n);
      for (var i = 0; i < n; i++) {
        data[i] = (i * 13 + (i >> 8)) & 255;
      }
      final nonce = Uint8List(12)..buffer.asByteData().setUint32(0, n);
      final old = await Chacha20.poly1305Aead().encrypt(
        data,
        secretKey: SecretKey(key),
        nonce: nonce,
        aad: utf8.encode('conest.vault.v1'),
      );
      final sealed = await native.encrypt(data, key: key, nonce: nonce);
      expect(sealed.nonce, orderedEquals(nonce));
      expect(sealed.mac.bytes, orderedEquals(old.mac.bytes));
      expect(sealed.cipherText, orderedEquals(old.cipherText));
      expect(await portable.decrypt(sealed, key: key), orderedEquals(data));
      expect(await native.decrypt(old, key: key), orderedEquals(data));
    });
  }

  test('Saved V2 sets keep their original bytes and profile binding', () async {
    final owner = 'a' * 64;
    const profile = 1767600012345678;
    final data = Uint8List(80 * 1024);
    for (var i = 0; i < data.length; i++) {
      data[i] = (i * 19 + (i >> 7)) & 255;
    }
    final nonce = Uint8List(12)..last = 27;
    final previous = await Chacha20.poly1305Aead().encrypt(
      data,
      secretKey: SecretKey(key),
      nonce: nonce,
      aad: utf8.encode('conest.saved.local.v2/$owner/$profile/set'),
    );
    for (final backend in [native, portable]) {
      final sets = backend.forSavedSet(owner: owner, profile: profile);
      expect(sets.accelerates(data.length), backend.accelerates(data.length));
      final sealed = await sets.encrypt(data, key: key, nonce: nonce);
      expect(sealed.cipherText, previous.cipherText);
      expect(sealed.mac.bytes, previous.mac.bytes);
      expect(await sets.decrypt(previous, key: key), data);
      for (final other in [
        backend,
        backend.forSavedSet(owner: 'b' * 64, profile: profile),
        backend.forSavedSet(owner: owner, profile: profile + 1),
      ]) {
        await expectLater(
          other.decrypt(previous, key: key),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      }
    }
  });

  test('V1 rejects changed tag, nonce, key and associated data', () async {
    final nonce = Uint8List(12);
    final box = await portable.encrypt([1, 2, 3], key: key, nonce: nonce);
    List<int> changed(List<int> bytes) => [bytes.first ^ 1, ...bytes.skip(1)];
    final otherScope = await Chacha20.poly1305Aead().encrypt(
      [1, 2, 3],
      secretKey: SecretKey(key),
      nonce: Uint8List(12)..last = 9,
      aad: utf8.encode('conest.other.v1'),
    );
    for (final cipher in [native, portable]) {
      for (final broken in [
        SecretBox(
          box.cipherText,
          nonce: nonce,
          mac: Mac(changed(box.mac.bytes)),
        ),
        SecretBox(box.cipherText, nonce: changed(nonce), mac: box.mac),
        SecretBox(changed(box.cipherText), nonce: nonce, mac: box.mac),
        otherScope,
      ]) {
        await expectLater(
          cipher.decrypt(broken, key: key),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      }
      await expectLater(
        cipher.decrypt(box, key: changed(key)),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    }
    if (native.accelerates(3)) {
      await expectLater(
        native.decrypt(
          SecretBox([1, 2, 3], nonce: [1], mac: box.mac),
          key: key,
        ),
        throwsFormatException,
      );
    }
  });
}

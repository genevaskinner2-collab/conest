import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/group_file_crypto.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final key = List<int>.filled(32, 7);
  GroupFileBinaryHeader header({String? epoch}) => GroupFileBinaryHeader(
    groupId: 'group-1',
    eventId: 'e' * 64,
    requestId: 'a' * 32,
    sender: 'dev-a',
    recipient: 'dev-b',
    epoch: epoch,
  );

  test(
    'each recipient gets its own immutable ciphertext and transport digest',
    () async {
      final original = Uint8List(1024 * 1024)..last = 123;
      final frames = await Future.wait([
        for (final recipient in ['dev-b', 'dev-c'])
          sealGroupFileBinary(
            pairwiseKey: key,
            header: GroupFileBinaryHeader.decode({
              ...header().toJson(),
              'recipient': recipient,
            }),
            cleartext: original,
          ),
      ]);
      for (final frame in frames) {
        expect(frame.hash, crypto.sha256.convert(frame.bytes).bytes);
        expect(() => frame.bytes[0] = 0, throwsUnsupportedError);
        expect(() => frame.hash[0] = 0, throwsUnsupportedError);
      }
      expect(peekGroupFileBinary(frames.first.bytes).recipient, 'dev-b');
      expect(peekGroupFileBinary(frames.last.bytes).recipient, 'dev-c');
      expect(frames.first.hash, isNot(orderedEquals(frames.last.hash)));
    },
  );

  for (final size in [3, 1024 * 1024]) {
    test(
      'only the verified frame slice survives buffer reuse ($size)',
      () async {
        final sealed = await sealGroupFileBinary(
          pairwiseKey: key,
          header: header(),
          cleartext: Uint8List(size)..last = 123,
        );
        final digest = base64Encode(sealed.hash);
        final packet = Uint8List(sealed.bytes.length + 20);
        final slice = Uint8List.sublistView(packet, 10, packet.length - 10);
        slice.setAll(0, sealed.bytes);
        final pending = verifyGroupFileTransportDigest(slice, digest);
        slice.last ^= 1;
        final checked = (await pending)!;
        expect(checked.last, sealed.bytes.last);
        expect(() => checked.last = 0, throwsUnsupportedError);
        expect(
          (await decryptGroupFileBinary(
            pairwiseKey: key,
            expected: header(),
            frame: checked,
          )).last,
          123,
        );
        expect(await verifyGroupFileTransportDigest(slice, digest), isNull);
        expect(
          await verifyGroupFileTransportDigest(sealed.bytes, '$digest '),
          isNull,
        );
      },
    );
  }

  for (final epoch in [null, 'd' * 32]) {
    test(
      'large group frame matches the Dart wire format, epoch=${epoch != null}',
      () async {
        final identity = header(epoch: epoch);
        final plain = Uint8List(4 * 1024 * 1024 + 8196)
          ..first = 12
          ..last = 42;
        final sealed = await sealGroupFileBinary(
          pairwiseKey: key,
          header: identity,
          cleartext: plain,
        );
        final frame = sealed.bytes;
        final end = 8 + ByteData.sublistView(frame).getUint32(4);
        final aad = Uint8List.sublistView(frame, 0, end);
        final actualKey = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
            .deriveKey(
              secretKey: SecretKey(key),
              nonce: const [],
              info: utf8.encode(
                epoch == null
                    ? 'conest.group-file.binary.v1'
                    : 'conest.group-file.binary.v2',
              ),
            );
        // Independently encode with the original Dart implementation using
        // the frame nonce, then compare the complete ciphertext and tag.
        final reference = await Chacha20.poly1305Aead().encrypt(
          plain,
          secretKey: actualKey,
          nonce: Uint8List.sublistView(frame, end, end + 12),
          aad: aad,
        );
        expect(
          listEquals(
            reference.cipherText,
            Uint8List.sublistView(frame, end + 12, frame.length - 16),
          ),
          isTrue,
        );
        expect(reference.mac.bytes, frame.sublist(frame.length - 16));
        expect(sealed.hash, crypto.sha256.convert(frame).bytes);
        final clear = await decryptGroupFileBinary(
          pairwiseKey: key,
          expected: identity,
          frame: frame,
        );
        expect(listEquals(clear, plain), isTrue);
        final bad = Uint8List.fromList(frame)..last ^= 1;
        await expectLater(
          decryptGroupFileBinary(
            pairwiseKey: key,
            expected: identity,
            frame: bad,
          ),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      },
    );
  }

  test('epoch frames round-trip and name their epoch', () async {
    final frame = await encryptGroupFileBinary(
      pairwiseKey: key,
      header: header(epoch: 'f' * 32),
      cleartext: Uint8List.fromList([1, 2, 3]),
    );
    final peeked = peekGroupFileBinary(frame);
    expect(peeked.epoch, 'f' * 32);
    expect(peeked.toJson()['version'], 2);
    expect(
      await decryptGroupFileBinary(
        pairwiseKey: key,
        expected: header(epoch: 'f' * 32),
        frame: frame,
      ),
      [1, 2, 3],
    );
  });

  test('version 1 frames are unchanged', () async {
    final frame = await encryptGroupFileBinary(
      pairwiseKey: key,
      header: header(),
      cleartext: Uint8List.fromList([9]),
    );
    final peeked = peekGroupFileBinary(frame);
    expect(peeked.epoch, isNull);
    expect(peeked.toJson(), isNot(contains('epoch')));
    expect(peeked.toJson()['version'], 1);
  });

  test('an epoch frame cannot be read as another epoch or as v1', () async {
    final frame = await encryptGroupFileBinary(
      pairwiseKey: key,
      header: header(epoch: 'f' * 32),
      cleartext: Uint8List.fromList([1]),
    );
    await expectLater(
      () => decryptGroupFileBinary(
        pairwiseKey: key,
        expected: header(epoch: '0' * 32),
        frame: frame,
      ),
      throwsFormatException,
    );
    await expectLater(
      () => decryptGroupFileBinary(
        pairwiseKey: key,
        expected: header(),
        frame: frame,
      ),
      throwsFormatException,
    );
  });

  test('malformed epochs and versions are rejected', () {
    final base = header(epoch: 'f' * 32).toJson();
    for (final json in <Map<String, dynamic>>[
      {...base, 'epoch': 'F' * 32},
      {...base, 'epoch': 'f' * 31},
      {...base, 'version': 1},
      {...header().toJson(), 'version': 2},
    ]) {
      expect(() => GroupFileBinaryHeader.decode(json), throwsFormatException);
    }
  });
}

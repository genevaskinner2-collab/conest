import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/attachment_block_worker.dart';
import 'package:conest/src/attachment_file_io.dart';
import 'package:conest/src/models.dart' show AttachmentDescriptor;
import 'package:conest/src/native_attachment_crypto.dart';
import 'package:conest/src/transfer/attachment_block_header.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';

// Captured before migration using jsonEncode and cryptography's XChaCha20.
// The same tail, key, nonce, digest and ciphertext are pinned in Rust.
const _blockSize = 128 * 1024;
const _size = 2 * _blockSize + 23;
const _fileHash = 'if0c8BTFkljvM5LyGmI4SlENpnYZx1HmjrU82J2XlcE=';
const _sealed = 'xvBrcl0CfArsEq6ZRQAJmEe0Ra3nM5tge6aUbzxCVpflqIXbbY/7';
const _digest = 'cTR15Abe7IdVS3+f9bdc88g0tJY3EzsUPdZulQZxzsg=';
const _blob =
    '778550f85c35984031f8b2e82035ef656b34a761fb79e45deba0ccdbb0635889';
final _key = base64Decode('AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=');
final _tail = utf8.encode('defghijklmnopqrstuvwxyz');

Uint8List _nonce(int index) {
  final nonce = Uint8List(24)..setAll(0, List.generate(16, (i) => i + 42));
  ByteData.sublistView(nonce).setUint64(16, index, Endian.big);
  return nonce;
}

Uint8List _aad(int index) => utf8.encode(
  jsonEncode(<String, Object>{
    'version': 2,
    'attachmentId': 'att-猫-"📎"\\',
    'fileHashBase64': _fileHash,
    'sizeBytes': _size,
    'blockSize': _blockSize,
    'index': index,
    'plaintextLength': index == 2 ? 23 : _blockSize,
  }),
);

Future<EncryptedAttachmentBlock> _seal(AttachmentBlockWorker worker) =>
    worker.encrypt(key: _key, nonce: _nonce(2), aad: _aad(2), plaintext: _tail);

Future<Uint8List> _open(
  AttachmentBlockWorker worker, {
  Uint8List? ciphertext,
  Uint8List? digest,
  Uint8List? aad,
  String? blob,
}) {
  if (blob != null) {
    return worker.decryptRelay(
      key: _key,
      nonce: _nonce(2),
      aad: aad ?? _aad(2),
      ciphertext: ciphertext ?? base64Decode(_sealed),
      expectedHash: digest ?? base64Decode(_digest),
      expectedBlobHash: blob,
    );
  }
  return worker.decrypt(
    key: _key,
    nonce: _nonce(2),
    aad: aad ?? _aad(2),
    ciphertext: ciphertext ?? base64Decode(_sealed),
    expectedHash: digest ?? base64Decode(_digest),
  );
}

void main() {
  test('active transfer headers match deployed v2 bytes without aliasing', () {
    AttachmentBlockHeader header({int prefixBytes = 16}) =>
        AttachmentBlockHeader(
          AttachmentDescriptor(
            id: 'att-猫-"📎"\\',
            fileName: 'file.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: _size,
            chunkSize: _blockSize,
            chunkHashes: const [],
            encryptionKeyBase64: base64Encode(_key),
            createdAt: DateTime.utc(2026),
            fileHashBase64: _fileHash,
            noncePrefixBase64: base64Encode(_nonce(0).sublist(0, prefixBytes)),
          ),
        );
    final block = header();
    for (final index in [0, 1, 2, 9, 10, 99, 100, 1024, 16383]) {
      final nonce = block.nonce(index);
      final aad = block.associatedData(index, index == 2 ? 23 : _blockSize);
      expect(nonce, _nonce(index));
      expect(aad, _aad(index));
      nonce.fillRange(0, nonce.length, 0);
      aad.fillRange(0, aad.length, 0);
    }
    expect(() => block.nonce(-1), throwsFormatException);
    expect(() => header(prefixBytes: 15), throwsFormatException);
    expect(() => header(prefixBytes: 17), throwsFormatException);
  });

  final native = NativeAttachmentCrypto.tryCreate();
  if (Platform.environment['CONEST_REQUIRE_ATTACHMENT_OWNED_OUTPUT'] == '1') {
    test('candidate exports bounded private-spool output', () {
      expect(native?.supportsOwnedOutput, isTrue);
    });
  }
  if (Platform.environment['CONEST_REQUIRE_ATTACHMENT_BLOCK_V2'] == '1') {
    test('candidate exports in-place blocks and streamed private reads', () {
      expect(native?.supportsInPlaceBlocks, isTrue);
      expect(native?.supportsPrivateSources, isTrue);
    });
  }

  test('the relay name hashes the exact wire block and its tag', () async {
    final worker = AttachmentBlockWorker();
    addTearDown(worker.close);
    final names = <String>[];
    final block = await worker.encrypt(
      key: _key,
      nonce: _nonce(2),
      aad: _aad(2),
      plaintext: _tail,
      onBlobHash: names.add,
    );
    expect(base64Encode(block.ciphertext), _sealed);
    expect(base64Encode(block.hash), _digest);
    expect(names, [crypto.sha256.convert(base64Decode(_sealed)).toString()]);
    expect(await _open(worker, blob: names.single), _tail);
    await expectLater(
      worker.encrypt(
        key: _key,
        nonce: Uint8List(23),
        aad: _aad(2),
        plaintext: _tail,
        onBlobHash: names.add,
      ),
      throwsStateError,
    );
    expect(names, hasLength(1));
  });

  test('deployed JSON bytes and short final block match the pinned vector', () async {
    final worker = AttachmentBlockWorker();
    addTearDown(worker.close);
    expect(base64Encode(_nonce(2)), 'KissLS4vMDEyMzQ1Njc4OQAAAAAAAAAC');
    expect(
      base64Encode(_aad(2)),
      'eyJ2ZXJzaW9uIjoyLCJhdHRhY2htZW50SWQiOiJhdHQt54yrLVwi8J+TjlwiXFwiLCJmaWxl'
      'SGFzaEJhc2U2NCI6ImlmMGM4QlRGa2xqdk01THlHbUk0U2xFTnBuWVp4MUhtanJVODJKMlhs'
      'Y0U9Iiwic2l6ZUJ5dGVzIjoyNjIxNjcsImJsb2NrU2l6ZSI6MTMxMDcyLCJpbmRleCI6Miwi'
      'cGxhaW50ZXh0TGVuZ3RoIjoyM30=',
    );
    final block = await _seal(worker);
    expect(base64Encode(block.ciphertext), _sealed);
    expect(base64Encode(block.hash), _digest);
    expect(await _open(worker), _tail);
    final badTag = base64Decode(_sealed)..[38] ^= 1;
    await expectLater(_open(worker, ciphertext: badTag), throwsStateError);
    await expectLater(_open(worker, aad: _aad(1)), throwsStateError);
    await expectLater(_open(worker, digest: Uint8List(32)), throwsStateError);
    await expectLater(_open(worker, digest: Uint8List(31)), throwsStateError);
    expect(await _open(worker), _tail);
  });

  test(
    'relay requires the sealed blob address, tag and plaintext hash',
    () async {
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      expect(await _open(worker, blob: _blob), _tail);
      for (final blob in ['0${_blob.substring(1)}', _blob.toUpperCase(), '0']) {
        await expectLater(_open(worker, blob: blob), throwsStateError);
      }
      final badTag = base64Decode(_sealed)..[38] ^= 1;
      await expectLater(
        _open(
          worker,
          blob: crypto.sha256.convert(badTag).toString(),
          ciphertext: badTag,
        ),
        throwsStateError,
      );
      await expectLater(
        _open(worker, blob: _blob, digest: Uint8List(32)),
        throwsStateError,
      );
      expect(await _open(worker, blob: _blob), _tail);
    },
  );

  test(
    'a saturated worker resumes after the admitted commands finish',
    () async {
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      final jobs = List.generate(128, (_) => _seal(worker));
      await expectLater(_seal(worker), throwsA(isA<AttachmentBlockBusy>()));
      final results = await Future.wait(jobs);
      expect(results, hasLength(128));
      expect(base64Encode((await _seal(worker)).ciphertext), _sealed);
    },
  );

  test('the input byte budget also applies before worker startup', () async {
    final worker = AttachmentBlockWorker();
    addTearDown(worker.close);
    final bytes = Uint8List(4 * 1024 * 1024);
    final jobs = List.generate(
      16,
      (_) => expectLater(
        worker.encrypt(
          key: _key,
          nonce: _nonce(0),
          aad: _aad(0),
          plaintext: bytes,
        ),
        throwsA(allOf(isA<StateError>(), isNot(isA<AttachmentBlockBusy>()))),
      ),
    );
    final busy = expectLater(
      _seal(worker),
      throwsA(isA<AttachmentBlockBusy>()),
    );
    worker.close();
    await Future.wait([...jobs, busy]).timeout(const Duration(seconds: 5));
  });

  for (final warm in [false, true]) {
    test('closing drains queued and active requests (warm = $warm)', () async {
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      if (warm) await _seal(worker);
      final jobs = List.generate(
        16,
        (_) => expectLater(_seal(worker), throwsStateError),
      );
      // On a warm pool the first two requests have been dispatched by the
      // time this microtask runs. Replies cannot arrive before the next event.
      scheduleMicrotask(worker.close);
      await Future.wait(jobs).timeout(const Duration(seconds: 5));
      worker.close();
      await expectLater(_seal(worker), throwsStateError);
    });
  }

  if (native == null || !native.supportsPrivateSources) {
    test(
      'older or absent native library leaves file reads with Dart',
      () async {
        expect(
          native?.reservePrivateSource(
            path: '/unused',
            sizeBytes: _size,
            blockSize: _blockSize,
          ),
          isNull,
        );
        final worker = AttachmentBlockWorker();
        addTearDown(worker.close);
        final blocks = await Future.wait(
          List.generate(8, (_) => _seal(worker)),
        );
        for (final block in blocks) {
          expect(base64Encode(block.ciphertext), _sealed);
          expect(base64Encode(block.hash), _digest);
        }
      },
    );
    return;
  }

  Future<File> fixture() async {
    final dir = await Directory.systemTemp.createTemp('conest-block-');
    addTearDown(() => dir.delete(recursive: true));
    final bytes = Uint8List(_size);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = i % 251;
    }
    expect(base64Encode(crypto.sha256.convert(bytes).bytes), _fileHash);
    return File('${dir.path}/spool-猫.bin').writeAsBytes(bytes, flush: true);
  }

  NativeAttachmentSource reserve(File file) {
    final source = native.reservePrivateSource(
      path: file.path,
      sizeBytes: _size,
      blockSize: _blockSize,
    )!;
    addTearDown(source.close);
    return source;
  }

  Future<EncryptedAttachmentBlock> read(
    AttachmentBlockWorker worker,
    NativeAttachmentSource source,
    int index, {
    int? length,
    int? nonceIndex,
    void Function(String)? onBlobHash,
  }) => worker.encryptSource(
    source: source,
    key: _key,
    nonce: _nonce(nonceIndex ?? index),
    aad: _aad(index),
    index: index,
    length: length ?? (index == 2 ? 23 : _blockSize),
    onBlobHash: onBlobHash,
  );

  test(
    'private spool names remain attached to their own worker response',
    () async {
      final worker = AttachmentBlockWorker(useOwnedOutput: true);
      addTearDown(worker.close);
      final source = reserve(await fixture());
      await Future.wait([
        for (final index in [2, 0, 1, 0, 2])
          () async {
            final names = <String>[];
            final block = await read(
              worker,
              source,
              index,
              onBlobHash: names.add,
            );
            expect(names, [crypto.sha256.convert(block.ciphertext).toString()]);
          }(),
      ]);
      expect(worker.ownedOutputBlocks, 0);
    },
  );

  if (native.supportsOwnedOutput) {
    test('denial falls back and every unclaimed output is retired', () async {
      final source = reserve(await fixture());
      final tickets = <NativeSealedOutput>[];
      addTearDown(() {
        for (final ticket in tickets) {
          ticket.close();
        }
      });
      void fill() {
        while (tickets.length < 128) {
          final output = native.reserveSealedOutput(23);
          if (output == null) break;
          tickets.add(output);
        }
        expect(tickets, hasLength(128));
        expect(native.reserveSealedOutput(1), isNull);
      }

      fill();
      final worker = AttachmentBlockWorker(useOwnedOutput: true);
      addTearDown(worker.close);
      final fallback = await read(worker, source, 2);
      expect(base64Encode(fallback.ciphertext), _sealed);
      expect(base64Encode(fallback.hash), _digest);
      expect(worker.ownedOutputBlocks, 0);

      final early = tickets.removeLast();
      expect(early.take, throwsStateError);
      early.close();
      fill();
      tickets.removeLast().close();
      await expectLater(
        read(worker, source, 2, nonceIndex: 1),
        throwsStateError,
      );
      fill();
      tickets.removeLast().close();
      await expectLater(read(worker, source, 2, length: 22), throwsStateError);
      fill();
      expect(worker.ownedOutputBlocks, 0);

      for (final death in [true, false]) {
        final pool = AttachmentBlockWorker(useOwnedOutput: true);
        addTearDown(pool.close);
        await _seal(pool);
        tickets.removeLast().close();
        tickets.removeLast().close();
        // Kill before dispatch so both replies are lost. The onExit event
        // arrives after the warm pool has admitted its first two requests.
        if (death) pool.terminateWorkersForTesting();
        final jobs = List.generate(
          8,
          (_) => expectLater(read(pool, source, 2), throwsStateError),
        );
        var saturated = false;
        scheduleMicrotask(() {
          final extra = native.reserveSealedOutput(1);
          saturated = extra == null;
          extra?.close();
          if (!death) pool.close();
        });
        await Future.wait(jobs).timeout(const Duration(seconds: 5));
        expect(saturated, isTrue);
        expect(pool.ownedOutputBlocks, 0);
        // A cancelled, already-running Rust call remains charged until it
        // exits. No successful owned views exist and no GC is required.
        final watch = Stopwatch()..start();
        while (tickets.length < 128 &&
            watch.elapsed < const Duration(seconds: 2)) {
          final ticket = native.reserveSealedOutput(23);
          if (ticket != null) {
            tickets.add(ticket);
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        }
        fill();
      }
    });
  }

  test(
    'opt-in private reads survive shutdown with identical wire bytes',
    () async {
      final file = await fixture();
      final source = reserve(file);
      final worker = AttachmentBlockWorker(useOwnedOutput: true);
      addTearDown(worker.close);
      final blocks = await Future.wait([
        read(worker, source, 2),
        read(worker, source, 0),
      ]);
      await source.close();
      worker.close();
      expect(worker.ownedOutputBlocks, native.supportsOwnedOutput ? 2 : 0);
      expect(base64Encode(blocks.first.ciphertext), _sealed);
      expect(base64Encode(blocks.first.hash), _digest);
      final original = await file.readAsBytes();
      final old = native.encrypt(
        key: _key,
        nonce: _nonce(0),
        aad: _aad(0),
        plaintext: Uint8List.sublistView(original, 0, _blockSize),
      );
      expect(blocks.last.ciphertext, old.ciphertext);
      expect(blocks.last.hash, old.plaintextSha256);
    },
  );

  test('shutdown releases active and queued native spool reads', () async {
    final worker = AttachmentBlockWorker();
    addTearDown(worker.close);
    final source = reserve(await fixture());
    await read(worker, source, 2);
    final jobs = List.generate(
      8,
      (i) => expectLater(read(worker, source, i % 3), throwsStateError),
    );
    final closing = source.close();
    scheduleMicrotask(worker.close);
    await Future.wait([...jobs, closing]).timeout(const Duration(seconds: 5));
    await expectLater(read(worker, source, 0), throwsStateError);
  });

  test(
    'native ranges resume an existing partial with the deployed reader',
    () async {
      final file = await fixture();
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      final source = reserve(file);
      final original = await file.readAsBytes();
      // An existing durable range occupies the middle of the preallocated
      // partial. Only the missing tail and first range should be rewritten.
      final partial = File('${file.parent.path}/existing.partial');
      final previous = Uint8List(_size)
        ..setRange(_blockSize, 2 * _blockSize, original, _blockSize);
      await partial.writeAsBytes(previous, flush: true);
      final jobs = [
        for (final i in [2, 0, 2]) read(worker, source, i),
      ];
      final closing = source.close();
      await expectLater(read(worker, source, 2), throwsStateError);
      final results = await Future.wait(jobs);
      await closing;
      await source.close();
      expect(base64Encode(results.first.ciphertext), _sealed);
      expect(base64Encode(results.first.hash), _digest);
      expect(results.last.ciphertext, results.first.ciphertext);
      final writer = AttachmentBlockFile.partial(
        await partial.open(mode: FileMode.append),
      );
      try {
        for (final (position, index) in [2, 0].indexed) {
          final result = results[position];
          final plain = native.decrypt(
            key: _key,
            nonce: _nonce(index),
            aad: _aad(index),
            ciphertext: result.ciphertext,
            expectedPlaintextSha256: result.hash,
          );
          await writer.write(index * _blockSize, plain);
        }
        await writer.flush();
      } finally {
        await writer.close();
      }
      expect(
        base64Encode(crypto.sha256.convert(await partial.readAsBytes()).bytes),
        _fileHash,
      );
      final reopened = reserve(file);
      final middle = await read(worker, reopened, 1);
      final old = native.encrypt(
        key: _key,
        nonce: _nonce(1),
        aad: _aad(1),
        plaintext: Uint8List.sublistView(original, _blockSize, 2 * _blockSize),
      );
      expect(middle.hash, old.plaintextSha256);
      expect(middle.ciphertext, old.ciphertext);
    },
  );

  test(
    'native source validates ranges, nonce index, size and stale handles',
    () async {
      final file = await fixture();
      final worker = AttachmentBlockWorker();
      addTearDown(worker.close);
      final source = reserve(file);
      await expectLater(read(worker, source, 3), throwsStateError);
      await expectLater(read(worker, source, 2, length: 22), throwsStateError);
      await expectLater(
        read(worker, source, 2, nonceIndex: 1),
        throwsStateError,
      );
      expect(base64Encode((await read(worker, source, 2)).ciphertext), _sealed);
      await file.writeAsBytes([1, 2, 3], flush: true);
      await expectLater(read(worker, source, 2), throwsStateError);
      await source.close();
      await expectLater(read(worker, source, 2), throwsStateError);
      await expectLater(read(worker, reserve(file), 2), throwsStateError);
      expect(
        () => native.reservePrivateSource(
          path: file.path,
          sizeBytes: 2 * 1024 * 1024 * 1024 + 1,
          blockSize: _blockSize,
        ),
        throwsFormatException,
      );
    },
  );
}

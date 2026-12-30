import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/attachment_block_worker.dart';
import 'package:conest/src/verified_cache_file.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const block = 128 * 1024;
  final mode = Platform.environment['CONEST_CACHE_NATIVE'];
  late Directory root;
  late File file;
  late Uint8List bytes;
  late Uint8List hash;
  late AttachmentBlockWorker worker;
  late bool allowed;
  final sources = <VerifiedCacheFile>[];

  Future<VerifiedCacheFile?> open({
    Uint8List? digest,
    int? size,
    int piece = block,
  }) async {
    final source = await VerifiedCacheFile.open(
      file: file,
      size: size ?? bytes.length,
      block: piece,
      expectedHash: digest ?? hash,
      worker: worker,
      allowed: () => allowed,
      useNative: mode != '0',
    );
    if (source != null) sources.add(source);
    return source;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('conest-verified-cache-');
    file = File('${root.path}/cached');
    bytes = Uint8List.fromList(List.generate(block + 3, (i) => i % 251));
    hash = Uint8List.fromList(sha256.convert(bytes).bytes);
    await file.writeAsBytes(bytes, flush: true);
    worker = AttachmentBlockWorker();
    allowed = true;
  });
  tearDown(() async {
    for (final source in sources) {
      await source.close();
    }
    sources.clear();
    worker.close();
    await root.delete(recursive: true);
  });

  test(
    'verified cache selects the required backend and exact short tail',
    () async {
      final source = (await open())!;
      if (mode != null) expect(source.isNative, mode == '1');
      expect(source.count, 2);
      final tail = (await source.read(1))!;
      expect(tail.bytes, bytes.sublist(block));
      expect(tail.hash, sha256.convert(bytes.sublist(block)).bytes);
      expect(tail.belongsTo(source), isTrue);
      expect(tail.fileHashBase64, source.fileHashBase64);
      expect(() => tail.bytes[0] = 255, throwsUnsupportedError);
      expect(() => tail.hash[0] = 255, throwsUnsupportedError);
      expect(await source.read(-1), isNull);
      expect(await source.read(2), isNull);
    },
  );
  test('reversed concurrent reads retain their exact positions', () async {
    final source = (await open())!;
    final result = await Future.wait([source.read(1), source.read(0)]);
    expect(result[0]!.bytes, bytes.sublist(block));
    expect(result[1]!.bytes, bytes.sublist(0, block));
  });
  test('whole-file verification precedes every readable selection', () async {
    final wrong = Uint8List.fromList(hash)..[0] ^= 1;
    expect(await open(digest: wrong), isNull);
    expect(await open(size: bytes.length - 1), isNull);
    expect(await open(), isNotNull);
  });
  test(
    'revocation retires receipts and cannot revive an earlier grant',
    () async {
      final source = (await open())!;
      final receipt = (await source.read(0))!;
      allowed = false;
      expect(receipt.current, isFalse);
      allowed = true;
      expect(source.current, isFalse);
      expect(await source.read(1), isNull);
      expect((await open())!.current, isTrue);
    },
  );
  test('revocation while preparing leaves no usable selection', () async {
    final preparing = open();
    allowed = false;
    expect(await preparing, isNull);
    allowed = true;
    expect(await open(), isNotNull);
  });
  test(
    'changed cache bytes cannot enter a previously verified block',
    () async {
      final source = (await open())!;
      final changed = Uint8List.fromList(bytes)..[0] ^= 1;
      await file.writeAsBytes(changed, flush: true);
      await expectLater(source.read(0), throwsStateError);
    },
  );
  test('truncation is rejected before delivering a short block', () async {
    final source = (await open())!;
    await file.writeAsBytes([1, 2], flush: true);
    await expectLater(source.read(1), throwsStateError);
  });
  test(
    'closing queued reads settles their callers and retires all receipts',
    () async {
      final source = (await open())!;
      final old = (await source.read(0))!;
      final reading = source.read(1);
      final closing = source.close();
      expect(await reading, isNull);
      await closing;
      expect(old.current, isFalse);
      expect(await source.read(0), isNull);
      await source.close();
    },
  );
  test('worker retirement cannot publish a prepared or queued read', () async {
    final source = (await open())!;
    worker.close();
    await expectLater(source.read(0), throwsStateError);
    await source.close();
  });
  test('cache geometry and selection counts stay bounded', () async {
    expect(await open(size: VerifiedCacheFile.maxSize + 1), isNull);
    expect(await open(piece: 123), isNull);
    expect(await open(digest: Uint8List(31)), isNull);
    for (var i = 0; i < VerifiedCacheFile.maxSelections; i++) {
      expect(await open(), isNotNull);
    }
    expect(await open(), isNull);
    await sources.removeLast().close();
    expect(await open(), isNotNull);
  });
  if (!Platform.isWindows) {
    test('a cache symlink does not establish a local source', () async {
      final original = file;
      final link = Link('${root.path}/link');
      await link.create(original.path);
      file = File(link.path);
      expect(await open(), isNull);
    });
  }
}

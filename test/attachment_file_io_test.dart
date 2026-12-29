import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:conest/src/attachment_file_io.dart';
import 'package:conest/src/staged_attachment.dart';

class _BlockHandle extends Fake implements RandomAccessFile {
  final data = Uint8List.fromList(List.generate(8, (i) => i));
  final seeks = <int>[];
  int cursor = 0;
  int flushes = 0;
  bool failSeek = false;
  bool failRead = false;
  bool failWrite = false;
  bool failFlush = false;
  Uint8List? lastRead;

  @override
  Future<RandomAccessFile> setPosition(int position) async {
    seeks.add(position);
    cursor = position;
    if (failSeek) throw const FileSystemException();
    return this;
  }

  @override
  Future<Uint8List> read(int count) async {
    final start = cursor;
    cursor = (start + count).clamp(0, data.length);
    if (failRead) throw const FileSystemException();
    return lastRead = data.sublist(start, cursor);
  }

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async {
    for (final byte in buffer.sublist(start, end)) {
      data[cursor++] = byte;
      if (failWrite) throw const FileSystemException();
    }
    return this;
  }

  @override
  Future<RandomAccessFile> flush() async {
    flushes++;
    if (failFlush) throw const FileSystemException();
    return this;
  }
}

void main() {
  test('scheduled recovery accepts only an intact managed file', () async {
    final parent = await Directory.systemTemp.createTemp('conest-managed-');
    addTearDown(() => parent.delete(recursive: true));
    final root = await Directory('${parent.path}/attachments').create();
    final bytes = [1, 2, 3, 4];
    final hash = base64Encode(crypto.sha256.convert(bytes).bytes);
    Future<bool> check(String relative) => verifyAttachmentCopy(
      root,
      relative,
      sizeBytes: bytes.length,
      sha256Base64: hash,
    );
    final outside = await File('${parent.path}/other').writeAsBytes(bytes);
    expect(await check(outside.path), isFalse);
    expect(await check('../other'), isFalse);
    expect(await check('copy'), isFalse);
    final file = await File('${root.path}/copy').writeAsBytes(bytes);
    expect(await check('copy'), isTrue);
    expect(await check('../attachments/copy'), isFalse);
    if (!Platform.isWindows) {
      await Link('${root.path}/link').create(outside.path);
      await Link('${root.path}/alias').create(parent.path);
      expect(await check('link'), isFalse);
      expect(await check('alias/other'), isFalse);
    }
    await file.writeAsBytes([1, 2, 3]);
    expect(await check('copy'), isFalse);
    await file.writeAsBytes(bytes.reversed.toList());
    expect(await check('copy'), isFalse);
  });

  test(
    'ordered reads reuse the file buffer and position, retries seek',
    () async {
      final file = _BlockHandle();
      final reader = AttachmentBlockFile.source(file);
      final first = await reader.read(0, 3);
      expect(first, same(file.lastRead));
      expect(await reader.read(3, 3), [3, 4, 5]);
      expect(first, [0, 1, 2]);
      expect(await reader.read(6, 3), [6, 7]); // Short read stays short.
      expect(file.seeks, isEmpty);
      expect(await reader.read(6, 2), [6, 7]);
      expect(await reader.read(0, 1), [0]);
      file.failRead = true;
      await expectLater(reader.read(1, 2), throwsA(isA<FileSystemException>()));
      file.failRead = false;
      expect(await reader.read(1, 2), [1, 2]);
      file.failSeek = true;
      await expectLater(reader.read(7, 1), throwsA(isA<FileSystemException>()));
      file.failSeek = false;
      expect(await reader.read(3, 2), [3, 4]);
      expect(file.seeks, [6, 0, 1, 7, 3]);
    },
  );

  test(
    'partial skips only already flushed bytes and retries failed flushes',
    () async {
      final file = _BlockHandle()..cursor = 8;
      final writer = AttachmentBlockFile.partial(file);
      await writer.write(2, Uint8List.fromList([22, 23]));
      await writer.write(4, Uint8List.fromList([24, 25]));
      await writer.flush();
      await writer.flush();
      expect(file.flushes, 1);
      await writer.write(0, Uint8List.fromList([20, 21]));
      file.failFlush = true;
      await expectLater(writer.flush(), throwsA(isA<FileSystemException>()));
      file.failFlush = false;
      await writer.flush();
      await writer.flush();
      expect(file.flushes, 3);
      expect(file.seeks, [2, 0]);

      // The failed write changed the cursor and wrote one byte. Its retry
      // still needs both a seek and another durability boundary.
      file.failWrite = true;
      final block = Uint8List.fromList([42, 43]);
      await expectLater(
        writer.write(2, block),
        throwsA(isA<FileSystemException>()),
      );
      await writer.flush();
      expect(file.flushes, 4);
      file.failWrite = false;
      await writer.write(2, block);
      await writer.flush();
      expect(file.flushes, 5);
      expect(file.seeks, [2, 0, 2]);
      expect(file.data, [20, 21, 42, 43, 24, 25, 6, 7]);
    },
  );

  test(
    'background spool and hash preserve exact bytes and report progress',
    () async {
      final root = await Directory.systemTemp.createTemp('conest-file-worker-');
      addTearDown(() => root.delete(recursive: true));
      final bytes = Uint8List.fromList(
        List<int>.generate(4 * 1024 * 1024 + 3, (i) => i % 251),
      );
      final target = File('${root.path}/copy.bin');
      final progress = <int>[];
      final digest = await copyAndHashAttachment(
        StagedAttachment(
          id: 'source',
          fileName: 'source.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: bytes.length,
          bytes: bytes,
        ),
        target.path,
        onProgress: progress.add,
      );
      expect(await target.readAsBytes(), bytes);
      expect(digest.sizeBytes, bytes.length);
      expect(
        digest.sha256Base64,
        base64Encode(crypto.sha256.convert(bytes).bytes),
      );
      expect(progress, contains(bytes.length));
      expect(await hashAttachmentFile(target.path), digest);
    },
  );

  test('file spool copies a partial final batch and rejects growth', () async {
    final root = await Directory.systemTemp.createTemp('conest-batch-');
    addTearDown(() => root.delete(recursive: true));
    final bytes = Uint8List(1024 * 1024 + 19)
      ..[524288] = 3
      ..last = 42;
    final input = await File('${root.path}/input').writeAsBytes(bytes);
    final target = File('${root.path}/target');
    final source = StagedAttachment(
      id: 'file',
      fileName: 'a.bin',
      mimeType: 'application/octet-stream',
      sizeBytes: bytes.length,
      filePath: input.path,
    );
    final progress = <int>[];
    final digest = await copyAndHashAttachment(
      source,
      target.path,
      onProgress: progress.add,
    );
    expect(
      digest.sha256Base64,
      base64Encode(crypto.sha256.convert(bytes).bytes),
    );
    expect(progress.last, bytes.length);
    await input.writeAsBytes([1], mode: FileMode.append);
    await expectLater(
      copyAndHashAttachment(source, target.path),
      throwsFormatException,
    );
    expect(await target.length(), lessThanOrEqualTo(bytes.length));
  });

  test('background spool rejects a changing source size', () async {
    final root = await Directory.systemTemp.createTemp('conest-file-worker-');
    addTearDown(() => root.delete(recursive: true));
    final source = File('${root.path}/source.bin');
    await source.writeAsBytes([1, 2, 3]);
    await expectLater(
      copyAndHashAttachment(
        StagedAttachment(
          id: 'source',
          fileName: 'source.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 4,
          filePath: source.path,
        ),
        '${root.path}/copy.bin',
      ),
      throwsFormatException,
    );
  });
}

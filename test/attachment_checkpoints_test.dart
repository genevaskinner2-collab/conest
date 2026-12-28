import 'dart:async';
import 'dart:io';

import 'package:conest/src/transfer/attachment_checkpoints.dart';
import 'package:flutter_test/flutter_test.dart';

const _block = 4 * 1024 * 1024;
const _size = 100000000;
const _count = (_size + _block - 1) ~/ _block;
const _tail = _size - (_count - 1) * _block;

void main() {
  var now = DateTime.utc(2026, 12, 27);
  AttachmentCheckpoints open([Iterable<int> restored = const []]) =>
      AttachmentCheckpoints(
        count: _count,
        sizeBytes: _size,
        blockBytes: _block,
        restored: restored,
        now: () => now,
      );

  test('the 8 MiB limit still fires with a frozen or reversed clock', () async {
    final journal = open();
    expect(journal.dueIn, isNull);
    expect(journal.record(0, _block), isTrue);
    expect(journal.record(0, _block), isFalse);
    expect(journal.dueIn, const Duration(seconds: 2));
    now = now.subtract(const Duration(hours: 8));
    expect(journal.dueIn, const Duration(seconds: 2));
    expect(journal.record(2, _block), isTrue);
    expect(journal.dueIn, Duration.zero);
    final image = (await journal.flush(() async {}))!;
    expect(journal.savedBytes, 0);
    journal.published(image);
    expect(journal.dueIn, isNull);
    expect(journal.record(1, _block), isTrue);
    now = now.add(const Duration(microseconds: 1999999));
    expect(journal.dueIn, const Duration(microseconds: 1));
    now = now.add(const Duration(microseconds: 1));
    expect(journal.dueIn, Duration.zero);
  });

  test('capture waits for the partial and does not lose later debt', () async {
    final journal = open()..record(0, _block);
    final flush = Completer<void>();
    final pending = journal.flush(() => flush.future);
    // A prior queued write finishes its post-write authorization check.
    journal.record(1, _block);
    flush.complete();
    final image = (await pending)!;
    expect(image.indices, [0, 1]);
    expect(journal.savedBytes, 0);
    journal.record(3, _block);
    now = now.add(const Duration(milliseconds: 1500));
    journal.published(image);
    expect(journal.savedBytes, 2 * _block);
    expect(journal.receivedBytes, 3 * _block);
    expect(journal.dueIn, const Duration(milliseconds: 500));
    final next = (await journal.flush(() async {}))!;
    expect(image.indices, [0, 1]);
    expect(next.indices, [0, 1, 3]);
    journal
      ..published(next)
      ..published(image);
    expect(journal.savedBytes, 3 * _block);
    expect(journal.dirty, isFalse);
  });

  test(
    'disk interruption restores only confirmed ranges and a short tail',
    () async {
      final journal = open([0, _count - 1, _count - 1, -1, _count]);
      final durable = _block + _tail;
      expect(journal.savedBytes, durable);
      expect(journal.record(1, _block - 1), isFalse);
      expect(journal.record(_count, _block), isFalse);
      expect(journal.record(1, _block), isTrue);
      await expectLater(
        journal.flush(() async => throw const FileSystemException('disk full')),
        throwsA(isA<FileSystemException>()),
      );
      expect(journal.savedBytes, durable);
      final retry = (await journal.flush(() async {}))!;
      expect(retry.indices, [0, 1, _count - 1]);
      // The vault write fails after the file flush. Restore the last published
      // bitmap only, even when the file contains additional plaintext.
      expect(journal.savedBytes, durable);
      final recovered = open([0, _count - 1]);
      recovered.published(retry);
      expect(recovered.received.nextMissing(), 1);
      expect(recovered.savedBytes, durable);
      expect(recovered.dirty, isFalse);
    },
  );

  test(
    'a corrupt partial reset rejects old flush and save completions',
    () async {
      final journal = open()..record(0, _block);
      final image = (await journal.flush(() async {}))!;
      final gate = Completer<void>();
      final pending = journal.flush(() => gate.future);
      journal
        ..clear()
        ..record(1, _block);
      gate.complete();
      expect(await pending, isNull);
      journal.published(image);
      expect(journal.savedBytes, 0);
      expect(journal.received.snapshot(), [1]);
      expect(journal.received.nextMissing(), 0);
      expect(journal.dirty, isTrue);
    },
  );

  test(
    '100 MB of verified blocks checkpoint by bytes without redundant saves',
    () async {
      final journal = open();
      var commits = 0;
      for (var index = 0; index < _count; index++) {
        final length = index == _count - 1 ? _tail : _block;
        expect(journal.record(index, length), isTrue);
        if (journal.dueIn == Duration.zero || index == _count - 1) {
          final image = (await journal.flush(() async {}))!;
          expect(
            image.bytes - journal.savedBytes,
            lessThanOrEqualTo(2 * _block),
          );
          journal.published(image);
          commits++;
        }
      }
      expect(journal.savedBytes, _size);
      expect(commits, 12);
      expect(await journal.flush(() async {}), isNull);
    },
  );
}

import 'dart:async';
import 'dart:io';

import 'package:conest/src/conversation_saves.dart';
import 'package:flutter_test/flutter_test.dart';

class _Writer {
  _Writer(Duration window) : queue = SnapshotSaves(window);
  final SnapshotSaves queue;
  var value = 'before';
  var saved = '';
  var writes = 0;
  var notifications = 0;
  var committed = 0;
  var failures = 0;
  bool fail = false;
  Future<void> Function()? beforeWrite;

  Future<void> save({
    bool debounce = false,
    bool staged = false,
    bool retryOnFlush = false,
  }) => queue.request(
    debounce: debounce,
    staged: staged,
    notify: false,
    retryOnFlush: retryOnFlush,
    write: () async {
      writes++;
      final captured = value;
      await beforeWrite?.call();
      if (fail) throw StateError('Storage unavailable.');
      saved = captured;
    },
    committed: () => committed++,
    changed: () => notifications++,
    delayedFailure: (_) => failures++,
  );
}

void main() {
  test('the requested snapshot admission backend is selected', () {
    final mode = Platform.environment['CONEST_SAVES_NATIVE'];
    if (mode != null) {
      expect(nativeConversationSavesAvailable, mode == '1');
    }
  });

  test(
    'joined changes capture the latest state at the durable boundary',
    () async {
      final writer = _Writer(const Duration(days: 1));
      addTearDown(writer.queue.retire);
      final first = writer.save(debounce: true);
      writer.value = 'second';
      final second = writer.save(debounce: true);
      expect(writer.writes, 0);
      await writer.save();
      await Future.wait([first, second]);
      expect(writer.writes, 1);
      expect(writer.saved, 'second');
      expect(writer.queue.needsWrite(), isFalse);
    },
  );

  test(
    'retirement settles all scheduled callers and never runs their write',
    () async {
      final writer = _Writer(const Duration(days: 1));
      final first = expectLater(writer.save(debounce: true), throwsStateError);
      final second = expectLater(writer.save(debounce: true), throwsStateError);
      writer.queue.retire();
      await Future.wait([first, second]);
      expect(writer.writes, 0);
      expect(writer.queue.needsWrite(external: true), isFalse);
      await expectLater(writer.save(), throwsStateError);
    },
  );

  test(
    'a failed timer remains dirty until an ordinary covering write',
    () async {
      final writer = _Writer(Duration.zero);
      addTearDown(writer.queue.retire);
      writer.fail = true;
      await expectLater(writer.save(debounce: true), throwsStateError);
      expect(writer.queue.pending, isFalse);
      expect(writer.queue.needsWrite(), isTrue);
      expect(writer.failures, 1);
      writer.fail = false;
      writer.value = 'retry';
      await writer.save();
      expect(writer.saved, 'retry');
      expect(writer.queue.needsWrite(), isFalse);
    },
  );

  test(
    'an explicit retained change retries the latest snapshot on flush',
    () async {
      final writer = _Writer(const Duration(days: 1));
      addTearDown(writer.queue.retire);
      writer.fail = true;
      await expectLater(writer.save(), throwsStateError);
      expect(writer.queue.needsWrite(), isFalse);
      await expectLater(
        writer.save(staged: true, retryOnFlush: true),
        throwsStateError,
      );
      expect(writer.queue.needsWrite(), isFalse);
      writer.value = 'membership and outgoing tickets';
      await expectLater(writer.save(retryOnFlush: true), throwsStateError);
      expect(writer.queue.pending, isFalse);
      expect(writer.queue.needsWrite(), isTrue);
      expect(writer.failures, 0);
      await expectLater(writer.save(), throwsStateError);
      expect(writer.queue.needsWrite(), isTrue);
      writer.fail = false;
      // Committing a staged transaction cannot cover the retained state.
      await writer.save(staged: true);
      expect(writer.queue.needsWrite(), isTrue);
      writer.value = 'latest membership and remaining tickets';
      await writer.save();
      expect(writer.saved, writer.value);
      expect(writer.queue.needsWrite(), isFalse);
    },
  );

  test(
    'late retained failures cannot revive retired or covered writes',
    () async {
      for (final retire in [false, true]) {
        final writer = _Writer(Duration.zero);
        addTearDown(writer.queue.retire);
        final entered = Completer<void>();
        final release = Completer<void>();
        writer.beforeWrite = () async {
          writer.beforeWrite = null;
          entered.complete();
          await release.future;
          throw StateError('Original reservation failed.');
        };
        final failed = expectLater(
          writer.save(retryOnFlush: true),
          throwsStateError,
        );
        await entered.future;
        if (retire) {
          writer.queue.retire();
        } else {
          writer.value = 'superseding snapshot';
          await writer.save();
        }
        release.complete();
        await failed;
        expect(writer.queue.needsWrite(), isFalse);
        expect(writer.committed, retire ? 0 : 1);
        expect(writer.saved, retire ? '' : writer.value);
      }
    },
  );

  test(
    'new edits during an active write receive their own completion',
    () async {
      final writer = _Writer(Duration.zero);
      addTearDown(writer.queue.retire);
      final entered = Completer<void>();
      final release = Completer<void>();
      writer.beforeWrite = () async {
        writer.beforeWrite = null;
        entered.complete();
        await release.future;
      };
      final first = writer.save(debounce: true);
      await entered.future;
      writer.value = 'later edit';
      final second = writer.save(debounce: true);
      await writer.save();
      await second;
      release.complete();
      await first;
      expect(writer.writes, 2);
      expect(writer.queue.needsWrite(), isFalse);
    },
  );

  test('a late failed write cannot dirty a newer successful capture', () async {
    final writer = _Writer(Duration.zero);
    addTearDown(writer.queue.retire);
    final entered = Completer<void>();
    final release = Completer<void>();
    writer.beforeWrite = () async {
      writer.beforeWrite = null;
      entered.complete();
      await release.future;
      throw StateError('Earlier write failed.');
    };
    final first = expectLater(writer.save(debounce: true), throwsStateError);
    await entered.future;
    writer.value = 'latest';
    await writer.save();
    release.complete();
    await first;
    expect(writer.saved, 'latest');
    expect(writer.queue.needsWrite(), isFalse);
  });

  test(
    'a refused staged decision leaves the ordinary debounce pending',
    () async {
      final writer = _Writer(const Duration(days: 1));
      addTearDown(writer.queue.retire);
      final ordinary = writer.save(debounce: true);
      writer.fail = true;
      await expectLater(writer.save(staged: true), throwsStateError);
      expect(writer.queue.pending, isTrue);
      writer.fail = false;
      writer.value = 'ordinary edit';
      await writer.save();
      await ordinary;
      expect(writer.saved, 'ordinary edit');
      expect(writer.queue.needsWrite(), isFalse);
    },
  );

  test(
    'an active deferred write cannot publish into a retired owner',
    () async {
      final writer = _Writer(Duration.zero);
      final entered = Completer<void>();
      final release = Completer<void>();
      writer.beforeWrite = () async {
        entered.complete();
        await release.future;
      };
      final pending = expectLater(
        writer.save(debounce: true),
        throwsStateError,
      );
      await entered.future;
      writer.queue.retire();
      release.complete();
      await pending;
      expect(writer.committed, 0);
      expect(writer.failures, 0);
    },
  );
}

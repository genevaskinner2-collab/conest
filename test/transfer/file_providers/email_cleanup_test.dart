import 'dart:async';

import 'package:conest/src/transfer/file_providers/email_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';

const _scope = (accountId: 'owner', mailbox: 'Sent', uidValidity: 12);
const _copy = (scope: _scope, uid: 42, binding: 'object-a');

final class _Outbox implements SentCopyJournal {
  SentCopy? sent = _copy;
  String? completed = _copy.binding;

  @override
  SentCopy? ownedCopy(String binding) {
    expect(binding, _copy.binding);
    return sent;
  }

  @override
  bool hasAuthenticatedCompletion(String binding) => completed == binding;
}

final class _Mailbox implements SentCopyMailbox {
  @override
  MailScope scope = _scope;
  @override
  Object selection = Object();
  final queued = Completer<void>();
  Completer<void>? dispatch;
  bool Function()? lastCheck;
  final messages = {42: 'object-a', 43: 'object-b'};
  int reads = 0;
  int deletes = 0;
  Completer<void>? pause;
  bool fail = false;
  bool failBeforeDispatch = false;
  bool skipCheck = false;
  bool ignoreDenial = false;

  @override
  Future<bool> matches(SentCopy copy) async {
    expect(copy, _copy);
    reads++;
    await pause?.future;
    return messages[copy.uid] == copy.binding;
  }

  @override
  Future<bool> deleteExact(
    SentCopy copy, {
    required bool Function() authorize,
  }) async {
    expect(copy, _copy);
    lastCheck = authorize;
    if (!queued.isCompleted) queued.complete();
    await dispatch?.future;
    if (failBeforeDispatch) throw StateError('queue closed');
    if (skipCheck) return true;
    if (!authorize()) return ignoreDenial;
    expect(scope, copy.scope);
    deletes++;
    if (fail) throw StateError('disconnected');
    return messages.remove(copy.uid) == copy.binding;
  }
}

void main() {
  late _Outbox outbox;
  late _Mailbox mailbox;
  EmailCleanup start() => EmailCleanup(_copy.binding, outbox, mailbox);

  setUp(() {
    outbox = _Outbox();
    mailbox = _Mailbox();
  });

  test('delivery without matching authenticated completion is inert', () async {
    for (final completion in [null, 'object-b']) {
      outbox.completed = completion;
      expect(await start().tryDelete(), isFalse);
    }
    expect(mailbox.reads, 0);
    expect(mailbox.deletes, 0);
  });

  test('restart needs local ownership and a valid matching UID', () async {
    for (final sent in [
      null,
      (scope: _scope, uid: 42, binding: 'object-b'),
      (scope: _scope, uid: 0, binding: _copy.binding),
      (scope: _scope, uid: 0x100000000, binding: _copy.binding),
    ]) {
      outbox.sent = sent;
      expect(await start().tryDelete(), isFalse);
    }
    expect(mailbox.reads, 0);
    expect(mailbox.deletes, 0);
  });

  test('UID is scoped to account, folder and UIDVALIDITY', () async {
    for (final scope in [
      (accountId: 'other', mailbox: 'Sent', uidValidity: 12),
      (accountId: 'owner', mailbox: 'Inbox', uidValidity: 12),
      (accountId: 'owner', mailbox: 'Sent', uidValidity: 13),
    ]) {
      mailbox.scope = scope;
      expect(await start().tryDelete(), isFalse);
    }
    expect(mailbox.reads, 0);
    expect(mailbox.deletes, 0);
  });

  test('an unrelated message at the recorded UID survives', () async {
    mailbox.messages[42] = 'object-b';
    expect(await start().tryDelete(), isFalse);
    expect(mailbox.deletes, 0);
  });

  for (final change in ['cancel', 'ownership', 'completion', 'mailbox']) {
    test('rechecks $change after the asynchronous read', () async {
      final cleanup = start();
      final pause = mailbox.pause = Completer<void>();
      final result = cleanup.tryDelete();
      expect(mailbox.reads, 1);
      switch (change) {
        case 'cancel':
          cleanup.cancel();
        case 'ownership':
          outbox.sent = null;
        case 'completion':
          outbox.completed = null;
        case 'mailbox':
          mailbox.scope = (
            accountId: 'owner',
            mailbox: 'Sent',
            uidValidity: 13,
          );
      }
      pause.complete();
      expect(await result, isFalse);
      expect(mailbox.deletes, 0);
    });
  }

  for (final change in ['cancel', 'ownership', 'completion', 'reconnect']) {
    test('queued delete refuses $change at dispatch', () async {
      final cleanup = start();
      final gate = mailbox.dispatch = Completer<void>();
      final result = cleanup.tryDelete();
      await mailbox.queued.future;
      switch (change) {
        case 'cancel':
          cleanup.cancel();
        case 'ownership':
          outbox.sent = null;
        case 'completion':
          outbox.completed = null;
        case 'reconnect':
          mailbox.selection = Object();
      }
      gate.complete();
      expect(await result, isFalse);
      expect(mailbox.deletes, 0);
      expect(mailbox.messages, {42: 'object-a', 43: 'object-b'});
    });
  }

  test('reselect during verification requires a fresh read', () async {
    final gate = mailbox.pause = Completer<void>();
    final result = start().tryDelete();
    mailbox.selection = Object();
    gate.complete();
    expect(await result, isFalse);
    expect(mailbox.queued.isCompleted, isFalse);
    expect(await start().tryDelete(), isTrue);
    expect(mailbox.reads, 2);
    expect(mailbox.deletes, 1);
  });

  test('concurrent attempts and restart delete only the owned copy', () async {
    final cleanup = start();
    final pending = cleanup.tryDelete();
    expect(await cleanup.tryDelete(), isFalse);
    expect(await pending, isTrue);
    expect(mailbox.lastCheck!(), isFalse);
    expect(await cleanup.tryDelete(), isFalse);
    expect(mailbox.reads, 1);
    expect(await start().tryDelete(), isFalse);
    expect(mailbox.deletes, 1);
    expect(mailbox.messages, {43: 'object-b'});
  });

  for (final skip in [true, false]) {
    final reason = skip ? 'missing' : 'denied';
    test('success with $reason authorization is ignored', () async {
      final cleanup = start();
      mailbox.skipCheck = skip;
      mailbox.ignoreDenial = !skip;
      final gate = mailbox.dispatch = Completer<void>();
      final result = cleanup.tryDelete();
      await mailbox.queued.future;
      if (!skip) outbox.completed = null;
      gate.complete();
      expect(await result, isFalse);
      expect(mailbox.deletes, 0);
      expect(mailbox.messages, {42: 'object-a', 43: 'object-b'});

      outbox.completed = _copy.binding;
      expect(mailbox.lastCheck!(), isFalse);
      mailbox.skipCheck = false;
      mailbox.ignoreDenial = false;
      expect(await cleanup.tryDelete(), isTrue);
      expect(mailbox.reads, 2);
      expect(mailbox.deletes, 1);
      expect(mailbox.messages, {43: 'object-b'});
    });
  }

  test('unused authorization expires before the next attempt', () async {
    final cleanup = start();
    mailbox.failBeforeDispatch = true;
    await expectLater(cleanup.tryDelete(), throwsStateError);
    final stale = mailbox.lastCheck!;
    mailbox.failBeforeDispatch = false;
    final retry = cleanup.tryDelete();
    expect(stale(), isFalse);
    expect(await retry, isTrue);
    expect(mailbox.deletes, 1);
  });

  test('retry after disconnect verifies ownership again', () async {
    final cleanup = start();
    mailbox.fail = true;
    await expectLater(cleanup.tryDelete(), throwsStateError);
    mailbox.fail = false;
    outbox.sent = null;
    expect(await cleanup.tryDelete(), isFalse);
    outbox.sent = _copy;
    expect(await cleanup.tryDelete(), isTrue);
    expect(mailbox.reads, 2);
    expect(mailbox.deletes, 2);
  });
}

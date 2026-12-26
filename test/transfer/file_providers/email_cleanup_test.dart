import 'dart:async';

import 'package:conest/src/transfer/file_providers/email_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';

const _scope = (accountId: 'owner', mailbox: 'Sent', uidValidity: 12);
final _copy = (scope: _scope, uid: 42, binding: 'a' * 64);
final _other = 'b' * 64;

final class _Outbox implements SentCopyJournal {
  bool allowed = true;
  @override
  bool permitsCleanup(SentCopy copy) => allowed && copy == sent;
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
  final messages = {42: _copy.binding, 43: _other};
  int reads = 0;
  int deletes = 0;
  Completer<void>? pause;
  bool fail = false;
  bool uncertainReply = false;
  bool ignoreDenial = false;
  bool skipGrant = false;
  bool exactExpunge = true;
  Object? retired;
  bool lostAfterRemoval = false;
  bool failBeforeDispatch = false;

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
    // Check and mutate in one synchronous turn for the mailbox owner.
    if (skipGrant) return true;
    if (!exactExpunge ||
        identical(selection, retired) ||
        messages[copy.uid] != copy.binding) {
      return false;
    }
    if (!authorize()) return ignoreDenial;
    expect(scope, copy.scope);
    deletes++;
    if (fail || uncertainReply || lostAfterRemoval) retired = selection;
    if (fail) throw StateError('disconnected');
    if (uncertainReply) return false;
    messages.remove(copy.uid);
    if (lostAfterRemoval) throw StateError('reply lost');
    return true;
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

  test('a different object arriving during queue wait survives', () async {
    final gate = mailbox.dispatch = Completer<void>();
    final result = start().tryDelete();
    await mailbox.queued.future;
    mailbox.messages[42] = _other;
    gate.complete();
    expect(await result, MailCleanupResult.skipped);
    expect(mailbox.messages[42], _other);
    expect(mailbox.deletes, 0);
  });

  test('independent cleanup attempts cannot both issue a command', () async {
    final gate = mailbox.dispatch = Completer<void>();
    final result = Future.wait([start().tryDelete(), start().tryDelete()]);
    await mailbox.queued.future;
    gate.complete();
    expect(
      (await result).where((won) => won == MailCleanupResult.deleted),
      hasLength(1),
    );
    expect(mailbox.deletes, 1);
  });

  test('delivery without matching authenticated completion is inert', () async {
    for (final completion in [null, _other]) {
      outbox.completed = completion;
      expect(await start().tryDelete(), MailCleanupResult.skipped);
    }
    expect(mailbox.reads, 0);
    expect(mailbox.deletes, 0);
  });

  test('restart needs local ownership and a valid matching UID', () async {
    for (final sent in [
      null,
      (scope: _scope, uid: 42, binding: _other),
      (scope: _scope, uid: 0, binding: _copy.binding),
      (scope: _scope, uid: 0x100000000, binding: _copy.binding),
    ]) {
      outbox.sent = sent;
      expect(await start().tryDelete(), MailCleanupResult.skipped);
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
      expect(await start().tryDelete(), MailCleanupResult.skipped);
    }
    expect(mailbox.reads, 0);
    expect(mailbox.deletes, 0);
  });

  test('invalid UIDVALIDITY is denied even when the scope matches', () async {
    for (final value in [0, -1, 0x100000000]) {
      final scope = (accountId: 'owner', mailbox: 'Sent', uidValidity: value);
      mailbox.scope = scope;
      outbox.sent = (scope: scope, uid: 42, binding: _copy.binding);
      expect(await start().tryDelete(), MailCleanupResult.skipped);
    }
    expect(mailbox.reads, 0);
    expect(mailbox.deletes, 0);
  });

  test('an unrelated message at the recorded UID survives', () async {
    mailbox.messages[42] = _other;
    expect(await start().tryDelete(), MailCleanupResult.skipped);
    expect(mailbox.deletes, 0);
  });

  for (final change in [
    'cancel',
    'ownership',
    'permission',
    'completion',
    'mailbox',
  ]) {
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
        case 'permission':
          outbox.allowed = false;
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
      expect(await result, MailCleanupResult.skipped);
      expect(mailbox.deletes, 0);
    });
  }

  for (final change in [
    'cancel',
    'ownership',
    'permission',
    'completion',
    'reconnect',
    'mailbox',
  ]) {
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
        case 'permission':
          outbox.allowed = false;
        case 'completion':
          outbox.completed = null;
        case 'mailbox':
          mailbox.scope = (
            accountId: 'other',
            mailbox: 'Sent',
            uidValidity: 12,
          );
        case 'reconnect':
          mailbox.selection = Object();
      }
      gate.complete();
      expect(await result, MailCleanupResult.skipped);
      expect(mailbox.deletes, 0);
      expect(mailbox.messages, {42: _copy.binding, 43: _other});
    });
  }

  test('reselect during verification requires a fresh read', () async {
    final gate = mailbox.pause = Completer<void>();
    final result = start().tryDelete();
    mailbox.selection = Object();
    gate.complete();
    expect(await result, MailCleanupResult.skipped);
    expect(mailbox.queued.isCompleted, isFalse);
    expect(await start().tryDelete(), MailCleanupResult.deleted);
    expect(mailbox.reads, 2);
    expect(mailbox.deletes, 1);
  });

  test('concurrent attempts and restart delete only the owned copy', () async {
    final cleanup = start();
    final pending = cleanup.tryDelete();
    expect(await cleanup.tryDelete(), MailCleanupResult.skipped);
    expect(await pending, MailCleanupResult.deleted);
    expect(mailbox.lastCheck!(), isFalse);
    expect(await cleanup.tryDelete(), MailCleanupResult.skipped);
    expect(mailbox.reads, 1);
    expect(await start().tryDelete(), MailCleanupResult.skipped);
    expect(mailbox.deletes, 1);
    expect(mailbox.messages, {43: _other});
  });

  test('unused authorization expires before the next attempt', () async {
    final cleanup = start();
    mailbox.failBeforeDispatch = true;
    await expectLater(cleanup.tryDelete(), throwsStateError);
    final stale = mailbox.lastCheck!;
    mailbox.failBeforeDispatch = false;
    final retry = cleanup.tryDelete();
    expect(stale(), isFalse);
    expect(await retry, MailCleanupResult.deleted);
    expect(mailbox.deletes, 1);
  });

  for (final outcome in ['error', 'false', 'lost reply']) {
    test('a consumed grant is uncertain after $outcome', () async {
      final cleanup = start();
      mailbox.fail = outcome == 'error';
      mailbox.uncertainReply = outcome == 'false';
      mailbox.lostAfterRemoval = outcome == 'lost reply';
      expect(await cleanup.tryDelete(), MailCleanupResult.uncertain);
      expect(mailbox.lastCheck!(), isFalse);
      mailbox.fail = mailbox.uncertainReply = mailbox.lostAfterRemoval = false;
      expect(await cleanup.tryDelete(), MailCleanupResult.skipped);
      expect(await start().tryDelete(), MailCleanupResult.skipped);
      expect(mailbox.deletes, 1);
      mailbox.selection = Object();
      outbox.sent = null;
      expect(await start().tryDelete(), MailCleanupResult.skipped);
      outbox.sent = _copy;
      final removed = outcome == 'lost reply';
      expect(
        await start().tryDelete(),
        removed ? MailCleanupResult.skipped : MailCleanupResult.deleted,
      );
      expect(mailbox.reads, 3);
      expect(mailbox.deletes, removed ? 1 : 2);
      expect(mailbox.messages, {43: _other});
    });
  }

  test(
    'unsupported exact expunge or success without a grant cannot confirm deletion',
    () async {
      mailbox.exactExpunge = false;
      expect(await start().tryDelete(), MailCleanupResult.skipped);
      mailbox.skipGrant = true;
      expect(await start().tryDelete(), MailCleanupResult.skipped);
      expect(mailbox.lastCheck!(), isFalse);
      expect(mailbox.deletes, 0);
      expect(mailbox.messages, {42: _copy.binding, 43: _other});
    },
  );

  test('invalid bindings cannot reach the journal or mailbox', () async {
    for (final bad in ['', 'object', 'z' * 64, '0' * 65]) {
      expect(
        await EmailCleanup(bad, outbox, mailbox).tryDelete(),
        MailCleanupResult.skipped,
      );
    }
    expect(mailbox.reads, 0);
  });

  for (final skip in [true, false]) {
    final reason = skip ? 'missing' : 'denied';
    test('success with $reason authorization is ignored', () async {
      final cleanup = start();
      mailbox.skipGrant = skip;
      mailbox.ignoreDenial = !skip;
      final gate = mailbox.dispatch = Completer<void>();
      final result = cleanup.tryDelete();
      await mailbox.queued.future;
      if (!skip) outbox.completed = null;
      gate.complete();
      expect(await result, MailCleanupResult.skipped);
      expect(mailbox.deletes, 0);
      expect(mailbox.messages, {42: _copy.binding, 43: _other});

      outbox.completed = _copy.binding;
      expect(mailbox.lastCheck!(), isFalse);
      mailbox.skipGrant = false;
      mailbox.ignoreDenial = false;
      expect(await cleanup.tryDelete(), MailCleanupResult.deleted);
      expect(mailbox.reads, 2);
      expect(mailbox.deletes, 1);
      expect(mailbox.messages, {43: _other});
    });
  }
}

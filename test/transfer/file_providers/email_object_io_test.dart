import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/email/carrier_mail.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderDescriptor _object({
  String membership = 'membership',
  String recipient = 'peer',
}) => ProviderDescriptor(
  providerId: 'email',
  transferId: 'transfer',
  objectId: 'piece',
  recipientId: recipient,
  length: 2,
  digest: sha256.convert([1, 2]).toString(),
  expiresAtMs: 2000,
  groupId: 'group',
  membershipId: membership,
);

// Represents one established, bounded authoritative namespace. Only this
// synthetic disk survives reopening the adapter. No production storage.
final class _Journal {
  final Set<(String, String)> committed = {};
  int capacity = 4;
  bool missing = false;
  bool corrupt = false;
  bool failWrite = false;
  int submissions = 0;
  bool reserve(String account, ProviderDescriptor pinned) {
    if (missing || corrupt || committed.length >= capacity) return false;
    if (failWrite) throw StateError('durability failed');
    return committed.add((account, pinned.binding));
  }
}

final class _Mail implements ObjectSmtp, ObjectImap {
  _Mail({_Journal? journal, this.account = 'local', ProviderDescriptor? pinned})
    : journal = journal ?? _Journal(),
      pinned = pinned ?? _object();

  final _Journal journal;
  final String account;
  final ProviderDescriptor pinned;
  @override
  Object incarnation = Object();
  bool member = true;
  bool retention = true;
  bool signed = true;
  int now = 1000;
  Completer<void>? commitGate;
  final committing = Completer<void>();
  final committed = Completer<void>();
  Completer<void>? ack;
  Uint8List? submitted;
  bool immutable = false;
  bool dispatchedWithMarker = false;

  @override
  bool permits(ProviderDescriptor descriptor) =>
      descriptor.binding == pinned.binding &&
      member &&
      retention &&
      signed &&
      now < pinned.expiresAtMs;

  @override
  Future<bool> reserve(
    ProviderDescriptor descriptor,
    Future<void> cancelled,
  ) async {
    if (!permits(descriptor) || !identical(cancelled, stop)) return false;
    final original = incarnation;
    committing.complete();
    await commitGate?.future;
    // A write already in progress may commit after cancellation.
    final won = journal.reserve(account, pinned);
    committed.complete();
    return won && permits(descriptor) && identical(original, incarnation);
  }

  final piece = Uint8List.fromList([1, 2]);
  Uint8List? message = Uint8List.fromList([7, 8, 9]);
  Uint8List? decoded = Uint8List.fromList([1, 2]);
  final encoding = Completer<void>();
  int expectedLength = 2;
  final calls = <String>[];
  Future<void>? stop;
  void Function()? onSubmit;
  final queued = Completer<void>();
  Completer<void>? release;
  bool Function()? lastCheck;
  Completer<void>? delayDecode;

  @override
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled) async {
    calls.add('encode');
    stop = cancelled;
    if (!encoding.isCompleted) encoding.complete();
    await Future<void>.value();
    expect(sealed, [1, 2]);
    return message!;
  }

  @override
  Future<void> submit(
    Uint8List bytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    lastCheck = authorize;
    queued.complete();
    await release?.future;
    if (!authorize()) return;
    calls.add('submit');
    dispatchedWithMarker = journal.committed.contains((
      account,
      pinned.binding,
    ));
    submitted = bytes;
    journal.submissions++;
    try {
      final first = bytes.first;
      bytes[0] = first;
    } on UnsupportedError {
      immutable = true;
    }
    onSubmit?.call();
    await ack?.future;
  }

  @override
  Future<Uint8List?> peek(int maxBytes, Future<void> cancelled) async {
    calls.add('peek');
    stop = cancelled;
    expect(maxBytes, maxCarrierMailBytes);
    return message;
  }

  @override
  Future<Uint8List?> decode(
    Uint8List bytes,
    int maxBytes,
    Future<void> cancelled,
  ) async {
    calls.add('decode');
    expect(cancelled, same(stop));
    expect(bytes, message);
    expect(bytes, isNot(same(message)));
    expect(maxBytes, expectedLength);
    await delayDecode?.future;
    return decoded;
  }
}

void main() {
  final digest = sha256.convert([1, 2]).toString();
  late _Mail mail;
  late EmailObjectIo io;
  late bool allowed;

  setUp(() {
    mail = _Mail();
    allowed = true;
    io = EmailObjectIo(2, digest, () => allowed);
  });

  test('invalid lengths and denied access never touch a port', () async {
    for (final length in [0, -1, maxCarrierMailBytes + 1]) {
      final attempt = EmailObjectIo(length, digest, () => true);
      expect(await attempt.fetch(mail), isNull);
    }
    expect(
      await io.send(mail, Uint8List(1), descriptor: mail.pinned),
      MailSubmission.skipped,
    );
    allowed = false;
    expect(await EmailObjectIo(2, digest, () => allowed).fetch(mail), isNull);
    expect(mail.calls, isEmpty);
  });

  test('malformed digests never reach either port', () async {
    for (final value in ['', digest.toUpperCase(), '${digest}0']) {
      final sender = EmailObjectIo(2, value, () => true);
      expect(
        await sender.send(mail, mail.piece, descriptor: mail.pinned),
        MailSubmission.skipped,
      );
      expect(await EmailObjectIo(2, value, () => true).fetch(mail), isNull);
    }
    expect(mail.calls, isEmpty);
  });

  test('same-length substitution cannot be sent or delivered', () async {
    final other = Uint8List.fromList([2, 1]);
    expect(
      await io.send(mail, other, descriptor: mail.pinned),
      MailSubmission.skipped,
    );
    expect(mail.calls, isEmpty);
    mail.decoded = other;
    expect(await EmailObjectIo(2, digest, () => true).fetch(mail), isNull);
    expect(mail.calls, ['peek', 'decode']);
  });

  test('large decoded pieces are checked against the signed digest', () async {
    const size = 65537;
    final bytes = Uint8List(size);
    final hash = sha256.convert(bytes).toString();
    mail.expectedLength = size;
    mail.decoded = bytes;
    final copy = await EmailObjectIo(size, hash, () => true).fetch(mail);
    bytes.last = 1;
    expect(copy?.last, 0);
    expect(await EmailObjectIo(size, hash, () => true).fetch(mail), isNull);
  });

  test('revocation while verifying stops encoding', () async {
    final pending = io.send(mail, mail.piece, descriptor: mail.pinned);
    allowed = false;
    expect(await pending, MailSubmission.skipped);
    expect(mail.calls, isEmpty);
  });

  test('snapshots input and submits once even with concurrent calls', () async {
    final pending = io.send(mail, mail.piece, descriptor: mail.pinned);
    mail.piece[0] = 4;
    expect(
      await io.send(mail, mail.piece, descriptor: mail.pinned),
      MailSubmission.skipped,
    );
    expect(await pending, MailSubmission.accepted);
    expect(mail.submitted, [7, 8, 9]);
    expect(mail.immutable, isTrue);
    expect(mail.dispatchedWithMarker, isTrue);
    expect(mail.calls, ['encode', 'submit']);
  });

  test('SMTP checks the complete encoded message size', () async {
    for (final size in [0, maxCarrierMailBytes + 1, maxCarrierMailBytes]) {
      mail.message = Uint8List(size);
      final attempt = EmailObjectIo(2, digest, () => true);
      final result = await attempt.send(
        mail,
        mail.piece,
        descriptor: mail.pinned,
      );
      expect(
        result,
        size == maxCarrierMailBytes
            ? MailSubmission.accepted
            : MailSubmission.skipped,
      );
    }
    expect(mail.calls, ['encode', 'encode', 'encode', 'submit']);
  });

  test('cancellation during encoding prevents submission', () async {
    final pending = io.send(mail, mail.piece, descriptor: mail.pinned);
    await mail.encoding.future;
    io.cancel();
    await mail.stop;
    expect(await pending, MailSubmission.skipped);
    expect(mail.calls, ['encode']);
  });

  for (final change in ['cancel', 'revoke']) {
    test('queued SMTP refuses $change at dispatch', () async {
      final gate = mail.release = Completer<void>();
      final result = io.send(mail, mail.piece, descriptor: mail.pinned);
      await mail.queued.future;
      if (change == 'cancel') {
        io.cancel();
      } else {
        allowed = false;
      }
      gate.complete();
      expect(await result, MailSubmission.uncertain);
      allowed = true;
      expect(mail.lastCheck!(), isFalse);
      expect(mail.calls, ['encode']);
    });
  }

  test('failed queue cannot reuse its authorization', () async {
    final gate = mail.release = Completer<void>();
    final result = io.send(mail, mail.piece, descriptor: mail.pinned);
    await mail.queued.future;
    gate.completeError(TimeoutException('queue'));
    expect(await result, MailSubmission.uncertain);
    expect(mail.lastCheck!(), isFalse);
    expect(mail.calls, ['encode']);
  });

  test('lost SMTP acknowledgement leaves delivery uncertain', () async {
    mail.onSubmit = () {
      expect(mail.lastCheck!(), isFalse);
      throw TimeoutException('ack');
    };
    expect(
      await io.send(mail, mail.piece, descriptor: mail.pinned),
      MailSubmission.uncertain,
    );
    expect(
      await io.send(mail, mail.piece, descriptor: mail.pinned),
      MailSubmission.skipped,
    );
    expect(mail.calls, ['encode', 'submit']);
  });

  test('cancellation during submission leaves delivery uncertain', () async {
    mail.onSubmit = io.cancel;
    expect(
      await io.send(mail, mail.piece, descriptor: mail.pinned),
      MailSubmission.uncertain,
    );
    expect(
      await io.send(mail, mail.piece, descriptor: mail.pinned),
      MailSubmission.skipped,
    );
    expect(mail.calls, ['encode', 'submit']);
  });

  test('missing, empty and oversized mail never reaches decode', () async {
    for (final size in [null, 0, maxCarrierMailBytes + 1]) {
      mail.message = size == null ? null : Uint8List(size);
      expect(await EmailObjectIo(2, digest, () => true).fetch(mail), isNull);
    }
    expect(mail.calls, ['peek', 'peek', 'peek']);
  });

  test('authorization lost during peek prevents decoding', () async {
    final pending = io.fetch(mail);
    allowed = false;
    expect(await pending, isNull);
    expect(mail.calls, ['peek']);
  });

  test('rejects failed authentication and wrong decoded lengths', () async {
    for (final size in [null, 1, 3]) {
      mail.decoded = size == null ? null : Uint8List(size);
      expect(await EmailObjectIo(2, digest, () => true).fetch(mail), isNull);
    }
    expect(mail.calls, ['peek', 'decode', 'peek', 'decode', 'peek', 'decode']);
  });

  test('late decode is discarded and restart reads a fresh copy', () async {
    final gate = mail.delayDecode = Completer<void>();
    final pending = io.fetch(mail);
    await Future<void>.delayed(Duration.zero);
    expect(mail.calls, ['peek', 'decode']);
    io.cancel();
    gate.complete();
    expect(await pending, isNull);
    expect(await io.fetch(mail), isNull);
    final copy = await EmailObjectIo(2, digest, () => allowed).fetch(mail);
    mail.decoded![0] = 5;
    expect(copy, [1, 2]);
    expect(mail.calls, ['peek', 'decode', 'peek', 'decode']);
  });

  Future<MailSubmission> send(
    _Mail owner, {
    EmailObjectIo? attempt,
    ProviderDescriptor? descriptor,
  }) => (attempt ?? EmailObjectIo(2, digest, () => true)).send(
    owner,
    owner.piece,
    descriptor: descriptor ?? owner.pinned,
  );

  test(
    'concurrent adapters have one winner and reopening cannot resend',
    () async {
      final other = _Mail(journal: mail.journal);
      final gate = Completer<void>();
      mail.commitGate = other.commitGate = gate;
      final first = send(mail);
      final second = send(other);
      await Future.wait([mail.committing.future, other.committing.future]);
      expect(mail.journal.submissions, 0);
      gate.complete();
      expect(
        await Future.wait([first, second]),
        unorderedEquals([MailSubmission.accepted, MailSubmission.uncertain]),
      );
      expect(
        await send(_Mail(journal: mail.journal)),
        MailSubmission.uncertain,
      );
      expect(mail.journal.submissions, 1);
      expect(mail.journal.committed, hasLength(1));
    },
  );

  test('the owner checks the complete binding and isolates accounts', () async {
    final journal = mail.journal;
    final other = _object(membership: 'other');
    expect(await send(mail, descriptor: other), MailSubmission.skipped);
    expect(mail.calls, isEmpty);
    expect(journal.committed, isEmpty);
    expect(await send(mail), MailSubmission.accepted);
    expect(
      await send(_Mail(journal: journal, account: 'second')),
      MailSubmission.accepted,
    );
    expect(
      await send(_Mail(journal: journal, pinned: other)),
      MailSubmission.accepted,
    );
    expect(
      await send(
        _Mail(
          journal: journal,
          pinned: _object(recipient: 'other'),
        ),
      ),
      MailSubmission.accepted,
    );
    expect(journal.committed, hasLength(4));
    expect(journal.submissions, 4);
  });

  test('permission lookup failure after dispatch is uncertain', () async {
    var offline = false;
    final attempt = EmailObjectIo(2, digest, () {
      if (offline) throw TimeoutException('permission lookup');
      return true;
    });
    mail.onSubmit = () => offline = true;
    expect(await send(mail, attempt: attempt), MailSubmission.uncertain);
    offline = false;
    expect(await send(mail, attempt: attempt), MailSubmission.skipped);
    expect(mail.lastCheck!(), isFalse);
    expect(mail.calls, ['encode', 'submit']);
  });

  test('failed dispatch check never submits a message', () async {
    final gate = mail.release = Completer<void>();
    final attempt = EmailObjectIo(2, digest, () {
      if (!allowed) throw TimeoutException('permission lookup');
      return true;
    });
    final result = send(mail, attempt: attempt);
    await mail.queued.future;
    allowed = false;
    gate.complete();
    expect(await result, MailSubmission.uncertain);
    allowed = true;
    expect(mail.lastCheck!(), isFalse);
    expect(mail.calls, ['encode']);
  });

  for (final copy in ['valid', 'missing', 'untrusted', 'changed']) {
    test('restart after lost reply is read-only with $copy mail', () async {
      mail.onSubmit = () => throw TimeoutException('lost reply');
      expect(await send(mail, attempt: io), MailSubmission.uncertain);
      expect(mail.calls, ['encode', 'submit']);

      expect(mail.dispatchedWithMarker, isTrue);
      final journal = mail.journal;
      final restored = _Mail(journal: journal);
      if (copy == 'missing') restored.message = null;
      if (copy == 'untrusted') restored.decoded = null;
      if (copy == 'changed') restored.decoded = Uint8List.fromList([2, 1]);
      final recovery = EmailObjectIo.recoverUncertain(2, digest, () => allowed);
      Future<MailSubmission> retry() => send(restored, attempt: recovery);

      expect(await retry(), MailSubmission.skipped);
      expect(restored.calls, isEmpty);
      final result = await recovery.fetch(restored);
      expect(result, copy == 'valid' ? mail.piece : isNull);
      expect(await retry(), MailSubmission.skipped);
      expect(await recovery.fetch(restored), isNull);
      expect(restored.calls, ['peek', if (copy != 'missing') 'decode']);

      final fresh = _Mail(journal: journal);
      expect(await send(fresh), MailSubmission.uncertain);
      expect(fresh.calls, ['encode']);
      expect(journal.committed.single, (mail.account, mail.pinned.binding));
      expect(journal.submissions, 1);
    });
  }

  test('revocation while recovering discards the decoded copy', () async {
    final recovery = EmailObjectIo.recoverUncertain(2, digest, () => allowed);
    final gate = mail.delayDecode = Completer<void>();
    final pending = recovery.fetch(mail);
    await Future<void>.delayed(Duration.zero);
    expect(mail.calls, ['peek', 'decode']);
    allowed = false;
    gate.complete();
    expect(await pending, isNull);
    allowed = true;
    expect(await send(mail, attempt: recovery), MailSubmission.skipped);
    expect(mail.calls, ['peek', 'decode']);
  });
}

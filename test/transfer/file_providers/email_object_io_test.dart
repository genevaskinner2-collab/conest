import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/email/carrier_mail.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_submission.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderDescriptor _object({
  String? membership = 'membership',
  String provider = 'email',
  int expiry = 2000,
  String recipient = 'peer',
  int length = 2,
  String? digest,
}) => ProviderDescriptor(
  providerId: provider,
  transferId: 'transfer',
  objectId: 'piece',
  recipientId: recipient,
  length: length,
  digest: digest ?? sha256.convert([1, 2]).toString(),
  expiresAtMs: expiry,
  groupId: membership == null ? null : 'group',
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

  void Function()? onPermit;

  @override
  bool permits(ProviderDescriptor descriptor) {
    onPermit?.call();
    return descriptor.binding == pinned.binding &&
        member &&
        retention &&
        signed &&
        now < pinned.expiresAtMs;
  }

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
  Completer<void>? encodeGate;
  final calls = <String>[];
  Future<void>? stop;
  void Function()? onSubmit;
  final queued = Completer<void>();
  Completer<void>? release;
  bool Function()? lastCheck;
  @override
  Object selection = Object();
  bool skipReadGrant = false;
  bool Function()? readGrant;
  late String receivedBinding = pinned.binding;
  final waitingToRead = Completer<void>();
  Completer<void>? readTurn;
  final reading = Completer<void>();
  Completer<void>? delayPeek;
  final decoding = Completer<void>();
  Completer<void>? delayDecode;

  Future<void> blockRead(String phase, Completer<void> gate) {
    switch (phase) {
      case 'paced':
        readTurn = gate;
        return waitingToRead.future;
      case 'peek':
        delayPeek = gate;
        return reading.future;
      case 'decode':
        delayDecode = gate;
        return decoding.future;
      default:
        throw ArgumentError(phase);
    }
  }

  @override
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled) async {
    calls.add('encode');
    stop = cancelled;
    if (!encoding.isCompleted) encoding.complete();
    await Future<void>.value();
    if (encodeGate != null) await encodeGate!.future;
    expectSync(sealed, [1, 2]);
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
  Future<Uint8List?> peek(
    int maxBytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    stop = cancelled;
    readGrant = authorize;
    expect(maxBytes, maxCarrierMailBytes);
    if (!waitingToRead.isCompleted) waitingToRead.complete();
    if (readTurn != null) await readTurn!.future;
    if (skipReadGrant) return message;
    if (!authorize()) return null;
    calls.add('peek');
    if (!reading.isCompleted) reading.complete();
    if (delayPeek != null) await delayPeek!.future;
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
    expect(maxBytes, pinned.length);
    if (!decoding.isCompleted) decoding.complete();
    await delayDecode?.future;
    return receivedBinding == pinned.binding ? decoded : null;
  }
}

void main() {
  group('direct submission', _submissionTests);

  final digest = sha256.convert([1, 2]).toString();
  late _Mail mail;
  late EmailObjectIo io;
  late bool allowed;

  setUp(() {
    mail = _Mail();
    allowed = true;
    io = EmailObjectIo(2, digest, () => allowed);
  });

  Future<Uint8List?> readAgain({String? digest}) {
    final offer = mail.pinned;
    final reader = EmailObjectIo(
      offer.length,
      digest ?? offer.digest,
      () => allowed,
    );
    return reader.fetch(mail, descriptor: offer);
  }

  test('invalid lengths and denied access never touch a port', () async {
    for (final length in [0, -1, maxCarrierMailBytes + 1]) {
      final attempt = EmailObjectIo(length, digest, () => true);
      expect(await attempt.fetch(mail, descriptor: mail.pinned), isNull);
    }
    expect(
      await io.send(mail, Uint8List(1), descriptor: mail.pinned),
      MailSubmission.skipped,
    );
    allowed = false;
    expect(await readAgain(), isNull);
    expect(mail.calls, isEmpty);
  });

  test('malformed digests never reach either port', () async {
    for (final value in ['', digest.toUpperCase(), '${digest}0']) {
      final sender = EmailObjectIo(2, value, () => true);
      expect(
        await sender.send(mail, mail.piece, descriptor: mail.pinned),
        MailSubmission.skipped,
      );
      expect(await readAgain(digest: value), isNull);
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
    expect(await readAgain(), isNull);
    expect(mail.calls, ['peek', 'decode']);
  });

  test('large decoded pieces are checked against the signed digest', () async {
    const size = 65537;
    final bytes = Uint8List(size);
    final hash = sha256.convert(bytes).toString();
    mail = _Mail(
      pinned: _object(length: size, digest: hash, membership: null),
    );
    mail.decoded = bytes;
    final copy = await readAgain();
    bytes.last = 1;
    expect(copy?.last, 0);
    expect(await readAgain(), isNull);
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

  test('a different offer or piece cannot start a mailbox read', () async {
    for (final other in [
      _object(membership: 'other'),
      _object(recipient: 'other'),
      _object(membership: null),
    ]) {
      final reader = EmailObjectIo(2, digest, () => true);
      expect(await reader.fetch(mail, descriptor: other), isNull);
    }
    for (final reader in [
      EmailObjectIo(1, digest, () => true),
      EmailObjectIo(2, sha256.convert([2, 1]).toString(), () => true),
    ]) {
      expect(await reader.fetch(mail, descriptor: mail.pinned), isNull);
    }
    expect(mail.waitingToRead.isCompleted, isFalse);
    expect(mail.calls, isEmpty);
  });

  test('an IMAP response without a read grant cannot be decoded', () async {
    mail.skipReadGrant = true;
    expect(await io.fetch(mail, descriptor: mail.pinned), isNull);
    expect(mail.readGrant!(), isFalse);
    expect(mail.calls, isEmpty);
  });

  test('failed read queue retires its unused grant', () async {
    final turn = mail.readTurn = Completer<void>();
    final attempt = io.fetch(mail, descriptor: mail.pinned);
    await mail.waitingToRead.future;
    turn.completeError(TimeoutException('queue'));
    await expectLater(attempt, throwsA(isA<TimeoutException>()));
    expect(mail.readGrant!(), isFalse);
    expect(mail.calls, isEmpty);
  });

  test(
    'IMAP account guard can revoke the separate grant before peek',
    () async {
      final gate = mail.readTurn = Completer<void>();
      final attempt = io.fetch(mail, descriptor: mail.pinned);
      await mail.waitingToRead.future;
      mail.onPermit = () => allowed = false;
      gate.complete();
      expect(await attempt, isNull);
      expect(mail.readGrant!(), isFalse);
      expect(mail.calls, isEmpty);
    },
  );

  test('fresh reads each have exactly one grant and a new snapshot', () async {
    final gate = mail.delayPeek = Completer<void>();
    final first = io.fetch(mail, descriptor: mail.pinned);
    await mail.reading.future;
    expect(mail.readGrant!(), isFalse);
    gate.complete();
    final bytes = await first;
    expect(bytes, [1, 2]);
    bytes![0] = 4;
    expect(await io.fetch(mail, descriptor: mail.pinned), isNull);
    for (var i = 0; i < 2; i++) {
      final next = EmailObjectIo(2, digest, () => true);
      expect(await next.fetch(mail, descriptor: mail.pinned), [1, 2]);
      expect(mail.readGrant!(), isFalse);
    }
    expect(mail.calls, ['peek', 'decode', 'peek', 'decode', 'peek', 'decode']);
  });

  for (final phase in ['admission', 'paced', 'peek', 'decode']) {
    for (final reason in [
      if (phase != 'admission') ...['account', 'selection'],
      'membership',
      'retention',
      'signature',
      'expiry',
      'policy',
    ]) {
      test('IMAP refuses loss of $reason at $phase', () async {
        void revoke() {
          switch (reason) {
            case 'account':
              mail.incarnation = Object();
            case 'selection':
              mail.selection = Object();
            case 'membership':
              mail.member = false;
            case 'retention':
              mail.retention = false;
            case 'signature':
              mail.signed = false;
            case 'expiry':
              mail.now = mail.pinned.expiresAtMs;
            default:
              allowed = false;
          }
        }

        final gate = Completer<void>();
        final blocked = phase == 'admission'
            ? null
            : mail.blockRead(phase, gate);
        if (blocked == null) revoke();
        final attempt = io.fetch(mail, descriptor: mail.pinned);
        if (blocked != null) {
          await blocked;
          revoke();
          gate.complete();
        }
        expect(await attempt, isNull);
        expect(mail.waitingToRead.isCompleted, phase != 'admission');
        expect(mail.calls, [
          if (phase == 'peek' || phase == 'decode') 'peek',
          if (phase == 'decode') 'decode',
        ]);
      });
    }
  }

  test('expiry while hashing a large piece prevents publication', () async {
    final bytes = Uint8List(65537);
    final hash = sha256.convert(bytes).toString();
    mail = _Mail(
      pinned: _object(length: bytes.length, digest: hash, membership: null),
    )..decoded = bytes;
    final reader = EmailObjectIo(bytes.length, hash, () {
      if (mail.decoding.isCompleted) {
        scheduleMicrotask(() => mail.now = mail.pinned.expiresAtMs);
      }
      return true;
    });
    expect(await reader.fetch(mail, descriptor: mail.pinned), isNull);
    expect(mail.calls, ['peek', 'decode']);
    expect(mail.now, mail.pinned.expiresAtMs);
  });

  for (final phase in ['paced', 'peek', 'decode']) {
    test(
      'IMAP cancellation ends blocked $phase and absorbs late errors',
      () async {
        final gate = Completer<void>();
        final blocked = mail.blockRead(phase, gate);
        var finished = false;
        final attempt = io
            .fetch(mail, descriptor: mail.pinned)
            .whenComplete(() => finished = true);
        await blocked;
        expect(finished, isFalse);
        io.cancel();
        await pumpEventQueue(times: 1);
        expect(finished, isTrue);
        expect(await attempt, isNull);
        expect(mail.readGrant!(), isFalse);
        gate.completeError(TimeoutException('late'));
        await pumpEventQueue(times: 1);
        expect(mail.calls, [
          if (phase != 'paced') 'peek',
          if (phase == 'decode') 'decode',
        ]);
      },
    );
  }

  test('missing, empty and oversized mail never reaches decode', () async {
    for (final size in [null, 0, maxCarrierMailBytes + 1]) {
      mail.message = size == null ? null : Uint8List(size);
      expect(await readAgain(), isNull);
    }
    expect(mail.calls, ['peek', 'peek', 'peek']);
  });

  test('authorization lost during peek prevents decoding', () async {
    final pending = io.fetch(mail, descriptor: mail.pinned);
    allowed = false;
    expect(await pending, isNull);
    expect(mail.calls, ['peek']);
  });

  test('rejects failed authentication and wrong decoded lengths', () async {
    for (final size in [null, 1, 3]) {
      mail.decoded = size == null ? null : Uint8List(size);
      expect(await readAgain(), isNull);
    }
    expect(mail.calls, ['peek', 'decode', 'peek', 'decode', 'peek', 'decode']);
  });

  test('identical bytes from another signed offer fail decoding', () async {
    mail.receivedBinding = _object(recipient: 'other').binding;
    expect(await io.fetch(mail, descriptor: mail.pinned), isNull);
    expect(mail.calls, ['peek', 'decode']);
  });

  test('late decode is discarded and restart reads a fresh copy', () async {
    final gate = mail.delayDecode = Completer<void>();
    final pending = io.fetch(mail, descriptor: mail.pinned);
    await mail.decoding.future;
    expect(mail.calls, ['peek', 'decode']);
    io.cancel();
    gate.complete();
    expect(await pending, isNull);
    expect(await io.fetch(mail, descriptor: mail.pinned), isNull);
    final copy = await readAgain();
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

  test(
    'full journal refuses admission without evicting an earlier marker',
    () async {
      final journal = mail.journal..capacity = 1;
      expect(await send(mail), MailSubmission.accepted);
      expect(
        await send(_Mail(journal: journal, account: 'other')),
        MailSubmission.uncertain,
      );
      expect(journal.committed.single, ('local', mail.pinned.binding));
      expect(journal.submissions, 1);
    },
  );

  for (final damaged in ['missing', 'corrupt', 'write failure']) {
    test('established journal refuses $damaged', () async {
      final journal = mail.journal
        ..missing = damaged == 'missing'
        ..corrupt = damaged == 'corrupt'
        ..failWrite = damaged == 'write failure';
      expect(await send(mail), MailSubmission.uncertain);
      expect(journal.submissions, 0);
      expect(journal.committed, isEmpty);
    });
  }

  test('encoded bytes are snapshotted before persistence', () async {
    final gate = mail.commitGate = Completer<void>();
    final result = send(mail);
    await mail.committing.future;
    mail.message![0] = 123;
    expect(mail.queued.isCompleted, isFalse);
    gate.complete();
    expect(await result, MailSubmission.accepted);
    expect(mail.submitted, [7, 8, 9]);
    expect(mail.immutable, isTrue);
  });

  test('cancel before reserve never opens the journal', () async {
    io.cancel();
    expect(await send(mail, attempt: io), MailSubmission.skipped);
    expect(mail.committing.isCompleted, isFalse);
    expect(mail.journal.committed, isEmpty);
  });

  test(
    'cancel during persistence preserves uncertainty even if it commits late',
    () async {
      final gate = mail.commitGate = Completer<void>();
      final result = send(mail, attempt: io);
      await mail.committing.future;
      io.cancel();
      expect(await result, MailSubmission.uncertain);
      gate.complete();
      await mail.committed.future;
      expect(mail.queued.isCompleted, isFalse);
      expect(
        await send(_Mail(journal: mail.journal)),
        MailSubmission.uncertain,
      );
      expect(mail.journal.submissions, 0);
    },
  );

  for (final stage in ['encoding', 'reserve', 'paced']) {
    for (final reason in [
      'session',
      'membership',
      'retention',
      'signature',
      'expiry',
      'policy',
    ]) {
      test('losing $reason during $stage prevents submission', () async {
        final gate = Completer<void>();
        if (stage == 'reserve') mail.commitGate = gate;
        if (stage == 'paced') mail.release = gate;
        final result = send(mail, attempt: io);
        await switch (stage) {
          'encoding' => mail.encoding.future,
          'reserve' => mail.committing.future,
          _ => mail.queued.future,
        };
        switch (reason) {
          case 'session':
            mail.incarnation = Object();
          case 'membership':
            mail.member = false;
          case 'retention':
            mail.retention = false;
          case 'signature':
            mail.signed = false;
          case 'expiry':
            mail.now = mail.pinned.expiresAtMs;
          default:
            allowed = false;
        }
        gate.complete();
        expect(
          await result,
          stage == 'encoding'
              ? MailSubmission.skipped
              : MailSubmission.uncertain,
        );
        expect(mail.journal.submissions, 0);
        expect(mail.committing.isCompleted, stage != 'encoding');
        if (stage != 'encoding') {
          expect(
            await send(_Mail(journal: mail.journal)),
            MailSubmission.uncertain,
          );
          expect(mail.journal.submissions, 0);
        }
      });
    }
  }

  for (final outcome in ['lost', 'throw', 'stall']) {
    test(
      'accepted SMTP with $outcome reply cannot submit a second time',
      () async {
        final dispatched = Completer<void>();
        final gate = mail.ack = Completer<void>();
        mail.onSubmit = dispatched.complete;
        final result = send(mail, attempt: io);
        await dispatched.future;
        expect(mail.dispatchedWithMarker, isTrue);
        if (outcome == 'stall') {
          io.cancel();
        } else {
          gate.completeError(
            outcome == 'lost'
                ? TimeoutException('lost reply')
                : StateError('failed reply'),
          );
        }
        expect(await result, MailSubmission.uncertain);
        expect(mail.lastCheck!(), isFalse);
        expect(
          await send(_Mail(journal: mail.journal)),
          MailSubmission.uncertain,
        );
        expect(mail.journal.submissions, 1);
        if (!gate.isCompleted) gate.complete();
      },
    );
  }
}

final class _Outgoing implements ProviderAccess {
  _Outgoing(this.offer);

  ProviderDescriptor offer;
  @override
  String recipientId = 'peer';
  bool consent = true;
  void Function()? check;

  @override
  bool authenticates(ProviderDescriptor descriptor) {
    check?.call();
    return offer.binding == descriptor.binding;
  }

  @override
  bool allowsRetention(ProviderDescriptor descriptor) => consent;

  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      true;
}

void _submissionTests() {
  late _Mail mail;
  late _Outgoing access;
  late int now;

  void prepare(ProviderDescriptor offer) {
    now = 1000;
    access = _Outgoing(offer);
    mail = _Mail(pinned: offer);
  }

  ProviderSubmission session() => ProviderSubmission.email(
    descriptor: mail.pinned,
    smtp: mail,
    access: access,
    nowMs: () => now,
  );

  Future<MailSubmission> restart() {
    mail = _Mail(pinned: mail.pinned, journal: mail.journal);
    return session().send(mail.piece);
  }

  setUp(() => prepare(_object(membership: null)));

  for (final shift in [-1, 60000]) {
    test(
      'a $shift ms clock change during encoding cannot reserve SMTP',
      () async {
        prepare(_object(membership: null, expiry: 120000));
        final gate = mail.encodeGate = Completer<void>();
        final pending = session().send(mail.piece);
        try {
          await mail.encoding.future.timeout(const Duration(seconds: 5));
          now += shift;
        } finally {
          gate.complete();
        }
        expect(await pending, MailSubmission.skipped);
        expect(mail.journal.committed, isEmpty);
        expect(mail.journal.submissions, 0);
      },
    );
  }

  test(
    'one handoff, no replay of acceptance or duplicate on restart',
    () async {
      final active = session();
      late Future<MailSubmission> nested;
      access.check = () {
        access.check = null;
        nested = active.send(mail.piece);
      };
      final pending = active.send(mail.piece);
      expect(await nested, MailSubmission.uncertain);
      expect(await pending, MailSubmission.accepted);
      expect(mail.dispatchedWithMarker, isTrue);
      expect(await active.send(mail.piece), MailSubmission.uncertain);
      expect(await active.send(Uint8List(2)), MailSubmission.uncertain);
      mail.incarnation = Object();
      access.consent = false;
      expect(await active.send(mail.piece), MailSubmission.uncertain);
      access.consent = true;
      expect(await restart(), MailSubmission.uncertain);
      expect(mail.journal.submissions, 1);
    },
  );

  test('group or foreign offers and changed bytes never reserve', () async {
    for (final offer in [
      _object(),
      _object(membership: null, provider: 'other'),
    ]) {
      prepare(offer);
      expect(await session().send(mail.piece), MailSubmission.skipped);
      expect(mail.calls, isEmpty);
      expect(mail.journal.committed, isEmpty);
    }
    prepare(_object(membership: null));
    expect(await session().send(Uint8List(2)), MailSubmission.skipped);
    expect(mail.calls, isEmpty);
    expect(mail.journal.committed, isEmpty);
  });

  final revoke = <String, void Function()>{
    'recipient': () => access.recipientId = 'other',
    'offer': () => access.offer = _object(membership: null, expiry: 1999),
    'consent': () => access.consent = false,
    'expiry': () => now = mail.pinned.expiresAtMs,
    'account': () => mail.incarnation = Object(),
  };
  for (final change in revoke.entries) {
    test('checks ${change.key} before encoding', () async {
      final active = session();
      change.value();
      expect(await active.send(mail.piece), MailSubmission.skipped);
      expect(mail.calls, isEmpty);
    });
    for (final stage in ['encode', 'reserve', 'paced', 'response']) {
      test('checks ${change.key} after $stage wait', () async {
        final gate = Completer<void>();
        final dispatched = Completer<void>();
        mail.onSubmit = dispatched.complete;
        switch (stage) {
          case 'encode':
            mail.encodeGate = gate;
          case 'reserve':
            mail.commitGate = gate;
          case 'paced':
            mail.release = gate;
          case 'response':
            mail.ack = gate;
        }
        final pending = session().send(mail.piece);
        await switch (stage) {
          'encode' => mail.encoding.future,
          'reserve' => mail.committing.future,
          'paced' => mail.queued.future,
          _ => dispatched.future,
        };
        change.value();
        gate.complete();
        expect(
          await pending,
          stage == 'encode' ? MailSubmission.skipped : MailSubmission.uncertain,
        );
        expect(mail.journal.submissions, stage == 'response' ? 1 : 0);
        expect(mail.journal.committed.length, stage == 'encode' ? 0 : 1);
      });
    }
  }

  for (final owner in ['transfer', 'account']) {
    test('cancel inside the final $owner guard forbids dispatch', () async {
      final active = session();
      final gate = mail.release = Completer<void>();
      final pending = active.send(mail.piece);
      await mail.queued.future;
      if (owner == 'transfer') {
        access.check = active.cancel;
      } else {
        mail.onPermit = active.cancel;
      }
      gate.complete();
      expect(await pending, MailSubmission.uncertain);
      expect(mail.lastCheck!(), isFalse);
      access.check = null;
      expect(await restart(), MailSubmission.uncertain);
      expect(mail.journal.submissions, 0);
    });
  }

  test(
    'account guard cannot dispatch after withdrawing separate consent',
    () async {
      final gate = mail.release = Completer<void>();
      final pending = session().send(mail.piece);
      await mail.queued.future;
      mail.onPermit = () => access.consent = false;
      gate.complete();
      expect(await pending, MailSubmission.uncertain);
      expect(mail.lastCheck!(), isFalse);
      access.consent = true;
      expect(await restart(), MailSubmission.uncertain);
      expect(mail.journal.submissions, 0);
    },
  );

  test('cancellation before starting never asks the account', () async {
    final active = session()..cancel();
    expect(await active.send(mail.piece), MailSubmission.skipped);
    expect(mail.calls, isEmpty);
    expect(mail.journal.committed, isEmpty);
  });

  test('a lost reply survives cancellation and a fresh owner', () async {
    final active = session();
    final gate = mail.ack = Completer<void>();
    final sent = Completer<void>();
    mail.onSubmit = sent.complete;
    final pending = active.send(mail.piece);
    await sent.future;
    active.cancel();
    expect(await pending, MailSubmission.uncertain);
    expect(await restart(), MailSubmission.uncertain);
    gate.completeError(TimeoutException('late'));
    await Future<void>.delayed(Duration.zero);
    expect(mail.journal.submissions, 1);
  });

  test('a cancelled reservation can commit after the caller stops', () async {
    final active = session();
    final gate = mail.commitGate = Completer<void>();
    final pending = active.send(mail.piece);
    await mail.committing.future;
    active.cancel();
    expect(await pending, MailSubmission.uncertain);
    gate.complete();
    await mail.committed.future;
    expect(await restart(), MailSubmission.uncertain);
    expect(mail.journal.submissions, 0);
  });

  test('ambiguous and failed reservations do not authorize a retry', () async {
    mail.journal.corrupt = true;
    expect(await session().send(mail.piece), MailSubmission.uncertain);
    mail.journal
      ..corrupt = false
      ..failWrite = true;
    expect(await restart(), MailSubmission.uncertain);
    expect(mail.journal.submissions, 0);
  });

  for (final expiry in [true, false]) {
    for (final submitted in [true, false]) {
      testWidgets(
        'bounds blocked owner, expiry=$expiry, submitted=$submitted',
        (tester) async {
          prepare(_object(membership: null, expiry: expiry ? 2000 : 120000));
          final gate = Completer<void>();
          if (submitted) {
            mail.ack = gate;
          } else {
            mail.encodeGate = gate;
          }
          final active = session();
          final pending = active.send(mail.piece);
          await tester.pump();
          expect(mail.encoding.isCompleted, isTrue);
          expect(mail.dispatchedWithMarker, submitted);
          var stopped = false;
          mail.stop!.then((_) => stopped = true);
          await tester.pump(Duration(milliseconds: expiry ? 999 : 59999));
          expect(stopped, isFalse);
          await tester.pump(const Duration(milliseconds: 1));
          expect(stopped, isTrue);
          expect(await pending, MailSubmission.uncertain);
          gate.completeError(StateError('late'));
          await tester.pump();
          expect(await active.send(mail.piece), MailSubmission.uncertain);
          if (submitted) expect(await restart(), MailSubmission.uncertain);
          expect(mail.journal.submissions, submitted ? 1 : 0);
        },
      );
    }
  }
}

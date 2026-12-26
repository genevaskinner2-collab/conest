import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/email/carrier_mail.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_session.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderDescriptor _offer({
  String provider = 'email',
  String recipient = 'local',
  String object = 'part',
  String? membership = 'revision',
  int expiry = 120000,
}) => ProviderDescriptor(
  providerId: provider,
  transferId: 'transfer',
  objectId: object,
  recipientId: recipient,
  groupId: membership == null ? null : 'group',
  membershipId: membership,
  length: 3,
  digest: sha256.convert([1, 2, 3]).toString(),
  expiresAtMs: expiry,
);

// This transfer owner and the selected mailbox can revoke independently.
final class _Transfer implements ProviderAccess {
  _Transfer(this.approved);
  final ProviderDescriptor approved;
  @override
  String recipientId = 'local';
  bool member = true;
  bool signed = true;
  bool consent = true;
  void Function()? onCheck;

  @override
  bool authenticates(ProviderDescriptor descriptor) {
    onCheck?.call();
    return signed && descriptor.binding == approved.binding;
  }

  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      member &&
      groupId == approved.groupId &&
      membershipId == approved.membershipId &&
      recipientId == this.recipientId;

  @override
  bool allowsRetention(ProviderDescriptor descriptor) =>
      consent && descriptor.binding == approved.binding;
}

enum _Stage { paced, peek, decode }

final class _Mailbox implements ObjectImap {
  _Mailbox(this.pinned, this.nowMs);

  final ProviderDescriptor pinned;
  final int Function() nowMs;
  @override
  Object incarnation = Object();
  @override
  Object selection = Object();
  bool permitted = true;
  late String decodedBinding = pinned.binding;
  final bytes = Uint8List.fromList([1, 2, 3]);
  final _message = Uint8List.fromList([9, 8, 7, 6]);
  final blocked = Completer<void>();
  final resume = Completer<void>();
  _Stage? pause;
  Future<void>? stop;
  bool Function()? grant;
  void Function()? onPermit;
  int queued = 0;
  int reads = 0;
  int decodes = 0;

  @override
  bool permits(ProviderDescriptor descriptor) {
    onPermit?.call();
    return permitted &&
        nowMs() < pinned.expiresAtMs &&
        descriptor.binding == pinned.binding;
  }

  Future<void> _block(_Stage stage) async {
    if (pause != stage) return;
    pause = null;
    blocked.complete();
    await resume.future;
  }

  @override
  Future<Uint8List?> peek(
    int maxBytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    expectSync(maxBytes, maxCarrierMailBytes);
    queued++;
    stop = cancelled;
    grant = authorize;
    await _block(_Stage.paced);
    if (!authorize()) return null;
    reads++;
    await _block(_Stage.peek);
    return _message;
  }

  @override
  Future<Uint8List?> decode(
    Uint8List message,
    int maxBytes,
    Future<void> cancelled,
  ) async {
    expectSync(message, _message);
    expectSync(message, isNot(same(_message)));
    expectSync(cancelled, same(stop));
    expectSync(maxBytes, pinned.length);
    decodes++;
    await _block(_Stage.decode);
    return decodedBinding == pinned.binding ? bytes : null;
  }
}

void main() {
  late ProviderDescriptor offer;
  late _Transfer access;
  late _Mailbox mailbox;
  late int now;

  void prepare(ProviderDescriptor descriptor) {
    now = 1000;
    offer = descriptor;
    access = _Transfer(offer);
    mailbox = _Mailbox(offer, () => now);
  }

  ProviderSession session([ProviderCheckpoint? checkpoint]) =>
      ProviderSession.email(
        descriptor: offer,
        imap: mailbox,
        access: access,
        nowMs: () => now,
        resume: checkpoint,
      );

  setUp(() => prepare(_offer()));

  for (final group in [true, false]) {
    test(
      'verified sealed piece issues one local receipt, group=$group',
      () async {
        if (!group) {
          prepare(_offer(membership: null));
          access.member = false;
        }
        final active = session();
        final bytes = await active.fetch();
        mailbox.bytes[0] = 0;
        expect(bytes, [1, 2, 3]);
        expect(active.receipt, offer.binding);
        expect(await active.fetch(), isNull);
        final resumed = session(active.checkpoint);
        expect(resumed.receipt, offer.binding);
        expect(await resumed.fetch(), isNull);
        expect(mailbox.reads, 1);
        expect(mailbox.decodes, 1);
      },
    );
  }

  test('the transfer and mailbox must each approve the entire offer', () async {
    for (final other in [
      _offer(recipient: 'other'),
      _offer(membership: 'other'),
      _offer(membership: null),
      _offer(object: 'other'),
      _offer(expiry: 119999),
    ]) {
      prepare(_offer());
      final checkpoint = session().checkpoint;
      offer = other;
      expect(() => session(checkpoint), throwsFormatException);
      access = _Transfer(other)..recipientId = other.recipientId;
      expect(await session().fetch(), isNull);
      expect(mailbox.queued, 0);
      mailbox = _Mailbox(other, () => now);
      access = _Transfer(_offer())..recipientId = other.recipientId;
      expect(await session().fetch(), isNull);
      expect(mailbox.queued, 0);
    }
    prepare(_offer(provider: 'other'));
    expect(await session().fetch(), isNull);
    expect(mailbox.queued, 0);
  });

  final revoke = <String, void Function()>{
    'recipient': () => access.recipientId = 'other',
    'membership': () => access.member = false,
    'signature': () => access.signed = false,
    'consent': () => access.consent = false,
    'expiry': () => now = offer.expiresAtMs,
    'mailbox': () => mailbox.permitted = false,
    'account': () => mailbox.incarnation = Object(),
    'reselection': () => mailbox.selection = Object(),
  };
  for (final change in revoke.entries) {
    test('checks ${change.key} on admission and receipt access', () async {
      final active = session();
      change.value();
      expect(await active.fetch(), isNull);
      expect(mailbox.queued, 0);
      prepare(_offer());
      final received = session();
      expect(await received.fetch(), isNotNull);
      change.value();
      expect(received.receipt, isNull);
    });
    for (final stage in _Stage.values) {
      test('checks ${change.key} after ${stage.name} wait', () async {
        mailbox.pause = stage;
        final active = session();
        final pending = active.fetch();
        await mailbox.blocked.future;
        change.value();
        mailbox.resume.complete();
        expect(await pending, isNull);
        expect(active.checkpoint.progress, ProviderProgress.pending);
        expect(active.receipt, isNull);
        expect(mailbox.reads, stage == _Stage.paced ? 0 : 1);
        expect(mailbox.decodes, stage == _Stage.decode ? 1 : 0);
      });
    }
  }

  test(
    'a fresh selection requires a new independently permitted session',
    () async {
      final active = session();
      expect(await active.fetch(), isNotNull);
      final checkpoint = active.checkpoint;
      mailbox.selection = Object();
      expect(active.receipt, isNull);
      mailbox.permitted = false;
      expect(session(checkpoint).receipt, isNull);
      mailbox.permitted = true;
      expect(session(checkpoint).receipt, offer.binding);
      expect(mailbox.reads, 1);
    },
  );

  test('cannot start a second read from policy or during a wait', () async {
    mailbox.pause = _Stage.decode;
    final active = session();
    late Future<Uint8List?> nested;
    access.onCheck = () {
      access.onCheck = null;
      nested = active.fetch();
    };
    final pending = active.fetch();
    await mailbox.blocked.future;
    expect(await nested, isNull);
    expect(await active.fetch(), isNull);
    expect(mailbox.queued, 1);
    mailbox.resume.complete();
    expect(await pending, [1, 2, 3]);
  });

  test('synchronous cancellation inside the last mailbox check wins', () async {
    mailbox.pause = _Stage.paced;
    final active = session();
    final pending = active.fetch();
    await mailbox.blocked.future;
    var checks = 0;
    mailbox.onPermit = () {
      if (++checks == 2) active.cancel();
    };
    mailbox.resume.complete();
    expect(await pending, isNull);
    expect(mailbox.reads, 0);
    expect(active.checkpoint.progress, ProviderProgress.cancelled);
  });

  test('bad content and wrong object can retry with a fresh reader', () async {
    final active = session();
    mailbox.bytes[0] = 4;
    expect(await active.fetch(), isNull);
    mailbox.bytes[0] = 1;
    mailbox.decodedBinding = _offer(object: 'other').binding;
    expect(await active.fetch(), isNull);
    expect(active.receipt, isNull);
    mailbox.decodedBinding = offer.binding;
    expect(await active.fetch(), [1, 2, 3]);
    expect(mailbox.reads, 3);
  });

  test('a live error propagates and releases the attempt', () async {
    mailbox.pause = _Stage.peek;
    final active = session();
    final pending = active.fetch();
    await mailbox.blocked.future;
    mailbox.resume.completeError(StateError('peek'));
    await expectLater(pending, throwsStateError);
    expect(active.checkpoint.progress, ProviderProgress.pending);
    expect(await active.fetch(), [1, 2, 3]);
  });

  for (final stage in _Stage.values) {
    test(
      'cancel during ${stage.name} stops I/O and absorbs late errors',
      () async {
        mailbox.pause = stage;
        final active = session();
        final pending = active.fetch();
        await mailbox.blocked.future;
        active.cancel();
        expect(mailbox.grant!(), isFalse);
        expect(await pending, isNull);
        await mailbox.stop!.timeout(const Duration(seconds: 1));
        mailbox.resume.completeError(StateError('late'));
        await Future<void>.delayed(Duration.zero);
        expect(active.receipt, isNull);
        expect(active.checkpoint.progress, ProviderProgress.cancelled);
        expect(await session(active.checkpoint).fetch(), isNull);
        expect(mailbox.queued, 1);
      },
    );
  }

  for (final expires in [true, false]) {
    testWidgets('a stalled decoder stops at the deadline, expiry=$expires', (
      tester,
    ) async {
      prepare(_offer());
      if (expires) now = offer.expiresAtMs - 2000;
      mailbox.pause = _Stage.decode;
      final active = session();
      final pending = active.fetch();
      await tester.pump();
      expect(mailbox.blocked.isCompleted, isTrue);
      await tester.pump(Duration(seconds: expires ? 2 : 60));
      expect(await pending, isNull);
      await mailbox.stop;
      mailbox.resume.complete();
      await tester.pump();
      expect(active.receipt, isNull);
      expect(
        active.checkpoint.progress,
        expires ? ProviderProgress.cancelled : ProviderProgress.pending,
      );
      final resumed = session(active.checkpoint);
      expect(await resumed.fetch(), expires ? isNull : [1, 2, 3]);
      expect(mailbox.reads, expires ? 1 : 2);
    });
  }
}

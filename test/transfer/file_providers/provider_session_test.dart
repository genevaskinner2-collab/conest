import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_session.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

final _payload = Uint8List.fromList([1, 2, 3]);

ProviderDescriptor _offer({
  String object = 'part1',
  String? group = 'group',
  String? membership = 'revision',
  int length = 3,
  String? hash,
}) => ProviderDescriptor(
  providerId: 'store',
  transferId: 'file',
  objectId: object,
  recipientId: 'alice',
  groupId: group,
  membershipId: membership,
  length: length,
  digest: hash ?? sha256.convert(_payload).toString(),
  expiresAtMs: 200000,
);

class _Access implements ProviderAccess {
  _Access(this.approved);
  final ProviderDescriptor approved;
  bool member = true;
  bool consent = false;
  bool revoked = false;

  @override
  String recipientId = 'alice';

  @override
  bool authenticates(ProviderDescriptor d) =>
      !revoked && d.binding == approved.binding;

  @override
  bool isMember(String groupId, String membershipId, String recipientId) {
    expect(
      (groupId, membershipId, recipientId),
      ('group', 'revision', 'alice'),
    );
    return member;
  }

  @override
  bool allowsRetention(ProviderDescriptor d) => consent;
}

class _Store implements FileProvider {
  _Store(this.expected);
  final ProviderDescriptor expected;
  final result = Completer<Uint8List>();
  bool started = false;
  bool stopped = false;

  @override
  String id = 'store';

  @override
  bool retainsContent = false;

  @override
  Future<Uint8List> fetch(ProviderDescriptor d, Future<void> cancelled) {
    expect(identical(d, expected), isTrue);
    expect(started, isFalse);
    started = true;
    cancelled.then((_) => stopped = true);
    return result.future;
  }
}

void main() {
  late ProviderDescriptor offer;
  late _Store store;
  late _Access access;
  late int now;

  ProviderSession session([ProviderCheckpoint? resume]) => ProviderSession(
    descriptor: offer,
    provider: store,
    access: access,
    nowMs: () => now,
    resume: resume,
  );

  setUp(() {
    offer = _offer();
    store = _Store(offer);
    access = _Access(offer);
    now = 100000;
  });

  test('malformed and unbounded descriptors fail at construction', () {
    for (final make in [
      () => _offer(object: '../part'),
      () => _offer(membership: null),
      () => _offer(group: null),
      () => _offer(length: 0),
      () => _offer(length: ProviderDescriptor.maxBytes + 1),
      () => _offer(hash: 'bad'),
    ]) {
      expect(make, throwsFormatException);
    }
  });

  test('unknown descriptors and wrong recipients never start a read', () async {
    access = _Access(_offer(object: 'another'));
    expect(await session().fetch(), isNull);
    access = _Access(offer)..recipientId = 'bob';
    expect(await session().fetch(), isNull);
    access.recipientId = 'alice';
    store.id = 'elsewhere';
    expect(await session().fetch(), isNull);
    expect(store.started, isFalse);
  });

  test('retention requires consent before and after the read', () async {
    store.retainsContent = true;
    final active = session();
    expect(await active.fetch(), isNull);
    expect(store.started, isFalse);
    access.consent = true;
    final pending = active.fetch();
    access.consent = false;
    store.result.complete(_payload);
    expect(await pending, isNull);
    expect(active.receipt, isNull);
  });

  for (final change in ['membership', 'revocation', 'recipient', 'expiry']) {
    test('rechecks $change when a provider finishes', () async {
      final active = session();
      final pending = active.fetch();
      expect(store.started, isTrue);
      switch (change) {
        case 'membership':
          access.member = false;
        case 'revocation':
          access.revoked = true;
        case 'recipient':
          access.recipientId = 'bob';
        case 'expiry':
          now = offer.expiresAtMs;
      }
      store.result.complete(_payload);
      expect(await pending, isNull);
      expect(active.receipt, isNull);
      expect(active.checkpoint.progress, ProviderProgress.pending);
    });
  }

  test('cancellation survives restart and ignores a late completion', () async {
    final active = session();
    final pending = active.fetch();
    expect(await active.fetch(), isNull);
    active.cancel();
    active.cancel();
    expect(await pending, isNull);
    expect(store.stopped, isTrue);
    store.result.complete(_payload);
    await Future<void>.delayed(Duration.zero);
    expect(active.receipt, isNull);
    expect(await session(active.checkpoint).fetch(), isNull);
  });

  test('a checkpoint never grants access or follows a new object', () async {
    final saved = session().checkpoint;
    access.member = false;
    expect(await session(saved).fetch(), isNull);
    access.member = true;
    now = offer.expiresAtMs;
    expect(await session(saved).fetch(), isNull);
    expect(store.started, isFalse);
    offer = _offer(object: 'part2');
    expect(() => session(saved), throwsFormatException);
  });

  test('rejects short and same-length corrupt responses', () async {
    for (final bytes in [
      [1, 2],
      [1, 2, 4],
    ]) {
      store = _Store(offer);
      store.result.complete(Uint8List.fromList(bytes));
      final active = session();
      expect(await active.fetch(), isNull);
      expect(active.receipt, isNull);
    }
  });

  test(
    'resume verifies a private copy and issues one bounded receipt',
    () async {
      final active = session(session().checkpoint);
      final source = Uint8List.fromList(_payload);
      store.result.complete(source);
      final received = await active.fetch();
      source[0] = 9;
      expect(received, _payload);
      expect(active.receipt, hasLength(64));
      final restored = session(active.checkpoint);
      expect(restored.receipt, active.receipt);
      expect(await restored.fetch(), isNull);
      access.revoked = true;
      expect(restored.receipt, isNull);
    },
  );

  test('a large direct object uses the same content check', () async {
    final bytes = Uint8List(65537);
    offer = _offer(
      group: null,
      membership: null,
      length: bytes.length,
      hash: sha256.convert(bytes).toString(),
    );
    access = _Access(offer);
    store = _Store(offer);
    store.result.complete(bytes);
    expect(await session().fetch(), bytes);
  });
}

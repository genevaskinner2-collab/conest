import 'dart:async';
import 'dart:io';

import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_session.dart';
import 'package:conest/src/transfer/file_providers/xmpp_slot_owner.dart';
import 'package:conest/src/transfer/file_providers/xmpp_slot_read.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_xmpp_slot.dart';

class _Access implements ProviderAccess {
  _Access(this.binding);
  final String binding;
  bool consent = true;
  bool member = true;

  @override
  String recipientId = 'peer';
  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      descriptor.binding == binding;
  @override
  bool allowsRetention(ProviderDescriptor descriptor) => consent;
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      groupId == 'group' && membershipId == 'approved' && member;
}

final _slot = SlotSession.get;

void main() {
  late SlotClient client;
  late SlotResponse response;
  late XmppSlotRead reader;
  final digest = sha256.convert([1, 2, 3]).toString();

  late bool granted;
  late int now;
  int clock() => now;
  ProviderDescriptor piece(
    int length,
    String hash, {
    String recipient = 'peer',
  }) => ProviderDescriptor(
    providerId: 'xmpp',
    transferId: 'transfer',
    objectId: 'piece',
    recipientId: recipient,
    length: length,
    digest: hash,
    expiresAtMs: 60000,
  );
  final expectedPiece = piece(3, digest);

  bool allows(Uri slot, ProviderDescriptor descriptor) =>
      granted && slot == _slot && descriptor.binding == expectedPiece.binding;

  setUp(() {
    now = 0;
    granted = true;
    client = SlotClient();
    response = client.request.response;
    reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
  });

  Future<List<int>?> read() =>
      reader.fetch(_slot, descriptor: expectedPiece, advertisedLimit: 3);

  group('M53 retained slot', () {
    late SlotSession login;
    late _Access access;
    late ProviderDescriptor offer;
    late Uri slot;
    ProviderSession session({ProviderCheckpoint? resume}) =>
        ProviderSession.retained(
          descriptor: offer,
          source: RetainedProviderSource.xmpp(
            owner: XmppSlotOwner.pin(login.client)!,
            slot: slot,
            newClient: () => client,
            authenticatesSlot: (url, descriptor) =>
                granted && url == _slot && descriptor.binding == offer.binding,
          ),
          access: access,
          nowMs: clock,
          resume: resume,
        );

    setUp(() async {
      login = SlotSession();
      addTearDown(login.client.stop);
      await login.discover();
      access = _Access(expectedPiece.binding);
      offer = expectedPiece;
      slot = _slot;
    });

    test('only authorized exact bytes establish a local receipt', () async {
      final attempt = session();
      final pending = attempt.fetch();
      expect(await attempt.fetch(), isNull);
      expect(attempt.receipt, isNull);
      expect(await pending, [1, 2, 3]);
      expect(attempt.receipt, expectedPiece.binding);
      expect(await attempt.fetch(), isNull);
      expect(client.opens, 1);
      expect(login.slots, 0);
      expect(client.closed, isTrue);
      await login.discover();
      expect(attempt.receipt, isNull);
    });

    test(
      'a resumed stream needs a fresh grant even with the same service',
      () async {
        final prior = session();
        login.resume();
        expect(await prior.fetch(), isNull);
        expect(client.opens, 0);
        expect(await session().fetch(), [1, 2, 3]);
        expect(client.opens, 1);
        expect(login.slots, 0);
      },
    );

    test(
      'ticket substitution, wrong recipient and stale account are refused',
      () async {
        slot = _slot.replace(query: 'ticket=other');
        expect(await session().fetch(), isNull);
        slot = _slot;
        access.recipientId = 'different';
        expect(await session().fetch(), isNull);
        access.recipientId = offer.recipientId;
        final expired = session();
        await login.discover();
        expect(await expired.fetch(), isNull);
        access.consent = false;
        expect(await session().fetch(), isNull);
        expect(client.opens, 0);
      },
    );

    test('a late body leaves a pending checkpoint for a fresh GET', () async {
      final first = session();
      response.body = (() async* {
        yield [1];
        now = 19999;
        yield [2, 3];
        // The last byte arrived in time, but the stream ended at the cutoff.
        now = 20000;
      })();
      expect(await first.fetch(), isNull);
      expect(first.receipt, isNull);
      expect(first.checkpoint.progress, ProviderProgress.pending);
      expect(client.closed, isTrue);
      expect(client.opens, 1);

      client = SlotClient();
      await login.discover();
      final fresh = session(resume: first.checkpoint);
      client.request.onConfigure = () => now = 39999;
      expect(await fresh.fetch(), [1, 2, 3]);
      expect(fresh.receipt, offer.binding);
      expect(client.opens, 1);
      expect(login.slots, 0);
    });

    test('a broken body restarts in full under fresh discovery', () async {
      final first = session();
      response.body = Stream.value([1, 2]);
      expect(await first.fetch(), isNull);
      expect(first.receipt, isNull);
      expect(first.checkpoint.progress, ProviderProgress.pending);
      client = SlotClient();
      await login.discover();
      final fresh = session(resume: first.checkpoint);
      expect(await fresh.fetch(), [1, 2, 3]);
      expect(fresh.receipt, offer.binding);
      expect(client.opens, 1);
      expect(login.slots, 0);
    });

    for (final event in [
      'cancel',
      'restart',
      'membership',
      'policy',
      'expiry',
    ]) {
      test('$event during streaming cannot commit bytes', () async {
        offer = ProviderDescriptor(
          providerId: 'xmpp',
          transferId: 'transfer',
          objectId: 'piece',
          recipientId: 'peer',
          length: 3,
          digest: digest,
          expiresAtMs: 60000,
          groupId: 'group',
          membershipId: 'approved',
        );
        access = _Access(offer.binding);
        final attempt = session();
        final first = Completer<void>();
        final resume = Completer<void>();
        response.body = (() async* {
          yield [1];
          first.complete();
          await resume.future;
          yield [2, 3];
        })();
        final pending = attempt.fetch();
        await first.future.timeout(const Duration(seconds: 5));
        switch (event) {
          case 'cancel':
            attempt.cancel();
            expect(client.closed, isTrue);
            expect(await pending, isNull);
          case 'restart':
            await login.discover();
          case 'membership':
            access.member = false;
          case 'policy':
            access.consent = false;
          case 'expiry':
            now = offer.expiresAtMs;
        }
        resume.complete();
        expect(await pending, isNull);
        expect(client.closed, isTrue);
        expect(attempt.receipt, isNull);
        expect(
          attempt.checkpoint.progress,
          event == 'cancel'
              ? ProviderProgress.cancelled
              : ProviderProgress.pending,
        );
      });
    }
  });

  test('rejects invalid slots and limits before allocating a client', () async {
    Future<List<int>?> invalid(Uri uri, int length, int limit) {
      final attempt = XmppSlotRead(
        () => fail('unexpected connection'),
        nowMs: clock,
        allows: (_, _) => fail('unexpected authorization'),
      );
      return attempt.fetch(
        uri,
        descriptor: piece(length, digest),
        advertisedLimit: limit,
      );
    }

    for (final url in ['http://host/x', 'https://a@host/x', '/x', '#x']) {
      expect(await invalid(Uri.parse(url), 3, 3), isNull);
    }
    expect(await invalid(_slot, 3, 2), isNull);
    expect(() => piece(0, digest), throwsFormatException);
    expect(() => piece(4194305, digest), throwsFormatException);
  });

  test('a different origin, ticket, size or digest cannot connect', () async {
    Future<void> denied(Uri url, int size, String hash) async {
      final attempt = XmppSlotRead(
        () => fail('unexpected connection'),
        nowMs: clock,
        allows: allows,
      );
      final result = await attempt.fetch(
        url,
        descriptor: piece(size, hash),
        advertisedLimit: 4,
      );
      expect(result, isNull);
    }

    await denied(_slot.replace(host: 'other.example.org'), 3, digest);
    await denied(_slot.replace(query: 'ticket=other'), 3, digest);
    await denied(_slot, 4, digest);
    await denied(_slot, 3, 'a' * 64);
  });

  test('revocation during client creation prevents connection', () async {
    reader = XmppSlotRead(
      () {
        granted = false;
        return client;
      },
      nowMs: clock,
      allows: allows,
    );
    expect(await read(), isNull);
    expect(client.opens, 0);
    expect(client.closed, isTrue);
  });

  test('revocation during request setup prevents dispatch', () async {
    client.request.onConfigure = () => granted = false;
    expect(await read(), isNull);
    expect(client.opens, 1);
    expect(client.request.sent, isFalse);
    expect(client.closed, isTrue);
  });

  test('revocation during streaming stops at the next chunk', () async {
    var drained = false;
    response.body = (() async* {
      yield [1];
      granted = false;
      yield [2];
      drained = true;
      yield [3];
    })();
    expect(await read(), isNull);
    expect(drained, isFalse);
    expect(client.closed, isTrue);
  });

  test('revocation while opening stops dispatch', () async {
    final pending = read();
    granted = false;
    expect(await pending, isNull);
    expect(client.opens, 1);
    expect(client.request.sent, isFalse);
    expect(client.closed, isTrue);
  });

  test('revocation at end of body also denies a fresh reader', () async {
    response.body = (() async* {
      yield [1, 2, 3];
      granted = false;
    })();
    expect(await read(), isNull);
    expect(client.closed, isTrue);
    client = SlotClient();
    reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
    expect(await read(), isNull);
    expect(client.opens, 0);
  });

  test('reads the exact GET URL once and verifies chunked bytes', () async {
    expect(await read(), [1, 2, 3]);
    expect(await read(), isNull);
    expect(client.closed, isTrue);
  });

  test('rejects redirects before reading any body', () async {
    response.statusCode = 307;
    expect(await read(), isNull);
    expect(response.read, isFalse);
    expect(client.closed, isTrue);
  });

  test('rejects a conflicting declared size before reading', () async {
    response.contentLength = 4;
    expect(await read(), isNull);
    expect(response.read, isFalse);
    expect(client.closed, isTrue);
  });

  for (final bytes in [
    [1, 2],
    [1, 2, 3, 4],
    [3, 2, 1],
  ]) {
    test('rejects invalid body $bytes', () async {
      response.body = Stream.value(bytes);
      expect(await read(), isNull);
      expect(client.closed, isTrue);
    });
  }

  test('cancellation closes the client and suppresses late bytes', () async {
    response.body = (() async* {
      yield [1];
      reader.cancel();
      yield [2, 3];
    })();
    expect(await read(), isNull);
    expect(client.closed, isTrue);
    expect(await read(), isNull);
  });

  test('restart after a broken stream fetches the complete object', () async {
    response.body = (() async* {
      yield [1];
      throw const HttpException('interrupted');
    })();
    expect(await read(), isNull);
    expect(client.closed, isTrue);
    client = SlotClient();
    reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
    expect(await read(), [1, 2, 3]);
  });

  test('large objects verify off the calling isolate', () async {
    final bytes = List.filled(65537, 7);
    response.body = Stream.value(bytes);
    final expected = sha256.convert(bytes).toString();
    reader = XmppSlotRead(
      () => client,
      nowMs: clock,
      allows: (url, descriptor) =>
          url == _slot &&
          descriptor.length == bytes.length &&
          descriptor.digest == expected,
    );
    final result = await reader.fetch(
      _slot,
      descriptor: piece(bytes.length, expected),
      advertisedLimit: bytes.length,
    );
    expect(result, bytes);
    expect(client.closed, isTrue);
  });

  test('a different recipient cannot reuse a GET capability', () async {
    expect(
      await reader.fetch(
        _slot,
        descriptor: piece(3, digest, recipient: 'other'),
        advertisedLimit: 3,
      ),
      isNull,
    );
    expect(client.opens, 0);
  });

  test('a delayed timer cannot grant a GET at the cutoff', () async {
    client.request.onConfigure = () => now = 20000;
    expect(await read(), isNull);
    expect(client.opens, 1);
    expect(client.request.sent, isFalse);
    expect(response.read, isFalse);
    expect(client.closed, isTrue);
    expect(await read(), isNull);
  });

  test('expiry after opening refuses dispatch', () async {
    final pending = read();
    now = 60000;
    expect(await pending, isNull);
    expect(client.request.sent, isFalse);
  });

  for (final stage in ['open', 'headers', 'body']) {
    testWidgets('deadline retires a stalled $stage and rejects late work', (
      tester,
    ) async {
      final gate = Completer<void>();
      reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
      switch (stage) {
        case 'open':
          client.wait = gate;
        case 'headers':
          client.request.wait = gate;
        case 'body':
          response.body = (() async* {
            yield [1];
            await gate.future;
            yield [2, 3];
          })();
      }
      final pending = read();
      var done = false;
      pending.then((_) => done = true);
      await tester.pump();
      expect(client.closed, isFalse);
      await tester.pump(const Duration(seconds: 20));
      expect(done, isTrue);
      expect(await pending, isNull);
      expect(client.closed, isTrue);
      gate.complete();
      await tester.pump();
      if (stage == 'open') expect(client.request.sent, isFalse);
      if (stage == 'headers') expect(response.read, isFalse);
      expect(await read(), isNull);
    });
  }
}

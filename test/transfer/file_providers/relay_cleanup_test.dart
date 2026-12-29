import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:conest/src/models.dart'
    show AttachmentDescriptor, PeerEndpoint, PeerRouteKind, PeerRouteProtocol;
import 'package:conest/src/transfer/file_providers/provider_coordinator.dart';
import 'package:conest/src/transfer/relay_blobs.dart';
import 'package:flutter_test/flutter_test.dart';

class _ExpiryTimer implements Timer {
  _ExpiryTimer(this.wait, this.callback);
  final Duration wait;
  final void Function() callback;
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

void main() {
  test('saved ciphertext still needs a fresh bounded presence check', () async {
    final mode = Platform.environment['CONEST_PROVIDER_RESUME_NATIVE'];
    if (mode != null) expect(ProviderCoordinator.nativeResume, mode == '1');
    final relay = PeerEndpoint(kind: PeerRouteKind.relay, host: 'a', port: 1);
    final key = relay.routeKey;
    final hashes = List.generate(
      130,
      (i) => i.toRadixString(16).padLeft(64, '0'),
    );
    final left =
        LeftBlobs(
            peerDeviceId: 'peer',
            relays: {key: (endpoint: relay, key: 'pin')},
          )
          ..announcement = BlobAnnouncement(
            attachmentId: 'resume',
            relays: [key],
            blobHashes: hashes,
            plainHashes: List.generate(130, (_) => Uint8List(32)),
            readSecret: 'secret',
            relayExpiryMs: {key: 100},
          );
    left.uploads[key] = hashes.toSet();
    left.noteExpiry(key, 100);
    final resume = RelayUploadResume(left);
    final other = [
      for (final host in ['b', 'c'])
        PeerEndpoint(kind: PeerRouteKind.relay, host: host, port: 1),
    ];
    RelayUploadPlan plan(
      int time,
      List<PeerEndpoint> shared, [
      String pin = 'pin',
    ]) => RelayUploadPlan(
      [...other, relay],
      (route) => route == relay ? pin : route.host,
      peerHints: shared,
      priorFailures: 0,
      reusable: (route, key) => resume.canProbe(route, key, time),
    );
    expect(plan(99, const []).primaries.first, relay);
    expect(plan(99, other).primaries, other.toSet());
    expect(plan(99, [other.last]).primaries.toList(), [other.last, relay]);
    expect(plan(99, const [], 'other').primaries, other.toSet());
    expect(plan(100, const []).primaries, other.toSet());
    var now = 5;
    var live = true;
    final sizes = <int>[];
    Future<int?> confirmed(int i, {String pin = 'pin', String? name}) =>
        resume.confirmed(
          relay: relay,
          pin: pin,
          index: i,
          hash: name ?? hashes[i],
          secret: 'secret',
          permitted: () => live,
          nowMs: () => now,
          lookup: (batch) async {
            sizes.add(batch.length);
            return batch.toSet()..remove(hashes[64]);
          },
        );
    expect(await confirmed(0, pin: 'replacement'), isNull);
    expect(await confirmed(0, name: hashes[1]), isNull);
    expect(sizes, isEmpty);
    for (var i = 0; i < hashes.length; i += 2) {
      final result = await Future.wait([confirmed(i), confirmed(i + 1)]);
      expect(result, [i == 64 ? null : 100, 100]);
    }
    expect(sizes, [64, 64, 2]);
    final expired = confirmed(1);
    now = 100;
    expect(await expired, isNull);
    now = 10;
    final revoked = confirmed(1);
    live = false;
    await expectLater(revoked, throwsStateError);
  });

  test(
    'hidden route recovery keeps a local binding outside the announcement',
    () async {
      PeerEndpoint hidden(String path) => PeerEndpoint(
        kind: PeerRouteKind.relay,
        protocol: PeerRouteProtocol.wss,
        host: 'a',
        port: 443,
        path: path,
      );
      final first = hidden('/private-old');
      final moved = hidden('/private-next');
      final key = first.routeKey;
      expect(moved.routeKey, key);
      final hash = 'a' * 64;
      final offer = BlobAnnouncement(
        attachmentId: 'original',
        relays: [key],
        blobHashes: [hash],
        plainHashes: [Uint8List(32)],
        readSecret: deriveReadSecret(Uint8List(32), 'original'),
        relayExpiryMs: {key: 100},
      );
      final stored = offer.localBindings({first: 'pin'});
      expect(jsonEncode(stored), isNot(contains(first.path!)));
      expect(stored['localPathTags'], isNotNull);
      expect(offer.toJson(), isNot(contains('localPathTags')));
      final legacy = {
        'pins': {key: 'pin'},
      };
      List<PeerEndpoint> restore(Map saved) => offer.savedEndpoints(
        [moved, first],
        saved['pins'] as Map,
        (_) => 'pin',
        saved: saved,
      );
      expect(restore(stored).single, same(first));
      expect(restore(legacy).single, same(moved));
      expect(restore({...stored, 'localPathTags': null}), isEmpty);
      expect(offer.matchesLocalPath(first, 'other', stored), isFalse);
      final left =
          LeftBlobs(
              peerDeviceId: 'peer',
              relays: {key: (endpoint: first, key: 'pin')},
            )
            ..announcement = offer
            ..noteExpiry(key, 100)
            ..note(key, hash);
      var probes = 0;
      final bound = RelayUploadResume(left, saved: stored);
      expect(bound.canProbe(first, 'pin', 1), isTrue);
      expect(bound.canProbe(moved, 'pin', 1), isFalse);
      expect(RelayUploadResume(left).canProbe(first, 'pin', 1), isFalse);
      Future<int?> resume(Map saved, PeerEndpoint relay) =>
          RelayUploadResume(left, saved: saved).confirmed(
            relay: relay,
            pin: 'pin',
            index: 0,
            hash: hash,
            secret: offer.readSecret,
            permitted: () => true,
            nowMs: () => 1,
            lookup: (names) async {
              probes++;
              return names.toSet();
            },
          );
      expect(await resume(legacy, first), isNull);
      expect(await resume(stored, moved), isNull);
      expect(await resume(offer.localBindings({moved: 'pin'}), first), isNull);
      expect(probes, 0);
      expect(await resume(stored, first), 100);
      expect(probes, 1);

      const current = PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'b',
        port: 444,
      );
      final replacement = BlobAnnouncement(
        attachmentId: offer.attachmentId,
        relays: [current.routeKey],
        blobHashes: offer.blobHashes,
        plainHashes: offer.plainHashes,
        readSecret: offer.readSecret,
      );
      final proof = replacement.replacedCopies(
        bound,
        {current: 'second'},
        10,
        (_) => true,
      );
      expect(proof['replacedCopies'], hasLength(1));
      expect(jsonEncode(proof), isNot(contains(first.path!)));
      expect(replacement.toJson(), isNot(contains('replacedCopies')));
      expect(
        replacement.replacedCopies(bound, {current: 'pin'}, 10, (_) => true),
        isEmpty,
      );
      expect(
        replacement.replacedCopies(
          bound,
          {current: 'second'},
          100,
          (_) => true,
        ),
        isEmpty,
      );
      expect(
        replacement.replacedCopies(
          bound,
          {current: 'second'},
          10,
          (_) => false,
        ),
        isEmpty,
      );
      Set<String>? reclaim({
        String peer = 'peer',
        String pin = 'pin',
        PeerEndpoint? endpoint,
        int now = 10,
      }) {
        final detached = LeftBlobs(peerDeviceId: peer, relays: {});
        replacement.restoreReplacedCopies(
          detached,
          proof,
          [endpoint ?? first],
          (_) => pin,
          now,
        );
        return detached.uploads[key];
      }

      expect(reclaim(), {hash});
      expect(reclaim(pin: 'new'), isNull);
      expect(reclaim(peer: 'new'), isNull);
      expect(reclaim(endpoint: moved), isNull);
      expect(reclaim(now: 100), isNull);
      (proof['replacedCopies'] as Map)[key]['until'] = 101;
      expect(reclaim(), isNull);
    },
  );

  test(
    'a restored deletion list belongs to the exact spool and still-pinned destinations',
    () {
      const block = 131072;
      final key = Uint8List(32);
      final saved = [
        for (final host in ['a', 'b', 'c', 'd'])
          PeerEndpoint(kind: PeerRouteKind.relay, host: host, port: 1),
      ];
      final a = saved.first.routeKey;
      final c = saved[2].routeKey;
      final offer = BlobAnnouncement(
        attachmentId: 'original',
        relays: [a, c],
        blobHashes: ['a' * 64],
        plainHashes: [Uint8List(32)],
        readSecret: deriveReadSecret(key, 'original'),
      );
      bool matches({
        String id = 'original',
        int size = 5,
        String? encoded,
        int chunks = 1,
      }) => offer.matchesSavedUpload(
        AttachmentDescriptor(
          id: id,
          fileName: 'file',
          mimeType: 'application/octet-stream',
          sizeBytes: size,
          chunkSize: block,
          chunkCount: chunks,
          chunkHashes: const [],
          encryptionKeyBase64: encoded ?? base64Encode(key),
          createdAt: DateTime.utc(2026),
        ),
        blockBytes: block,
      );
      expect(matches(), isTrue);
      expect(matches(id: 'another'), isFalse);
      expect(matches(size: block + 1), isFalse);
      expect(matches(chunks: 2), isFalse);
      expect(matches(encoded: '?'), isFalse);
      expect(matches(encoded: base64Encode(Uint8List(32)..last = 1)), isFalse);
      final pins = {a: 'pin-a', c: 'pin-c', saved.last.routeKey: 'extra'};
      expect(offer.savedEndpoints(saved, pins, (r) => pins[r.routeKey]), [
        saved[0],
        saved[2],
      ]);
      expect(
        offer.savedEndpoints(
          saved,
          pins,
          (r) => r.routeKey == a ? 'new' : pins[r.routeKey],
        ),
        [saved[2]],
      );
      expect(offer.savedEndpoints(saved, pins, (_) => null), isEmpty);
      expect(
        offer.savedEndpoints(saved.sublist(1), pins, (r) => pins[r.routeKey]),
        [saved[2]],
      );
    },
  );

  test('legacy offers omit expiry and expiry can only narrow known routes', () {
    final old = BlobAnnouncement(
      attachmentId: 'file',
      relays: const ['a', 'b'],
      blobHashes: ['a' * 64],
      plainHashes: [Uint8List(32)],
      readSecret: 's' * 32,
    );
    expect(old.toJson().containsKey('relayExpiryMs'), isFalse);
    expect(old.expired('a', 100), isFalse);
    BlobAnnouncement? parse(Object? value) => BlobAnnouncement.parse({
      ...old.toJson(),
      'relayExpiryMs': value,
    }, blocks: 1);
    final newer = parse({'a': 12})!;
    expect(newer.expired('a', 11), isFalse);
    expect(newer.expired('a', 12), isTrue);
    expect(newer.expired('b', 99), isFalse);
    expect(newer.sameOffer(old), isFalse);
    expect(
      newer.sameOffer(BlobAnnouncement.parse(newer.toJson(), blocks: 1)!),
      isTrue,
    );
    for (final invalid in [
      null,
      [],
      {'c': 12},
      {'a': '12'},
      {'a': 1.5},
      {'a': 0},
      {'a': -1},
      {'a': 9007199254740992},
    ]) {
      expect(parse(invalid), isNull);
    }
  });

  test('each destination expires at its first unavailable block', () {
    const relayA = PeerEndpoint(kind: PeerRouteKind.relay, host: 'a', port: 1);
    const relayB = PeerEndpoint(kind: PeerRouteKind.relay, host: 'b', port: 2);
    final a = relayA.routeKey;
    final b = relayB.routeKey;
    final copy =
        LeftBlobs(
            peerDeviceId: 'peer',
            relays: {
              a: (endpoint: relayA, key: 'a'),
              b: (endpoint: relayB, key: 'b'),
            },
          )
          ..note(a, 'first')
          ..note(b, 'first')
          ..note(a, 'second')
          ..noteExpiry(a, 100)
          ..noteExpiry(a, 50)
          ..noteExpiry(a, 200);
    expect(copy.finalExpiry, isNull);
    expect(copy.finalExpiryWhere((key) => key == a), 50);
    expect(copy.hasCandidate(500), isTrue, reason: 'b is a legacy relay');
    copy.noteExpiry(b, 70);
    expect(copy.finalExpiry, 70);
    expect(copy.finalExpiryWhere((key) => key == a), 50);
    expect(copy.finalExpiryWhere((_) => false), isNull);
    expect(copy.hasCandidate(69), isTrue);
    expect(copy.hasCandidate(70), isFalse);
    expect(copy.expiryFor([a]), {a: 50});
    expect(copy.takePartial({a}).finalExpiry, 70);
    expect(copy.finalExpiry, 50);
  });

  test(
    'one UI timer coalesces expiries and ignores old callbacks after clear',
    () {
      var now = 0;
      var updates = 0;
      final timers = <_ExpiryTimer>[];
      final queue = RelayExpiryQueue(
        () => now,
        () => updates++,
        timer: (wait, fire) {
          final timer = _ExpiryTimer(wait, fire);
          timers.add(timer);
          return timer;
        },
      );
      queue.schedule('old', 20);
      for (var index = 0; index < 64; index++) {
        queue.schedule('file-$index', 30);
      }
      expect(timers.length, 1);
      queue.schedule('old', null);
      expect(timers.first.isActive, isFalse);
      expect(timers.last.wait.inMilliseconds, 30);
      now = 30;
      timers.first.callback();
      expect(updates, 0);
      timers.last.callback();
      expect(updates, 1);
      queue.schedule('reused', 50);
      final stale = timers.last;
      queue.clear();
      queue.schedule('reused', 70);
      now = 70;
      stale.callback();
      expect(updates, 1);
      timers.last.callback();
      expect(updates, 2);
    },
  );

  test('a held read respects the earlier of grant and provider deadlines', () {
    const offer = BlobAnnouncement(
      attachmentId: 'file',
      relays: ['a', 'b', 'legacy'],
      blobHashes: [],
      plainHashes: [],
      readSecret: 'secret',
      relayExpiryMs: {'a': 40, 'b': 9007199254740991},
    );
    expect(offer.readTimeoutMs('a', 100, 39), 1);
    expect(offer.readTimeoutMs('a', 100, 40), isNull);
    expect(offer.readTimeoutMs('a', 100, 41), isNull);
    expect(offer.readTimeoutMs('b', 100, 40), 60000);
    expect(offer.readTimeoutMs('legacy', 100, 40), 60000);
    expect(offer.readTimeoutMs('legacy', 0, 40), isNull);
  });

  test('only an exact replay can keep the active relay reads', () {
    final first = BlobAnnouncement(
      attachmentId: 'file',
      relays: const ['a', 'b'],
      blobHashes: ['a' * 64, 'b' * 64],
      plainHashes: [Uint8List(32), Uint8List(32)..last = 1],
      readSecret: 's' * 32,
    );
    BlobAnnouncement replay() =>
        BlobAnnouncement.parse(first.toJson(), blocks: 2)!;
    expect(first.sameOffer(replay()), isTrue);
    final altered = replay();
    altered.plainHashes.last.last = 0;
    expect(first.sameOffer(altered), isFalse);
    expect(first.sameObjects(altered), isFalse);
    expect(first.sameDestinations(altered), isTrue);
    final otherReplica = BlobAnnouncement.parse({
      ...first.toJson(),
      'relays': ['a', 'c'],
    }, blocks: 2)!;
    expect(first.sameObjects(otherReplica), isTrue);
    expect(first.sameDestinations(otherReplica), isFalse);
    expect(first.sameOffer(otherReplica), isFalse);
    final replaced = replay();
    replaced.blobHashes.last = 'c' * 64;
    expect(first.sameOffer(replaced), isFalse);
    for (final fields in [
      {'secret': 'x' * 32},
      {'attachmentId': 'other'},
      {
        'relays': ['b', 'a'],
      },
    ]) {
      final next = BlobAnnouncement.parse({
        ...first.toJson(),
        ...fields,
      }, blocks: 2)!;
      expect(first.sameOffer(next), isFalse);
    }
  });

  test(
    'replacement waits for accepted deletes, retires busy retries and leaves other files alone',
    () async {
      final barrier = RelayCleanupBarrier();
      final release = Completer<void>();
      final releaseOther = Completer<void>();
      final events = <String>[];
      final other = barrier.clean('b', (current, retryAfter) async {
        await releaseOther.future;
        expect(current(), isTrue);
      });
      final sending = barrier.clean('a', (current, retryAfter) async {
        events.add('delete');
        await release.future;
        if (current()) events.add('next delete');
        events.add('settled');
      });
      final waiting = barrier.clean('a', (current, retryAfter) async {
        if (await retryAfter(const Duration(hours: 1))) {
          events.add('stale retry');
        }
        expect(current(), isFalse);
      });
      final ready = barrier.drain('a').then((_) => events.add('replace'));
      await waiting;
      expect(events, ['delete']);
      expect(barrier.pending('a'), isTrue);
      release.complete();
      await Future.wait([sending, ready]);
      expect(events, ['delete', 'settled', 'replace']);
      expect(barrier.pending('a'), isFalse);
      expect(barrier.pending('b'), isTrue);
      releaseOther.complete();
      await other;
      expect(barrier.pending('b'), isFalse);
    },
  );

  test(
    'retiring a profile cancels waits but retains pending delete barriers',
    () async {
      final cleanup = RelayCleanupBarrier();
      final wire = Completer<void>();
      final active = cleanup.clean('live', (current, _) async {
        await wire.future;
        expect(current(), isFalse);
      });
      final sleeping = cleanup.clean('sleeping', (current, retryAfter) async {
        expect(await retryAfter(const Duration(hours: 1)), isFalse);
        expect(current(), isFalse);
      });
      cleanup.retireAll();
      cleanup.retireAll();
      await sleeping;
      expect(cleanup.pending('sleeping'), isFalse);
      expect(cleanup.pending('live'), isTrue);
      final drained = cleanup.drain('live');
      wire.complete();
      await Future.wait([active, drained]);
      expect(cleanup.pending('live'), isFalse);
      await cleanup.clean('live', (current, _) async {
        expect(current(), isTrue);
      });
    },
  );

  test(
    'busy delete retries at most once and failure releases ownership',
    () async {
      final barrier = RelayCleanupBarrier();
      await barrier.clean('a', (current, retryAfter) async {
        expect(await retryAfter(Duration.zero), isTrue);
        expect(current(), isTrue);
        expect(await retryAfter(Duration.zero), isFalse);
      });
      expect(barrier.pending('a'), isFalse);
      await expectLater(
        barrier.clean('a', (_, _) async => throw StateError('unreachable')),
        throwsStateError,
      );
      expect(barrier.pending('a'), isFalse);
    },
  );

  test(
    'one upload per pinned relay with a shared path and bounded fallback',
    () {
      const a = PeerEndpoint(kind: PeerRouteKind.relay, host: 'a', port: 1);
      const b = PeerEndpoint(kind: PeerRouteKind.relay, host: 'b', port: 2);
      const c = PeerEndpoint(kind: PeerRouteKind.relay, host: 'c', port: 3);
      const tcp = PeerEndpoint(kind: PeerRouteKind.relay, host: 'a', port: 4);
      const hidden = PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'a',
        port: 5,
      );
      const foreign = PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'x',
        port: 6,
      );
      RelayUploadPlan plan(int attempt) => RelayUploadPlan(
        [a, a, tcp, hidden, b, c],
        (route) => route.host,
        peerHints: [foreign, hidden],
        priorFailures: attempt,
      );
      final first = plan(0);
      expect(first.primaries, {hidden, b});
      expect(first.fallback, {hidden: a});
      expect(first.pins, {hidden: 'a', a: 'a', b: 'b'});
      expect(first.standby, isNull);
      final retry = plan(1);
      expect(retry.primaries, {a, b});
      expect(retry.fallback, {a: hidden});
      final rotated = plan(2);
      expect(rotated.primaries, {c, tcp});
      expect(rotated.fallback, {tcp: hidden});
      final aliases = RelayUploadPlan(
        [a, tcp, hidden],
        (_) => 'relay',
        peerHints: const [],
        priorFailures: 0,
      );
      expect(aliases.primaries, {a});
      expect(aliases.fallback, {a: tcp});
      final mutual = RelayUploadPlan(
        [a, b, tcp, hidden, c],
        (route) => route.host,
        peerHints: [foreign, tcp, hidden, c],
        priorFailures: 0,
      );
      expect(mutual.primaries, {tcp, c});
      expect(mutual.fallback, {tcp: hidden});
      expect(mutual.pins, {tcp: 'a', hidden: 'a', c: 'c'});
    },
  );

  test('failed relay uploads rotate independent pins before retrying', () {
    final relays = List.generate(
      5,
      (i) => PeerEndpoint(kind: PeerRouteKind.relay, host: 'r$i', port: 1),
    );
    Set<PeerEndpoint> select(int attempt, List<PeerEndpoint> shared) =>
        RelayUploadPlan(
          relays,
          (route) => route.host,
          peerHints: shared,
          priorFailures: attempt,
        ).primaries;
    expect(select(0, const []), {relays[0], relays[1]});
    expect(select(1, const []), {relays[2], relays[3]});
    expect(select(2, relays), {relays[4], relays[0]});
    expect(select(1, [relays[2]]), {relays[1], relays[2]});
    final mixed = [relays[2], relays[4]];
    expect(select(0, mixed), {relays[2], relays[4]});
    expect(select(1, mixed), {relays[0], relays[2]});
    expect(select(2, mixed), {relays[1], relays[4]});
    expect(select(3, mixed), {relays[3], relays[2]});

    RelayUploadPlan plan(int attempt, List<PeerEndpoint> shared) =>
        RelayUploadPlan(
          relays,
          (route) => route.host,
          peerHints: shared,
          priorFailures: attempt,
        );
    final first = plan(0, const []);
    expect(first.standby!.primaries, {relays[2], relays[3]});
    expect(first.standby!.standby, isNull);
    expect(plan(0, mixed).standby!.primaries, {relays[0]});
    expect(plan(1, mixed).standby, isNull);
  });

  test(
    'cleanup by a second address cannot delete the advertised relay copy',
    () {
      const first = PeerEndpoint(kind: PeerRouteKind.relay, host: 'a', port: 1);
      const second = PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'b',
        port: 2,
      );
      final a = first.routeKey;
      final b = second.routeKey;
      final active =
          LeftBlobs(
              peerDeviceId: 'peer',
              relays: {
                a: (endpoint: first, key: 'one'),
                b: (endpoint: second, key: 'one'),
              },
            )
            ..note(a, 'present')
            ..note(b, 'present')
            ..note(b, 'abandoned');
      final partial = active.takePartial({a});
      expect(active.uploads, {
        a: {'present'},
      });
      expect(partial.uploads, {
        b: {'abandoned'},
      });

      final retry = LeftBlobs(
        peerDeviceId: 'peer',
        relays: {b: (endpoint: second, key: 'one')},
      )..note(b, 'present');
      retry.preserve(active);
      expect(retry.uploads, isEmpty);
      // Matching identities can narrow a deletion. They cannot grant it.
      retry.include(active);
      expect(retry.uploads, isEmpty);
    },
  );

  test(
    'partial cleanup cannot reach the surviving relay or a saved advertised copy',
    () {
      const relayA = PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'a',
        port: 1,
      );
      const relayB = PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'b',
        port: 2,
      );
      final a = relayA.routeKey;
      final b = relayB.routeKey;
      LeftBlobs upload({String pin = 'b', String peer = 'peer'}) => LeftBlobs(
        peerDeviceId: peer,
        relays: {
          a: (endpoint: relayA, key: 'a'),
          b: (endpoint: relayB, key: pin),
        },
      );
      final complete = upload()
        ..note(a, 'first')
        ..note(a, 'second')
        ..note(b, 'first')
        ..note(b, 'attempted');
      final partial = complete.takePartial({a});
      expect(complete.uploads, {
        a: {'first', 'second'},
      });
      expect(partial.uploads, {
        b: {'first', 'attempted'},
      });
      partial.preserve(upload(pin: 'new')..note(b, 'first'));
      partial.preserve(upload(peer: 'new')..note(b, 'attempted'));
      expect(partial.uploads, {
        b: {'first', 'attempted'},
      });
      partial.preserve(upload()..note(b, 'first'));
      expect(partial.uploads, {
        b: {'attempted'},
      });
      expect(complete.uploads, {
        a: {'first', 'second'},
      });
      partial.include(upload(pin: 'new')..note(b, 'wrong'));
      partial.include(
        upload()
          ..note(b, 'original')
          ..noteExpiry(b, 127),
      );
      expect(partial.expiryOf(b), 127);
      expect(partial.uploads, {
        b: {'attempted', 'original'},
      });
    },
  );
}

import 'dart:async';

import 'package:conest/src/models.dart' show PeerEndpoint, PeerRouteKind;
import 'package:conest/src/transfer/relay_blobs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
      partial.include(upload()..note(b, 'original'));
      expect(partial.uploads, {
        b: {'attempted', 'original'},
      });
    },
  );
}

import 'package:conest/src/transfer/route_striper.dart';
import 'package:flutter_test/flutter_test.dart';

/// A simulated path: blocks on it go one after another at its speed.
class _Path {
  _Path(this.bytesPerSecond);
  final double bytesPerSecond;
  DateTime busyUntil = DateTime.utc(2026);
}

void main() {
  for (final retire in [false, true]) {
    test(
      'a route reset in the final check blocks the first handoff (retire=$retire)',
      () async {
        final routes = RouteStriper<String>();
        final sent = <String>[];
        final result = await routes.sendBlock(
          ['lan'],
          bytes: 1024,
          send: (route) async {
            sent.add(route);
            return true;
          },
          stillActive: () {
            routes.resetRoutes(retirePending: retire);
            return true;
          },
          hedgesAllowed: () => false,
          isCancellation: (_) => false,
        );
        expect(sent, isEmpty);
        expect(result, isFalse);
        expect(routes.inFlightOn('lan'), 0);
      },
    );
  }

  test(
    'a reset during fallback selection never starts the retired route',
    () async {
      final routes = RouteStriper<String>();
      final sent = <String>[];
      final result = await routes.sendBlock(
        ['lan', 'iroh'],
        bytes: 1024,
        send: (route) async {
          sent.add(route);
          return route != 'lan';
        },
        stillActive: () {
          if (sent.isNotEmpty && routes.inFlightOn('lan') == 0) {
            routes.resetRoutes(retirePending: true);
          }
          return true;
        },
        hedgesAllowed: () => false,
        isCancellation: (_) => false,
      );
      expect(sent, ['lan']);
      expect(result, isFalse);
      expect(routes.inFlightOn('iroh'), 0);
    },
  );

  test('a verified arrival retires only older route failure evidence', () {
    final at = DateTime.utc(2026);
    final routes = RouteStriper<String>(now: () => at);
    final old = routes.begin('lan', 1024);
    routes.heardFrom('lan');
    final next = routes.begin('lan', 1024);
    routes.noteLate('lan', lease: old);
    routes.failed(old);
    expect(routes.isLate('lan'), isFalse);
    expect(routes.isResting('lan'), isFalse);
    routes.noteLate('lan', lease: next);
    expect(routes.isLate('lan'), isTrue);
    routes.failed(next);
    expect(routes.isResting('lan'), isTrue);
    final probe = routes.begin('lan', 1024);
    routes.failed(probe);
    expect(routes.probeFailed('lan'), isTrue);
    routes.resetRoutes();
    routes.noteLate('lan', lease: probe);
    expect(routes.isLate('lan'), isFalse);
    expect(routes.probeFailed('lan'), isFalse);
  });

  test(
    'a late fast route yields the next block but remains a fallback',
    () async {
      var now = DateTime.utc(2026);
      final routes = RouteStriper<String>(
        now: () => now,
        priorBytesPerSecond: const {'lan': 8, 'iroh': 1},
      );
      const pair = ['lan', 'iroh'];
      expect(routes.order(pair), pair);
      routes.noteLate('lan');
      expect(routes.order(pair), ['iroh', 'lan']);
      expect(routes.order(['lan', 'lan']), ['lan']);
      now = now.add(const Duration(minutes: 2));
      expect(routes.order(pair), pair);
      routes.noteLate('lan');
      final sent = <String>[];
      expect(
        await routes.sendBlock(
          pair,
          bytes: 1024,
          send: (route) async {
            sent.add(route);
            return route == 'lan';
          },
          stillActive: () => true,
          hedgesAllowed: () => false,
          isCancellation: (_) => false,
        ),
        isTrue,
      );
      expect(sent, ['iroh', 'lan']);
      expect(routes.isLate('lan'), isFalse);
      expect(routes.isResting('iroh'), isTrue);
      routes.noteLate('lan');
      expect(routes.order(['iroh', 'lan']), pair);
      routes.resetRoutes();
      expect(routes.order(pair), pair);
    },
  );

  test(
    'an old timed-out block cannot undo a newer arrival on the same route',
    () {
      final instant = DateTime.utc(2026);
      final routes = RouteStriper<String>(now: () => instant);
      final old = routes.begin('lan', 1024);
      final newer = routes.begin('lan', 1024);
      final latest = routes.begin('lan', 1024);
      routes.succeeded(newer);
      routes.failed(old);
      expect(routes.isResting('lan'), isFalse);
      expect(routes.statsOf('lan').failureStreak, 0);
      routes.failed(latest);
      expect(routes.isResting('lan'), isTrue);
      expect(routes.statsOf('lan').failureStreak, 1);
      expect(routes.inFlightOn('lan'), 0);
    },
  );

  test(
    'rolling hedge delay matches the latest 32 samples and exact microsecond floor',
    () {
      var now = DateTime.utc(2026);
      final routes = RouteStriper<String>(now: () => now);
      final samples = <int>[];
      for (final us in [
        1500000,
        1500001,
        1500000,
        for (var i = 0; i < 128; i++) (i * 591829) % 3100000 + 1,
        ...List.filled(32, 5000),
      ]) {
        final turn = routes.begin('lan', 131072);
        now = now.add(Duration(microseconds: us));
        routes.succeeded(turn);
        if (samples.length == 32) samples.removeAt(0);
        samples.add(us);
        final ordered = [...samples]..sort();
        final us90 = ordered[((ordered.length - 1) * 0.9).round()];
        expect(
          routes.hedgeDelay('lan').inMicroseconds,
          us90 < 1500000 ? 3000000 : us90 * 2,
        );
      }
    },
  );

  test('idle eviction and reset retire only the old path timing', () {
    var now = DateTime.utc(2026);
    final routes = RouteStriper<String>(now: () => now);
    final lan = routes.begin('lan', 1024);
    final other = routes.begin('iroh', 1024);
    now = now.add(const Duration(seconds: 5));
    routes.succeeded(lan);
    now = now.add(const Duration(seconds: 2));
    routes.succeeded(other);
    final draining = routes.begin('iroh', 1024);
    routes.forgetIdle('lan');
    routes.forgetIdle('iroh');
    expect(routes.hedgeDelay('lan'), const Duration(seconds: 3));
    expect(routes.hedgeDelay('iroh'), const Duration(seconds: 14));
    routes.resetRoutes();
    now = now.add(const Duration(seconds: 20));
    routes.succeeded(draining);
    expect(routes.hedgeDelay('iroh'), const Duration(seconds: 3));
    final fresh = routes.begin('iroh', 1024);
    now = now.add(const Duration(seconds: 3));
    routes.succeeded(fresh);
    expect(routes.hedgeDelay('iroh'), const Duration(seconds: 6));
    routes.resetRoutes();
  });

  test('blocks are shared about as the two paths\' speeds are', () {
    var now = DateTime.utc(2026);
    final striper = RouteStriper<String>(now: () => now);
    final paths = {'lan': _Path(10e6), 'iroh': _Path(1e6)};
    const block = 1024 * 1024;
    const window = 8;
    final pending = <(DateTime, StripeLease<String>)>[];
    final sent = {'lan': 0, 'iroh': 0};
    var started = 0;
    while (started < 400 || pending.isNotEmpty) {
      while (pending.length < window && started < 400) {
        final route = striper.order(paths.keys).first;
        final path = paths[route]!;
        final start = path.busyUntil.isAfter(now) ? path.busyUntil : now;
        final done = start.add(
          Duration(microseconds: (block / path.bytesPerSecond * 1e6).round()),
        );
        path.busyUntil = done;
        pending.add((done, striper.begin(route, block)));
        sent[route] = sent[route]! + 1;
        started++;
      }
      pending.sort((a, b) => a.$1.compareTo(b.$1));
      final (at, lease) = pending.removeAt(0);
      now = at;
      striper.succeeded(lease);
    }
    final lanShare = sent['lan']! / 400;
    // 10 and 1 MB/s: about 91% and 9%.
    expect(lanShare, inInclusiveRange(0.82, 0.96));
    expect(sent['iroh'], greaterThan(0));
  });

  test('a route not measured yet gets one block to learn its speed', () {
    var now = DateTime.utc(2026);
    final striper = RouteStriper<String>(
      now: () => now,
      priorBytesPerSecond: {'lan': 10e6, 'iroh': 1e6},
    );
    final first = striper.begin(striper.order(['lan', 'iroh']).first, 1000);
    expect(first.route, 'lan');
    // LAN busy, Iroh never measured: Iroh gets the next block.
    final second = striper.begin(striper.order(['lan', 'iroh']).first, 1000);
    expect(second.route, 'iroh');
    now = now.add(const Duration(milliseconds: 1));
    striper.succeeded(second); // Iroh turns out fast: 1 MB/s → 1000 B/ms.
    expect(striper.speedOf('iroh'), closeTo(1e6, 1));
    // LAN is still unmeasured: it does not go ahead of an idle Iroh.
    expect(striper.order(['lan', 'iroh']).first, 'iroh');
    now = now.add(const Duration(milliseconds: 1));
    striper.succeeded(first);
    // Both measured (LAN 0.5 MB/s, Iroh 1 MB/s): plain shares from here.
    expect(striper.order(['lan', 'iroh']).first, 'iroh');
  });

  test('a failed route rests and the other takes the next blocks', () {
    var now = DateTime.utc(2026);
    final striper = RouteStriper<String>(
      now: () => now,
      priorBytesPerSecond: {'lan': 10e6, 'iroh': 1e6},
    );
    expect(striper.order(['lan', 'iroh']).first, 'lan');
    striper.failed(striper.begin('lan', 1000));
    expect(striper.order(['lan', 'iroh']).first, 'iroh');
    now = now.add(const Duration(seconds: 6));
    expect(striper.order(['lan', 'iroh']).first, 'lan');
    // Only one route left: it is used even while resting.
    striper.failed(striper.begin('lan', 1000));
    expect(striper.order(['lan']), ['lan']);
  });

  test('hedging waits for data, then stays within its budget', () {
    var now = DateTime.utc(2026);
    final striper = RouteStriper<String>(now: () => now);
    const block = 1000;
    expect(striper.mayHedge(block), isFalse);
    for (var i = 0; i < 100; i++) {
      final lease = striper.begin('lan', block);
      now = now.add(const Duration(milliseconds: 100));
      striper.succeeded(lease);
    }
    // 100 kB sent: 10% is 10 blocks' worth, two at a time.
    expect(striper.mayHedge(block), isTrue);
    final first = striper.begin('iroh', block, hedge: true);
    final second = striper.begin('iroh', block, hedge: true);
    expect(striper.mayHedge(block), isFalse);
    striper.succeeded(first);
    striper.failed(second);
    var hedges = 2;
    while (striper.mayHedge(block)) {
      striper.succeeded(striper.begin('iroh', block, hedge: true));
      hedges++;
    }
    expect(hedges * block, lessThanOrEqualTo((100 + hedges) * block * 0.1));
    // A late block waits at least 3 s, or twice its route's slow blocks.
    expect(striper.hedgeDelay('lan'), const Duration(seconds: 3));
  });

  test('an ended lease cannot be counted twice', () {
    final at = DateTime.utc(2026);
    final striper = RouteStriper<String>(
      now: () => at,
      priorBytesPerSecond: {'lan': 10e6, 'iroh': 1e6},
    );
    // No time passes: no speed sample, only the bookkeeping.
    final lease = striper.begin('lan', 10);
    striper.succeeded(lease);
    // A late failure report for the same block changes nothing: the route
    // does not rest, and it is not counted as in flight.
    striper.failed(lease);
    expect(striper.order(['iroh', 'lan']).first, 'lan');
  });

  test('a failing unmeasured route is not tried ahead of a working one, '
      'and rests longer each time', () {
    var now = DateTime.utc(2026);
    final striper = RouteStriper<String>(
      now: () => now,
      priorBytesPerSecond: {'lan': 10e6, 'iroh': 1e6},
    );
    // LAN is measured and idle; Iroh was never measured.
    final lan = striper.begin('lan', 1000);
    now = now.add(const Duration(microseconds: 100));
    striper.succeeded(lan);
    expect(striper.order(['iroh', 'lan']).first, 'lan');
    // LAN busy: Iroh is probed once, and fails.
    final busy = striper.begin('lan', 1000);
    expect(striper.order(['lan', 'iroh']).first, 'iroh');
    final probe = striper.begin('iroh', 1000);
    striper.failed(probe);
    expect(striper.order(['lan', 'iroh']).first, 'lan');
    expect(striper.unmeasured('iroh'), isTrue);
    // After the first rest it is probed again (LAN still busy) and fails
    // again: now it rests twice as long.
    now = now.add(const Duration(seconds: 6));
    expect(striper.order(['lan', 'iroh']).first, 'iroh');
    striper.failed(striper.begin('iroh', 1000));
    now = now.add(const Duration(seconds: 6));
    expect(striper.order(['lan', 'iroh']).first, 'lan');
    now = now.add(const Duration(seconds: 6));
    expect(striper.order(['lan', 'iroh']).first, 'iroh');
    striper.succeeded(busy);
    // With LAN idle, a dead unmeasured route never goes first.
    striper.failed(striper.begin('iroh', 1000));
    now = now.add(const Duration(minutes: 6));
    expect(striper.order(['lan', 'iroh']).first, 'lan');
  });

  test('a block on a route being probed may be hedged beyond the budget', () {
    final striper = RouteStriper<String>();
    expect(striper.mayHedge(1000), isFalse);
    expect(striper.mayHedge(1000, probing: true), isTrue);
  });

  test(
    'an unmeasured route never goes ahead of an idle one that delivered',
    () {
      var now = DateTime.utc(2026);
      final striper = RouteStriper<String>(
        now: () => now,
        priorBytesPerSecond: {'lan': 0.5e6, 'iroh': 50e6},
      );
      final lease = striper.begin('lan', 100000);
      now = now.add(const Duration(milliseconds: 200));
      striper.succeeded(lease);
      expect(striper.order(['iroh', 'lan']).first, 'lan');
    },
  );

  test('a hedge on a route being probed does not use the hedging budget', () {
    final striper = RouteStriper<String>();
    striper.begin('a', 1000, hedge: true, probing: true);
    striper.succeeded(striper.begin('a', 1000000));
    // 1000 bytes of probing would have been over 0.1% of sent bytes.
    expect(striper.mayHedge(50000), isTrue);
  });

  test(
    'a late route is not counted on, and delivery within a time is known',
    () {
      var now = DateTime.utc(2026);
      final striper = RouteStriper<String>(now: () => now);
      striper.succeeded(striper.begin('lan', 1000));
      now = now.add(const Duration(seconds: 1));
      expect(
        striper.deliveredWithin('lan', const Duration(minutes: 3)),
        isTrue,
      );
      striper.noteLate('lan');
      expect(striper.isLate('lan'), isTrue);
      now = now.add(const Duration(minutes: 4));
      expect(striper.isLate('lan'), isFalse);
      expect(
        striper.deliveredWithin('lan', const Duration(minutes: 3)),
        isFalse,
      );
    },
  );
}

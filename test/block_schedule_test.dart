import 'dart:io';
import 'dart:math';

import 'package:conest/src/transfer/block_schedule.dart';
import 'package:conest/src/transfer/block_sources.dart';
import 'package:conest/src/transfer/verified_blocks.dart';
import 'package:flutter_test/flutter_test.dart';

const _blockBytes = 128 * 1024;
const _sender = BlockSource.peer('sender');
const _own = BlockSource.peer('own');
const _relay = BlockSource.relayBlob('relay');
const _other = BlockSource.retained('retained');

void main() {
  test('the requested attachment scheduler backend is loaded', () {
    final backend = Platform.environment['CONEST_BLOCK_SCHEDULE_NATIVE'];
    if (backend != null) expect(BlockSchedule.isNative, backend == '1');
    final limits = Platform.environment['CONEST_BLOCK_SCHEDULE_V2_NATIVE'];
    if (limits != null) expect(BlockSchedule.hasNativeLimits, limits == '1');
    expect(
      BlockSchedule.refill(
        0x8000,
        2,
        4,
        4,
        1,
        1,
        0,
        0,
        linked: 1,
        maxPaths: 0,
        retained: 2,
        readsPerAccount: 2,
      ),
      BlockSchedule.hasNativeLimits ? 2 | 2 << 3 : -1,
    );
    final live = Platform.environment['CONEST_BLOCK_CHOICE_NATIVE'];
    final route = Platform.environment['CONEST_BLOCK_ROUTE_NATIVE'];
    final timing = Platform.environment['CONEST_BLOCK_ROUTE_V2_NATIVE'];
    if (timing != null) {
      expect(BlockSchedule.hasNativeTimedRoute, timing == '1');
    }
    final relay = Platform.environment['CONEST_BLOCK_RELAY_NATIVE'];
    final feedback = Platform.environment['CONEST_BLOCK_FEEDBACK_NATIVE'];
    if (feedback != null) {
      expect(BlockSchedule.hasNativeFeedback, feedback == '1');
    }
    if (relay != null) expect(BlockSchedule.hasNativeRelay, relay == '1');
    if (route != null) expect(BlockSchedule.hasNativeRoute, route == '1');
    if (live != null) {
      expect(BlockSchedule.hasNativeChoice, live == '1');
      expect(BlockSchedule.hasNativeHedge, live == '1');
    }
    final native = BlockSchedule.isNative;
    expect(
      BlockSchedule.refill(0x8080, 2, 8, 1, 1, 2, 0, 0),
      native ? 2 : -1,
      reason: 'two providers compete for a single remaining slot',
    );
    expect(BlockSchedule.refill(0, 2, 8, 0, 1, double.nan, 0, 0), -1);
    final set = BlockSourceSet(primary: _sender, blockBytes: _blockBytes)
      ..add(_own)
      ..add(const BlockSource.peer('third'))
      ..add(const BlockSource.peer('fourth'));
    final choose = set.planWindow();
    for (var index = 0; index < 32; index++) {
      final selected = choose(index);
      expect(selected, set.sources[index % 4]);
      set.begin(index, selected!);
    }
    expect(choose(32), isNull);
  });

  for (final native in [true, false]) {
    test('a new sibling cannot bypass a running path limit $native', () {
      for (final maximum in [1, 2]) {
        final set = BlockSourceSet(
          primary: _sender,
          blockBytes: _blockBytes,
          useNativePlanner: native,
        );
        if (maximum == 2) set.add(_own);
        final paths = (direct: null, maximum: maximum);
        final pick = set.planWindow(paths: paths);
        for (var index = 0; index < maximum; index++) {
          set.begin(index, pick(index)!);
        }
        const newPeer = BlockSource.peer('new');
        set.add(newPeer, preferred: true);
        expect(pick(2), set.choose(2, paths: paths));
        expect(pick(2), isNot(newPeer));
        set.peerRouteChanged(_sender.id);
        expect(pick(2), newPeer);
      }
    });

    test(
      'a reset during hedge admission releases the entire sweep $native',
      () {
        for (final resetAt in [0, 1]) {
          var now = DateTime.utc(2026);
          final set =
              BlockSourceSet(
                  primary: _sender,
                  blockBytes: _blockBytes,
                  now: () => now,
                  useNativePlanner: native,
                )
                ..add(_own)
                ..begin(0, _sender)
                ..begin(1, _sender);
          now = now.add(const Duration(seconds: 9));
          final asked = <int>[];
          final taken = set.takeHedges(
            admit: (index, source) {
              asked.add(index);
              if (index == resetAt) set.resetRoutes();
              return true;
            },
          );
          expect(asked, [0, if (resetAt == 1) 1]);
          expect(taken, isEmpty);
          expect(set.hasRequests, isFalse);
          expect(set.inFlightOn(_own), 0);
          expect(set.nextHedgeIn(), isNull);
        }
      },
    );

    test(
      'provider refills cannot loop failed peer probes (native allowed $native)',
      () {
        var now = DateTime.utc(2026);
        final set =
            BlockSourceSet(
                primary: _sender,
                blockBytes: _blockBytes,
                now: () => now,
                windowPerSource: 2,
                useNativePlanner: native,
              )
              ..add(_relay)
              ..begin(0, _sender)
              ..begin(1, _sender)
              ..failed(0, _sender)
              ..failed(1, _sender)
              ..begin(0, _relay)
              ..begin(1, _relay);
        // Failures from the first window did not use the probe.
        expect(set.planWindow()(2), _sender);
        set.begin(2, _sender);
        set.reconcile({0, 1});
        expect(set.choose(2), _sender, reason: 'cancelled without blame');
        set
          ..begin(2, _sender)
          ..failed(2, _sender);
        expect(set.refillAfterFailure(_sender, 2), const Duration(seconds: 5));
        for (var index = 0; index < 64; index++) {
          expect(set.choose(index + 2), isNull);
          expect(set.takeHedges(), isEmpty);
          set.delivered(index, _relay);
          final choose = set.planWindow();
          expect(choose(index + 2), _relay);
          set.begin(index + 2, _relay);
          expect(choose(index + 3), isNull);
        }
        now = now.add(const Duration(seconds: 5));
        expect(set.choose(66), _sender);
        set
          ..begin(66, _sender)
          ..failed(66, _sender)
          ..begin(66, _sender)
          ..failed(66, _sender);
        expect(
          set.refillAfterFailure(_sender, 66),
          const Duration(seconds: 10),
        );
        set.striper.heardFrom(_sender);
        expect(set.choose(66), _sender);
        set
          ..begin(66, _sender)
          ..failed(66, _sender)
          ..begin(66, _sender)
          ..failed(66, _sender);
        expect(set.choose(66), isNull);
        set.resetRoutes();
        expect(set.choose(66), _sender);
      },
    );

    test(
      'provider cooldown survives peer refills (native allowed $native)',
      () {
        var now = DateTime.utc(2026);
        final set = BlockSourceSet(
          primary: _sender,
          blockBytes: _blockBytes,
          now: () => now,
          windowPerSource: 2,
          useNativePlanner: native,
        )..add(_relay);
        set
          ..begin(0, _sender)
          ..begin(1, _sender)
          ..begin(2, _relay)
          ..failed(2, _relay);
        for (final seconds in [5, 10, 20]) {
          expect(set.refillAfterFailure(_relay, 2), Duration(seconds: seconds));
          now = now.add(
            Duration(seconds: seconds) - const Duration(microseconds: 1),
          );
          expect(set.choose(2), isNull);
          expect(set.planWindow()(2), isNull);
          expect(set.takeHedges(), isEmpty);
          now = now.add(const Duration(microseconds: 1));
          expect(set.choose(2), _relay);
          set
            ..begin(2, _relay)
            ..failed(2, _relay);
        }
        set.add(_other);
        expect(set.refillAfterFailure(_relay, 2), Duration.zero);
        final pick = set.planWindow();
        expect(pick(2), _other);
        set.begin(2, _other);
        expect(pick(3), _other);
        expect(set.refillAfterFailure(_relay, 2), isNull);
        set.resetRoutes();
        expect(set.refillAfterFailure(_relay, 2), isNull);
      },
    );
  }

  test('reconciliation and reissue create a new send identity', () {
    final set = BlockSourceSet(primary: _sender, blockBytes: _blockBytes)
      ..add(_own);
    expect(set.requestTurn(7, _sender), isNull);
    set.begin(7, _sender);
    final first = set.requestTurn(7, _sender);
    expect(first, isNotNull);
    set
      ..begin(7, _sender)
      ..begin(7, _own, hedge: true)
      ..reconcile({7});
    expect(identical(first, set.requestTurn(7, _sender)), isTrue);
    final hedge = set.requestTurn(7, _own);
    expect(identical(first, hedge), isFalse);
    set.failed(7, _sender);
    expect(set.requestTurn(7, _sender), isNull);
    expect(identical(hedge, set.requestTurn(7, _own)), isTrue);
    set.reconcile({});
    expect(set.requestTurn(7, _own), isNull);
    set.begin(7, const BlockSource.peer('sender'));
    final reissue = set.requestTurn(7, _sender);
    expect(reissue, isNotNull);
    expect(identical(first, reissue), isFalse);
    set
      ..reconcile({})
      ..begin(7, _sender);
    expect(identical(reissue, set.requestTurn(7, _sender)), isFalse);
    set.timedOut();
    expect(set.requestTurn(7, _sender), isNull);
    set
      ..begin(7, _sender)
      ..delivered(7, _sender);
    expect(set.requestTurn(7, _sender), isNull);
  });

  test('provider cancellation leaves the live peer hedge untouched', () {
    final set = BlockSourceSet(primary: _sender, blockBytes: _blockBytes)
      ..add(_relay)
      ..begin(5, _relay)
      ..begin(5, _sender, hedge: true)
      ..begin(6, _relay);
    final turn = set.requestTurn(5, _relay);
    final peer = set.requestTurn(5, _sender);
    final lease = set.claimProvider(5, _relay)!;
    expect(lease.current, isTrue);
    expect(set.cancelProviders(), [6]);
    expect(lease.current, isFalse);
    expect(set.requestTurn(5, _relay), isNull);
    expect(identical(peer, set.requestTurn(5, _sender)), isTrue);
    set.begin(5, _relay, hedge: true);
    expect(identical(turn, set.requestTurn(5, _relay)), isFalse);
    expect(set.claimProvider(5, _relay)!.current, isTrue);
    expect(set.delivered(5, _sender), isTrue);
    expect(set.hasRequests, isFalse);
  });

  test('a sealed-byte cap applies across both provider kinds and hedges', () {
    for (final (bytes, limit) in [(1 << 20, 3), (4 << 20, 0)]) {
      final set = BlockSourceSet(primary: _sender, blockBytes: bytes)
        ..add(_relay)
        ..add(_other)
        ..begin(0, _sender);
      if (limit > 0) set.begin(0, _relay, hedge: true);
      final choose = set.planWindow();
      var index = 1;
      while (true) {
        final source = choose(index);
        if (source == null) break;
        set.begin(index++, source);
        expect(index, lessThanOrEqualTo(8 + limit));
      }
      expect(set.inFlightOn(_sender), 8);
      expect(set.inFlightOn(_relay) + set.inFlightOn(_other), limit);
    }
  });

  test('an excluded provider still holds its shared slot until cancelled', () {
    for (final native in [true, false]) {
      final set =
          BlockSourceSet(
              primary: _sender,
              blockBytes: _blockBytes,
              windowPerSource: 1,
              useNativePlanner: native,
            )
            ..add(_relay)
            ..add(_other, preferred: true)
            ..begin(7, _relay);
      expect(set.choose(7), _sender);
      set.begin(8, _sender);
      expect(set.choose(7), isNull);
      final turn = set.requestTurn(7, _relay);
      expect(set.cancelRequest(7, _relay, turn), isTrue);
      expect(set.choose(7), _other);
      set.begin(7, _other);
      expect(set.cancelRequest(7, _relay, turn), isFalse);
      expect(set.choose(7), isNull);
    }
  });

  test('a change during dispatch discards stale unissued choices', () {
    final set = BlockSourceSet(primary: _sender, blockBytes: _blockBytes)
      ..add(_own)
      ..add(_relay);
    final choose = set.planWindow();
    expect(choose(0), _sender);
    set
      ..begin(0, _sender)
      ..remove(_own)
      ..add(_other, preferred: true);
    expect(choose(1), _other);
    set
      ..begin(1, _other)
      ..cancelProviders();
    expect(choose(1), set.choose(1));
    final restarted = set.planWindow();
    set.reconcile({});
    expect(restarted(0), set.choose(0));
    set.begin(0, _sender);
    final next = set.planWindow();
    expect(next(0), set.choose(0), reason: 'hedges use live exclusions');
  });

  test(
    'a revoked relay cannot refill a full peer window or revive a dropped source',
    () {
      for (final native in [true, false]) {
        final set =
            BlockSourceSet(
                primary: _sender,
                blockBytes: _blockBytes,
                windowPerSource: 2,
                useNativePlanner: native,
              )
              ..add(_relay)
              ..begin(0, _sender)
              ..begin(1, _sender);
        final choose = set.planWindow();
        expect(choose(2), _relay);
        set
          ..begin(2, _relay)
          ..begin(0, _relay, hedge: true);
        final request = set.claimProvider(2, _relay)!;
        expect(set.updateRelayAvailability(_relay.id, allowed: false), [2]);
        expect(request.current, isFalse);
        expect(set.hasRequest(0), isTrue);
        expect(set.striper.isResting(_relay), isFalse);
        expect(choose(2), isNull);
        expect(set.updateRelayAvailability(_relay.id, allowed: true), isEmpty);
        expect(set.choose(2), _relay);
        set.drop(_relay);
        set.updateRelayAvailability(_relay.id, allowed: true);
        expect(set.contains(_relay), isFalse);
        expect(set.choose(2), isNull);
      }
    },
  );

  test('a refused or different handoff never consumes a planned slot', () {
    final set = BlockSourceSet(primary: _sender, blockBytes: _blockBytes)
      ..add(_own);
    final choose = set.planWindow();
    expect(choose(0), _sender);
    expect(choose(0), _sender, reason: 'no begin, no lease');
    final other = set.planWindow();
    expect(other(0), _sender);
    set.begin(0, _own);
    expect(other(1), _sender, reason: 'actual outstanding load wins');
    set.reconcile({});
    final activated = set.planWindow();
    expect(activated(0), _sender);
    set
      ..begin(0, _sender)
      ..reconcile({})
      ..begin(0, _sender)
      ..begin(1, _own);
    expect(activated(2), _sender, reason: 'reissue changed the window');
  });

  test('load, measured routes, shared providers and cooldown match Dart', () {
    final random = Random(541227);
    final now = DateTime.utc(2026, 12, 27);
    var compared = 0;
    for (var round = 0; round < 240; round++) {
      final routes = [_sender, _own, _relay, _other]..shuffle(random);
      final count = 2 + random.nextInt(3);
      final capacity = 1 + random.nextInt(8);
      final rates = {
        for (final route in routes)
          route: (1 << random.nextInt(9)).toDouble() * 1024,
      };
      final sets = [
        for (final native in [true, false])
          BlockSourceSet(
            primary: routes.first,
            blockBytes: _blockBytes,
            now: () => now,
            priorBytesPerSecond: rates,
            windowPerSource: capacity,
            useNativePlanner: native,
          ),
      ];
      var index = 0;
      var providers = 0;
      for (final source in routes.take(count)) {
        final preferred = random.nextBool();
        final measured = random.nextBool();
        final resting = random.nextInt(5) == 0;
        final late = random.nextInt(4) == 0;
        final took = Duration(milliseconds: 1 + random.nextInt(100));
        for (final set in sets) {
          set.add(source, preferred: preferred);
          if (measured) {
            set.striper
                .statsOf(source)
                .recordSuccess(now, bytes: _blockBytes, took: took);
          }
          if (resting) {
            set.striper.statsOf(source).recordFailure(now);
          }
          if (late) set.striper.noteLate(source);
        }
        final load = random.nextInt(capacity + 1);
        for (var i = 0; i < load; i++) {
          if (source.route != SourceRoute.peer && ++providers > capacity) {
            break;
          }
          for (final set in sets) {
            set.begin(index, source, hedge: i == 1);
          }
          index++;
        }
      }
      for (var held = 0; held <= index; held++) {
        expect(
          sets.first.choose(held),
          sets.last.choose(held),
          reason: 'replacement or hedge $held in round $round',
        );
      }
      final choose = sets.first.planWindow();
      while (true) {
        final selected = choose(index);
        expect(selected, sets.last.choose(index), reason: 'round $round');
        if (selected == null) break;
        for (final set in sets) {
          set.begin(index, selected);
        }
        expect(index++, lessThan(32));
        compared++;
      }
      expect(
        sets.first.inFlightOn(_relay) + sets.first.inFlightOn(_other),
        lessThanOrEqualTo(capacity),
      );
    }
    expect(compared, greaterThan(500));
  });

  test('restricted windows match live choices after every request', () {
    var compared = 0;
    for (var bits = 0; bits < 256; bits++) {
      final paths = (
        direct: bits & 1 == 0 ? null : _sender.id,
        maximum: (bits >> 1) % 3,
      );
      final held = <BlockSource>{if (bits & 4 != 0) _own};
      final local = bits & 8 == 0 ? null : _other;
      final sets = [
        for (final native in [true, false])
          BlockSourceSet(
              primary: _sender,
              blockBytes: _blockBytes,
              windowPerSource: 4,
              useNativePlanner: native,
            )
            ..add(_own)
            ..add(_other)
            ..add(_relay)
            ..retainWithin(bits & 16 == 0 ? 1 : 2, localCache: local)
            ..updateRelayAvailability(
              _relay.id,
              allowed: true,
              draining: bits & 32 != 0,
            ),
      ];
      for (final set in sets) {
        if (bits & 64 != 0) set.begin(0, _own);
        if (bits & 128 != 0) set.begin(1, _relay);
      }
      final choose = sets.first.planWindow(paths: paths, held: held);
      for (var index = 2; ; index++) {
        final actual = choose(index);
        final expected = sets.last.choose(index, paths: paths, held: held);
        expect(actual, expected, reason: 'policy $bits at request $index');
        if (actual == null) break;
        for (final set in sets) {
          set.begin(index, actual);
        }
        expect(index, lessThan(18));
        compared++;
      }
    }
    expect(compared, greaterThan(500));
  });

  test('hedge delay reflects new throughput after a cached timer read', () {
    var now = DateTime.utc(2026);
    final set = BlockSourceSet(
      primary: _sender,
      blockBytes: _blockBytes,
      now: () => now,
    )..add(_own);
    for (final (index, seconds) in [(0, 4), (1, 7)]) {
      set.begin(index, _sender);
      now = now.add(Duration(seconds: seconds));
      set.delivered(index, _sender);
      final delay = Duration(seconds: 2 * seconds);
      expect(set.striper.hedgeDelay(_sender), delay);
      expect(set.striper.hedgeDelay(_sender), delay);
    }
    set.begin(2, _sender);
    expect(set.nextHedgeIn(), const Duration(seconds: 14));
    now = now.add(const Duration(seconds: 13));
    expect(set.takeHedges(), isEmpty);
    now = now.add(const Duration(seconds: 1));
    expect(set.takeHedges(), [(2, _own)]);
  });

  test('checkpoint snapshots and lower gaps survive out of order delivery', () {
    for (final count in [1, 31, 32, 33, 63, 64, 65, 1023, 1024, 1025, 16384]) {
      final have = <int>{
        for (var i = 1; i < count; i++)
          if (i % 1023 != 0 && i != count - 2) i,
      };
      final sorted = have.toList();
      final blocks = VerifiedBlocks(count, [
        -1,
        ...sorted.reversed,
        ...sorted,
        count,
      ]);
      final checkpoint = blocks.snapshot();
      expect(checkpoint, sorted);
      expect(blocks.length, have.length);
      expect(blocks.nextMissing(), 0);
      final asked = <int>{0};
      for (var i = 1; i < count; i++) {
        if (have.contains(i)) continue;
        expect(blocks.nextMissing(asked), i);
        asked.add(i);
      }
      expect(blocks.nextMissing(asked), -1);
      if (asked.length > 1) {
        final last = asked.last;
        asked.remove(last);
        expect(blocks.nextMissing(asked), last);
        asked.add(last);
      }
      for (final index in asked.toList().reversed) {
        expect(blocks.add(index), isTrue);
        expect(blocks.add(index), isFalse);
      }
      expect(blocks.nextMissing(), -1);
      expect(blocks.snapshot(), Iterable<int>.generate(count));
      blocks.clear();
      expect(blocks.nextMissing(), 0);
      expect(blocks.isEmpty, isTrue);
      expect(checkpoint, sorted, reason: 'the pending flush is immutable');
    }
    for (final count in [-1, 0, 16385, 1 << 50]) {
      final blocks = VerifiedBlocks(count, [0]);
      expect(blocks.add(0), isFalse);
      expect(blocks.nextMissing(), -1);
    }
  });
}

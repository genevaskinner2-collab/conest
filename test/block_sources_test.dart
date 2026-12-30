import 'package:conest/src/transfer/block_sources.dart';
import 'package:flutter_test/flutter_test.dart';

const _block = 128 * 1024;
const _laptop = BlockSource.peer('laptop');
const _phone = BlockSource.peer('phone');
const _sender = BlockSource.peer('sender');

/// A source as the tests simulate it: blocks on it go one after another.
class _Path {
  _Path(this.secondsPerBlock);
  final double secondsPerBlock;
  DateTime busyUntil = DateTime.utc(2026);
}

/// Fetches [blocks] blocks from [paths] the way the controller does
/// (window per source, ask for the next block whenever there is room) and
/// returns how many came from each. [onDelivered] may change the set.
Map<BlockSource, int> _fetch(
  BlockSourceSet Function(DateTime Function() now) make, {
  required int blocks,
  required Map<BlockSource, _Path> paths,
  void Function(BlockSourceSet set, int delivered)? onDelivered,
  Set<int>? received,
}) {
  var now = DateTime.utc(2026);
  final set = make(() => now);
  final have = received ?? <int>{};
  final asked = <int>{};
  final pending = <(DateTime, int, BlockSource)>[];
  void topUp() {
    set.reconcile(asked);
    while (true) {
      int next = -1;
      for (var i = 0; i < blocks; i++) {
        if (!have.contains(i) && !asked.contains(i)) {
          next = i;
          break;
        }
      }
      if (next < 0) return;
      final source = set.choose(next);
      if (source == null) return;
      final path = paths[source]!;
      final start = path.busyUntil.isAfter(now) ? path.busyUntil : now;
      final done = start.add(
        Duration(microseconds: (path.secondsPerBlock * 1e6).round()),
      );
      path.busyUntil = done;
      asked.add(next);
      set.begin(next, source);
      pending.add((done, next, source));
    }
  }

  topUp();
  final counts = <BlockSource, int>{};
  while (have.length < blocks) {
    expect(pending, isNotEmpty, reason: 'the fetch stalled');
    pending.sort((a, b) => a.$1.compareTo(b.$1));
    final (at, index, source) = pending.removeAt(0);
    now = at;
    // A source taken out meanwhile: its blocks never come.
    if (!set.contains(source)) continue;
    if (have.contains(index)) continue;
    set.delivered(index, source);
    have.add(index);
    asked.remove(index);
    counts[source] = (counts[source] ?? 0) + 1;
    onDelivered?.call(set, have.length);
    // What a removed source had asked is asked again.
    asked.retainAll(
      pending.where((p) => set.contains(p.$3)).map((p) => p.$2).toSet(),
    );
    topUp();
  }
  return counts;
}

void main() {
  for (final native in [true, false]) {
    test('a paused relay keeps its live lease but admits no work native=$native',
        () {
      const store = BlockSource.relayBlob('server');
      var now = DateTime.utc(2026);
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
        useNativePlanner: native,
      )
        ..add(store)
        ..begin(0, store)
        ..begin(1, _sender);
      final lease = set.claimProvider(0, store)!;
      final before = set.planWindow();
      expect(set.choose(2, held: {_sender}), store);
      expect(
        set.updateRelayAvailability(store.id, allowed: true, draining: true),
        isEmpty,
      );
      expect(lease.current, isTrue);
      expect(set.choose(2, held: {_sender}), isNull);
      expect(before(2), _sender);
      expect(set.planWindow()(2), _sender);
      expect(set.choose(1), isNull);
      now = now.add(const Duration(seconds: 10));
      expect(set.takeHedges().where((e) => e.$2 == store), isEmpty);
      expect(set.delivered(0, store), isTrue);
      expect(lease.current, isFalse);
      expect(set.choose(3, held: {_sender}), isNull);
      set.updateRelayAvailability(store.id, allowed: true);
      expect(set.choose(3, held: {_sender}), store);
      set.begin(3, store);
      final renewed = set.claimProvider(3, store)!;
      set.updateRelayAvailability(store.id, allowed: true, draining: true);
      expect(set.updateRelayAvailability(store.id, allowed: false), [3]);
      expect(renewed.current, isFalse);
      expect(set.wasDropped(store), isFalse);
      set.updateRelayAvailability(store.id, allowed: true);
      expect(set.choose(3, held: {_sender}), store);
    });
  }

  test(
    'a missed deadline hedges the old block without demoting a proven peer',
    () {
      var now = DateTime.utc(2026);
      final set =
          BlockSourceSet(primary: _sender, blockBytes: _block, now: () => now)
            ..add(_laptop)
            ..begin(0, _sender)
            ..begin(1, _sender);
      now = now.add(const Duration(milliseconds: 20));
      set.delivered(1, _sender);
      now = now.add(const Duration(seconds: 4));
      const paused = (direct: 'sender', maximum: 0);
      expect(set.takeHedges(paths: paused), isEmpty);
      expect(set.nextHedgeIn(paths: paused), isNull);
      expect(set.striper.isLate(_sender), isFalse);
      expect(set.takeHedges(), [(0, _laptop)]);
      expect(set.striper.isLate(_sender), isFalse);
      set.failed(0, _sender);
      expect(set.striper.isResting(_sender), isFalse);
      expect(set.delivered(0, _laptop), isTrue);
      expect(set.hasRequests, isFalse);
    },
  );

  test('linked reservations retire once with their exact source turn', () {
    final set = BlockSourceSet(primary: _sender, blockBytes: _block)
      ..add(_laptop);
    final released = <Object>[];
    Object bind(int index, BlockSource peer) {
      set.begin(index, peer, hedge: set.hasRequest(index));
      final turn = set.requestTurn(index, peer)!;
      expect(set.bindPeerRetirement(index, peer, turn, () => released.add(turn)), isTrue);
      expect(set.bindPeerRetirement(index, peer, turn, () => fail('duplicate')), isFalse);
      return turn;
    }

    final primary = bind(0, _sender);
    final backup = bind(0, _laptop);
    expect(set.cancelRequest(0, _sender, primary), isFalse);
    expect(released, [primary]);
    final retry = bind(0, _sender);
    expect(set.bindPeerRetirement(0, _sender, primary, () => fail('stale')), isFalse);
    expect(set.cancelRequest(0, _sender, primary), isFalse);
    set.delivered(0, _sender);
    expect(released, [primary, backup, retry]);
    final failed = bind(1, _laptop);
    set.failed(1, _laptop);
    final reconciled = bind(2, _sender);
    set.reconcile({});
    final unplugged = bind(3, _laptop);
    set.peerRouteChanged(_laptop.id);
    final expired = bind(4, _sender);
    set.timedOut();
    set.resetRoutes();
    expect(released, [primary, backup, retry, failed, reconciled, unplugged, expired]);
  });

  test('a cable replug retires only that peer and preserves live hedges', () {
    const relay = BlockSource.relayBlob('server');
    final sources = BlockSourceSet(primary: _sender, blockBytes: _block)
      ..add(relay)
      ..add(_laptop)
      ..begin(0, _sender)
      ..begin(1, _sender)
      ..begin(1, relay, hedge: true)
      ..begin(2, _laptop)
      ..begin(3, relay);
    final old = sources.requestTurn(0, _sender);
    final hedge = sources.claimProvider(1, relay)!;
    final read = sources.claimProvider(3, relay)!;
    final laptop = sources.requestTurn(2, _laptop);
    sources.striper.noteLate(_sender);
    sources.striper.noteLate(relay);
    expect(sources.peerRouteChanged(_sender.id), [0]);
    expect(sources.striper.isLate(_sender), isFalse);
    expect(sources.striper.isLate(relay), isTrue);
    expect(sources.hasRequest(1), isTrue);
    expect(sources.requestTurn(2, _laptop), same(laptop));
    expect(hedge.current, isTrue);
    expect(read.current, isTrue);
    sources.begin(0, _sender);
    expect(sources.cancelRequest(0, _sender, old), isFalse);
    expect(sources.delivered(1, relay), isTrue);
    expect(hedge.current, isFalse);
    expect(read.current, isTrue);
    expect(sources.peerRouteChanged(_laptop.id), [2]);
    expect(sources.hasRequest(0), isTrue);
    expect(sources.hasRequest(3), isTrue);
    expect(sources.peerRouteChanged('unknown'), isEmpty);
    sources.resetRoutes();
    expect(read.current, isFalse);
  });

  group('BlockSourceSet', () {
    for (final native in [true, false]) {
      test('selected local pieces fill only their own read slots $native', () {
        const copy = BlockSource.retained('local');
        final set =
            BlockSourceSet(
                primary: _sender,
                blockBytes: _block,
                windowPerSource: 4,
                useNativePlanner: native,
              )
              ..begin(0, _sender)
              ..add(copy)
              ..retainWithin(2, localCache: copy);
        final choose = set.planWindow();
        for (var index = 1; index <= 2; index++) {
          expect(choose(index), copy);
          set.begin(index, copy);
        }
        expect(choose(3), isNull);
        expect(set.inFlightOn(_sender), 1);
        set.remove(copy);
        expect(choose(3), _sender);
      });

      test(
        'path limit follows live peer leases and leaves direct sources alone $native',
        () {
          const spare = BlockSource.peer('spare');
          final set =
              BlockSourceSet(
                  primary: _sender,
                  blockBytes: _block,
                  windowPerSource: 1,
                  useNativePlanner: native,
                )
                ..add(_phone)
                ..add(_laptop)
                ..add(spare);
          const limit = (direct: 'sender', maximum: 2);
          final choose = set.planWindow(paths: limit);
          for (var index = 0; index < 3; index++) {
            final source = choose(index);
            expect(source, isNotNull);
            set.begin(index, source!);
          }
          expect(set.inFlightOn(_sender), 1);
          expect(choose(3), isNull);
          expect(set.choose(3, paths: (direct: null, maximum: 8)), isNotNull);
          set.reconcile({});
          final held = set.planWindow(paths: (direct: 'sender', maximum: 0));
          expect(held(4), _sender);
          final allHeld = set.planWindow(paths: (direct: null, maximum: 0));
          expect(allHeld(4), isNull);
          set.add(const BlockSource.relayBlob('server'));
          expect(allHeld(4), isNull);
          set.remove(spare);
          const store = BlockSource.relayBlob('server');
          set.add(store);
          expect(allHeld(4), store);
        },
      );

      test(
        'unfunded peers leave paid paths available for one window $native',
        () {
          final set =
              BlockSourceSet(
                  primary: _sender,
                  blockBytes: _block,
                  windowPerSource: 2,
                  useNativePlanner: native,
                )
                ..add(_phone)
                ..add(_laptop);
          final held = {_sender};
          final choose = set.planWindow(
            paths: (direct: null, maximum: 1),
            held: held,
          );
          final next = choose(0)!;
          expect(next, isNot(_sender));
          held.add(next);
          final paid = choose(0)!;
          expect(held.contains(paid), isFalse);
          set.begin(0, paid);
          expect(choose(1), paid);
          set.begin(1, paid);
          expect(choose(2), isNull);
          expect(set.inFlightOn(_sender), 0);
          expect(set.inFlightOn(next), 0);
          expect(set.choose(2), isNotNull);
          expect(set.hasRequest(0), isTrue);
          expect(set.hasRequest(1), isTrue);
        },
      );

      test(
        'held hedge does not claim a slot or duplicate the original $native',
        () {
          var now = DateTime.utc(2026);
          final set =
              BlockSourceSet(
                  primary: _sender,
                  blockBytes: _block,
                  now: () => now,
                  useNativePlanner: native,
                )
                ..add(_phone)
                ..begin(0, _sender);
          now = now.add(const Duration(seconds: 10));
          expect(set.takeHedges(paths: (direct: null, maximum: 1)), isEmpty);
          expect(set.takeHedges(admit: (_, _) => false), isEmpty);
          expect(set.inFlightOn(_phone), 0);
          expect(set.inFlightOn(_sender), 1);
          expect(set.takeHedges(paths: (direct: null, maximum: 2)), [
            (0, _phone),
          ]);
        },
      );
    }

    test('only admitted providers wake a file without peer routes', () {
      const store = BlockSource.relayBlob('server');
      const retained = BlockSource.retained('copy');
      final set = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..add(_phone);
      expect(set.hasProviderRoute, isFalse);
      set.updateRelayAvailability(store.id, allowed: true);
      expect(set.hasProviderRoute, isTrue);
      set.updateRelayAvailability(store.id, allowed: false);
      expect(set.hasProviderRoute, isFalse);
      set
        ..add(store)
        ..drop(store)
        ..updateRelayAvailability(store.id, allowed: true);
      expect(set.hasProviderRoute, isFalse);
      set.add(retained, preferred: true);
      expect(set.hasProviderRoute, isTrue);
      set.remove(retained);
      expect(set.hasProviderRoute, isFalse);
      final full = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        maxSources: 1,
      )..add(store);
      expect(full.hasProviderRoute, isFalse);
    });

    test('two sources at different speeds share the blocks by speed', () {
      final counts = _fetch(
        (now) =>
            BlockSourceSet(primary: _sender, blockBytes: _block, now: now)
              ..add(_laptop),
        blocks: 200,
        paths: {_sender: _Path(0.5), _laptop: _Path(0.05)},
      );
      final fast = counts[_laptop] ?? 0;
      final slow = counts[_sender] ?? 0;
      expect(fast + slow, 200);
      // 10:1 in speed: the fast one carries the bulk, the slow one still
      // helps.
      expect(fast, greaterThan(slow * 5));
      expect(slow, greaterThan(0));
    });

    test('with room on both, the next block goes to the faster source, '
        'less as it fills up', () {
      var now = DateTime.utc(2026);
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
      )..add(_laptop);
      // Measured: the sender takes 1 s a block, the laptop 0.1 s.
      for (var i = 0; i < 3; i++) {
        set.begin(i, _sender);
        now = now.add(const Duration(seconds: 1));
        set.delivered(i, _sender);
        set.begin(10 + i, _laptop);
        now = now.add(const Duration(milliseconds: 100));
        set.delivered(10 + i, _laptop);
      }
      expect(set.choose(20), _laptop);
      set.begin(20, _laptop);
      // Shared with what is on it: a laptop with many blocks asked is
      // worth less than an idle sender.
      for (var i = 21; i < 28; i++) {
        set.begin(i, _laptop);
      }
      expect(set.choose(30), _sender);
    });

    test('a source that drops out mid-file loses nothing', () {
      final received = <int>{};
      final counts = _fetch(
        (now) =>
            BlockSourceSet(primary: _sender, blockBytes: _block, now: now)
              ..add(_laptop),
        blocks: 60,
        paths: {_sender: _Path(0.1), _laptop: _Path(0.1)},
        received: received,
        onDelivered: (set, delivered) {
          if (delivered == 20) set.remove(_laptop);
        },
      );
      expect(received.length, 60);
      expect(counts.values.fold(0, (a, b) => a + b), 60);
      // What the laptop had asked for was asked of the sender.
      expect(counts[_sender], greaterThan(30));
    });

    test('a source that serves a bad block is dropped, the block asked '
        'elsewhere, and it does not come back', () {
      var now = DateTime.utc(2026);
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
      )..add(_laptop);
      set.begin(0, _laptop);
      set.begin(1, _sender);
      set.begin(2, _laptop);
      final again = set.corrupt(0, _laptop);
      expect(set.contains(_laptop), isFalse);
      expect(set.wasDropped(_laptop), isTrue);
      expect(again, unorderedEquals([0, 2]));
      // The blocks are asked of the sender now.
      expect(set.choose(0), _sender);
      // Told again (a "have" from the same device) it is refused.
      expect(set.add(_laptop), isFalse);
      expect(set.sources, [_sender]);
      // Dropping releases what was asked of it.
      expect(set.inFlightOn(_laptop), 0);
    });

    test('the sender is never dropped for a bad block, it rests', () {
      final set = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..add(_laptop)
        ..begin(0, _sender);
      expect(set.corrupt(0, _sender), isEmpty);
      expect(set.contains(_sender), isTrue);
      expect(set.wasDropped(_sender), isFalse);
      expect(set.striper.isResting(_sender), isTrue);
    });

    test('a source whose block was late gets no new blocks while another '
        'works', () {
      var now = DateTime.utc(2026);
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
      )..add(_laptop);
      set.begin(0, _sender);
      now = now.add(const Duration(seconds: 10));
      expect(set.takeHedges(), [(0, _laptop)]);
      expect(set.choose(1), _laptop);
      set.delivered(0, _sender);
      expect(set.striper.isLate(_sender), isFalse);
    });

    test('the hedge timer never asks to fire at once', () {
      var now = DateTime.utc(2026);
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
        windowPerSource: 16,
      )..add(_laptop);
      for (var i = 0; i < 6; i++) {
        set.begin(i, _sender);
      }
      now = now.add(const Duration(minutes: 10));
      set.takeHedges();
      expect(
        set.nextHedgeIn(),
        greaterThanOrEqualTo(const Duration(seconds: 1)),
      );
    });

    test('the only source is kept after a bad block (asked again as '
        'before)', () {
      final set = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..begin(3, _sender);
      expect(set.corrupt(3, _sender), isEmpty);
      expect(set.contains(_sender), isTrue);
      expect(set.wasDropped(_sender), isFalse);
      // It rests, so a source that is added now is preferred.
      set.add(_phone);
      expect(set.choose(3), _phone);
    });

    test('at most one window of blocks is asked of a source, and at '
        'most the allowed sources are taken', () {
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        windowPerSource: 3,
        maxSources: 2,
      );
      expect(set.add(_laptop), isTrue);
      expect(set.add(_phone), isFalse, reason: 'only two sources');
      for (var i = 0; i < 6; i++) {
        final source = set.choose(i);
        expect(source, isNotNull, reason: 'block $i');
        set.begin(i, source!);
      }
      expect(set.inFlightOn(_sender), 3);
      expect(set.inFlightOn(_laptop), 3);
      expect(set.choose(6), isNull);
      // A source is asked for a block once at a time.
      final set2 = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..begin(0, _sender);
      expect(set2.choose(0), isNull);
    });

    test('a source that failed rests: used again only when no other '
        'works, one block at a time', () {
      final set = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..add(_laptop);
      set.begin(0, _sender);
      set.failed(0, _sender);
      for (var i = 1; i < 5; i++) {
        final source = set.choose(i)!;
        expect(source, _laptop);
        set.begin(i, source);
      }
      // The laptop goes too: the resting sender is tried, with one block.
      set.remove(_laptop);
      set.begin(10, set.choose(10)!);
      expect(set.choose(11), isNull, reason: 'one probe at a time');
    });

    test('nothing arriving in time rests every asked source and forgets '
        'the asks', () {
      final set = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..add(_laptop);
      set.begin(0, _sender);
      set.begin(1, _laptop);
      set.timedOut();
      expect(set.hasRequests, isFalse);
      expect(set.striper.isResting(_sender), isTrue);
      expect(set.striper.isResting(_laptop), isTrue);
    });

    test('a block that is late is asked of a second source too, once, '
        'and the first to answer counts', () {
      var now = DateTime.utc(2026);
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
      )..add(_laptop);
      expect(set.nextHedgeIn(), isNull, reason: 'nothing asked');
      set.begin(0, _sender);
      final wait = set.nextHedgeIn()!;
      expect(wait, greaterThan(Duration.zero));
      expect(set.takeHedges(), isEmpty, reason: 'not late yet');
      now = now.add(wait);
      final hedges = set.takeHedges();
      expect(hedges, [(0, _laptop)]);
      expect(set.inFlightOn(_laptop), 1);
      // Asked twice already: not a third time, no more hedges for it.
      expect(set.takeHedges(), isEmpty);
      expect(set.nextHedgeIn(), isNull);
      // The laptop answers first; the sender's ask is cancelled without
      // blame.
      expect(set.delivered(0, _laptop), isTrue);
      expect(set.hasRequests, isFalse);
      expect(set.striper.isResting(_sender), isFalse);
      expect(set.deliveredBy(_laptop), 1);
    });

    test('one source cannot hedge, and hedging stays within its budget', () {
      var now = DateTime.utc(2026);
      final one = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
      )..begin(0, _sender);
      now = now.add(const Duration(minutes: 5));
      expect(one.takeHedges(), isEmpty);
      expect(one.nextHedgeIn(), isNull);

      // Both measured: a few blocks delivered, then many late at once.
      final two = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
        windowPerSource: 16,
      )..add(_laptop);
      for (var i = 0; i < 4; i++) {
        two.begin(i, _sender);
        two.begin(100 + i, _laptop);
        now = now.add(const Duration(milliseconds: 100));
        two.delivered(i, _sender);
        two.delivered(100 + i, _laptop);
      }
      for (var i = 10; i < 20; i++) {
        two.begin(i, _sender);
      }
      now = now.add(const Duration(minutes: 5));
      final hedges = two.takeHedges();
      expect(hedges.length, lessThanOrEqualTo(2), reason: 'two in flight');
      expect(hedges.length, lessThan(10));
    });

    test('blocks asked and then left out of the caller\'s set are '
        'forgotten without blame', () {
      final set = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..begin(0, _sender)
        ..begin(1, _sender);
      set.reconcile({1});
      expect(set.inFlightOn(_sender), 1);
      expect(set.striper.isResting(_sender), isFalse);
      set.reconcile({});
      expect(set.hasRequests, isFalse);
    });

    test('a block that arrives unasked still counts for its source', () {
      final set = BlockSourceSet(primary: _sender, blockBytes: _block);
      expect(set.delivered(5, _sender), isFalse);
      expect(set.deliveredBy(_sender), 1);
      // From a source that rested after a stall: it works after all.
      set.begin(6, _sender);
      set.timedOut();
      expect(set.striper.isResting(_sender), isTrue);
      expect(set.delivered(6, _sender), isFalse);
      expect(set.striper.isResting(_sender), isFalse);
    });

    test('dropped sources are remembered within a bound', () {
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        maxSources: 100000,
      );
      for (var i = 0; i < 500; i++) {
        final source = BlockSource.peer('d$i');
        set.add(source);
        set.drop(source);
      }
      expect(set.sources, [_sender]);
      // (Bounded: a hostile stream of devices does not grow it.)
      var refused = 0;
      for (var i = 0; i < 500; i++) {
        if (set.wasDropped(BlockSource.peer('d$i'))) refused++;
      }
      expect(refused, lessThanOrEqualTo(64));
    });
  });

  group('OwnDeviceFileIndex', () {
    test('is bounded in files and in devices per file', () {
      final index = OwnDeviceFileIndex(maxFiles: 3, maxDevicesPerFile: 2);
      expect(index.note('a', 'd1'), isTrue);
      expect(index.note('a', 'd1'), isFalse, reason: 'known');
      expect(index.note('a', 'd2'), isTrue);
      expect(index.note('a', 'd3'), isFalse, reason: 'two at most');
      expect(index.devicesWith('a'), {'d1', 'd2'});
      for (final id in ['b', 'c', 'd']) {
        index.note(id, 'd1');
      }
      expect(index.fileCount, 3);
      expect(index.devicesWith('a'), isEmpty, reason: 'the oldest went');
      index.forgetDevice('d1');
      expect(index.devicesWith('b'), isEmpty);
      index.note('b', 'd9');
      index.forgetFile('b');
      expect(index.devicesWith('b'), isEmpty);
    });
  });
}

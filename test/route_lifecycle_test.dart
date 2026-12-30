import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conest/src/transfer/block_schedule.dart';
import 'package:conest/src/transfer/block_sources.dart';
import 'package:conest/src/transfer/route_lifecycle.dart';
import 'package:conest/src/transfer/route_striper.dart';
import 'package:conest/src/transport.dart'
    show AttachmentRange, TransportSendCancelled;
import 'package:flutter_test/flutter_test.dart';

const _block = 128 * 1024;
const _sender = BlockSource.peer('sender');
const _other = BlockSource.peer('other');

class _Timer implements Timer {
  _Timer(this.at, this.callback);
  final int at;
  final void Function() callback;
  @override
  bool isActive = true;
  @override
  int tick = 0;
  @override
  void cancel() => isActive = false;
  void fire() {
    if (!isActive) return;
    isActive = false;
    tick++;
    callback();
  }
}

class _Clock {
  int us = 0;
  final timers = <_Timer>[];
  Iterable<_Timer> get pending => timers.where((timer) => timer.isActive);
  _Timer create(Duration duration, void Function() callback) {
    final timer = _Timer(us + duration.inMicroseconds, callback);
    timers.add(timer);
    return timer;
  }

  void advance(Duration elapsed) {
    us += elapsed.inMicroseconds;
    for (final timer in pending.toList()) {
      if (timer.at <= us) timer.fire();
    }
  }

  Future<bool> send(
    RouteStriper<String> routes,
    Future<bool> Function(String) send, {
    bool Function()? allowed,
    bool Function()? current,
  }) => runZoned(
    () => routes.sendBlock(
      const ['lan', 'iroh'],
      bytes: _block,
      send: send,
      stillActive: current ?? () => true,
      hedgesAllowed: allowed ?? () => true,
      isCancellation: (error) => error is FormatException,
    ),
    zoneSpecification: ZoneSpecification(
      createTimer: (_, _, _, delay, body) => create(delay, body),
    ),
  );
}

void main() {
  test('M38 one relay probe preserves fallback after late or failed LAN', () {
    var now = DateTime.utc(2026);
    final routes = RouteStriper<String>(now: () => now);
    ({bool allow, bool probe}) plan({bool usable = true, bool used = false}) =>
        routes.relayPlan('lan', lanUsable: usable, probeUsed: used);
    const direct = (allow: false, probe: false);
    const probe = (allow: true, probe: true);
    const fallback = (allow: true, probe: false);
    expect(plan(usable: false), fallback);
    expect(plan(), probe);
    expect(plan(used: true), direct);
    routes.succeeded(routes.begin('lan', _block));
    expect(plan(), direct);
    now = now.add(const Duration(minutes: 3));
    expect(plan(), direct);
    now = now.add(const Duration(microseconds: 1));
    expect(plan(), probe);
    routes.succeeded(routes.begin('lan', _block));
    routes.noteLate('lan');
    expect(plan(used: true), fallback);
    routes.succeeded(routes.begin('lan', _block));
    expect(plan(), direct);
    routes.failed(routes.begin('lan', _block));
    expect(plan(used: true), fallback);
    now = now.add(const Duration(seconds: 5));
    expect(plan(), direct);
    now = now.subtract(const Duration(minutes: 1));
    routes.resetRoutes();
    routes.succeeded(routes.begin('lan', _block));
    now = now.subtract(const Duration(microseconds: 1));
    expect(plan(), probe);
    expect(plan(used: true), direct);
  });

  test(
    'M38 an expired range cannot retry after the same block is reissued',
    () {
      final block = Uint8List(64);
      var authorized = true;
      var mayRetry = true;
      var charged = 0;
      final source = AttachmentRange(
        attachmentId: 'attachment',
        offset: 131072,
        bytes: block,
        sha256Base64: 'digest',
        beforeHandoff: () => charged++,
        mayRetry: () => mayRetry,
      );
      final old = RangeHandoff(source, () => authorized);
      expect(identical(old.range.bytes, block), isTrue);
      expect(old.range.attachmentId, source.attachmentId);
      expect(old.range.offset, source.offset);
      expect(old.range.sha256Base64, source.sha256Base64);
      old.range.beforeHandoff!();
      old.retire();
      final fresh = RangeHandoff(source, () => authorized);
      expect(old.range.mayRetry!(), isFalse);
      expect(old.range.beforeHandoff!, throwsA(isA<TransportSendCancelled>()));
      expect(fresh.range.mayRetry!(), isTrue);
      authorized = false;
      expect(fresh.range.mayRetry!(), isFalse);
      expect(
        fresh.range.beforeHandoff!,
        throwsA(isA<TransportSendCancelled>()),
      );
      expect(charged, 1);
      authorized = true;
      mayRetry = false;
      expect(fresh.range.mayRetry!(), isFalse);
      fresh.retire();
    },
  );

  test(
    'M38 a synchronous retirement during permission lookup reaches no handoff',
    () {
      late RangeHandoff attempt;
      attempt = RangeHandoff(
        AttachmentRange(
          attachmentId: 'id',
          offset: 0,
          bytes: Uint8List(1),
          sha256Base64: 'hash',
          beforeHandoff: () => fail('retired handoff reached quota'),
        ),
        () {
          attempt.retire();
          return true;
        },
      );
      expect(
        attempt.range.beforeHandoff!,
        throwsA(isA<TransportSendCancelled>()),
      );
      expect(attempt.range.mayRetry!(), isFalse);
    },
  );

  test('M42 a route timing window accepts only live elapsed samples', () {
    final required = Platform.environment['CONEST_ROUTE_SAMPLE_NATIVE'];
    if (required != null) {
      expect(RouteLifecycle.hasNativeSamples, required == '1');
    }
    final samples = RouteSamples();
    addTearDown(samples.close);
    samples.record(0);
    samples.record(-1);
    expect(samples.delay, const Duration(seconds: 3));
    samples.record(1500001);
    expect(samples.delay.inMicroseconds, 3000002);
    samples.record(0x7fffffffffffffff);
    expect(samples.delay.inMicroseconds, 0x7fffffffffffffff);
    samples.close();
    for (var index = 0; index < 64; index++) {
      samples.record(1);
    }
    expect(samples.delay.inMicroseconds, 0x7fffffffffffffff);
  });

  test('M42 native and compatible timers match deployed retry steps', () {
    final required = Platform.environment['CONEST_ROUTE_LIFECYCLE_NATIVE'];
    if (required != null) expect(RouteLifecycle.isNative, required == '1');
    final random = Random(42);
    const offers = [1, 2, 5, 10, 30, 60, 300];
    const windows = [30, 30, 60, 120, 300];
    for (final n in [...List.generate(10, (i) => i), 1 << 20, 1 << 40]) {
      expect(RouteLifecycle.reconnect(n), Duration(seconds: offers[min(n, 6)]));
      expect(
        RouteLifecycle.routeCooldown(n),
        Duration(seconds: min(300, 5 << min(n, 6))),
      );
      for (final block in [1, _block, 1 << 20, 4 << 20]) {
        for (final slots in [1, 4, 8]) {
          for (final rate in <double?>[
            null,
            -1,
            0,
            1,
            200 * 1024,
            50 * 1024 * 1024,
            for (var i = 0; i < 10; i++) random.nextDouble() * 500000,
          ]) {
            final speed = rate != null && rate > 0 ? rate : 128 * 1024.0;
            final wanted = (block * slots * 2 / speed * 1000).round();
            final floor = windows[min(n, 4)] * 1000;
            expect(
              RouteLifecycle.window(
                attempt: n,
                blockBytes: block,
                window: slots,
                bytesPerSecond: rate,
              ),
              Duration(milliseconds: wanted.clamp(floor, 600000)),
            );
          }
        }
      }
    }
    for (final invalid in [double.nan, double.infinity]) {
      expect(
        RouteLifecycle.window(
          attempt: 0,
          blockBytes: 1 << 20,
          window: 4,
          bytesPerSecond: invalid,
        ),
        const Duration(seconds: 64),
      );
    }
    expect(
      RouteLifecycle.window(
        attempt: 0,
        blockBytes: 1 << 20,
        window: 4,
        bytesPerSecond: double.minPositive,
      ),
      const Duration(minutes: 10),
    );
  });

  test('M42 a failed window shares one refill and one live hedge timer', () {
    final clock = _Clock();
    final wakes = BlockWakeups(elapsedUs: () => clock.us, timer: clock.create);
    final events = <String>[];
    for (var i = 0; i < 32; i++) {
      wakes.requestRefill(() => events.add('refill'));
    }
    expect(clock.timers, hasLength(1));
    final obsolete = clock.pending.single;
    for (var i = 0; i < 32; i++) {
      wakes.scheduleHedge(
        const Duration(seconds: 3),
        () => events.add('hedge'),
      );
    }
    expect(obsolete.isActive, isFalse);
    expect(clock.timers, hasLength(2));
    obsolete.callback();
    expect(events, isEmpty);
    clock.advance(const Duration(seconds: 3));
    expect(events, ['hedge']);
    expect(clock.pending.single.at, 5000000);
    clock.advance(const Duration(seconds: 2));
    expect(events, ['hedge', 'refill']);
    expect(clock.pending, isEmpty);
  });

  test('M42 an available alternate advances the shared refill only once', () {
    final clock = _Clock();
    final wakes = BlockWakeups(elapsedUs: () => clock.us, timer: clock.create);
    final events = <String>[];
    wakes.requestRefill(
      () => events.add('sleeping'),
      wait: const Duration(seconds: 10),
    );
    final stale = clock.pending.single;
    wakes.scheduleHedge(const Duration(seconds: 15), () => events.add('hedge'));
    for (var i = 0; i < 32; i++) {
      wakes.requestRefill(() => events.add('ready'), wait: Duration.zero);
    }
    wakes.requestRefill(() => events.add('later'));
    expect(clock.timers, hasLength(2));
    stale.callback();
    clock.advance(Duration.zero);
    expect(events, ['ready']);
    expect(clock.pending.single.at, 15000000);
    clock.advance(const Duration(seconds: 15));
    expect(events, ['ready', 'hedge']);
  });

  test('M42 power changes cancel only the hedge and closure retires both', () {
    final clock = _Clock();
    final wakes = BlockWakeups(elapsedUs: () => clock.us, timer: clock.create);
    final events = <String>[];
    wakes.requestRefill(() => events.add('refill'));
    wakes.scheduleHedge(const Duration(seconds: 3), () => events.add('hedge'));
    wakes.scheduleHedge(null, () => events.add('unused'));
    clock.advance(const Duration(seconds: 5));
    expect(events, ['refill']);
    wakes.requestRefill(() {
      events.add('closing');
      wakes.clear();
    });
    wakes.scheduleHedge(const Duration(seconds: 5), () => events.add('stale'));
    expect(clock.pending, hasLength(1));
    clock.advance(const Duration(seconds: 5));
    expect(events, ['refill', 'closing']);
    wakes.requestRefill(() => events.add('stale'));
    final old = clock.pending.single;
    wakes.clear();
    wakes.requestRefill(() => events.add('new'));
    old.callback();
    clock.advance(const Duration(seconds: 5));
    expect(events, ['refill', 'closing', 'new']);
    expect(clock.pending, isEmpty);
  });

  test('M42 busy arrivals never slide an overdue hedge deadline forward', () {
    final clock = _Clock();
    final wakes = BlockWakeups(elapsedUs: () => clock.us, timer: clock.create);
    var sent = 0;
    for (var i = 0; i < 10; i++) {
      wakes.scheduleHedge(const Duration(seconds: 1), () => sent++);
      clock.advance(const Duration(milliseconds: 100));
    }
    expect(sent, 1);
    expect(clock.timers, hasLength(1));
    expect(clock.pending, isEmpty);
  });

  test(
    'M42 saturated hedges wait for an event instead of one-second polls',
    () {
      var now = DateTime.utc(2026);
      final set = BlockSourceSet(
        primary: _sender,
        blockBytes: _block,
        now: () => now,
      )..add(_other);
      for (var i = 0; i < 8; i++) {
        set.begin(i, _sender);
      }
      expect(set.nextHedgeIn(allowed: false), isNull);
      now = now.add(const Duration(seconds: 3));
      expect(set.takeHedges(allowed: false), isEmpty);
      expect(set.striper.isLate(_sender), isFalse);
      expect(set.takeHedges(), [(0, _other), (1, _other)]);
      expect(set.nextHedgeIn(), const Duration(minutes: 2));
      for (var i = 0; i < 90; i++) {
        now = now.add(const Duration(seconds: 1));
        expect(set.nextHedgeIn(), Duration(seconds: 119 - i));
      }
      set.delivered(0, _other);
      expect(set.nextHedgeIn(), const Duration(seconds: 1));
      expect(set.takeHedges(), [(2, _other)]);
    },
  );

  test('M42 cooldown expiry releases eligible backups at its boundary', () {
    var now = DateTime.utc(2026);
    final set =
        BlockSourceSet(primary: _sender, blockBytes: _block, now: () => now)
          ..add(_other)
          ..begin(1, _sender)
          ..begin(2, _other)
          ..begin(3, _other)
          ..failed(3, _other);
    now = now.add(const Duration(seconds: 3));
    expect(set.takeHedges(), [(2, _sender)]);
    expect(set.nextHedgeIn(), const Duration(seconds: 2));
    now = now.add(const Duration(seconds: 2));
    expect(set.takeHedges(), [(1, _other)]);
    expect(set.nextHedgeIn(), isNull);
  });

  test(
    'M42 interface replacement retires sources without lifting bans',
    () async {
      const relay = BlockSource.relayBlob('cache');
      final set = BlockSourceSet(primary: _sender, blockBytes: _block)
        ..add(_other)
        ..drop(_other)
        ..add(relay)
        ..begin(7, _sender)
        ..begin(7, relay, hedge: true);
      final old = set.requestTurn(7, _sender);
      final provider = set.claimProvider(7, relay)!;
      final read = Completer<int>();
      final result = provider.wait(read.future);
      set.striper.noteLate(_sender);
      set.resetRoutes();
      expect(provider.current, isFalse);
      expect(await result, isNull);
      expect(set.striper.isLate(_sender), isFalse);
      expect(set.hasRequests, isFalse);
      expect(set.add(_other), isFalse);
      expect(set.contains(relay), isTrue);
      set.begin(7, _sender);
      expect(identical(old, set.requestTurn(7, _sender)), isFalse);
      read.complete(5);
      await read.future;
      expect(set.inFlightOn(_sender), 1);
    },
  );

  test('M42 delayed failures never renew an old cooldown or new route', () {
    var now = DateTime.utc(2026);
    final routes = RouteStriper<String>(now: () => now);
    final pending = List.generate(4, (_) => routes.begin('lan', _block));
    routes.failed(pending[0]);
    now = now.add(const Duration(seconds: 4));
    routes.failed(pending[1]);
    expect(routes.nextChangeIn('lan', now), const Duration(seconds: 1));
    now = now.add(const Duration(seconds: 1));
    routes.failed(pending[2]);
    expect(routes.isResting('lan'), isFalse);
    routes.failed(routes.begin('lan', _block));
    expect(routes.nextChangeIn('lan', now), const Duration(seconds: 10));
    routes.resetRoutes();
    final current = routes.begin('lan', _block);
    routes.succeeded(pending[3]);
    expect(routes.inFlightOn('lan'), 1);
    expect(routes.deliveredWithin('lan', const Duration(minutes: 3)), isFalse);
    routes.succeeded(current);
    expect(routes.deliveredWithin('lan', const Duration(minutes: 3)), isTrue);
    now = now.subtract(const Duration(seconds: 1));
    expect(routes.deliveredWithin('lan', const Duration(minutes: 3)), isFalse);
  });

  test('M42 receive and send windows follow their own measured path', () async {
    final clock = _Clock();
    DateTime now() =>
        DateTime.fromMicrosecondsSinceEpoch(clock.us, isUtc: true);
    final set = BlockSourceSet(primary: _sender, blockBytes: _block, now: now)
      ..add(_other)
      ..begin(0, _sender);
    final routes = RouteStriper<String>(now: now);
    final sent = routes.begin('lan', _block);
    clock.advance(const Duration(seconds: 2));
    routes.succeeded(sent);
    clock.advance(const Duration(seconds: 3));
    set.delivered(0, _sender);
    set.begin(1, _sender);
    expect(set.nextHedgeIn(), const Duration(seconds: 10));

    final primary = Completer<bool>();
    final outgoing = clock.send(routes, (route) {
      return route == 'lan' ? primary.future : Future.value(true);
    });
    expect(clock.pending.single.at, clock.us + 4000000);
    clock.advance(const Duration(seconds: 4));
    expect(await outgoing, isTrue);
    primary.complete(false);
    expect(set.nextHedgeIn(), const Duration(seconds: 6));
    expect(set.takeHedges(), isEmpty);
    clock.advance(const Duration(seconds: 6));
    expect(set.takeHedges(), [(1, _other)]);
    routes.resetRoutes();
    set.resetRoutes();
  });

  test(
    'M42 completed sends leave no timers or stale speculative copies',
    () async {
      final clock = _Clock();
      final routes = RouteStriper<String>();
      var sent = 0;
      for (var i = 0; i < 128; i++) {
        expect(
          await clock.send(routes, (_) async {
            sent++;
            return true;
          }),
          isTrue,
        );
      }
      expect(clock.timers, hasLength(128));
      expect(clock.pending, isEmpty);
      for (final timer in clock.timers) {
        timer.callback();
      }
      expect(sent, 128);
    },
  );

  for (final outcome in ['success', 'failure', 'save power', 'deadline']) {
    test('M42 outbound cooling backup rechecks once on $outcome', () async {
      final native = Platform.environment['CONEST_BLOCK_BACKUP_NATIVE'];
      if (native != null) expect(BlockSchedule.hasNativeBackup, native == '1');
      final clock = _Clock();
      final routes = RouteStriper<String>(
        now: () => DateTime.fromMicrosecondsSinceEpoch(clock.us, isUtc: true),
      );
      routes.failed(routes.begin('iroh', _block));
      routes.failed(routes.begin('iroh', _block));
      expect(routes.probeFailed('iroh'), isTrue);
      var power = true;
      final primary = Completer<bool>();
      final sent = <String>[];
      final outcomeFuture = clock.send(routes, (route) {
        sent.add(route);
        return route == 'lan' ? primary.future : Future.value(true);
      }, allowed: () => power);
      clock.advance(const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);
      expect(sent, ['lan']);
      expect(clock.pending.single.at, 5000000);
      if (outcome == 'failure' || outcome == 'success') {
        primary.complete(outcome == 'success');
      } else {
        power = outcome != 'save power';
        clock.advance(const Duration(seconds: 2));
        await Future<void>.delayed(Duration.zero);
        if (!power) primary.complete(true);
      }
      expect(await outcomeFuture, isTrue);
      if (!primary.isCompleted) primary.complete(true);
      expect(sent, [
        'lan',
        if (outcome == 'failure' || outcome == 'deadline') 'iroh',
      ]);
      expect(clock.pending, isEmpty);
      expect(clock.timers, hasLength(2));
    });
  }

  test('M42 an old primary cannot start a backup on a new interface', () async {
    final clock = _Clock();
    final routes = RouteStriper<String>();
    final primary = Completer<bool>();
    final sent = <String>[];
    final result = clock.send(routes, (route) {
      sent.add(route);
      return primary.future;
    });
    final stale = clock.pending.single;
    routes.resetRoutes();
    expect(clock.pending, isEmpty);
    final fresh = routes.begin('lan', _block);
    stale.callback();
    primary.complete(false);
    expect(await result, isFalse);
    expect(sent, ['lan']);
    expect(routes.inFlightOn('lan'), 1);
    expect(routes.isResting('lan'), isFalse);
    expect(routes.isLate('lan'), isFalse);
    routes.cancelled(fresh);
  });

  test(
    'M38 the old network releases requests before a stalled transport drains',
    () async {
      for (final hedge in [false, true]) {
        final clock = _Clock();
        final routes = RouteStriper<String>();
        final primary = Completer<bool>();
        final backup = Completer<bool>();
        final sent = <String>[];
        final outcome = clock.send(routes, (route) {
          sent.add(route);
          return route == 'lan' ? primary.future : backup.future;
        });
        if (hedge) {
          clock.advance(const Duration(seconds: 3));
          await Future<void>.value();
        }
        expect(sent, ['lan', if (hedge) 'iroh']);
        bool? result;
        unawaited(
          outcome.then((value) {
            result = value;
          }),
        );
        routes.resetRoutes(retirePending: true);
        routes.resetRoutes(retirePending: true);
        await Future<void>.delayed(Duration.zero);
        expect(result, isFalse);
        expect(clock.pending, isEmpty);
        final next = routes.begin('lan', _block);
        primary.complete(true);
        if (hedge) backup.completeError(const FormatException('stale'));
        await Future<void>.delayed(Duration.zero);
        expect(sent, ['lan', if (hedge) 'iroh']);
        expect(routes.unmeasured('lan'), isTrue);
        expect(routes.inFlightOn('lan'), 1);
        expect(routes.isResting('iroh'), isFalse);
        routes.cancelled(next);
      }
    },
  );

  test('M38 synchronous retirement releases a single-route request', () async {
    final routes = RouteStriper<String>();
    final pending = Completer<bool>();
    final request = routes.sendBlock(
      const ['lan'],
      bytes: _block,
      send: (_) {
        routes.resetRoutes(retirePending: true);
        return pending.future;
      },
      stillActive: () => true,
      hedgesAllowed: () => true,
      isCancellation: (_) => false,
    );
    expect(await request, isFalse);
    pending.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(routes.unmeasured('lan'), isTrue);
  });

  test(
    'M38 evicting route measurements retains the real handoff result',
    () async {
      final clock = _Clock();
      final routes = RouteStriper<String>();
      final transport = Completer<bool>();
      final outcome = clock.send(routes, (_) => transport.future);
      routes.resetRoutes();
      transport.complete(true);
      expect(await outcome, isTrue);
      expect(routes.unmeasured('lan'), isTrue);
      expect(clock.pending, isEmpty);
    },
  );

  test(
    'M42 a power change inhibits hedges but retains ordinary fallback',
    () async {
      final clock = _Clock();
      final routes = RouteStriper<String>();
      final primary = Completer<bool>();
      final sent = <String>[];
      var allow = true;
      final result = clock.send(routes, (route) {
        sent.add(route);
        return route == 'lan' ? primary.future : Future.value(true);
      }, allowed: () => allow);
      allow = false;
      clock.advance(const Duration(seconds: 3));
      await Future<void>.value();
      expect(routes.isLate('lan'), isTrue);
      expect(sent, ['lan']);
      primary.complete(false);
      expect(await result, isTrue);
      expect(sent, ['lan', 'iroh']);
      expect(clock.pending, isEmpty);
    },
  );

  test(
    'M42 the first hedge winner resolves while its primary drains',
    () async {
      final clock = _Clock();
      final routes = RouteStriper<String>();
      final primary = Completer<bool>();
      final result = clock.send(
        routes,
        (route) => route == 'lan' ? primary.future : Future.value(true),
      );
      clock.advance(const Duration(seconds: 3));
      expect(await result, isTrue);
      expect(routes.inFlightOn('lan'), 1);
      expect(routes.inFlightOn('iroh'), 0);
      routes.resetRoutes();
      primary.complete(false);
      await primary.future;
      expect(routes.isResting('lan'), isFalse);
      expect(clock.pending, isEmpty);
    },
  );

  test('M42 synchronous cancellation frees the slot without blame', () async {
    final clock = _Clock();
    final routes = RouteStriper<String>();
    var active = true;
    final result = clock.send(routes, (route) {
      active = false;
      throw const FormatException('cancel');
    }, current: () => active);
    expect(await result, isFalse);
    expect(routes.inFlightOn('lan'), 0);
    expect(routes.isResting('lan'), isFalse);
    expect(clock.pending, isEmpty);
  });
}

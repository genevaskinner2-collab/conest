import 'dart:async';
import 'dart:io';

import 'package:conest/src/models.dart';

import 'package:conest/src/net/relay_poll_slot.dart';
import 'package:flutter_test/flutter_test.dart';

class _Deadline implements Timer {
  _Deadline(this.delay, this.callback);
  final Duration delay;
  final void Function() callback;
  @override
  bool isActive = true;
  @override
  int tick = 0;
  @override
  void cancel() => isActive = false;
  void fire() {
    // Deliver even a cancelled callback to simulate a stale event.
    isActive = false;
    tick++;
    callback();
  }
}

void main() {
  test('watchers wait for distinct hosts, coalescing transport backoffs', () {
    final now = DateTime.utc(2026, 12);
    final required = Platform.environment['CONEST_RELAY_WATCH_NATIVE'];
    if (required != null) expect(nativeRelayWatchAvailable, required == '1');
    Duration? retryIn(
      int slot,
      DateTime now,
      List<(String, DateTime?)> routes,
    ) {
      final plan = RelayWatchPlan([
        for (var i = 0; i < routes.length; i++)
          PeerEndpoint(
            kind: PeerRouteKind.relay,
            host: routes[i].$1,
            port: i + 1,
          ),
      ]);
      final choice = plan.select(
        slot,
        now,
        (route) => routes[route.port - 1].$2,
      );
      return choice.retry;
    }

    DateTime at(int seconds) => now.add(Duration(seconds: seconds));
    final routes = [('a', at(20)), ('b', at(6)), ('b', at(4)), ('c', at(50))];
    expect(retryIn(0, now, []), isNull);
    expect(retryIn(1, now, [('a', null), ('a', at(2))]), isNull);
    expect(retryIn(0, now, routes), const Duration(seconds: 4));
    expect(retryIn(1, now, routes), const Duration(seconds: 20));
    expect(
      retryIn(1, now, [...routes, ('a', null)]),
      const Duration(seconds: 4),
    );
    expect(retryIn(0, at(5), routes), Duration.zero);
    expect(retryIn(1, at(20), routes), Duration.zero);
    expect(
      retryIn(1, now, [('a', at(40)), ('b', at(40))]),
      const Duration(seconds: 40),
    );
  });

  test('watcher selects one ready transport per host without moving ties', () {
    final now = DateTime.utc(2026, 12);
    final plan = RelayWatchPlan([
      for (var i = 1; i <= 4; i++)
        PeerEndpoint(
          kind: PeerRouteKind.relay,
          host: i < 3 ? 'a' : 'b',
          port: i,
        ),
    ]);
    DateTime? until(PeerEndpoint route) =>
        route.port == 1 ? now.add(const Duration(seconds: 2)) : null;
    expect(plan.select(0, now, until).route?.port, 2);
    expect(plan.select(1, now, until).route?.port, 3);
    expect(
      plan.select(0, now.add(const Duration(seconds: 2)), until).route?.port,
      1,
    );
    expect(plan.select(1, now, (_) => null).route?.port, 3);
  });

  test(
    'parked watchers and retired fetches do not count as receiving',
    () async {
      final slot = RelayPollSlot(0);
      expect(slot.receiving, isFalse);
      slot.fetching('tcp');
      expect(slot.receiving, isTrue);
      slot.reconsider(() => 'udp');
      expect(slot.receiving, isFalse);
      slot.fetched();
      final pending = slot.park();
      expect(slot.receiving, isFalse);
      slot.available();
      await pending;
      slot.fetching('udp');
      slot.stop();
      expect(slot.receiving, isFalse);
    },
  );

  test(
    'a parked second slot owns no timers while routes or power are missing',
    () async {
      final slot = RelayPollSlot(1);
      final timers = <_Deadline>[];
      Future<void> wait(Future<void> Function() body) => runZoned(
        body,
        zoneSpecification: ZoneSpecification(
          createTimer: (_, _, _, delay, callback) {
            final timer = _Deadline(delay, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
      var resumed = 0;
      final parked = wait(() => slot.park()).then((_) => resumed++);
      expect(timers, isEmpty);
      for (var i = 0; i < 100; i++) {
        slot.reconsider(() => 'available');
      }
      await parked;
      expect(resumed, 1);
      expect(timers, isEmpty);
      final cooling = wait(() => slot.park(const Duration(minutes: 10)));
      expect(timers.single.delay, const Duration(minutes: 10));
      slot.reconsider(() => 'recovered');
      await cooling;
      expect(timers.single.isActive, isFalse);
      final mandatory = wait(() => slot.backoff(const Duration(seconds: 2)));
      timers.first.fire();
      slot.reconsider(() => 'changed');
      expect(timers.last.isActive, isTrue);
      timers.last.fire();
      await mandatory;
      final stopped = wait(() => slot.backoff(const Duration(seconds: 30)));
      slot.stop();
      await stopped;
      expect(timers.last.isActive, isFalse);
      expect(slot.active, isFalse);
      await wait(() => slot.park(const Duration(hours: 1)));
      expect(timers, hasLength(3));
    },
  );

  for (final stop in [false, true]) {
    test(
      'retiring a relay during listen releases its quiet stream (stop=$stop)',
      () async {
        final slot = RelayPollSlot(0);
        var cancelled = 0;
        final source = StreamController<int>(
          onListen: () {
            expect(slot.watching('host'), isTrue);
            if (stop) {
              slot.stop();
            } else {
              slot.reconsider(() => 'replacement');
            }
          },
          onCancel: () {
            cancelled++;
          },
        );
        final values = slot.watch('host', 'old', source.stream).toList();
        await Future<void>.delayed(Duration.zero);
        expect(source.hasListener, isFalse);
        expect(cancelled, 1);
        expect(await values.timeout(const Duration(seconds: 1)), isEmpty);
        expect(slot.watching('host'), isFalse);
        expect(slot.receiving, isFalse);
        expect(slot.active, !stop);
        if (!stop) {
          expect(
            await slot.watch('next', 'replacement', Stream.value(7)).single,
            7,
          );
          slot.stop();
        }
        await source.close();
      },
    );
  }

  test(
    'shutdown cancels a quiet subscription without another heartbeat',
    () async {
      final slot = RelayPollSlot(0);
      final listening = Completer<void>();
      var stopped = 0;
      final pending = StreamController<int>(
        onListen: listening.complete,
        onCancel: () {
          stopped++;
        },
      );
      final values = slot.watch('host', 'route', pending.stream).toList();
      await listening.future;
      expect(slot.watching('host'), isTrue);
      slot.reconsider(() => 'route');
      expect(stopped, 0);
      slot.stop();
      slot.stop();
      expect(await values, isEmpty);
      expect(stopped, 1);
      expect(slot.watching('host'), isFalse);
      await pending.close();
    },
  );

  test(
    'a policy switch interrupts a live stream without retiring its slot',
    () async {
      final slot = RelayPollSlot(1);
      final entered = Completer<void>();
      final release = Completer<void>();
      final source = StreamController<int>();
      final delivered = <int>[];
      final drain = slot.watch('a', 'r1', source.stream).forEach((value) {
        delivered.add(value);
        entered.complete();
        slot.reconsider(() => null);
      });
      source
        ..add(1)
        ..add(2);
      await entered.future;
      await drain;
      expect(delivered, [1]);
      expect(slot.active, isTrue);
      expect(slot.watching('a'), isFalse);
      expect(source.hasListener, isFalse);
      await source.close();
      final second = slot
          .watch('b', 'r2', Stream.fromFuture(release.future))
          .length;
      release.complete();
      expect(await second, 1);
      expect(slot.watching('b'), isFalse);
      slot.stop();
    },
  );

  test(
    'a slow consumer sees one batch before it can request another',
    () async {
      final slot = RelayPollSlot(0);
      final entered = Completer<void>();
      final release = Completer<void>();
      final source = StreamController<int>();
      final delivered = <int>[];
      Future<void> consume() async {
        await for (final value in slot.watch('a', 'r1', source.stream)) {
          delivered.add(value);
          if (!entered.isCompleted) {
            entered.complete();
            await release.future;
          }
        }
      }

      final drain = consume();
      source
        ..add(1)
        ..add(2);
      await entered.future;
      expect(delivered, [1]);
      expect(source.isPaused, isTrue);
      release.complete();
      await source.close();
      await drain;
      expect(delivered, [1, 2]);
      expect(slot.watching('a'), isFalse);
      slot.stop();
    },
  );
}

import 'dart:async';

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
    final first = RelayPollSlot(0);
    final second = RelayPollSlot(1);
    DateTime at(int seconds) => now.add(Duration(seconds: seconds));
    final routes = [('a', at(20)), ('b', at(6)), ('b', at(4)), ('c', at(50))];
    expect(first.retryIn(now, []), isNull);
    expect(second.retryIn(now, [('a', null), ('a', at(2))]), isNull);
    expect(first.retryIn(now, routes), const Duration(seconds: 4));
    expect(second.retryIn(now, routes), const Duration(seconds: 20));
    expect(
      second.retryIn(now, [...routes, ('a', null)]),
      const Duration(seconds: 4),
    );
    expect(first.retryIn(at(5), routes), Duration.zero);
    expect(second.retryIn(at(20), routes), Duration.zero);
    expect(
      second.retryIn(now, [('a', at(40)), ('b', at(40))]),
      const Duration(seconds: 40),
    );
  });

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

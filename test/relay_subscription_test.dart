import 'dart:async';

import 'package:conest/src/net/relay_poll_slot.dart';
import 'package:conest/src/net/relay_subscription.dart';
import 'package:flutter_test/flutter_test.dart';

class _Heartbeat implements Timer {
  _Heartbeat(this.fire);
  final void Function(Timer) fire;
  @override
  bool isActive = true;
  @override
  int tick = 0;
  @override
  void cancel() => isActive = false;
}

Future<void> _recordHeartbeats(Future<void> Function(List<_Heartbeat>) run) {
  final timers = <_Heartbeat>[];
  return runZoned(
    () => run(timers),
    zoneSpecification: ZoneSpecification(
      createPeriodicTimer: (_, _, _, delay, callback) {
        expect(delay, const Duration(seconds: 30));
        final timer = _Heartbeat(callback);
        timers.add(timer);
        return timer;
      },
    ),
  );
}

void main() {
  for (final duringPause in [false, true]) {
    test(
      'retirement during producer ${duringPause ? "pause" : "listen"} '
      'waits for cleanup and never starts a heartbeat',
      () => _recordHeartbeats((timers) async {
        late StreamSubscription<int> subscriber;
        final stopped = Completer<void>();
        final release = Completer<void>();
        final cleanup = Completer<void>();
        var cancellations = 0;
        void retire() => stopped.complete(subscriber.cancel());
        final source = StreamController<int>(
          onListen: duringPause ? null : retire,
          onPause: duringPause ? retire : null,
          onCancel: () {
            cancellations++;
            cleanup.complete();
            return release.future;
          },
        );
        subscriber = relaySubscription<int>(
          open: (_) async => source.stream,
          heartbeat: const Duration(seconds: 30),
          pulse: -1,
        ).listen((_) => fail('Retired subscription emitted a batch'));
        if (duringPause) subscriber.pause();
        var finished = false;
        final done = stopped.future.then((_) => finished = true);
        await cleanup.future.timeout(const Duration(seconds: 1));
        await Future<void>.delayed(Duration.zero);
        expect(finished, isFalse);
        expect(timers, isEmpty);
        expect(source.hasListener, isFalse);
        release.complete();
        await done;
        expect(cancellations, 1);
        await source.close();
      }),
    );
  }

  for (final outcome in ['stream', 'failed', 'session', 'proof']) {
    test(
      'cancel during $outcome setup leaves no subscriber or heartbeat',
      () => _recordHeartbeats((timers) async {
        final slot = RelayPollSlot(0);
        final opened = Completer<void>();
        final release = Completer<void>();
        final done = Completer<void>();
        var proofs = 0;
        var listeners = 0;
        final source = StreamController<int>(
          onListen: () {
            listeners++;
          },
        );
        final subscription = relaySubscription<int>(
          heartbeat: const Duration(seconds: 30),
          pulse: -1,
          open: (current) async {
            opened.complete();
            try {
              if (outcome != 'proof') await release.future;
              if (outcome == 'stream') return source.stream;
              if (outcome == 'failed') throw StateError('setup interrupted');
              if (!current()) return null;
              proofs++;
              await release.future;
              if (!current()) return null;
              return source.stream;
            } finally {
              done.complete();
            }
          },
        );
        final batches = slot.watch('host', 'route', subscription).toList();
        await opened.future;
        slot.stop();
        expect(await batches, isEmpty);
        release.complete();
        await done.future;
        await Future<void>.delayed(Duration.zero);
        expect(timers, isEmpty);
        expect(proofs, outcome == 'proof' ? 1 : 0);
        expect(listeners, 0);
        expect(source.hasListener, isFalse);
        unawaited(source.close());
      }),
    );
  }

  test(
    'a pause during setup forwards backpressure and skips idle pulses',
    () => _recordHeartbeats((timers) async {
      final release = Completer<void>();
      final listening = Completer<void>();
      final source = StreamController<int>(onListen: listening.complete);
      final stream = relaySubscription<int>(
        heartbeat: const Duration(seconds: 30),
        pulse: -1,
        open: (current) async {
          await release.future;
          return source.stream;
        },
      );
      final events = <int>[];
      final listener = stream.listen(events.add)..pause();
      release.complete();
      await listening.future;
      expect(source.isPaused, isTrue);
      final timer = timers.single;
      timer.fire(timer);
      source.add(42);
      listener.resume();
      await Future<void>.delayed(Duration.zero);
      expect(events, [42]);
      timer.fire(timer);
      await Future<void>.delayed(Duration.zero);
      expect(events, [42, -1]);
      await listener.cancel();
      expect(timer.isActive, isFalse);
      expect(source.hasListener, isFalse);
      await source.close();
    }),
  );

  test(
    'a producer closing normally stops the heartbeat exactly once',
    () => _recordHeartbeats((timers) async {
      final values = await relaySubscription<int>(
        heartbeat: const Duration(seconds: 30),
        pulse: -1,
        open: (_) async => Stream.fromIterable([3, 5]),
      ).toList();
      expect(values, [3, 5]);
      expect(timers, hasLength(1));
      expect(timers.single.isActive, isFalse);
    }),
  );
}

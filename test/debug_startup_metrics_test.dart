import 'dart:async';

import 'package:conest/src/debug_startup_metrics.dart';
import 'package:flutter_test/flutter_test.dart';

class _Elapsed extends Stopwatch {
  _Elapsed(this.elapsedMicroseconds);

  @override
  final int elapsedMicroseconds;
}

void main() {
  test('Dart entry to first raster is read once on notification', () async {
    final first = Completer<void>();
    var micros = 123;
    final launch = DebugStartupMetrics(
      alreadyRasterized: false,
      firstRasterized: first.future,
      elapsedMicros: () => micros,
    );
    expect(launch.dartEntryToFirstRasterNotificationUs, isNull);
    micros = 987654;
    first.complete();
    await first.future;
    micros += 5000000;
    expect(launch.dartEntryToFirstRasterNotificationUs, 987654);
    final warm = DebugStartupMetrics(
      alreadyRasterized: true,
      firstRasterized: first.future,
      elapsedMicros: () => micros,
    );
    await Future<void>.value();
    expect(warm.dartEntryToFirstRasterNotificationUs, isNull);
  });

  test('a failed notification cannot produce a startup sample', () async {
    final first = Completer<void>();
    final launch = DebugStartupMetrics(
      alreadyRasterized: false,
      firstRasterized: first.future,
      elapsedMicros: () => 10,
    );
    first.completeError(StateError('unavailable'));
    await Future<void>.value();
    expect(launch.dartEntryToFirstRasterNotificationUs, isNull);
  });

  const idle = Duration(seconds: 10);
  test(
    'debug idle brackets the wait with exactly two process samples',
    () async {
      final events = <String>[];
      var cpu = 10203040;
      final result = await measureDebugIdle(
        idle,
        debugRun: true,
        processMicros: () {
          events.add('sample');
          return cpu;
        },
        delay: (requested) async {
          expect(requested, idle);
          events.add('wait');
          cpu += 37000;
        },
        stopwatch: _Elapsed(10123456),
      );
      expect(events, ['sample', 'wait', 'sample']);
      expect(result, {'processUs': 37000, 'elapsedUs': 10123456});
    },
  );

  test('no CPU queries outside debug idle', () async {
    final waits = <Duration>[];
    var queries = 0;
    for (final enabled in [false, true]) {
      final result = await measureDebugIdle(
        enabled ? Duration.zero : idle,
        debugRun: enabled,
        delay: (duration) async => waits.add(duration),
        processMicros: () => queries++,
      );
      expect(result, isNull);
    }
    expect(waits, [idle]);
    expect(queries, 0);
  });

  test(
    'unavailable or reversed clocks differ from measured zero CPU',
    () async {
      var waits = 0;
      Future<Map<String, int>?> sample(
        List<int?> values, {
        int us = 10000000,
      }) => measureDebugIdle(
        idle,
        debugRun: true,
        processMicros: () => values.removeAt(0),
        delay: (_) async => waits++,
        stopwatch: _Elapsed(us),
      );
      expect(await sample([20, 20]), {'elapsedUs': 10000000, 'processUs': 0});
      expect(await sample([20, 19]), isNull);
      expect(await sample([null, 20]), isNull);
      expect(await sample([20, null]), isNull);
      expect(await sample([20, 21], us: 0), isNull);
      expect(await sample([]), isNull); // A platform clock can throw.
      expect(waits, 6);
    },
  );
}

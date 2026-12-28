import 'dart:async';

import 'package:conest/src/quiet_route_checks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final first = DateTime.utc(2026, 9);

  testWidgets('one trailing scan wins and offline retires a queued scan', (
    tester,
  ) async {
    final events = <String>[];
    final checks = QuietRouteChecks(
      allowed: () => true,
      run: (reason, current) async => events.add(reason),
    );
    for (var i = 0; i < 100; i++) {
      checks.networkChanged('wifi $i', offline: false);
    }
    await tester.pump(const Duration(seconds: 4));
    expect(events, isEmpty);
    checks.networkChanged('none', offline: true);
    await tester.pump(const Duration(hours: 1));
    expect(events, isEmpty);
    checks.networkChanged('mobile', offline: false);
    checks.networkChanged('ethernet', offline: false);
    await tester.pump(const Duration(seconds: 5));
    expect(events, ['network change (ethernet)']);
    await tester.pump(const Duration(hours: 1));
    expect(events, hasLength(1));
    checks.reset();
  });

  testWidgets('a transition during a delayed scan queues only the latest', (
    tester,
  ) async {
    final gate = Completer<void>();
    final events = <String>[];
    var allowed = true;
    final checks = QuietRouteChecks(
      allowed: () => allowed,
      run: (reason, current) async {
        events.add(reason);
        if (events.length == 1) await gate.future;
        if (current()) events.add('applied');
      },
    );
    for (final name in ['wifi', 'mobile', 'ethernet']) {
      checks.networkChanged(name, offline: false);
      await tester.pump(const Duration(seconds: 5));
    }
    expect(events, ['network change (wifi)']);
    gate.complete();
    await tester.pump();
    expect(events, [
      'network change (wifi)',
      'network change (ethernet)',
      'applied',
    ]);
    checks.networkChanged('wifi', offline: false);
    allowed = false;
    await tester.pump(const Duration(seconds: 5));
    expect(events, hasLength(3));
    checks.reset();
  });

  testWidgets('retired profile cannot delay or clear the current scan', (
    tester,
  ) async {
    final a = Completer<void>();
    final b = Completer<void>();
    final events = <String>[];
    final checks = QuietRouteChecks(
      allowed: () => true,
      run: (reason, current) async {
        final gate = events.isEmpty ? a : b;
        events.add(reason);
        await gate.future;
        if (current()) events.add('applied');
      },
    );
    checks.periodic(first);
    checks.periodic(first.add(const Duration(minutes: 29)));
    expect(events, isEmpty);
    checks.periodic(first.add(const Duration(minutes: 30)));
    expect(events, ['periodic']);
    expect(checks.claim('peer', first), isTrue);
    expect(
      checks.claim('peer', first.add(const Duration(minutes: 9))),
      isFalse,
    );
    expect(
      checks.claim('peer', first.add(const Duration(minutes: 10))),
      isTrue,
    );
    checks.reset();
    expect(checks.checked, isEmpty);
    checks.networkChanged('wifi', offline: false);
    await tester.pump(const Duration(seconds: 5));
    expect(events, ['periodic', 'network change (wifi)']);
    a.complete();
    await tester.pump();
    expect(events, hasLength(2));
    b.complete();
    await tester.pump();
    expect(events.last, 'applied');
    checks.reset();
  });
}

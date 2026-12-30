import 'dart:async';

import 'package:conest/src/debug_auto_run.dart';
import 'package:conest/src/transport_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows transport trial is scoped to the standard synthetic role', () {
    DebugRunRequest parse(String role, {bool trial = true}) =>
        DebugRunRequest.fromArgs([
          '--debug-run=messages',
          '--debug-name=lab-$role',
          if (trial) '--debug-existing-accounts-only',
        ])!;

    final request = parse('windows');
    expect(request.windowsTransportTrialOn('windows'), isTrue);
    for (final platform in ['android', 'linux', 'macos']) {
      expect(request.windowsTransportTrialOn(platform), isFalse);
    }
    for (final role in ['android', 'linux']) {
      expect(parse(role).windowsTransportTrialOn('windows'), isFalse);
    }
    expect(
      parse('windows', trial: false).windowsTransportTrialOn('windows'),
      isFalse,
    );
    const invalid = DebugRunRequest(
      what: 'messages',
      name: 'lab-windows',
      existingAccountsOnly: true,
      linkNew: true,
    );
    expect(invalid.windowsTransportTrialOn('windows'), isFalse);
  });

  for (final only in [null, TransportKind.lan, TransportKind.iroh]) {
    test(
      'Windows transport trial rejects moved or shared listeners, only=$only',
      () {
        final request = DebugRunRequest.fromArgs([
          '--debug-run=messages',
          '--debug-name=lab-windows',
          '--debug-existing-accounts-only',
          if (only != null) '--debug-only-transport=${only.name}',
        ])!;
        final listening = only == null || only == TransportKind.lan;
        bool valid({
          int? port = 17667,
          bool? relay,
          bool beacon = false,
          bool cable = false,
          bool notifications = false,
        }) => request.acceptsWindowsTrialListeners(
          port: port,
          relayRunning: relay ?? listening,
          pairingBeacon: beacon,
          cableDiscovery: cable,
          notifications: notifications,
        );
        expect(valid(), isTrue);
        for (final invalid in [null, 7667, 7668, 7669, 17668]) {
          expect(valid(port: invalid), isFalse);
        }
        expect(valid(relay: !listening), isFalse);
        expect(valid(beacon: true), isFalse);
        expect(valid(cable: true), isFalse);
        expect(valid(notifications: true), isFalse);
      },
    );
  }

  const mib = 1 << 20;
  const sizes = [mib, 10 * mib, 30 * mib, 30 * mib + 1, 50 * mib];
  const limits = <TransportKind?, int>{
    null: 50 * mib,
    TransportKind.lan: 50 * mib,
    TransportKind.iroh: 50 * mib,
    TransportKind.conestRelay: 30 * mib,
    TransportKind.tor: 30 * mib,
    TransportKind.nostr: 0,
    TransportKind.matrix: 0,
    TransportKind.deltaChat: 0,
  };

  for (final MapEntry(key: only, value: limit) in limits.entries) {
    test('group burst records every size on ${only?.name ?? 'all'}', () async {
      final steps = <String>[];
      final sent = <int>[];
      for (final size in sizes) {
        Object? result;
        final id = await debugBurstGroupFile(
          title: 'lab-all',
          size: size,
          only: only,
          step: (name, work) async {
            steps.add(name);
            result = await work();
          },
          publish: () async {
            sent.add(size);
            return 'event-$size';
          },
        );
        if (size <= limit) {
          expect(id, 'event-$size');
          expect(result, id);
        } else {
          expect(id, isNull);
          expect(result, startsWith('skipped: ${only!.name} '));
        }
      }
      expect(steps, [
        for (final size in sizes) 'burst group file lab-all $size',
      ]);
      expect(sent, sizes.where((size) => size <= limit));
    });
  }

  test('a supported publication failure reaches the step', () async {
    final id = await debugBurstGroupFile(
      title: 'lab-all',
      size: 50 * mib,
      only: TransportKind.iroh,
      step: (_, work) => expectLater(work(), throwsStateError),
      publish: () async => throw StateError('route unavailable'),
    );
    expect(id, isNull);
  });

  test('a timed-out publication supplies no confirmation ID', () async {
    final pending = Completer<String>();
    final id = await debugBurstGroupFile(
      title: 'lab-all',
      size: 50 * mib,
      only: null,
      step: (_, work) async {
        await expectLater(
          work().timeout(Duration.zero),
          throwsA(isA<TimeoutException>()),
        );
      },
      publish: () => pending.future,
    );
    pending.complete('late');
    await pending.future;
    expect(id, isNull);
  });
}

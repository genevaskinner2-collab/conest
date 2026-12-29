import 'dart:async';

import 'package:conest/src/debug_auto_run.dart';
import 'package:conest/src/transport_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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

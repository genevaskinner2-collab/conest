import 'dart:async';

import 'package:conest/src/network_monitor.dart';
import 'package:conest/src/platform_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const free = (metered: false, roaming: false);
  const metered = (metered: true, roaming: false);
  const roaming = (metered: true, roaming: true);
  const wifi = ['wifi'];

  test(
    'shared Android channel handles free, metered and unknown costs',
    () async {
      const channel = MethodChannel('test/system');
      final bridge = PlatformBridge(channel: channel);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final cost in [free, metered, roaming, null]) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'isActiveNetworkMetered');
          return cost == null
              ? null
              : {'metered': cost.metered, 'roaming': cost.roaming};
        });
        expect(await bridge.isActiveNetworkMetered(), cost ?? metered);
      }
      messenger.setMockMethodCallHandler(channel, null);
    },
  );

  late StreamController<List<String>> stream;
  late Completer<List<String>> snapshot;
  late List<Completer<({bool metered, bool roaming})>> costs;
  late List<String> primed, changes, initial;
  late NetworkMonitor monitor;
  void activate() => monitor.activate(
    initial: (label) async => initial.add(label),
    changed: changes.add,
  );
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  group('Windows network cost', () {
    const channel = MethodChannel('dev.conest.conest/network_cost');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late List<Completer<int?>> reads;
    late int stops;

    Future<void> changed() async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('changed')),
        null,
      );
    }

    setUp(() {
      stream = StreamController(sync: true);
      reads = [];
      stops = 0;
      primed = [];
      changes = [];
      initial = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.arguments, isNull);
        if (call.method == 'stop') {
          stops++;
          return null;
        }
        expect(call.method, 'read');
        reads.add(Completer());
        return reads.last.future;
      });
      monitor = NetworkMonitor.windows(primed.add, events: stream.stream);
    });

    tearDown(() async {
      await monitor.dispose();
      await stream.close();
      messenger.setMockMethodCallHandler(channel, null);
    });

    test(
      'the Windows transport stream owns startup and cancellation',
      () async {
        await monitor.dispose();
        primed.clear();
        const transports = EventChannel(
          'dev.fluttercommunity.plus/connectivity_status',
        );
        var cancelled = false;
        late MockStreamHandlerEventSink source;
        messenger.setMockStreamHandler(
          transports,
          MockStreamHandler.inline(
            onListen: (_, events) {
              source = events;
              events.success(['wifi', 'vpn']);
            },
            onCancel: (_) => cancelled = true,
          ),
        );
        monitor = NetworkMonitor.windows(primed.add);
        expect(primed, ['metered']);
        await settle();
        expect(reads, hasLength(1));
        reads.single.complete(1);
        await settle();
        activate();
        expect(initial, ['wifi,vpn']);
        source.success(['none']);
        await settle();
        await changed();
        expect(changes, ['none']);
        expect(reads, hasLength(1));
        await monitor.dispose();
        expect(cancelled, isTrue);
        expect(stops, 2);
      },
    );

    test(
      'startup and cost-only changes revoke unlimited before reading',
      () async {
        expect(primed, ['metered']);
        stream.add(wifi);
        reads.single.complete(1);
        await settle();
        activate();
        expect(initial, ['wifi']);
        for (final flags in [2, 4, 0x40004, 0x80001, 1, 1]) {
          await changed();
          expect(primed.last, 'metered');
          reads.last.complete(flags);
          await settle();
        }
        expect(changes, [
          'wifi,metered',
          'wifi,roaming',
          'wifi,metered',
          'wifi',
        ]);
        expect(reads.length, 7);
      },
    );

    test(
      'unknown, extra cost flags and failed reads never grant free access',
      () async {
        activate();
        for (final flags in [null, 0, -1, 0x10001, 0x20001, 0x100000001]) {
          stream.add(wifi);
          reads.last.complete(flags);
          await settle();
          expect(primed.last, 'wifi,metered');
        }
        await changed();
        reads.last.completeError(PlatformException(code: 'no_network'));
        await settle();
        expect(changes, ['wifi,metered']);
        messenger.setMockMethodCallHandler(channel, null);
        stream.add(['ethernet']);
        await messenger.platformMessagesFinished;
        await settle();
        expect(primed.last, 'ethernet,metered');
      },
    );

    test(
      'late free reading cannot overwrite a newer route or its cost',
      () async {
        activate();
        stream.add(wifi);
        await changed();
        for (var i = 0; i < 50; i++) {
          await changed();
        }
        stream.add(['ethernet']);
        expect(reads, hasLength(2));
        reads.last.complete(1);
        await settle();
        expect(reads, hasLength(3));
        reads.last.complete(0x40002);
        await settle();
        reads.first.complete(1);
        await settle();
        expect(primed.last, 'ethernet,roaming');
        expect(changes, ['ethernet,roaming']);
      },
    );

    test(
      'cost events cannot resurrect offline or lost transport state',
      () async {
        activate();
        await changed();
        expect(reads, isEmpty);
        stream.add(wifi);
        stream.add(['none']);
        await changed();
        expect(reads, hasLength(1));
        reads.single.complete(1);
        await settle();
        expect(primed.last, 'none');
        stream.add(wifi);
        stream.addError(MissingPluginException());
        await changed();
        expect(reads, hasLength(2));
        reads.last.complete(1);
        await settle();
        stream.add(['ethernet']);
        reads.last.complete(1);
        await settle();
        await stream.close();
        await changed();
        expect(reads, hasLength(3));
        expect(changes, ['none', 'metered', 'ethernet', 'metered']);
      },
    );

    test('dispose retires a pending read and stops exactly once', () async {
      activate();
      stream.add(wifi);
      await monitor.dispose();
      await monitor.dispose();
      expect(stream.hasListener, isFalse);
      reads.single.complete(1);
      await settle();
      expect(stops, 1);
      expect(changes, isEmpty);
      expect(primed, ['metered']);
    });
  });

  group('Android network labels', () {
    setUp(() {
      stream = StreamController(sync: true);
      snapshot = Completer();
      costs = [];
      primed = [];
      changes = [];
      initial = [];
      monitor = NetworkMonitor(
        events: stream.stream,
        snapshot: () => snapshot.future,
        prime: primed.add,
        cost: () {
          costs.add(Completer());
          return costs.last.future;
        },
      );
    });
    tearDown(() async {
      await monitor.dispose();
      await stream.close();
    });

    test(
      'same Wi-Fi becomes metered, then unmetered without route churn',
      () async {
        expect(primed.single, 'metered');
        snapshot.complete(wifi);
        await settle();
        expect(primed.last, 'metered');
        costs.last.complete(metered);
        await settle();
        activate();
        expect(initial, ['wifi,metered']);
        for (final value in [metered, free, free, metered]) {
          stream.add(wifi);
          costs.last.complete(value);
          await settle();
        }
        expect(changes, ['wifi', 'wifi,metered']);
      },
    );

    test(
      'a late initial result and stale free reply cannot override roaming',
      () async {
        activate();
        stream.add(wifi);
        stream.add(['mobile']);
        snapshot.complete(wifi);
        costs.last.complete(roaming);
        await settle();
        costs.first.complete(free);
        await settle();
        expect(costs.length, 2);
        expect(primed.last, 'mobile,roaming');
        expect(changes, ['mobile,roaming']);
      },
    );

    test('initialization cannot restore stale Wi-Fi during a switch', () async {
      stream.add(wifi);
      costs.last.complete(free);
      await settle();
      stream.add(['mobile']);
      activate();
      expect(initial, isEmpty);
      expect(primed.last, 'metered');
      costs.last.complete(free);
      await settle();
      expect(changes, ['mobile']);
    });

    test(
      'failed checks remain metered, offline skips checks, dispose detaches',
      () async {
        activate();
        stream.add(['ethernet']);
        costs.last.completeError(MissingPluginException());
        await settle();
        stream.add(['none']);
        expect(costs.length, 1);
        stream.add(wifi);
        await monitor.dispose();
        expect(stream.hasListener, isFalse);
        costs.last.complete(free);
        await settle();
        expect(changes, ['ethernet,metered', 'none']);
      },
    );

    test('a burst retains only the newest unanswered cost query', () async {
      activate();
      stream.add(wifi);
      costs.single.complete(free);
      await settle();
      expect(changes, ['wifi']);
      final before = primed.length;
      for (var index = 0; index < 200; index++) {
        stream.add(index.isEven ? wifi : ['ethernet']);
      }
      stream.add(['mobile']);
      expect(primed.last, 'metered');
      expect(costs.length, 3, reason: 'two in flight after startup');
      expect(primed.length - before, 1);
      costs[2].complete(free);
      await settle();
      expect(costs, hasLength(4), reason: 'only the trailing event');
      expect(primed.last, 'metered');
      expect(changes, ['wifi']);
      costs.last.complete(roaming);
      await settle();
      costs[1].complete(free);
      await settle();
      expect(changes, ['wifi', 'mobile,roaming']);
      expect(primed.last, 'mobile,roaming');
      expect(costs, hasLength(4));
    });

    for (final retire in ['offline', 'stream error', 'dispose']) {
      test('$retire discards the queued cost query', () async {
        activate();
        stream.add(wifi);
        stream.add(['mobile']);
        stream.add(['ethernet']);
        if (retire == 'offline') {
          stream.add(['none']);
        } else if (retire == 'stream error') {
          stream.addError(MissingPluginException());
        } else {
          await monitor.dispose();
          activate();
        }
        for (final cost in costs) {
          cost.complete(free);
        }
        await settle();
        expect(costs, hasLength(2));
        expect(changes, switch (retire) {
          'offline' => ['none'],
          'stream error' => ['metered'],
          _ => isEmpty,
        });
        expect(initial, isEmpty);
      });
    }

    test('a timed-out lookup still releases the latest sample', () async {
      activate();
      stream.add(wifi);
      stream.add(['ethernet']);
      stream.add(['mobile']);
      expect(costs, hasLength(2));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(costs, hasLength(3));
      expect(primed.last, 'metered');
      expect(changes, isEmpty);
      costs.last.complete(roaming);
      await settle();
      costs[0].complete(free);
      costs[1].complete(free);
      await settle();
      expect(changes, ['mobile,roaming']);
    });

    test('activation after disposal cannot restore the last label', () async {
      stream.add(wifi);
      costs.single.complete(free);
      await settle();
      await monitor.dispose();
      activate();
      expect(initial, isEmpty);
      expect(changes, isEmpty);
    });
  });
}

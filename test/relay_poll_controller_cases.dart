part of 'messenger_controller_test.dart';

/// Push streams with neither a network nor a heartbeat. Nothing in the
/// producer can accidentally wake a parked slot or end a stale listener.
class _QuietRelayClient extends _FakeRelayClient {
  final live = <String, int>{};
  final starts = <String, int>{};
  int peak = 0;

  @override
  bool supportsSubscribe({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    String? expectedIdentityPublicKeyBase64,
  }) => true;

  @override
  Stream<RelayFetchBatch> subscribeEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration leaseFor = const Duration(seconds: 60),
    Duration timeout = const Duration(seconds: 8),
    Duration heartbeat = const Duration(seconds: 30),
    String? expectedIdentityPublicKeyBase64,
  }) {
    late final StreamController<RelayFetchBatch> stream;
    stream = StreamController<RelayFetchBatch>(
      onListen: () {
        starts[host] = (starts[host] ?? 0) + 1;
        final count = live[host] = (live[host] ?? 0) + 1;
        if (count > peak) peak = count;
        stream.add(const RelayFetchBatch(envelopes: []));
      },
      onCancel: () {
        final count = live[host]! - 1;
        if (count == 0) {
          live.remove(host);
        } else {
          live[host] = count;
        }
      },
    );
    return stream.stream;
  }
}

void _relayPollControllerTests() {
  test(
    'quiet relay slots react to configuration, cost, power and stop',
    () async {
      const charging = PowerState(hasBattery: true, charging: true);
      final source = _MutablePower(charging);
      final policy = EnergyPolicy(source: source, isPhone: false);
      await policy.refresh(force: true);
      final relay = _QuietRelayClient();
      final device = await _createController(
        relayClient: relay,
        displayName: 'Watching',
        enableLongPoll: true,
        energyPolicy: policy,
      );
      var closed = false;
      addTearDown(() {
        if (!closed) device.dispose();
      });
      await device.setEnergyBudget(EnergyBudgetSetting.balanced);
      const first = 'relay.example';
      const second = 'relay-two.example';
      Future<void> expectLive(Set<String> hosts) async {
        await _waitForIroh(
          () =>
              hosts.length == relay.live.length &&
              hosts.every(relay.live.containsKey),
          reason: 'Missing relay transition to $hosts',
          timeout: const Duration(seconds: 2),
        );
        expect(relay.live, {for (final host in hosts) host: 1});
      }

      await expectLive({first});
      await device.addRelay(host: second, port: 7667);
      await expectLive({first, second});
      device.onConnectivityChanged(interfaceLabel: 'mobile');
      await expectLive({first});
      device.onConnectivityChanged(interfaceLabel: 'wifi');
      await expectLive({first, second});
      source.state = const PowerState(hasBattery: true, charging: false);
      await policy.refresh(force: true);
      await expectLive({first});
      source.state = charging;
      await policy.refresh(force: true);
      await expectLive({first, second});
      expect(relay.starts[first], 1);
      expect(relay.starts[second], 3);
      device.setAppForegroundState(false);
      await expectLive({});
      device.setAppForegroundState(true);
      await expectLive({first, second});
      device.dispose();
      closed = true;
      await expectLive({});
      expect(relay.peak, 1);
    },
  );
}

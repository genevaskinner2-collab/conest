import 'dart:async';

import 'package:conest/src/linux_network.dart';
import 'package:conest/src/network_monitor.dart';
import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';

const _name = 'org.freedesktop.NetworkManager';
const _timeout = Duration(seconds: 3);

/// A private message bus with the same property and signal interface. No
/// system bus, network settings or real connection identifiers are accessed.
class _NetworkManager extends DBusObject {
  _NetworkManager() : super(DBusObjectPath('/org/freedesktop/NetworkManager'));

  int primary = 1;
  int metered = 2;
  int reads = 0;
  Completer<void>? started;
  Completer<void>? gate;

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async {
    if (interface != _name) return DBusMethodErrorResponse.unknownInterface();
    reads++;
    final result = DBusGetAllPropertiesResponse({
      'Connectivity': const DBusUint32(4),
      'PrimaryConnectionType': const DBusString('wifi'),
      'PrimaryConnection': DBusObjectPath('/Connections/$primary'),
      'Metered': DBusUint32(metered),
    });
    final wait = gate;
    if (wait != null) {
      gate = null;
      started!.complete();
      await wait.future;
    }
    return result;
  }

  Future<void> changed() => emitPropertiesChanged(
    _name,
    invalidatedProperties: ['PrimaryConnection'],
  );

  Future<Completer<void>> holdRead() async {
    final wait = gate = Completer<void>();
    final opening = started = Completer<void>();
    addTearDown(() {
      if (!wait.isCompleted) wait.complete();
    });
    await changed();
    await opening.future.timeout(_timeout);
    return wait;
  }
}

void main() {
  test('an absent system bus closes the Linux source without errors', () async {
    final events = linuxNetworkEvents(
      open: () => DBusClient(DBusAddress.unix(path: '/dev/null/no-bus')),
    );
    expect(await events.isEmpty.timeout(const Duration(seconds: 4)), isTrue);
  });

  test('Linux tracks chargeable Wi-Fi, wired tethering and disconnection', () {
    List<String> links(String type, int cost, {int connectivity = 4}) =>
        linuxNetworkLinks({
          'Connectivity': DBusUint32(connectivity),
          'PrimaryConnectionType': DBusString(type),
          'Metered': DBusUint32(cost),
        });
    expect(links('802-11-wireless', 2), ['wifi']);
    expect(links('802-11-wireless', 1), ['wifi', 'metered']);
    expect(links('802-3-ethernet', 3), ['ethernet', 'metered']);
    expect(links('802-3-ethernet', 4), ['ethernet']);
    expect(links('gsm', 3), ['mobile']);
    expect(links('wireguard', 1), ['vpn', 'metered']);
    expect(links('gsm', 1, connectivity: 1), ['none']);
  });

  test('an unknown wired cost never grants free downloads', () {
    for (final cost in [null, 0, 9]) {
      expect(
        linuxNetworkLinks({
          'PrimaryConnectionType': const DBusString('ethernet'),
          if (cost != null) 'Metered': DBusUint32(cost),
        }),
        ['ethernet', 'metered'],
      );
    }
  });

  group('NetworkManager', () {
    late _NetworkManager manager;
    late DBusClient host, reader;
    late NetworkMonitor monitor;
    late List<String> primed, changes;
    late Completer<void> nextCost, nextRoute;

    // Emitting a signal only queues it on the sender. A marker on the same
    // connection confirms that the monitor has seen all earlier changes
    // before we release a blocked snapshot or dispose its subscription.
    Future<void> drainSignals() async {
      final observer = DBusRemoteObject(
        reader,
        name: _name,
        path: manager.path,
      );
      final seen = observer.propertiesChanged.firstWhere(
        (event) => event.invalidatedProperties.contains('TestMarker'),
      );
      await manager.emitPropertiesChanged(
        _name,
        invalidatedProperties: ['TestMarker'],
      );
      await seen.timeout(_timeout);
    }

    setUp(() async {
      final bus = DBusServer();
      addTearDown(bus.close);
      final address = await bus.listenAddress(DBusAddress.tcp('127.0.0.1'));
      host = DBusClient(address);
      addTearDown(host.close);
      manager = _NetworkManager();
      await host.registerObject(manager);
      await host.requestName(_name);
      primed = [];
      changes = [];
      nextCost = Completer();
      nextRoute = Completer();
      reader = DBusClient(address);
      monitor = NetworkMonitor.linux((label) {
        primed.add(label);
        if (label == 'wifi' && !nextCost.isCompleted) nextCost.complete();
      }, events: linuxNetworkEvents(open: () => reader));
      addTearDown(monitor.dispose);
      monitor.activate(
        initial: (label) async => fail('unexpected immediate snapshot'),
        changed: (label) {
          changes.add(label);
          if (!nextRoute.isCompleted) nextRoute.complete();
        },
      );
      await nextRoute.future.timeout(_timeout);
      expect(changes, ['wifi']);
      nextRoute = Completer();
      nextCost = Completer();
    });

    test('a pending properties read retires the unlimited allowance', () async {
      final gate = await manager.holdRead();
      expect(primed.last, 'metered');
      expect(changes, ['wifi']);
      gate.complete();
      await nextCost.future.timeout(_timeout);
      expect(changes, ['wifi']);
    });

    test(
      'a new Wi-Fi primary rechecks routes without exposing a path',
      () async {
        manager.primary = 2;
        await manager.changed();
        await nextCost.future.timeout(_timeout);
        expect(changes, ['wifi', 'wifi']);
        expect(primed.join(), isNot(contains('Connections')));
      },
    );

    test('a signal error retires even an in-flight free snapshot', () async {
      final gate = await manager.holdRead();
      await manager.emitSignal(
        'org.freedesktop.DBus.Properties',
        'PropertiesChanged',
      );
      await nextRoute.future.timeout(_timeout);
      expect(changes, ['wifi', 'metered']);
      nextRoute = Completer();
      gate.complete();
      await host.nameHasOwner(_name);
      manager.metered = 1;
      await manager.changed();
      await nextRoute.future.timeout(_timeout);
      expect(changes, ['wifi', 'metered', 'wifi,metered']);
    });

    test('a service restart revokes and then restores the live cost', () async {
      await host.releaseName(_name);
      await nextRoute.future.timeout(_timeout);
      expect(changes, ['wifi', 'metered']);
      nextRoute = Completer();
      await host.requestName(_name);
      await nextRoute.future.timeout(_timeout);
      expect(changes, ['wifi', 'metered', 'wifi']);
      expect(manager.reads, 2);
    });

    test('a burst gets one trailing snapshot and one route change', () async {
      final gate = await manager.holdRead();
      for (var index = 0; index < 32; index++) {
        manager.primary++;
        await manager.changed();
      }
      manager.metered = 1;
      await drainSignals();
      expect(manager.reads, 2);
      gate.complete();
      await nextRoute.future.timeout(_timeout);
      expect(changes, ['wifi', 'wifi,metered']);
      expect(manager.reads, 3);
    });

    test('disposal retires a delayed snapshot and its queued work', () async {
      final gate = await manager.holdRead();
      manager.primary++;
      await manager.changed();
      await drainSignals();
      await monitor.dispose();
      gate.complete();
      await manager.changed();
      await host.nameHasOwner(_name);
      expect(primed.last, 'metered');
      expect(changes, ['wifi']);
      expect(manager.reads, 2);
    });
  });
}

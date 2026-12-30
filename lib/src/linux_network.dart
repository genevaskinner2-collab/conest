import 'dart:async';

import 'package:dbus/dbus.dart';

/// Platform values only. The controller applies the shared network policy.
/// NetworkManager supplies a cost estimate even on a tethered Ethernet link.
List<String> linuxNetworkLinks(Map<String, DBusValue> properties) {
  if (properties['Connectivity'] == const DBusUint32(1)) return const ['none'];
  final type = properties['PrimaryConnectionType'];
  final link = switch (type is DBusString ? type.value : '') {
    '802-11-wireless' || 'wifi' => 'wifi',
    '802-3-ethernet' || 'ethernet' => 'ethernet',
    'gsm' || 'cdma' || 'mobile' => 'mobile',
    'vpn' || 'wireguard' => 'vpn',
    'bluetooth' => 'bluetooth',
    _ => 'other',
  };
  final cost = properties['Metered'];
  // Only NM_METERED_NO and NM_METERED_GUESS_NO grant a free link. Missing
  // and unknown estimates must not silently enable automatic spending.
  return [
    link,
    if (link != 'mobile' &&
        cost != const DBusUint32(2) &&
        cost != const DBusUint32(4))
      'metered',
  ];
}

typedef LinuxNetworkSample = ({List<String> links, bool replaced});

/// Open one system bus connection for the snapshot and live changes. An
/// absent bus is normal on minimal desktops. Do not start a signal listener
/// before connecting, since its asynchronous setup cannot be awaited.
/// A null event retires the previous allowance while a read is pending.
/// Only the change flag crosses this boundary, never the connection path.
Stream<LinuxNetworkSample?> linuxNetworkEvents({DBusClient Function()? open}) {
  const name = 'org.freedesktop.NetworkManager';
  const fields = {
    'Connectivity',
    'PrimaryConnectionType',
    'Metered',
    'PrimaryConnection',
  };
  const limit = Duration(seconds: 3);
  final output = StreamController<LinuxNetworkSample?>();
  DBusClient? bus;
  StreamSubscription<DBusPropertiesChangedSignal>? subscription;
  StreamSubscription<DBusNameOwnerChangedEvent>? owners;
  bool stopped = false;
  Future<void> stop() async {
    if (stopped) return;
    stopped = true;
    try {
      await Future.wait([
        if (subscription != null) subscription!.cancel(),
        if (owners != null) owners!.cancel(),
      ]).timeout(limit);
    } on Exception {
      // The service may already have left the bus.
    } finally {
      try {
        await bus?.close().timeout(limit);
      } on Exception {
        // Shutdown must also tolerate a vanished system bus.
      }
    }
  }

  Future<void> start() async {
    try {
      final client = bus = (open ?? DBusClient.system)();
      var present = await client.nameHasOwner(name).timeout(limit);
      if (stopped) return;
      final manager = DBusRemoteObject(
        client,
        name: name,
        path: DBusObjectPath('/org/freedesktop/NetworkManager'),
      );
      var reading = false;
      var dirty = false;
      var generation = 0;
      DBusObjectPath? primary;
      void retire() {
        if (stopped) return;
        generation++;
        dirty = false;
        primary = null;
        output.add((links: const [], replaced: false));
      }

      Future<void> refresh() async {
        if (stopped || !present) return;
        dirty = true;
        if (reading) return;
        reading = true;
        output.add(null);
        while (dirty && !stopped) {
          dirty = false;
          final turn = generation;
          try {
            final properties = await manager
                .getAllProperties(name)
                .timeout(limit);
            if (stopped || dirty || turn != generation) continue;
            final id = properties['PrimaryConnection'];
            final next = id is DBusObjectPath ? id : null;
            output.add((
              links: linuxNetworkLinks(properties),
              replaced: primary != null && primary != next,
            ));
            primary = next;
          } on Exception {
            if (!dirty && turn == generation) retire();
          }
        }
        reading = false;
      }

      subscription = manager.propertiesChanged.listen((event) {
        if (event.propertiesInterface == name &&
            (event.changedProperties.keys.any(fields.contains) ||
                event.invalidatedProperties.any(fields.contains))) {
          unawaited(refresh());
        }
      }, onError: (Object _) => retire());
      owners = client.nameOwnerChanged.listen((event) {
        if (stopped || event.name != name) return;
        present = event.newOwner != null;
        retire();
        if (present) unawaited(refresh());
      }, onError: (Object _) => retire());
      await refresh();
    } on Exception {
      await stop();
      unawaited(output.close());
    }
  }

  output.onListen = () => unawaited(start());
  output.onCancel = stop;
  return output.stream;
}

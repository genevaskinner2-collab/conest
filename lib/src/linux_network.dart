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
  // NM_METERED_YES and NM_METERED_GUESS_YES. A cellular link is already
  // costed by its transport name.
  return [
    link,
    if (link != 'mobile' &&
        (cost == const DBusUint32(1) || cost == const DBusUint32(3)))
      'metered',
  ];
}

/// Open one system bus connection for the snapshot and live changes. An
/// absent bus is normal on minimal desktops. Do not start a signal listener
/// before connecting, since its asynchronous setup cannot be awaited.
Stream<List<String>> linuxNetworkEvents({DBusClient Function()? open}) {
  const name = 'org.freedesktop.NetworkManager';
  const fields = {
    'Connectivity',
    'PrimaryConnectionType',
    'Metered',
    'PrimaryConnection',
  };
  const limit = Duration(seconds: 3);
  final output = StreamController<List<String>>();
  DBusClient? bus;
  StreamSubscription<DBusPropertiesChangedSignal>? subscription;
  bool stopped = false;
  Future<void> stop() async {
    if (stopped) return;
    stopped = true;
    try {
      await subscription?.cancel().timeout(limit);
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
      if (!await client.nameHasOwner(name).timeout(limit) || stopped) {
        await stop();
        unawaited(output.close());
        return;
      }
      final manager = DBusRemoteObject(
        client,
        name: name,
        path: DBusObjectPath('/org/freedesktop/NetworkManager'),
      );
      var reading = false;
      var dirty = false;
      Future<void> refresh() async {
        if (stopped) return;
        dirty = true;
        if (reading) return;
        reading = true;
        while (dirty && !stopped) {
          dirty = false;
          try {
            final properties = await manager
                .getAllProperties(name)
                .timeout(limit);
            if (!stopped && !dirty) output.add(linuxNetworkLinks(properties));
          } on Exception {
            if (!stopped && !dirty) output.add(const []);
          }
        }
        reading = false;
      }

      subscription = manager.propertiesChanged.listen(
        (event) {
          if (event.propertiesInterface == name &&
              (event.changedProperties.keys.any(fields.contains) ||
                  event.invalidatedProperties.any(fields.contains))) {
            unawaited(refresh());
          }
        },
        onError: (Object _) {
          if (!stopped) output.add(const []);
        },
      );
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

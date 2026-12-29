import 'package:conest/src/linux_network.dart';
import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';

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
}

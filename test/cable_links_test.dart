import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:conest/src/models.dart';
import 'package:conest/src/net/cable_links.dart';
import 'package:conest/src/net/cable_policy.dart';
import 'package:conest/src/net/cable_v6.dart';
import 'package:conest/src/net/iroh_hint_book.dart';
import 'package:conest/src/net/link_interfaces.dart';
import 'package:conest/src/net/link_table.dart';
import 'package:conest/src/net/link_watcher.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/strict_link_fakes.dart';

/// Our device `dev-me` on 169.254.10.1 and one neighbour on the same cable.
class Rig {
  Rig({List<String> known = const ['dev-peer']}) : knownDevices = {...known} {
    me = network.addHost('169.254.10.1');
    peer = network.addHost(
      '169.254.20.2',
      onListenerDatagram: (host, data, from, fromPort) {
        final message = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
        if (message['kind'] != 'pairing_ping') return;
        pingsSeenByPeer++;
        // What an old build does: the reply goes to the ping's own source
        // address and port, from a socket of its own.
        final reply = host.bind(host.address)
          ..send(
            utf8.encode(
              jsonEncode({
                'app': 'conest',
                'kind': 'pairing_route',
                'version': 2,
                'deviceId': 'dev-peer',
                'relayPort': 7667,
              }),
            ),
            from,
            fromPort,
          );
        reply.close();
      },
    );
    interfaces = StrictInterfaceSource([
      RawInterface(name: 'enp3s0', index: 7, addresses: ['169.254.10.1']),
    ]);
    links = CableLinks(
      now: () {
        beforeClock?.call();
        return now;
      },
      interfaceSource: ({required includeLinkLocal}) =>
          heldList?.future ?? interfaces(includeLinkLocal: includeLinkLocal),
      pingSockets: (local) async {
        pingSocketsOpened++;
        if (heldBind != null) await heldBind!.future;
        final socket = me.bind(local);
        lastBound = socket;
        return socket;
      },
      buildPing: () async {
        if (heldPayload != null) await heldPayload!.future;
        if (!payloadReady) return const [];
        return [
          Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'app': 'conest',
                'kind': 'pairing_ping',
                'version': 1,
                'deviceId': 'dev-me',
                'relayPort': 7667,
              }),
            ),
          ),
        ];
      },
      enabled: () => enabled,
      isKnownDevice: knownDevices.contains,
      contactAuthority: (id) => contactProofs[id] ?? id,
      groupAuthority: (id) => groupProofs[id],
      feedBeacon: (datagram, ifIndex) {
        beaconsFed++;
        final message =
            jsonDecode(utf8.decode(datagram.data)) as Map<String, dynamic>;
        if (message['kind'] == 'pairing_route') {
          links.observeBeacon(
            deviceId: message['deviceId'] as String,
            address: datagram.address.address,
            relayPort: message['relayPort'] as int,
            ifIndex: ifIndex,
          );
        }
      },
      sendProbe: (entry, probeId) async {
        probes.add((entry.deviceId, entry.address, probeId));
        return probeAnswer;
      },
      newProbeId: () {
        beforeId?.call();
        return 'probe-${probes.length + 1}';
      },
      onConfirmed: confirmed.add,
      onDropped: dropped.addAll,
      onFilePortWithdrawn: (entry, port) => withdrawn.add((entry, port)),
      onProbeRetired: (id, device) => retired.add((id, device)),
      networkChanged: () async {
        networkChanges++;
        if (heldNetwork != null) await heldNetwork!.future;
      },
      log: logLines.add,
    );
  }

  final network = StrictBeaconNetwork();
  late final StrictHost me;
  late final StrictHost peer;
  late final StrictInterfaceSource interfaces;
  late final CableLinks links;
  final Set<String> knownDevices;
  DateTime now = DateTime.utc(2026, 11, 6, 12);
  Completer<List<RawInterface>>? heldList;
  Completer<void>? heldBind;
  Completer<void>? heldPayload;
  Completer<void>? heldNetwork;
  StrictSocket? lastBound;
  int pingsSeenByPeer = 0;
  int pingSocketsOpened = 0;
  int beaconsFed = 0;
  int networkChanges = 0;
  bool probeAnswer = true;
  bool payloadReady = true;
  bool enabled = true;
  void Function()? beforeId;
  void Function()? beforeClock;
  final groupProofs = <String, Object>{};
  final contactProofs = <String, Object>{};
  final probes = <(String, String, String)>[];
  final confirmed = <LinkEntry>[];
  final dropped = <LinkEntry>[];
  final withdrawn = <(LinkEntry, int)>[];
  final retired = <(String, String)>[];
  final logLines = <String>[];
}

void main() {
  test(
    'a scoped cable needs a live interface and an authenticated port',
    () async {
      var address = 'fe80::1';
      final seen = <String>[];
      final links = CableLinks(
        now: () => DateTime.utc(2026, 12, 29),
        interfaceSource: ({required includeLinkLocal}) async => [
          RawInterface(name: 'usb0', index: 3, addresses: [address]),
        ],
        ipv6: CableV6(
          port: () => 7667,
          enabled: () => true,
          accept: (_) => fail('no OS adapter'),
          payload: (_) async => fail('no OS adapter'),
          receive: (_, _, _) => fail('no OS adapter'),
        ),
        pingSockets: (_) async => fail('not an IPv4 interface'),
        buildPing: () async => fail('IPv4 ping'),
        isKnownDevice: (device) => device == 'known',
        feedBeacon: (_, _) => fail('no real packets'),
        newProbeId: () => 'check',
        sendProbe: (entry, id) async {
          seen.add(entry.address);
          return true;
        },
      );
      addTearDown(links.dispose);
      await links.onLinksChanged();
      expect(links.ownsAddress('fe80::1'), isTrue);
      bool observe(String host) => links.observeBeacon(
        deviceId: 'known',
        address: host,
        relayPort: 7667,
        ifIndex: 3,
      );
      expect(observe('fe80::2%4'), isFalse);
      expect(observe('fe80::2'), isFalse);
      expect(observe('fe80::1%3'), isFalse);
      expect(observe('fe80::2%3'), isTrue);
      expect(seen, ['fe80::2%3']);
      expect(links.table.candidateRoutes('known'), isEmpty);
      expect(
        links.onProbeReply(
          'check',
          'known',
          replyPorts: const LinkPorts(iroh6: 3210, direct: 7667, binary: 1),
        ),
        isTrue,
      );
      expect(links.table.candidateRoutes('known').single.host, 'fe80::2%3');
      expect(links.allowsScopedFile('fe80::2%3', 7667), isTrue);
      expect(links.allowsScopedFile('fe80::2%3', 7666), isFalse);
      expect(links.allowsScopedFile('fe80::2%253', 7667), isFalse);
      links.notePorts('known', {'iroh6': 9999});
      expect(
        links.irohHints(
          deviceId: 'known',
          stored: const [],
          lanHints: const [],
          healthOf: (_) => null,
        ),
        ['[fe80::2%3]:3210'],
      );
      address = 'fe80::9';
      await links.onLinksChanged();
      expect(links.table.candidateRoutes('known'), isEmpty);
      expect(links.ownsAddress('fe80::1'), isFalse);
      expect(links.allowsScopedFile('fe80::2%3', 7667), isFalse);
    },
  );

  test('one reachability probe covers a burst of failed file PUTs', () {
    final mode = Platform.environment['CONEST_CABLE_RECOVERY_NATIVE'];
    if (mode != null) expect(CablePolicy.hasNativeRecovery, mode == '1');
    final decide = CablePolicy.recover;
    for (final n in [0, 1, 2, 3, 4, 32, 1 << 32]) {
      expect(decide(n, DirectCheck.pending), DirectRecovery.keep);
      expect(decide(n, DirectCheck.cooling), DirectRecovery.keep);
      expect(
        decide(n, DirectCheck.idle),
        n < 2 ? DirectRecovery.keep : DirectRecovery.probe,
      );
      expect(
        decide(n, DirectCheck.offline),
        n < 2 ? DirectRecovery.keep : DirectRecovery.demote,
      );
      expect(
        decide(n, DirectCheck.reachable),
        n < 4 ? DirectRecovery.keep : DirectRecovery.switchRoute,
      );
      expect(
        decide(n, DirectCheck.unreachable),
        n < 2 ? DirectRecovery.keep : DirectRecovery.switchRoute,
      );
    }
  });

  test('binary cable selection excludes stale, legacy and cooling proofs', () {
    final mode = Platform.environment['CONEST_CABLE_FILE_NATIVE'];
    if (mode != null) expect(CablePolicy.hasNativeFile, mode == '1');
    for (var flags = 0; flags < 128; flags++) {
      for (final age in [-1, 0, 540000000, 600000000, 600000001]) {
        final groupBinary = flags & 64 != 0;
        final visible = flags & 3 == 3 && (!groupBinary || flags & 28 == 28);
        final plan = CablePolicy.file(
          ageUs: age,
          bestUs: 600000000,
          listed: flags & 1 != 0,
          hasPort: flags & 2 != 0,
          group: flags & 4 != 0,
          ipv4: flags & 8 != 0,
          binary: flags & 16 != 0,
          cooling: flags & 32 != 0,
          groupBinary: groupBinary,
        );
        expect(
          plan.select,
          visible && age >= 0 && age < 600000000 && flags & 96 != 96,
        );
        expect(
          plan.renew,
          visible && flags & 4 != 0 && (age < 0 || age >= 540000000),
        );
      }
    }
  });

  test('cable admission keeps authenticated paths through bounded retries', () {
    final mode = Platform.environment['CONEST_CABLE_NATIVE'];
    if (mode != null) expect(CablePolicy.isNative, mode == '1');
    final proof = Platform.environment['CONEST_CABLE_PROOF_NATIVE'];
    if (proof != null) expect(CablePolicy.hasNativeProof, proof == '1');
    expect(CablePolicy.proof(0, 0, group: true).bits, 15);
    expect(CablePolicy.proof(540000000, 0, group: true).bits, 31);
    expect(CablePolicy.proof(600000001, 0, group: true).bits, 16);
    expect(CablePolicy.proof(-1, 0, group: true).bits, 16);
    expect(CablePolicy.proof(600000001, 0, group: false).bits, 29);
    expect(CablePolicy.proof(3600000001, 0, group: false).bits, 21);
    expect(CablePolicy.probe(-1, 4, 7, false), CableProbe.queue);
    expect(CablePolicy.probe(-1, 4, 8, false), CableProbe.reject);
    expect(CablePolicy.probe(-1, 4, 7, true), CableProbe.reject);
    expect(CablePolicy.probe(29999999, 0, 0, false), CableProbe.wait);
    expect(CablePolicy.probe(30000000, 3, 0, false), CableProbe.send);
    expect(CablePolicy.outcome(2, false, 29999999), 3);
    expect(CablePolicy.outcome(2, false, 30000000), 4);
    expect(CablePolicy.outcome(2, true, -1), 0);
    for (final same in [false, true]) {
      final result = CablePolicy.endpoint(
        direct: true,
        sameHost: same,
        sameProtocol: true,
        usable: true,
        local: true,
      );
      expect(result, same ? CableEndpoint.renew : CableEndpoint.keep);
    }
  });

  late Rig rig;

  setUp(() => rig = Rig());

  /// Lets timers and the zero-delay microtasks of one change run.
  Future<void> settle(WidgetTester tester, [int ms = 600]) async {
    await tester.pump(Duration(milliseconds: ms));
    await tester.pump(const Duration(milliseconds: 10));
  }

  group('cable discovery lifetime', () {
    testWidgets('a mounted USB file renews once before its proof expires', (
      tester,
    ) async {
      const peer = 'dev-peer';
      await rig.links.onLinksChanged();
      await settle(tester);
      rig.now = rig.now.add(const Duration(milliseconds: 83));
      bool confirm(int port) => rig.links.onProbeReply(
        rig.probes.last.$3,
        peer,
        replyPorts: LinkPorts(direct: port, binary: 1),
      );
      expect(confirm(6767), isTrue);
      final entry = rig.confirmed.single;
      final route = rig.links.candidateRoutes(peer).first;
      expect(rig.links.probeElapsed(entry), const Duration(milliseconds: 83));
      rig.now = rig.now.add(const Duration(minutes: 9));
      for (var i = 0; i < 50; i++) {
        expect(rig.links.filePortsFor(entry, mounted: true)?.direct, 6767);
      }
      await settle(tester);
      expect(rig.probes, hasLength(2));
      rig.now = rig.now.add(const Duration(minutes: 1, microseconds: 1));
      expect(rig.links.filePortsFor(entry, mounted: true), isNull);
      expect(CableLinks.routeCurrent(rig.links, route, peer), isTrue);
      await settle(tester);
      expect(rig.probes, hasLength(3));
      expect(confirm(6770), isTrue);
      expect(rig.links.filePortsFor(entry, mounted: true)?.direct, 6770);
      expect(rig.links.probeElapsed(entry), isNull);
      rig.links.dispose();
    });

    testWidgets('a re-pair retires the old challenge and queued cable store', (
      tester,
    ) async {
      const peer = 'dev-peer';
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(
        rig.links.onProbeReply(
          rig.probes.single.$3,
          peer,
          replyPorts: const LinkPorts(direct: 6767),
        ),
        isTrue,
      );
      final entry = rig.confirmed.single;
      final route = rig.links.candidateRoutes(peer).last;
      expect(CableLinks.routeCurrent(rig.links, route, peer), isTrue);
      expect(CableLinks.routeCurrent(rig.links, route, 'other'), isFalse);
      expect(CableLinks.routeCurrent(null, route, peer), isFalse);
      final replacement = Rig();
      expect(CableLinks.routeCurrent(replacement.links, route, peer), isFalse);
      expect(CableLinks.routeCurrent(null, entry.route, peer), isTrue);
      replacement.links.dispose();
      rig.now = rig.now.add(const Duration(seconds: 31));
      rig.links.reprobeConfirmed();
      final pending = rig.probes.last.$3;
      expect(rig.links.awaitingReply(pending, peer), isTrue);
      rig.contactProofs[peer] = Object();
      expect(rig.links.awaitingReply(pending, peer), isFalse);
      expect(rig.links.onProbeReply(pending, peer), isFalse);
      expect(CableLinks.routeCurrent(rig.links, route, peer), isFalse);
      expect(rig.links.candidateRoutes(peer), isEmpty);
      expect(rig.links.filePortsFor(entry, mounted: true), isNull);
      expect(rig.links.replacementFileEntry(peer), isNull);
      expect(rig.links.freshHostsFor(peer), isEmpty);
      rig.links.dispose();
    });

    testWidgets('disabled IPv6 changes preserve the live USB file proof', (
      tester,
    ) async {
      final mode = Platform.environment['CONEST_CABLE_CHANGE_NATIVE'];
      if (mode != null) expect(CablePolicy.hasNativeChange, mode == '1');
      await rig.links.onLinksChanged();
      await settle(tester);
      final probe = rig.probes.single;
      expect(
        rig.links.onProbeReply(
          probe.$3,
          probe.$1,
          replyPorts: const LinkPorts(direct: 6767, binary: 1),
        ),
        isTrue,
      );
      final before = rig.links.revision.value;
      final adapter = rig.links.links.single;
      for (final address in ['fe80::2', 'fe80::3%7']) {
        rig.interfaces.interfaces = [
          RawInterface(
            name: adapter.name,
            index: 7,
            addresses: [rig.me.address, address],
          ),
        ];
        await rig.links.onLinksChanged();
        await settle(tester);
        expect(rig.links.links.single, same(adapter));
        expect(rig.links.links.single.v6, isEmpty);
        expect(rig.links.revision.value, before);
        expect(rig.links.isFreshFileEndpoint(probe.$1, probe.$2, 6767), isTrue);
      }
      expect(rig.pingSocketsOpened, 1);
      expect(rig.networkChanges, 0);
      expect(rig.dropped, isEmpty);
      rig.interfaces.interfaces = [
        RawInterface(name: adapter.name, index: 7, addresses: ['fe80::3%7']),
      ];
      await rig.links.onLinksChanged();
      expect(rig.links.links, isEmpty);
      expect(rig.links.isFreshFileEndpoint(probe.$1, probe.$2, 6767), isFalse);
      expect(rig.dropped, hasLength(1));
      expect(rig.networkChanges, 1);
      rig.links.dispose();
    });

    testWidgets(
      'default network refresh during listing covers one cable change',
      (tester) async {
        await rig.links.onLinksChanged();
        await settle(tester);
        final cable = rig.interfaces.interfaces;
        final held = rig.heldList = Completer<List<RawInterface>>();
        final listing = rig.links.onLinksChanged();
        rig.links.note(LinkEventSource.connectivity, networkNotified: true);
        rig.interfaces.interfaces = [];
        rig.heldList = null;
        held.complete([]);
        await listing;
        await settle(tester);
        expect(rig.networkChanges, 0);
        expect(rig.links.links, isEmpty);
        rig.interfaces.interfaces = cable;
        await rig.links.onLinksChanged();
        expect(rig.networkChanges, 1);
        rig.links.dispose();
      },
    );

    testWidgets('a repeated listing publishes an unplug only once', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      final before = rig.links.revision.value;
      final hold = rig.heldNetwork = Completer<void>();
      rig.interfaces.interfaces = [];
      final old = rig.links.onLinksChanged();
      await tester.pump();
      await rig.links.onLinksChanged();
      expect(rig.links.revision.value, before + 1);
      expect(rig.networkChanges, 1);
      hold.complete();
      await old;
      expect(rig.links.revision.value, before + 1);
      rig.links.dispose();
    });

    testWidgets('a USB insertion beside Wi-Fi signals Iroh exactly once', (
      tester,
    ) async {
      final cable = rig.interfaces.interfaces.single;
      const wifi = RawInterface(
        name: 'wlan0',
        index: 2,
        addresses: ['192.168.10.2'],
      );
      rig.interfaces.interfaces = [wifi];
      await rig.links.onLinksChanged();
      expect(rig.networkChanges, 0);
      rig.interfaces.interfaces = [wifi, cable];
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.networkChanges, 1);
      expect(rig.probes, hasLength(1));
      final revision = rig.links.revision.value;
      for (var i = 0; i < 10; i++) {
        await rig.links.onLinksChanged();
      }
      expect(rig.links.revision.value, revision);
      expect(rig.networkChanges, 1);
      expect(rig.pingSocketsOpened, 1);
      rig.links.note(LinkEventSource.connectivity, networkNotified: true);
      rig.interfaces.interfaces = [wifi];
      await settle(tester);
      expect(rig.links.probesInFlight, 0);
      expect(rig.networkChanges, 1, reason: 'host already refreshed Iroh');
      rig.interfaces.interfaces = [wifi, cable];
      await rig.links.onLinksChanged();
      expect(rig.networkChanges, 2, reason: 'later cable-only event');
      rig.links.dispose();
    });

    testWidgets('a relay still starting does not consume the cable ping', (
      tester,
    ) async {
      rig.payloadReady = false;
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.pingSocketsOpened, 1);
      expect(rig.me.openSockets, 0);
      expect(rig.pingsSeenByPeer, 0);
      rig.payloadReady = true;
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.pingSocketsOpened, 2);
      expect(rig.pingsSeenByPeer, 2);
      rig.links.dispose();
    });

    testWidgets('a delayed payload cannot write on the next ping socket', (
      tester,
    ) async {
      final held = rig.heldPayload = Completer<void>();
      await rig.links.onLinksChanged();
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(rig.me.openSockets, 0);
      rig.heldPayload = null;
      await rig.links.onLinksChanged();
      await settle(tester);
      held.complete();
      await settle(tester);
      expect(rig.pingSocketsOpened, 2);
      expect(rig.pingsSeenByPeer, 2);
      expect(rig.me.openSockets, 1);
      rig.links.dispose();
    });
    testWidgets('a second ping shares a pending interface bind', (
      tester,
    ) async {
      final hold = rig.heldBind = Completer<void>();
      await rig.links.onLinksChanged();
      await rig.links.pingNow();
      expect(rig.pingSocketsOpened, 1);
      hold.complete();
      await settle(tester);
      expect(rig.probes, hasLength(1));
      rig.links.dispose();
    });

    testWidgets('a stalled bind leaves the next cable event free to retry', (
      tester,
    ) async {
      final old = rig.heldBind = Completer<void>();
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 30));
      expect(rig.pingSocketsOpened, 1, reason: 'no polling after timeout');
      final retry = rig.heldBind = Completer<void>();
      await rig.links.onLinksChanged();
      expect(rig.pingSocketsOpened, 2);
      old.complete();
      await settle(tester);
      expect(rig.me.openSockets, 0);
      expect(rig.pingsSeenByPeer, 0);
      await rig.links.pingNow();
      expect(rig.pingSocketsOpened, 2, reason: 'the retry still owns the bind');
      retry.complete();
      await settle(tester);
      expect(rig.me.openSockets, 1);
      expect(rig.pingsSeenByPeer, 2);
      expect(rig.probes, hasLength(1));
      rig.links.dispose();
    });

    testWidgets(
      'a stalled listing retires file proofs and releases the watcher',
      (tester) async {
        await rig.links.onLinksChanged();
        await settle(tester);
        final probe = rig.probes.single;
        expect(
          rig.links.onProbeReply(
            probe.$3,
            probe.$1,
            replyPorts: const LinkPorts(direct: 6767, binary: 1),
          ),
          isTrue,
        );
        final old = rig.heldList = Completer<List<RawInterface>>();
        rig.links.note(LinkEventSource.monitor);
        await settle(tester);
        expect(rig.links.isFreshFileEndpoint(probe.$1, probe.$2, 6767), isTrue);
        rig.heldList = null;
        for (var i = 0; i < 50; i++) {
          rig.links.note(LinkEventSource.monitor);
        }
        await tester.pump(const Duration(seconds: 5));
        expect(rig.dropped, hasLength(1));
        expect(
          rig.links.isFreshFileEndpoint(probe.$1, probe.$2, 6767),
          isFalse,
        );
        await settle(tester);
        expect(rig.interfaces.calls, 2);
        expect(rig.links.links, hasLength(1));
        expect(
          rig.probes,
          hasLength(2),
          reason: 'the new link must prove itself',
        );
        old.complete(const []);
        await settle(tester);
        expect(rig.links.links, hasLength(1));
        expect(rig.links.probesInFlight, 1);
        expect(rig.dropped, hasLength(1));
        rig.links.dispose();
      },
    );

    testWidgets(
      'reset releases a stalled listing without a platform response',
      (tester) async {
        final old = rig.heldList = Completer<List<RawInterface>>();
        var released = false;
        unawaited(rig.links.onLinksChanged().then((_) => released = true));
        rig.links.reset();
        await tester.pump();
        expect(released, isTrue);
        old.completeError(StateError('retired platform listing'));
        await tester.pump();
        expect(rig.links.links, isEmpty);
        expect(rig.pingSocketsOpened, 0);
        rig.links.dispose();
      },
    );

    testWidgets('early socket completion permits a fresh cable ping', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.me.openSockets, 1);
      rig.lastBound!.close();
      await tester.pump();
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.pingSocketsOpened, 2);
      expect(rig.me.openSockets, 1);
      expect(rig.pingsSeenByPeer, 4);
      rig.links.dispose();
    });

    testWidgets('a list arriving after reset does not publish or ping', (
      tester,
    ) async {
      final hold = rig.heldList = Completer<List<RawInterface>>();
      final old = rig.links.onLinksChanged();
      rig.enabled = false;
      rig.links.reset();
      rig.enabled = true;
      final revision = rig.links.revision.value;
      hold.complete(rig.interfaces.interfaces);
      await old;
      await tester.pump();
      expect(rig.links.revision.value, revision);
      expect(rig.links.links, isEmpty);
      expect(rig.pingSocketsOpened, 0);
      rig.heldList = null;
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.pingsSeenByPeer, 2);
      rig.links.dispose();
    });

    testWidgets('the newest listing wins when an older one finishes late', (
      tester,
    ) async {
      final hold = rig.heldList = Completer<List<RawInterface>>();
      final old = rig.links.onLinksChanged();
      rig.heldList = null;
      final plugged = rig.interfaces.interfaces;
      rig.interfaces.interfaces = [];
      await rig.links.onLinksChanged();
      hold.complete(plugged);
      await old;
      await settle(tester);
      expect(rig.links.links, isEmpty);
      expect(rig.pingsSeenByPeer, 0);
      rig.links.dispose();
    });

    testWidgets('a late bind cannot send after a disable and reset', (
      tester,
    ) async {
      final hold = rig.heldBind = Completer<void>();
      await rig.links.onLinksChanged();
      expect(rig.pingSocketsOpened, 1);
      rig.enabled = false;
      rig.links.reset();
      rig.enabled = true;
      hold.complete();
      await settle(tester);
      expect(rig.pingsSeenByPeer, 0);
      expect(rig.me.openSockets, 0);
      rig.heldBind = null;
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.pingsSeenByPeer, 2);
      expect(rig.me.openSockets, 1);
      rig.links.dispose();
    });

    testWidgets(
      'a reset during network notification retires the prior listing',
      (tester) async {
        await rig.links.onLinksChanged();
        await settle(tester);
        final hold = rig.heldNetwork = Completer<void>();
        rig.interfaces.interfaces = [
          RawInterface(name: 'usb0', index: 9, addresses: [rig.me.address]),
        ];
        final old = rig.links.onLinksChanged();
        await tester.pump();
        expect(rig.networkChanges, 1);
        rig.links.reset();
        final rev = rig.links.revision.value;
        hold.complete();
        await old;
        await settle(tester);
        expect(rig.links.revision.value, rev);
        expect(rig.pingSocketsOpened, 1);
        rig.links.dispose();
      },
    );

    testWidgets(
      'a listing with identical links keeps its live socket, unplug retires it',
      (tester) async {
        final hold = rig.heldPayload = Completer<void>();
        await rig.links.onLinksChanged();
        await tester.pump();
        await rig.links.onLinksChanged();
        expect(rig.me.openSockets, 1);
        expect(rig.pingSocketsOpened, 1);
        final links = rig.interfaces.interfaces;
        rig.interfaces.interfaces = [];
        await rig.links.onLinksChanged();
        expect(rig.me.openSockets, 0);
        rig.interfaces.interfaces = links;
        rig.heldPayload = null;
        await rig.links.onLinksChanged();
        await settle(tester);
        expect(rig.pingsSeenByPeer, 2);
        hold.complete();
        await settle(tester);
        expect(rig.me.openSockets, 1);
        expect(rig.pingsSeenByPeer, 2);
        await tester.pump(const Duration(seconds: 6));
        expect(rig.me.openSockets, 0);
        rig.links.dispose();
      },
    );

    testWidgets(
      'a replacement interface sharing index and IP gets a fresh ping',
      (tester) async {
        await rig.links.onLinksChanged();
        await settle(tester);
        expect(rig.pingsSeenByPeer, 2);
        rig.interfaces.interfaces = [
          RawInterface(name: 'usb0', index: 7, addresses: [rig.me.address]),
        ];
        await rig.links.onLinksChanged();
        await settle(tester);
        expect(rig.pingsSeenByPeer, 4);
        expect(rig.pingSocketsOpened, 2);
        expect(rig.me.openSockets, 1);
        await rig.links.onLinksChanged();
        await settle(tester);
        expect(rig.pingsSeenByPeer, 4);
        rig.links.dispose();
      },
    );

    testWidgets('disabled while building a payload refuses outgoing ping', (
      tester,
    ) async {
      final hold = rig.heldPayload = Completer<void>();
      await rig.links.onLinksChanged();
      await tester.pump();
      expect(rig.me.openSockets, 1);
      rig.enabled = false;
      hold.complete();
      await settle(tester);
      expect(rig.pingsSeenByPeer, 0);
      rig.links.dispose();
    });
  });
  group('a link appears', () {
    testWidgets('a cable link is pinged from its own address and the reply, '
        'which goes to the ping socket and not to 7668, finds the contact', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      // The limited and the directed broadcast both arrive.
      expect(rig.pingsSeenByPeer, 2);
      // From our address on an ephemeral port, never from 7668.
      expect(
        rig.network.log.first,
        matches(RegExp(r'^169\.254\.10\.1:4\d{4} -> 255\.255\.255\.255:7668$')),
      );
      expect(rig.network.log, contains(matches(r'-> 169\.254\.255\.255:7668')));
      // The reply came back to that socket and made an unconfirmed entry.
      expect(rig.beaconsFed, 2);
      expect(
        rig.links.table.unconfirmedFor('dev-peer').single.address,
        '169.254.20.2',
      );
      expect(rig.links.table.unconfirmedFor('dev-peer').single.ifIndex, 7);
      // One probe was sent for it.
      expect(rig.probes.single.$1, 'dev-peer');
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('the ping socket listens for 5 s and is then closed', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.me.openSockets, 1);
      await tester.pump(const Duration(seconds: 4));
      expect(rig.me.openSockets, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(rig.me.openSockets, 0);
      rig.links.dispose();
    });

    testWidgets('a reply after the socket closed is not seen', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      final before = rig.beaconsFed;
      // The peer answers late, to the port the socket had.
      final late = rig.peer.bind(rig.peer.address)
        ..send([1], '169.254.10.1', 40001);
      late.close();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.beaconsFed, before);
      rig.links.dispose();
    });

    testWidgets('a link that is not a cable and has a DHCP address is not '
        'pinged; one with only a link-local address is', (tester) async {
      rig.interfaces.interfaces = [
        RawInterface(name: 'wlan0', index: 3, addresses: ['192.168.3.11']),
      ];
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.pingSocketsOpened, 0);
      rig.interfaces.interfaces = [
        RawInterface(name: 'wlan0', index: 3, addresses: ['169.254.10.1']),
      ];
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.pingSocketsOpened, 1);
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('the same addresses again are not pinged again; a new one is', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      expect(rig.pingSocketsOpened, 1);
      rig.interfaces.interfaces = [
        RawInterface(
          name: 'enp3s0',
          index: 7,
          addresses: ['169.254.10.1', '192.168.50.2'],
        ),
      ];
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      expect(rig.pingSocketsOpened, 2);
      rig.links.dispose();
    });

    testWidgets('a tethering link with a DHCP address is pinged on that '
        'address and its subnet broadcast', (tester) async {
      final tether = Rig();
      tether.interfaces.interfaces = [
        RawInterface(name: 'rndis0', index: 9, addresses: ['192.168.42.5']),
      ];
      // The host with that address (the phone is .129).
      final host = tether.network.addHost('192.168.42.5', segment: 'usb');
      tether.network.addHost('192.168.42.129', segment: 'usb');
      final captured = <String>[];
      final links = CableLinks(
        now: () => tether.now,
        interfaceSource: tether.interfaces.call,
        pingSockets: (local) async => host.bind(local),
        buildPing: () async => [
          Uint8List.fromList([1, 2, 3]),
        ],
        isKnownDevice: (_) => true,
        feedBeacon: (_, _) {},
        sendProbe: (_, _) async => true,
        newProbeId: () => 'p',
      );
      await links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      captured.addAll(tether.network.log);
      expect(captured, contains('192.168.42.5:40001 -> 192.168.42.255:7668'));
      await tester.pump(const Duration(seconds: 6));
      links.dispose();
      tether.links.dispose();
    });
  });

  group('who is believed', () {
    testWidgets('a retired receiving socket cannot borrow another link', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      for (final (host, index) in [
        ('169.254.10.8', 8),
        ('203.0.113.8', 7),
        ('127.0.0.1', 7),
      ]) {
        expect(
          rig.links.observeBeacon(
            deviceId: 'dev-peer',
            address: host,
            relayPort: 7667,
            ifIndex: index,
          ),
          isFalse,
        );
      }
      expect(rig.probes, hasLength(1));
      rig.links.dispose();
    });

    testWidgets('a device that is no contact or group member changes nothing: '
        'no entry, no probe, no listing', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      final listings = rig.interfaces.calls;
      final probes = rig.probes.length;
      expect(
        rig.links.observeBeacon(
          deviceId: 'dev-stranger',
          address: '10.99.99.9',
          relayPort: 7667,
        ),
        isFalse,
      );
      expect(
        rig.links.observeBeacon(
          deviceId: 'dev-stranger',
          address: '169.254.77.7',
          relayPort: 7667,
          ifIndex: 7,
        ),
        isFalse,
      );
      await tester.pump(const Duration(seconds: 3));
      expect(
        rig.links.table.all.where((e) => e.deviceId == 'dev-stranger'),
        isEmpty,
      );
      expect(rig.probes.length, probes);
      expect(rig.interfaces.calls, listings);
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('a beacon on a Wi-Fi link with a DHCP address is left to '
        'the existing LAN route path; our own address is ignored', (
      tester,
    ) async {
      rig.interfaces.interfaces = [
        RawInterface(name: 'wlan0', index: 3, addresses: ['192.168.3.11']),
      ];
      await rig.links.onLinksChanged();
      expect(
        rig.links.observeBeacon(
          deviceId: 'dev-peer',
          address: '192.168.3.20',
          relayPort: 7667,
          ifIndex: 3,
        ),
        isFalse,
      );
      rig.interfaces.interfaces = [
        RawInterface(name: 'enp3s0', index: 7, addresses: ['169.254.10.1']),
      ];
      await rig.links.onLinksChanged();
      expect(
        rig.links.observeBeacon(
          deviceId: 'dev-peer',
          address: '169.254.10.1',
          relayPort: 7667,
          ifIndex: 7,
        ),
        isFalse,
      );
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('a beacon from an address on no listed link asks for one '
        'new listing, at most one in 10 s, and only for a known device', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      final before = rig.interfaces.calls;
      for (var i = 0; i < 20; i++) {
        rig.links.observeBeacon(
          deviceId: 'dev-peer',
          address: '172.20.10.$i',
          relayPort: 7667,
        );
      }
      await settle(tester);
      expect(rig.interfaces.calls, before + 1);
      // Another one a moment later, after the first listing is done: not
      // within 10 s.
      rig.links.observeBeacon(
        deviceId: 'dev-peer',
        address: '172.20.10.50',
        relayPort: 7667,
      );
      await settle(tester);
      expect(rig.interfaces.calls, before + 1);
      rig.now = rig.now.add(const Duration(seconds: 11));
      rig.links.observeBeacon(
        deviceId: 'dev-peer',
        address: '172.20.10.77',
        relayPort: 7667,
      );
      await settle(tester);
      expect(rig.interfaces.calls, before + 2);
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });
  });

  group('cable probe lifetime', () {
    testWidgets('a beacon does not renew a stale group file or host proof', (
      tester,
    ) async {
      const peer = 'dev-peer';
      final grant = Object();
      rig.knownDevices.clear();
      rig.groupProofs[peer] = grant;
      await rig.links.onLinksChanged();
      await settle(tester);
      bool confirm() => rig.links.onProbeReply(
        rig.probes.last.$3,
        peer,
        groupProof: grant,
        replyPorts: const LinkPorts(direct: 6767, binary: 1, iroh4: 4242),
      );
      expect(confirm(), isTrue);
      final entry = rig.confirmed.single;
      final queued = rig.links.candidateRoutes(peer).first;
      rig.now = rig.now.add(const Duration(minutes: 9));
      for (var i = 0; i < 50; i++) {
        expect(rig.links.candidateRoutes(peer), hasLength(2));
        expect(rig.links.filePortsFor(entry)?.direct, 6767);
      }
      await settle(tester);
      expect(rig.probes, hasLength(2));
      rig.now = rig.now.add(const Duration(minutes: 1, microseconds: 1));
      expect(
        rig.links.observeBeacon(
          deviceId: peer,
          address: entry.address,
          relayPort: 7667,
          ifIndex: 7,
        ),
        isTrue,
      );
      expect(rig.links.candidateRoutes(peer), isEmpty);
      expect(CableLinks.routeCurrent(rig.links, queued, peer), isFalse);
      expect(rig.links.isConfirmedAddress(peer, entry.address), isFalse);
      expect(rig.links.filePortsFor(entry), isNull);
      expect(rig.links.freshHostsFor(peer, healthyAt: (_) => rig.now), isEmpty);
      expect(rig.probes, hasLength(3));
      expect(confirm(), isTrue);
      await settle(tester);
      expect(rig.links.candidateRoutes(peer), hasLength(2));
      expect(rig.links.filePortsFor(entry)?.direct, 6767);
      expect(rig.probes, hasLength(3));
      rig.links.dispose();
    });

    testWidgets('a group cable proof cannot become a direct contact proof', (
      tester,
    ) async {
      const peer = 'dev-peer';
      final grant = Object();
      rig.knownDevices.clear();
      rig.groupProofs[peer] = grant;
      await rig.links.onLinksChanged();
      await settle(tester);
      final probe = rig.probes.single.$3;
      expect(rig.links.onProbeReply(probe, peer), isFalse);
      expect(rig.links.awaitingReply(probe, peer), isTrue);
      expect(
        rig.links.onProbeReply(
          probe,
          peer,
          groupProof: grant,
          replyPorts: const LinkPorts(direct: 6767, binary: 1, iroh4: 4242),
        ),
        isTrue,
      );
      final entry = rig.links.replacementFileEntry(peer)!;
      expect(rig.links.isGroupEntry(entry), isTrue);
      expect(rig.links.candidateRoutes(peer), hasLength(2));
      expect(rig.links.freshHostsFor(peer).single.iroh4, 4242);
      rig.now = rig.now.add(const Duration(seconds: 31));
      rig.links.reprobeConfirmed();
      final renewed = rig.probes.last.$3;
      expect(rig.links.awaitingReply(renewed, peer), isTrue);
      rig.groupProofs[peer] = Object();
      expect(rig.links.awaitingReply(renewed, peer), isFalse);
      expect(rig.links.probesInFlight, 0);
      expect(rig.links.onProbeReply(renewed, peer, groupProof: grant), isFalse);
      expect(rig.links.candidateRoutes(peer), isEmpty);
      expect(rig.links.filePortsFor(entry), isNull);
      expect(rig.links.freshHostsFor(peer), isEmpty);
      expect(rig.links.confirmedEntries, isEmpty);
      rig.knownDevices.add(peer);
      expect(rig.links.candidateRoutes(peer), isEmpty);
      expect(rig.links.isConfirmedAddress(peer, entry.address), isFalse);
      expect(rig.links.replacementFileEntry(peer), isNull);
      rig.links.dispose();
    });

    testWidgets('direct cable failover honors port, framing and cooldown', (
      tester,
    ) async {
      final mode = Platform.environment['CONEST_CABLE_CONTACT_FILE_NATIVE'];
      if (mode != null) expect(CablePolicy.hasNativeContactFile, mode == '1');
      const peer = 'dev-peer';
      const first = '169.254.20.2';
      const second = '169.254.20.3';
      const legacy = '169.254.20.4';
      rig.payloadReady = false;
      rig.interfaces.interfaces.add(
        RawInterface(name: 'usb0', index: 8, addresses: ['169.254.10.3']),
      );
      await rig.links.onLinksChanged();
      await settle(tester);
      void prove(String host, int index, int port, {int binary = 1}) {
        rig.now = rig.now.add(const Duration(seconds: 1));
        expect(
          rig.links.observeBeacon(
            deviceId: peer,
            address: host,
            relayPort: 7667,
            ifIndex: index,
          ),
          isTrue,
        );
        expect(
          rig.links.onProbeReply(
            rig.probes.last.$3,
            peer,
            replyPorts: LinkPorts(direct: port, binary: binary),
          ),
          isTrue,
        );
      }

      LinkEntry? fail(String host, int port, {bool binary = true}) =>
          rig.links.afterDirectFailure(
            peer,
            host,
            port,
            binary: binary,
            cooldown: const Duration(seconds: 10),
          );
      prove(first, 7, 6767);
      prove(second, 8, 6868);
      prove(legacy, 8, 6969, binary: 0);
      rig.links.notePorts(peer, {'direct': 7070, 'binary': 1});
      final retry = fail(first, 6767)!;
      expect(retry.address, second);
      expect(rig.links.filePortsFor(retry)?.direct, 6868);
      expect(fail(second, 6868), isNull);
      expect(fail(second, 6868, binary: false)?.address, legacy);
      expect(rig.links.isConfirmedAddress(peer, first), isTrue);
      rig.now = rig.now.add(const Duration(seconds: 11));
      expect(fail(second, 6868)?.address, first);
      rig.knownDevices.clear();
      rig.groupProofs[peer] = Object();
      expect(fail(second, 6868), isNull);
      rig.links.dispose();
    });

    testWidgets('group files can retry a second proven binary cable', (
      tester,
    ) async {
      const peer = 'dev-peer';
      final grant = Object();
      rig.knownDevices.clear();
      rig.groupProofs[peer] = grant;
      rig.payloadReady = false;
      rig.interfaces.interfaces.add(
        RawInterface(name: 'usb0', index: 8, addresses: ['169.254.10.3']),
      );
      await rig.links.onLinksChanged();
      await settle(tester);

      void prove(String host, int index, int port, {int binary = 1}) {
        rig.now = rig.now.add(const Duration(seconds: 1));
        expect(
          rig.links.observeBeacon(
            deviceId: peer,
            address: host,
            relayPort: 7667,
            ifIndex: index,
          ),
          isTrue,
        );
        expect(
          rig.links.onProbeReply(
            rig.probes.last.$3,
            peer,
            groupProof: grant,
            replyPorts: LinkPorts(direct: port, binary: binary),
          ),
          isTrue,
        );
      }

      bool record(GroupCableFileEndpoint ep, {bool success = false}) =>
          rig.links.recordGroupFileOutcome(
            ep,
            generation: 0,
            accepted: success,
            cooldown: const Duration(seconds: 10),
          );
      prove('169.254.20.2', 7, 6767);
      final original = rig.links.groupFileEndpoint(peer)!;
      prove('169.254.20.3', 8, 6868);
      prove('169.254.20.4', 8, 6969, binary: 0);
      final newer = rig.links.groupFileEndpoint(peer)!;
      expect(newer.host, '169.254.20.3');
      expect(newer.port, 6868);
      expect(record(newer), isTrue);
      expect(rig.links.groupFileEndpoint(peer), same(original));
      expect(rig.links.isConfirmedAddress(peer, newer.host), isTrue);
      expect(record(original, success: true), isTrue);
      expect(record(original), isTrue);
      expect(rig.links.groupFileEndpoint(peer), same(original));
      rig.now = rig.now.add(const Duration(seconds: 31));
      expect(rig.links.groupFileEndpoint(peer), same(newer));
      rig.links.reprobeConfirmed();
      final id = rig.probes.lastWhere((row) => row.$2 == newer.host).$3;
      expect(
        rig.links.onProbeReply(
          id,
          peer,
          groupProof: grant,
          replyPorts: const LinkPorts(direct: 6868, binary: 1),
        ),
        isTrue,
      );
      final renewed = rig.links.groupFileEndpoint(peer)!;
      expect(renewed, isNot(same(newer)));
      expect(record(newer), isFalse);
      expect(rig.links.groupFileEndpoint(peer), same(renewed));
      rig.groupProofs[peer] = Object();
      expect(record(renewed), isFalse);
      expect(rig.links.groupFileEndpoint(peer), isNull);
      rig.links.dispose();
    });

    testWidgets('a newer cable probe retires the older port correlation', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      final old = rig.probes.single.$3;
      expect(rig.links.awaitingReply(old, 'dev-peer'), isTrue);
      rig.now = rig.now.add(const Duration(seconds: 30));
      rig.links.observeBeacon(
        deviceId: 'dev-peer',
        address: rig.peer.address,
        relayPort: 7667,
        ifIndex: 7,
      );
      final current = rig.probes.last.$3;
      expect(current, isNot(old));
      expect(rig.links.probesInFlight, 1);
      expect(rig.retired, [(old, 'dev-peer')]);
      expect(rig.links.awaitingReply(old, 'dev-peer'), isFalse);
      expect(
        rig.links.onProbeReply(
          current,
          'dev-peer',
          replyPorts: const LinkPorts(direct: 6767),
        ),
        isTrue,
      );
      expect(
        rig.links.onProbeReply(
          old,
          'dev-peer',
          replyPorts: const LinkPorts(direct: 6868),
        ),
        isFalse,
      );
      expect(rig.links.filePortsFor(rig.confirmed.single)?.direct, 6767);
      rig.links.dispose();
    });

    testWidgets('a fresh beacon requests renewal after proof expiry', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      rig.links.onProbeReply(
        rig.probes.single.$3,
        'dev-peer',
        replyPorts: const LinkPorts(direct: 6767),
      );
      final entry = rig.confirmed.single;
      rig.now = rig.now.add(const Duration(minutes: 11));
      expect(rig.links.filePortsFor(entry), isNull);
      for (var i = 0; i < 32; i++) {
        rig.links.observeBeacon(
          deviceId: 'dev-peer',
          address: rig.peer.address,
          relayPort: 7474,
          ifIndex: 7,
        );
      }
      expect(rig.probes, hasLength(2));
      expect(entry.relayPort, 7667);
      expect(
        rig.links.onProbeReply(
          rig.probes.last.$3,
          'dev-peer',
          replyPorts: const LinkPorts(iroh4: 45678),
        ),
        isTrue,
      );
      expect(rig.withdrawn, [(entry, 6767)]);
      expect(rig.links.filePortsFor(entry)?.direct, isNull);
      expect(rig.links.candidateRoutes('dev-peer'), isNotEmpty);
      rig.links.dispose();
    });

    testWidgets('a disabled or forgotten peer has no runtime cable route', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer');
      expect(rig.links.candidateRoutes('dev-peer'), isNotEmpty);
      rig.enabled = false;
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      expect(rig.links.replyRoutes('dev-peer'), isEmpty);
      expect(rig.links.freshHostsFor('dev-peer'), isEmpty);
      rig.knownDevices.clear();
      rig.enabled = true;
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      expect(rig.links.replyRoutes('dev-peer'), isEmpty);
      expect(rig.links.freshHostsFor('dev-peer'), isEmpty);
      rig.links.dispose();
    });
    testWidgets('forgetting a peer retires proofs and outstanding reprobes', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      rig.links.notePorts('dev-peer', {'direct': 6767});
      expect(
        rig.links.onProbeReply(
          rig.probes.single.$3,
          'dev-peer',
          replyPorts: const LinkPorts(direct: 6767),
        ),
        isTrue,
      );
      final entry = rig.confirmed.single;
      expect(rig.links.replacementFileEntry('dev-peer'), same(entry));
      rig.now = rig.now.add(const Duration(seconds: 31));
      rig.links.reprobeConfirmed();
      final id = rig.probes.last.$3;
      expect(rig.links.probeCurrent(id, 'dev-peer', entry.route), isTrue);
      expect(rig.links.probeCurrent(id, 'dev-peer', entry.udpRoute), isFalse);
      rig.links.forgetDevice('dev-peer');
      expect(rig.retired, [(id, 'dev-peer')]);
      expect(rig.links.probeCurrent(id, 'dev-peer', entry.route), isFalse);
      expect(rig.links.onProbeReply(id, 'dev-peer'), isFalse);
      expect(rig.links.hints.portsFor('dev-peer'), isNull);
      expect(rig.links.filePortsFor(entry), isNull);
      expect(rig.links.replacementFileEntry('dev-peer'), isNull);
      expect(rig.dropped, [entry]);
      rig.links.dispose();
    });

    testWidgets('a reassigned address retires the previous file proof', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      rig.links.onProbeReply(
        rig.probes.single.$3,
        'dev-peer',
        replyPorts: const LinkPorts(direct: 6767),
      );
      rig.now = rig.now.add(const Duration(minutes: 11));
      rig.knownDevices.add('dev-new');
      expect(
        rig.links.observeBeacon(
          deviceId: 'dev-new',
          address: rig.peer.address,
          relayPort: 7669,
          ifIndex: 7,
        ),
        isTrue,
      );
      expect(rig.dropped, [rig.confirmed.single]);
      expect(rig.links.replacementFileEntry('dev-peer'), isNull);
      expect(rig.links.candidateRoutes('dev-new'), isEmpty);
      rig.links.dispose();
    });

    for (final change in ['replug', 'rename', 'addresses']) {
      testWidgets('a confirmed route needs a fresh probe after $change', (
        tester,
      ) async {
        await rig.links.onLinksChanged();
        await settle(tester);
        final old = rig.probes.single.$3;
        expect(rig.links.onProbeReply(old, 'dev-peer'), isTrue);
        expect(rig.links.candidateRoutes('dev-peer'), isNotEmpty);
        if (change == 'replug') {
          rig.interfaces.interfaces = [];
          await rig.links.onLinksChanged();
        }
        rig.interfaces.interfaces = [
          RawInterface(
            name: change == 'rename' ? 'usb0' : 'enp3s0',
            index: 7,
            addresses: [
              rig.me.address,
              if (change == 'addresses') '192.168.22.1',
            ],
          ),
        ];
        await rig.links.onLinksChanged();
        await settle(tester);
        expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
        expect(rig.links.freshHostsFor('dev-peer'), isEmpty);
        expect(rig.dropped.single.deviceId, 'dev-peer');
        expect(rig.networkChanges, change == 'replug' ? 2 : 1);
        expect(rig.probes, hasLength(2));
        expect(rig.links.onProbeReply(old, 'dev-peer'), isFalse);
        expect(rig.links.onProbeReply(rig.probes.last.$3, 'dev-peer'), isTrue);
        expect(rig.links.candidateRoutes('dev-peer'), isNotEmpty);
        rig.links.dispose();
      });
    }

    testWidgets('reconnect frees old probe slots before the next ping', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      for (var i = 1; i <= 4; i++) {
        rig.knownDevices.add('peer$i');
        rig.links.observeBeacon(
          deviceId: 'peer$i',
          address: '169.254.22.$i',
          relayPort: 7667,
          ifIndex: 7,
        );
      }
      expect(rig.links.probesInFlight, 4);
      final old = rig.probes.first.$3;
      final listed = rig.interfaces.interfaces;
      rig.interfaces.interfaces = [];
      await rig.links.onLinksChanged();
      expect(rig.links.probesInFlight, 0);
      rig.interfaces.interfaces = listed;
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.links.pendingProbeIdsForTesting, [rig.probes.last.$3]);
      expect(rig.links.onProbeReply(old, 'dev-peer'), isFalse);
      expect(rig.links.onProbeReply(rig.probes.last.$3, 'dev-peer'), isTrue);
      expect(rig.links.probesInFlight, 0);
      rig.links.dispose();
    });

    testWidgets('a reset during ID creation prevents a pending send', (
      tester,
    ) async {
      rig.beforeId = () {
        rig.beforeId = null;
        rig.links.reset();
      };
      await rig.links.onLinksChanged();
      await settle(tester);
      expect(rig.probes, isEmpty);
      expect(rig.links.probesInFlight, 0);
      rig.links.dispose();
    });
    testWidgets('a reset during reply expiry cannot recreate a route', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      int read = 0;
      rig.beforeClock = () {
        if (++read == 3) {
          rig.beforeClock = null;
          rig.links.reset();
        }
      };
      expect(rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer'), isFalse);
      expect(rig.beforeClock, isNull);
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      rig.links.dispose();
    });

    for (final change in [
      'unplug',
      'replug',
      'rename',
      'port',
      'contact',
      'disable',
    ]) {
      testWidgets('a late answer after $change cannot confirm a route', (
        tester,
      ) async {
        await rig.links.onLinksChanged();
        await settle(tester);
        final id = rig.probes.single.$3;
        final route = rig.links.table.unconfirmedFor('dev-peer').single.route;
        expect(rig.links.probeCurrent(id, 'dev-peer', route), isTrue);
        final listed = rig.interfaces.interfaces;
        switch (change) {
          case 'unplug':
          case 'replug':
            rig.interfaces.interfaces = [];
            await rig.links.onLinksChanged();
            if (change == 'replug') {
              rig.interfaces.interfaces = listed;
              await rig.links.onLinksChanged();
              await settle(tester);
            }
          case 'rename':
            rig.interfaces.interfaces = [
              RawInterface(name: 'usb0', index: 7, addresses: [rig.me.address]),
            ];
            await rig.links.onLinksChanged();
            await settle(tester);
          case 'port':
            rig.links.observeBeacon(
              deviceId: 'dev-peer',
              address: rig.peer.address,
              relayPort: 8866,
              ifIndex: 7,
            );
          case 'contact':
            rig.knownDevices.clear();
          case 'disable':
            rig.enabled = false;
        }
        expect(rig.links.probeCurrent(id, 'dev-peer', route), isFalse);
        expect(rig.links.onProbeReply(id, 'dev-peer'), isFalse);
        expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
        expect(rig.confirmed, isEmpty);
        rig.links.dispose();
      });
    }
    testWidgets('an unchanged interface can recover an evicted candidate', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      final id = rig.probes.single.$3;
      rig.links.table.evict('dev-peer', rig.peer.address);
      await rig.links.onLinksChanged();
      expect(rig.links.onProbeReply(id, 'dev-peer'), isTrue);
      expect(rig.confirmed.single.relayPort, 7667);
      rig.links.dispose();
    });
  });
  group('the probe', () {
    testWidgets('its authenticated answer confirms the entry; a wrong id or '
        'an unknown probe does not', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      final probeId = rig.probes.single.$3;
      expect(rig.links.onProbeReply('probe-other', 'dev-peer'), isFalse);
      expect(rig.links.onProbeReply(probeId, 'dev-someone-else'), isFalse);
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      expect(rig.links.onProbeReply(probeId, 'dev-peer'), isTrue);
      expect(rig.confirmed.single.address, '169.254.20.2');
      expect(rig.links.candidateRoutes('dev-peer').first.host, '169.254.20.2');
      // The same answer twice confirms nothing more.
      expect(rig.links.onProbeReply(probeId, 'dev-peer'), isFalse);
      expect(rig.confirmed, hasLength(1));
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('one probe per entry in 30 s, and at most 4 in flight', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.probes, hasLength(1));
      rig.links.observeBeacon(
        deviceId: 'dev-peer',
        address: '169.254.20.2',
        relayPort: 7667,
        ifIndex: 7,
      );
      expect(rig.probes, hasLength(1));
      rig.now = rig.now.add(const Duration(seconds: 31));
      rig.links.observeBeacon(
        deviceId: 'dev-peer',
        address: '169.254.20.2',
        relayPort: 7667,
        ifIndex: 7,
      );
      expect(rig.probes, hasLength(2));
      // Many forged entries: at most 4 probes wait for an answer at once.
      rig.probeAnswer = true;
      for (final id in ['a', 'b', 'c', 'd', 'e', 'f']) {
        rig.knownDevices.add('dev-$id');
      }
      var forged = 0;
      for (final id in ['a', 'b', 'c', 'd', 'e', 'f']) {
        rig.links.observeBeacon(
          deviceId: 'dev-$id',
          address: '169.254.30.${forged++}',
          relayPort: 7667,
          ifIndex: 7,
        );
      }
      expect(rig.links.probesInFlight, lessThanOrEqualTo(4));
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('a probe that could not be sent frees its place, an '
        'unanswered one does after 60 s', (tester) async {
      rig.probeAnswer = false;
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.links.probesInFlight, 0);
      rig.probeAnswer = true;
      rig.now = rig.now.add(const Duration(seconds: 31));
      rig.links.observeBeacon(
        deviceId: 'dev-peer',
        address: '169.254.20.2',
        relayPort: 7667,
        ifIndex: 7,
      );
      expect(rig.links.probesInFlight, 1);
      rig.now = rig.now.add(const Duration(seconds: 61));
      expect(rig.links.probesInFlight, 0);
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('an unconfirmed entry is no candidate route, a hint or a '
        'fresh host; a confirmed one is all three', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      expect(rig.links.freshHostsFor('dev-peer'), isEmpty);
      rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer');
      expect(rig.links.candidateRoutes('dev-peer'), isNotEmpty);
      expect(rig.links.freshHostsFor('dev-peer').single.host, '169.254.20.2');
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('a forged flood never pushes the confirmed entry out', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer');
      for (var i = 0; i < 80; i++) {
        rig.links.observeBeacon(
          deviceId: 'dev-peer',
          address: '169.254.99.$i',
          relayPort: 7667,
          ifIndex: 7,
        );
        rig.now = rig.now.add(const Duration(seconds: 1));
      }
      expect(
        rig.links.table.confirmedFor('dev-peer').single.address,
        '169.254.20.2',
      );
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('fresh hosts need a sign of life in the last 10 minutes, '
        'from a beacon, a delivery or a healthy route', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer');
      List<FreshHost> skewed() => rig.links.freshHostsFor(
        'dev-peer',
        healthyAt: (_) => rig.now.add(const Duration(seconds: 1)),
      );
      expect(skewed().single.at, rig.now);
      rig.now = rig.now.add(const Duration(minutes: 11));
      expect(rig.links.freshHostsFor('dev-peer'), isEmpty);
      expect(skewed(), isEmpty);
      // The route answered a health check a minute ago.
      expect(
        rig.links
            .freshHostsFor(
              'dev-peer',
              healthyAt: (route) =>
                  rig.now.subtract(const Duration(minutes: 1)),
            )
            .single
            .host,
        '169.254.20.2',
      );
      rig.links.touch('dev-peer', '169.254.20.2');
      expect(rig.links.freshHostsFor('dev-peer'), hasLength(1));
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });
  });

  group('a link goes', () {
    testWidgets('its entries go, the owner hears of them, and Iroh is told '
        'the network changed', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer');
      await tester.pump(const Duration(seconds: 6));
      rig.interfaces.interfaces = [];
      await rig.links.onLinksChanged();
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      expect(rig.dropped.map((e) => e.deviceId), ['dev-peer']);
      expect(rig.networkChanges, 1);
      // Nothing is told when nothing vanished.
      await rig.links.onLinksChanged();
      expect(rig.networkChanges, 1);
      rig.links.dispose();
    });

    testWidgets('one cable of two goes: only its entries', (tester) async {
      rig.interfaces.interfaces = [
        RawInterface(name: 'enp3s0', index: 7, addresses: ['169.254.10.1']),
        RawInterface(name: 'usb0', index: 9, addresses: ['169.254.10.1']),
      ];
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      rig.links.table.confirm(
        deviceId: 'dev-peer',
        ifIndex: 7,
        ifName: 'enp3s0',
        address: '169.254.20.2',
        relayPort: 7667,
      );
      rig.links.table.confirm(
        deviceId: 'dev-peer',
        ifIndex: 9,
        ifName: 'usb0',
        address: '192.168.42.129',
        relayPort: 7667,
      );
      rig.interfaces.interfaces = [
        RawInterface(name: 'usb0', index: 9, addresses: ['169.254.10.1']),
      ];
      await rig.links.onLinksChanged();
      expect(rig.links.table.confirmedFor('dev-peer').single.ifIndex, 9);
      expect(rig.dropped.single.ifIndex, 7);
      rig.links.dispose();
    });
  });

  group('first contact', () {
    testWidgets('pingNow pings the cable links already there, at most once '
        'in 10 s', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      final opened = rig.pingSocketsOpened;
      await rig.links.pingNow();
      await tester.pump(const Duration(seconds: 6));
      expect(rig.pingSocketsOpened, opened + 1);
      await rig.links.pingNow();
      await tester.pump(const Duration(seconds: 6));
      expect(rig.pingSocketsOpened, opened + 1);
      rig.now = rig.now.add(const Duration(seconds: 11));
      await rig.links.pingNow();
      await tester.pump(const Duration(seconds: 6));
      expect(rig.pingSocketsOpened, opened + 2);
      rig.links.dispose();
    });
  });

  group('dispose and reset', () {
    testWidgets('dispose closes ping sockets and leaves no timer; stray '
        'datagrams and events afterwards do nothing', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      expect(rig.me.openSockets, 1);
      rig.links.dispose();
      expect(rig.me.openSockets, 0);
      rig.links.note(LinkEventSource.monitor);
      expect(
        rig.links.observeBeacon(
          deviceId: 'dev-peer',
          address: '169.254.20.2',
          relayPort: 7667,
          ifIndex: 7,
        ),
        isFalse,
      );
      await tester.pump(const Duration(seconds: 2));
      // No pending timer is left, or the framework fails this test.
    });

    testWidgets('reset forgets entries, probes and ports but keeps working', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer');
      rig.links.notePorts('dev-peer', {'iroh4': 4000});
      await tester.pump(const Duration(seconds: 6));
      rig.links.reset();
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      expect(rig.links.hints.portsFor('dev-peer'), isNull);
      expect(rig.links.probesInFlight, 0);
      rig.links.dispose();
    });
  });

  group('switched off', () {
    testWidgets('nothing is listed, pinged, noted or probed while the '
        'setting is off', (tester) async {
      // The link is known (the setting was on), then it is switched off.
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      rig.probes.clear();
      final listings = rig.interfaces.calls;
      final opened = rig.pingSocketsOpened;
      rig.enabled = false;
      await rig.links.onLinksChanged();
      await rig.links.pingNow();
      await tester.pump(const Duration(seconds: 1));
      expect(rig.interfaces.calls, listings);
      expect(rig.pingSocketsOpened, opened);
      expect(
        rig.links.observeBeacon(
          deviceId: 'dev-peer',
          address: '169.254.20.77',
          relayPort: 7667,
          ifIndex: 7,
        ),
        isFalse,
      );
      expect(rig.probes, isEmpty);
      rig.links.dispose();
    });
  });

  group('a route that keeps failing', () {
    PeerEndpoint route(String host) =>
        PeerEndpoint(kind: PeerRouteKind.lan, host: host, port: 7667);

    Future<void> confirmPeer(WidgetTester tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      rig.links.onProbeReply(rig.probes.first.$3, 'dev-peer');
      await tester.pump(const Duration(seconds: 6));
    }

    testWidgets('is evicted after three failures in a row, and the link is '
        'looked at again', (tester) async {
      await confirmPeer(tester);
      final opened = rig.pingSocketsOpened;
      rig.links.noteRouteOutcome(route('169.254.20.2'), false);
      rig.links.noteRouteOutcome(route('169.254.20.2'), false);
      expect(rig.links.candidateRoutes('dev-peer'), isNotEmpty);
      rig.links.noteRouteOutcome(route('169.254.20.2'), false);
      expect(rig.links.candidateRoutes('dev-peer'), isEmpty);
      expect(rig.dropped.map((e) => e.address), ['169.254.20.2']);
      await tester.pump(const Duration(seconds: 6));
      expect(rig.pingSocketsOpened, opened + 1);
      rig.links.dispose();
    });

    testWidgets('a success in between starts the count again; other routes '
        'are none of its business', (tester) async {
      await confirmPeer(tester);
      rig.links.noteRouteOutcome(route('169.254.20.2'), false);
      rig.links.noteRouteOutcome(route('169.254.20.2'), false);
      rig.links.noteRouteOutcome(route('169.254.20.2'), true);
      rig.links.noteRouteOutcome(route('169.254.20.2'), false);
      rig.links.noteRouteOutcome(route('169.254.20.2'), false);
      for (var i = 0; i < 10; i++) {
        rig.links.noteRouteOutcome(route('192.168.1.9'), false);
      }
      expect(rig.links.candidateRoutes('dev-peer'), isNotEmpty);
      expect(rig.dropped, isEmpty);
      rig.links.dispose();
    });
  });

  group('Iroh hints', () {
    testWidgets('each cable keeps the Iroh port its own probe proved', (
      tester,
    ) async {
      final listed = rig.interfaces.interfaces;
      rig.interfaces.interfaces = [
        ...listed,
        const RawInterface(name: 'usb0', index: 8, addresses: ['192.168.42.1']),
      ];
      await rig.links.onLinksChanged();
      await settle(tester);
      rig.links.onProbeReply(
        rig.probes.single.$3,
        'dev-peer',
        replyPorts: const LinkPorts(iroh4: 41234),
      );
      rig.now = rig.now.add(const Duration(seconds: 1));
      rig.links.observeBeacon(
        deviceId: 'dev-peer',
        address: '192.168.42.2',
        relayPort: 7667,
        ifIndex: 8,
      );
      rig.links.onProbeReply(
        rig.probes.last.$3,
        'dev-peer',
        replyPorts: const LinkPorts(iroh4: 42345),
      );
      rig.links.notePorts('dev-peer', {'iroh4': 43456});
      List<String> dial() => rig.links.irohHints(
        deviceId: 'dev-peer',
        stored: const [],
        lanHints: [
          const PeerEndpoint(
            kind: PeerRouteKind.lan,
            host: '169.254.20.2',
            port: 7667,
          ),
          const PeerEndpoint(
            kind: PeerRouteKind.lan,
            host: '192.168.77.1',
            port: 7667,
          ),
        ],
        healthOf: (route) => PeerRouteHealth(
          route: route,
          available: true,
          latency: null,
          checkedAt: rig.now.add(const Duration(seconds: 1)),
        ),
      );
      expect(dial(), ['192.168.42.2:42345', '169.254.20.2:41234']);
      rig.interfaces.interfaces = listed;
      await rig.links.onLinksChanged();
      expect(dial(), ['169.254.20.2:41234']);
      rig.links.dispose();
    });
    testWidgets('a confirmed cable host and a healthy LAN host come first, '
        'with the ports the contact told us', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(milliseconds: 50));
      rig.links.onProbeReply(rig.probes.first.$3, 'dev-peer');
      await tester.pump(const Duration(seconds: 6));
      rig.links.notePorts('dev-peer', {'iroh4': 41000, 'junk': 1});
      PeerRouteHealth health(PeerEndpoint route, {required bool ok}) =>
          PeerRouteHealth(
            route: route,
            available: ok,
            latency: null,
            checkedAt: rig.now.subtract(const Duration(minutes: 1)),
          );
      final lanOk = PeerEndpoint(
        kind: PeerRouteKind.lan,
        host: '192.168.7.7',
        port: 7667,
      );
      final lanDown = PeerEndpoint(
        kind: PeerRouteKind.lan,
        host: '192.168.7.8',
        port: 7667,
      );
      final hints = rig.links.irohHints(
        deviceId: 'dev-peer',
        stored: [
          PeerEndpoint(
            kind: PeerRouteKind.directInternet,
            host: '203.0.113.9',
            port: 5000,
            protocol: PeerRouteProtocol.udp,
          ),
        ],
        lanHints: [lanOk, lanDown],
        healthOf: (route) => route.host == '192.168.7.7'
            ? health(route, ok: true)
            : health(route, ok: false),
      );
      expect(hints.last, '203.0.113.9:5000');
      expect(hints.take(2).toSet(), {
        '169.254.20.2:41000',
        '192.168.7.7:41000',
      });
      expect(hints, hasLength(3));
      rig.links.dispose();
    });

    testWidgets('a LAN host not checked in the last 10 minutes is not fresh', (
      tester,
    ) async {
      rig.links.notePorts('dev-peer', {'iroh4': 41000});
      final hints = rig.links.irohHints(
        deviceId: 'dev-peer',
        stored: const [],
        lanHints: [
          PeerEndpoint(
            kind: PeerRouteKind.lan,
            host: '192.168.7.7',
            port: 7667,
          ),
        ],
        healthOf: (route) => PeerRouteHealth(
          route: route,
          available: true,
          latency: null,
          checkedAt: rig.now.subtract(const Duration(minutes: 11)),
        ),
      );
      expect(hints, isEmpty);
      rig.links.dispose();
    });
  });

  group('own addresses', () {
    testWidgets('are those of the listed links, and a request to list again '
        'is limited', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      expect(rig.links.ownsAddress('169.254.10.1'), isTrue);
      expect(rig.links.ownsAddress('169.254.20.2'), isFalse);
      expect(rig.links.ownsAddress('not an address'), isFalse);
      final before = rig.interfaces.calls;
      rig.links.requestRelist();
      rig.links.requestRelist();
      await tester.pump(const Duration(seconds: 1));
      expect(rig.interfaces.calls, before + 1);
      rig.interfaces.interfaces = [
        RawInterface(name: 'enp3s0', index: 7, addresses: ['169.254.10.9']),
      ];
      rig.now = rig.now.add(const Duration(seconds: 11));
      rig.links.requestRelist();
      await tester.pump(const Duration(seconds: 1));
      expect(rig.links.ownsAddress('169.254.10.9'), isTrue);
      expect(rig.links.ownsAddress('169.254.10.1'), isFalse);
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });
  });

  group('probes that found no room', () {
    testWidgets('the oldest expiry releases a slot without another event', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      final first = rig.probes.single.$3;
      rig.now = rig.now.add(const Duration(seconds: 10));
      for (var i = 1; i <= 4; i++) {
        rig.knownDevices.add('dev-$i');
        rig.links.observeBeacon(
          deviceId: 'dev-$i',
          address: '169.254.40.$i',
          relayPort: 7667,
          ifIndex: 7,
        );
      }
      expect(rig.probes, hasLength(4));
      rig.now = rig.now.add(const Duration(seconds: 50));
      await tester.pump(const Duration(seconds: 50));
      expect(rig.probes.last.$1, 'dev-4');
      expect(rig.links.probesInFlight, 4);
      expect(rig.retired, [(first, 'dev-peer')]);
      expect(rig.links.onProbeReply(first, 'dev-peer'), isFalse);
      rig.links.dispose();
    });

    testWidgets('a confirmed route can queue a new proof after a change', (
      tester,
    ) async {
      await rig.links.onLinksChanged();
      await settle(tester);
      rig.links.onProbeReply(rig.probes.single.$3, 'dev-peer');
      rig.now = rig.now.add(const Duration(seconds: 31));
      for (var i = 1; i <= 4; i++) {
        rig.knownDevices.add('dev-$i');
        rig.links.observeBeacon(
          deviceId: 'dev-$i',
          address: '169.254.40.$i',
          relayPort: 7667,
          ifIndex: 7,
        );
      }
      rig.links.reprobeConfirmed();
      expect(rig.probes, hasLength(5));
      rig.links.onProbeReply(rig.probes[1].$3, 'dev-1');
      expect(rig.probes, hasLength(6));
      expect(rig.probes.last.$1, 'dev-peer');
      final id = rig.probes.last.$3;
      for (var i = 0; i < 3; i++) {
        rig.links.noteRouteOutcome(rig.confirmed.first.route, false);
      }
      expect(rig.retired, [(id, 'dev-peer')]);
      expect(rig.links.onProbeReply(id, 'dev-peer'), isFalse);
      rig.links.dispose();
    });

    testWidgets('wait and go when an answer frees a place', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      rig.probes.clear();
      for (final id in ['a', 'b', 'c', 'd', 'e', 'f']) {
        rig.knownDevices.add('dev-$id');
      }
      var forged = 0;
      for (final id in ['a', 'b', 'c', 'd', 'e', 'f']) {
        rig.links.observeBeacon(
          deviceId: 'dev-$id',
          address: '169.254.40.${forged++}',
          relayPort: 7667,
          ifIndex: 7,
        );
      }
      expect(rig.probes, hasLength(4));
      expect(rig.links.probesInFlight, 4);
      // One answer frees a place: a waiting one is asked now.
      rig.links.onProbeReply(rig.probes.first.$3, rig.probes.first.$1);
      expect(rig.probes, hasLength(5));
      expect(rig.links.probesInFlight, 4);
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('a probe that could not be sent frees its place for the '
        'next', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      rig.probes.clear();
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        rig.knownDevices.add('dev-$id');
      }
      rig.probeAnswer = false;
      var forged = 0;
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        rig.links.observeBeacon(
          deviceId: 'dev-$id',
          address: '169.254.41.${forged++}',
          relayPort: 7667,
          ifIndex: 7,
        );
      }
      await tester.pump(const Duration(milliseconds: 50));
      // Every send failed: each place was freed in turn, so all five were
      // tried, not only the first four.
      expect(rig.probes, hasLength(5));
      expect(rig.links.probesInFlight, 0);
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });

    testWidgets('are not kept for ever: an entry that is gone when a place '
        'frees is skipped', (tester) async {
      await rig.links.onLinksChanged();
      await tester.pump(const Duration(seconds: 6));
      rig.probes.clear();
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        rig.knownDevices.add('dev-$id');
      }
      var forged = 0;
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        rig.links.observeBeacon(
          deviceId: 'dev-$id',
          address: '169.254.42.${forged++}',
          relayPort: 7667,
          ifIndex: 7,
        );
      }
      expect(rig.probes, hasLength(4));
      // The fifth waits; its entry goes (its route failed, say) before a
      // place is free: nobody is asked for it.
      rig.links.table.evict('dev-e', '169.254.42.4');
      rig.links.onProbeReply(rig.probes.first.$3, rig.probes.first.$1);
      expect(rig.probes, hasLength(4));
      await tester.pump(const Duration(seconds: 6));
      rig.links.dispose();
    });
  });
}

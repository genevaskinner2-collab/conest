part of '../messenger_controller.dart';

extension _CableController on MessengerController {
  CableLinks? _createCableLinks() {
    final environment = _cableLinkEnvironment;
    if (environment == null || kIsWeb) return null;
    final links = CableLinks(
      now: _now,
      interfaceSource: environment.interfaceSource,
      ipv6: environment.ipv6
          ? CableV6(
              port: () => _localRelayNode.port ?? 0,
              enabled: () => _cableLinksActive,
              accept: _localRelayNode.acceptCableSocket,
              payload: _sealedCableDiscovery,
              receive: (data, index, active) => _onPairingBeaconDatagram(
                data,
                viaLink: index,
                active: active,
              ),
            )
          : null,
      pingSockets: environment.pingSockets,
      androidFallback: environment.androidFallback,
      pingListens: environment.pingListens,
      enabled: () => _cableLinksActive,
      isKnownDevice: _isCableContact,
      buildPing: _cablePingPayloads,
      feedBeacon: (datagram, ifIndex) =>
          _onPairingBeaconDatagram(datagram, viaLink: ifIndex),
      sendProbe: _sendCableProbe,
      newProbeId: () => _randomId('cable'),
      onProbeRetired: (id, device) {
        _pendingRouteUpdateProbes.remove(
          _pendingRouteUpdateProbeKey(device, id),
        );
      },
      onConfirmed: _onCableLinkConfirmed,
      onDropped: _onCableLinksDropped,
      onFilePortWithdrawn: (entry, port) {
        final selected = _peerLanDirect[entry.deviceId];
        if (selected?.host == entry.address && selected?.port == port) {
          _onCableLinksDropped([entry]);
        }
      },
      networkChanged: _cableNetworkChanged,
      log: appendDebugLog,
    );
    links.watcher.setForeground(_appInForeground);
    return links;
  }

  /// Cable links run while the setting is on, LAN is on, and Conest is
  /// neither dormant nor asleep (cold mode).
  bool get _cableLinksActive {
    final connectivity = _snapshot.identity?.connectivity;
    return !_disposed &&
        conestActive &&
        connectivity != null &&
        connectivity.lanEnabled &&
        connectivity.cableLinksEnabled &&
        !_cold.isCold(TransportKind.lan.name);
  }

  /// Only contacts count: the probe is a route update, which carries this
  /// device's invite, and a group member who is no contact must not get it.
  bool _isCableContact(String deviceId) {
    if (deviceId == _snapshot.identity?.deviceId) return false;
    final contact = _contactByDeviceId(deviceId);
    return contact != null && contact.canSendOutbound;
  }

  Future<Uint8List?> _sealedCableDiscovery(bool reply) async {
    final me = _snapshot.identity;
    final port = _localRelayNode.port;
    if (me == null || port == null || !_cableLinksActive) return null;
    return LanBeaconCodec.seal({
      'app': 'conest',
      'kind': reply ? 'pairing_route' : 'pairing_ping',
      'version': reply ? 2 : 1,
      'deviceId': me.deviceId,
      'relayPort': port,
    });
  }

  /// A cable ping: the old discovery ping, with the relay port added so the
  /// answer can come back to this device.
  Future<List<Uint8List>> _cablePingPayloads() async {
    final me = _snapshot.identity;
    if (me == null || !_localRelayNode.isRunning) return const <Uint8List>[];
    return _beaconPayloads({
      'app': 'conest',
      'kind': 'pairing_ping',
      'version': 1,
      'deviceId': me.deviceId,
      'relayPort': me.localRelayPort,
    });
  }

  /// One route update to the contact, over this address alone, asking for
  /// an answer. Not sent to anyone else.
  Future<bool> _sendCableProbe(LinkEntry entry, String probeId) async {
    final contact = _contactByDeviceId(entry.deviceId);
    if (contact == null) return false;
    return _sendRouteUpdate(
      contact,
      requestReply: true,
      reason: 'cable_probe',
      routes: [entry.route],
      probeId: probeId,
    );
  }

  /// Whether [address] (named inside a cable probe) is one of this device's
  /// own: only then is the probe's answer a proof for the address it went
  /// to. A listing that is behind (a cable just plugged in) is asked to
  /// catch up, and the next probe is answered.
  bool _ownsProbedAddress(Object? address) {
    if (address is! String || _cable == null) return false;
    if (_cable!.ownsAddress(address) ||
        (_snapshot.identity?.lanAddresses.contains(address) ?? false)) {
      return true;
    }
    _cable!.requestRelist();
    return false;
  }

  /// Whether [host] (IPv4) shares a /24 with an address of this device: on
  /// the network, a cable or tethering link included.
  bool _isOnOwnSubnet(String host) {
    final a = InternetAddress.tryParse(host)?.rawAddress;
    if (a == null || a.length != 4) return false;
    return [
      ..._localLanAddressesCache,
      ...?_snapshot.identity?.lanAddresses,
      ...?_cable?.ownV4Addresses,
    ].any((local) {
      final b = InternetAddress.tryParse(local)?.rawAddress;
      return b?.length == 4 && a[0] == b![0] && a[1] == b[1] && a[2] == b[2];
    });
  }

  /// The contact proved itself at [entry]: files can go over the cable.
  void _onCableLinkConfirmed(LinkEntry entry) {
    // The answer just came by this route: delivery tries it before it waits
    // for an Iroh dial that offline would only time out.
    _routeHealthTracker.recordSuccess(
      entry.route,
      fetch: false,
      latency: const Duration(milliseconds: 5),
    );
    _seedCableLanDirect(entry);
    _flushContactSoon(entry.deviceId);
  }

  /// The cable as the LAN-direct file endpoint of the contact, unless it
  /// already has one on a network of ours (one on another private network,
  /// which we cannot reach, does not count).
  void _seedCableLanDirect(LinkEntry entry, {bool resume = true}) {
    final ports = _cable?.filePortsFor(entry);
    final direct = ports?.direct;
    if (entry.address.contains('%') &&
        (direct == null ||
            _cable?.allowsScopedFile(entry.address, direct) != true)) {
      return;
    }
    final existing = _peerLanDirect[entry.deviceId];
    final usable = existing != null && _lanDirectEndpointUsable(existing);
    final sameHost = existing?.host == entry.address;
    final action = CablePolicy.endpoint(
      direct: direct != null,
      sameHost: sameHost,
      sameProtocol:
          existing != null &&
          existing.port == direct &&
          existing.binaryBlockVersion == (ports?.binary ?? 0),
      usable: usable,
      local:
          usable &&
          !sameHost &&
          !isLinkScopedHost(existing.host) &&
          _isOnOwnSubnet(existing.host),
    );
    if (action == CableEndpoint.renew && existing != null) {
      existing.cachedAt = DateTime.now().toUtc();
      return;
    }
    if (action == CableEndpoint.install && direct != null) {
      _peerLanDirect[entry.deviceId] = LanDirectEndpoint(
        host: entry.address,
        port: direct,
        cachedAt: DateTime.now().toUtc(),
        binaryBlockVersion: ports?.binary ?? 0,
      );
      appendDebugLog(
        'Cable LAN-direct endpoint for ${entry.deviceId}: '
        '${entry.address}:$direct.',
      );
      if (resume) _resumeTransfersForLanEndpoint(entry.deviceId);
    }
  }

  /// A cable went (or its route kept failing): what was seeded from it
  /// goes, and a transfer that only had it waits for another way.
  void _onCableLinksDropped(List<LinkEntry> removed) {
    final affected = <String>{};
    for (final entry in removed) {
      if (!entry.confirmed) continue;
      final direct = _lanDirectChannel;
      if (direct is HttpLanDirectChannel && entry.address.contains('%')) {
        direct.retireCableHost(entry.address);
      }
      final endpoint = _peerLanDirect[entry.deviceId];
      if (endpoint != null && endpoint.host == entry.address) {
        _peerLanDirect.remove(entry.deviceId);
        affected.add(entry.deviceId);
      }
    }
    if (affected.isEmpty) return;
    for (final id in affected) {
      _blockStripers.remove(id)?.resetRoutes();
      final replacement = _cable?.replacementFileEntry(id);
      if (replacement != null) _seedCableLanDirect(replacement);
    }
    for (final state in _outboundAttachments.values.where(
      (entry) => entry.requiresLan && affected.contains(entry.peerDeviceId),
    )) {
      final peer = _contactByDeviceId(state.peerDeviceId);
      if (peer == null ||
          (state.lanOnly
              ? !_hasUsableLanDirectEndpoint(state.peerDeviceId)
              : !_hasUsableLargeDirectTransport(peer))) {
        _setTransferSessionState(
          state.descriptor.id,
          TransferState.waitingForLan,
          error: 'Waiting for a direct route after the cable was removed.',
        );
      }
    }
  }

  Future<void> _cableNetworkChanged() async {
    final iroh = _transportRegistry?.adapterFor(TransportKind.iroh);
    if (_disposed || iroh is! IrohTransportAdapter) return;
    // The link watcher can process a second removal while Iroh is busy.
    iroh.noteNetworkChange((error) {
      if (!_disposed &&
          identical(iroh, _transportRegistry?.adapterFor(TransportKind.iroh))) {
        appendDebugLog('Iroh network change not applied: ${error.runtimeType}');
      }
    });
  }

  /// A connectivity change forgot every LAN-direct endpoint; the cables the
  /// contacts proved themselves on are still there. Seeded again at once, and
  /// each is asked again (an answer renews its route health).
  void _reseedCableLanDirect() {
    final cable = _cable;
    if (cable == null) return;
    for (final entry in cable.confirmedEntries) {
      // The connectivity pass refills each active window once afterwards.
      _seedCableLanDirect(entry, resume: false);
    }
    cable.reprobeConfirmed();
  }

  /// Turns the whole thing on or off with the setting, LAN and cold mode.
  void _syncCableLinks() {
    final cable = _cable;
    if (cable == null || _disposed) return;
    final active = _cableLinksActive;
    cable.watcher.setEnabled(active);
    if (active) {
      cable.note(LinkEventSource.manual);
    } else {
      cable.reset();
    }
  }

  /// The ports this device tells its contacts, inside an encrypted route
  /// update: Iroh's two (they change at every start) and the LAN-direct
  /// file server's.
  Map<String, dynamic> _linkPortsPayload() {
    if (_cable == null || !_cableLinksActive) return const {};
    final adapter = _transportRegistry?.adapterFor(TransportKind.iroh);
    final addresses = adapter is IrohTransportAdapter
        ? adapter.status?.directAddresses ?? const <String>[]
        : const <String>[];
    // The port of a private or link-local address is the one Iroh listens
    // on; a public IPv4 address Iroh learned from a server is where a NAT
    // showed it, with a port of the NAT's own.
    int? irohPort({required bool v6}) {
      for (final value in addresses) {
        final parsed = _parseIrohSocketAddress(value);
        final address = parsed == null
            ? null
            : InternetAddress.tryParse(parsed.host);
        if (parsed != null &&
            address != null &&
            (address.type == InternetAddressType.IPv6) == v6 &&
            (v6 || isLanDiscoveryAddress(parsed.host))) {
          return parsed.port;
        }
      }
      return null;
    }

    final direct =
        _localRelayNode.attachmentIngressPort ?? _lanDirectChannel?.localPort;
    final ports = LinkPorts(
      iroh4: irohPort(v6: false),
      iroh6: irohPort(v6: true),
      direct: direct,
      binary: direct == null
          ? null
          : (_lanDirectChannel is BinaryLanDirectChannel ? 1 : 0),
    );
    return ports.isEmpty ? const {} : {'linkPorts': ports.toJson()};
  }
}

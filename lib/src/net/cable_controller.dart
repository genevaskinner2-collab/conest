part of '../messenger_controller.dart';

final class _MountedCableFile {
  _MountedCableFile(this.entry);
  final LinkEntry entry;
  bool interrupted = false;
}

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
      contactAuthority: _cableContactAuthority,
      groupAuthority: _groupCableProof,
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
    final policy = connectivity?.policyFor(TransportKind.lan);
    return !_disposed &&
        conestActive &&
        connectivity != null &&
        (policy == TransportPolicy.automatic ||
            policy == TransportPolicy.preferred) &&
        connectivity.cableLinksEnabled &&
        !_cold.isCold(TransportKind.lan.name);
  }

  /// Withdraw the old port and every outstanding challenge in the same
  /// settings turn. Re-enabling a route requires a fresh proof.
  void _reviewCablePermissions({String? peerId}) {
    final links = _cable;
    if (links == null || _disposed) return;
    if (!_cableLinksActive) {
      links.reset();
    } else if (peerId != null &&
        !_isCableContact(peerId) &&
        _groupCableProof(peerId) == null) {
      links.forgetDevice(peerId);
    }
  }

  /// Only contacts count: the probe is a route update, which carries this
  /// device's invite, and a group member who is no contact must not get it.
  bool _isCableContact(String deviceId) {
    final me = _snapshot.identity;
    if (me == null || deviceId == me.deviceId) return false;
    final contact =
        _indexedContactByDeviceId(deviceId) ?? _contactByDeviceId(deviceId);
    if (contact == null ||
        !contact.canSendOutbound ||
        contact.accountKeysDiffer ||
        contact.unverifiedPublicKeyBase64 != null ||
        !_effectiveTransports(contact).lan) {
      return false;
    }
    final policy = contact.routing.effectivePolicy(
      TransportKind.lan,
      me.connectivity,
    );
    return policy == TransportPolicy.automatic ||
        policy == TransportPolicy.preferred;
  }

  static final _pairings = Expando<({Object owner, Object grant})>();

  /// New profile and contact rows can reuse an address and both keys.
  /// Keep only the pairing fields, never an old routing or profile object.
  Object? _cableContactAuthority(String deviceId) {
    final peer = _relayContact(deviceId);
    if (peer == null) return null;
    final owner = _contactApprovalGeneration;
    final cached = _pairings[peer];
    if (cached != null && identical(cached.owner, owner)) return cached.grant;
    final grant = (
      owner,
      peer.accountId,
      peer.publicKeyBase64,
      peer.signingPublicKeyBase64,
      peer.ownDevice,
      peer.accountKeyBase64,
      peer.accountAnchorDeviceId,
      peer.trustedAt,
      peer.revivedAt,
    );
    _pairings[peer] = (owner: owner, grant: grant);
    return grant;
  }

  bool _cableRouteCurrent(PeerEndpoint route, String recipientDeviceId) =>
      route.kind != PeerRouteKind.lan ||
      CableLinks.routeCurrent(_cable, route, recipientDeviceId);

  static final _mountedCableFiles = Expando<_MountedCableFile>();

  bool _cableFileCurrent(LanDirectEndpoint endpoint) {
    final binding = _mountedCableFiles[endpoint];
    if (binding == null) return true;
    final entry = binding.entry;
    final links = _cable;
    if (links == null || links.isGroupEntry(entry)) return false;
    final ports = links.filePortsFor(entry, mounted: true);
    final current =
        ports != null &&
        entry.address == endpoint.host &&
        ports.direct == endpoint.port &&
        (ports.binary ?? 0) == endpoint.binaryBlockVersion;
    if (!current) binding.interrupted = true;
    return current;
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
    if (contact == null || !contact.canSendOutbound) {
      final proof = _groupCableProof(entry.deviceId);
      if (proof == null) return false;
      return _sendGroupCableProbe(proof, probeId, entry.route, reply: false);
    }
    final owner = _contactApprovalGeneration;
    bool current() {
      final live =
          _indexedContactByDeviceId(entry.deviceId) ??
          _contactByDeviceId(entry.deviceId);
      return _cableLinksActive &&
          identical(owner, _contactApprovalGeneration) &&
          live != null &&
          contact.sameRecipientAs(live) &&
          _isCableContact(entry.deviceId);
    }

    if (!current()) return false;
    return _sendRouteUpdate(
      contact,
      stillCurrent: current,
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
      latency: _cable?.probeElapsed(entry),
    );
    if (_cable?.isGroupEntry(entry) != true) {
      _seedCableLanDirect(entry);
      _flushContactSoon(entry.deviceId);
    }
    if (_groupFileSessions.isNotEmpty) _groupCableChanged(entry);
  }

  /// The cable as the LAN-direct file endpoint of the contact, unless it
  /// already has one on a network of ours (one on another private network,
  /// which we cannot reach, does not count).
  void _seedCableLanDirect(LinkEntry entry, {bool resume = true}) {
    if (_cable?.isGroupEntry(entry) == true) return;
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
      // An authenticated proof, unlike a repeated offer hint, retires
      // a reachability probe started against the previous endpoint.
      existing.successGeneration++;
      // The same address and port may already have arrived as a LAN
      // hint. Once this interface proves them, the endpoint must follow
      // that proof's lifetime even when no object replacement is needed.
      final binding = _mountedCableFiles[existing] ??= _MountedCableFile(entry);
      if (binding.interrupted) {
        binding.interrupted = false;
        if (resume) _resumeTransfersForLanEndpoint(entry.deviceId);
      }
      return;
    }
    if (action == CableEndpoint.install && direct != null) {
      final endpoint = LanDirectEndpoint(
        host: entry.address,
        port: direct,
        cachedAt: DateTime.now().toUtc(),
        binaryBlockVersion: ports?.binary ?? 0,
      );
      _mountedCableFiles[endpoint] = _MountedCableFile(entry);
      _peerLanDirect[entry.deviceId] = endpoint;
      appendDebugLog(
        'Cable LAN-direct endpoint for ${entry.deviceId}: '
        '${entry.address}:$direct.',
      );
      if (resume) _resumeTransfersForLanEndpoint(entry.deviceId);
    }
  }

  static final _recoveredCables = Expando<DateTime>();

  /// During a failed route's cooldown, repeated Wi-Fi hints must not
  /// immediately undo failover. A withdrawn or changed cable still loses.
  bool _preferRecoveredCable(String id, LanDirectEndpoint endpoint) {
    final until = _recoveredCables[endpoint];
    return until != null &&
        until.isAfter(_now()) &&
        _lanDirectEndpointUsable(endpoint) &&
        _isCableContact(id) &&
        _cable?.isFreshFileEndpoint(id, endpoint.host, endpoint.port) == true;
  }

  /// The failed address can still be listed and its TCP port can be
  /// listening. Select a different proved address and its own file port.
  bool _switchFailedLanToCable(
    String id,
    LanDirectEndpoint failed, {
    bool retry = false,
  }) {
    final cable = _cable;
    if (cable == null ||
        !_cableLinksActive ||
        !identical(failed, _peerLanDirect[id])) {
      return false;
    }
    const cooldown = MessengerController._lanDirectCooldown;
    final alternate = cable.afterDirectFailure(
      id,
      failed.host,
      failed.port,
      binary: failed.binaryBlockVersion >= 1,
      cooldown: cooldown,
      onlyIfAlternate: retry,
    );
    if (alternate == null) return false;
    failed.demotedUntil = DateTime.now().toUtc().add(cooldown);
    _seedCableLanDirect(alternate, resume: false);
    final replacement = _peerLanDirect[id];
    if (replacement == null || identical(replacement, failed)) return false;
    _recoveredCables[replacement] = _now().add(cooldown);
    _blockStripers.remove(id)?.resetRoutes();
    _resumeTransfersForLanEndpoint(id);
    return true;
  }

  /// New LAN hints, alternate addresses and USB arrivals or departures
  /// only retire this peer's requests. A pending relay read or sibling
  /// hedge keeps its original lease and expiry.
  void _resumeTransfersForLanEndpoint(String deviceId) {
    if (!_fileRoutesActive || _contactApprovalOwner == null) return;
    final source = BlockSource.peer(deviceId);
    final contact = _relayContact(deviceId);
    final available = _hasUsableLanDirectEndpoint(deviceId);
    var changed = false;
    for (final state in _inboundAttachments.values.toList(growable: false)) {
      if (!state.sources.contains(source) ||
          !state.accepted ||
          state.paused ||
          state.finalizing ||
          state.awaitingAcceptance ||
          state.recoverCheckpoint ||
          state.retryFinalCheckpoint ||
          state.partialPath == null) {
        continue;
      }
      final primary = state.peerDeviceId == deviceId;
      final id = state.descriptor.id;
      final sender = primary ? contact : _relayContact(state.peerDeviceId);
      state.requestedInFlight.removeAll(
        state.sources.peerRouteChanged(deviceId),
      );
      if (sender == null ||
          !identical(state, _inboundAttachments[id]) ||
          (state.fromOwnDevice && !_ownTransferAllowed(state))) {
        continue;
      }
      if (!available &&
          !state.sources.hasRequests &&
          !state.sources.hasProviderRoute &&
          !state.sources.hasSecondaryPeer &&
          !_hasAllowedFileRoute(sender, state.descriptor.sizeBytes)) {
        _markInboundWithoutFileRoute(state, sender);
        changed = true;
        continue;
      }
      if (primary && !state.noFileRoute && !state.sources.hasRequests) {
        _setTransferSessionState(
          id,
          available ? TransferState.transferring : TransferState.reconnecting,
        );
        changed = true;
      }
      if (!state.noFileRoute && state.retryTimer?.isActive != true) {
        _scheduleAttachmentRetry(id);
      }
      _startInboundRequestWindow(state, sender);
    }
    if (available && contact != null) _pumpOutboundQueue(contact);
    if (changed && !_disposed) notifyListeners();
  }

  /// A cable went (or its route kept failing): what was seeded from it
  /// goes, and a transfer that only had it waits for another way.
  void _onCableLinksDropped(List<LinkEntry> removed) {
    final affected = <String>{};
    for (final entry in removed) {
      if (!entry.confirmed) continue;
      if (_cable?.isGroupEntry(entry) == true) continue;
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
    for (final id in affected) {
      _blockStripers.remove(id)?.resetRoutes();
      final replacement = _cable?.replacementFileEntry(id);
      if (replacement != null) _seedCableLanDirect(replacement, resume: false);
      _resumeTransfersForLanEndpoint(id);
    }
    for (final entry in removed) {
      if (entry.confirmed &&
          (_groupFileSessions.isNotEmpty ||
              _cable?.isGroupEntry(entry) == true)) {
        _groupCableChanged(entry, removed: true);
      }
    }
    if (affected.isEmpty) return;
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

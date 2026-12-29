part of 'messenger_controller.dart';

extension _ConversationLobby on MessengerController {
  bool _lobbyLive(Object? owner, Object network, IdentityRecord sender) =>
      identical(network, _lanGeneration) &&
      _composeOwner(owner, sender) &&
      conestActive &&
      identity?.connectivity.lanEnabled == true;

  // A concurrent first send shares one keypair. Both the public field and
  // the signature are derived from that exact pair, even during retirement.
  Future<SimpleKeyPairData> _lobbyPair(Object owner) async {
    final prior = _lobbyKeys;
    if (prior != null && identical(owner, prior.owner)) return prior.pair;
    final pair = Ed25519().newKeyPair().then((key) => key.extract());
    _lobbyKeys = (owner: owner, pair: pair);
    try {
      return await pair;
    } catch (_) {
      if (identical(pair, _lobbyKeys?.pair)) _lobbyKeys = null;
      rethrow;
    }
  }

  Future<int> _sendLobby(String body) async {
    final me = _requireIdentity();
    final trimmed = body.trim();
    if (trimmed.isEmpty) return 0;
    final owner = appModeOwner;
    final network = _lanGeneration;
    bool current() => _lobbyLive(owner, network, me);
    if (owner == null ||
        !lobbyAccept(
          LobbyPhase.prepare,
          current: _composeOwner(owner, me),
          enabled: current(),
          bytes: trimmed.length,
        )) {
      throw StateError(
        'A nearby chat requires LAN and a message within its size limit.',
      );
    }
    _markRuntimeActivity();
    if (!current()) return 0;
    final pair = await _lobbyPair(owner);
    if (!current()) return 0;
    final messageId = _randomId('lanmsg');
    final createdAt = _now().toUtc();
    final key = base64Encode(pair.publicKey.bytes);
    Uint8List payload([String? signature]) {
      final bytes = lobbyJson(
        id: messageId,
        account: me.accountId,
        device: me.deviceId,
        displayName: me.displayName,
        created: createdAt,
        body: trimmed,
        publicKey: key,
        signature: signature,
      );
      if (bytes == null) {
        throw ArgumentError('The nearby message is too large.');
      }
      return bytes;
    }

    final signature = await Ed25519().sign(payload(), keyPair: pair);
    if (!current()) return 0;
    final bytes = payload(base64Encode(signature.bytes));
    final envelope = RelayEnvelope(
      protocolVersion: 1,
      kind: 'lan_lobby_message',
      messageId: messageId,
      conversationId: _lanLobbyConversationId,
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: _lanLobbyMailboxId,
      createdAt: createdAt,
      payloadBase64: base64Encode(bytes),
    );

    await _refreshLanAddresses(persist: false);
    if (!current()) return 0;
    await _ensureLocalRelayRunning();
    if (!current()) return 0;
    final pingSent = await _sendPairingDiscoveryPing();
    if (pingSent && current()) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (!current()) return 0;
    final row = ChatMessage(
      id: messageId,
      conversationId: _lanLobbyConversationId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: _lanLobbyMailboxId,
      body: trimmed,
      outbound: true,
      state: DeliveryState.local,
      createdAt: createdAt,
      senderDisplayName: me.displayName,
      untrusted: true,
    );
    if (!_upsertLanLobbyMessage(row) || !_composeOwner(owner, me)) return 0;

    final routes = _recentPairingBeaconRoutes();
    var next = 0;
    var accepted = 0;
    Future<void> worker() async {
      while (next < routes.length && current()) {
        final route = routes[next++];
        if (!lobbyAccept(
          LobbyPhase.send,
          current: current(),
          enabled: identity?.connectivity.lanEnabled == true,
          bytes: bytes.length,
          local:
              route.kind == PeerRouteKind.lan &&
              localRelayAllowsMailbox(route.host, _lanLobbyMailboxId),
        )) {
          continue;
        }
        try {
          final stored = await _relayClient.storeEnvelope(
            host: route.host,
            port: route.port,
            protocol: route.protocol,
            recipientDeviceId: _lanLobbyMailboxId,
            envelope: envelope,
            timeout: const Duration(milliseconds: 900),
          );
          if (stored) accepted++;
        } catch (_) {
          // A nearby chat never falls back to internet relays.
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < min(_lanRefreshWidth, routes.length); i++) worker(),
    ]);
    // A changed interface stops the fanout but the same profile still
    // owns the local post. Never checkpoint it under a successor.
    if (!_composeOwner(owner, me)) return accepted;
    await _persist(
      accepted == 0
          ? 'LAN lobby message saved locally; no nearby LAN participants were reachable.'
          : 'LAN lobby message sent to $accepted nearby route(s).',
    );
    return accepted;
  }

  Future<int> _pollLanLobbyMailbox() async {
    final owner = appModeOwner;
    final network = _lanGeneration;
    final me = identity;
    if (me == null) return 0;
    bool current() =>
        _lobbyLive(owner, network, me) &&
        _localRelayNode.isRunning &&
        identity?.localRelayPort == me.localRelayPort &&
        _localRelayNode.port == me.localRelayPort;
    if (!current()) return 0;
    try {
      _fetchCallCount++;
      final rows = await _relayClient.fetchEnvelopes(
        host: '127.0.0.1',
        port: me.localRelayPort,
        protocol: PeerRouteProtocol.tcp,
        recipientDeviceId: _lanLobbyMailboxId,
        timeout: const Duration(milliseconds: 900),
      );
      if (!current() || rows.isEmpty) return 0;
      return await _processEnvelopes(
        [
          for (final row in rows)
            if (row.kind == 'lan_lobby_message') row,
        ],
        ingressKind: PeerRouteKind.lan,
        route: MessageRoute.lanLobby,
      );
    } catch (_) {
      return 0;
    }
  }

  bool _validLobbyEnvelope(RelayEnvelope envelope, IdentityRecord me) {
    final raw = envelope.payloadBase64;
    return envelope.protocolVersion == 1 &&
        envelope.conversationId == _lanLobbyConversationId &&
        envelope.recipientDeviceId == _lanLobbyMailboxId &&
        envelope.messageId.startsWith('lanmsg-') &&
        envelope.senderDeviceId != me.deviceId &&
        raw != null &&
        raw.isNotEmpty &&
        raw.length <= ((lobbyPayloadLimit + 2) ~/ 3) * 4 &&
        conestActive &&
        me.connectivity.lanEnabled;
  }

  Future<bool> _handleLanLobbyMessage(
    RelayEnvelope envelope,
    Object? owner,
    Object network,
  ) async {
    final me = identity;
    if (me == null ||
        !_lobbyLive(owner, network, me) ||
        !_validLobbyEnvelope(envelope, me)) {
      return false;
    }
    try {
      final bytes = base64Decode(envelope.payloadBase64!);
      if (bytes.length > lobbyPayloadLimit) return false;
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map<String, dynamic>) return false;
      final name = data['senderDisplayName'];
      final body = data['body'];
      final publicKey = data['publicKeyBase64'];
      final signature = data['signatureBase64'];
      final when = data['createdAt'];
      if (body is! String ||
          body.trim().isEmpty ||
          name is! String ||
          publicKey is! String ||
          publicKey.length != 44 ||
          signature is! String ||
          signature.length != 88 ||
          when is! String ||
          when.length > 40) {
        return false;
      }
      final createdAt = DateTime.tryParse(when);
      if (createdAt == null) return false;
      final matched =
          data['version'] == 1 &&
          data['messageId'] == envelope.messageId &&
          data['senderAccountId'] == envelope.senderAccountId &&
          data['senderDeviceId'] == envelope.senderDeviceId &&
          createdAt.isAtSameMomentAs(envelope.createdAt);
      bool accepts(LobbyPhase phase, {bool verified = false}) {
        final known = _indexedContactByDeviceId(envelope.senderDeviceId);
        return lobbyAccept(
          phase,
          current: _lobbyLive(owner, network, me),
          enabled:
              known == null ||
              (known.accountId == envelope.senderAccountId &&
                  !known.pendingVerification &&
                  !_droppedByIngressMode(known, PeerRouteKind.lan)),
          local:
              _ingressRoute == MessageRoute.lanLobby ||
              _ingressRoute == MessageRoute.lanDirect,
          fresh:
              !_seenEnvelopeIdSet.contains(envelope.messageId) &&
              !_locallyDeletedMessageIds.contains(envelope.messageId),
          matched: matched,
          verified: verified,
          bytes: bytes.length,
        );
      }

      if (!accepts(LobbyPhase.inspect)) return false;
      final signed = lobbyJson(
        id: envelope.messageId,
        account: envelope.senderAccountId,
        device: envelope.senderDeviceId,
        displayName: name,
        created: createdAt,
        body: body,
        publicKey: publicKey,
      );
      if (signed == null) return false;
      final verified = await Ed25519().verify(
        signed,
        signature: Signature(
          base64Decode(signature),
          publicKey: SimplePublicKey(
            base64Decode(publicKey),
            type: KeyPairType.ed25519,
          ),
        ),
      );
      final arrived = _now().toUtc();
      if (!accepts(LobbyPhase.publish, verified: verified)) return false;
      final published = _upsertLanLobbyMessage(
        ChatMessage(
          id: envelope.messageId,
          conversationId: _lanLobbyConversationId,
          senderDeviceId: envelope.senderDeviceId,
          recipientDeviceId: _lanLobbyMailboxId,
          body: body,
          outbound: false,
          state: DeliveryState.delivered,
          createdAt: createdAt,
          receivedAt: arrived,
          senderDisplayName: name,
          untrusted: true,
          route: MessageRoute.lanLobby,
        ),
      );
      if (!published || !_composeOwner(owner, me)) return false;
      _markSeen(envelope.messageId);
      return true;
    } catch (_) {
      // Nearby chat is untrusted. Invalid rows never consume a valid id.
      return false;
    }
  }
}

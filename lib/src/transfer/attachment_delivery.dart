part of '../messenger_controller.dart';

/// An authenticated block request can beat its resume control across two
/// transports. Keep one window of indices, never bytes or remote endpoints.
/// The first request fixes the deadline. Nothing wakes while paused.
final class _PausedBlockWindow {
  _PausedBlockWindow(this.opened, this.owner);

  final DateTime opened;
  final _PausedBlockOwner owner;
  final blocks = <int, ({bool binary, int? limit})>{};

  bool current(DateTime now, _PausedBlockOwner? live) =>
      owner == live &&
      !now.isBefore(opened) &&
      now.difference(opened) < const Duration(seconds: 5);
}

typedef _PausedBlockOwner = ({
  Object approval,
  Object network,
  String? pairing,
  String? accountKey,
  String? anchor,
  GlobalConnectivityPreferences device,
  ContactRoutingPreferences contact,
  ContentRefusals peer,
  NetworkCostClass cost,
  int localTurn,
  int peerTurn,
});

/// One encrypted attachment range. Discovery, adapter retries and the
/// outer timeout must all belong to the same registered endpoint.
extension _AttachmentDelivery on MessengerController {
  // Key the temporary data only to the live transfer. Reopening its ID
  // after cancellation or restore must never inherit earlier requests.
  static final _pausedRequests = Expando<_PausedBlockWindow>();

  _PausedBlockOwner? _pausedBlockOwner(
    _OutboundAttachmentState state,
    ContactRecord peer,
  ) {
    if (!_fileRoutesActive ||
        _contactApprovalResets != 0 ||
        state.pausedByMe ||
        state.servesOwnDevice ||
        peer.ownDevice ||
        !identical(_outboundAttachments[state.descriptor.id], state)) {
      return null;
    }
    final device = identity?.connectivity;
    final live = _acceptedFileRecipient(state.recipient);
    if (device == null ||
        live == null ||
        !peer.sameRecipientAs(live) ||
        peer.pairingRequestId != live.pairingRequestId) {
      return null;
    }
    return (
      approval: _contactApprovalGeneration,
      network: _blockNetwork,
      pairing: live.pairingRequestId,
      accountKey: live.accountKeyBase64,
      anchor: live.accountAnchorDeviceId,
      device: device,
      contact: live.routing,
      peer: live.peerContentRefusals,
      cost: _networkCostClass,
      localTurn: state.pauseTurn,
      peerTurn: state.peerPauseTurn,
    );
  }

  void _holdPausedBlock(
    _OutboundAttachmentState state,
    ContactRecord peer,
    int index,
    bool binary,
    Map<String, dynamic> payload,
  ) {
    final limit = payload['maxIrohBytes'];
    if (!state.pausedByPeer ||
        index < 0 ||
        index >= state.descriptor.effectiveChunkCount ||
        (limit != null && (limit is! int || limit < 0))) {
      return;
    }
    final owner = _pausedBlockOwner(state, peer);
    if (owner == null) return;
    final now = _now();
    var window = _pausedRequests[state];
    if (window == null || !window.current(now, owner)) {
      _pausedRequests[state] = window = _PausedBlockWindow(now, owner);
    }
    final blocks = window.blocks;
    if (blocks.length <
            AttachmentPolicy.windowFor(state.descriptor.chunkSize) ||
        blocks.containsKey(index)) {
      blocks[index] = (binary: binary, limit: limit as int?);
    }
  }

  void _resumePausedBlocks(_OutboundAttachmentState state, ContactRecord peer) {
    final window = _pausedRequests[state];
    if (window == null) return;
    _pausedRequests[state] = null;
    for (final entry in window.blocks.entries) {
      if (state.paused ||
          !window.current(_now(), _pausedBlockOwner(state, peer))) {
        return;
      }
      // Re-enter the normal admission, source, route and handoff checks.
      // The requester advertised its endpoint on the original request.
      unawaited(
        _handleAttachmentChunkRequest(peer, {
          'attachmentId': state.descriptor.id,
          'index': entry.key,
          'senderIrohBinaryVersion': entry.value.binary ? 1 : 0,
          if (entry.value.limit != null) 'maxIrohBytes': entry.value.limit,
        }).catchError((Object _) {
          appendDebugLog('Held block unavailable after resume.');
        }),
      );
    }
  }

  // A full file window can settle many PUTs in a single event loop turn.
  // Their failures all count but only one live check may own the route.
  static final _directChecks =
      Expando<({Object network, Object grant, int generation})>();

  /// A result belongs to the endpoint that received the PUT. A route update
  /// may already have selected another endpoint while the PUT was in flight.
  void _recordLanDirectPutOutcome(
    String peerDeviceId,
    LanDirectEndpoint endpoint,
    bool accepted,
  ) {
    if (!_fileRoutesActive ||
        !identical(_peerLanDirect[peerDeviceId], endpoint) ||
        !_cableFileCurrent(endpoint)) {
      return;
    }
    if (accepted) {
      _directChecks[endpoint] = null;
      endpoint.consecutiveFailures = 0;
      endpoint.demotedUntil = null;
      endpoint.successGeneration++;
      return;
    }
    unawaited(_onLanDirectPutFailure(peerDeviceId, endpoint));
  }

  Future<void> _onLanDirectPutFailure(
    String peerDeviceId,
    LanDirectEndpoint ep,
  ) async {
    final grant = _cableContactAuthority(peerDeviceId);
    if (grant == null || !_isCableContact(peerDeviceId)) return;
    final check = (
      network: _blockNetwork,
      grant: grant,
      generation: ep.successGeneration,
    );
    final channel = _lanDirectChannel;
    final cooling = ep.demotedUntil?.isAfter(DateTime.now().toUtc()) == true;
    final state = cooling
        ? DirectCheck.cooling
        : _directChecks[ep] == check
        ? DirectCheck.pending
        : channel == null || !channel.isRunning
        ? DirectCheck.offline
        : DirectCheck.idle;
    const cooldown = MessengerController._lanDirectCooldown;
    final step = CablePolicy.recover(++ep.consecutiveFailures, state);
    if (step == DirectRecovery.demote) {
      ep.demotedUntil = DateTime.now().toUtc().add(cooldown);
      return;
    }
    if (step != DirectRecovery.probe ||
        state != DirectCheck.idle ||
        channel == null) {
      return;
    }
    _directChecks[ep] = check;
    bool current() =>
        _fileRoutesActive &&
        identical(_blockNetwork, check.network) &&
        channel.isRunning &&
        identical(_peerLanDirect[peerDeviceId], ep) &&
        ep.successGeneration == check.generation &&
        _directChecks[ep] == check &&
        _cableContactAuthority(peerDeviceId) == grant &&
        _isCableContact(peerDeviceId) &&
        _cableFileCurrent(ep);
    Future<bool> probe(String host) async {
      try {
        return await channel.probeReachable(host: host, port: ep.port);
      } catch (_) {
        return false;
      }
    }

    try {
      final reachable = await probe(ep.host);
      if (!current()) return;
      final result = CablePolicy.recover(
        ep.consecutiveFailures,
        reachable ? DirectCheck.reachable : DirectCheck.unreachable,
      );
      if (result != DirectRecovery.switchRoute) {
        appendDebugLog(
          'LAN-direct PUT failures to $peerDeviceId were transient '
          '(probe succeeded); staying on LAN-direct.',
        );
        return;
      }
      if (_switchFailedLanToCable(peerDeviceId, ep)) return;
      for (final host in ep.alternateHosts) {
        if (!ep.alternateHosts.contains(host)) continue;
        final available = await probe(host);
        if (!current()) return;
        if (!available || !ep.alternateHosts.contains(host)) continue;
        _peerLanDirect[peerDeviceId] = LanDirectEndpoint(
          host: host,
          port: ep.port,
          cachedAt: DateTime.now().toUtc(),
          binaryBlockVersion: ep.binaryBlockVersion,
          alternateHosts: [
            ep.host,
            ...ep.alternateHosts.where((value) => value != host),
          ],
        );
        appendDebugLog(
          'LAN-direct switched to an alternate address for $peerDeviceId.',
        );
        _resumeTransfersForLanEndpoint(peerDeviceId);
        return;
      }
      ep.demotedUntil = DateTime.now().toUtc().add(cooldown);
      appendDebugLog(
        'LAN-direct demoted for $peerDeviceId after ${ep.consecutiveFailures} '
        'upload failures (TCP reachable=$reachable); cooldown '
        '${cooldown.inSeconds}s.',
      );
    } finally {
      if (_directChecks[ep] == check) _directChecks[ep] = null;
    }
  }

  Future<bool> _sendAttachmentChunkRequest(
    ContactRecord peer,
    String attachmentId,
    int index, {
    required bool Function() leaseCurrent,
  }) async {
    final me = _requireIdentity();
    final inbound = _inboundAttachments[attachmentId];
    if (inbound == null || !inbound.accepted || inbound.partialPath == null) {
      return false;
    }
    final generation = _contactApprovalGeneration;
    final network = _blockNetwork;
    final list = peer.ownDevice ? me.accountDeviceList : null;
    final size = inbound.descriptor.sizeBytes;
    final requiresLan = size > MessengerController.maxAttachmentSizeBytes;
    final advertisedLimit = maxIrohAttachmentBytes;
    final recipient = _relayContact(peer.deviceId);
    if (recipient == null || !peer.sameRecipientAs(recipient)) return false;
    final hint = _localLanDirectHintPayload(recipient);
    bool currentRequest() {
      if (!_fileRoutesActive ||
          !leaseCurrent() ||
          !identical(generation, _contactApprovalGeneration) ||
          !identical(network, _blockNetwork) ||
          !identical(_inboundAttachments[attachmentId], inbound) ||
          !inbound.accepted ||
          inbound.paused ||
          inbound.finalizing ||
          inbound.recoverCheckpoint ||
          inbound.partialPath == null ||
          inbound.received.contains(index) ||
          (peer.ownDevice &&
              (list == null ||
                  !identical(list, identity?.accountDeviceList))) ||
          (size <= advertisedLimit && !_irohFileAllowed(size)) ||
          !_ownFileRequestCurrent(peer, inbound)) {
        return false;
      }
      final live = _relayContact(peer.deviceId);
      return live != null &&
          live.canSendOutbound &&
          peer.sameRecipientAs(live) &&
          (hint.isEmpty || _effectiveTransports(live).lan);
    }

    if (!currentRequest()) return false;
    final envelope = await _crypto.encryptPayloadEnvelope(
      kind: 'attachment_chunk_request',
      messageId: _randomId('areq'),
      conversationId: _crypto.conversationIdFor(peer.deviceId),
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: peer.deviceId,
      contact: peer,
      plaintext: jsonEncode({
        'attachmentId': attachmentId,
        'index': index,
        'senderIrohBinaryVersion': 1,
        'maxIrohBytes': advertisedLimit,
        ...hint,
      }),
    );
    if (!currentRequest()) return false;
    final live = _relayContact(peer.deviceId)!;
    final lanDirectChannel = _lanDirectChannel;
    final lanDirectEndpoint = _peerLanDirect[peer.deviceId];
    if (inbound.debugTest?.irohOnly != true &&
        _effectiveTransports(live).lan &&
        _fileBlocksAllowed(live, TransportKind.lan, size) &&
        lanDirectChannel != null &&
        lanDirectChannel.isRunning &&
        lanDirectEndpoint != null &&
        _lanDirectEndpointUsable(lanDirectEndpoint)) {
      final version = lanDirectEndpoint.successGeneration;
      var pending = true;
      Future<bool> sendLan() async {
        bool ok;
        try {
          ok = await lanDirectChannel.putEnvelope(
            host: lanDirectEndpoint.host,
            port: lanDirectEndpoint.port,
            envelope: envelope,
            timeout: const Duration(seconds: 5),
          );
        } catch (_) {
          ok = false;
        }
        if (_fileRoutesActive &&
            identical(network, _blockNetwork) &&
            (ok ||
                (pending &&
                    version == lanDirectEndpoint.successGeneration &&
                    currentRequest())) &&
            identical(_peerLanDirect[peer.deviceId], lanDirectEndpoint)) {
          appendDebugLog(
            'LAN-direct PUT chunk_request to ${peer.alias} '
            '${lanDirectEndpoint.host}:${lanDirectEndpoint.port} '
            'result=${ok ? "ok" : "fail"}',
          );
          _recordLanDirectPutOutcome(peer.deviceId, lanDirectEndpoint, ok);
        }
        return ok;
      }

      final lan = sendLan();
      // A stalled request stops the sender before block striping even starts.
      // Give a late request one direct-only copy within the existing window.
      // The LAN result still releases ordinary fallback on its own deadline.
      bool canCopy() {
        final current = _relayContact(peer.deviceId);
        return pending &&
            currentRequest() &&
            _irohFileAllowed(size) &&
            conestActive &&
            identical(_inboundAttachments[attachmentId], inbound) &&
            inbound.accepted &&
            !inbound.paused &&
            inbound.requestedInFlight.contains(index) &&
            !inbound.received.contains(index) &&
            _allowBlockHedges &&
            current != null &&
            current.canSendOutbound &&
            !current.ownDevice &&
            current.accountId == peer.accountId &&
            current.signingPublicKeyBase64 == peer.signingPublicKeyBase64 &&
            current.publicKeyBase64 == peer.publicKeyBase64 &&
            current.irohEndpointId == peer.irohEndpointId &&
            _canUseIrohForContact(current) &&
            _fileBlocksAllowed(
              current,
              TransportKind.iroh,
              inbound.descriptor.sizeBytes,
            );
      }

      Future<bool> copy() async {
        if (!canCopy()) return false;
        try {
          await _deliverToContact(
            contact: _relayContact(peer.deviceId)!,
            recipientDeviceId: peer.deviceId,
            envelope: envelope,
            allowRelayedPaths: false,
            allowLegacyRoutes: false,
            allowForwarding: false,
            background: true,
            allowedUnifiedKinds: const {TransportKind.iroh},
            fileSizeBytes: inbound.descriptor.sizeBytes,
            beforeHandoff: () {
              if (!canCopy()) {
                throw const TransportSendCancelled('Chunk no longer needed.');
              }
            },
          );
          return true;
        } catch (_) {
          return false;
        }
      }

      // Large files retain their existing direct/relay consent path.
      final duplicateEligible =
          !requiresLan &&
          size <= advertisedLimit &&
          !peer.ownDevice &&
          !inbound.fromOwnDevice &&
          inbound.debugTest == null &&
          _allowBlockHedges &&
          _canUseIrohForContact(live);
      final ok = duplicateEligible
          ? await lan.timeout(
              const Duration(milliseconds: 800),
              onTimeout: () =>
                  Future.any([lan, copy().then((sent) => sent ? true : lan)]),
            )
          : await lan;
      pending = false;
      if (!currentRequest() ||
          inbound.paused ||
          !inbound.accepted ||
          inbound.received.contains(index)) {
        return ok;
      }
      if (ok) {
        if (requiresLan) {
          _setTransferSessionState(attachmentId, TransferState.transferring);
        }
        return true;
      }
      // Changing endpoint retires this peer lease and refills only its
      // missing indices. Never also send the obsolete request on a relay.
      if (version == lanDirectEndpoint.successGeneration &&
          _switchFailedLanToCable(
            peer.deviceId,
            lanDirectEndpoint,
            retry: true,
          )) {
        return false;
      }
    }
    if (!currentRequest()) return false;
    final current = _relayContact(peer.deviceId)!;
    try {
      await _deliverToContact(
        contact: current,
        recipientDeviceId: peer.deviceId,
        envelope: envelope,
        allowRelayedPaths:
            inbound.debugTest?.irohOnly != true ||
            inbound.debugTest?.allowIrohRelay == true,
        allowLegacyRoutes: inbound.debugTest?.irohOnly != true,
        allowedUnifiedKinds: inbound.debugTest?.irohOnly == true
            ? {TransportKind.iroh}
            : null,
        fileSizeBytes: inbound.descriptor.sizeBytes,
        beforeHandoff: () {
          if (!currentRequest()) {
            throw const TransportSendCancelled('File request retired.');
          }
        },
      );
    } catch (error) {
      // Retry on next poll cycle; the receiver still has the inbound
      // state, so the request will be re-issued.
      if (!currentRequest()) return false;
      if (inbound.sources.sources.length <= 1 &&
          (error is NoAllowedRouteException ||
              !_hasAllowedFileRoute(current, inbound.descriptor.sizeBytes))) {
        _markInboundWithoutFileRoute(inbound, current);
        return false;
      }
      appendDebugLog(
        'chunk_req route failed → ${peer.alias} idx=$index '
        'attachmentId=$attachmentId: $error',
      );
      return false;
    }
    return true;
  }

  /// Retry the same authenticated block once. Re-read the selected
  /// endpoint, transfer ownership, peer keys and policy after every wait.
  Future<bool> _deliverBinaryLanBlock({
    required ContactRecord requester,
    required BinaryLanDirectChannel channel,
    required int sizeBytes,
    required LanAttachmentBlock block,
    required bool Function() stillActive,
    required void Function() beforeHandoff,
  }) async {
    final id = requester.deviceId;
    LanDirectEndpoint current() {
      final endpoint = _peerLanDirect[id];
      final peer = _relayContact(id);
      if (!_fileRoutesActive ||
          !stillActive() ||
          !identical(channel, _lanDirectChannel) ||
          _lanDirectChannel?.isRunning != true ||
          endpoint == null ||
          endpoint.binaryBlockVersion < 1 ||
          !_lanDirectEndpointUsable(endpoint) ||
          peer == null ||
          !peer.canComposeOutbound ||
          !requester.sameRecipientAs(peer) ||
          !_effectiveTransports(peer).lan ||
          !_fileBlocksAllowed(peer, TransportKind.lan, sizeBytes)) {
        throw const TransportSendCancelled('LAN file endpoint unavailable.');
      }
      return endpoint;
    }

    Future<bool> put(LanDirectEndpoint endpoint) {
      beforeHandoff();
      return channel.putAttachmentBlock(
        host: endpoint.host,
        port: endpoint.port,
        block: block,
        timeout: MessengerController._binaryLanBlockTimeout,
      );
    }

    var endpoint = current();
    var generation = endpoint.successGeneration;
    var ok = await put(endpoint);
    if (!stillActive()) return false;
    if (!ok) {
      // Do not wait for the full receiver watchdog when an established
      // cable can carry the retry. A newer success on this endpoint wins.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final live = current();
      if (identical(endpoint, live) &&
          endpoint.successGeneration == generation &&
          _switchFailedLanToCable(id, live, retry: true)) {
        endpoint = current();
        if (_cable?.isFreshFileEndpoint(id, endpoint.host, endpoint.port) !=
            true) {
          throw const TransportSendCancelled('Cable file proof retired.');
        }
      } else {
        endpoint = live;
      }
      generation = endpoint.successGeneration;
      ok = await put(endpoint);
      if (!stillActive()) return false;
      appendDebugLog(
        'LAN-binary immediate retry chunk[${block.index}] to ${requester.alias} '
        'result=${ok ? "ok" : "fail"}',
      );
    }
    if (ok || generation == endpoint.successGeneration) {
      _recordLanDirectPutOutcome(id, endpoint, ok);
    }
    appendDebugLog(
      'LAN-binary PUT chunk[${block.index}] to ${requester.alias} '
      '${endpoint.host}:${endpoint.port} result=${ok ? "ok" : "fail"}',
    );
    if (!ok && !identical(_peerLanDirect[id], endpoint)) {
      throw const TransportSendCancelled('LAN file endpoint changed.');
    }
    return ok;
  }

  // A diagnostic's receiver must use the same path for progress,
  // completion and verification as it used for the block requests.
  Future<void> _deliverFileFeedback(
    ContactRecord peer,
    Future<RelayEnvelope> encrypted,
    DebugAttachmentTestSpec? test, {
    int? fileSizeBytes,
  }) async {
    final check = _receiptGuard(peer, _crypto.conversationIdFor(peer.deviceId));
    final envelope = await encrypted;
    check();
    final irohOnly = test?.irohOnly == true;
    await _deliverToContact(
      contact: peer,
      recipientDeviceId: peer.deviceId,
      envelope: envelope,
      fileSizeBytes: fileSizeBytes,
      allowRelayedPaths: !irohOnly || test!.allowIrohRelay,
      allowLegacyRoutes: !irohOnly,
      allowedUnifiedKinds: irohOnly ? const {TransportKind.iroh} : null,
      beforeHandoff: check,
    );
  }

  Future<void> _sendAttachmentProgress(
    ContactRecord peer, {
    DebugAttachmentTestSpec? debugTest,
    required String attachmentId,
    required int received,
    required int total,
    required int receivedBytes,
    required int totalBytes,
    bool verifying = false,
  }) async {
    if (!hasIdentity) return;
    final me = _requireIdentity();
    try {
      final envelope = _crypto.encryptPayloadEnvelope(
        kind: 'attachment_progress',
        messageId: _randomId('aprog'),
        conversationId: _crypto.conversationIdFor(peer.deviceId),
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: peer.deviceId,
        contact: peer,
        plaintext: jsonEncode({
          'attachmentId': attachmentId,
          'received': received,
          'total': total,
          'receivedBytes': receivedBytes,
          'totalBytes': totalBytes,
          'verifying': verifying,
        }),
      );
      await _deliverFileFeedback(
        peer,
        envelope,
        debugTest,
        fileSizeBytes: totalBytes,
      );
    } catch (_) {
      // Progress envelopes are advisory — losing one just means the
      // sender's UI lags briefly. The next chunk arrival will trigger
      // another emit.
    }
  }

  void _handleAttachmentProgress(
    ContactRecord sender,
    Map<String, dynamic> payload,
  ) {
    final attachmentId = payload['attachmentId'];
    final received = payload['received'];
    final exact = payload['receivedBytes'];
    if (attachmentId is! String || received is! int) return;
    final state = _outboundAttachments[attachmentId];
    if (state == null || !state.recipient.sameRecipientAs(sender)) return;
    final file = state.descriptor;
    final total = payload['total'];
    final totalBytes = payload['totalBytes'];
    if ((total != null && total != file.effectiveChunkCount) ||
        (totalBytes != null && totalBytes != file.sizeBytes) ||
        (exact != null &&
            (exact is! num ||
                !exact.isFinite ||
                exact < 0 ||
                exact > file.sizeBytes ||
                exact != exact.toInt()))) {
      return;
    }
    final bytes = AttachmentPolicy.reportedBytes(
      bytes: file.sizeBytes,
      block: file.chunkSize,
      count: file.effectiveChunkCount,
      received: received,
      exact: (exact as num?)?.toInt(),
      previous: state.peerReceivedCount ?? 0,
      previousBytes: state.peerReceivedBytes ?? 0,
    );
    if (bytes == null) return;
    state.peerReceivedCount = received;
    state.peerVerifying = received == state.descriptor.effectiveChunkCount;
    if (_isActiveOutbound(sender.deviceId, attachmentId)) {
      _armOutboundStallTimer(sender, attachmentId: attachmentId);
      // Byte acknowledgements are rendered through the throttled transfer
      // notifier below. Only persist a changed transfer state; rewriting the
      // encrypted vault for every progress envelope stalls busy desktops.
      final session = _transferSessionById(attachmentId);
      if (session != null &&
          (session.state != TransferState.transferring ||
              session.lastError != null)) {
        _setTransferSessionState(
          attachmentId,
          TransferState.transferring,
          notify: false,
        );
      }
    }
    state.recordPeerProgress(bytes, DateTime.now().toUtc());
    _notifyTransferProgress();
  }

  int _outboundBlockSize(ContactRecord contact, {required bool directOnly}) {
    final effective = _effectiveTransports(contact);
    final endpoint = _peerLanDirect[contact.deviceId];
    final binary =
        effective.lan &&
        endpoint != null &&
        endpoint.binaryBlockVersion >= 1 &&
        _lanDirectEndpointUsable(endpoint);
    final iroh = _canUseIrohForContact(contact);
    final smallIroh =
        iroh &&
        contact.featureCapabilities.contains(
          ApplicationCapability.irohBlock1MiBV1,
        );
    return AttachmentPolicy.blockSize(
      directOnly: directOnly,
      lan: effective.lan,
      online: effective.online,
      binaryLan: binary,
      workingLan:
          smallIroh && effective.lan && !binary && _lanPathWorksFor(contact),
      iroh: iroh,
      smallIroh: smallIroh,
    );
  }

  AttachmentDescriptor _validateIncomingAttachmentDescriptor(
    AttachmentDescriptor descriptor, {
    ContactRecord? offerSender,
    bool allowOld = false,
  }) {
    final now = _now().toUtc();
    final createdAt = descriptor.createdAt.toUtc();
    final safeFileName = sanitizeAttachmentFileName(descriptor.fileName);
    final plan = AttachmentPolicy.admit(
      bytes: descriptor.sizeBytes,
      block: descriptor.chunkSize,
      count: descriptor.chunkCount,
      ageUs: now.difference(createdAt).inMicroseconds,
      allowOld: allowOld,
      fixture:
          descriptor.sizeBytes >
              MessengerController.maxLanAttachmentSizeBytes &&
          _isLargeLanFixture(
            offerSender,
            descriptor.sizeBytes,
            descriptor.fileName,
            descriptor.mimeType,
          ),
    );
    if (plan == AttachmentAdmission.invalid ||
        descriptor.id.isEmpty ||
        descriptor.id.length > 160 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(descriptor.id) ||
        descriptor.protocolVersion != 2 ||
        descriptor.chunkHashes.isNotEmpty ||
        descriptor.fileHashBase64.isEmpty ||
        descriptor.fileName != safeFileName ||
        !isValidAttachmentMimeType(descriptor.mimeType)) {
      throw const FormatException('Attachment descriptor is out of range.');
    }
    if (plan == AttachmentAdmission.requiresDirect) {
      throw const FormatException('Large attachments require LAN chunks.');
    }
    if (base64Decode(descriptor.fileHashBase64).length != 32 ||
        base64Decode(descriptor.encryptionKeyBase64).length != 32 ||
        base64Decode(descriptor.noncePrefixBase64).length != 16 ||
        (descriptor.thumbnailBase64 != null &&
            base64Decode(descriptor.thumbnailBase64!).length > 32 * 1024)) {
      throw const FormatException('Attachment descriptor keys are invalid.');
    }
    final voice = descriptor.voiceMetadata;
    if (voice != null &&
        (voice.durationMs <= 0 ||
            voice.durationMs > 10 * 60 * 1000 ||
            voice.codec != 'opus' ||
            voice.container != 'ogg' ||
            voice.waveform.length > 256)) {
      throw const FormatException('Voice metadata is invalid.');
    }
    return AttachmentDescriptor(
      id: descriptor.id,
      fileName: safeFileName,
      mimeType: descriptor.mimeType,
      sizeBytes: descriptor.sizeBytes,
      chunkSize: descriptor.chunkSize,
      chunkHashes: const <ChunkHash>[],
      chunkCount: descriptor.effectiveChunkCount,
      fileHashBase64: descriptor.fileHashBase64,
      encryptionKeyBase64: descriptor.encryptionKeyBase64,
      protocolVersion: descriptor.protocolVersion,
      noncePrefixBase64: descriptor.noncePrefixBase64,
      presentation: descriptor.presentation,
      thumbnailBase64: descriptor.thumbnailBase64,
      voiceMetadata: descriptor.voiceMetadata,
      createdAt: createdAt,
    );
  }

  Future<EncryptedAttachmentBlock> _readOutboundAttachmentBlock(
    _OutboundAttachmentState state,
    int index, {
    void Function(String)? onBlobHash,
  }) async {
    final descriptor = state.descriptor;
    // User-selected originals retain their modification-time check.
    // Only private spools may be registered for native worker reads.
    if (state.sourceKind == TransferSourceKind.originalPath) {
      final stat = await File(state.sourcePath).stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size != descriptor.sizeBytes) {
        throw const FormatException('Attachment source is missing or changed.');
      }
      final session = _transferSessionById(descriptor.id);
      final expectedModified = session?.sourceModifiedAt;
      if (expectedModified != null && stat.modified != expectedModified) {
        throw const FormatException('Original attachment source was modified.');
      }
    }
    final offset = index * descriptor.chunkSize;
    final expectedLength = min(
      descriptor.chunkSize,
      descriptor.sizeBytes - offset,
    );
    if (offset < 0 || expectedLength <= 0) {
      throw const FormatException('Attachment chunk offset is invalid.');
    }
    final key = base64Decode(descriptor.encryptionKeyBase64);
    final nonce = state.blockHeader.nonce(index);
    final aad = state.blockHeader.associatedData(index, expectedLength);
    if (!state.servesOwnDevice &&
        !state.promoted &&
        state.sourceKind == TransferSourceKind.privateSpool &&
        p.isAbsolute(state.sourcePath) &&
        descriptor.sizeBytes <= MessengerController.maxLanAttachmentSizeBytes) {
      final source = state.nativeSource ??= _nativeAttachmentCrypto
          ?.reservePrivateSource(
            path: state.sourcePath,
            sizeBytes: descriptor.sizeBytes,
            blockSize: descriptor.chunkSize,
          );
      if (source != null) {
        return _attachmentBlockWorker.encryptSource(
          source: source,
          onBlobHash: onBlobHash,
          key: key,
          nonce: nonce,
          aad: aad,
          index: index,
          length: expectedLength,
        );
      }
    }
    final bytes = await state.readChunk(offset, expectedLength);
    if (bytes.length != expectedLength) {
      throw const FormatException('Attachment source ended unexpectedly.');
    }
    return _attachmentBlockWorker.encrypt(
      key: key,
      nonce: nonce,
      aad: aad,
      plaintext: bytes,
      onBlobHash: onBlobHash,
    );
  }

  /// Group members need membership and sharing authority instead of a
  /// direct chat. The caller has already checked online acceptance and
  /// the manifest. Re-resolve the member before using its live routes.
  Future<({bool sent, Object? error})> _deliverGroupFileBinary({
    required ContactRecord contact,
    required String groupId,
    required String eventId,
    required String request,
    required SealedGroupFileFrame sealed,
    required int sizeBytes,
    required BinaryLanDirectChannel? lan,
    required LanDirectEndpoint? endpoint,
    required bool irohUsable,
    required bool Function() current,
  }) async {
    final lanUsable = lan != null && endpoint != null;
    if (!lanUsable && !irohUsable) return (sent: false, error: null);
    final peerId = contact.deviceId;
    final id = 'group-file:$eventId:$request';
    final network = _blockNetwork;
    final striper = _blockStriperFor(peerId);
    Object? lastError;
    var delivered = false;
    var withheld = false;
    bool active() => identical(network, _blockNetwork) && current();
    bool ready() => !delivered && active();
    void beforeHandoff() {
      if (!ready()) {
        throw const TransportSendCancelled('Group file handoff retired.');
      }
    }

    ContactRecord? member() {
      final group = _groupById(groupId);
      return group == null ? null : _groupMemberContact(group, peerId);
    }

    Future<bool> sendOnLan([GroupCableFileEndpoint? alternate]) async {
      beforeHandoff();
      final live = member();
      final expected = alternate ?? endpoint;
      final target = live == null ? null : _groupLanDirectEndpoint(live);
      if (lan == null ||
          expected == null ||
          !identical(lan, _lanDirectChannel) ||
          live == null ||
          target == null ||
          target.host != expected.host ||
          target.port != expected.port ||
          (target is GroupCableFileEndpoint ||
                  expected is GroupCableFileEndpoint) &&
              !identical(target, expected) ||
          !_lanDirectEndpointUsable(target) ||
          !_effectiveTransports(live).lan ||
          !_fileBlocksAllowed(live, TransportKind.lan, sizeBytes)) {
        throw const TransportSendCancelled('Group LAN route changed.');
      }
      final generation = target.successGeneration;
      var accepted = false;
      try {
        accepted = await lan.putAttachmentBlock(
          host: target.host,
          port: target.port,
          block: LanAttachmentBlock(
            attachmentId: id,
            index: 0,
            hash: sealed.hash,
            ciphertext: sealed.bytes,
          ),
          timeout: MessengerController._binaryLanBlockTimeout,
        );
      } on TransportSendCancelled {
        rethrow;
      } catch (error) {
        lastError = error;
      }
      beforeHandoff();
      final latest = member();
      if (!identical(lan, _lanDirectChannel) || latest == null) {
        throw const TransportSendCancelled('Group LAN channel retired.');
      }
      if (target is GroupCableFileEndpoint) {
        if (!_cableIdentityMatches(latest) ||
            _cable?.recordGroupFileOutcome(
                  target,
                  generation: generation,
                  accepted: accepted,
                  cooldown: MessengerController._lanDirectCooldown,
                ) !=
                true) {
          throw const TransportSendCancelled('Group cable proof retired.');
        }
        // A second authenticated address can take this immutable frame
        // without waiting for another provider request or leaving LAN.
        if (!accepted && alternate == null) {
          final next = _groupCableFileEndpoint(latest);
          if (next != null && next.host != target.host) {
            return sendOnLan(next);
          }
        }
      } else {
        final liveTarget = _groupLanDirectEndpoint(latest);
        if (liveTarget == null ||
            liveTarget.host != target.host ||
            liveTarget.port != target.port) {
          throw const TransportSendCancelled('Group LAN channel retired.');
        }
        _recordLanDirectPutOutcome(peerId, expected, accepted);
      }
      delivered = accepted;
      if (!accepted) {
        appendDebugLog('Group file LAN block failed. Trying another route.');
      }
      return accepted;
    }

    Future<bool> sendOnIroh() async {
      beforeHandoff();
      final allowRelay = !lanUsable || !_lanProvenFor(peerId);
      withheld |= !allowRelay && _irohRelayEnabledFor(contact);
      try {
        final receipt = await _deliverIrohAttachmentRange(
          beginAttempt: ready,
          contact: contact,
          groupMember: member,
          allowRelay: allowRelay,
          sizeBytes: sizeBytes,
          range: AttachmentRange(
            beforeHandoff: beforeHandoff,
            attachmentId: id,
            offset: 0,
            bytes: sealed.bytes,
            sha256Base64: base64Encode(sealed.hash),
          ),
        );
        beforeHandoff();
        return delivered = receipt != null;
      } on TransportSendCancelled {
        rethrow;
      } catch (error) {
        beforeHandoff();
        lastError = error;
        return false;
      }
    }

    final sent = await _sendBlockStriped(
      striper,
      [if (lanUsable) _BlockRoute.lanBinary, if (irohUsable) _BlockRoute.iroh],
      bytes: sealed.bytes.length,
      send: (route) =>
          route == _BlockRoute.lanBinary ? sendOnLan() : sendOnIroh(),
      stillActive: active,
    );
    if (sent) return (sent: true, error: null);
    // Iroh may have tried only a direct route before LAN failed. Give
    // this same sealed frame one chance to use an authorized relay.
    if (withheld &&
        ready() &&
        !_lanProvenFor(peerId) &&
        _irohRelayEnabledFor(contact)) {
      final recovered = await _sendBlockStriped(
        striper,
        const [_BlockRoute.iroh],
        bytes: sealed.bytes.length,
        send: (_) => sendOnIroh(),
        stillActive: active,
      );
      if (recovered) return (sent: true, error: null);
    }
    return (sent: false, error: lastError);
  }

  Future<DeliveryReceipt?> _deliverIrohAttachmentRange({
    required bool Function() beginAttempt,
    required ContactRecord contact,
    required AttachmentRange range,
    required bool allowRelay,
    required int sizeBytes,
    ContactRecord? Function()? groupMember,
  }) async {
    const kind = TransportKind.iroh;
    final registry = _transportRegistry;
    final registration = registry?.registrationFor(
      defaultTransportInstance(kind),
    );
    if (registry == null || registration == null) return null;
    final adapter = registry.adapterForRegistration(registration);
    if (adapter == null) return null;

    ContactRecord? authorizedPeer() {
      if (!beginAttempt() ||
          !conestActive ||
          !identical(registry, _transportRegistry) ||
          !identical(registry.adapterForRegistration(registration), adapter)) {
        return null;
      }
      final live = groupMember == null
          ? _indexedContactByDeviceId(contact.deviceId)
          : groupMember();
      final global = _snapshot.identity?.connectivity;
      if (live == null ||
          global == null ||
          (groupMember == null
              ? !live.canSendOutbound || !contact.sameRecipientAs(live)
              : live.pendingVerification ||
                    live.isArchived ||
                    live.deviceId != contact.deviceId ||
                    live.accountId != contact.accountId ||
                    live.publicKeyBase64 != contact.publicKeyBase64 ||
                    live.signingPublicKeyBase64 !=
                        contact.signingPublicKeyBase64) ||
          !live.hasPinnedIrohIdentity ||
          live.irohEndpointId != contact.irohEndpointId ||
          !_effectiveTransports(live).online ||
          !_irohFileAllowed(sizeBytes) ||
          !_fileBlocksAllowed(live, kind, sizeBytes)) {
        return null;
      }
      final policy = live.routing.effectivePolicy(kind, global);
      return policy == TransportPolicy.automatic ||
              policy == TransportPolicy.preferred
          ? live
          : null;
    }

    final live = authorizedPeer();
    if (live == null) return null;
    final peer = _transportPeerForContact(live, allowRelay: allowRelay);
    bool permitted() {
      final current = authorizedPeer();
      // The bridge may move an initially direct stream to a relay,
      // so check the permission sent to the bridge, not the last path.
      return current != null &&
          (!peer.allowRelay || _irohRelayEnabledFor(current));
    }

    final routes = await adapter.discoverRoutes(peer);
    Object? lastError;
    for (final route in routes) {
      if (route.transport != kind ||
          (groupMember != null && !route.permitsPayload(range.bytes.length)) ||
          (!peer.allowRelay && route.path == TransportPathKind.relayed)) {
        continue;
      }
      // An immutable range can retry once after socket churn. The adapter
      // may also discard stale address hints during a live attempt.
      for (var attempt = 0; attempt < 2; attempt++) {
        if (!permitted()) return null;
        final handoff = RangeHandoff(range, permitted);
        try {
          final receipt = await adapter
              .sendAttachmentRange(
                peer: peer,
                route: route,
                range: handoff.range,
              )
              .timeout(const Duration(seconds: 45));
          if (!permitted()) return null;
          if (receipt.accepted) return receipt;
          lastError = StateError('Iroh route rejected attachment range.');
        } on TransportSendCancelled {
          return null;
        } catch (error) {
          lastError = error;
          appendDebugLog(
            'Iroh attachment route ${route.path.name} failed for '
            '${range.attachmentId} at ${range.offset} '
            '(attempt ${attempt + 1}/2): ${error.runtimeType}',
          );
        } finally {
          handoff.retire();
        }
        if (attempt == 0 && permitted()) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
    }
    if (lastError != null) throw lastError;
    return null;
  }
}

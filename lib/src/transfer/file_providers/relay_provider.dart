part of '../../messenger_controller.dart';

/// Sender-side upload progress is distinct from receiver-verified bytes.
extension RelayCopyProgress on MessengerController {
  /// Bytes authenticated and written back to the sender's private spool.
  int? relayRecoveryVerifiedBytes(String id) {
    final recovery = _recoveringRelaySpools[id];
    if (_disposed || recovery == null || recovery.stopped) return null;
    return recovery.verifiedBytes;
  }

  int? relayCopyUploadedBytes(String id) {
    final left = _leftBlobs[id];
    if (left == null || !left.uploading) return null;
    final state = _outboundAttachments[id];
    if (state == null ||
        _disposed ||
        state.paused ||
        state.relayCopyAnnounced ||
        state.peerDeviceId != left.peerDeviceId) {
      return null;
    }
    return left.uploadedBytes;
  }
}

/// Relay blobs share the request window, authenticated decrypt, partial
/// journal and recipient completion path with ordinary attachment blocks.
extension _RelayProvider on MessengerController {
  static final _expiries = Expando<RelayExpiryQueue>();
  static final _suspended = Expando<bool>();
  static final _relayPermissions = Expando<Object>();
  static final _withdrawnUploads = Expando<Set<String>>();

  /// Registration belongs to the initiating profile and exact pinned
  /// route. A token must reach durable storage before stores or file
  /// uploads can use it, even when another vault write is in progress.
  Future<void> _registerFileRelay(
    PeerEndpoint relay, {
    String? invite,
    String? password,
  }) async {
    final owner = appModeOwner;
    final me = _requireIdentity();
    bool configured() =>
        identity?.configuredRelays.any(
          (r) => r.routeKey == relay.routeKey && r.path == relay.path,
        ) ==
        true;
    final wasConfigured = configured();
    bool live() =>
        _fileRoutesActive &&
        owner != null &&
        identical(owner, appModeOwner) &&
        me.deviceId == identity?.deviceId &&
        me.accountId == identity?.accountId &&
        me.signingPublicKeyBase64 == identity?.signingPublicKeyBase64 &&
        (!wasConfigured || configured());
    if (!live()) throw StateError('Relay registration cancelled.');
    final hidden = isHiddenRouteProtocol(relay.protocol);
    if (hidden) {
      if (!wasConfigured || relay.path?.isNotEmpty != true) {
        throw StateError('Hidden relay address is not configured.');
      }
      _registerHiddenRoute(relay);
    }
    final key = await _requireOperationalRelayPin(
      relay,
      refreshRegistration: false,
    );
    if (key == null) throw StateError('Relay identity is not known yet.');
    final previous = _snapshot.relayTokens[key];
    bool current() =>
        live() &&
        _pinnedIdentityKeyForRoute(relay) == key &&
        _snapshot.relayTokens[key] == previous;
    if (!current()) throw StateError('Relay registration cancelled.');
    final token = await _relayClient.register(
      host: relay.host,
      port: relay.port,
      protocol: hidden ? relay.protocol : PeerRouteProtocol.tcp,
      expectedIdentityPublicKeyBase64: key,
      accountSecret: base64Decode(
        me.signingPrivateKeyBase64 ??
            (throw StateError('This installation has no signing key.')),
      ),
      invite: invite,
      password: password,
      stillAllowed: current,
    );
    if (!current()) throw StateError('Relay registration cancelled.');
    await _publishVaultDecision(
      current: current,
      apply: (source) =>
          source.copyWith(relayTokens: {...source.relayTokens, key: token}),
    );
    if (!live() ||
        _pinnedIdentityKeyForRoute(relay) != key ||
        _snapshot.relayTokens[key] != token) {
      throw StateError('Relay registration cancelled.');
    }
    RelayClient.setRelayTokens(_snapshot.relayTokens);
    _reviewRelayBindings();
    notifyListeners();
  }

  /// Apply a relay configuration change synchronously. Removing one
  /// destination cannot retire an independent GET or PUT on another one.
  void _reviewRelayBindings() {
    if (!_fileRoutesActive) return;
    // Removing a legacy or longer-lived route can expose an earlier
    // deadline on the only advertised copy that is still registered.
    for (final entry in _leftBlobs.entries) {
      if (entry.value.announcement != null) {
        _watchRelayExpiry(entry.key, entry.value);
      }
    }
    for (final id in _leavingBlobs) {
      final left = _leftBlobs[id];
      final state = _outboundAttachments[id];
      if (state == null || left == null) continue;
      if (left.uploading) {
        for (final route in left.relays.keys) {
          if (!_registeredRelayRoute(left, route)) {
            (_withdrawnUploads[left] ??= <String>{}).add(route);
          }
        }
      } else if (left.uploads.keys.any(
        (key) => !_registeredRelayRoute(left, key),
      )) {
        // A reminder may already contain the retired route's read grant.
        // A future offer will select only the remaining authorized routes.
        _relayPermissions[state] = Object();
      }
    }
    for (final recovery in _recoveringRelaySpools.values) {
      recovery.reviewRoutes?.call();
    }
    _reviewRelayPermissions();
  }

  /// A permission that was withdrawn and then granted again cannot revive
  /// work from before the withdrawal. A fresh request rechecks the grant.
  void _reviewRelayPermissions({String? peerId}) {
    if (!_fileRoutesActive) return;
    bool matches(String id) => peerId == null || id == peerId;
    for (final id in _leavingBlobs) {
      final state = _outboundAttachments[id];
      if (state != null &&
          matches(state.peerDeviceId) &&
          !_mayLeaveBlobs(state.recipient, state.descriptor.sizeBytes)) {
        _relayPermissions[state] = Object();
      }
    }
    for (final recovery in _recoveringRelaySpools.values) {
      if (!matches(recovery.peer)) continue;
      final session = recovery.session;
      final current = _relayContact(recovery.peer);
      if (!_blobUploadAllowed ||
          !identical(_transferSessionById(session.id), session) ||
          current == null ||
          !_transferRecipientMatches(session, current) ||
          current.signingPublicKeyBase64 !=
              session.relayBlobOffer?['peerSigningKey'] ||
          !_relayPolicyAllows(current, session.attachment.sizeBytes)) {
        recovery.stop();
      }
    }
    for (final state in _inboundAttachments.values) {
      if (state.blobRelays.isEmpty || !matches(state.peerDeviceId)) continue;
      final before = state.sources.sources;
      _refreshRelayProviders(state);
      if (listEquals(before, state.sources.sources)) continue;
      // Refill only after this settings turn has also applied automatic
      // download limits and retired any unrelated carrier permissions.
      scheduleMicrotask(() {
        if (!_fileRoutesActive ||
            !identical(_inboundAttachments[state.descriptor.id], state) ||
            state.paused ||
            state.finalizing ||
            !state.accepted ||
            state.awaitingAcceptance ||
            state.recoverCheckpoint ||
            state.partialPath == null) {
          return;
        }
        final peer = _relayContact(state.peerDeviceId);
        if (peer != null) _startInboundRequestWindow(state, peer);
      });
    }
    if (peerId == null) {
      _wakeBlobWaiters();
    } else {
      for (final id in _blobWaiters.keys.toList(growable: false)) {
        if (_outboundAttachments[id]?.peerDeviceId == peerId) {
          _blobWaiters.remove(id)?.call();
        }
      }
    }
  }

  bool get _fileRoutesActive =>
      !_disposed && conestActive && _suspended[this] != true;

  /// Client-only mode stops Conest immediately, before the mode save or
  /// platform shutdown can yield. Keep the queue, user pauses, durable
  /// progress and advertised copies. A mode change is not a cancellation.
  void _suspendFileRoutes() {
    if (_suspended[this] == true) return;
    _suspended[this] = true;
    _resetBlockRoutes();
    _barriers[this]?.retireAll();
    for (final state in _inboundAttachments.values) {
      state.retryTimer?.cancel();
      state.nextRetryAt = null;
      state.resetBlockRequests(routesChanged: true);
    }

    // Keep the original primary before any small-file fast lane, then
    // the existing queue. Parked lost-offer retries may have no queue row.
    final pending = <String, Set<String>>{};
    void park(String id) {
      final state = _outboundAttachments[id];
      if (state == null) return;
      state.nextRetryAt = null;
      state.lastPolledChunkAt = null;
      (pending[state.peerDeviceId] ??= {}).add(id);
    }

    _activeOutboundByContact.values.forEach(park);
    _fastOutboundByContact.values.forEach(park);
    for (final entry in _outboundQueueByContact.entries) {
      (pending[entry.key] ??= {}).addAll(entry.value);
    }
    _outboundRetryTimers.keys.forEach(park);
    for (final entry in pending.entries) {
      _outboundQueueByContact[entry.key] = entry.value.toList();
    }
    _activeOutboundByContact.clear();
    _fastOutboundByContact.clear();
    for (final timers in [
      _outboundStallTimers,
      _fastOutboundTimers,
      _outboundRetryTimers,
      _blobLeaveTimers,
    ]) {
      for (final timer in timers.values) {
        timer.cancel();
      }
      timers.clear();
    }
    for (final state in _outboundAttachments.values) {
      state.backgroundBlobCheck = null;
    }
    _blobWaiters.clear();
  }

  /// The runtime starts the ordinary outbound queues after this call.
  /// Only reopen request windows that were interrupted by a mode change.
  void _resumeFileRoutes() {
    if (_disposed || !conestActive || _suspended[this] != true) return;
    _suspended[this] = null;
    _wakeBlobWaiters();
    for (final state in _inboundAttachments.values.toList(growable: false)) {
      if (!_fileRoutesActive) return;
      if (state.paused ||
          !state.accepted ||
          state.awaitingAcceptance ||
          state.finalizing ||
          state.recoverCheckpoint ||
          (state.fromOwnDevice && !_ownTransferAllowed(state)) ||
          state.partialPath == null ||
          !identical(_inboundAttachments[state.descriptor.id], state)) {
        continue;
      }
      final peer = _relayContact(state.peerDeviceId);
      if (peer != null) _resumeInboundWindow(state, peer);
    }
  }

  void _forgetRelayExpiry(String id) => _expiries[this]?.schedule(id, null);

  void _clearRelayExpiry() {
    _expiries[this]?.clear();
    _expiries[this] = null;
  }

  /// A reset, reload or disposal owns every outstanding relay timer. Do
  /// not take back the previous profile's blobs here. A restored session
  /// can still use them, and only its owner may authorize deletion.
  void _retireRelayProviders() {
    _suspended[this] = null;
    for (final timer in _blobLeaveTimers.values) {
      timer.cancel();
    }
    _blobLeaveTimers.clear();
    _blobWaiters.clear();
    _blobAttempts.clear();
    _relayTokenRefreshes.clear();
    _clearRelayExpiry();
    _barriers[this]?.retireAll();
    _leavingBlobs.clear();
    _leftBlobs.clear();
    _stopRelayRecoveries();
    _recoveringRelaySpools.clear();
    for (final state in _outboundAttachments.values) {
      state.backgroundBlobCheck = null;
      state.relayCopyAnnounced = false;
    }
  }

  void _watchRelayExpiry(String id, LeftBlobs left) {
    final deadline = left.finalExpiryWhere(
      (route) => _registeredRelayRoute(left, route),
    );
    if (deadline == null) {
      _forgetRelayExpiry(id);
      return;
    }
    final queue = _expiries[this] ??= RelayExpiryQueue(
      () => _now().millisecondsSinceEpoch,
      () {
        // The label in the message row also depends on this state.
        if (!_disposed) notifyListeners();
      },
    );
    queue.schedule(id, deadline);
  }

  /// Losing the last registered pin makes a copy unusable for retries.
  /// Keep ownership evidence for cleanup, never dispatch to a replacement
  /// server under the original announcement.
  bool _relayCopyAvailable(String id) {
    final left = _leftBlobs[id];
    final offer = left?.announcement;
    return !_disposed &&
        left != null &&
        offer != null &&
        offer.attachmentId == id &&
        offer.relays.any(
          (route) =>
              left.uploads.containsKey(route) &&
              _registeredRelayRoute(left, route),
        );
  }

  bool _hasRelayCopy(String id) =>
      _leftBlobs[id]?.uploading == true || _relayCopyAvailable(id);

  Future<void> _noteRelayCopyAnnounced(
    _OutboundAttachmentState state,
    BlobAnnouncement announcement,
    Map<PeerEndpoint, String> relays,
    ContactRecord contact,
    bool Function() permitted,
  ) async {
    final id = announcement.attachmentId;
    final session = _transferSessionById(id);
    if (session == null ||
        session.direction != TransferDirection.outbound ||
        session.messageId != state.messageId ||
        session.state == TransferState.canceled ||
        session.state == TransferState.completed ||
        state.peerDeviceId != contact.deviceId ||
        !_mayLeaveBlobs(contact, state.descriptor.sizeBytes)) {
      return;
    }
    state.relayCopyAnnounced = true;
    // Keep an encrypted, bounded recovery record only for our own spool.
    // Completion or cancellation drops this along with the relay copy.
    if (session.sourceKind == TransferSourceKind.privateSpool) {
      _upsertTransferSession(
        session.copyWith(
          relayBlobOffer: {
            ...announcement.toJson(),
            'peerSigningKey': contact.signingPublicKeyBase64,
            'pins': {
              for (final entry in relays.entries)
                if (announcement.relays.contains(entry.key.routeKey))
                  entry.key.routeKey: entry.value,
            },
          },
        ),
      );
      await _saveSnapshotSilently(notify: false);
    }
    if (!_disposed && identical(_outboundAttachments[id], state)) {
      // The receiver may have started directly during the vault write.
      // Never retire that lane on behalf of an earlier relay upload.
      if (permitted()) _parkRelayCopy(contact, state, retryIfLost: true);
      notifyListeners();
    }
  }

  /// The relay has a complete copy. Keep the spool and receipt state but
  /// give the next file the upload slot. A lost offer can still be retried
  /// through the ordinary two lanes, without uploading the bytes again.
  void _parkRelayCopy(
    ContactRecord contact,
    _OutboundAttachmentState state, {
    bool retryIfLost = false,
  }) {
    final id = state.descriptor.id;
    if (!_fileRoutesActive ||
        state.paused ||
        !identical(_outboundAttachments[id], state) ||
        !_isActiveOutbound(contact.deviceId, id) ||
        !relayCopyAnnounced(id)) {
      return;
    }
    _clearActiveOutbound(contact.deviceId, id);
    unawaited(state.closeFile().catchError((Object _) {}));
    _outboundRetryTimers.remove(id)?.cancel();
    _pumpOutboundQueue(contact);
    // One delayed offer after the original announcement. Further attempts
    // are event-driven (foreground return or a manual retry).
    if (!retryIfLost) return;
    late final Timer timer;
    timer = Timer(RouteLifecycle.reconnect(6), () {
      if (!identical(_outboundRetryTimers[id], timer)) return;
      _outboundRetryTimers.remove(id);
      if (!_fileRoutesActive ||
          state.paused ||
          !identical(_outboundAttachments[id], state)) {
        return;
      }
      final peer = _acceptedFileRecipient(state.recipient);
      if (peer == null ||
          peer.signingPublicKeyBase64 != contact.signingPublicKeyBase64) {
        return;
      }
      _enqueueOutbound(peer, id);
      _pumpOutboundQueue(peer);
    });
    _outboundRetryTimers[id] = timer;
  }

  /// The file [attachmentId] is done another way, was declined or was
  /// cancelled: its blobs are taken back from the relays (what is missed
  /// expires). [fromDeviceId] is the device that said so, when one did.
  void _dropLeftBlobs(String attachmentId, {String? fromDeviceId}) {
    _stopRelayRecovery(attachmentId, fromDeviceId: fromDeviceId);
    final left = _leftBlobs[attachmentId] ?? _savedRelayUploads(attachmentId);
    final state = _outboundAttachments[attachmentId];
    bool ownsTimer(String peer) {
      if (state != null) return state.peerDeviceId == peer;
      if (left != null) return left.peerDeviceId == peer;
      final session = _transferSessionById(attachmentId);
      return session != null &&
          session.direction == TransferDirection.outbound &&
          session.peerDeviceIds.singleOrNull == peer;
    }

    if (fromDeviceId == null || ownsTimer(fromDeviceId)) {
      _blobLeaveTimers.remove(attachmentId)?.cancel();
      _blobWaiters.remove(attachmentId);
      _blobAttempts.remove(attachmentId);
      state?.backgroundBlobCheck = null;
    }
    if (left == null ||
        (fromDeviceId != null && left.peerDeviceId != fromDeviceId)) {
      return;
    }
    _leftBlobs.remove(attachmentId);
    _forgetRelayExpiry(attachmentId);
    unawaited(_deleteLeftBlobs(attachmentId, left));
  }

  bool get _blobUploadAllowed {
    if (!_fileRoutesActive) return false;
    final cost = _networkCostClass;
    return _energyPolicy.modeFor(cost) != EnergyMode.saver &&
        cost == NetworkCostClass.unmetered;
  }

  // Look up live contact data after every asynchronous boundary. A
  // caller-owned list may have been reordered in place.
  ContactRecord? _relayContact(String deviceId) =>
      _indexedContactByDeviceId(deviceId) ?? _contactByDeviceId(deviceId);

  bool _mayLeaveBlobs(ContactRecord contact, int sizeBytes) {
    final current = _relayContact(contact.deviceId);
    return current != null &&
        current.signingPublicKeyBase64 == contact.signingPublicKeyBase64 &&
        _relayPolicyAllows(current, sizeBytes);
  }

  /// Call only with the live row just read for this handoff.
  bool _relayPolicyAllows(ContactRecord current, int sizeBytes) {
    final prefs = identity?.connectivity;
    if (!_fileRoutesActive ||
        prefs == null ||
        !current.canSendOutbound ||
        !_effectiveTransports(current).online ||
        !_fileBlocksAllowed(current, TransportKind.conestRelay, sizeBytes)) {
      return false;
    }
    final policy = current.routing.effectivePolicy(
      TransportKind.conestRelay,
      prefs,
    );
    return policy == TransportPolicy.automatic ||
        policy == TransportPolicy.preferred;
  }

  // An identical handoff can arrive again over a second envelope path. Do
  // not throw away reads already in flight, or overwrite a changed binding.
  bool _sameRelaySources(
    _InboundAttachmentState state,
    ContactRecord sender,
    BlobAnnouncement announcement,
    Map<String, ({PeerEndpoint endpoint, String pin})> relays,
  ) {
    final previous = state.blobs;
    if (previous == null ||
        state.blobPeerKey != sender.publicKeyBase64 ||
        state.blobPeerSigningKey != sender.signingPublicKeyBase64 ||
        state.blobRelays.length != relays.length) {
      return false;
    }
    var reading = false;
    for (final entry in relays.entries) {
      final bound = state.blobRelays[entry.key];
      if (bound == null ||
          bound.pin != entry.value.pin ||
          bound.endpoint.routeKey != entry.value.endpoint.routeKey ||
          bound.endpoint.path != entry.value.endpoint.path) {
        return false;
      }
      if (state.sources.inFlightOn(BlockSource.relayBlob(entry.key)) > 0) {
        reading = true;
      }
    }
    return reading && previous.sameOffer(announcement);
  }

  // An unsuccessful provider read uses the same bounded wakeup as a
  // failed peer handoff. No extra timers per block, even for a whole
  // window of failed reads. The ordinary stall timer remains a backstop.
  void _scheduleBlockRefill(
    _InboundAttachmentState state, {
    BlockSource? failed,
    int? index,
  }) {
    final delay = failed == null || index == null
        ? null
        : state.sources.refillAfterFailure(failed, index);
    state.wakeups.requestRefill(() {
      if (_disposed ||
          !identical(_inboundAttachments[state.descriptor.id], state) ||
          state.paused ||
          !state.accepted ||
          state.awaitingAcceptance ||
          state.finalizing ||
          state.recoverCheckpoint ||
          state.retryFinalCheckpoint ||
          state.partialPath == null) {
        return;
      }
      final peer = _relayContact(state.peerDeviceId);
      if (peer != null) _startInboundRequestWindow(state, peer);
    }, wait: delay);
  }

  bool _relayCanCarryBlob(PeerEndpoint relay) =>
      relay.kind == PeerRouteKind.relay &&
      RelayClient.supportsSessionProtocol(relay.protocol) &&
      (!isHiddenRouteProtocol(relay.protocol) ||
          relay.path?.isNotEmpty == true);

  bool _relayReadAllowed(
    _InboundAttachmentState state,
    String route,
    ContactRecord? peer,
  ) {
    final bound = state.blobRelays[route];
    return _fileRoutesActive &&
        _networkCostClass != NetworkCostClass.offline &&
        !state.fromOwnDevice &&
        state.blobs?.expired(route, _now().millisecondsSinceEpoch) == false &&
        bound != null &&
        _relayCanCarryBlob(bound.endpoint) &&
        bound.pin.isNotEmpty &&
        bound.endpoint.routeKey == route &&
        _pinnedIdentityKeyForRoute(bound.endpoint) == bound.pin &&
        identity?.configuredRelays.any(
              (r) => r.routeKey == route && r.path == bound.endpoint.path,
            ) ==
            true &&
        peer != null &&
        peer.deviceId == state.peerDeviceId &&
        peer.publicKeyBase64 == state.blobPeerKey &&
        peer.signingPublicKeyBase64 == state.blobPeerSigningKey &&
        _relayPolicyAllows(peer, state.descriptor.sizeBytes);
  }

  // A synchronously rejected provider must not be reselected by the
  // same top-up loop when all peer slots are occupied. Retain the pinned
  // offer separately so a later permission or connectivity event can
  // restore just that source, without resurrecting a corrupt provider.
  void _refreshRelayProviders(_InboundAttachmentState state) {
    if (state.blobRelays.isEmpty) return;
    final peer = _relayContact(state.peerDeviceId);
    for (final route in state.blobRelays.keys) {
      final released = state.sources.updateRelayAvailability(
        route,
        allowed: _relayReadAllowed(state, route, peer),
      );
      if (released.isNotEmpty) state.requestedInFlight.removeAll(released);
    }
  }

  /// A carrier-only registry does not imply a file path. For example, an
  /// automatic Tor policy cannot send blocks through a Matrix adapter.
  bool _hasAllowedFileRoute(ContactRecord contact, int sizeBytes) {
    final policies = _contentPolicies(
      contact,
      contentClassOfEnvelope(
        'attachment_chunk_request',
        fileSizeBytes: sizeBytes,
      ),
    );
    final registry = _transportRegistry;
    if (registry != null) {
      for (final adapter in registry.adapters) {
        final policy = policies[adapter.kind];
        if (adapter.kind.carriesBulk &&
            (policy == TransportPolicy.automatic ||
                policy == TransportPolicy.preferred)) {
          return true;
        }
      }
    }
    final effective = _effectiveTransports(contact);
    return _candidateRoutesForContact(
      contact,
    ).any((route) => _legacyRouteAllowed(route, effective, policies));
  }

  /// The ordinary peer may have no route capable of carrying blocks.
  /// Once the current policy and descriptor have admitted a provider,
  /// restart the watchdog cancelled when that peer route disappeared.
  bool _resumeInboundSourceWindow(
    _InboundAttachmentState state,
    ContactRecord sender,
  ) {
    if (!_fileRoutesActive || state.finalizing || state.retryFinalCheckpoint) {
      return false;
    }
    if (!state.sources.hasProviderRoute &&
        !_hasAllowedFileRoute(
          _relayContact(state.peerDeviceId) ?? sender,
          state.descriptor.sizeBytes,
        )) {
      return false;
    }
    state.noFileRoute = false;
    final id = state.descriptor.id;
    _setTransferSessionState(id, TransferState.reconnecting);
    _scheduleAttachmentRetry(id);
    return true;
  }

  Future<void> _fetchBlobBlock(
    _InboundAttachmentState state,
    BlockSource source,
    ContactRecord primary,
    int index,
  ) async {
    final lease = state.sources.claimProvider(index, source);
    if (lease == null) return;
    final turn = state.sources.requestTurn(index, source);
    final owner = _contactApprovalGeneration;
    final descriptor = state.descriptor;
    final id = descriptor.id;
    final blobs = state.blobs;
    final binding = state.blobRelays[source.id];
    final relay = binding?.endpoint;
    final pin = binding?.pin;
    bool attached() =>
        lease.current &&
        !_disposed &&
        identical(owner, _contactApprovalGeneration) &&
        identical(_inboundAttachments[id], state) &&
        identical(blobs, state.blobs) &&
        state.requestedInFlight.contains(index) &&
        !state.received.contains(index);
    bool current() {
      if (!attached() ||
          !state.accepted ||
          state.paused ||
          state.awaitingAcceptance ||
          state.partialPath == null ||
          state.recoverCheckpoint ||
          state.retryFinalCheckpoint ||
          state.finalizing ||
          state.fromOwnDevice ||
          blobs == null ||
          blobs.attachmentId != id ||
          index < 0 ||
          index >= blobs.blobHashes.length ||
          relay == null ||
          state.blobRelays[source.id] != binding) {
        return false;
      }
      final contact = _relayContact(state.peerDeviceId);
      return contact != null &&
          contact.deviceId == primary.deviceId &&
          contact.accountId == primary.accountId &&
          contact.pairingRequestId == primary.pairingRequestId &&
          _relayReadAllowed(state, source.id, contact);
    }

    var awaitingRelay = false;
    try {
      if (blobs == null || relay == null || pin == null || !current()) {
        if (attached()) {
          state.requestedInFlight.removeAll(state.sources.remove(source));
        }
        return;
      }
      final size =
          min(
            descriptor.chunkSize,
            descriptor.sizeBytes - index * descriptor.chunkSize,
          ) +
          16;
      final timeout = blobs.readTimeoutMs(
        source.id,
        size,
        _now().millisecondsSinceEpoch,
      );
      if (timeout == null) return;
      awaitingRelay = true;
      _registerHiddenRoute(relay);
      final bytes = await lease.wait(
        Future<Uint8List>.sync(
          () => _relayClient.getBlob(
            stillAllowed: current,
            cancelled: lease.cancelled,
            host: relay.host,
            port: relay.port,
            protocol: relay.protocol,
            hash: blobs.blobHashes[index],
            size: size,
            secret: blobs.readSecret,
            expectedIdentityPublicKeyBase64: pin,
          ),
        ),
        timeoutMs: timeout,
      );
      awaitingRelay = false;
      if (bytes == null || !current()) return;
      await _handleAttachmentChunkBytes(
        primary,
        attachmentId: id,
        index: index,
        packedBytes: bytes,
        expectedHash: blobs.plainHashes[index],
        route: MessageRoute.conestRelay,
        via: source,
        providerCurrent: current,
      );
    } catch (error) {
      if (attached()) appendDebugLog('Blob fetch failed: ${error.runtimeType}');
    } finally {
      // A replacement may have the same index, relay and even hash. Only
      // retire the original request. A peer hedge still owns its own slot.
      if (attached()) {
        // A busy local decryptor, a paused writer or a permission change
        // says nothing about network health. An actual corrupt block was
        // already retired by the authenticated block handler.
        final failed = awaitingRelay && current();
        if (failed) {
          state.sources.failed(index, source);
        } else {
          state.sources.cancelRequest(index, source, turn);
        }
        if (!state.sources.hasRequest(index)) {
          state.requestedInFlight.remove(index);
          _scheduleBlockRefill(
            state,
            failed: failed ? source : null,
            index: index,
          );
        }
        if (state.retryTimer?.isActive != true) _scheduleAttachmentRetry(id);
      }
    }
  }

  /// Cleanup is restricted to this profile's upload list and original pin.
  static final _barriers = Expando<RelayCleanupBarrier>();

  RelayCleanupBarrier get _relayCleanup =>
      _barriers[this] ??= RelayCleanupBarrier();

  void _scheduleBlobLeave(
    ContactRecord contact,
    _OutboundAttachmentState state, {
    required bool viaRelay,
  }) {
    final descriptor = state.descriptor;
    if (!_fileRoutesActive ||
        descriptor.chunkSize != MessengerController._attachmentChunkSize ||
        state.requiresLan ||
        state.servesOwnDevice ||
        !contact.featureCapabilities.contains(
          ApplicationCapability.relayBlobAttachmentsV1,
        )) {
      return;
    }
    final id = descriptor.id;
    final owner = _contactApprovalGeneration;
    bool current() =>
        !_disposed &&
        identical(owner, _contactApprovalGeneration) &&
        identical(_outboundAttachments[id], state);
    if (!current()) return;

    // Exactly one timer or event waiter per file. A callback captured
    // before cancellation must not clear a replacement file's new timer.
    late final void Function() check;
    void arm(Duration wait) {
      _blobWaiters.remove(id);
      _blobLeaveTimers.remove(id)?.cancel();
      late final Timer timer;
      timer = Timer(wait, () {
        if (!identical(_blobLeaveTimers[id], timer)) return;
        _blobLeaveTimers.remove(id);
        check();
      });
      _blobLeaveTimers[id] = timer;
    }

    Future<void> leave(bool midTransfer) async {
      final pauseTurn = state.pauseTurn;
      final peerPauseTurn = state.peerPauseTurn;
      final network = _blockNetwork;
      final permission = _relayPermissions[state];
      try {
        await _uploadRelayCopy(contact, state, midTransfer: midTransfer);
      } on TransportSendCancelled {
        // A permission change may have retired the announcement.
      } catch (error) {
        appendDebugLog('Could not leave blobs for $id: ${error.runtimeType}');
      }
      if (!current() ||
          _hasRelayCopy(id) ||
          _blobLeaveTimers.containsKey(id) ||
          _blobWaiters.containsKey(id)) {
        return;
      }
      // A pause during an active PUT should not cost a retry or delay a
      // resume by the full backoff interval.
      if (state.paused ||
          !identical(network, _blockNetwork) ||
          !identical(permission, _relayPermissions[state]) ||
          !_blobUploadAllowed ||
          !_mayLeaveBlobs(contact, descriptor.sizeBytes) ||
          state.pauseTurn != pauseTurn ||
          state.peerPauseTurn != peerPauseTurn) {
        check();
        return;
      }
      final attempts = (_blobAttempts[id] ?? 0) + 1;
      _blobAttempts[id] = attempts;
      final wait = ProviderCoordinator.retryBlob(
        attempts,
        MessengerController.blobSlowAfter,
      );
      if (wait != null) arm(wait);
    }

    check = () {
      if (!current()) return;
      state.backgroundBlobCheck = null;
      _blobLeaveTimers.remove(id)?.cancel();
      _blobWaiters.remove(id);
      if (_hasRelayCopy(id) || _leavingBlobs.contains(id)) {
        return;
      }
      final last = state.lastChunkAt ?? state.activatedAt;
      final stall = MessengerController.blobSlowAfter;
      final plan = ProviderCoordinator.relayDispatch(
        total: descriptor.effectiveChunkCount,
        served: state.servedBlocks.length,
        blocked:
            state.paused ||
            !_blobUploadAllowed ||
            !_mayLeaveBlobs(contact, descriptor.sizeBytes) ||
            identity?.configuredRelays.any(
                  (r) => _registeredSpoolPin(r) != null,
                ) !=
                true,
        idle: last == null ? stall : DateTime.now().toUtc().difference(last),
        stall: stall,
      );
      switch (plan.action) {
        case RelayDispatch.stop:
          return;
        case RelayDispatch.waitForChange:
          _blobWaiters[id] = check;
        case RelayDispatch.initial:
          unawaited(leave(false));
        case RelayDispatch.stalled:
          unawaited(leave(true));
        case RelayDispatch.wait:
          arm(plan.wait);
      }
    };

    // A background relay offer may have no further lifecycle event. Keep
    // direct and LAN sends on the usual grace period.
    state.backgroundBlobCheck = viaRelay ? check : null;
    arm(
      viaRelay && !_appInForeground
          ? Duration.zero
          : MessengerController.blobLeaveDelay,
    );
  }

  bool _registeredRelayRoute(LeftBlobs left, String route) {
    final relay = left.relays[route];
    return relay != null &&
        relay.endpoint.routeKey == route &&
        !left.expired(route, _now().millisecondsSinceEpoch) &&
        _registeredSpoolPin(relay.endpoint) == relay.key &&
        identity?.configuredRelays.any(
              (r) => r.routeKey == route && r.path == relay.endpoint.path,
            ) ==
            true;
  }

  Future<void> _sendRelayAnnouncement(
    ContactRecord contact,
    BlobAnnouncement announcement,
    bool Function() permitted,
  ) async {
    void check() {
      if (!permitted()) {
        throw const TransportSendCancelled('Relay copy authorization changed.');
      }
    }

    check();
    final me = _requireIdentity();
    final envelope = await _crypto.encryptPayloadEnvelope(
      kind: 'attachment_blobs',
      messageId: _randomId('ablob'),
      conversationId: _crypto.conversationIdFor(contact.deviceId),
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: contact.deviceId,
      contact: contact,
      plaintext: jsonEncode(announcement.toJson()),
    );
    check();
    await _deliverToContact(
      contact: contact,
      recipientDeviceId: contact.deviceId,
      envelope: envelope,
      beforeHandoff: check,
    );
  }

  /// An ordinary offer contains no relay read secret. Retry both control
  /// messages together while the original encrypted blocks still exist.
  Future<void> _repeatRelayAnnouncement(
    ContactRecord contact,
    _OutboundAttachmentState state,
  ) async {
    final id = state.descriptor.id;
    final left = _leftBlobs[id];
    final prior = left?.announcement;
    if (left == null ||
        prior == null ||
        prior.attachmentId != id ||
        left.uploading ||
        left.peerDeviceId != contact.deviceId ||
        !_leavingBlobs.add(id)) {
      return;
    }
    final owner = _contactApprovalGeneration;
    final network = _blockNetwork;
    final permission = _relayPermissions[state];
    final pauseTurn = state.pauseTurn;
    final peerPauseTurn = state.peerPauseTurn;
    try {
      bool available(String route) =>
          left.uploads.containsKey(route) && _registeredRelayRoute(left, route);
      final routes = prior.relays.where(available).toList(growable: false);
      if (routes.isEmpty) return;
      bool permitted() {
        if (!_fileRoutesActive ||
            !identical(owner, _contactApprovalGeneration) ||
            !identical(network, _blockNetwork) ||
            !identical(permission, _relayPermissions[state]) ||
            !identical(_outboundAttachments[id], state) ||
            !identical(_leftBlobs[id], left) ||
            !_isActiveOutbound(contact.deviceId, id) ||
            !state.relayCopyAnnounced ||
            state.paused ||
            state.pauseTurn != pauseTurn ||
            state.peerPauseTurn != peerPauseTurn ||
            _networkCostClass == NetworkCostClass.offline ||
            !routes.every(available)) {
          return false;
        }
        final current = _acceptedFileRecipient(state.recipient);
        return current != null &&
            current.sameRecipientAs(contact) &&
            current.featureCapabilities.contains(
              ApplicationCapability.relayBlobAttachmentsV1,
            ) &&
            _relayPolicyAllows(current, state.descriptor.sizeBytes);
      }

      await _sendRelayAnnouncement(
        contact,
        BlobAnnouncement(
          attachmentId: id,
          relays: routes,
          relayExpiryMs: left.expiryFor(routes),
          blobHashes: prior.blobHashes,
          plainHashes: prior.plainHashes,
          readSecret: prior.readSecret,
        ),
        permitted,
      );
    } on TransportSendCancelled {
      // The control retry owns no file blocks or additional timer.
    } catch (error) {
      if (identical(owner, _contactApprovalGeneration) && !_disposed) {
        appendDebugLog('Relay copy reminder failed: ${error.runtimeType}');
      }
    } finally {
      if (identical(owner, _contactApprovalGeneration)) {
        _leavingBlobs.remove(id);
      }
    }
  }

  Future<void> _uploadRelayCopy(
    ContactRecord contact,
    _OutboundAttachmentState state, {
    bool midTransfer = false,
  }) async {
    final descriptor = state.descriptor;
    final id = descriptor.id;
    final owner = _contactApprovalGeneration;
    final network = _blockNetwork;
    final permission = _relayPermissions[state];
    final pauseTurn = state.pauseTurn;
    final peerPauseTurn = state.peerPauseTurn;
    bool attached() =>
        !_disposed &&
        identical(owner, _contactApprovalGeneration) &&
        identical(_outboundAttachments[id], state);
    bool authorized() {
      if (!attached() ||
          !identical(network, _blockNetwork) ||
          !identical(permission, _relayPermissions[state]) ||
          state.paused ||
          state.pauseTurn != pauseTurn ||
          state.peerPauseTurn != peerPauseTurn ||
          !_blobUploadAllowed) {
        return false;
      }
      final current = _acceptedFileRecipient(state.recipient);
      return current != null &&
          current.deviceId == contact.deviceId &&
          current.signingPublicKeyBase64 == contact.signingPublicKeyBase64 &&
          _relayPolicyAllows(current, descriptor.sizeBytes);
    }

    // The receiver started (unless it is only slow): nothing to leave.
    if ((state.servedBlocks.isNotEmpty && !midTransfer) ||
        state.servedBlocks.length >= descriptor.effectiveChunkCount ||
        !authorized() ||
        descriptor.effectiveChunkCount < 1 ||
        descriptor.effectiveChunkCount > BlobAnnouncement.maxBlocks ||
        _hasRelayCopy(id) ||
        !_leavingBlobs.add(id)) {
      return;
    }
    LeftBlobs? left;
    LeftBlobs? previous;
    Future<bool>? outstanding;
    final startedAt = DateTime.now().toUtc();
    var announced = false;
    try {
      while (_relayCleanup.pending(id)) {
        await _relayCleanup.drain(id);
        if (!authorized() || _hasRelayCopy(id)) return;
      }
      final me = _requireIdentity();
      final plan = RelayUploadPlan(
        me.configuredRelays,
        _registeredSpoolPin,
        peerHints: contact.routeHints,
        priorFailures: _blobAttempts[id] ?? 0,
      );
      final relays = plan.pins;
      if (relays.isEmpty) return;
      previous = _savedRelayUploads(id, resumeFor: state);
      final resume = previous?.announcement == null
          ? null
          : RelayUploadResume(previous!);
      final leftNow = left = LeftBlobs(
        peerDeviceId: contact.deviceId,
        relays: {
          for (final entry in relays.entries)
            entry.key.routeKey: (endpoint: entry.key, key: entry.value),
        },
      )..uploading = true;
      state.relayCopyAnnounced = false;
      _forgetRelayExpiry(id);
      _leftBlobs[id] = leftNow;
      if (_appInForeground) _scheduleTransferVisualUpdate();
      final readSecret = deriveReadSecret(
        base64Decode(descriptor.encryptionKeyBase64),
        id,
      );
      // A receiver that was slow is back when it fetches a block after
      // the upload began; one that had not started, when it starts.
      bool receiverBack() => midTransfer
          ? (state.lastChunkAt?.isAfter(startedAt) ?? false)
          : state.servedBlocks.isNotEmpty;
      var overlapFailed = false;
      bool permitted() =>
          !overlapFailed &&
          identical(_leftBlobs[id], leftNow) &&
          !receiverBack() &&
          authorized();
      bool registered(PeerEndpoint relay) =>
          _withdrawnUploads[leftNow]?.contains(relay.routeKey) != true &&
          _registeredRelayRoute(leftNow, relay.routeKey);

      final blobHashes = <String>[];
      final plainHashes = <Uint8List>[];
      final working = plan.primaries.toSet();
      void advanced(int count) {
        leftNow.uploadedBytes = min(
          count * descriptor.chunkSize,
          descriptor.sizeBytes,
        );
        _noteTransferMoved();
        if (_appInForeground) _scheduleTransferVisualUpdate();
      }

      for (var index = 0; index < descriptor.effectiveChunkCount; index++) {
        // Stops when the receiver started after all, or the network or
        // energy state no longer allows it.
        if (working.isEmpty || !permitted()) {
          return;
        }
        late final String name;
        final block = await _readOutboundAttachmentBlock(
          state,
          index,
          onBlobHash: (hash) => name = hash,
        );
        blobHashes.add(name);
        plainHashes.add(block.hash);
        Future<bool> put(PeerEndpoint relay, {bool overlapping = false}) async {
          var accepted = false;
          try {
            // Reading and encrypting the chunk can outlive a permission
            // change. Recheck after those awaits and before each upload.
            if (!permitted() || !registered(relay)) return false;
            _registerHiddenRoute(relay);
            if (resume != null) {
              bool live() => permitted() && registered(relay);
              final expiry = await resume.confirmed(
                relay: relay,
                pin: relays[relay]!,
                index: index,
                hash: name,
                secret: readSecret,
                permitted: live,
                nowMs: () => _now().millisecondsSinceEpoch,
                lookup: (hashes) => _relayClient.hasBlobs(
                  host: relay.host,
                  port: relay.port,
                  protocol: relay.protocol,
                  hashes: hashes,
                  secret: readSecret,
                  expectedIdentityPublicKeyBase64: relays[relay],
                  stillAllowed: live,
                ),
              );
              if (!live()) return false;
              if (expiry != null && expiry > _now().millisecondsSinceEpoch) {
                leftNow.note(relay.routeKey, name);
                leftNow.noteExpiry(relay.routeKey, expiry);
                return accepted = true;
              }
            }
            leftNow.note(relay.routeKey, name);
            accepted = await _relayClient.putBlob(
              stillAllowed: () => permitted() && registered(relay),
              host: relay.host,
              port: relay.port,
              protocol: relay.protocol,
              hash: name,
              bytes: block.ciphertext,
              secret: readSecret,
              onExpiry: (expiry) {
                if (expiry <= 0 || expiry > 9007199254740991) {
                  throw const FormatException('Invalid relay expiry.');
                }
                leftNow.noteExpiry(relay.routeKey, expiry);
              },
              expectedIdentityPublicKeyBase64: relays[relay],
            );
            return accepted;
          } catch (error) {
            appendDebugLog(
              'Blob upload to ${relay.label} failed: ${error.runtimeType}',
            );
            return false;
          } finally {
            // A refused piece can settle while the next block is being
            // prepared. Do not start another PUT for that failed copy.
            if (overlapping && !accepted) overlapFailed = true;
          }
        }

        Future<PeerEndpoint?> putWithFallback(PeerEndpoint relay) async {
          if (await put(relay)) return relay;
          // A replacement address has to accept every block itself.
          // After a partial failure the next retry rotates the whole file.
          final spare = index == 0 ? plan.fallback[relay] : null;
          return spare != null && await put(spare) ? spare : null;
        }

        // The first piece probes each destination, including alias
        // fallback. Once a single destination has accepted it, the two
        // slots can carry adjacent blocks on the same encrypted session.
        // File reads stay ordered and only an accepted prefix is visible.
        final window = ProviderCoordinator.plan(
          sealedBytes: descriptor.chunkSize + 16,
          remainingMs: 60000,
          slots: _currentEnergyBudget.hedgedBlocks ? 2 : 1,
        );
        if (window == null) return;
        if (index > 0 && working.length == 1) {
          final prior = outstanding;
          if (window.pieces > 1) {
            outstanding = put(working.first, overlapping: true);
            if (prior != null) {
              if (!await prior || !permitted()) return;
              advanced(index);
            }
            continue;
          }
          if (prior != null) {
            outstanding = null;
            if (!await prior || !permitted()) return;
            advanced(index);
          }
          if (!await put(working.first) || !permitted()) return;
          advanced(index + 1);
          continue;
        }
        final targets = working.toList();
        for (var start = 0; start < targets.length; start += window.pieces) {
          if (!permitted()) return;
          final batch = targets.sublist(
            start,
            min(start + window.pieces, targets.length),
          );
          final done = await Future.wait(batch.map(putWithFallback));
          for (var i = 0; i < done.length; i++) {
            final target = done[i];
            if (identical(target, batch[i])) continue;
            working.remove(batch[i]);
            if (target != null) working.add(target);
          }
        }
        if (working.isEmpty || !permitted()) return;
        advanced(index + 1);
      }
      if (outstanding != null) {
        final last = outstanding;
        outstanding = null;
        if (!await last || !permitted()) return;
        advanced(descriptor.effectiveChunkCount);
      }
      working.retainWhere(registered);
      if (!permitted() || working.isEmpty) return;
      final announcement = BlobAnnouncement(
        attachmentId: id,
        relays: [for (final relay in working) relay.routeKey],
        relayExpiryMs: leftNow.expiryFor(working.map((r) => r.routeKey)),
        blobHashes: blobHashes,
        plainHashes: plainHashes,
        readSecret: readSecret,
      );
      bool mayAnnounce() => permitted() && working.every(registered);
      await _sendRelayAnnouncement(contact, announcement, mayAnnounce);
      if (attached() && identical(_leftBlobs[id], leftNow)) {
        announced = true;
        leftNow.announcement = announcement;
        final partial = leftNow.takePartial(announcement.relays.toSet());
        partial.preserve(previous);
        if (partial.uploads.isNotEmpty) {
          unawaited(_deleteLeftBlobs(id, partial));
        }
        _watchRelayExpiry(id, leftNow);
        await _noteRelayCopyAnnounced(
          state,
          announcement,
          relays,
          contact,
          permitted,
        );
      }
    } on AttachmentBlockBusy {
      // The next relay opportunity can start a fresh upload.
      return;
    } finally {
      // A cancelled reader or failed older PUT may leave one request on
      // the wire. No corresponding DELETE is safe until that request ends.
      if (outstanding != null) await outstanding;
      if (identical(owner, _contactApprovalGeneration)) {
        _leavingBlobs.remove(id);
      }
      // A receipt or removal during a PUT defers deletion until all
      // started PUTs have settled, even if the announcement was accepted.
      if (left != null) {
        _withdrawnUploads[left] = null;
        left.uploading = false;
        if (_appInForeground && attached()) _scheduleTransferVisualUpdate();
        final retained = identical(_leftBlobs[id], left);
        if (!announced || !retained || !attached()) {
          if (retained) {
            _leftBlobs.remove(id);
            _forgetRelayExpiry(id);
          }
          if (!_disposed && identical(owner, _contactApprovalGeneration)) {
            if (retained && attached()) {
              left.preserve(previous);
            } else {
              left.include(previous);
            }
            unawaited(_deleteLeftBlobs(id, left));
          }
        }
      }
    }
  }

  /// A relay's response may narrow a batch for retry, never expand it.
  Future<void> _deleteLeftBlobs(String id, LeftBlobs left) async {
    if (left.uploading || left.uploads.isEmpty) return;
    final owner = _contactApprovalGeneration;
    await _relayCleanup.clean(id, (live, retryAfter) async {
      bool current() =>
          live() &&
          _fileRoutesActive &&
          identical(owner, _contactApprovalGeneration);
      final skipped = await _deleteBatch(left, current, retry: true);
      if (skipped.uploads.isNotEmpty &&
          current() &&
          await retryAfter(MessengerController.blobSlowAfter) &&
          current()) {
        await _deleteBatch(skipped, current, retry: false);
      }
    });
  }

  Future<LeftBlobs> _deleteBatch(
    LeftBlobs left,
    bool Function() current, {
    required bool retry,
  }) async {
    final skipped = LeftBlobs(
      peerDeviceId: left.peerDeviceId,
      relays: left.relays,
    );
    final todo = [
      for (final entry in left.uploads.entries) (entry.key, [...entry.value]),
    ];
    for (final (routeKey, hashes) in todo) {
      final relay = left.relays[routeKey];
      if (relay == null || relay.endpoint.routeKey != routeKey) continue;
      bool permitted() => current() && _registeredRelayRoute(left, routeKey);
      for (var start = 0; start < hashes.length; start += 64) {
        if (!permitted()) break;
        try {
          final batch = hashes.sublist(start, min(start + 64, hashes.length));
          _registerHiddenRoute(relay.endpoint);
          final busy = await _relayClient.deleteBlobs(
            stillAllowed: permitted,
            host: relay.endpoint.host,
            port: relay.endpoint.port,
            protocol: relay.endpoint.protocol,
            hashes: batch,
            expectedIdentityPublicKeyBase64: relay.key,
          );
          if (retry && current()) {
            final expiry = left.expiryOf(routeKey);
            if (expiry != null) skipped.noteExpiry(routeKey, expiry);
            for (final hash in batch) {
              if (busy.contains(hash)) skipped.note(routeKey, hash);
            }
          }
        } catch (error) {
          // Unreachable blobs expire on the relay.
          appendDebugLog('Blob delete failed: ${error.runtimeType}');
          break;
        }
      }
    }
    return skipped;
  }
}

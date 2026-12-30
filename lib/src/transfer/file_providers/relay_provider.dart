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

/// An in-flight operation belongs to one profile and one relay endpoint.
/// A registration with a password or invitation is never interchangeable
/// with another caller's request. Keep neither credential in the registry.
final class _RelayRegistrationTurn {
  _RelayRegistrationTurn({
    required this.owner,
    required this.relay,
    required this.configured,
    required this.withCredentials,
    required this.pin,
  });

  final Object owner;
  final PeerEndpoint relay;
  final bool configured;
  final bool withCredentials;
  String? pin;
  final done = Completer<void>();
}

/// Relay blobs share the request window, authenticated decrypt, partial
/// journal and recipient completion path with ordinary attachment blocks.
extension _RelayProvider on MessengerController {
  static final _expiries = Expando<RelayExpiryQueue>();
  static final _suspended = Expando<bool>();
  static final _relayPermissions = Expando<Object>();
  static final _withdrawnUploads = Expando<Set<String>>();
  static final _registering = Expando<Map<String, _RelayRegistrationTurn>>();

  bool _relayIsConfigured(PeerEndpoint relay) =>
      identity?.configuredRelays.any(
        (r) => r.routeKey == relay.routeKey && r.path == relay.path,
      ) ==
      true;

  bool _currentRegistration(_RelayRegistrationTurn turn) =>
      _fileRoutesActive &&
      identical(turn.owner, appModeOwner) &&
      identical(_registering[this]?[turn.relay.routeKey], turn) &&
      (!turn.configured || _relayIsConfigured(turn.relay)) &&
      (turn.pin == null || _pinnedIdentityKeyForRoute(turn.relay) == turn.pin);

  _RelayRegistrationTurn? _pendingRegistration(
    PeerEndpoint relay,
    String? pin,
  ) {
    final active = _registering[this];
    if (active == null || active.isEmpty) return null;
    final sameRoute = active[relay.routeKey];
    if (sameRoute != null && _currentRegistration(sameRoute)) return sameRoute;
    if (pin != null) {
      for (final other in active.values) {
        if (other.pin == pin && _currentRegistration(other)) return other;
      }
    }
    return null;
  }

  /// A previously registered and still configured relay may renew its
  /// existing token. Do not register an unknown relay during discovery.
  void _refreshRelayTokenIfDue(PeerEndpoint route) {
    if (!_fileRoutesActive || !_relayIsConfigured(route)) return;
    final key = _pinnedIdentityKeyForRoute(route);
    final token = key == null ? null : _snapshot.relayTokens[key];
    final expiry = token == null ? null : RelayClient.tokenExpiry(token);
    if (key == null || expiry == null) return;
    final now = _now().toUtc();
    final last = _relayTokenRefreshes[key];
    final step = ProviderCoordinator.registration(
      remaining: expiry.difference(now),
      sinceAttempt: last == null ? null : now.difference(last),
      pending: _pendingRegistration(route, key) != null,
    );
    if (step != RelayRegistrationStep.start) return;
    _relayTokenRefreshes[key] = now;
    unawaited(
      registerWithRelay(route).catchError((Object error) {
        if (!_disposed) {
          appendDebugLog('Relay token refresh failed: ${error.runtimeType}');
        }
      }),
    );
  }

  /// Registration belongs to the initiating profile and exact pinned
  /// route. A token must reach durable storage before stores or file
  /// uploads can use it, even when another vault write is in progress.
  Future<void> _registerFileRelay(
    PeerEndpoint relay, {
    String? invite,
    String? password,
  }) async {
    final owner = appModeOwner;
    if (owner == null || !_fileRoutesActive) {
      throw StateError('Relay registration cancelled.');
    }
    final pin = _pinnedIdentityKeyForRoute(relay);
    final pending = _pendingRegistration(relay, pin);
    final withCredentials = invite != null || password != null;
    final step = ProviderCoordinator.registration(
      pending: pending != null,
      sameRequest:
          pending != null &&
          !pending.withCredentials &&
          !withCredentials &&
          pending.relay.routeKey == relay.routeKey &&
          pending.relay.path == relay.path,
    );
    if (step == RelayRegistrationStep.join) return pending!.done.future;
    if (step != RelayRegistrationStep.start) {
      throw StateError('Relay registration already in progress.');
    }
    final turn = _RelayRegistrationTurn(
      owner: owner,
      relay: relay,
      configured: _relayIsConfigured(relay),
      withCredentials: withCredentials,
      pin: pin,
    );
    final active = _registering[this] ??= {};
    active[relay.routeKey] = turn;
    turn.done.complete(
      _performRelayRegistration(
        turn,
        invite: invite,
        password: password,
      ).whenComplete(() {
        if (identical(active[relay.routeKey], turn)) {
          active.remove(relay.routeKey);
        }
      }),
    );
    return turn.done.future;
  }

  Future<void> _performRelayRegistration(
    _RelayRegistrationTurn turn, {
    String? invite,
    String? password,
  }) async {
    final relay = turn.relay;
    final me = _requireIdentity();
    bool live() =>
        _currentRegistration(turn) &&
        me.deviceId == identity?.deviceId &&
        me.accountId == identity?.accountId &&
        me.signingPublicKeyBase64 == identity?.signingPublicKeyBase64;
    if (!live()) throw StateError('Relay registration cancelled.');
    final hidden = isHiddenRouteProtocol(relay.protocol);
    if (hidden) {
      if (!turn.configured || relay.path?.isNotEmpty != true) {
        throw StateError('Hidden relay address is not configured.');
      }
      _registerHiddenRoute(relay);
    }
    final key = await _requireOperationalRelayPin(
      relay,
      refreshRegistration: false,
    );
    if (key == null) throw StateError('Relay identity is not known yet.');
    if (!live() || _pinnedIdentityKeyForRoute(relay) != key) {
      throw StateError('Relay registration cancelled.');
    }
    // Two aliases can learn the same server identity during discovery.
    // Only the first may submit credentials and publish a token.
    final active = _registering[this]!;
    if (active.values.any(
      (other) =>
          !identical(other, turn) &&
          other.pin == key &&
          _currentRegistration(other),
    )) {
      throw StateError('Relay registration already in progress.');
    }
    turn.pin = key;
    final previous = _snapshot.relayTokens[key];
    bool current() => live() && _snapshot.relayTokens[key] == previous;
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
    if (!RelayClient.usableRegistration(token, _now())) {
      throw StateError('Relay registration unavailable.');
    }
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
    _registering[this]?.removeWhere((_, turn) => !_currentRegistration(turn));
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
    _reviewRelayPrefix(peerId);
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
      if (!identical(_transferSessionById(session.id), session) ||
          _recoveryContact(session) == null) {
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
    _registering[this]?.clear();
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
    _registering[this] = null;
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

  /// Complete private-spool uploads need a durable ownership record
  /// before any control frame can grant access. This record is not a
  /// delivery receipt and never marks the sender as finished.
  Future<Map<String, dynamic>?> _stageRelayCopy(
    _OutboundAttachmentState state,
    BlobAnnouncement announcement,
    Map<PeerEndpoint, String> relays,
    ContactRecord contact,
    bool Function() permitted,
    RelayUploadResume? resume,
  ) async {
    final id = announcement.attachmentId;
    final session = _transferSessionById(id);
    if (session == null ||
        session.direction != TransferDirection.outbound ||
        session.messageId != state.messageId ||
        session.state == TransferState.canceled ||
        session.state == TransferState.completed ||
        session.peerDeviceIds.singleOrNull != contact.deviceId ||
        !_transferRecipientMatches(session, contact) ||
        state.peerDeviceId != contact.deviceId ||
        !permitted()) {
      throw const TransportSendCancelled('Relay transfer changed.');
    }
    if (session.sourceKind != TransferSourceKind.privateSpool) return null;
    if (session.attachment.fileHashBase64 != state.descriptor.fileHashBase64 ||
        !announcement.matchesSavedUpload(
          session.attachment,
          blockBytes: MessengerController._attachmentChunkSize,
        )) {
      throw const TransportSendCancelled('Relay spool changed.');
    }
    final saved = {
      ...announcement.toJson(),
      'peerSigningKey': contact.signingPublicKeyBase64,
      ...announcement.localBindings(relays),
      ...announcement.replacedCopies(
        resume,
        relays,
        _now().millisecondsSinceEpoch,
        (route) => _registeredRelayRoute(resume!.previous, route),
      ),
    };
    await _publishRelaySession(
      state,
      session,
      session.copyWith(relayBlobOffer: saved),
      permitted,
    );
    return saved;
  }

  Future<void> _publishRelaySession(
    _OutboundAttachmentState state,
    TransferSession session,
    TransferSession candidate,
    bool Function() permitted,
  ) => _publishVaultDecision(
    current: () =>
        !_disposed &&
        identical(_outboundAttachments[session.id], state) &&
        identical(_transferSessionById(session.id), session),
    withinWindow: permitted,
    apply: (source) {
      final sessions = source.transferSessions.toList(growable: false);
      final index = sessions.indexWhere((value) => identical(value, session));
      if (index < 0) {
        throw const TransportSendCancelled('Relay transfer changed.');
      }
      sessions[index] = candidate;
      return source.copyWith(transferSessions: sessions);
    },
  );

  void _noteRelayCopyAnnounced(
    _OutboundAttachmentState state,
    ContactRecord contact,
    bool Function() permitted,
  ) {
    final id = state.descriptor.id;
    if (!_disposed && identical(_outboundAttachments[id], state)) {
      state.relayCopyAnnounced = true;
      // The receiver may have started directly during the handoff.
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
    final mounted = _leftBlobs[attachmentId];
    final left = mounted ?? _savedRelayUploads(attachmentId);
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
    if (mounted != null && !left.uploading && left.announcement != null) {
      final saved = _transferSessionById(attachmentId)?.relayBlobOffer;
      if (saved != null) {
        _restoreReplacedCopies(left, left.announcement!, saved);
      }
    }
    unawaited(_deleteLeftBlobs(attachmentId, left));
  }

  bool get _blobUploadAllowed {
    if (!_fileRoutesActive) return false;
    final cost = _networkCostClass;
    return _energyPolicy.modeFor(cost) != EnergyMode.saver &&
        cost == NetworkCostClass.unmetered;
  }

  /// Recipients still use their read secret. Only a new mutation needs
  /// this profile's live registration, verified again at handoff.
  String? _uploadRelayPin(PeerEndpoint relay) {
    final pin = _registeredSpoolPin(relay);
    if (pin == null) return null;
    return RelayClient.blobMutationGrant(_snapshot.relayTokens[pin], _now()) !=
            null
        ? pin
        : null;
  }

  Duration? _relayFilePause(String pin) =>
      (_relayClient as _ScoringRelayClient)._filePause(pin);

  /// An absent registration waits for an event. A server-wide pause
  /// has a deadline, but only when every valid destination is paused.
  Duration? _relayUploadDelay() {
    Duration? earliest;
    for (final relay in identity?.configuredRelays ?? const <PeerEndpoint>[]) {
      final pin = _uploadRelayPin(relay);
      if (pin == null) continue;
      final delay = _relayFilePause(pin);
      if (delay == null) return Duration.zero;
      if (earliest == null || delay < earliest) earliest = delay;
    }
    return earliest;
  }

  String? _readyUploadPin(PeerEndpoint relay) {
    final pin = _uploadRelayPin(relay);
    return pin != null && _relayFilePause(pin) == null ? pin : null;
  }

  // Look up live contact data after every asynchronous boundary. A
  // caller-owned list may have been reordered in place.
  ContactRecord? _relayContact(String deviceId) =>
      _indexedContactByDeviceId(deviceId) ?? _contactByDeviceId(deviceId);

  bool _mayLeaveBlobs(ContactRecord contact, int sizeBytes) =>
      _allowsRelayGrant(contact, _relayContact(contact.deviceId), sizeBytes);

  bool _allowsRelayGrant(
    ContactRecord contact,
    ContactRecord? current,
    int sizeBytes,
  ) =>
      current != null &&
      contact.sameRecipientAs(current) &&
      current.featureCapabilities.contains(
        ApplicationCapability.relayBlobAttachmentsV1,
      ) &&
      _relayPolicyAllows(current, sizeBytes);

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

  // Keep the relationship digest in the local journal only. A trust
  // change can reuse both keys. A pairing request id, by contrast, may
  // converge during normal approval without changing local trust.
  static final _issuers =
      Expando<
        ({String binding, Object owner, WeakReference<ContactRecord> peer})
      >();

  bool _issuerMatches(ContactRecord sender, Object? binding) =>
      binding is String &&
      hasIdentity &&
      binding ==
          _transferRecipientBinding(
            sender,
            account: binding.startsWith('account:'),
          );

  bool _currentIssuer(_InboundAttachmentState state, ContactRecord sender) {
    final issuer = _issuers[state];
    if (issuer == null ||
        !identical(issuer.owner, _contactApprovalGeneration)) {
      return false;
    }
    // Contact rows are immutable. Recheck a replaced row once, without
    // retaining a retired contact or hashing it on each block callback.
    if (identical(issuer.peer.target, sender)) return true;
    if (!_issuerMatches(sender, issuer.binding)) return false;
    _issuers[state] = (
      binding: issuer.binding,
      owner: issuer.owner,
      peer: WeakReference(sender),
    );
    return true;
  }

  // Older saved offers have only relay pins. Once the sender was pinned,
  // both fetching and publishing the finished checkpoint need that sender.
  bool _savedBlobPeerMatches(
    ContactRecord sender,
    Map<String, dynamic> offer,
  ) =>
      (!offer.containsKey('peerBinding') ||
          _issuerMatches(sender, offer['peerBinding'])) &&
      ((!offer.containsKey('peerSigningKey') &&
              !offer.containsKey('peerPublicKey')) ||
          (offer['peerSigningKey'] == sender.signingPublicKeyBase64 &&
              offer['peerPublicKey'] == sender.publicKeyBase64));

  /// The sender left [payload]'s blocks on relays: they become a source of
  /// the file when this device has the same relays configured (a sender
  /// cannot send this device to a server of its choosing).
  // A relay announcement can outlive the sender's connection. Rebuild only
  // the sources we pinned when the authenticated announcement arrived.
  bool _attachRelaySources(
    ContactRecord sender,
    _InboundAttachmentState state,
    Map<String, dynamic> payload, {
    required bool restoring,
  }) {
    final me = identity;
    if (me == null ||
        (restoring && !_savedBlobPeerMatches(sender, payload)) ||
        (state.blobs != null && !_currentIssuer(state, sender)) ||
        !sender.canSendOutbound ||
        state.peerDeviceId != sender.deviceId ||
        state.fromOwnDevice ||
        state.descriptor.id != payload['attachmentId'] ||
        state.descriptor.chunkSize !=
            MessengerController._attachmentChunkSize) {
      return false;
    }
    final announcement = BlobAnnouncement.parse(
      payload,
      blocks: state.descriptor.effectiveChunkCount,
    );
    if (announcement == null) return false;
    final pins = payload['pins'];
    final relays = <String, ({PeerEndpoint endpoint, String pin})>{};
    for (final relay in me.configuredRelays) {
      if (!RelayClient.supportsSessionProtocol(relay.protocol)) continue;
      final route = relay.routeKey;
      if (!announcement.relays.contains(route)) continue;
      final key = _pinnedIdentityKeyForRoute(relay);
      if (key == null ||
          (restoring &&
              (pins is! Map ||
                  pins[route] != key ||
                  !announcement.matchesLocalPath(relay, key, payload)))) {
        continue;
      }
      relays[route] = (endpoint: relay, pin: key);
    }
    if (relays.isEmpty) return false;
    // An updated destination does not revoke the other authenticated
    // reads. Retire only changed bindings, including a narrower lifetime.
    // The peer, signed object set and secret apply to every binding.
    final previous = state.blobs;
    final same =
        previous != null &&
        state.blobPeerKey == sender.publicKeyBase64 &&
        state.blobPeerSigningKey == sender.signingPublicKeyBase64 &&
        previous.sameObjects(announcement);
    var changed =
        !same ||
        !previous.sameDestinations(announcement) ||
        state.blobRelays.length != relays.length;
    var reading = false;
    for (final entry in state.blobRelays.entries) {
      final key = entry.key;
      final next = relays[key];
      final source = BlockSource.relayBlob(key);
      if (!same ||
          next == null ||
          next.pin != entry.value.pin ||
          next.endpoint.routeKey != entry.value.endpoint.routeKey ||
          next.endpoint.path != entry.value.endpoint.path ||
          previous.relayExpiryMs[key] != announcement.relayExpiryMs[key]) {
        state.requestedInFlight.removeAll(state.sources.remove(source));
        changed = true;
        continue;
      }
      relays[key] = entry.value;
      reading |= state.sources.inFlightOn(source) > 0;
    }
    if (!restoring && !changed && reading) return false;
    _issuers[state] = (
      binding: _transferRecipientBinding(sender),
      owner: _contactApprovalGeneration,
      peer: WeakReference(sender),
    );
    state.blobPeerKey = sender.publicKeyBase64;
    state.blobPeerSigningKey = sender.signingPublicKeyBase64;
    state.blobs = announcement;
    state.blobRelays
      ..clear()
      ..addAll(relays);
    for (final route in relays.keys) {
      state.sources.add(BlockSource.relayBlob(route));
    }
    return true;
  }

  Future<void> _handleAttachmentBlobs(
    ContactRecord sender,
    Map<String, dynamic> payload,
  ) async {
    final id = payload['attachmentId'];
    if (_disposed || !hasIdentity || id is! String || id.length > 160) return;
    final current = _relayContact(sender.deviceId);
    if (current == null ||
        !current.canSendOutbound ||
        !sender.sameRecipientAs(current)) {
      return;
    }
    final state = _inboundAttachments[id];
    final session = _transferSessionById(id);
    if (session == null &&
        !_outboundAttachments.containsKey(id) &&
        (state == null || state.peerDeviceId == sender.deviceId)) {
      _earlyBlobs.stage(this, current, payload);
      return;
    }
    if (state == null ||
        session == null ||
        session.direction != TransferDirection.inbound ||
        (state.blobs == null &&
            session.relayBlobOffer != null &&
            !_savedBlobPeerMatches(current, session.relayBlobOffer!)) ||
        !_attachRelaySources(current, state, payload, restoring: false)) {
      return;
    }
    // Store only bounded, parsed fields. Never trust pins from the wire.
    final saved = state.blobs!;
    _upsertTransferSession(
      session.copyWith(
        relayBlobOffer: {
          ...saved.toJson(),
          'peerSigningKey': current.signingPublicKeyBase64,
          'peerPublicKey': current.publicKeyBase64,
          'peerBinding': _issuers[state]!.binding,
          ...saved.localBindings({
            for (final relay in state.blobRelays.values)
              relay.endpoint: relay.pin,
          }),
        },
      ),
    );
    await _saveSnapshotSilently(notify: false);
    final live = _relayContact(sender.deviceId);
    if (!_fileRoutesActive ||
        !identical(_inboundAttachments[id], state) ||
        !identical(saved, state.blobs) ||
        live == null ||
        !_currentIssuer(state, live)) {
      return;
    }
    appendDebugLog('Blocks of ${state.descriptor.id} are also on a relay.');
    if (!state.paused &&
        state.accepted &&
        !state.awaitingAcceptance &&
        state.partialPath != null) {
      _startInboundRequestWindow(state, live);
    }
  }

  // An unsuccessful provider read uses the same bounded wakeup as a
  // failed peer handoff. No extra timers per block, even for a whole
  // window of failed reads. The ordinary stall timer remains a backstop.
  void _scheduleBlockRefill(
    _InboundAttachmentState state, {
    BlockSource? failed,
    int? index,
    Duration? recheckAfter,
  }) {
    final delay = failed == null || index == null
        ? recheckAfter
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
        _currentIssuer(state, peer) &&
        _relayPolicyAllows(peer, state.descriptor.sizeBytes);
  }

  // A synchronously rejected provider must not be reselected by the
  // same top-up loop when all peer slots are occupied. Retain the pinned
  // offer separately so a later permission or connectivity event can
  // restore just that source, without resurrecting a corrupt provider.
  void _refreshRelayProviders(_InboundAttachmentState state) {
    if (state.blobRelays.isEmpty) return;
    final peer = _relayContact(state.peerDeviceId);
    Duration? earliest;
    for (final route in state.blobRelays.keys) {
      final source = BlockSource.relayBlob(route);
      if (state.sources.wasDropped(source)) continue;
      final allowed = _relayReadAllowed(state, route, peer);
      final pause = allowed
          ? _relayFilePause(state.blobRelays[route]!.pin)
          : null;
      final expiry = state.blobs?.relayExpiryMs[route];
      final plan = ProviderCoordinator.readWindow(
        authorized: allowed,
        pending: pause != null && state.sources.inFlightOn(source) > 0,
        remainingMs: expiry == null
            ? null
            : expiry - _now().millisecondsSinceEpoch,
        pause: pause,
      );
      if (plan.recheck &&
          pause != null &&
          (earliest == null || pause < earliest)) {
        earliest = pause;
      }
      final released = state.sources.updateRelayAvailability(
        route,
        allowed: allowed && (plan == RelayReadWindow.ready || plan.draining),
        draining: plan.draining,
      );
      if (released.isNotEmpty) state.requestedInFlight.removeAll(released);
    }
    if (earliest != null &&
        !state.paused &&
        state.accepted &&
        !state.awaitingAcceptance &&
        !state.finalizing &&
        state.partialPath != null) {
      _scheduleBlockRefill(state, recheckAfter: earliest);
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
    var registered = 0;
    var bulk = 0;
    var permitted = 0;
    final registry = _transportRegistry;
    if (registry != null) {
      for (final adapter in registry.adapters) {
        final policy = policies[adapter.kind];
        final allowed =
            policy == TransportPolicy.automatic ||
            policy == TransportPolicy.preferred;
        if (adapter.kind.index >= 63) {
          if (adapter.kind.carriesBulk && allowed) return true;
          continue;
        }
        final bit = 1 << adapter.kind.index;
        registered |= bit;
        if (adapter.kind.carriesBulk) bulk |= bit;
        if (allowed) permitted |= bit;
      }
    }
    final effective = _effectiveTransports(contact);
    // LAN-direct can work without a mailbox or a transport adapter.
    // Re-evaluate the exact endpoint and file permission on each wake.
    final running = _lanDirectChannel?.isRunning == true;
    final lanAllowed =
        running &&
        effective.lan &&
        contact.canSendOutbound &&
        _fileBlocksAllowed(contact, TransportKind.lan, sizeBytes);
    if (AttachmentPolicy.hasFileSource(
      registered: registered,
      bulk: bulk,
      permitted: permitted,
      running: running,
      fresh: lanAllowed && _hasUsableLanDirectEndpoint(contact.deviceId),
      lanAllowed: lanAllowed,
    )) {
      return true;
    }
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
      // Replacement grants retire their original lease synchronously.
      // A surviving GET can finish after a different destination changed.
      final live = state.blobs;
      if (!identical(blobs, live) &&
          (live == null ||
              live.attachmentId != id ||
              live.readSecret != blobs.readSecret ||
              live.relayExpiryMs[source.id] != blobs.relayExpiryMs[source.id] ||
              index >= live.blobHashes.length ||
              live.blobHashes[index] != blobs.blobHashes[index] ||
              !listEquals(live.plainHashes[index], blobs.plainHashes[index]))) {
        return false;
      }
      final contact = _relayContact(state.peerDeviceId);
      return contact != null &&
          primary.sameRecipientAs(contact) &&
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
      var turns = 1;
      try {
        await _uploadRelayCopy(
          contact,
          state,
          midTransfer: midTransfer,
          onStandby: () => turns++,
        );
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
      final attempts = (_blobAttempts[id] ?? 0) + turns;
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
      final ready =
          state.paused ||
              !_blobUploadAllowed ||
              !_mayLeaveBlobs(contact, descriptor.sizeBytes)
          ? null
          : _relayUploadDelay();
      final plan = ProviderCoordinator.relayDispatch(
        total: descriptor.effectiveChunkCount,
        served: state.servedBlocks.length,
        blocked: ready == null,
        availableAfter: ready ?? Duration.zero,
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
    bool Function() permitted, {
    void Function()? onHandoff,
  }) async {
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
      beforeHandoff: () {
        check();
        onHandoff?.call();
      },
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
        return _allowsRelayGrant(
          contact,
          _acceptedFileRecipient(state.recipient),
          state.descriptor.sizeBytes,
        );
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

  TransferSession? _relayPrefixSession(
    _OutboundAttachmentState state,
    ContactRecord contact,
  ) {
    final descriptor = state.descriptor;
    final session = _transferSessionById(descriptor.id);
    if (session == null ||
        session.relayBlobOffer != null ||
        session.state == TransferState.canceled ||
        session.state == TransferState.completed ||
        session.direction != TransferDirection.outbound ||
        session.sourceKind != TransferSourceKind.privateSpool ||
        session.sourcePath != null ||
        session.chatDeviceId != null ||
        session.relativePath !=
            p.join('spool', '${attachmentStorageKey(descriptor.id)}.bin') ||
        state.sourceKind != TransferSourceKind.privateSpool ||
        state.promoted ||
        state.servesOwnDevice ||
        session.messageId != state.messageId ||
        session.peerDeviceIds.singleOrNull != contact.deviceId ||
        contact.deviceId != state.peerDeviceId ||
        contact.signingPublicKeyBase64 == null ||
        session.recipientBinding == null ||
        !_transferRecipientMatches(session, contact) ||
        descriptor.chunkSize != MessengerController._attachmentChunkSize) {
      return null;
    }
    final file = session.attachment;
    if (file.id != descriptor.id ||
        file.protocolVersion != descriptor.protocolVersion ||
        file.chunkSize != descriptor.chunkSize ||
        file.chunkCount != descriptor.chunkCount ||
        file.sizeBytes != descriptor.sizeBytes ||
        file.fileHashBase64 != descriptor.fileHashBase64 ||
        file.noncePrefixBase64 != descriptor.noncePrefixBase64 ||
        file.encryptionKeyBase64 != descriptor.encryptionKeyBase64) {
      return null;
    }
    return session;
  }

  Future<void> _saveRelayPrefix(
    _OutboundAttachmentState state,
    ContactRecord contact,
    Map<String, dynamic> progress,
    bool Function() permitted,
  ) async {
    final session = _relayPrefixSession(state, contact);
    if (session == null || !permitted()) return;
    try {
      await _publishRelaySession(
        state,
        session,
        session.copyWith(relayUploadProgress: progress),
        permitted,
      );
    } catch (error) {
      // Missing progress costs a later PUT. A complete copy still needs
      // its own successful durable publication before announcement.
      if (permitted()) {
        appendDebugLog('Relay upload checkpoint failed: ${error.runtimeType}');
      }
    }
  }

  Future<void> _uploadRelayCopy(
    ContactRecord contact,
    _OutboundAttachmentState state, {
    bool midTransfer = false,
    void Function()? onStandby,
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
      return _allowsRelayGrant(
        contact,
        _acceptedFileRecipient(state.recipient),
        descriptor.sizeBytes,
      );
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
    Set<String>? handedOff;
    Future<bool>? outstanding;
    final startedAt = DateTime.now().toUtc();
    var announced = false;
    try {
      while (_relayCleanup.pending(id)) {
        await _relayCleanup.drain(id);
        if (!authorized() || _hasRelayCopy(id)) return;
      }
      final me = _requireIdentity();
      final peer = _acceptedFileRecipient(state.recipient);
      if (peer == null) return;
      previous = _savedRelayUploads(id, resumeFor: state);
      final resume = previous?.announcement == null
          ? null
          : RelayUploadResume(
              previous!,
              saved: _transferSessionById(id)?.relayBlobOffer,
            );
      final readSecret = deriveReadSecret(
        base64Decode(descriptor.encryptionKeyBase64),
        id,
      );
      final partialSession = resume == null
          ? _relayPrefixSession(state, peer)
          : null;
      final progress = partialSession == null
          ? null
          : RelayUploadProgress.open(
              file: descriptor,
              messageId: state.messageId,
              recipientBinding: partialSession.recipientBinding!,
              signingKey: peer.signingPublicKeyBase64!,
              secret: readSecret,
              saved: partialSession.relayUploadProgress,
            );
      final nowMs = _now().millisecondsSinceEpoch;
      final plan = RelayUploadPlan(
        me.configuredRelays,
        _readyUploadPin,
        peerHints: peer.routeHints,
        priorFailures: _blobAttempts[id] ?? 0,
        reusable: resume != null
            ? (relay, pin) => resume.canProbe(relay, pin, nowMs)
            : progress != null && progress.hasStamps
            ? (relay, pin) => progress.canProbe(relay, pin, nowMs)
            : null,
      );
      final relays = plan.standby == null
          ? plan.pins
          : {...plan.pins, ...plan.standby!.pins};
      if (relays.isEmpty) return;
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

      ({int start, List<String> names, List<EncryptedAttachmentBlock> blocks})?
      prepared;
      for (var index = 0; index < descriptor.effectiveChunkCount; index++) {
        // Stops when the receiver started after all, or the network or
        // energy state no longer allows it.
        if (working.isEmpty || !permitted()) {
          return;
        }
        if (index > 0 && progress != null && progress.nextCheckpoint == index) {
          // A pipelined PUT may still own the last position. Never save
          // it until it is accepted, even when its bytes are on the wire.
          final prior = outstanding;
          if (prior != null) {
            outstanding = null;
            if (!await prior || !permitted()) return;
            advanced(index);
          }
          final checkpoint = progress.checkpoint(
            index,
            working.where(registered),
            leftNow,
            _now().millisecondsSinceEpoch,
          );
          if (checkpoint != null) {
            await _saveRelayPrefix(state, peer, checkpoint, permitted);
            if (!permitted()) return;
          }
        }
        if (prepared != null &&
            index >= prepared.start + prepared.names.length) {
          prepared = null;
        }
        // After a restart, obtain exact ciphertext names from the ordinary
        // worker. A missing object uses the same prepared bytes for PUT.
        if (prepared == null && progress != null && progress.hasStamps) {
          final batch = progress.batch(
            index,
            working,
            _now().millisecondsSinceEpoch,
          );
          if (batch > 0) {
            final names = <String>[];
            final blocks = <EncryptedAttachmentBlock>[];
            for (var offset = 0; offset < batch; offset++) {
              blocks.add(
                await _readOutboundAttachmentBlock(
                  state,
                  index + offset,
                  onBlobHash: names.add,
                ),
              );
              if (!permitted()) return;
            }
            prepared = (start: index, names: names, blocks: blocks);
          }
        }
        // A pending network call needs the names and its own block only.
        // Release the rest of the batch before reading the next one.
        final batch = prepared == null
            ? null
            : (start: prepared.start, names: prepared.names);
        late final String name;
        final EncryptedAttachmentBlock block;
        if (batch == null) {
          block = await _readOutboundAttachmentBlock(
            state,
            index,
            onBlobHash: (hash) => name = hash,
          );
        } else {
          name = batch.names[index - batch.start];
          block = prepared!.blocks[index - batch.start];
        }
        blobHashes.add(name);
        plainHashes.add(block.hash);
        Future<bool> put(PeerEndpoint relay, {bool overlapping = false}) async {
          var accepted = false;
          try {
            // Reading and encrypting the chunk can outlive a permission
            // change. Recheck after those awaits and before each upload.
            if (!permitted() || !registered(relay)) return false;
            _registerHiddenRoute(relay);
            if (resume != null || batch != null) {
              bool live() {
                if (!permitted() || !registered(relay)) return false;
                if (batch == null) return true;
                final current = _acceptedFileRecipient(state.recipient);
                return current != null &&
                    _relayPrefixSession(state, current) != null;
              }

              int now() => _now().millisecondsSinceEpoch;
              Future<Set<String>> lookup(List<String> hashes) =>
                  _relayClient.hasBlobs(
                    host: relay.host,
                    port: relay.port,
                    protocol: relay.protocol,
                    hashes: hashes,
                    secret: readSecret,
                    expectedIdentityPublicKeyBase64: relays[relay],
                    stillAllowed: live,
                  );
              final expiry = resume != null
                  ? await resume.confirmed(
                      relay: relay,
                      pin: relays[relay]!,
                      index: index,
                      hash: name,
                      secret: readSecret,
                      permitted: live,
                      nowMs: now,
                      lookup: lookup,
                    )
                  : await progress!.confirmed(
                      relay: relay,
                      pin: relays[relay]!,
                      index: index,
                      hash: name,
                      start: batch!.start,
                      names: batch.names,
                      permitted: live,
                      nowMs: now,
                      lookup: lookup,
                    );
              if (!live()) return false;
              if (expiry != null && expiry > _now().millisecondsSinceEpoch) {
                if (resume != null) {
                  leftNow.note(relay.routeKey, name);
                } else {
                  progress!.noteReused(relay.routeKey);
                }
                leftNow.noteExpiry(relay.routeKey, expiry);
                return accepted = true;
              }
            }
            final pin = relays[relay]!;
            final ownerToken = _snapshot.relayTokens[pin];
            final grant = RelayClient.blobMutationGrant(ownerToken, _now());
            if (ownerToken == null || grant == null) return false;
            final until = grant.expiry;
            leftNow.note(relay.routeKey, name);
            var dated = false;
            accepted = await _relayClient.putBlob(
              ownerToken: ownerToken,
              timeout: grant.timeout,
              stillAllowed: () =>
                  permitted() &&
                  registered(relay) &&
                  _snapshot.relayTokens[pin] == ownerToken &&
                  (until == null || until.isAfter(_now())),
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
                dated = true;
              },
              expectedIdentityPublicKeyBase64: relays[relay],
            );
            if (accepted && !dated) progress?.withoutExpiry(relay.routeKey);
            return accepted;
          } catch (error) {
            appendDebugLog('Blob upload failed: ${error.runtimeType}');
            return false;
          } finally {
            // A refused piece can settle while the next block is being
            // prepared. Do not start another PUT for that failed copy.
            if (overlapping && !accepted) overlapFailed = true;
          }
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
        var destinations = plan;
        while (true) {
          Future<PeerEndpoint?> putWithFallback(PeerEndpoint relay) async {
            if (await put(relay)) return relay;
            // A replacement address has to accept every block itself.
            // After a partial failure the next retry rotates the whole file.
            final spare = index == 0 ? destinations.fallback[relay] : null;
            return spare != null && await put(spare) ? spare : null;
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
          // Both first probes refused the same sealed block. Spend the
          // second scheduled turn immediately on fresh servers only. Keep
          // its candidates bound to the initial permissions and pins.
          final next = destinations.standby;
          if (index != 0 || working.isNotEmpty || next == null) break;
          if (!permitted()) return;
          working.addAll(
            next.primaries.where(
              (relay) =>
                  registered(relay) && _readyUploadPin(relay) == relays[relay],
            ),
          );
          if (working.isEmpty) return;
          onStandby?.call();
          destinations = next;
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
      bool available() => permitted() && working.every(registered);
      final saved = await _stageRelayCopy(
        state,
        announcement,
        relays,
        contact,
        available,
        resume,
      );
      bool mayAnnounce() =>
          available() &&
          (saved == null ||
              identical(_transferSessionById(id)?.relayBlobOffer, saved));
      await _sendRelayAnnouncement(
        contact,
        announcement,
        mayAnnounce,
        onHandoff: () {
          if (saved != null) handedOff ??= announcement.relays.toSet();
        },
      );
      if (attached() && identical(_leftBlobs[id], leftNow)) {
        announced = true;
        leftNow.announcement = announcement;
        progress?.announced(leftNow, announcement);
        final partial = leftNow.takePartial(announcement.relays.toSet());
        partial.preserve(previous);
        if (partial.uploads.isNotEmpty) {
          unawaited(_deleteLeftBlobs(id, partial));
        }
        _watchRelayExpiry(id, leftNow);
        _noteRelayCopyAnnounced(state, contact, mayAnnounce);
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
            var reclaim = left;
            if (retained && attached()) {
              // A transport failure after handoff is not proof the
              // recipient missed the grant. Keep complete saved copies
              // available for that reader and a bounded retry.
              final protected = handedOff;
              if (protected != null) reclaim = left.takePartial(protected);
              reclaim.preserve(previous);
            } else {
              left.include(previous);
              // Terminal receipt during a replacement PUT can precede
              // publication of the new vault record. Retire only the
              // remaining, independently authenticated old destinations.
              if (previous != null && previous.announcement != null) {
                previous.preserve(left);
                unawaited(_deleteLeftBlobs(id, previous));
              }
            }
            unawaited(_deleteLeftBlobs(id, reclaim));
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
      var delay = MessengerController.blobSlowAfter;
      for (final route in skipped.uploads.keys) {
        final pin = skipped.relays[route]?.key;
        final pause = pin == null ? null : _relayFilePause(pin);
        if (pause != null && pause > delay) delay = pause;
      }
      if (skipped.uploads.isNotEmpty &&
          current() &&
          await retryAfter(delay) &&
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
          final ownerToken = _snapshot.relayTokens[relay.key];
          final grant = RelayClient.blobMutationGrant(
            ownerToken,
            _now(),
            timeout: const Duration(seconds: 6),
          );
          if (ownerToken == null || grant == null) break;
          final until = grant.expiry;
          _registerHiddenRoute(relay.endpoint);
          final busy = await _relayClient.deleteBlobs(
            ownerToken: ownerToken,
            timeout: grant.timeout,
            stillAllowed: () =>
                permitted() &&
                _snapshot.relayTokens[relay.key] == ownerToken &&
                (until == null || until.isAfter(_now())),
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
          if (retry && permitted() && _relayFilePause(relay.key) != null) {
            // A pause refused the command. The only possible retry is
            // still limited to this profile's remaining owned hashes.
            final expiry = left.expiryOf(routeKey);
            if (expiry != null) skipped.noteExpiry(routeKey, expiry);
            for (final hash in hashes.skip(start)) {
              skipped.note(routeKey, hash);
            }
          }
          // Unreachable blobs expire on the relay.
          appendDebugLog('Blob delete failed: ${error.runtimeType}');
          break;
        }
      }
    }
    return skipped;
  }
}

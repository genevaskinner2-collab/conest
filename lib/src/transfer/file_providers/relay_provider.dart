part of '../../messenger_controller.dart';

/// Relay blobs share the request window, authenticated decrypt, partial
/// journal and recipient completion path with ordinary attachment blocks.
extension _RelayProvider on MessengerController {
  // An unsuccessful provider read uses the same bounded wakeup as a
  // failed peer handoff. No extra timers per block, even for a whole
  // window of failed reads. The ordinary stall timer remains a backstop.
  void _scheduleBlockRefill(_InboundAttachmentState state) {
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
      final peer = _contactByDeviceId(state.peerDeviceId);
      if (peer != null) _startInboundRequestWindow(state, peer);
    });
  }

  Future<void> _fetchBlobBlock(
    _InboundAttachmentState state,
    BlockSource source,
    ContactRecord primary,
    int index,
  ) async {
    final lease = state.sources.claimProvider(index, source);
    if (lease == null) return;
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
          pin == null ||
          pin.isEmpty ||
          state.blobRelays[source.id] != binding ||
          _pinnedIdentityKeyForRoute(relay) != pin ||
          identity?.configuredRelays.any((r) => r.routeKey == source.id) !=
              true) {
        return false;
      }
      final contact = _contactByDeviceId(state.peerDeviceId);
      return contact != null &&
          contact.deviceId == primary.deviceId &&
          contact.accountId == primary.accountId &&
          contact.pairingRequestId == primary.pairingRequestId &&
          contact.publicKeyBase64 == state.blobPeerKey &&
          contact.signingPublicKeyBase64 == state.blobPeerSigningKey &&
          contact.canSendOutbound &&
          _legacyRouteAllowed(
            relay,
            _effectiveTransports(contact),
            _contentPolicies(contact, fileContentClass(descriptor.sizeBytes)),
          );
    }

    try {
      if (blobs == null || relay == null || !current()) return;
      final size =
          min(
            descriptor.chunkSize,
            descriptor.sizeBytes - index * descriptor.chunkSize,
          ) +
          16;
      final bytes = await lease.wait(
        _relayClient.getBlob(
          host: relay.host,
          port: relay.port,
          protocol: relay.protocol,
          hash: blobs.blobHashes[index],
          size: size,
          secret: blobs.readSecret,
          expectedIdentityPublicKeyBase64: pin,
        ),
      );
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
        state.sources.failed(index, source);
        if (!state.sources.hasRequest(index)) {
          state.requestedInFlight.remove(index);
          _scheduleBlockRefill(state);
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
    if (descriptor.chunkSize != MessengerController._attachmentChunkSize ||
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
      try {
        await _uploadRelayCopy(contact, state, midTransfer: midTransfer);
      } on TransportSendCancelled {
        // A permission change may have retired the announcement.
      } catch (error) {
        appendDebugLog('Could not leave blobs for $id: ${error.runtimeType}');
      }
      if (!current() ||
          _leftBlobs.containsKey(id) ||
          _blobLeaveTimers.containsKey(id) ||
          _blobWaiters.containsKey(id)) {
        return;
      }
      // A pause during an active PUT should not cost a retry or delay a
      // resume by the full backoff interval.
      if (state.paused ||
          !_blobUploadAllowed ||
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
      if (_leftBlobs.containsKey(id) ||
          _leavingBlobs.contains(id) ||
          _blobUploadRelays().isEmpty) {
        return;
      }
      final last = state.lastChunkAt ?? state.activatedAt;
      final stall = MessengerController.blobSlowAfter;
      final plan = ProviderCoordinator.relayDispatch(
        total: descriptor.effectiveChunkCount,
        served: state.servedBlocks.length,
        blocked: state.paused || !_blobUploadAllowed,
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

  Future<void> _uploadRelayCopy(
    ContactRecord contact,
    _OutboundAttachmentState state, {
    bool midTransfer = false,
  }) async {
    final descriptor = state.descriptor;
    final id = descriptor.id;
    final owner = _contactApprovalGeneration;
    final pauseTurn = state.pauseTurn;
    final peerPauseTurn = state.peerPauseTurn;
    bool attached() =>
        !_disposed &&
        identical(owner, _contactApprovalGeneration) &&
        identical(_outboundAttachments[id], state);
    bool authorized() =>
        attached() &&
        !state.paused &&
        state.pauseTurn == pauseTurn &&
        state.peerPauseTurn == peerPauseTurn &&
        _acceptedFileRecipient(state.recipient) != null &&
        _blobUploadAllowed &&
        _mayLeaveBlobs(contact, descriptor.sizeBytes);
    // The receiver started (unless it is only slow): nothing to leave.
    if ((state.servedBlocks.isNotEmpty && !midTransfer) ||
        state.servedBlocks.length >= descriptor.effectiveChunkCount ||
        !authorized() ||
        descriptor.effectiveChunkCount < 1 ||
        descriptor.effectiveChunkCount > BlobAnnouncement.maxBlocks ||
        _leftBlobs.containsKey(id) ||
        !_leavingBlobs.add(id)) {
      return;
    }
    LeftBlobs? left;
    LeftBlobs? previous;
    final startedAt = DateTime.now().toUtc();
    var announced = false;
    try {
      while (_relayCleanup.pending(id)) {
        await _relayCleanup.drain(id);
        if (!authorized() || _leftBlobs.containsKey(id)) return;
      }
      final me = _requireIdentity();
      final relays = _blobUploadRelays();
      if (relays.isEmpty) return;
      previous = _savedRelayUploads(id);
      final leftNow = left = LeftBlobs(
        peerDeviceId: contact.deviceId,
        relays: {
          for (final entry in relays.entries)
            entry.key.routeKey: (endpoint: entry.key, key: entry.value),
        },
      )..uploading = true;
      state.relayCopyAnnounced = false;
      _leftBlobs[id] = leftNow;
      final readSecret = deriveReadSecret(
        base64Decode(descriptor.encryptionKeyBase64),
        id,
      );
      // A receiver that was slow is back when it fetches a block after
      // the upload began; one that had not started, when it starts.
      bool receiverBack() => midTransfer
          ? (state.lastChunkAt?.isAfter(startedAt) ?? false)
          : state.servedBlocks.isNotEmpty;
      bool permitted() =>
          identical(_leftBlobs[id], leftNow) && !receiverBack() && authorized();
      bool registered(PeerEndpoint relay) {
        final pin = relays[relay];
        return pin != null &&
            _snapshot.relayTokens[pin] != null &&
            _pinnedIdentityKeyForRoute(relay) == pin &&
            (identity?.configuredRelays.any(
                  (r) => r.routeKey == relay.routeKey,
                ) ??
                false);
      }

      final blobHashes = <String>[];
      final plainHashes = <Uint8List>[];
      final working = relays.keys.toSet();
      for (var index = 0; index < descriptor.effectiveChunkCount; index++) {
        // Stops when the receiver started after all, or the network or
        // energy state no longer allows it.
        if (working.isEmpty || !permitted()) {
          return;
        }
        final block = await _readOutboundAttachmentBlock(state, index);
        final name = blobHashOf(block.ciphertext);
        blobHashes.add(name);
        plainHashes.add(block.hash);
        Future<bool> put(PeerEndpoint relay) async {
          try {
            // Reading and encrypting the chunk can outlive a permission
            // change. Recheck after those awaits and before each upload.
            if (!permitted() || !registered(relay)) return false;
            leftNow.note(relay.routeKey, name);
            return await _relayClient.putBlob(
              host: relay.host,
              port: relay.port,
              protocol: relay.protocol,
              hash: name,
              bytes: block.ciphertext,
              secret: readSecret,
              expectedIdentityPublicKeyBase64: relays[relay],
            );
          } catch (error) {
            appendDebugLog(
              'Blob upload to ${relay.label} failed: ${error.runtimeType}',
            );
            return false;
          }
        }

        // At most two pinned destinations share this immutable block. Keep
        // just one block live and drain all started PUTs before cleanup.
        final window = ProviderCoordinator.plan(
          sealedBytes: block.ciphertext.length,
          remainingMs: 60000,
          slots: working.length,
        );
        if (window == null) return;
        final targets = working.toList();
        for (var start = 0; start < targets.length; start += window.pieces) {
          if (!permitted()) return;
          final batch = targets.sublist(
            start,
            min(start + window.pieces, targets.length),
          );
          final done = await Future.wait(batch.map(put));
          for (var i = 0; i < done.length; i++) {
            if (!done[i]) working.remove(batch[i]);
          }
        }
      }
      working.retainWhere(registered);
      if (!permitted() || working.isEmpty) return;
      final announcement = BlobAnnouncement(
        attachmentId: id,
        relays: [for (final relay in working) relay.routeKey],
        blobHashes: blobHashes,
        plainHashes: plainHashes,
        readSecret: readSecret,
      );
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
      bool mayAnnounce() => permitted() && working.every(registered);
      if (!mayAnnounce()) return;
      await _deliverToContact(
        contact: contact,
        recipientDeviceId: contact.deviceId,
        envelope: envelope,
        beforeHandoff: () {
          if (!mayAnnounce()) {
            throw const TransportSendCancelled(
              'Relay copy authorization changed.',
            );
          }
        },
      );
      if (attached() && identical(_leftBlobs[id], leftNow)) {
        announced = true;
        final partial = leftNow.takePartial(announcement.relays.toSet());
        if (partial.uploads.isNotEmpty) {
          unawaited(_deleteLeftBlobs(id, partial));
        }
        await _noteRelayCopyAnnounced(state, announcement, relays, contact);
      }
    } on AttachmentBlockBusy {
      // The next relay opportunity can start a fresh upload.
      return;
    } finally {
      _leavingBlobs.remove(id);
      // A receipt or removal during a PUT defers deletion until all
      // started PUTs have settled, even if the announcement was accepted.
      if (left != null) {
        left.uploading = false;
        final retained = identical(_leftBlobs[id], left);
        if (!announced || !retained || !attached()) {
          if (retained) _leftBlobs.remove(id);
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
          live() && !_disposed && identical(owner, _contactApprovalGeneration);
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
      for (var start = 0; start < hashes.length; start += 64) {
        if (!current()) return skipped;
        if (_snapshot.relayTokens[relay.key] == null ||
            _pinnedIdentityKeyForRoute(relay.endpoint) != relay.key ||
            identity?.configuredRelays.any((r) => r.routeKey == routeKey) !=
                true) {
          break;
        }
        try {
          final batch = hashes.sublist(start, min(start + 64, hashes.length));
          final busy = await _relayClient.deleteBlobs(
            host: relay.endpoint.host,
            port: relay.endpoint.port,
            protocol: relay.endpoint.protocol,
            hashes: batch,
            expectedIdentityPublicKeyBase64: relay.key,
          );
          if (retry && current()) {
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

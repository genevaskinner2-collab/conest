part of '../../messenger_controller.dart';

/// Relay blobs share the request window, authenticated decrypt, partial
/// journal and recipient completion path with ordinary attachment blocks.
extension _RelayProvider on MessengerController {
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
        }
        // The transfer already owns a single retry timer. Other arriving
        // blocks refill the window sooner, without a timer per failure.
        if (state.retryTimer?.isActive != true) _scheduleAttachmentRetry(id);
      }
    }
  }

  /// Cleanup is restricted to this profile's upload list and original pin.
  /// A relay's response may narrow a batch for retry, never expand it.
  Future<void> _deleteLeftBlobs(LeftBlobs left, {bool retry = true}) async {
    final owner = _contactApprovalGeneration;
    bool current() =>
        !_disposed && identical(owner, _contactApprovalGeneration);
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
        if (!current()) return;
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
    if (skipped.uploads.isNotEmpty && current()) {
      Timer(MessengerController.blobSlowAfter, () {
        if (current()) unawaited(_deleteLeftBlobs(skipped, retry: false));
      });
    }
  }
}

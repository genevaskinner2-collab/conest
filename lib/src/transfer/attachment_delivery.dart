part of '../messenger_controller.dart';

/// One encrypted attachment range. Discovery, adapter retries and the
/// outer timeout must all belong to the same registered endpoint.
extension _AttachmentDelivery on MessengerController {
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

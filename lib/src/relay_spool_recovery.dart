part of 'messenger_controller.dart';

/// One sender recovery owns its reservation and at most two in-flight GETs.
/// A separate signal per read keeps completed requests out of the wait list.
final class _RelayRecovery {
  _RelayRecovery(this.session);

  final TransferSession session;
  String get peer => session.peerDeviceIds.single;
  final _reads = <Completer<void>, PeerEndpoint>{};
  void Function()? reviewRoutes;
  int verifiedBytes = 0;
  bool stopped = false;

  void stop() {
    if (stopped) return;
    stopped = true;
    for (final signal in _reads.keys) {
      if (!signal.isCompleted) signal.complete();
    }
  }

  void withdraw(PeerEndpoint relay) {
    for (final entry in _reads.entries) {
      if (identical(entry.value, relay) && !entry.key.isCompleted) {
        entry.key.complete();
      }
    }
  }

  Future<Uint8List> read(
    PeerEndpoint relay,
    int timeoutMs,
    Future<Uint8List> Function(Future<void> cancelled) start,
  ) async {
    if (stopped) throw StateError('Relay recovery cancelled.');
    final signal = Completer<void>();
    _reads[signal] = relay;
    try {
      // The session cancels its own stream. Also retire the staging writer
      // promptly if a client is still waiting for a connection or a permit.
      final bytes = await Future.any<Uint8List?>([
        start(signal.future),
        signal.future.then<Uint8List?>((_) => null),
      ]).timeout(
        Duration(milliseconds: timeoutMs),
        onTimeout: () {
          if (!signal.isCompleted) signal.complete();
          return null;
        },
      );
      if (stopped || signal.isCompleted || bytes == null) {
        throw StateError('Relay recovery cancelled.');
      }
      return bytes;
    } finally {
      _reads.remove(signal);
    }
  }
}

/// The vault still owns the pending transfer even if the private spool went
/// missing. A recipient can finish from the relay while this sender is idle.
extension _RelaySpoolRecovery on MessengerController {
  void _stopRelayRecovery(String id, {String? fromDeviceId}) {
    final recovery = _recoveringRelaySpools[id];
    if (recovery != null &&
        (fromDeviceId == null || recovery.peer == fromDeviceId)) {
      recovery.stop();
    }
  }

  void _stopRelayRecoveries() {
    for (final recovery in _recoveringRelaySpools.values) {
      recovery.stop();
    }
  }

  /// A crash between moving our private spool to cache and committing the
  /// recipient's receipt leaves a pending session. Reuse its exact bytes,
  /// never the cache name as proof of delivery.
  Future<String?> _verifiedPromotedSpool(
    Directory root,
    TransferSession session,
    ContactRecord contact,
  ) async {
    final id = session.id;
    final peer = contact.deviceId;
    final descriptor = session.attachment;
    final message = _messageById(peer, session.messageId);
    if (!contact.canSendOutbound ||
        contact.ownDevice ||
        session.sourcePath != null ||
        session.chatDeviceId != null ||
        session.peerDeviceIds.length != 1 ||
        session.state == TransferState.completed ||
        session.relativePath !=
            p.join('spool', '${attachmentStorageKey(id)}.bin') ||
        descriptor.id != id ||
        descriptor.protocolVersion != 2 ||
        message == null ||
        message.deleted ||
        !message.outbound ||
        message.senderDeviceId != identity?.deviceId ||
        message.recipientDeviceId != peer ||
        message.state == DeliveryState.canceled ||
        (session.relayBlobOffer != null &&
            session.relayBlobOffer?['peerSigningKey'] !=
                contact.signingPublicKeyBase64) ||
        jsonEncode(message.attachment?.toJson()) !=
            jsonEncode(descriptor.toJson())) {
      return null;
    }
    final key = attachmentStorageKey('sha256:${descriptor.fileHashBase64}');
    final relative = p.join('cache', key);
    if (!await verifyAttachmentCopy(
          root,
          relative,
          sizeBytes: descriptor.sizeBytes,
          sha256Base64: descriptor.fileHashBase64,
        ) ||
        !identical(_transferSessionById(id), session) ||
        !identical(_messageById(peer, session.messageId), message) ||
        !identical(_contactByDeviceId(peer), contact)) {
      return null;
    }
    return p.join(root.path, relative);
  }

  TransferSession? _missingRelayTransfer(String id, [String? peer]) {
    if (_outboundAttachments.containsKey(id)) return null;
    final session = _transferSessionById(id);
    if (session == null ||
        session.direction != TransferDirection.outbound ||
        session.state != TransferState.failed ||
        session.sourceKind != TransferSourceKind.privateSpool ||
        session.sourcePath != null ||
        session.requiresLan ||
        session.lanOnly ||
        session.chatDeviceId != null ||
        session.peerDeviceIds.length != 1 ||
        session.attachment.id != id ||
        session.relayBlobOffer?['attachmentId'] != id ||
        session.relativePath !=
            p.join('spool', '${attachmentStorageKey(id)}.bin')) {
      return null;
    }
    final recipient = session.peerDeviceIds.single;
    if (peer != null && recipient != peer) return null;
    final message = _messageById(recipient, session.messageId);
    if (message == null ||
        !message.outbound ||
        message.senderDeviceId != identity?.deviceId ||
        message.recipientDeviceId != recipient ||
        message.attachment?.id != id ||
        message.state != DeliveryState.failed) {
      return null;
    }
    return session;
  }

  /// Validate a remote terminal event before it can stop recovery, retire a
  /// queue slot or reclaim any uploaded blocks. A device address can be
  /// reused after removal. Local cancellation does not require the peer.
  bool _outboundReceiptAllowed(
    String id,
    ContactRecord sender, {
    bool cancel = false,
  }) {
    if (_disposed || _contactApprovalResets != 0 || !hasIdentity) return false;
    final peer = _relayContact(sender.deviceId);
    if (peer == null || !sender.sameRecipientAs(peer)) return false;
    final session = _transferSessionById(id);
    final outbound = _outboundAttachments[id];
    final inbound = _inboundAttachments[id];
    final left = _leftBlobs[id];
    if (inbound != null || session?.direction == TransferDirection.inbound) {
      // Only a cancellation from the sender can retire an incoming file.
      if (!cancel ||
          inbound == null ||
          inbound.peerDeviceId != peer.deviceId ||
          outbound != null ||
          left != null) {
        return false;
      }
      if (session == null) return true;
      final saved = session.relayBlobOffer;
      return session.direction == TransferDirection.inbound &&
          session.messageId == inbound.messageId &&
          session.peerDeviceIds.contains(peer.deviceId) &&
          (saved == null || _savedBlobPeerMatches(peer, saved));
    }
    if (outbound != null && !outbound.recipient.sameRecipientAs(peer)) {
      return false;
    }
    if (left != null && left.peerDeviceId != peer.deviceId) return false;
    // A duplicate receipt can still unstick the original queue after its
    // transfer row was removed. It cannot grant deletion of an orphan.
    if (session == null) return outbound != null || left == null;
    if (session.direction != TransferDirection.outbound ||
        session.peerDeviceIds.singleOrNull != peer.deviceId ||
        (outbound != null && session.messageId != outbound.messageId) ||
        !_transferRecipientMatches(session, peer)) {
      return false;
    }
    final saved = session.relayBlobOffer;
    return saved == null ||
        (saved['attachmentId'] == id &&
            peer.signingPublicKeyBase64 != null &&
            saved['peerSigningKey'] == peer.signingPublicKeyBase64);
  }

  /// A completion or cancellation takes precedence over a pending recovery.
  bool _settleMissingRelayTransfer(
    String id,
    String peer,
    DeliveryState result,
  ) {
    final session = _missingRelayTransfer(id, peer);
    if (session == null) return false;
    if (result == DeliveryState.delivered) {
      final signingKey = _contactByDeviceId(peer)?.signingPublicKeyBase64;
      if (signingKey == null ||
          signingKey != session.relayBlobOffer?['peerSigningKey']) {
        return false;
      }
    }
    _dropLeftBlobs(id, fromDeviceId: peer);
    _removeTransferSession(id);
    _updateMessageState(peer, session.messageId, result);
    if (result == DeliveryState.delivered) {
      _syncConfirmedFile(peer, session.messageId, session.attachment);
    }
    notifyListeners();
    return true;
  }

  String? _registeredSpoolPin(PeerEndpoint relay) {
    if (!_relayCanCarryBlob(relay)) return null;
    final pin = _pinnedIdentityKeyForRoute(relay);
    return pin == null || _snapshot.relayTokens[pin] == null ? null : pin;
  }

  void _restoreReplacedCopies(
    LeftBlobs detached,
    BlobAnnouncement announcement,
    Map<String, dynamic> saved,
  ) {
    announcement.restoreReplacedCopies(
      detached,
      saved,
      identity?.configuredRelays ?? const [],
      _registeredSpoolPin,
      _now().millisecondsSinceEpoch,
    );
  }

  /// A past upload does not count as a current relay handoff or suppress
  /// a renewed offer. Recovery and deletion remain tied to our own spool.
  LeftBlobs? _savedRelayUploads(String id, {_OutboundAttachmentState? resumeFor}) {
    final session = _transferSessionById(id);
    final offer = session?.relayBlobOffer;
    if (session == null ||
        session.direction != TransferDirection.outbound ||
        session.sourceKind != TransferSourceKind.privateSpool ||
        session.id != id ||
        session.sourcePath != null ||
        session.chatDeviceId != null ||
        session.relativePath !=
            p.join('spool', '${attachmentStorageKey(id)}.bin') ||
        session.peerDeviceIds.length != 1 ||
        offer == null ||
        offer['attachmentId'] != id ||
        offer['pins'] is! Map) {
      return null;
    }
    final peer = session.peerDeviceIds.single;
    final announcement = BlobAnnouncement.parse(
      offer,
      blocks: session.attachment.effectiveChunkCount,
    );
    if (announcement == null ||
        !announcement.matchesSavedUpload(
          session.attachment,
          blockBytes: MessengerController._attachmentChunkSize,
        )) {
      return null;
    }
    final pins = offer['pins'] as Map;
    final left = LeftBlobs(peerDeviceId: peer, relays: {});
    if (resumeFor != null &&
        resumeFor.messageId == session.messageId &&
        resumeFor.peerDeviceId == peer &&
        resumeFor.sourceKind == TransferSourceKind.privateSpool &&
        _transferRecipientMatches(session, resumeFor.recipient) &&
        resumeFor.recipient.signingPublicKeyBase64 != null &&
        resumeFor.recipient.signingPublicKeyBase64 == offer['peerSigningKey'] &&
        announcement.matchesSavedUpload(
          resumeFor.descriptor,
          blockBytes: MessengerController._attachmentChunkSize,
        )) {
      left.announcement = announcement;
    }
    for (final relay in announcement.savedEndpoints(
      identity?.configuredRelays ?? const [],
      pins,
      _registeredSpoolPin,
      saved: offer,
    )) {
      final route = relay.routeKey;
      left.relays[route] = (endpoint: relay, key: pins[route] as String);
      left.uploads[route] = announcement.blobHashes.toSet();
      final expiry = announcement.relayExpiryMs[route];
      if (expiry != null) left.noteExpiry(route, expiry);
    }
    _restoreReplacedCopies(left, announcement, offer);
    return left.uploads.isEmpty ? null : left;
  }

  Future<void> _recoverRelaySpool(TransferSession session) async {
    final id = session.id;
    final owner = _contactApprovalOwner;
    final network = _blockNetwork;
    if (owner == null || _recoveringRelaySpools.containsKey(id)) return;
    final recovery = _RelayRecovery(session);
    final peer = recovery.peer;
    final offer = session.relayBlobOffer!;
    final descriptor = session.attachment;
    final pins = offer['pins'];
    final key = offer['peerSigningKey'];
    bool current() =>
        !_disposed &&
        !recovery.stopped &&
        identical(_recoveringRelaySpools[id], recovery) &&
        identical(_contactApprovalOwner, owner) &&
        identical(_transferSessionById(id), session) &&
        !_outboundAttachments.containsKey(id);
    ContactRecord check() {
      final contact = _relayContact(peer);
      if (!current() ||
          !identical(network, _blockNetwork) ||
          !conestActive ||
          session.pausedByMe ||
          session.pausedByPeer ||
          contact == null ||
          !_transferRecipientMatches(session, contact) ||
          key is! String ||
          key.isEmpty ||
          contact.signingPublicKeyBase64 != key ||
          !_blobUploadAllowed ||
          !_relayPolicyAllows(contact, descriptor.sizeBytes)) {
        throw StateError('Relay recovery no longer permitted.');
      }
      return contact;
    }

    _recoveringRelaySpools[id] = recovery;
    notifyListeners();
    File? staged;
    try {
      check();
      _validateIncomingAttachmentDescriptor(descriptor);
      final announcement = BlobAnnouncement.parse(
        offer,
        blocks: descriptor.effectiveChunkCount,
      );
      if (announcement == null ||
          pins is! Map ||
          descriptor.chunkSize != MessengerController._attachmentChunkSize ||
          jsonEncode(
                _messageById(peer, session.messageId)?.attachment?.toJson(),
              ) !=
              jsonEncode(descriptor.toJson())) {
        throw const FormatException('Invalid saved upload.');
      }
      final fileKey = base64Decode(descriptor.encryptionKeyBase64);
      final header = AttachmentBlockHeader(descriptor);
      if (announcement.readSecret != deriveReadSecret(fileKey, id)) {
        throw const FormatException('Wrong upload.');
      }
      final root = await _attachmentRoot();
      final spool = Directory(p.join(root.path, 'spool'));
      final target = File(p.join(root.path, session.relativePath));
      final canonical = p.join(await root.resolveSymbolicLinks(), 'spool');
      Future<void> guardPath() async {
        if (await FileSystemEntity.type(spool.path, followLinks: false) !=
                FileSystemEntityType.directory ||
            !p.equals(await spool.resolveSymbolicLinks(), canonical) ||
            await FileSystemEntity.type(target.path, followLinks: false) !=
                FileSystemEntityType.notFound) {
          throw StateError('Spool location changed.');
        }
        check();
      }

      await guardPath();
      final capacity = await _storageCapacityProvider(root.path);
      if (!_canAllocateStorage(
        capacity,
        _recoveringRelaySpools.values.fold<int>(
          0,
          (n, job) => n + job.session.attachment.sizeBytes,
        ),
      )) {
        throw StateError('Storage reserve unavailable.');
      }
      await guardPath();
      final temporary = File(p.join(canonical, '${_randomId("recover")}.tmp'));
      await temporary.create(exclusive: true);
      staged = temporary;
      await restrictFileToOwner(temporary);
      await guardPath();
      final withdrawn = <PeerEndpoint>{};
      bool authorized(PeerEndpoint relay) {
        final pin = pins[relay.routeKey];
        return !withdrawn.contains(relay) &&
            !announcement.expired(relay.routeKey, _now().millisecondsSinceEpoch) &&
            pin is String &&
            pin.isNotEmpty &&
            _registeredSpoolPin(relay) == pin &&
            (identity?.configuredRelays.any(
                  (r) => r.routeKey == relay.routeKey && r.path == relay.path,
                ) ??
                false);
      }

      final used = <PeerEndpoint>{};
      if (await FileSystemEntity.type(temporary.path, followLinks: false) !=
              FileSystemEntityType.file ||
          !p.equals(await temporary.resolveSymbolicLinks(), temporary.path)) {
        throw StateError('Invalid staging file.');
      }
      check();
      final output = await temporary.open(mode: FileMode.writeOnlyAppend);
      try {
        final sources = announcement.savedEndpoints(
          identity?.configuredRelays ?? const [],
          pins,
          _registeredSpoolPin,
          saved: offer,
        );
        // A pin edit or explicit removal must release held reads now,
        // including a queued stream on a still-connected relay session.
        // A surviving second source can finish unless removed bytes
        // have already contributed to the staged file.
        recovery.reviewRoutes = () {
          if (!current()) return;
          if (!used.every(authorized)) {
            recovery.stop();
            return;
          }
          sources.removeWhere((relay) {
            if (authorized(relay)) return false;
            withdrawn.add(relay);
            recovery.withdraw(relay);
            return true;
          });
          if (sources.isEmpty) recovery.stop();
        };
        final ordering = RouteStriper<PeerEndpoint>(now: _now);
        Future<Uint8List> read(int index) async {
          final size = min(
            descriptor.chunkSize,
            descriptor.sizeBytes - index * descriptor.chunkSize,
          );
          for (final relay in ordering.order(sources)) {
            check();
            if (!sources.contains(relay) || !authorized(relay)) continue;
            final timeout = announcement.readTimeoutMs(
              relay.routeKey,
              size + 16,
              _now().millisecondsSinceEpoch,
            );
            if (timeout == null) continue;
            final lease = ordering.begin(relay, size + 16);
            var received = false;
            try {
              _registerHiddenRoute(relay);
              final bytes = await recovery.read(
                relay,
                timeout,
                (cancelled) => _relayClient.getBlob(
                  cancelled: cancelled,
                  stillAllowed: () {
                    check();
                    return sources.contains(relay) && authorized(relay);
                  },
                  host: relay.host,
                  port: relay.port,
                  protocol: relay.protocol,
                  hash: announcement.blobHashes[index],
                  size: size + 16,
                  secret: announcement.readSecret,
                  expectedIdentityPublicKeyBase64:
                      pins[relay.routeKey] as String,
                ),
              );
              received = true;
              check();
              if (!sources.contains(relay) ||
                  !authorized(relay) ||
                  bytes.length != size + 16) {
                throw const FormatException('Invalid relay block.');
              }
              final block = await _attachmentBlockWorker.decryptRelay(
                expectedBlobHash: announcement.blobHashes[index],
                key: fileKey,
                nonce: header.nonce(index),
                aad: header.associatedData(index, size),
                ciphertext: bytes,
                expectedHash: announcement.plainHashes[index],
              );
              check();
              if (block.length != size ||
                  !sources.contains(relay) ||
                  !authorized(relay)) {
                throw const FormatException('Invalid block.');
              }
              ordering.succeeded(lease);
              used.add(relay);
              return block;
            } on AttachmentBlockBusy {
              ordering.cancelled(lease);
              rethrow;
            } catch (error) {
              ordering.failed(lease);
              // A missing object does not establish that the same relay
              // lacks the next block. Failed verification or a bad pin
              // retires that destination for the rest of the recovery.
              if (received || error is RelayIdentityMismatchException ||
                  error is FormatException) {
                if (sources.remove(relay)) recovery.withdraw(relay);
              }
            }
          }
          throw StateError('Relay block unavailable.');
        }

        await ProviderCoordinator.restoreSpool(
          count: descriptor.effectiveChunkCount,
          sealedBytes: descriptor.chunkSize + 16,
          slots: () {
            check();
            var available = 0;
            var ready = 0;
            var proven = false;
            for (final relay in sources) {
              if (!authorized(relay)) continue;
              available++;
              if (ordering.isResting(relay) || ordering.isLate(relay)) continue;
              ready++;
              proven |= used.contains(relay);
            }
            return ProviderCoordinator.recoverySlots(
              available: available,
              ready: ready,
              proven: proven,
              parallel: _currentEnergyBudget.hedgedBlocks,
            );
          },
          read: read,
          write: (plain) async {
            check();
            if (!used.every(authorized)) throw StateError('Relay changed.');
            await output.writeFrom(plain);
            if (current()) {
              recovery.verifiedBytes += plain.length;
              if (_appInForeground) _scheduleTransferVisualUpdate();
            }
          },
        );
        await output.flush();
        if (!used.every(authorized)) throw StateError('Relay changed.');
      } finally {
        await output.close();
      }
      await guardPath();
      final verified = await hashAttachmentFile(temporary.path);
      if (verified.sizeBytes != descriptor.sizeBytes ||
          verified.sha256Base64 != descriptor.fileHashBase64) {
        throw const FormatException('Wrong recovered file.');
      }
      await guardPath();
      if (await FileSystemEntity.type(temporary.path, followLinks: false) !=
              FileSystemEntityType.file ||
          !p.equals(await temporary.resolveSymbolicLinks(), temporary.path)) {
        throw StateError('Staging file changed.');
      }
      final recipient = check();
      if (!used.every(authorized) ||
          FileSystemEntity.typeSync(target.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw StateError('Relay or file changed.');
      }
      // One metadata operation, with no yield between the last session check
      // and promotion. No original user-selected path is ever considered.
      temporary.renameSync(target.path);
      staged = null;
      final state = _OutboundAttachmentState(
        messageId: session.messageId,
        recipient: recipient,
        sourcePath: target.path,
        sourceKind: TransferSourceKind.privateSpool,
        descriptor: descriptor,
        requiresLan: false,
      );
      _outboundAttachments[id] = state;
      _locallyAvailableAttachments.add(id);
      final pending = session.copyWith(
        state: TransferState.pending,
        clearLastError: true,
        updatedAt: _now().toUtc(),
      );
      _upsertTransferSession(pending);
      _updateMessageState(peer, session.messageId, DeliveryState.pending);
      bool stillPending() =>
          !_disposed &&
          identical(_contactApprovalOwner, owner) &&
          identical(_outboundAttachments[id], state) &&
          identical(_transferSessionById(id), pending) &&
          !state.paused;
      try {
        await _saveSnapshotSilently(notify: false);
      } catch (_) {
        // The verified file already exists at its owned path. Keep it for
        // an ordinary retry without repeating the GETs. A newer pause or
        // receipt must win, and a failed vault must not trigger a save loop.
        if (stillPending()) {
          _upsertTransferSession(pending.copyWith(
            state: TransferState.failed,
            lastError: 'The file was restored. Check free space and retry sending.',
            updatedAt: _now().toUtc(),
          ));
          _updateMessageState(peer, session.messageId, DeliveryState.failed);
        }
        return;
      }
      if (!stillPending()) return;
      final contact = _acceptedFileRecipient(recipient);
      if (contact != null &&
          _transferRecipientMatches(pending, contact) &&
          contact.signingPublicKeyBase64 == key) {
        _enqueueOutbound(contact, id);
        _pumpOutboundQueue(contact);
      }
    } on AttachmentBlockBusy {
      // Leave the pending session and the source list intact for retry.
      return;
    } catch (_) {
      if (current()) {
        _setTransferSessionState(
          id,
          TransferState.failed,
          error:
              'Could not restore the relay copy. Check connectivity and free space, or resend the file.',
        );
      }
    } finally {
      recovery.reviewRoutes = null;
      if (staged != null) {
        try {
          await staged.delete();
        } on FileSystemException {
          // Unreferenced .tmp files are cleared at next startup.
        }
      }
      if (identical(_recoveringRelaySpools[id], recovery)) {
        _recoveringRelaySpools.remove(id);
        if (!_disposed && identical(owner, _contactApprovalOwner)) {
          notifyListeners();
        }
      }
    }
  }
}

part of 'messenger_controller.dart';

/// The vault still owns the pending transfer even if the private spool went
/// missing. A recipient can finish from the relay while this sender is idle.
extension _RelaySpoolRecovery on MessengerController {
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
    final file = File(p.join(root.path, 'cache', key));
    try {
      final expected = p.join(await root.resolveSymbolicLinks(), 'cache', key);
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          !p.equals(await file.resolveSymbolicLinks(), expected)) {
        return null;
      }
      final stat = await file.stat();
      if (stat.size != descriptor.sizeBytes) return null;
      final digest = await hashAttachmentFile(file.path);
      if (digest.sizeBytes != descriptor.sizeBytes ||
          digest.sha256Base64 != descriptor.fileHashBase64 ||
          !p.equals(await file.resolveSymbolicLinks(), expected) ||
          (await file.stat()).modified != stat.modified ||
          !identical(_transferSessionById(id), session) ||
          !identical(_messageById(peer, session.messageId), message) ||
          !identical(_contactByDeviceId(peer), contact)) {
        return null;
      }
      return file.path;
    } on FileSystemException {
      return null;
    }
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

  /// Rebuild the deletion list only on settlement. A past upload does not
  /// count as a current relay handoff or suppress a renewed offer.
  LeftBlobs? _savedRelayUploads(String id) {
    final session = _transferSessionById(id);
    final offer = session?.relayBlobOffer;
    if (session == null ||
        session.direction != TransferDirection.outbound ||
        session.sourceKind != TransferSourceKind.privateSpool ||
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
    if (announcement == null) return null;
    final pins = offer['pins'] as Map;
    final left = LeftBlobs(peerDeviceId: peer, relays: {});
    for (final relay in _blobUploadRelays().entries) {
      final route = relay.key.routeKey;
      if (announcement.relays.contains(route) && pins[route] == relay.value) {
        left.relays[route] = (endpoint: relay.key, key: relay.value);
        left.uploads[route] = announcement.blobHashes.toSet();
      }
    }
    return left.uploads.isEmpty ? null : left;
  }

  Future<void> _recoverRelaySpool(TransferSession session) async {
    final id = session.id;
    final owner = _contactApprovalOwner;
    if (owner == null || _recoveringRelaySpools.containsKey(id)) return;
    final peer = session.peerDeviceIds.single;
    final offer = session.relayBlobOffer!;
    final descriptor = session.attachment;
    final pins = offer['pins'];
    final key = offer['peerSigningKey'];
    bool current() =>
        !_disposed &&
        identical(_contactApprovalOwner, owner) &&
        identical(_transferSessionById(id), session) &&
        !_outboundAttachments.containsKey(id);
    ContactRecord check() {
      final contact = _contactByDeviceId(peer);
      if (!current() ||
          !conestActive ||
          session.pausedByMe ||
          session.pausedByPeer ||
          contact == null ||
          key is! String ||
          key.isEmpty ||
          contact.signingPublicKeyBase64 != key ||
          !_blobUploadAllowed ||
          !_mayLeaveBlobs(contact, descriptor.sizeBytes)) {
        throw StateError('Relay recovery no longer permitted.');
      }
      return contact;
    }

    _recoveringRelaySpools[id] = descriptor.sizeBytes;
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
        _recoveringRelaySpools.values.fold<int>(0, (n, b) => n + b),
      )) {
        throw StateError('Storage reserve unavailable.');
      }
      await guardPath();
      final temporary = File(p.join(canonical, '${_randomId("recover")}.tmp'));
      await temporary.create(exclusive: true);
      staged = temporary;
      await restrictFileToOwner(temporary);
      await guardPath();
      bool authorized(PeerEndpoint relay) {
        final pin = pins[relay.routeKey];
        return pin is String &&
            pin.isNotEmpty &&
            _pinnedIdentityKeyForRoute(relay) == pin &&
            _snapshot.relayTokens[pin] != null &&
            (identity?.configuredRelays.any(
                  (r) => r.routeKey == relay.routeKey,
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
        final sources = _blobUploadRelays().keys
            .where(
              (r) => announcement.relays.contains(r.routeKey) && authorized(r),
            )
            .toList();
        for (var index = 0; index < descriptor.effectiveChunkCount; index++) {
          final size = min(
            descriptor.chunkSize,
            descriptor.sizeBytes - index * descriptor.chunkSize,
          );
          Uint8List? plain;
          for (final relay in sources.toList()) {
            check();
            if (!authorized(relay)) continue;
            try {
              final bytes = await _relayClient.getBlob(
                host: relay.host,
                port: relay.port,
                protocol: relay.protocol,
                hash: announcement.blobHashes[index],
                size: size + 16,
                secret: announcement.readSecret,
                expectedIdentityPublicKeyBase64: pins[relay.routeKey] as String,
              );
              check();
              if (!authorized(relay) || bytes.length != size + 16) {
                throw const FormatException('Invalid relay block.');
              }
              final block = await _attachmentBlockWorker.decryptRelay(
                expectedBlobHash: announcement.blobHashes[index],
                key: fileKey,
                nonce: Uint8List.fromList(
                  _attachmentBlockNonce(descriptor, index),
                ),
                aad: Uint8List.fromList(
                  _attachmentChunkAssociatedData(descriptor, index, size),
                ),
                ciphertext: bytes,
                expectedHash: announcement.plainHashes[index],
              );
              if (block.length != size || !authorized(relay)) {
                throw const FormatException('Invalid block.');
              }
              used.add(relay);
              plain = block;
              break;
            } on AttachmentBlockBusy {
              rethrow;
            } catch (_) {
              sources.remove(relay);
            }
          }
          if (plain == null) throw StateError('Relay block unavailable.');
          check();
          await output.writeFrom(plain);
        }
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
      check();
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
        peerDeviceId: peer,
        sourcePath: target.path,
        sourceKind: TransferSourceKind.privateSpool,
        descriptor: descriptor,
        requiresLan: false,
      );
      _outboundAttachments[id] = state;
      _locallyAvailableAttachments.add(id);
      _upsertTransferSession(
        session.copyWith(
          state: TransferState.pending,
          clearLastError: true,
          updatedAt: _now().toUtc(),
        ),
      );
      _updateMessageState(peer, session.messageId, DeliveryState.pending);
      await _saveSnapshotSilently(notify: false);
      final contact = _contactByDeviceId(peer);
      if (!_disposed &&
          identical(_contactApprovalOwner, owner) &&
          identical(_outboundAttachments[id], state) &&
          contact != null &&
          contact.canSendOutbound &&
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
      if (staged != null) {
        try {
          await staged.delete();
        } on FileSystemException {
          // Unreferenced .tmp files are cleared at next startup.
        }
      }
      _recoveringRelaySpools.remove(id);
      if (!_disposed) notifyListeners();
    }
  }
}

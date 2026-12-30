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

/// At most one private recovery per controller may keep a small encrypted
/// prefix. This is a read cache, never a delivery, source or progress record.
final class _RelayRecoveryPrefix {
  _RelayRecoveryPrefix(
    this.session,
    this.owner,
    this.network,
    this.startMs,
    this.endMs,
    this.limit,
  );

  TransferSession session;
  final Object owner;
  final Object network;
  final int startMs;
  final int endMs;
  final int limit;
  final blocks = <int, ({PeerEndpoint source, String pin, Uint8List sealed})>{};
  late final Timer timer;

  bool live(int nowMs) => nowMs >= startMs && nowMs < endMs;
}

/// The vault still owns the pending transfer even if the private spool went
/// missing. A recipient can finish from the relay while this sender is idle.
extension _RelaySpoolRecovery on MessengerController {
  static final _retry = Expando<_RelayRecoveryPrefix>();

  PeerEndpoint? _sameSpoolRelay(
    Iterable<PeerEndpoint>? candidates,
    PeerEndpoint source,
  ) {
    if (candidates == null) return null;
    for (final relay in candidates) {
      if (identical(relay, source) ||
          (relay.routeKey == source.routeKey && relay.path == source.path)) {
        return relay;
      }
    }
    return null;
  }

  void _forgetRelayPrefix(_RelayRecoveryPrefix? prefix) {
    if (prefix == null || !identical(_retry[this], prefix)) return;
    _retry[this] = null;
    prefix.timer.cancel();
    prefix.blocks.clear();
  }

  _RelayRecoveryPrefix? _takeRelayPrefix(
    TransferSession session,
    BlobAnnouncement announcement,
    List<PeerEndpoint> sources,
    Object owner,
    Object network,
  ) {
    final now = _now().millisecondsSinceEpoch;
    final prior = _retry[this];
    if (prior != null) {
      if (identical(prior.session, session) &&
          identical(prior.owner, owner) &&
          identical(prior.network, network) &&
          prior.live(now) &&
          prior.blocks.values.every(
            (b) => _sameSpoolRelay(sources, b.source) != null,
          )) {
        return prior;
      }
      if (prior.session.id != session.id &&
          _recoveringRelaySpools.containsKey(prior.session.id)) {
        return null;
      }
      _forgetRelayPrefix(prior);
    }
    final file = session.attachment;
    if (sources.isEmpty ||
        file.effectiveChunkCount < 2 ||
        session.recipientBinding == null) {
      return null;
    }
    var remaining = 60000;
    for (final relay in sources) {
      final expiry = announcement.relayExpiryMs[relay.routeKey];
      if (expiry == null || expiry <= now) return null;
      remaining = min(remaining, expiry - now);
    }
    final plan = ProviderCoordinator.plan(
      sealedBytes: file.chunkSize + 16,
      remainingMs: remaining,
      slots: min(8, file.effectiveChunkCount - 1),
    );
    if (plan == null) return null;
    final prefix = _RelayRecoveryPrefix(
      session,
      owner,
      network,
      now,
      now + plan.timeoutMs,
      plan.pieces,
    );
    _retry[this] = prefix;
    prefix.timer = Timer(
      Duration(milliseconds: plan.timeoutMs),
      () => _forgetRelayPrefix(prefix),
    );
    return prefix;
  }

  ContactRecord? _recoveryContact(TransferSession session) {
    if (!_blobUploadAllowed || session.pausedByMe || session.pausedByPeer) {
      return null;
    }
    final contact = _relayContact(session.peerDeviceIds.single);
    final key = session.relayBlobOffer?['peerSigningKey'];
    if (contact == null ||
        !_transferRecipientMatches(session, contact) ||
        key is! String ||
        key.isEmpty ||
        contact.signingPublicKeyBase64 != key ||
        !_relayPolicyAllows(contact, session.attachment.sizeBytes)) {
      return null;
    }
    return contact;
  }

  void _reviewRelayPrefix(String? peerId) {
    final prefix = _retry[this];
    if (prefix == null) return;
    final session = prefix.session;
    if (peerId != null && session.peerDeviceIds.single != peerId) return;
    // A routine refresh of the same relay registration keeps the cache.
    // A removed source, changed pin or permission revocation retires it in
    // this turn, even when the previous settings are restored immediately.
    final pins = session.relayBlobOffer?['pins'];
    if (!prefix.live(_now().millisecondsSinceEpoch) ||
        !identical(prefix.owner, _contactApprovalOwner) ||
        !identical(prefix.network, _blockNetwork) ||
        !identical(_transferSessionById(session.id), session) ||
        _recoveryContact(session) == null ||
        pins is! Map ||
        !prefix.blocks.values.every(
          (b) =>
              pins[b.source.routeKey] == b.pin &&
              _registeredSpoolPin(b.source) == b.pin &&
              _sameSpoolRelay(identity?.configuredRelays, b.source) != null,
        )) {
      _forgetRelayPrefix(prefix);
    }
  }

  void _stopRelayRecovery(String id, {String? fromDeviceId}) {
    final prefix = _retry[this];
    if (prefix != null &&
        prefix.session.id == id &&
        (fromDeviceId == null ||
            prefix.session.peerDeviceIds.single == fromDeviceId)) {
      _forgetRelayPrefix(prefix);
    }
    final recovery = _recoveringRelaySpools[id];
    if (recovery != null &&
        (fromDeviceId == null || recovery.peer == fromDeviceId)) {
      recovery.stop();
    }
  }

  void _stopRelayRecoveries() {
    _forgetRelayPrefix(_retry[this]);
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
      final contact = _recoveryContact(session);
      if (!current() || !identical(network, _blockNetwork) || contact == null) {
        throw StateError('Relay recovery no longer permitted.');
      }
      return contact;
    }

    _recoveringRelaySpools[id] = recovery;
    notifyListeners();
    File? staged;
    _RelayRecoveryPrefix? activePrefix;
    var interrupted = false;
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
            _sameSpoolRelay(identity?.configuredRelays, relay) != null;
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
        check();
        final prefix = _takeRelayPrefix(
          session,
          announcement,
          sources,
          owner,
          network,
        );
        activePrefix = prefix;
        bool ownsPrefix() =>
            prefix != null &&
            identical(_retry[this], prefix) &&
            prefix.live(_now().millisecondsSinceEpoch);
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
        final fresh = <PeerEndpoint>{};
        Future<Uint8List> authenticate(
          int index,
          int size,
          PeerEndpoint relay,
          Uint8List bytes,
        ) async {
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
          used.add(relay);
          return block;
        }

        Future<Uint8List> read(int index) async {
          final size = min(
            descriptor.chunkSize,
            descriptor.sizeBytes - index * descriptor.chunkSize,
          );
          final cached = ownsPrefix() ? prefix!.blocks[index] : null;
          if (cached != null) {
            // Reauthenticate the sealed block against this exact saved offer.
            // Reading memory cannot warm a route or prove a fresh GET.
            final source = _sameSpoolRelay(sources, cached.source);
            if (source == null || pins[source.routeKey] != cached.pin) {
              throw StateError('Relay retry withdrawn.');
            }
            final plain = await authenticate(
              index,
              size,
              source,
              cached.sealed,
            );
            if (!ownsPrefix()) throw StateError('Relay retry expired.');
            return plain;
          }
          var unavailable = false;
          for (final relay in ordering.order(sources)) {
            check();
            if (!sources.contains(relay) || !authorized(relay)) continue;
            final timeout = announcement.readTimeoutMs(
              relay.routeKey,
              size + 16,
              _now().millisecondsSinceEpoch,
            );
            if (timeout == null) continue;
            final pin = pins[relay.routeKey] as String;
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
                  expectedIdentityPublicKeyBase64: pin,
                ),
              );
              received = true;
              final keep =
                  prefix != null &&
                  index < prefix.limit &&
                  bytes.length == size + 16 &&
                  ownsPrefix();
              final sealed = keep ? Uint8List.fromList(bytes) : bytes;
              final block = await authenticate(index, size, relay, sealed);
              if (keep && ownsPrefix()) {
                prefix.blocks[index] = (source: relay, pin: pin, sealed: sealed);
              }
              ordering.succeeded(lease);
              fresh.add(relay);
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
                _forgetRelayPrefix(prefix);
                if (sources.remove(relay)) recovery.withdraw(relay);
              } else if ((error is StateError ||
                      error is SocketException ||
                      error is TimeoutException ||
                      error is HttpException) &&
                  sources.contains(relay) &&
                  authorized(relay)) {
                unavailable = true;
              }
            }
          }
          if (unavailable) interrupted = true;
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
              proven |= fresh.contains(relay);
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
        final prefix = activePrefix;
        if (interrupted && prefix != null && identical(_retry[this], prefix)) {
          // A failed two-read batch was never staged. Keep only the contiguous
          // full blocks already written, bound to the exact failed session.
          final written = recovery.verifiedBytes ~/ descriptor.chunkSize;
          prefix.blocks.removeWhere((index, _) => index >= written);
          final failed = _missingRelayTransfer(id, peer);
          if (failed != null &&
              identical(failed.attachment, descriptor) &&
              identical(failed.relayBlobOffer, offer) &&
              prefix.blocks.isNotEmpty &&
              prefix.live(_now().millisecondsSinceEpoch)) {
            prefix.session = failed;
            activePrefix = null;
          }
        }
      }
    } finally {
      _forgetRelayPrefix(activePrefix);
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

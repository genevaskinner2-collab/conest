part of '../../messenger_controller.dart';

final class _MatrixCacheSelection {
  _MatrixCacheSelection(this.state, this.allowed);
  final _InboundAttachmentState state;
  final bool Function() allowed;
  bool canceled = false;
  VerifiedCacheFile? file;
  bool get current {
    if (canceled) return false;
    try {
      if (allowed()) return true;
    } catch (_) {}
    cancel();
    return false;
  }

  void cancel() {
    canceled = true;
    final selected = file;
    if (selected != null) unawaited(selected.close());
  }
}

final class _MatrixCacheOffer extends _RetainedOffer {
  _MatrixCacheOffer({
    required super.profile,
    required super.sender,
    required super.message,
    required this.selection,
    required this.media,
    required this.recipient,
    required this.file,
  }) : super(kind: TransportKind.matrix, block: BlockSource.retained('matrix'));
  final _MatrixCacheSelection selection;
  final MatrixRoomMedia media;
  final String recipient;
  final VerifiedCacheFile file;
  final readers = <int, Object>{};
  @override
  int get count => file.count;
  @override
  bool get resumable => true;
  @override
  bool get hasReaders => readers.isNotEmpty;
  @override
  bool permitted(String recipient, int nowMs) =>
      this.recipient == recipient && selection.current && file.current;
  @override
  bool ownedBy(Object account, int index) =>
      identical(media.client, account) && media.current && selection.current;
  @override
  void cancel() {
    readers.clear();
    selection.cancel();
  }
}

/// Only a receipt produced by the selected verified-file reader may supply
/// local plaintext. It belongs to this transfer and this exact source lease.
final class _VerifiedCacheBlock {
  _VerifiedCacheBlock(this.state, this.offer, this.chunk, this.authorized);
  final _InboundAttachmentState state;
  final _MatrixCacheOffer offer;
  final VerifiedCacheChunk chunk;
  final bool Function() authorized;
  bool matches(
    _InboundAttachmentState state,
    int index,
    Uint8List bytes,
    Uint8List hash,
  ) =>
      identical(this.state, state) &&
      identical(state.retainedProvider, offer) &&
      chunk.belongsTo(offer.file) &&
      chunk.index == index &&
      chunk.fileSize == state.descriptor.sizeBytes &&
      chunk.blockSize == state.descriptor.chunkSize &&
      chunk.fileHashBase64 == state.descriptor.fileHashBase64 &&
      identical(bytes, chunk.bytes) &&
      identical(hash, chunk.hash) &&
      authorized();
}

extension CachedMatrixProviderController on MessengerController {
  static final _checkingCache = Expando<Map<String, _MatrixCacheSelection>>();

  ({_InboundAttachmentState state, ContactRecord sender, ChatMessage message})?
  _matrixCacheTarget(String senderDeviceId, String messageId) {
    final me = identity;
    final message = _messageById(senderDeviceId, messageId);
    final file = message?.attachment;
    final state = file == null ? null : _inboundAttachments[file.id];
    final sender = _contactByDeviceId(senderDeviceId);
    if (!_vaultStore.enableProviderReservationTrial ||
        _disposed ||
        _contactApprovalOwner == null ||
        _historyClosing ||
        !conestActive ||
        me == null ||
        message == null ||
        file == null ||
        state == null ||
        sender == null ||
        message.outbound ||
        message.deleted ||
        message.untrusted ||
        message.state == DeliveryState.canceled ||
        message.senderDeviceId != senderDeviceId ||
        message.recipientDeviceId != me.deviceId ||
        message.groupFile != null ||
        message.groupHistoryEventId != null ||
        message.groupHistoryClaimed ||
        state.messageId != messageId ||
        state.peerDeviceId != senderDeviceId ||
        state.fromOwnDevice ||
        state.automaticAdmission ||
        state.paused ||
        state.finalizing ||
        state.isComplete ||
        state.recoverCheckpoint ||
        state.retryFinalCheckpoint ||
        state.debugTest != null ||
        state.blobs != null ||
        file.protocolVersion != 2 ||
        file.chunkSize != MessengerController._attachmentChunkSize ||
        file.chunkHashes.isNotEmpty ||
        file.sizeBytes < 1 ||
        file.sizeBytes > VerifiedCacheFile.maxSize ||
        file.chunkCount !=
            (file.sizeBytes + file.chunkSize - 1) ~/ file.chunkSize ||
        file.fileHashBase64.length != 44 ||
        !_retainedContactAllowed(sender) ||
        !_retainedPolicyAllows(sender, TransportKind.matrix, file.sizeBytes)) {
      return null;
    }
    return (state: state, sender: sender, message: message);
  }

  bool canReuseCachedMatrixFile({
    required String senderDeviceId,
    required String messageId,
  }) {
    final target = _matrixCacheTarget(senderDeviceId, messageId);
    return target != null &&
        target.state.awaitingAcceptance &&
        !_acceptingIncomingAttachmentIds.contains(target.state.descriptor.id);
  }

  /// Explicitly select a cached Matrix original. The signed Conest offer
  /// supplies the expected digest; room metadata never supplies that proof.
  Future<void Function()?> offerCachedMatrixFile({
    required String senderDeviceId,
    required String messageId,
    required MatrixRoomMedia media,
    required bool Function() consent,
  }) async {
    final target = _matrixCacheTarget(senderDeviceId, messageId);
    final client = _matrixClient;
    if (target == null ||
        !canReuseCachedMatrixFile(
          senderDeviceId: senderDeviceId,
          messageId: messageId,
        ) ||
        client == null ||
        !identical(media.client, client) ||
        client.personalMatrixAccount ||
        media.item.kind != MatrixItemKind.file ||
        !media.current) {
      return null;
    }
    final state = target.state;
    final advertised = target.message.attachment!;
    if (!identical(advertised, state.descriptor) &&
        jsonEncode(advertised.toJson()) !=
            jsonEncode(state.descriptor.toJson())) {
      return null;
    }
    final id = state.descriptor.id;
    final checking = _checkingCache[this] ??= {};
    if (checking.length >= 8 || checking.containsKey(id)) return null;
    final profile = _contactApprovalGeneration;
    final previous = state.retainedProvider;
    bool permitted() {
      if (!identical(profile, _contactApprovalGeneration) ||
          !identical(client, _matrixClient) ||
          client.personalMatrixAccount ||
          !media.current ||
          !consent()) {
        return false;
      }
      final current = _matrixCacheTarget(senderDeviceId, messageId);
      return current != null &&
          identical(current.state, state) &&
          identical(current.message, target.message) &&
          current.sender.accountId == target.sender.accountId &&
          current.sender.pairingRequestId == target.sender.pairingRequestId &&
          current.sender.revivedAt == target.sender.revivedAt &&
          MessengerController._sameKeys(current.sender, target.sender);
    }

    final selection = _MatrixCacheSelection(state, permitted);
    checking[id] = selection;
    var installed = false;
    try {
      if (!selection.current) return null;
      final cached = await media.cachedOnly();
      if (cached == null || !selection.current) return null;
      final verified = await VerifiedCacheFile.open(
        file: cached,
        size: state.descriptor.sizeBytes,
        block: state.descriptor.chunkSize,
        expectedHash: base64Decode(state.descriptor.fileHashBase64),
        worker: _attachmentBlockWorker,
        allowed: () => selection.current,
      );
      selection.file = verified;
      if (verified == null ||
          !selection.current ||
          !verified.current ||
          !identical(previous, state.retainedProvider) ||
          !state.awaitingAcceptance ||
          _acceptingIncomingAttachmentIds.contains(id)) {
        return null;
      }
      final offer = _MatrixCacheOffer(
        profile: profile,
        sender: target.sender,
        message: target.message,
        selection: selection,
        media: media,
        recipient: identity!.deviceId,
        file: verified,
      );
      if (!_retainedAllowed(state, offer)) return null;
      if (previous != null) _removeRetained(state, previous);
      if (state.retainedProvider != null || !_retainedAllowed(state, offer)) {
        return null;
      }
      state.retainedProvider = offer;
      installed = true;
      return () {
        if (identical(_inboundAttachments[id], state) &&
            identical(state.retainedProvider, offer)) {
          _removeRetained(state, offer);
          _resumePeerAfterRetained(state);
        }
      };
    } on Exception {
      return null;
    } on StateError {
      return null;
    } finally {
      if (identical(checking[id], selection)) checking.remove(id);
      if (!installed) selection.cancel();
    }
  }

  void _cancelMatrixCacheSelections([_InboundAttachmentState? state]) {
    final selections = _checkingCache[this];
    if (selections == null) return;
    for (final selected in selections.values.toList(growable: false)) {
      if (state == null || identical(selected.state, state)) selected.cancel();
    }
  }

  void _reviewMatrixCacheSelections({TransportKind? detached}) {
    final selections = _checkingCache[this];
    if (selections == null) return;
    for (final selected in selections.values.toList(growable: false)) {
      if (detached == TransportKind.matrix || !selected.current) {
        selected.cancel();
      }
    }
  }

  Future<void> _fetchMatrixCacheBlock(
    _InboundAttachmentState state,
    _MatrixCacheOffer offer,
    BlockSource source,
    int index,
    ProviderLease lease,
  ) async {
    final reading = Object();
    offer.readers[index] = reading;
    final id = state.descriptor.id;
    bool attached() =>
        lease.current &&
        identical(offer.readers[index], reading) &&
        identical(state.retainedProvider, offer) &&
        identical(_inboundAttachments[id], state) &&
        state.requestedInFlight.contains(index) &&
        !state.received.contains(index);
    bool authorized() =>
        attached() &&
        state.accepted &&
        !state.awaitingAcceptance &&
        state.partialPath != null &&
        _retainedAllowed(state, offer, index: index) &&
        attached();
    try {
      if (!authorized()) return;
      final chunk = await lease.wait(offer.file.read(index));
      if (chunk == null || !authorized()) return;
      final proof = _VerifiedCacheBlock(state, offer, chunk, authorized);
      await _handleAttachmentChunkBytes(
        offer.sender,
        attachmentId: id,
        index: index,
        packedBytes: chunk.bytes,
        expectedHash: chunk.hash,
        via: source,
        providerCurrent: authorized,
        cacheBlock: proof,
      );
    } on AttachmentBlockBusy {
      // The regular retry timer retains the bounded worker queue's pacing.
    } catch (error) {
      if (attached()) {
        appendDebugLog('Cached file read failed: ${error.runtimeType}');
      }
    } finally {
      if (identical(state.retainedProvider, offer) &&
          identical(offer.readers[index], reading)) {
        offer.readers.remove(index);
        // Removing the reader retires its local proof; inspect the request
        // independently before returning the slot to the regular peer path.
        final missing =
            lease.current &&
            state.requestedInFlight.contains(index) &&
            !state.received.contains(index);
        if (missing) {
          state.sources.failed(index, source);
          if (!state.sources.hasRequest(index)) {
            state.requestedInFlight.remove(index);
          }
          _removeRetained(state, offer);
          _resumePeerAfterRetained(state);
        } else if (state.isComplete || state.sources.wasDropped(source)) {
          _removeRetained(state, offer);
        }
      }
    }
  }
}

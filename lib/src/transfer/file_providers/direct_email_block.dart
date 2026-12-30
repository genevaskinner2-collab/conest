part of '../../messenger_controller.dart';

/// The local transfer owner supplies these records from the authenticated
/// direct offer and the currently admitted inbound partial. The message and
/// transfer must share one attachment instance. JSON restore can recreate
/// separate objects. The owner must reauthenticate and rebind before use.
typedef DirectProviderTransfer = ({
  ContactRecord sender,
  ChatMessage message,
  TransferSession transfer,
});

// Keep the initial mailbox-only API source compatible.
typedef DirectEmailTransfer = DirectProviderTransfer;
typedef DirectEmailBlockRead = DirectProviderBlockRead;

/// Dormant, one-shot read. No new source, route credit or partial-file write.
/// The offer lacks per-block plaintext hashes. Only a single ordinary v2
/// block can be verified against the authenticated whole-file hash.
final class DirectProviderBlockRead {
  DirectProviderBlockRead({
    required ProviderDescriptor descriptor,
    required ObjectImap imap,
    required ProviderAccess access,
    required DirectProviderTransfer binding,
    required DirectProviderTransfer? Function(ProviderDescriptor) current,
    required AttachmentBlockWorker worker,
    required int Function() nowMs,
  }) : this.retained(
         descriptor: descriptor,
         source: RetainedProviderSource.email(imap),
         access: access,
         binding: binding,
         current: current,
         worker: worker,
         nowMs: nowMs,
       );

  /// [current] must independently match the signed offer to the original
  /// sender and active transfer, and withdraw it on pause, revocation,
  /// completion or account change. [access] checks live recipient policy.
  DirectProviderBlockRead.retained({
    required ProviderDescriptor descriptor,
    required RetainedProviderSource source,
    required ProviderAccess access,
    required DirectProviderTransfer binding,
    required DirectProviderTransfer? Function(ProviderDescriptor) current,
    required AttachmentBlockWorker worker,
    required int Function() nowMs,
  }) : _file = binding.transfer.attachment,
       _worker = worker,
       _nowMs = nowMs,
       _session = ProviderSession.retained(
         descriptor: descriptor,
         source: source,
         access: _DirectProviderAccess(access, binding, current),
         nowMs: nowMs,
       );

  final AttachmentDescriptor _file;
  final AttachmentBlockWorker _worker;
  final int Function() _nowMs;
  final ProviderSession _session;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (_stop.isCompleted) return;
    _stop.complete();
    _session.cancel();
  }

  // This private receipt covers the sealed object only. Consulting it
  // rechecks the transfer owner, signed offer, selected source and consent.
  bool get _current =>
      !_stop.isCompleted && _session.receipt != null && !_stop.isCompleted;

  Future<Uint8List?> fetch() async {
    if (_started || _stop.isCompleted) return null;
    _started = true;
    final descriptor = _session.descriptor;
    final window = ProviderCoordinator.plan(
      sealedBytes: descriptor.length,
      remainingMs: descriptor.expiresAtMs - _nowMs(),
    );
    if (window == null ||
        _stop.isCompleted ||
        _file.encryptionKeyBase64.length != 44 ||
        _file.fileHashBase64.length != 44 ||
        _file.noncePrefixBase64.length != 24) {
      return null;
    }
    final Uint8List key;
    final Uint8List hash;
    final AttachmentBlockHeader header;
    try {
      key = base64Decode(_file.encryptionKeyBase64);
      hash = base64Decode(_file.fileHashBase64);
      header = AttachmentBlockHeader(_file);
      if (key.length != 32 || hash.length != 32) return null;
    } on FormatException {
      return null;
    }

    // Bound the entire read, including the final worker turn.
    final timer = Timer(Duration(milliseconds: window.timeoutMs), cancel);
    try {
      final sealed = await _session.fetch();
      if (sealed == null || !_current) return null;
      final Uint8List? bytes;
      try {
        bytes = await Future.any<Uint8List?>([
          _worker.decrypt(
            key: key,
            nonce: header.nonce(0),
            aad: header.associatedData(0, _file.sizeBytes),
            ciphertext: sealed,
            expectedHash: hash,
          ),
          _stop.future.then<Uint8List?>((_) => null),
        ]);
      } on StateError {
        // Authentication failed or the worker was retired.
        return null;
      }
      return bytes != null && bytes.length == _file.sizeBytes && _current
          ? bytes
          : null;
    } finally {
      timer.cancel();
    }
  }
}

/// Adds local transfer constraints to the independent signed-offer policy.
/// Neither a matching file key nor a relay's announcement grants access.
final class _DirectProviderAccess implements ProviderAccess {
  _DirectProviderAccess(
    this._access,
    this._binding,
    this._current, {
    this.renewing = false,
    this.position,
  });

  final bool renewing;
  final int? position;
  final ProviderAccess _access;
  final DirectProviderTransfer _binding;
  final DirectProviderTransfer? Function(ProviderDescriptor) _current;

  @override
  String get recipientId => _access.recipientId;

  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;

  @override
  bool allowsRetention(ProviderDescriptor descriptor) =>
      _access.allowsRetention(descriptor);

  @override
  bool authenticates(ProviderDescriptor descriptor) {
    if (descriptor.groupId != null || !_access.authenticates(descriptor)) {
      return false;
    }
    final live = _current(descriptor);
    final (:sender, :message, transfer: original) = _binding;
    if (live == null ||
        !identical(live.sender, sender) ||
        !identical(live.message, message) ||
        (!identical(live.transfer, original) &&
            (position == null ||
                !identical(live.transfer.attachment, original.attachment) ||
                live.transfer.relativePath != original.relativePath)) ||
        sender.isHiddenDevice ||
        !sender.canSendOutbound ||
        sender.accountKeysDiffer ||
        sender.unverifiedPublicKeyBase64 != null ||
        sender.accountId.isEmpty ||
        sender.deviceId.isEmpty ||
        sender.publicKeyBase64.isEmpty ||
        sender.signingPublicKeyBase64?.isNotEmpty != true ||
        sender.accountRevokedDeviceIds.length > maxRevokedDevices ||
        sender.accountRevokedDeviceIds.contains(sender.deviceId)) {
      return false;
    }

    final transfer = live.transfer;
    final file = transfer.attachment;
    final index = position;
    return message.id.isNotEmpty &&
        message.id == transfer.messageId &&
        !message.deleted &&
        !message.untrusted &&
        !message.outbound &&
        message.state == DeliveryState.pending &&
        message.senderDeviceId == sender.deviceId &&
        message.recipientDeviceId == descriptor.recipientId &&
        message.recipientDeviceId != sender.deviceId &&
        message.groupFile == null &&
        message.groupHistoryEventId == null &&
        !message.groupHistoryClaimed &&
        identical(message.attachment, file) &&
        transfer.id == file.id &&
        transfer.id == descriptor.transferId &&
        transfer.peerDeviceIds.length == 1 &&
        transfer.peerDeviceIds.single == sender.deviceId &&
        transfer.direction == TransferDirection.inbound &&
        (transfer.state == TransferState.transferring ||
            (renewing &&
                (transfer.state == TransferState.pending ||
                    transfer.state == TransferState.reconnecting))) &&
        transfer.sourceKind == TransferSourceKind.partialFile &&
        transfer.relativePath.isNotEmpty &&
        transfer.sourcePath == null &&
        transfer.chatDeviceId == null &&
        transfer.relayBlobOffer == null &&
        !transfer.automaticAdmission &&
        !transfer.requiresLan &&
        !transfer.lanOnly &&
        !transfer.pausedByMe &&
        !transfer.pausedByPeer &&
        !transfer.storageReserveBlocked &&
        file.protocolVersion == 2 &&
        file.chunkSize == MessengerController._attachmentChunkSize &&
        file.chunkHashes.isEmpty &&
        (index == null
            ? file.chunkCount == 1 &&
                  transfer.completedChunks.isEmpty &&
                  transfer.bytesTransferred == 0
            : (descriptor.providerId == 'matrix' ||
                      descriptor.providerId == 'xmpp') &&
                  !transfer.completedChunks.contains(index) &&
                  transfer.bytesTransferred >= 0 &&
                  transfer.bytesTransferred < file.sizeBytes) &&
        descriptor.length ==
            AttachmentPolicy.retainedPieceBytes(
              file.sizeBytes,
              file.chunkSize,
              file.chunkCount,
              index ?? 0,
            );
  }
}

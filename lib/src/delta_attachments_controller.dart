part of 'messenger_controller.dart';

/// Delta files share Conest's descriptor, cache, privacy settings and voice
/// service. No file bytes are persisted inside the chat vault.
extension DeltaAttachmentsController on MessengerController {
  bool deltaAttachmentAvailableLocally(AttachmentDescriptor descriptor) {
    final stored = _deltaAttachmentDescriptorFor(descriptor.id);
    return stored != null &&
        (identical(stored, descriptor) ||
            jsonEncode(stored.toJson()) == jsonEncode(descriptor.toJson())) &&
        attachmentAvailableLocally(descriptor.id);
  }

  // The cache janitor keeps files from inactive mailboxes too. A chat lookup
  // is deliberately limited to the currently selected mailbox above.
  Iterable<AttachmentDescriptor> get _retainedDeltaAttachments sync* {
    final active = _snapshot.networkChats['deltaChat'];
    final cached = _deltaChatsCache;
    if (cached != null && identical(cached.$1, active)) {
      yield* _filesInDelta(cached.$2);
    } else {
      yield* _storedDeltaFiles(active);
    }
    final profiles = _snapshot.carrierAccounts['deltaChatProfiles'];
    if (profiles == null) return;
    for (final profile in profiles.values) {
      if (profile is Map<String, dynamic>) {
        yield* _storedDeltaFiles(profile['chats']);
      }
    }
  }

  // Match DeltaChats.fromJson's last chat per key, without decoding peer
  // keys, avatars or unrelated messages just to retain a cache file.
  Iterable<AttachmentDescriptor> _storedDeltaFiles(Object? image) sync* {
    if (image is! Map<String, dynamic>) return;
    final chats = {
      for (final row in image['chats'] as List? ?? const [])
        if (row is Map<String, dynamic> && row['key'] is String)
          row['key'] as String: row,
    };
    for (final chat in chats.values) {
      for (final message in chat['messages'] as List? ?? const []) {
        if (message is! Map<String, dynamic> ||
            (message['attachments'] as List? ?? const []).isEmpty) {
          continue;
        }
        final row = DeltaChatMessage.fromJson(message);
        if (row != null) yield* row.attachments;
      }
    }
  }

  Iterable<AttachmentDescriptor> _filesInDelta(DeltaChats source) sync* {
    for (final chat in source.chats.values) {
      for (final message in chat.messages) {
        yield* message.attachments;
      }
    }
  }

  // DeltaChats is replaced on each edit. Keep only positions for at most
  // one full chat's worth of files, never a descriptor from an old mailbox.
  static final _deltaFilePositions = Expando<Map<String, (String, int, int)>>();

  Map<String, (String, int, int)> _indexDeltaFiles(DeltaChats source) {
    const limit = DeltaChats.maxMessagesPerChat * DeltaLimits.attachments;
    final positions = <String, (String, int, int)>{};
    for (final entry in source.chats.entries) {
      final messages = entry.value.messages;
      for (var i = 0; i < messages.length; i++) {
        final files = messages[i].attachments;
        for (var j = 0; j < files.length; j++) {
          positions[files[j].id] ??= (entry.key, i, j);
          if (positions.length == limit) return positions;
        }
      }
    }
    return positions;
  }

  AttachmentDescriptor? _deltaAttachmentDescriptorFor(String id) {
    final source = deltaChats;
    if (source.chats.isEmpty) return null;
    final positions = _deltaFilePositions[source] ??= _indexDeltaFiles(source);
    final position = positions[id];
    if (position != null) {
      final messages = source.chats[position.$1]?.messages;
      if (messages != null && position.$2 < messages.length) {
        final files = messages[position.$2].attachments;
        if (position.$3 < files.length) {
          final file = files[position.$3];
          if (file.id == id) return file;
        }
      }
    }
    return _filesInDelta(source).where((file) => file.id == id).firstOrNull;
  }

  Future<AttachmentDescriptor> _saveDeltaAttachment(
    Object owner,
    DeltaFile file,
    String chatKey,
    String messageId,
    int index,
  ) async {
    void current() {
      if (!_deltaCurrent(owner)) throw StateError('The mailbox changed.');
    }

    current();
    if (file.bytes.length > DeltaLimits.fileBytes) {
      throw StateError('File is too large.');
    }
    final id = 'delta:${attachmentStorageKey('$chatKey/$messageId/$index')}';
    final hash = base64Encode(dart_crypto.sha256.convert(file.bytes).bytes);
    final root = await _attachmentRoot();
    current();
    final directory = Directory(p.join(root.path, 'cache'));
    await directory.create(recursive: true);
    final cache = File(
      p.join(directory.path, attachmentStorageKey('sha256:$hash')),
    );
    if (!await cache.exists()) {
      final capacity = await _storageCapacityProvider(root.path);
      current();
      if (!_canAllocateStorage(capacity, file.bytes.length)) {
        throw StateError('Not enough free storage.');
      }
      final temporary = File(
        p.join(directory.path, '${_randomId('delta')}.tmp'),
      );
      try {
        await temporary.create();
        await restrictFileToOwner(temporary);
        await temporary.writeAsBytes(file.bytes, flush: true);
        current();
        await temporary.rename(cache.path);
      } finally {
        await MessengerController._deleteQuietly(temporary);
      }
    }
    current();
    _locallyAvailableAttachments.add(id);
    return AttachmentDescriptor(
      id: id,
      fileName: sanitizeAttachmentFileName(file.name),
      mimeType: file.voice && deltaMimeType(file.bytes) == 'video/mp4'
          ? 'audio/mp4'
          : deltaMimeType(file.bytes),
      sizeBytes: file.bytes.length,
      chunkSize: MessengerController._lanAttachmentChunkSize,
      chunkHashes: const [],
      encryptionKeyBase64: '',
      fileHashBase64: hash,
      createdAt: _now().toUtc(),
      voiceMetadata: file.voice
          ? VoiceMessageMetadata(durationMs: file.durationMs)
          : null,
    );
  }

  /// Stages one file privately before sanitizing and encrypting it. The local
  /// descriptor keeps the real name; only the mail uses a randomized name.
  Future<void> sendDeltaAttachment(
    String chatKey,
    StagedAttachment source, {
    String caption = '',
    bool keepMetadata = false,
    VoiceMessageMetadata? voiceMetadata,
  }) async {
    if (source.sizeBytes > DeltaLimits.fileBytes) {
      throw ArgumentError('Delta Chat files must be at most 21 MiB.');
    }
    final owner = deltaChatOwner;
    if (owner == null) throw StateError('Turn on Delta Chat first.');
    await _deltaRequired((protocol, chats) async {
      final chat = chats.chats[chatKey];
      if (chat == null || chat.left) {
        throw StateError('Not a chat you can write in.');
      }
      final attachmentId = _randomId('delta');
      final prepared = await _prepareOutboundAttachmentSource(
        current: () => identical(owner, deltaChatOwner),
        attachmentId: attachmentId,
        source: source,
        cleanMetadata: false,
        allowOriginalFallback: false,
      );
      String? cleaned;
      try {
        if (!keepMetadata) {
          cleaned = await _withoutFileMetadata(prepared.path, source.fileName);
        }
        final path = cleaned ?? prepared.path;
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in File(path).openRead()) {
          if (bytes.length + chunk.length > DeltaLimits.fileBytes) {
            throw ArgumentError('Delta Chat files must be at most 21 MiB.');
          }
          bytes.add(chunk);
        }
        final content = bytes.takeBytes();
        if (content.isEmpty) throw ArgumentError('Cannot send an empty file.');
        final mime = deltaMimeType(content);
        if (voiceMetadata != null &&
            (mime != 'audio/ogg' ||
                voiceMetadata.durationMs < 1000 ||
                voiceMetadata.durationMs > 10 * 60 * 1000)) {
          throw ArgumentError(
            'Voice recordings must use Ogg and last 1 second to 10 minutes.',
          );
        }
        final local = await _saveDeltaAttachment(
          owner,
          DeltaFile(
            name: source.fileName,
            bytes: content,
            mimeType: mime,
            voice: voiceMetadata != null,
            durationMs: voiceMetadata?.durationMs ?? 0,
          ),
          chatKey,
          attachmentId,
          0,
        );
        return protocol.sendFiles(
          chats,
          chatKey,
          caption,
          [
            DeltaFile(
              name: sanitizeAttachmentFileName(
                _outgoingFileName(source.fileName),
              ),
              bytes: content,
              mimeType: mime,
              voice: voiceMetadata != null,
              durationMs: voiceMetadata?.durationMs ?? 0,
            ),
          ],
          [local],
        );
      } finally {
        if (cleaned != null) {
          await MessengerController._deleteQuietly(File(cleaned));
        }
        await MessengerController._deleteQuietly(File(prepared.path));
      }
    });
  }

  Future<void> sendRecordedDeltaVoiceMessage(String chatKey) async {
    final owner = deltaChatOwner;
    final preview = voiceMessageService.preview;
    if (preview == null ||
        voiceMessageService.previewDestinationKey != 'delta:$chatKey') {
      throw StateError('No voice preview for this chat.');
    }
    await sendDeltaAttachment(
      chatKey,
      StagedAttachment(
        id: _randomId('voice'),
        fileName: 'voice-message.ogg',
        mimeType: 'audio/ogg',
        sizeBytes: preview.sizeBytes,
        filePath: preview.path,
      ),
      keepMetadata: true,
      voiceMetadata: preview.metadata,
    );
    if (owner != null && _deltaCurrent(owner) &&
        identical(voiceMessageService.preview, preview)) {
      await voiceMessageService.completePreview();
    }
  }

  Future<void> reactDeltaMessage(String key, String id, String emoji) =>
      _deltaRequired((p, c) => p.react(c, key, id, emoji));
  Future<void> editDeltaMessage(String key, String id, String text) =>
      _deltaRequired((p, c) => p.edit(c, key, id, text));
  Future<void> deleteDeltaMessage(String key, String id) =>
      _deltaRequired((p, c) => p.deleteMessage(c, key, id));

  void _recordDeltaCacheReferences() {
    final owner = deltaChatOwner;
    if (owner == null) return;
    final existing = _snapshot.attachmentCacheReferences;
    late final known = {for (final entry in existing) entry.attachmentId};
    late final now = _now().toUtc();
    List<AttachmentCacheReference>? updated;
    for (final file in _filesInDelta(deltaChats)) {
      // Saving a text message or receipt is not an access to every file.
      if (!known.add(file.id)) continue;
      // Preserve the usual live/archived precedence on ID collisions.
      final descriptor =
          messageForAttachment(file.id)?.attachment ??
          _archivedMessageForAttachment(file.id)?.attachment ??
          file;
      if (descriptor.fileHashBase64.isEmpty) continue;
      (updated ??= existing.toList()).add(
        AttachmentCacheReference(
          attachmentId: file.id,
          fileHashBase64: descriptor.fileHashBase64,
          lastAccessedAt: now,
        ),
      );
    }
    if (updated != null &&
        _deltaCurrent(owner) &&
        identical(existing, _snapshot.attachmentCacheReferences)) {
      _snapshot = _snapshot.copyWith(attachmentCacheReferences: updated);
    }
  }
}

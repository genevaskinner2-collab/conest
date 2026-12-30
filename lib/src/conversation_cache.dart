part of 'messenger_controller.dart';

bool _activeCacheTransfer(TransferSession session) =>
    session.state != TransferState.completed &&
    session.state != TransferState.canceled &&
    session.state != TransferState.failed;

bool _activeGroupCache(GroupFileSession? session) {
  if (session == null) return false;
  final download = session.download;
  final state = download.state;
  return state == GroupFileDownloadState.checking ||
      state == GroupFileDownloadState.downloading ||
      (download.verifiedBytes > 0 &&
          state != GroupFileDownloadState.complete &&
          state != GroupFileDownloadState.failed);
}

extension _ConversationCache on MessengerController {
  // Any of these can add a pin, an archive alias or an active claimant
  // while a filesystem operation is in flight.
  bool _cacheSourceCurrent(VaultSnapshot source, Object? mailbox) =>
      !_disposed &&
      identical(mailbox, _deltaLifetime) &&
      identical(source.conversations, _snapshot.conversations) &&
      identical(source.linkArchives, _snapshot.linkArchives) &&
      identical(
        source.networkChats['deltaChat'],
        _snapshot.networkChats['deltaChat'],
      ) &&
      identical(
        source.carrierAccounts['deltaChatProfiles'],
        _snapshot.carrierAccounts['deltaChatProfiles'],
      ) &&
      identical(source.groupFilePreferences, _snapshot.groupFilePreferences) &&
      identical(source.transferSessions, _snapshot.transferSessions) &&
      identical(
        source.attachmentCacheReferences,
        _snapshot.attachmentCacheReferences,
      );

  Future<void> _evictAttachment(String attachmentId) async {
    final owner = appModeOwner;
    if (owner == null) throw StateError('The profile is no longer active.');
    final before = _snapshot;
    final mailbox = _deltaLifetime;
    final descriptor = attachmentDescriptorFor(attachmentId);
    if (descriptor == null) return;
    final hash = descriptor.fileHashBase64;
    final sameContent = <String>{
      attachmentId,
      if (hash.isNotEmpty) ...[
        for (final conversation in before.conversations)
          for (final message in conversation.messages)
            if (message.attachment?.fileHashBase64 == hash)
              message.attachment!.id,
        for (final file in _retainedDeltaAttachments)
          if (file.fileHashBase64 == hash) file.id,
        for (final session in before.transferSessions)
          if (session.attachment.fileHashBase64 == hash) session.id,
      ],
    };
    final pinned = before.attachmentCacheReferences.any(
      (entry) =>
          (sameContent.contains(entry.attachmentId) ||
              (hash.isNotEmpty && entry.fileHashBase64 == hash)) &&
          (entry.keepOffline || entry.explicitlySaved),
    );
    final active = before.transferSessions.where(
      (entry) => sameContent.contains(entry.id) && _activeCacheTransfer(entry),
    );
    final action = cacheRetention(
      manual: true,
      pinned: pinned,
      archived: _archiveHoldsAttachment(attachmentId, hash),
      active: active.isNotEmpty,
    );
    if (action == CacheRetention.pinned) {
      throw StateError(
        'This attachment is saved or marked Keep offline and cannot be evicted.',
      );
    }
    if (action == CacheRetention.archived) {
      throw StateError(
        'This file belongs to an archive of old chats and cannot be evicted.',
      );
    }
    if (action == CacheRetention.active) {
      final states = active
          .map((entry) => '${entry.id}:${entry.state.name}')
          .join(', ');
      throw StateError(
        'This attachment still has an active transfer session ($states).',
      );
    }
    if (action != CacheRetention.evict) return;

    final root = await _attachmentRoot();
    File file(String key) =>
        File(p.join(root.path, 'cache', attachmentStorageKey(key)));
    var cache = file(attachmentId);
    if (hash.isNotEmpty) {
      final managed = file('sha256:$hash');
      if (await managed.exists()) cache = managed;
    }
    final exists = await cache.exists();
    if (exists && !await _realDirectory(cache.parent)) {
      throw StateError('Attachment directory is not available.');
    }
    bool current() =>
        identical(owner, appModeOwner) && _cacheSourceCurrent(before, mailbox);
    if (!current()) {
      throw StateError('Attachment references changed. Check the file again.');
    }
    if (exists) await cache.delete();
    if (!current()) return;
    for (final id in sameContent) {
      _locallyAvailableAttachments.remove(id);
      _assembledAttachments.remove(id);
    }
    await _saveSnapshotSilently(notify: true);
  }

  Future<void> _evictManagedCacheIfNeeded(
    _StartupInventory inventory,
    bool Function() live,
  ) async {
    final root = inventory.root;
    final before = _snapshot;
    final mailbox = _deltaLifetime;
    bool current() => live() && _cacheSourceCurrent(before, mailbox);
    final cache = inventory.cache;
    final groups = Directory(p.join(root.path, 'groups'));
    final hasCache = inventory.verifiedSizes.isNotEmpty;
    final hasGroups = await _realDirectory(groups);
    if (!current() ||
        (!hasCache && !hasGroups && inventory.unclaimedBytes == 0)) {
      return;
    }
    final now = _now().toUtc();

    // Never reopen the directory to discover candidates after observation.
    // Unknown, newly arrived and wrong-length content is left untouched.
    final observed = [
      for (final entry in inventory.verifiedSizes.entries)
        CacheObservation.file(entry.key, entry.value),
    ];
    final directCount = observed.length;
    final groupFiles =
        <({Directory directory, String id, GroupFileSession? session})>[];

    // Only whole group files are candidates. A partial manifest may still
    // be resumable before the corresponding session is restored.
    if (hasGroups) {
      await for (final event in groups.list(followLinks: false)) {
        if (!current()) return;
        if (event is! Directory) continue;
        final id = p.basename(event.path);
        await for (final directory in event.list(followLinks: false)) {
          if (!current()) return;
          if (directory is! Directory) continue;
          var size = 0;
          var complete = false;
          await for (final child in directory.list(
            recursive: true,
            followLinks: false,
          )) {
            if (!current()) return;
            if (child is! File) continue;
            final stat = await child.stat();
            if (stat.size < 0) continue;
            size += stat.size;
            if (p.equals(child.path, p.join(directory.path, 'complete'))) {
              complete = true;
            }
          }
          if (!current()) return;
          final session = _groupFileSessions[id];
          final status = cacheRetention(
            manual: true,
            archived: inventory.archivedGroups.contains(id),
            active: _activeGroupCache(session),
            incomplete: size == 0 || !complete,
          );
          if (status != CacheRetention.evict) continue;
          if (session != null &&
              !p.equals(session.store.directory.path, directory.path)) {
            continue;
          }
          final access = (await directory.stat()).modified.toUtc();
          groupFiles.add((directory: directory, id: id, session: session));
          observed.add(CacheObservation.group(access, size));
        }
      }
    }
    if (!current()) return;
    final plan = await inventory.evictionPlan(before, observed, current);
    if (!current() ||
        plan == null ||
        (plan.oldest.isEmpty && inventory.unclaimedBytes == 0)) {
      return;
    }
    var total = plan.used;
    final capacity = await _storageCapacityProvider(root.path);
    if (!current()) return;
    final reserve = capacity == null
        ? 0
        : (capacity.totalBytes * _storageReserveFraction).ceil();
    var free = capacity?.freeBytes ?? (1 << 62);
    final android = !kIsWeb && Platform.isAndroid;
    for (final choice in plan.oldest) {
      if (!current()) return;
      final action = cacheRetention(
        android: android,
        age: Duration(
          microseconds: now.microsecondsSinceEpoch - choice.accessedUs,
        ),
        used: total,
        free: free,
        reserve: reserve,
      );
      // Newer entries cannot be expired once the oldest remaining one
      // fits both budgets. Failed deletions never earn free space.
      if (action != CacheRetention.evict) break;
      final candidate = observed[choice.index];
      final name = candidate.name;
      try {
        if (name == null) {
          final group = groupFiles[choice.index - directCount];
          final directory = group.directory;
          final id = group.id;
          if (!await _realDirectory(groups) ||
              !await _realDirectory(directory.parent) ||
              !await _realDirectory(directory)) {
            continue;
          }
          final complete = await File(
            p.join(directory.path, 'complete'),
          ).stat();
          if (!current()) return;
          if (complete.type != FileSystemEntityType.file ||
              complete.modified.isAfter(inventory.sampled) ||
              complete.changed.isAfter(inventory.sampled)) {
            continue;
          }
          final session = _groupFileSessions[id];
          if (!identical(session, group.session) ||
              _activeGroupCache(session)) {
            continue;
          }
          if (session != null) {
            if (!p.equals(session.store.directory.path, directory.path)) {
              continue;
            }
            await session.evict();
            if (!current()) return;
            if (identical(_groupFileSessions[id], session)) {
              _groupFileReservations.remove(id);
            }
          } else {
            await directory.delete(recursive: true);
          }
        } else {
          final file = File(p.join(cache.path, name));
          if (!await _realDirectory(cache) || !current()) return;
          final stat = await file.stat();
          if (!current()) return;
          if (stat.type != FileSystemEntityType.file ||
              stat.size != candidate.size ||
              stat.modified.isAfter(inventory.sampled) ||
              stat.changed.isAfter(inventory.sampled)) {
            continue;
          }
          await file.delete();
        }
        if (!current()) return;
        total -= candidate.size;
        free += candidate.size;
        if (name == null) continue;
        for (final id in inventory.removed(name)) {
          _locallyAvailableAttachments.remove(id);
          _assembledAttachments.remove(id);
        }
      } catch (error) {
        appendDebugLog('Cache eviction failed: ${error.runtimeType}');
      }
    }
  }

  Future<void> _deleteAttachmentArtifacts(
    String attachmentId, {
    _OutboundAttachmentState? outbound,
    _InboundAttachmentState? inbound,
    AttachmentDescriptor? removed,
  }) async {
    final owner = _contactApprovalGeneration;
    final inbox = _directInboxOwner;
    final previous = messageForAttachment(attachmentId);
    final original =
        removed ??
        inbound?.descriptor ??
        outbound?.descriptor ??
        previous?.attachment;
    final session = _transferSessionById(attachmentId);
    final oldInbound = _inboundAttachments[attachmentId];
    final oldOutbound = _outboundAttachments[attachmentId];
    bool available(Object? previous, Object? next) =>
        next == null || identical(previous, next);
    bool current() =>
        !_disposed &&
        identical(owner, _contactApprovalGeneration) &&
        identical(inbox, _directInboxOwner) &&
        available(oldInbound, _inboundAttachments[attachmentId]) &&
        available(oldOutbound, _outboundAttachments[attachmentId]) &&
        available(session, _transferSessionById(attachmentId));

    try {
      final retiring = [
        if (inbound != null) inbound.closeFile(),
        if (outbound != null) outbound.closeFile(),
      ];
      final inUse =
          (removed != null && previous != null) ||
          (inbound != null && !available(inbound, oldInbound)) ||
          (outbound != null && !available(outbound, oldOutbound));
      if (!inUse) {
        _locallyAvailableAttachments.remove(attachmentId);
        _clearOwnServing(attachmentId: attachmentId, retiring: retiring);
      }
      if (retiring.isNotEmpty) await Future.wait(retiring);
      if (inUse || !current()) return;
      final root = await _attachmentRoot();
      if (!current()) return;
      final row = messageForAttachment(attachmentId);
      if (!available(previous, row)) return;
      final source = _snapshot;
      final mailbox = _deltaLifetime;
      final key = attachmentStorageKey(attachmentId);
      final hash = original?.fileHashBase64 ?? '';
      final pinned = source.attachmentCacheReferences.any(
        (ref) =>
            (ref.keepOffline || ref.explicitlySaved) &&
            (ref.attachmentId == attachmentId ||
                (hash.isNotEmpty && ref.fileHashBase64 == hash)),
      );
      // The row may already have been removed. Only discount it from the
      // count while it is actually present and matches this exact content.
      final shared =
          hash.isNotEmpty &&
          _cacheReferenceCount(hash) >
              (row?.attachment?.fileHashBase64 == hash ? 1 : 0);
      final action = cacheRetention(
        manual: true,
        pinned: pinned,
        archived: _archiveHoldsAttachment(attachmentId, hash),
        active: source.transferSessions.any(
          (entry) =>
              entry.id != attachmentId &&
              hash.isNotEmpty &&
              entry.attachment.fileHashBase64 == hash &&
              _activeCacheTransfer(entry),
        ),
      );
      // Only app-derived names can be retired. A source chosen by the user
      // is never a cleanup candidate, even if a stale session points at it.
      final candidates = <String>{
        p.join(root.path, 'spool', '$key.bin'),
        p.join(root.path, 'spool', '$key.bin.tmp'),
        p.join(root.path, 'partial', '$key.part'),
        if (action == CacheRetention.evict) ...[
          p.join(root.path, 'cache', key),
          p.join(root.path, 'cache', '$key.tmp'),
          if (!shared && hash.isNotEmpty)
            p.join(root.path, 'cache', attachmentStorageKey('sha256:$hash')),
        ],
      };
      for (final path in candidates) {
        if (!current() || !_cacheSourceCurrent(source, mailbox)) return;
        final file = File(path);
        if (!await file.exists() || !await _realDirectory(file.parent)) {
          continue;
        }
        if (!current() || !_cacheSourceCurrent(source, mailbox)) return;
        await file.delete();
      }
    } catch (error) {
      if (current()) {
        appendDebugLog('Attachment cleanup failed: ${error.runtimeType}');
      }
    }
  }
}

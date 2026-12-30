part of 'messenger_controller.dart';

typedef _FileCompletion = ({String id, String hash});

typedef _QueuedSyncReplacement = ({
  PendingAckDelivery entry,
  Map<String, dynamic> event,
  bool Function() current,
});

/// The speed controls for the existing own-device event queue.
extension OwnDeviceSyncController on MessengerController {
  OwnSyncCheck get ownSyncCheck => OwnSyncCheck._(this);

  /// Bind consent before showing a picker. Neither a reload nor an account
  /// transition can make an old dialog export another profile's evidence.
  Future<SavedRecoveryExport> Function()? get savedRecoveryExporter {
    final owner = _contactApprovalGeneration;
    final me = identity;
    if (me == null || !_vaultStore.hasSavedRecovery(me)) return null;
    bool current() {
      final live = identity;
      return !_historyInactive &&
          identical(owner, _openedVaultGeneration) &&
          identical(owner, _contactApprovalGeneration) &&
          live != null &&
          _vaultStore.hasSavedRecovery(live);
    }

    if (!current()) return null;
    return () async {
      if (!current()) throw SavedRecoveryRequired();
      await flushPendingChanges();
      if (!current()) throw SavedRecoveryRequired();
      return _vaultStore.exportSavedRecovery(me, active: current);
    };
  }

  // The final bitmap is persisted before verification and cache promotion.
  // A full journal has no missing block to trigger the normal finalizer.
  FileRecovery _restoreFileCheckpoint(TransferSession session) {
    final file = session.attachment;
    final total = file.effectiveChunkCount;
    final chunks = session.completedChunks;
    final bound = chunks.length == total &&
        session.direction == TransferDirection.inbound &&
        session.peerDeviceIds.length == 1 &&
        session.sourceKind == TransferSourceKind.partialFile &&
        (session.chatDeviceId == null || session.relayBlobOffer == null) &&
        session.id == file.id &&
        session.relativePath ==
            p.join('partial', '${attachmentStorageKey(file.id)}.part');
    // Count alone cannot prove coverage. Check only a prospective final
    // bitmap and leave the ordinary partial-transfer path constant-time.
    var sequential = bound;
    if (bound) {
      for (var i = 0; i < chunks.length; i++) {
        if (chunks[i] != i) {
          sequential = false;
          break;
        }
      }
    }
    return FileRecovery.restore(
      size: file.sizeBytes,
      recorded: session.bytesTransferred,
      total: total,
      received: chunks.length,
      bound: bound,
      sequential: sequential,
    );
  }

  TransferSession _restartFileCheckpoint(TransferSession session) =>
      session.copyWith(
        state: TransferState.pending,
        completedChunks: const [],
        bytesTransferred: 0,
        relativePath: '',
        updatedAt: _now().toUtc(),
        automaticAdmission: false,
        lastError: TransferSession.verifyDownload,
      );

  void _resumeFileCheckpoints() {
    _resumeHistoryRecovery();
    _refreshContactWakes(restored: true);
    for (final state in _inboundAttachments.values) {
      if (state.recoverCheckpoint) _queueFileCheckpoint(state);
    }
  }

  // Once the last paid range is durable, the live transfer has exactly the
  // same work left as a restart. Keep its original link across disk waits.
  // Never send a complete bitmap back through the network retry path.
  void _queueLiveOwnCheckpoint(
    _InboundAttachmentState state,
    ContactRecord sender,
  ) {
    state.finalizing = false;
    final id = state.descriptor.id;
    if (_disposed || !identical(_inboundAttachments[id], state)) return;
    final peer = state.verificationOwner;
    if (peer == null ||
        !sender.ownDevice ||
        sender.deviceId != state.peerDeviceId ||
        sender.accountId != peer.account ||
        sender.publicKeyBase64 != peer.encryption ||
        sender.signingPublicKeyBase64 != peer.signing) {
      return;
    }
    state.recoverCheckpoint = true;
    _queueFileCheckpoint(state);
    if (!state.finalizing) notifyListeners();
  }

  void _queueFileCheckpoint(
    _InboundAttachmentState state, {
    bool resumed = false,
  }) {
    // A real resume invalidates the running verification's journal.
    // Keep at most one follow-up, still behind the active disk read.
    final current = _contactApprovalOwner != null &&
        !_disposed &&
        conestActive &&
        state.recoverCheckpoint &&
        identical(_inboundAttachments[state.descriptor.id], state);
    final step = FileRecovery.schedule(
      current: current,
      paused: state.paused,
      active: state.finalizing,
      resumed: resumed,
      allowed: current && (!state.fromOwnDevice || _ownTransferAllowed(state)),
    );
    if (step != FileRecovery.queue || !_fileRecoveries.add(state)) return;
    if (!_recoveringFile) unawaited(_drainFileCheckpoints());
  }

  // One background hash at a time; don't hold startup on large files or
  // queue multiple verifications for each resume/network notification.
  Future<void> _drainFileCheckpoints() async {
    _recoveringFile = true;
    try {
      while (!_disposed && _fileRecoveries.isNotEmpty) {
        final state = _fileRecoveries.first;
        _fileRecoveries.remove(state);
        state.finalizing = true;
        final id = state.descriptor.id;
        final session = _transferSessionById(id);
        try {
          await _recoverFileCheckpoint(state, session);
        } catch (_) {
          if (!_disposed && !state.paused && state.recoverCheckpoint &&
              identical(_transferSessionById(id), session) &&
              identical(_inboundAttachments[id], state)) {
            _setTransferSessionState(state.descriptor.id, TransferState.failed,
                error: TransferSession.verifyRetry);
          }
        } finally {
          state.finalizing = false;
          if (!_disposed) notifyListeners();
        }
      }
    } finally {
      _recoveringFile = false;
    }
  }

  Future<void> _recoverFileCheckpoint(
    _InboundAttachmentState state,
    TransferSession? session,
  ) async {
    final id = state.descriptor.id;
    final owner = _contactApprovalOwner;
    final liveOwn = state.verificationOwner != null;
    final peer = state.fromOwnDevice
        ? state.verificationOwner ??
            _historyOwner(state.peerDeviceId, account: identity?.accountId)
        : null;
    final direct = state.fromOwnDevice ? null : _contactByDeviceId(state.peerDeviceId);
    final message = _messageById(state.chatId, state.messageId);
    if (owner == null || session == null || message == null ||
        message.deleted || message.attachment == null ||
        !identical(session.attachment, state.descriptor) ||
        (liveOwn &&
            (session.messageId != state.messageId ||
                session.chatDeviceId != state.chatId ||
                session.peerDeviceIds.singleOrNull != state.peerDeviceId ||
                _restoreFileCheckpoint(session) != FileRecovery.verify)) ||
        jsonEncode(message.attachment!.toJson()) != jsonEncode(state.descriptor.toJson())) {
      return;
    }
    bool authorized() {
      if (state.fromOwnDevice) {
        return peer != null &&
            _ownTransferAllowed(state) &&
            _historyOwner(state.peerDeviceId, account: peer.account) == peer &&
            accountDevices?.revoked.containsKey(state.peerDeviceId) == false;
      }
      final sender = _contactByDeviceId(state.peerDeviceId);
      return conestActive &&
          direct != null &&
          sender != null &&
          sender.canSendOutbound &&
          !sender.ownDevice &&
          sender.accountId == direct.accountId &&
          sender.publicKeyBase64 == direct.publicKeyBase64 &&
          sender.signingPublicKeyBase64 == direct.signingPublicKeyBase64 &&
          (session.relayBlobOffer == null ||
              _savedBlobPeerMatches(sender, session.relayBlobOffer!)) &&
          !message.outbound &&
          message.senderDeviceId == sender.deviceId &&
          message.recipientDeviceId == identity?.deviceId &&
          message.state != DeliveryState.canceled;
    }

    bool current() {
      if (_disposed ||
          !conestActive ||
          !identical(owner, _contactApprovalOwner) ||
          !identical(_inboundAttachments[id], state) ||
          !state.recoverCheckpoint ||
          state.paused ||
          !state.accepted ||
          state.awaitingAcceptance ||
          !authorized() ||
          !identical(_transferSessionById(id), session)) {
        return false;
      }
      final latest = _messageById(state.chatId, state.messageId);
      return latest != null &&
          !latest.deleted &&
          latest.state != DeliveryState.canceled &&
          identical(latest.attachment, message.attachment);
    }
    if (!current()) return;
    final root = await _attachmentRoot();
    final partial = File(p.join(root.path, session.relativePath));
    final cacheKey = p.join('cache',
        attachmentStorageKey('sha256:${state.descriptor.fileHashBase64}'));
    final cache = File(p.join(root.path, cacheKey));
    void retryVerification() {
      if (!current()) return;
      _setTransferSessionState(id, TransferState.failed,
          error: TransferSession.verifyRetry);
    }
    Future<FileSystemEntityType> type(String path) =>
        FileSystemEntity.type(path, followLinks: false);
    for (final dir in [root, partial.parent, cache.parent]) {
      if (!current() || await type(dir.path) != FileSystemEntityType.directory) return;
    }
    final cacheType = await type(cache.path);
    final promoted = cacheType == FileSystemEntityType.file;
    if (!promoted && cacheType != FileSystemEntityType.notFound) {
      if (state.fromOwnDevice) retryVerification();
      return;
    }
    final source = promoted ? cache : partial;
    final sourceType = await type(source.path);
    if (!current()) return;
    if (sourceType != FileSystemEntityType.file && sourceType != FileSystemEntityType.notFound) return;
    var checked = sourceType == FileSystemEntityType.file && state.fromOwnDevice
        ? await source.stat()
        : null;
    final digest = sourceType == FileSystemEntityType.file &&
        (checked?.size ?? await source.length()) == state.descriptor.sizeBytes && current()
        ? await hashAttachmentFile(source.path)
        : null;
    Future<bool> unchanged(File file, FileStat before) async {
      if (await type(file.path) != FileSystemEntityType.file) return false;
      final stat = await file.stat();
      return stat.size == before.size && stat.modified == before.modified;
    }
    final step = FileRecovery.finish(
      size: state.descriptor.sizeBytes,
      read: digest?.sizeBytes ?? -1,
      current: current(),
      cached: promoted,
      matches: digest?.sha256Base64 == state.descriptor.fileHashBase64,
    );
    if (step == FileRecovery.hold) return;
    if (step == FileRecovery.restart) {
      if (state.fromOwnDevice && promoted) {
        // A different transfer may own this conflicting cache entry. Keep
        // our paid journal until its own partial can be checked separately.
        if (await type(partial.path) != FileSystemEntityType.notFound) {
          retryVerification();
          return;
        }
        if (!current()) return;
      }
      // Never reuse a full bitmap after corruption, or silently download a
      // replacement. Keep the parent message and require explicit consent.
      state
        ..recoverCheckpoint = false
        ..verificationOwner = null
        ..partialPath = null
        ..clearVerifiedProgress()
        ..accepted = false
        ..awaitingAcceptance = true;
      _upsertTransferSession(_restartFileCheckpoint(session));
    } else {
      final hook = liveOwn ? ownFilePublishingForTesting : null;
      if (step == FileRecovery.promote) {
        if (hook != null) await hook(id, false);
        if (checked != null && !await unchanged(partial, checked)) {
          retryVerification();
          return;
        }
        final claim = await type(cache.path);
        if (!current()) return;
        if (claim == FileSystemEntityType.notFound) {
          await partial.rename(cache.path);
          if (hook != null) await hook(id, true);
          // Leave the cache under the full journal on withdrawal. A later
          // authorized resume hashes the promoted copy before publishing.
        } else {
          if (!state.fromOwnDevice) return;
          // Another transfer claimed this hash while we verified the
          // partial. Check its copy once, never replace or delete it.
          checked = await cache.stat();
          if (!current()) return;
          if (claim != FileSystemEntityType.file ||
              !await verifyAttachmentCopy(root, cacheKey,
                  sizeBytes: state.descriptor.sizeBytes,
                  sha256Base64: state.descriptor.fileHashBase64)) {
            retryVerification();
            return;
          }
        }
        if (!current()) return;
      }
      Uint8List? assembled;
      if (checked != null) {
        if (!await unchanged(cache, checked)) {
          retryVerification();
          return;
        }
        if (liveOwn && checked.size <= 8 * 1024 * 1024) {
          if (!current()) return;
          final reader = await cache.open();
          try {
            assembled = await reader.read(checked.size);
          } finally {
            await reader.close();
          }
          if (assembled.length != checked.size || !await unchanged(cache, checked)) {
            retryVerification();
            return;
          }
        }
      }
      if (!current()) return;
      _inboundAttachments.remove(id);
      _removeTransferSession(id);
      if (assembled != null) _assembledAttachments[id] = assembled;
      _locallyAvailableAttachments.add(id);
      _recordAttachmentCacheReference(id);
      if (state.fromOwnDevice) {
        if (liveOwn) _announceFileHeld(id, state.descriptor.sizeBytes);
        _noteOwnDeviceFileFetched(state);
      } else {
        _updateMessageState(state.chatId, state.messageId, DeliveryState.delivered);
        _announceFileHeld(id, state.descriptor.sizeBytes);
        final received = _messageById(state.chatId, state.messageId);
        if (received != null) _syncReceivedMessage(state.chatId, received);
        if (!hasActiveTransfer) _reschedulePolling();
        await _saveFileCompletion(_contactByDeviceId(state.peerDeviceId)!, id);
        return;
      }
      if (!hasActiveTransfer) _reschedulePolling();
    }
    await _saveSnapshotSilently(notify: false);
  }

  /// Sample only on request. The transport queue is not a delivery ledger.
  /// Count metadata once without opening queued payloads or scanning chats.
  OwnSyncStatus ownSyncStatus() {
    final list = accountDevices;
    final devices = list?.devices ?? const <DeviceCert>[];
    final me = identity?.deviceId;
    final queued = <String, int>{
      for (final device in devices)
        if (device.deviceId != me && !list!.revoked.containsKey(device.deviceId))
          device.deviceId: 0,
    };
    for (final entry in _snapshot.pendingAckDeliveries) {
      if (entry.kind != PendingAckKind.accountSync) continue;
      final id = entry.targetDeviceId;
      final count = queued[id];
      if (count != null) queued[id] = count + 1;
    }
    // A scheduled retry can overlap an ordinary request or outlive it.
    // Keep raw counters for existing callers, but classify each displayed
    // history chat once, first as deferred, then active, then waiting.
    final deferred = <String, Set<String>>{};
    for (final (peer, chat) in _historyWaits.keys) {
      (deferred[peer] ??= {}).add(chat);
    }
    final progress = <OwnSyncHistoryProgress>[];
    final peers = <OwnSyncPeerStatus>[];
    for (final device in devices) {
      final id = device.deviceId;
      final updates = queued.remove(id);
      if (updates == null) continue;
      final later = deferred[id] ?? const <String>{};
      final asked = _historyAsked[id] ?? const <String>{};
      final slots = _historyAskedAt[id];
      final pending = _historyQueue[id]?.keys ?? const <String>[];
      final active = {
        for (final chat in asked)
          if (slots?.containsKey(chat) == true && !later.contains(chat)) chat,
      };
      final waiting = {
        for (final chat in pending.take(MessengerController._maxHistoryChats))
          if (!active.contains(chat) && !later.contains(chat)) chat,
      };
      progress.add((
        active: active.length,
        waiting: waiting.length,
        partial: pending.length > MessengerController._maxHistoryChats,
      ));
      peers.add((
        name: device.name,
        queued: updates,
        asked: asked.length,
        deferred: later.length,
      ));
    }
    final policy = ownDeviceSyncPolicy;
    final conditions = _syncConditions;
    final history = _historySyncPermission;
    final rate = _quotaRate(false);
    final sample = _now();
    return OwnSyncStatus(
      history,
      policy.permitFor(SyncTraffic.files, conditions),
      peers,
      progress: progress,
      quota: _quotaForCurrentProfile()?.usage(sample, rate),
    );
  }

  // The timer itself identifies one generation of a deferred request.
  // Several chats in the same response share it. A replacement ask cannot
  // be retired by the cancelled callback of an older run.
  void _cancelHistoryWait(String peer, String chat, {bool resume = false}) {
    final timer = _historyWaits.remove((peer, chat));
    if (timer == null) return;
    _releaseCursorWait(peer, chat, resume: resume);
    if (!_historyWaits.containsValue(timer)) timer.cancel();
  }

  int? _releaseCursorWait(String peer, String chat, {required bool resume}) {
    final turn = _historyAskedAt[peer]?[chat];
    final attempt = turn?.cursorRetry;
    if (turn == null || attempt == null) return null;
    turn.cursorRetry = null;
    if (resume && !_historyInactive) _armHistoryTimer(peer);
    return attempt;
  }

  void _cancelHistoryWaits({String? deviceId, bool disallowedOnly = false}) {
    // A settings change conservatively retires these short-lived permissions,
    // even if the category is enabled again before any response arrives.
    if (deviceId == null) {
      _deferredReplies.clear();
    } else {
      _deferredReplies.remove(deviceId);
    }
    if (_historyWaits.isEmpty) return;
    final removed = <Timer>{};
    _historyWaits.removeWhere((key, timer) {
      if (deviceId != null && key.$1 != deviceId) return false;
      if (disallowedOnly && _ownSyncAllowsHistory(key.$2, peer: key.$1)) return false;
      _releaseCursorWait(key.$1, key.$2, resume: disallowedOnly);
      removed.add(timer);
      return true;
    });
    removed.removeAll(_historyWaits.values);
    for (final timer in removed) {
      timer.cancel();
    }
  }

  // The provider sorts newest first, breaking ties by descending ID. Its
  // cursor may advance even on an empty page (oversized rows were skipped).
  // Only reflect the two bounded request fields, never an arbitrary map.
  Map<String, String>? _olderHistoryCursor(Map cursor, Object? previous) {
    final at = cursor['at'];
    final id = cursor['id'] ?? '';
    if (at is! String || at.length > 64 || id is! String || id.length > 160) {
      return null;
    }
    final time = DateTime.tryParse(at);
    if (time == null) return null;
    if (previous is Map) {
      // Only a previously admitted local request can reach this branch.
      final before = DateTime.parse(previous['at'] as String);
      final beforeId = previous['id'] as String? ?? '';
      if (!_historyCore.before(time, before, id.compareTo(beforeId))) {
        return null;
      }
    }
    return {'at': at, if (id.isNotEmpty) 'id': id};
  }

  bool _sameHistoryCursor(Object? first, Object? second) {
    if (first == null || second == null) return first == second;
    if (first is! Map || second is! Map) return false;
    final at = first['at'];
    final id = first['id'];
    return at is String && at.length <= 64 && at == second['at'] &&
        DateTime.tryParse(at) != null &&
        (id == null || (id is String && id.length <= 160)) &&
        id == second['id'];
  }

  // Some waits outlast every ordinary retry. Retain at most one temporary
  // permission per idle peer for its existing, single, first-page request.
  // Legacy peers do not echo a request identity. Never persist or infer this
  // permission from a matching page, an enqueued envelope, or a retry.
  bool _deferredCurrent(
    String peer,
    _DeferredReply reply, {
    int? rows,
    bool terminal = false,
  }) {
    final snapshot = _snapshot;
    final age = _now().difference(reply.start);
    final owner = _historyOwner(peer);
    final allowed = _historySyncPermission.allowed;
    return identical(snapshot, _snapshot) && allowed && !_historyInactive && conestActive &&
        owner == reply.owner && identical(_contactApprovalOwner, reply.profile) &&
        identical(_deferredReplies[peer], reply) &&
        (reply.requestId == null ||
            (reply.scope != null && reply.scope == _historyScope(peer))) &&
        identical(_historyAsked[peer], reply.asks) && reply.asks.isEmpty &&
        _historyQueue[peer]?.isEmpty == true &&
        _ownSyncAllowsHistory(reply.chat) &&
        (reply.chat == 'saved' ||
            identical(_contactByDeviceId(reply.chat), reply.contact)) &&
        HistoryWait.accepts(
          age: age,
          elapsed: reply.clock.elapsed,
          ttl: reply.ttl,
          rows: rows,
          pageLimit: MessengerController.historyPageMessages,
          taken: _historyTaken[reply.chat] ?? 0,
          saved: reply.chat == 'saved',
          terminal: terminal,
        );
  }

  /// A wait may outlive all three ordinary tries. Timeout alone must not
  /// retire it. A completed page, cursor change or fresh run does.
  void _historyWait(
    ContactRecord sender,
    Map<String, dynamic> event,
    int atDispatch,
  ) {
    final peer = sender.deviceId;
    if (!_historyTurnAvailable(peer)) return;
    final chats = event['chats'];
    final seconds = event['seconds'];
    final asked = _historyAsked[peer];
    final at = _historyAskedAt[peer];
    if (chats is! List || seconds is! int || asked == null || at == null) return;
    final requests = <String, Map<String, Object?>>{};
    final turns = <String, _HistoryAsk>{};
    final retries = <String, int>{};
    final held = at.values.where((turn) => turn.cursorRetry != null).length;
    Duration? delay;
    var reserved = 0;
    // A new timer consumes one slot. A newer authenticated id can replace
    // this chat's existing slot even when all other slots are occupied.
    final available = _historyCore.waitCapacity(
      _historyWaits.length,
      _historyWaits.keys.where((key) => key.$1 == peer).length,
    );
    for (final item in chats.take(32)) {
      if (item is! Map) continue;
      final chat = item['chat'];
      if (chat is! String || chat.isEmpty || chat.length > 170 ||
          !asked.contains(chat) || requests.containsKey(chat) ||
          !_ownSyncAllowsHistory(chat, peer: peer)) {
        continue;
      }
      final current = at[chat];
      // The peer cannot already have seen a request created during
      // decryption or by an earlier page in this very envelope.
      if (current == null ||
          !_historyCore.canReply(current.replyGeneration, atDispatch) ||
          !_matchesHistoryId(
            peer, current.requestId, item, current.windowDays, current.scope,
          ) ||
          !_sameHistoryCursor(current.cursor, item['cursor'])) {
        continue;
      }
      final plan = HistoryWait.plan(
        seconds: seconds,
        capacity: reserved < available,
        occupied: _historyWaits.containsKey((peer, chat)),
        tagged: current.requestId != null,
        scheduled: current.waitScheduled,
      );
      if (plan == null) continue;
      if (current.requestId != null && current.cursor != null) {
        final next = HistoryWait.cursorRetry(
          attempt: current.tries,
          held: held + retries.length,
          taken: _historyTaken[chat] ?? 0,
          saved: chat == 'saved',
          dirty: current.dirty != null,
        );
        if (next == null) continue;
        retries[chat] = next;
      }
      if (!plan.replace) reserved++;
      delay = plan.delay;
      turns[chat] = current;
      // Only retain the bounded fields from the actual local request.
      final cursor = current.cursor;
      requests[chat] = {
        'chat': chat,
        'rid': ?current.requestId,
        'windowDays': ?current.windowDays,
        if (cursor is Map)
          'cursor': {'at': cursor['at'], if (cursor['id'] != null) 'id': cursor['id']},
      };
    }
    if (delay == null) return;
    // Capture the validated scope before any clock callback. Do not retain
    // the turns or their prepared page state for the timer's life.
    final grantScope = _historyScopes[peer];
    final owner = _historyOwner(peer);
    if (!_historyTurnAvailable(peer) || owner == null ||
        owner.encryption != sender.publicKeyBase64 ||
        owner.signing != sender.signingPublicKeyBase64) {
      return;
    }
    final profile = _contactApprovalOwner;
    final single = requests.length == 1 && requests.values.single['cursor'] == null
        ? requests.keys.single : null;
    final excluded = single == null ? null : at[single]?.excluded;
    final contact = single == null || single == 'saved' || single.startsWith('group:')
        ? null : _contactByDeviceId(single);
    late final Timer timer;
    timer = (historyWaitTimerForTesting ?? Timer.new)(
      delay,
      () {
        final due = <Map<String, Object?>>[];
        for (final entry in requests.entries) {
          final key = (peer, entry.key);
          if (!identical(_historyWaits[key], timer)) continue;
          _historyWaits.remove(key);
          final chat = entry.key;
          final attempt = _releaseCursorWait(peer, chat, resume: true);
          if (!_ownSyncAllowsHistory(chat, peer: peer) || _historyMessages(chat) == null) continue;
          final rid = entry.value['rid'];
          final live = _historyAskedAt[peer]?[chat];
          if (attempt != null) {
            // Issue through the ordinary slot, including a new id and
            // generation. A due timer is never a grant to admit a page.
            final now = _now();
            if (live == null || live.dirty != null || live.binding == null ||
                _historyOwner(peer) != owner ||
                !_matchesHistoryId(
                  peer, live.requestId, entry.value, live.windowDays, live.scope,
                ) ||
                !_sameHistoryCursor(live.cursor, entry.value['cursor']) ||
                !identical(profile, _contactApprovalOwner) ||
                !identical(asked, _historyAsked[peer]) ||
                !identical(live, _historyAskedAt[peer]?[chat]) ||
                live.binding != _historyBinding(chat) ||
                !_ownSyncAllowsHistory(chat, peer: peer)) {
              continue;
            }
            _askHistory(peer, chat, cursor: live.cursor, tries: attempt, sampled: now);
            continue;
          }
          if (rid != null && (!_taggedHistory(peer) ||
              grantScope != _historyScope(peer) ||
              (live != null && live.requestId != rid))) {
            continue;
          }
          due.add(entry.value);
        }
        if (due.isEmpty || _historyOwner(peer) != owner || !_historyTurnAvailable(peer)) return;
        _DeferredReply? reply;
        if (single != null && profile != null && (single == 'saved' || contact != null) &&
            _historyCore.lateReply(asked.length, _historyQueue[peer]?.length ?? 1,
                requests.length == 1, _deferredReplies.length < maxAccountDevices &&
                !_liveSyncHeld && _historySyncPermission.allowed)) {
          final start = _now();
          if (identical(_historyAsked[peer], asked) &&
              identical(profile, _contactApprovalOwner) && _historyTurnAvailable(peer)) {
            // Once the original slot timed out, authorize only a fresh
            // deferred request. A late terminal for the old id cannot win.
            final rid = due.single['rid'] == null ? null : _randomId('req');
            if (rid != null) due.single['rid'] = rid;
            reply = _DeferredReply(
              single, owner, profile, contact, asked, start, rid,
              due.single['windowDays'] as int?, grantScope, excluded,
            );
            _deferredReplies[peer] = reply;
          }
        }
        // The existing sync queue retains requests during a pause.
        _syncToOwnDevices({'type': 'history_req', 'chats': due}, only: peer,
            deferred: reply);
      },
    );
    if (!_historyTurnAvailable(peer) ||
        !identical(profile, _contactApprovalOwner) ||
        !identical(at, _historyAskedAt[peer]) ||
        turns.entries.any((e) => !identical(at[e.key], e.value))) {
      timer.cancel();
      return;
    }
    for (final entry in turns.entries) {
      _cancelHistoryWait(peer, entry.key);
      entry.value.waitScheduled = true;
      entry.value.cursorRetry = retries[entry.key];
      _historyWaits[(peer, entry.key)] = timer;
    }
  }

  // The caller already excluded every ID in [held]. A deferred inbound
  // batch needs only one copy and mutation notice for these new rows.
  List<ChatMessage>? _appendDirectHistoryBatch(
    String chat,
    IdentityRecord me,
    List<ChatMessage> held,
    List<ChatMessage> imported,
  ) {
    if (_notificationsDeferredDepth <= 0 ||
        imported.length < 2 ||
        chat.startsWith('group:')) {
      return null;
    }
    final ids = <String>{};
    for (final message in imported) {
      // Preserve the per-row file handoff, arrival and replacement paths.
      if (message.attachment != null ||
          message.receivedAt == null ||
          !ids.add(message.id)) {
        return null;
      }
    }
    final peer = chat == 'saved' ? me.deviceId : chat;
    final conversations = _snapshot.conversations;
    // Match the exact slot used by _upsertMessage, even for malformed
    // histories where a different kind also has this peer ID.
    final index = conversations.indexWhere((c) => c.peerDeviceId == peer);
    if (index < 0 ? held.isNotEmpty :
        conversations[index].kind != ConversationKind.direct ||
        !identical(conversations[index].messages, held)) {
      return null;
    }
    final updated = List<ConversationRecord>.of(conversations);
    final appended = _appendImportedRows(
      index < 0 ? null : conversations[index],
      held,
      imported,
    );
    if (index < 0) {
      updated.add(ConversationRecord(
        id: _crypto.conversationIdFor(peer),
        kind: ConversationKind.direct,
        peerDeviceId: peer,
        messages: appended,
        lastReadAt: imported.first.outbound ? imported.first.createdAt : null,
      ));
    } else {
      updated[index] = updated[index].copyWith(messages: appended);
    }
    _digestCache = null;
    _snapshot = _snapshot.copyWith(conversations: updated);
    _markConversationMutationForBatch();
    return appended;
  }

  _HistoryLink? _captureHistoryPeer(DeviceCert cert) {
    if (_historyInactive) return null;
    final active = _historyPeerEpochs[cert.deviceId];
    if (active != null && active.matches(cert)) return active;
    if (active == null && _historyPeerEpochs.length >= maxAccountDevices) {
      return null;
    }
    return _historyPeerEpochs[cert.deviceId] = _HistoryLink(cert);
  }

  bool _historyPeerCurrent(String peer, _HistoryLink? epoch) =>
      !_historyInactive &&
      epoch != null &&
      identical(_historyPeerEpochs[peer], epoch);

  bool _historyDispatchCurrent(
    IdentityRecord me,
    ContactRecord sender,
    DeviceCert cert,
  ) {
    if (me.accountId != sender.accountId ||
        cert.accountId != me.accountId ||
        sender.publicKeyBase64 != cert.encryptionKeyBase64 ||
        sender.signingPublicKeyBase64 != cert.signingKeyBase64) {
      return false;
    }
    final current = _historyOwner(sender.deviceId, account: me.accountId);
    return current != null &&
        current.account == me.accountId &&
        current.accountKey == me.accountKeyPublicBase64 &&
        current.device == me.deviceId &&
        current.linkedAt == cert.linkedAt.toUtc() &&
        current.encryption == cert.encryptionKeyBase64 &&
        current.signing == cert.signingKeyBase64;
  }

  _HistoryOwner? _historyOwner(String peer, {String? account}) {
    if (_historyInactive) return null;
    final snapshot = _snapshot;
    final me = identity;
    final cert = accountDevices?.deviceFor(peer);
    final contact = _contactByDeviceId(peer);
    if (me == null || cert == null || contact == null || !contact.ownDevice ||
        (account != null && me.accountId != account) ||
        cert.accountId != me.accountId || contact.accountId != me.accountId ||
        !contact.canSendOutbound ||
        contact.publicKeyBase64 != cert.encryptionKeyBase64 ||
        contact.signingPublicKeyBase64 != cert.signingKeyBase64 ||
        isOwnDeviceUnconfirmed(contact) ||
        _historyInactive || !identical(snapshot, _snapshot)) {
      return null;
    }
    return (
      account: me.accountId,
      device: me.deviceId,
      accountKey: me.accountKeyPublicBase64,
      linkedAt: cert.linkedAt.toUtc(),
      encryption: cert.encryptionKeyBase64,
      signing: cert.signingKeyBase64,
    );
  }

  // Unsent pages stay in the regular encrypted outbox. One timer wakes
  // only rows held by the pacer, never a global forced retry. Each row
  // must still pass membership, scope and durable quota at dispatch.
  bool _paceQueuedPage(PendingAckDelivery entry, Object? type) {
    if (type != 'history_page' && type != _contactPage) return true;
    final permission = _historySyncPermission;
    final payload = entry.payload;
    if (_historyInactive ||
        !conestActive ||
        !permission.allowed ||
        payload == null ||
        _sendingSync.contains(entry)) {
      return false;
    }
    final delay = _syncPacer.tryNow(
      utf8.encode(payload.plaintext).length,
      permission.bytesPerSecond,
    );
    if (delay == null) return false;
    if (delay == Duration.zero) {
      _forgetPacedPage(entry);
      return true;
    }
    if (!_pacedPageRetries.contains(entry) &&
        _historyCore.waitCapacity(
          _pacedPageRetries.length,
          _pacedPageRetries.where(
            (row) => row.targetDeviceId == entry.targetDeviceId,
          ).length,
        ) > 0) {
      _pacedPageRetries.add(entry);
    }
    if (_pacedPageWake != null || _pacedPageRetries.isEmpty) return false;
    final owner = _contactApprovalOwner;
    late final Timer timer;
    timer = Timer(
      Duration(milliseconds: (delay.inMicroseconds + 999) ~/ 1000),
      () {
        if (!identical(_pacedPageWake, timer)) return;
        _pacedPageWake = null;
        final due = Set<PendingAckDelivery>.identity()..addAll(_pacedPageRetries);
        _pacedPageRetries.clear();
        if (_historyInactive ||
            !conestActive ||
            owner == null ||
            !identical(owner, _contactApprovalOwner) ||
            due.isEmpty) {
          return;
        }
        unawaited(_retryPendingAckDeliveries(force: true, selected: due)
            .catchError((Object error) {
          appendDebugLog('Page retry deferred: ${error.runtimeType}');
        }));
      },
    );
    _pacedPageWake = timer;
    return false;
  }

  void _forgetPacedPage(PendingAckDelivery entry) {
    if (!_pacedPageRetries.remove(entry) || _pacedPageRetries.isNotEmpty) return;
    _pacedPageWake?.cancel();
    _pacedPageWake = null;
  }

  void _cancelPacedPages({String? peer}) {
    _pacedPageRetries.removeWhere(
      (row) => peer == null || row.targetDeviceId == peer,
    );
    if (_pacedPageRetries.isNotEmpty) return;
    _pacedPageWake?.cancel();
    _pacedPageWake = null;
  }

  void _cancelHistoryPages({String? deviceId}) {
    _historyPageTimers.removeWhere((timer, owner) {
      if (deviceId != null && owner != deviceId) return false;
      timer.cancel();
      return true;
    });
  }

  bool _hasHistoryPageCapacity(String deviceId) =>
      conestActive &&
      _historyCore.waitCapacity(
        _historyPageTimers.length,
        _historyPageTimers.values.where((id) => id == deviceId).length,
      ) > 0;

  // The vault alone cannot prove an intent is unsent. An interrupted
  // post-handoff write can leave a zero-attempt record on disk.
  void _trackPausedSaved(PendingAckDelivery entry, ChatMessage row) {
    final profile = _contactApprovalOwner;
    if (profile == null ||
        identity?.connectivity.syncSpeed != SyncSpeed.paused ||
        row.attachment != null ||
        row.replyToMessageId != null ||
        row.linkPreview != null ||
        row.poll != null ||
        row.groupFile != null ||
        row.editedAt != null ||
        row.deleted ||
        !row.outbound ||
        row.senderDeviceId != identity?.deviceId ||
        row.recipientDeviceId != row.senderDeviceId ||
        row.id.isEmpty ||
        row.id.length > 160) {
      return;
    }
    final target = _historyOwner(entry.targetDeviceId);
    if (target == null ||
        _contactByDeviceId(entry.targetDeviceId)?.accountId != target.account) {
      return;
    }
    final intents = _pausedSavedIntents ??= Expando<_PausedSavedIntent>();
    intents[entry] = (
      profile: profile,
      target: target,
      row: WeakReference(row),
    );
  }

  // The legacy reader decodes a version-2 object as a reply wrapper.
  // Never substitute text that could acquire a different body or metadata.
  bool _isPlainNote(Map<String, Object?> event, ChatMessage message) {
    final text = event['payload'];
    if (text is! String || text != message.body) return false;
    if (!text.trimLeft().startsWith('{')) return true;
    try {
      final object = jsonDecode(text);
      return object is Map && object['version'] != 2;
    } on FormatException {
      return false;
    }
  }

  /// Replace only the matching, still-paused text in its existing slot.
  /// The caller publishes this and the new local row in one snapshot.
  List<PendingAckDelivery>? _editedSavedIntents(
    ChatMessage original,
    List<ChatMessage> updated,
  ) {
    final proofs = _pausedSavedIntents;
    final me = identity;
    if (proofs == null ||
        _untrackedSentEncryptions != 0 ||
        me == null ||
        !conestActive ||
        me.connectivity.syncSpeed != SyncSpeed.paused ||
        !_ownSyncAllowsChat('saved') ||
        original.senderDeviceId != me.deviceId ||
        original.conversationId != _crypto.conversationIdFor(me.deviceId) ||
        _snapshot.conversations.any((c) => c.peerDeviceId == 'saved') ||
        _snapshot.conversations
                .where((c) => c.peerDeviceId == me.deviceId)
                .singleOrNull
                ?.kind !=
            ConversationKind.direct) {
      return null;
    }
    final row = updated.where((m) => m.id == original.id).singleOrNull;
    if (row == null) return null;
    final oldEvent = _sentEvent(me.deviceId, original);
    final newEvent = _sentEvent(me.deviceId, row);
    if (oldEvent == null ||
        newEvent == null ||
        !_isPlainNote(oldEvent, original) ||
        !_isPlainNote(newEvent, row)) {
      return null;
    }
    final previous = jsonEncode({
      'events': [oldEvent],
    });
    final replacement = jsonEncode({
      'events': [newEvent],
    });
    final pending = _snapshot.pendingAckDeliveries;
    final slots = <String, int>{};
    final ambiguous = <String>{};
    // Skip unrelated plaintext without decoding every pending message.
    // Reject a competing event even when its old body differs.
    final noteId = jsonEncode(original.id);
    bool conflicts(QueuedEnvelopePayload? payload) {
      if (payload == null) return true;
      final text = payload.plaintext;
      if (!text.contains(noteId)) return false;
      try {
        final bundle = jsonDecode(text);
        final events = bundle is Map ? bundle['events'] : null;
        return events is! List ||
            events.any(
              (event) =>
                  event is! Map ||
                  (event['type'] == 'sent' &&
                      event['chat'] == 'saved' &&
                      event['id'] == original.id),
            );
      } on FormatException {
        return true;
      }
    }

    bool sameNote(PendingAckDelivery entry) =>
        entry.kind == PendingAckKind.accountSync && conflicts(entry.payload);
    for (var i = 0; i < pending.length; i++) {
      final entry = pending[i];
      if (!sameNote(entry)) continue;
      if (slots.containsKey(entry.targetDeviceId)) {
        ambiguous.add(entry.targetDeviceId);
      }
      slots[entry.targetDeviceId] = i;
    }
    if (slots.isEmpty) return null;
    for (final entry in _sendingSync) {
      if (sameNote(entry)) ambiguous.add(entry.targetDeviceId);
    }
    for (final entry in _encryptingSent.entries) {
      if (conflicts(entry.key)) ambiguous.add(entry.value);
    }
    List<PendingAckDelivery>? changed;
    for (final slot in slots.entries) {
      final device = slot.key;
      final entry = pending[slot.value];
      final payload = entry.payload;
      final proof = proofs[entry];
      if (proof == null ||
          payload == null ||
          ambiguous.contains(device) ||
          !identical(proof.profile, _contactApprovalOwner) ||
          !identical(proof.row.target, original) ||
          proof.target != _historyOwner(device) ||
          _contactByDeviceId(device)?.accountId != me.accountId ||
          _activeSyncRetryEntries.contains(entry) ||
          (_recentControls[device]?.any((item) => sameNote(item.$1)) ??
              false) ||
          entry.requiresPeerUpdate ||
          entry.attempts != 0 ||
          entry.envelopeJson != null ||
          entry.lastAttemptedAt.microsecondsSinceEpoch != 0 ||
          payload.kind != 'account_sync' ||
          payload.plaintext != previous ||
          payload.messageId != entry.acknowledgedMessageId ||
          payload.conversationId != entry.conversationId ||
          payload.conversationId != _crypto.conversationIdFor(device)) {
        continue;
      }
      final nextProof = (
        profile: proof.profile,
        target: proof.target,
        row: WeakReference(row),
      );
      if (previous == replacement) {
        proofs[entry] = nextProof;
        continue;
      }
      final id = _randomId('sync');
      final fresh = PendingAckDelivery(
        targetDeviceId: device,
        acknowledgedMessageId: id,
        conversationId: entry.conversationId,
        kind: entry.kind,
        attempts: 0,
        lastAttemptedAt: entry.lastAttemptedAt,
        payload: QueuedEnvelopePayload(
          kind: payload.kind,
          messageId: id,
          conversationId: payload.conversationId,
          plaintext: replacement,
          createdAt: payload.createdAt,
        ),
      );
      (changed ??= pending.toList())[slot.value] = fresh;
      proofs[entry] = null;
      proofs[fresh] = nextProof;
    }
    return changed;
  }

  // Only the author's explicit deletion of the exact current row
  // withdraws an outstanding copy. A bare ID can belong to another chat.
  void _withdrawDeletedCopy(
    IdentityRecord owner,
    String chat,
    ChatMessage message, {
    required bool incoming,
  }) {
    if (_disposed ||
        message.outbound == incoming ||
        message.poll != null ||
        message.groupFile != null ||
        message.deleted ||
        message.senderDeviceId != (incoming ? chat : owner.deviceId) ||
        message.recipientDeviceId != (incoming ? owner.deviceId : chat) ||
        message.id.isEmpty ||
        message.conversationId != _crypto.conversationIdFor(chat) ||
        chat == 'saved') {
      return;
    }
    // A real direct chat named like the reserved Saved alias is ambiguous.
    if (chat == owner.deviceId &&
        _snapshot.conversations.any((c) => c.peerDeviceId == 'saved')) {
      return;
    }
    final targets = {
      for (final device in ownDevices)
        if (device.accountId == owner.accountId &&
            device.deviceId != owner.deviceId)
          device.deviceId: _crypto.conversationIdFor(device.deviceId),
    };
    if (targets.isEmpty) return;
    final conversation = _snapshot.conversations
        .where((c) => c.peerDeviceId == chat)
        .singleOrNull;
    if (conversation == null ||
        conversation.kind != ConversationKind.direct ||
        conversation.id != message.conversationId ||
        !identical(
          conversation.messages.where((m) => m.id == message.id).singleOrNull,
          message,
        )) {
      return;
    }
    String? encoded() {
      final event = incoming
          ? _receivedEvent(chat, message)
          : _sentEvent(chat, message);
      return event == null
          ? null
          : jsonEncode({
              'events': [event],
            });
    }

    late final expected = encoded();
    final type = incoming ? 'rx' : 'sent';
    bool matches(String target, QueuedEnvelopePayload payload) =>
        payload.kind == 'account_sync' &&
        targets[target] == payload.conversationId &&
        payload.plaintext.startsWith('{"events":[{"type":"$type",') &&
        payload.plaintext == expected;
    bool withdraw(PendingAckDelivery entry) {
      final payload = entry.payload;
      if (entry.kind != PendingAckKind.accountSync ||
          payload == null ||
          payload.messageId != entry.acknowledgedMessageId ||
          payload.conversationId != entry.conversationId ||
          !matches(entry.targetDeviceId, payload)) {
        return false;
      }
      _invalidateSyncEntry(entry);
      return true;
    }

    if (!incoming) {
      _encryptingSent.removeWhere(
        (payload, target) => matches(target, payload),
      );
    }
    for (final target in targets.keys) {
      _recentControls[target]?.removeWhere((item) => withdraw(item.$1));
    }
    final pending = _snapshot.pendingAckDeliveries;
    final kept = [
      for (final entry in pending)
        if (!withdraw(entry)) entry,
    ];
    if (kept.length != pending.length) {
      _snapshot = _snapshot.copyWith(pendingAckDeliveries: kept);
    }
  }

  // A metadata envelope is indivisible. Direct and Saved controls wait
  // when both categories are off. Group summaries additionally require
  // current authority. Group requests and waits use _currentHistoryIds.
  // This is a refusal check only: ID shape never grants access.
  static final _directHistoryId = RegExp(r'^dev-[0-9a-f]{20}$');
  static final _digestHash = RegExp(r'^[0-9a-f]{16}$');

  // Negotiated siblings can bind each request to a specific range. Treat
  // an old mixed digest as a set of subjects, never a grant for the entire
  // envelope when only one category remains enabled.
  HistoryMetadata? Function()? _metadataPlan(
    Map<String, dynamic> event,
    String peer,
  ) {
    final type = event['type'];
    final digest = type == 'digest';
    final chats = event['chats'];
    final profile = _contactApprovalOwner;
    final link = _taggedHistoryOwner(peer);
    if (link == null ||
        profile == null ||
        event.length != (type == 'history_wait' ? 3 : 2)) {
      return null;
    }
    var saved = 0;
    final subjects = <String>[];
    bool admit(Object? name) {
      if (name is! String || name.isEmpty || name.length > 170) return false;
      if (name == 'saved' || name == link.device) {
        saved++;
      } else {
        if (!name.startsWith('group:') && !_directHistoryId.hasMatch(name)) {
          return false;
        }
        subjects.add(name);
      }
      return true;
    }

    if (digest) {
      if (chats is! Map || chats.isEmpty ||
          chats.length > MessengerController._maxHistoryChats) {
        return null;
      }
      for (final row in chats.entries) {
        final summary = ChatDigest.fromJson(row.value);
        if (summary == null || summary.count < 1 || summary.count > 200 ||
            !_digestHash.hasMatch(summary.hash) || !admit(row.key)) {
          return null;
        }
      }
    } else {
      if (chats is! List || chats.isEmpty || chats.length > 32) return null;
      for (final item in chats) {
        if (item is! Map || !admit(item['chat'])) return null;
      }
    }

    return () {
      if (!identical(profile, _contactApprovalOwner) ||
          !_historyWindowPeer(peer) ||
          _taggedHistoryOwner(peer) != link ||
          !identical(profile, _contactApprovalOwner)) {
        return null;
      }
      final me = identity;
      if (me == null || me.deviceId != link.device) return null;
      final prefs = _effectiveHistoryLimits(me);
      final messages = prefs.allows(SyncCategory.messages);
      return HistoryMetadata.plan(
        chats: subjects.length,
        saved: saved,
        eligible: messages
            ? subjects.where((chat) => _canRequestHistory(chat, peer)).length
            : 0,
        messages: messages,
        notes: prefs.allows(SyncCategory.saved),
        digest: digest,
      );
    };
  }

  // This is a new summary, not an edit to a signed envelope. Replace the
  // exact pending row in place, keeping its age, retries and position.
  // Never reuse an envelope ID with a different body, allocate a second
  // queue slot, or turn a request or a multi-event bundle into a digest.
  _QueuedSyncReplacement? _narrowQueuedDigest(
    PendingAckDelivery previous,
    Map<String, dynamic> event,
    HistoryMetadata allowed,
  ) {
    final peer = previous.targetDeviceId;
    final owner = identity?.deviceId;
    final profile = _contactApprovalOwner;
    final rows = event['chats'];
    if (owner == null || profile == null || rows is! Map ||
        event['type'] != 'digest' || !allowed.project) {
      return null;
    }
    final kept = <String, Object>{};
    for (final row in rows.entries) {
      final chat = row.key as String;
      final saved = chat == 'saved' || chat == owner;
      final keep = saved ? allowed.saved : allowed.messages;
      if (!keep || !_canRequestHistory(saved ? 'saved' : chat, peer)) continue;
      kept[chat] = row.value as Object;
    }
    if (kept.isEmpty || kept.length >= rows.length) return null;
    final fresh = <String, dynamic>{'type': 'digest', 'chats': kept};
    final plan = _metadataPlan(fresh, peer);
    bool current() => plan?.call()?.complete == true;
    return _replaceQueuedSync(previous, fresh, current, profile);
  }

  // Only for a typed singleton already selected by the retry pass. A
  // second pass or a new edit may have retired the exact row meanwhile.
  _QueuedSyncReplacement? _replaceQueuedSync(
    PendingAckDelivery previous,
    Map<String, dynamic> fresh,
    bool Function() current,
    Object? profile,
  ) {
    final payload = previous.payload;
    final peer = previous.targetDeviceId;
    if (profile == null || previous.kind != PendingAckKind.accountSync ||
        payload == null || payload.kind != 'account_sync' ||
        payload.acknowledgedMessageId != null ||
        payload.messageId != previous.acknowledgedMessageId ||
        payload.conversationId != previous.conversationId ||
        previous.envelopeJson != null || _sendingSync.contains(previous) ||
        !current() || !identical(profile, _contactApprovalOwner) ||
        !_activeSyncRetryEntries.contains(previous)) {
      return null;
    }
    final pending = _snapshot.pendingAckDeliveries;
    final at = pending.indexWhere((row) => identical(row, previous));
    if (at < 0) return null;
    final id = _randomId('sync');
    final replacement = PendingAckDelivery(
      kind: previous.kind,
      targetDeviceId: peer,
      acknowledgedMessageId: id,
      conversationId: previous.conversationId,
      lastAttemptedAt: previous.lastAttemptedAt,
      attempts: previous.attempts,
      payload: QueuedEnvelopePayload(
        kind: payload.kind,
        messageId: id,
        conversationId: payload.conversationId,
        createdAt: payload.createdAt,
        plaintext: jsonEncode({'events': [fresh]}),
      ),
    );
    final next = List.of(pending, growable: false)..[at] = replacement;
    _invalidateSyncEntry(previous);
    _snapshot = _snapshot.copyWith(pendingAckDeliveries: next);
    _activeSyncRetryEntries.add(replacement);
    return (entry: replacement, event: fresh, current: current);
  }

  bool Function()? _historyMetadataGuard(
    Map<String, dynamic> event,
    String peer, {
    void Function(HistoryMetadata? Function())? onScopedDigest,
  }) {
    final type = event['type'];
    if (type != 'digest' && type != 'history_req' && type != 'history_wait') {
      return null;
    }
    if (_historyWindowPeer(peer) && _historyTagsAdvertised(peer)) {
      final plan = _metadataPlan(event, peer);
      if (plan == null) return _denyHistory;
      if (type == 'digest') onScopedDigest?.call(plan);
      return () => plan()?.complete == true;
    }
    if (type == 'history_wait') return null;
    final owner = identity?.deviceId;
    if (owner == null || event.length != 2) return null;
    final chats = event['chats'];
    var hasSaved = false;
    var hasDirect = false;
    List<String>? groups;
    bool admit(Object? id) {
      if (id is! String || id.length > 170) return false;
      final saved = id == 'saved' || id == owner;
      if (!saved && (id.length != 24 || !_directHistoryId.hasMatch(id))) {
        return false;
      }
      if (saved) {
        hasSaved = true;
      } else {
        hasDirect = true;
      }
      return true;
    }

    if (type == 'digest') {
      if (chats is! Map ||
          chats.isEmpty ||
          chats.length > MessengerController._maxHistoryChats) {
        return null;
      }
      // A digest is superseded as a whole. A mixed envelope must not
      // advertise a former group just because it also contains Saved.
      // Capture names once, then recheck authority at each handoff.
      for (final id in chats.keys) {
        if (id is String && id.startsWith('group:')) {
          (groups ??= []).add(id);
        }
      }
      if (groups == null) {
        for (final entry in chats.entries) {
          final digest = ChatDigest.fromJson(entry.value);
          if (digest == null ||
              digest.count < 1 ||
              digest.count > 200 ||
              !_digestHash.hasMatch(digest.hash) ||
              !admit(entry.key)) {
            return null;
          }
        }
      }
    } else {
      // Up to eight waits resume together. An ordinary ask has one chat.
      if (chats is! List || chats.isEmpty || chats.length > 8) return null;
      final seen = <String>{};
      for (final request in chats) {
        if (request is! Map || !admit(request['chat'])) return null;
        if (!seen.add(request['chat'] as String)) return null;
        final tagged = request.containsKey('rid');
        if (tagged && !_validHistoryTag(request['rid'])) return null;
        if (!_validHistoryWindow(peer, request)) return _denyHistory;
        final fields = (tagged ? 2 : 1) + (request.containsKey('windowDays') ? 1 : 0);
        if (request.length == fields) continue;
        final cursor = request['cursor'];
        if (request.length != fields + 1 || cursor is! Map) return null;
        final at = cursor['at'];
        final id = cursor['id'];
        if (at is! String ||
            at.length > 64 ||
            DateTime.tryParse(at) == null ||
            cursor.length != (id == null ? 1 : 2) ||
            (id != null && (id is! String || id.length > 160))) {
          return null;
        }
      }
    }
    final profile = _contactApprovalOwner;
    return () {
      final current = identity;
      if (_disposed ||
          profile == null ||
          !identical(profile, _contactApprovalOwner) ||
          current == null ||
          current.deviceId != owner ||
          (_historyWindowPeer(peer) && _historyTagsAdvertised(peer))) {
        return false;
      }
      if (groups != null) {
        return groups.every((chat) => _ownSyncAllowsHistory(chat, peer: peer));
      }
      final prefs = current.connectivity.ownDeviceSync;
      return (hasDirect && prefs.allows(SyncCategory.messages)) ||
          (hasSaved && prefs.allows(SyncCategory.saved));
    };
  }

  // The queued cursor is an output cursor. It cannot safely be used to
  // regenerate the page. Hold a stale page for normal expiry instead.
  bool Function()? _queuedHistoryGuard(
    Map<String, dynamic>? event,
    _HistoryRetryIndex index,
    String peer,
  ) {
    if (event?['type'] != 'history_page') return null;
    final chat = event!['chat'];
    final rows = event['messages'];
    if (rows == null || (rows is List && rows.isEmpty)) return null;
    if (chat is! String || chat.isEmpty) return _denyHistory;
    final group = chat.startsWith('group:');
    if (group && !_allowDelegatedHistory(chat, peer: peer)) return _denyHistory;
    final held = _historyMessages(chat);
    final queued = _HistoryRetryIndex.decode(rows);
    if (held == null || queued == null) return _denyHistory;
    final positions = index.positions(chat, held, queued.keys);
    if (positions == null) return _denyHistory;
    final checks = <_HistoryRowCheck>[];
    DateTime? oldest;
    for (final entry in queued.entries) {
      final offset = positions[entry.key];
      if (offset == null || offset < 0 || offset >= held.length) {
        return _denyHistory;
      }
      final message = held[offset];
      if (!_HistoryRowCheck.matches(message, entry.value, group: group)) {
        return _denyHistory;
      }
      checks.add(_HistoryRowCheck(offset, message, group: group));
      if (oldest == null || message.createdAt.isBefore(oldest)) {
        oldest = message.createdAt;
      }
    }

    final source = WeakReference(held);
    final length = held.length;
    final first = oldest;
    final owner = identity?.deviceId;
    var contacts = WeakReference(_snapshot.contacts);
    var conversations = WeakReference(_snapshot.conversations);
    return () {
      final current = source.target;
      var window = _historyPairWindow(chat, event['windowDays']);
      final sampled = first != null && window != null ? _now() : null;
      if (sampled != null) window = _historyPairWindow(chat, event['windowDays']);
      if (current == null ||
          current.length != length ||
          identity?.deviceId != owner ||
          (group && !_allowDelegatedHistory(chat, peer: peer)) ||
          (first != null && window != null && sampled != null && sampled.difference(first) >= window)) {
        return false;
      }
      // The vault replaces these lists on mutation. Avoid another contact
      // and conversation search for every frame on a slow carrier.
      if (!identical(contacts.target, _snapshot.contacts) ||
          !identical(conversations.target, _snapshot.conversations)) {
        if (!identical(_historyMessages(chat), current)) return false;
        contacts = WeakReference(_snapshot.contacts);
        conversations = WeakReference(_snapshot.conversations);
      }
      for (final check in checks) {
        if (!check.current(current)) return false;
      }
      return true;
    };
  }

  static bool _denyHistory() => false;

  /// Rebuild a delayed page from its input cursor. Only the next page and
  /// one lookahead row are needed, even for a long Saved conversation.
  ({Map<String, Object?> event, _PageReservation reservation})?
  _currentHistoryPage(
    Map<String, Object?> request,
    ConversationRecord? record,
    DateTime now, {
    _PageReservation? reserved,
  }) {
    final chat = request['chat'] as String;
    final cursor = request['cursor'];
    final before = cursor is Map ? DateTime.parse(cursor['at'] as String) : null;
    final beforeId = cursor is Map ? cursor['id'] as String? ?? '' : '';
    final window = _historyPairWindow(chat, request['windowDays']);
    final oldest = window == null ? null : now.subtract(window);
    final limit = MessengerController.historyPageMessages;
    Iterable<ChatMessage> scan() {
      // Short and sparse histories often fit without any pruning.
      final firstPage = SplayTreeSet<ChatMessage>(
        MessengerController._historyOrder,
      );
      final candidates = <ChatMessage>[];
      messages:
      for (final message in record!.messages) {
        if (message.groupFile != null ||
            message.poll != null ||
            message.deleted ||
            message.legacyTransferControl ||
            (oldest != null && !message.createdAt.isAfter(oldest)) ||
            (before != null &&
                (message.createdAt.isAfter(before) ||
                    (message.createdAt.isAtSameMomentAs(before) &&
                        message.id.compareTo(beforeId) >= 0)))) {
          continue;
        }
        if (candidates.isEmpty) {
          firstPage.add(message);
          if (firstPage.length > limit + 1) {
            // Once pruning starts, keep a fixed number of rows, oldest
            // first. Later arrivals no longer allocate a tree node each.
            firstPage.remove(firstPage.last);
            candidates.addAll(firstPage.toList(growable: false).reversed);
            firstPage.clear();
          }
          continue;
        }
        final tail = MessengerController._historyOrder(
          message,
          candidates.first,
        );
        if (tail >= 0) continue;

        // The deployed comparator is newest first. Search in reverse and
        // keep the first occurrence of every (timestamp, id) pair.
        var low = 1;
        var high = candidates.length;
        if (MessengerController._historyOrder(message, candidates.last) < 0) {
          low = high;
        }
        while (low < high) {
          final middle = (low + high) >> 1;
          final order = MessengerController._historyOrder(
            message,
            candidates[middle],
          );
          if (order == 0) continue messages;
          if (order < 0) {
            low = middle + 1;
          } else {
            high = middle;
          }
        }
        candidates.removeAt(0);
        candidates.insert(low - 1, message);
      }
      return candidates.isEmpty ? firstPage : candidates.reversed;
    }

    final candidates = record == null
        ? const <ChatMessage>[]
        : _historyTimes.select(
                record.messages,
                immutable: _hasImmutableHistory(record),
                limit: limit + 1,
                distinct: true,
                oldest: oldest?.microsecondsSinceEpoch,
                before: before?.microsecondsSinceEpoch,
                beforeId: beforeId,
              ) ??
              scan();

    final page = <String>[];
    final skipped = <(int, String)>{};
    final budget = HistoryPageBudget(reservedBytes: reserved?.bytes);
    var considered = 0;
    ChatMessage? last;
    Map<String, Object?> eventFor(String? at, String id, bool more) => {
      'type': 'history_page',
      'rid': ?request['rid'],
      'windowDays': ?request['windowDays'],
      'chat': chat,
      'messages': const <String>[],
      'more': more,
      if (at != null) 'cursor': {'at': at, 'id': id},
    };

    // During a delayed rebuild, encode the fixed fields just once. UTC
    // timestamps are ASCII. The id still needs JSON escaping, so exclude
    // its two quotes here. A final full header check guards the handoff.
    late final fixed = utf8.encode(jsonEncode(eventFor('', '', true))).length - 2;
    int headerBytes(ChatMessage message, bool more) =>
        fixed +
        message.createdAt.toUtc().toIso8601String().length +
        utf8.encode(jsonEncode(message.id)).length +
        (more ? 0 : 1);

    for (final message in candidates.take(limit)) {
      final encoded = ConversationJson.sync(message);
      final json = encoded.json;
      // The portable policy needs no escaped copy of an over-limit row.
      final quoted = json.length > budget.remainingCharacters
          ? 0
          : encoded.quotedBytes ?? utf8.encode(jsonEncode(json)).length;
      late final key = (message.createdAt.microsecondsSinceEpoch, message.id);
      final action = budget.consider(
        characters: json.length,
        quotedBytes: quoted,
        headerBytes: reserved == null
            ? 0
            : headerBytes(message, considered + 1 < candidates.length),
        previouslySkipped: reserved != null &&
            reserved.skipped.isNotEmpty &&
            reserved.skipped.contains(key),
      );
      if (action == HistoryRowAction.stop) break;
      if (action == HistoryRowAction.skip) {
        skipped.add(key);
      } else {
        page.add(json);
      }
      last = message;
      considered++;
    }
    if (reserved != null && last == null && candidates.isNotEmpty) return null;
    final event = eventFor(
      last?.createdAt.toUtc().toIso8601String(),
      last?.id ?? '',
      considered < candidates.length,
    );
    final bytes = utf8.encode(jsonEncode(event)).length + budget.payloadBytes;
    if (reserved != null && bytes > reserved.bytes) return null;
    event['messages'] = page;
    return (
      event: event,
      reservation: (bytes: bytes, skipped: skipped, absent: record == null),
    );
  }

  void _sendHistoryPageLater(
    ContactRecord sender,
    String chat,
    Map<String, Object?> request,
    _PageReservation reservation,
    Duration wait,
  ) {
    final me = identity!;
    final cert = accountDevices?.deviceFor(sender.deviceId);
    final accountId = me.accountId;
    final deviceId = me.deviceId;
    final accountKey = me.accountKeyPublicBase64;
    late final Timer timer;
    timer = (historyPageTimerForTesting ?? Timer.new)(wait, () {
      if (_historyPageTimers.remove(timer) != sender.deviceId) return;
      final current = identity;
      final contact = _contactByDeviceId(sender.deviceId);
      final devices = accountDevices;
      final currentCert = devices?.deviceFor(sender.deviceId);
      if (_disposed || current == null || current.accountId != accountId ||
          current.deviceId != deviceId || current.accountKeyPublicBase64 != accountKey ||
          contact == null || !contact.ownDevice || !contact.canSendOutbound ||
          !MessengerController._sameKeys(contact, sender) || isOwnDeviceUnconfirmed(contact) ||
          cert == null || currentCert == null ||
          devices!.revoked.containsKey(sender.deviceId) ||
          !currentCert.linkedAt.isAtSameMomentAs(cert.linkedAt) ||
          currentCert.encryptionKeyBase64 != cert.encryptionKeyBase64 ||
          currentCert.signingKeyBase64 != cert.signingKeyBase64 ||
          !_ownSyncAllowsHistory(chat, peer: sender.deviceId)) {
        return;
      }
      final record = _historyRecord(chat);
      if (record == null && !reservation.absent) return;
      // The slot and pacer turn were charged at admission. Queue without
      // awaiting, re-reserving or advancing the cursor on refusal.
      final page = _historySyncPermission.allowed
          ? _currentHistoryPage(
              request,
              record,
              _now().toUtc(),
              reserved: reservation,
            )
          : null;
      _syncToOwnDevices(
        page?.event ?? {
          'type': 'history_wait',
          'chats': [request],
          'seconds': 300,
        },
        only: sender.deviceId,
      );
    });
    _historyPageTimers[timer] = sender.deviceId;
  }

  /// Keep the signed device list as the authorization snapshot. If it
  /// changes during a read or a send, the next request must qualify again.
  bool _mayContinueOwnFile(
    ContactRecord requester,
    Map<String, Object?>? authorizedList,
  ) =>
      !_disposed &&
      conestActive &&
      authorizedList != null &&
      identical(identity?.accountDeviceList, authorizedList) &&
      !isOwnDeviceUnconfirmed(requester) &&
      _fileSyncPermission.allowed &&
      !_disposed &&
      conestActive &&
      identical(identity?.accountDeviceList, authorizedList);

  // The pending list holds only the fields needed to retry one request.
  // Never occupy the inbound handler while waiting for the device's turn.
  void _deferOwnBlock(
    String key,
    ContactRecord requester,
    Map<String, dynamic> payload,
    _OwnServeTurn turn,
    Duration wait,
  ) {
    final deviceId = requester.deviceId;
    final profile = _contactApprovalOwner;
    final roster = identity?.accountDeviceList;
    if (_disposed || !conestActive || profile == null || roster == null ||
        _ownServeTimers.containsKey(key) ||
        _historyCore.waitCapacity(
          _ownServeTimers.length,
          _ownServeTimers.values.where((e) => e.turn.deviceId == deviceId).length,
        ) == 0) {
      return;
    }
    bool authorized() =>
        !_disposed &&
        conestActive &&
        identical(profile, _contactApprovalOwner) &&
        identical(roster, identity?.accountDeviceList);
    final request = <String, dynamic>{
      'attachmentId': payload['attachmentId'],
      'index': payload['index'],
      if (payload['senderIrohBinaryVersion'] case final int version)
        'senderIrohBinaryVersion': version,
      if (payload['maxIrohBytes'] case final int limit) 'maxIrohBytes': limit,
    };
    late final Timer timer;
    timer = (ownServeTimerForTesting ?? Timer.new)(wait, () {
      if (!identical(_ownServeTimers[key]?.timer, timer)) return;
      _ownServeTimers.remove(key);
      turn.deferred = false;
      final current = _contactByDeviceId(deviceId);
      if (!authorized() ||
          current == null ||
          !current.ownDevice ||
          !MessengerController._sameKeys(current, requester)) {
        turn.finish();
        return;
      }
      unawaited(
        _handleAttachmentChunkRequest(
          current,
          request,
          reserved: turn,
        ).catchError((Object error) {
          appendDebugLog('Deferred own-device block failed: $error');
        }),
      );
    });
    if (!authorized()) {
      timer.cancel();
      return;
    }
    turn.deferred = true;
    _ownServeTimers[key] = (timer: timer, turn: turn);
  }

  // Leaving Conest retires outstanding work. Switching modes cannot
  // refund blocks already handed to a transport or reset today's quota.
  void _suspendOwnServing() {
    _cancelPacedPages();
    _cancelHistoryPages();
    _suspendHistoryRecovery();
    _cancelContactWakes();
    _clearOwnServing(keepPacing: true);
  }

  /// Invalidate cached handles and pending turns at the same time.
  void _clearOwnServing({
    String? deviceId,
    String? attachmentId,
    List<Future<void>>? retiring,
    bool keepPacing = false,
  }) {
    // Remove all matching timers before calling out to a clock or a
    // quota refund. Undo the latest reservations first so an untouched
    // earlier turn can still recognize its exact pacing boundary.
    final cancelled = <({Timer timer, _OwnServeTurn turn})>[];
    _ownServeTimers.removeWhere((_, entry) {
      final turn = entry.turn;
      if (deviceId != null && turn.deviceId != deviceId) return false;
      if (attachmentId != null && turn._file.id != attachmentId) return false;
      cancelled.add(entry);
      return true;
    });
    for (final entry in cancelled.reversed) {
      entry.timer.cancel();
      entry.turn.deferred = false;
      entry.turn.finish();
    }
    _ownServing.removeWhere((key, state) {
      if (deviceId != null && state.peerDeviceId != deviceId) return false;
      if (attachmentId != null && state.descriptor.id != attachmentId) return false;
      _ownServingCheckedAt.remove(key);
      final closed = state.closeFile();
      if (retiring == null) {
        unawaited(closed);
      } else {
        retiring.add(closed);
      }
      return true;
    });
    // Removing one file must leave other files' reservations intact.
    if (attachmentId != null || keepPacing) return;
    if (deviceId == null) {
      _ownServeGate.clear();
    } else {
      _ownServeGate.forget(deviceId);
    }
  }

  @visibleForTesting
  int get ownServeTimerCountForTesting => _ownServeTimers.length;

  @visibleForTesting
  DateTime? ownServeBusyUntilForTesting(String deviceId) =>
      _ownServeGate.busyUntil(deviceId);

  @visibleForTesting
  Future<void> serveOwnBlockForTesting(
    String requesterDeviceId,
    Map<String, dynamic> payload,
  ) async {
    final requester = _contactByDeviceId(requesterDeviceId);
    if (requester != null) {
      await _handleAttachmentChunkRequest(requester, payload);
    }
  }

  /// Whether live sync events are held, not sent (sync is paused).
  bool get _liveSyncHeld =>
      ownDeviceSyncPolicy.permitFor(SyncTraffic.live, _syncConditions).hold;

  _FileCompletion? _fileCompletion(ChatMessage message) {
    final file = message.attachment;
    return file == null ? null : (id: file.id, hash: file.fileHashBase64);
  }

  ReceiptUpdate _planLinkedReceipt(
    LinkedReceipt event,
    String chat,
    ChatMessage message,
    _FileCompletion? proof, {
    ContactRecord? sender,
  }) => LinkedReceiptPolicy.decide(
    event,
    message.state.index,
    outbound: message.outbound,
    deleted: message.deleted,
    exact: proof == _fileCompletion(message),
    completion: proof != null,
    localOrigin: message.senderDeviceId == identity?.deviceId,
    siblingOrigin: message.senderDeviceId == sender?.deviceId,
    recipient: message.recipientDeviceId == chat,
    shared: proof != null && _ownSyncAllowsChat(chat),
    transferring: proof != null && _outboundAttachments.containsKey(proof.id),
  );

  /// Only the device which received attachment_complete from the contact
  /// tells its siblings. A later read carries the same evidence in case it
  /// replaces a queued delivery or arrives before the sent copy.
  void _syncConfirmedFile(String chat, String id, AttachmentDescriptor file) {
    final message = _messageById(chat, id);
    if (message == null) return;
    final proof = (id: file.id, hash: file.fileHashBase64);
    final action = _planLinkedReceipt(
      LinkedReceipt.announce, chat, message, proof,
    );
    if (action != ReceiptUpdate.announce) return;
    _syncToOwnDevices({
      'type': 'state',
      'chat': chat,
      'id': id,
      'state': message.state.name,
      'attachmentComplete': {'id': proof.id, 'sha256': proof.hash},
    });
  }

  bool _applyLinkedReceipt(
    ContactRecord sender,
    String chat,
    ChatMessage message,
    DeliveryState receipt,
    _FileCompletion? proof,
  ) {
    final event = switch (receipt) {
      DeliveryState.delivered => LinkedReceipt.delivered,
      DeliveryState.read => LinkedReceipt.read,
      _ => null,
    };
    if (event == null) return false;
    final update = _planLinkedReceipt(
      event, chat, message, proof, sender: sender,
    );
    if (update == ReceiptUpdate.deliver ||
        update == ReceiptUpdate.deliverAndRead) {
      _updateMessageState(chat, message.id, DeliveryState.delivered);
    }
    if (update == ReceiptUpdate.read || update == ReceiptUpdate.deliverAndRead) {
      _markMessagesReadThroughMessage(chat, message.id);
      return true;
    }
    return update == ReceiptUpdate.deliver;
  }

  bool get _syncContactsAllowed =>
      identity?.connectivity.ownDeviceSync.allows(SyncCategory.contacts) == true;

  bool get _syncMessagesAllowed =>
      identity?.connectivity.ownDeviceSync.allows(SyncCategory.messages) == true;

  // Retry copies reuse their immutable payload. Keep only its decoded slot
  // while that payload is live, never a body or an authorization decision.
  static final _deliverySlots = Expando<SyncQueueSlot>();
  static final _receivedSingletons = Expando<bool>();

  bool _isReceivedSingleton(PendingAckDelivery entry) {
    final payload = entry.payload;
    if (payload == null) return false;
    const head = '{"events":[{"type":"';
    final text = payload.plaintext;
    if (text.startsWith(head) && !text.startsWith('${head}rx"')) return false;
    // Imported payloads can wrap several events or contain an unrelated
    // nested rx field. Only a singleton can be retired under the rx limit.
    return _receivedSingletons[payload] ??=
        MessengerController._queuedSyncEvent(entry)?['type'] == 'rx';
  }

  bool _enqueueReplayedControl(PendingAckDelivery entry) {
    if (entry.kind == PendingAckKind.accountSync && _isReceivedSingleton(entry)) {
      return _enqueueReceived(entry, replay: true);
    }
    _enqueuePendingAckDelivery(entry);
    return true;
  }

  bool _enqueueReceived(PendingAckDelivery entry, {bool replay = false}) {
    final payload = entry.payload!;
    final original = _snapshot.pendingAckDeliveries;
    final queued = <PendingAckDelivery>[];
    var before = -1;
    for (var i = 0; i < original.length; i++) {
      final row = original[i];
      if (row.targetDeviceId != entry.targetDeviceId ||
          row.kind != PendingAckKind.accountSync) {
        continue;
      }
      if (replay && row.acknowledgedMessageId == entry.acknowledgedMessageId) {
        return false;
      }
      if (!_isReceivedSingleton(row)) continue;
      if (replay && before < 0 &&
          !row.payload!.createdAt.isBefore(payload.createdAt)) {
        before = i;
      }
      queued.add(row);
    }
    final keep = SyncOutbox.keepReceived(
      count: queued.length,
      incoming: payload.plaintext.length,
      capacity: MessengerController.maxQueuedReceived,
      characters: MessengerController._maxQueuedReceivedChars,
      lengthAt: (i) => queued[i].payload!.plaintext.length,
      replay: replay,
    );
    if (keep == null) return false;
    if (keep < queued.length) {
      _retireSyncRows(
        original,
        Set<PendingAckDelivery>.identity()
          ..addAll(queued.take(queued.length - keep)),
      );
    }
    // Keep the payload as a weak key so retries never reparse its body.
    _receivedSingletons[payload] = true;
    _enqueuePendingAckDelivery(entry);
    if (before >= 0) {
      // Replays neither evict nor replace a pending row. Restore the old
      // position after enrollment in the live retry pass, so a later
      // admission cannot displace a newer message in favor of a replay.
      _snapshot = _snapshot.copyWith(
        pendingAckDeliveries: List.of(original)..insert(before, entry),
      );
    }
    return true;
  }

  SyncQueueSlot _deliverySlot(PendingAckDelivery entry) {
    final payload = entry.payload;
    if (payload == null) return SyncOutbox.slot(null);
    final text = payload.plaintext;
    // Sent and received message bodies can be large. They already have
    // the same priority and unique slot as opaque historical deliveries.
    if (text.startsWith('{"events":[{"type":"sent",') ||
        text.startsWith('{"events":[{"type":"rx",')) {
      return SyncOutbox.slot(null);
    }
    final cached = _deliverySlots[payload];
    if (cached != null) return cached;
    Map<String, dynamic>? single;
    MessengerController._queuedSyncEvent(entry, onSingle: (row) => single = row);
    return _deliverySlots[payload] = SyncOutbox.slot(single);
  }

  void _makeSyncRoom(String peer, SyncQueueKey? key, {bool enforceLimit = true}) {
    // Current writers always start with the event type. Avoid decoding
    // unrelated bodies, but still inspect older noncanonical wrappers.
    const head = '{"events":[{"type":"';
    final prefix = key == null ? null : '$head${key.type}"';
    bool candidate(PendingAckDelivery row) {
      final text = row.payload?.plaintext;
      return prefix != null &&
          text != null &&
          (!text.startsWith(head) || text.startsWith(prefix));
    }

    if (key != null) {
      // A session reset can replay controls after a successful handoff.
      _recentControls[peer]?.removeWhere((item) =>
          item.$1.kind == PendingAckKind.accountSync &&
          candidate(item.$1) &&
          _deliverySlot(item.$1).key == key);
    }
    final original = _snapshot.pendingAckDeliveries;
    const capacity = MessengerController._maxQueuedSyncEvents;
    final full = enforceLimit && original.length >= capacity;
    if (!full && key == null) return;
    final positions = <int>[];
    Set<PendingAckDelivery>? retired;
    void retire(PendingAckDelivery entry) {
      (retired ??= Set.identity()).add(entry);
    }

    for (var i = 0; i < original.length; i++) {
      final row = original[i];
      if (row.targetDeviceId != peer || row.kind != PendingAckKind.accountSync) {
        continue;
      }
      if (key != null && candidate(row) && _deliverySlot(row).key == key) {
        retire(row);
      } else if (full) {
        positions.add(i);
      }
    }
    // A large queue shared by several peers need not decode a single
    // envelope when this peer still has a free slot.
    if (positions.length >= capacity) {
      final remove = SyncOutbox.retire(
        positions,
        capacity,
        priority: (i) => _deliverySlot(original[i]).priority,
        createdAt: (i) {
          final row = original[i];
          return (row.payload?.createdAt ?? row.lastAttemptedAt).microsecondsSinceEpoch;
        },
      );
      for (final i in remove) {
        retire(original[i]);
      }
    }
    final dropped = retired;
    if (dropped != null) _retireSyncRows(original, dropped);
  }

  void _retireSyncRows(
    List<PendingAckDelivery> original,
    Set<PendingAckDelivery> dropped,
  ) {
    for (final row in dropped) {
      _invalidateSyncEntry(row);
      _receiptDiagnostics?.clear(MessengerController._receiptKey(row));
    }
    _snapshot = _snapshot.copyWith(
      pendingAckDeliveries: [
        for (final row in original)
          if (!dropped.contains(row)) row,
      ],
    );
  }

  /// Tells this account's other devices [event] (queued until each gets
  /// it). A newer read position or receipt replaces a queued one for the
  /// same chat or message.
  void _syncToOwnDevices(
    Map<String, Object?> event, {
    ChatMessage? pausedNote,
    _SettingsPublication? publication,
    _DeferredReply? deferred,
    SavedHistoryRequest? manual,
    String? only,
    bool Function(ContactRecord device)? to,
  }) {
    if (!conestActive || !_syncContentAllowed(event, peer: only)) return;
    // Unconfirmed devices get theirs queued, not sent (until confirmed).
    final owner = _directInboxOwner;
    final devices = ownDevices.where(
      (device) =>
          device.canSendOutbound &&
          (only == null || device.deviceId == only) &&
          (to == null || to(device)),
    );
    if (devices.isEmpty) return;
    // A history refusal lets a peer stop asking while we are paused.
    final held = publication != null ||
        (_liveSyncHeld && event['type'] != 'history_wait');
    if (manual != null && (held || !manual._inScope)) return;
    final plaintext = jsonEncode({
      'events': [event],
    });
    final key = SyncOutbox.slot(event).key;
    final outbox = SyncOutbox.plan(event['type']);
    final telegramChoice = event['type'] == 'tgx'
        ? telegram.guardBridgeEvent(event)
        : null;
    for (final device in devices) {
      if (!identical(owner, _directInboxOwner) ||
          (publication != null && !_currentPublication(publication))) {
        return;
      }
      final peer = device.deviceId;
      // Supersede stale work now. Evict unrelated rows only when the
      // new entry actually joins the queue, after successful encryption.
      if (key != null) _makeSyncRoom(peer, key, enforceLimit: false);
      // A newer event can race the first encryption, before a queued row
      // exists to invalidate. Keep a distinct turn through final handoff.
      final flights = key == null ? null : _coalescingSync.putIfAbsent(peer, () => {});
      final full = flights != null &&
          flights.length >= MessengerController._maxQueuedSyncEvents &&
          !flights.containsKey(key);
      final token = key != null && !full ? Object() : null;
      if (token != null) flights![key!] = token;
      final certificate = token == null ? null : accountDevices?.deviceFor(peer);
      final link = certificate == null ? null : _HistoryLink(certificate);
      bool current() => identical(owner, _directInboxOwner) &&
          (telegramChoice?.call() ?? true) &&
          (token == null ||
              (identical(_coalescingSync[peer]?[key], token) &&
                  (link == null || link.matches(accountDevices?.deviceFor(peer)))));
      void release() {
        if (token == null || !identical(_coalescingSync[peer]?[key], token)) return;
        flights!.remove(key);
        if (flights.isEmpty) _coalescingSync.remove(peer);
      }

      final payload = QueuedEnvelopePayload(
        kind: 'account_sync',
        messageId: _randomId('sync'),
        conversationId: _crypto.conversationIdFor(peer),
        plaintext: plaintext,
        createdAt: _now().toUtc(),
      );
      final unconfirmed = isOwnDeviceUnconfirmed(device);
      if (!current()) {
        release();
        continue;
      }
      if (manual != null && (unconfirmed || !manual._inScope)) {
        release();
        return;
      }
      // When all encryption slots are busy, leave this row to the
      // regular retry pass. A paused or unconfirmed link keeps its policy.
      if (held || full || unconfirmed) {
        release();
        if (unconfirmed ? outbox.dropUnconfirmed : held && outbox.dropPaused) {
          continue;
        }
        final entry = PendingAckDelivery(
          targetDeviceId: peer,
          acknowledgedMessageId: payload.messageId,
          conversationId: payload.conversationId,
          kind: PendingAckKind.accountSync,
          lastAttemptedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          attempts: 0,
          payload: payload,
        );
        if (publication != null) {
          if (!_currentPublication(publication)) return;
          publication.ids.add(payload.messageId);
        }
        if (_snapshot.pendingAckDeliveries.length >= MessengerController._maxQueuedSyncEvents) {
          _makeSyncRoom(peer, null);
        }
        _enqueuePendingAckDelivery(entry);
        if (held && !unconfirmed && pausedNote != null) {
          _trackPausedSaved(entry, pausedNote);
        }
        continue;
      }
      final request = event['type'] == 'history_req';
      if (request) _outgoingHistoryRequests++;
      final delivery = _enqueueAndDeliverEnvelope(
        contact: device,
        payload: payload,
        kind: PendingAckKind.accountSync,
        syncSent: event['type'] == 'sent',
        editCurrent: token == null && telegramChoice == null ? null : current,
        telegramTurn: event['type'] == 'tgx' ? _telegramBridgeTurn : null,
        deferred: deferred,
        manual: manual,
      ).catchError((Object _) {});
      if (request || token != null) {
        unawaited(delivery.whenComplete(() {
          if (request) _outgoingHistoryRequests--;
          release();
        }));
      } else {
        unawaited(delivery);
      }
    }
  }

  /// Current writers use one event. Older plaintext batches stay intact,
  /// including their original delivery id. Never send just because the
  /// first event is allowed, even during a ratchet replay. A grant, debit,
  /// consent epoch or expiring reply belongs to a single typed row and
  /// cannot be applied to an entire batch.
  bool Function() _mixedSyncGuard(List<dynamic> events, String peer) {
    if (events.isEmpty || events.length > MessengerController._maxSyncEvents) {
      return _denyHistory;
    }
    final checks = <bool Function()>[];
    final owner = _directInboxOwner;
    for (final event in events) {
      if (event is! Map<String, dynamic>) return _denyHistory;
      switch (event['type']) {
        case 'read':
        case 'seen':
        case 'state':
        case 'sent':
        case 'rx':
        case 'group_state':
        case 'group_message':
        case 'have':
        case 'have_q':
        case 'history_req':
        case 'digest':
          final metadata = _historyMetadataGuard(event, peer);
          checks.add(() =>
              _syncRetryAllowed(event, peer) && metadata?.call() != false);
        default:
          return _denyHistory;
      }
    }
    return () {
      for (final current in checks) {
        if (!current()) return false;
      }
      return !_disposed && identical(owner, _directInboxOwner);
    };
  }

  /// Direct and Saved content includes captions and attachment details.
  /// Controls retain their own rules.
  bool _syncContentAllowed(Map<String, Object?>? event, {String? peer}) {
    if (event == null) return _vaultStore.canReplayOpaqueSync;
    if (!_currentHistoryIds(peer, event)) return false;
    if (event['type'] == _contactPull || event['type'] == _contactPage) {
      return peer != null && event['to'] == peer && _currentRepair(event);
    }
    final kind = event['type'];
    if (kind == 'settings') {
      return identical(event, _projectSharedSettings(event));
    }
    if (kind == 'reach') return _syncContactsAllowed;
    if (kind == 'tgx') {
      return conestActive && telegram.bridgeEventAllowed(event);
    }
    if (kind == 'have' || kind == 'have_q') {
      final id = event['id'];
      if (id is! String) return false;
      if (kind == 'have') return _ownFileAdvertisementAllowed(id);
      final active = _inboundAttachments[id];
      return active != null && _ownTransferAllowed(active);
    }
    final chat = event['chat'];
    if (kind == 'sent') {
      final me = identity;
      final id = event['id'];
      if (me != null && id is String &&
          (chat == 'saved' || chat == me.deviceId || (peer != null && chat == peer)) &&
          _vaultStore.suppressSaved(me, id)) {
        return false;
      }
    }
    if (chat is! String) return true;
    if (peer != null) {
      final type = event['type'];
      if (type == 'group_message' || type == 'group_state' || type == 'gtx') {
        final group = _groupById(chat);
        final me = identity;
        if (group == null || me == null) return false;
        if (type == 'gtx') {
          return group.mirroredVia == peer &&
              _allowDelegatedHistory('group:$chat', peer: peer);
        }
        if (!group.hasActiveMember(me.deviceId) ||
            !_allowGroupMirror(group, peer)) {
          return false;
        }
      }
    }
    return switch (event['type']) {
      // A raw destination id is interpreted as Saved by the receiver.
      'sent' when chat == peer => _ownSyncAllowsChat('saved'),
      'sent' || 'rx' => _ownSyncAllowsChat(chat),
      'state' when event['attachmentComplete'] != null => _ownSyncAllowsChat(
        chat,
      ),
      'history_page' => _ownSyncAllowsHistory(chat, peer: peer),
      'group_message' => _syncMessagesAllowed,
      _ => true,
    };
  }

  /// Recheck a queued history transfer at retry time. Live updates remain
  /// eligible when only background or battery limits hold bulk work.
  bool _syncRetryAllowed(Map<String, Object?>? event, String peer) =>
      conestActive &&
      !_liveSyncHeld &&
      _syncTrafficAllowed(event?['type']) &&
      _syncContentAllowed(event, peer: peer);

  bool _syncTrafficAllowed(Object? type) =>
      switch (SyncOutbox.plan(type).traffic) {
        SyncTraffic.bulk => _historySyncPermission.allowed,
        SyncTraffic.files => _fileSyncPermission.allowed,
        SyncTraffic.live => true,
      };

  SyncSpeedSelection get syncSpeedSelection => SyncSpeedSelection._(this);

  /// Whether the fast sync the user confirmed still counts.
  bool get _fastSyncConfirmedNow {
    final consent = _fastSyncConsent;
    if (consent == null) return false;
    final now = _now();
    if (!identical(consent, _fastSyncConsent)) return false;
    if (consent.current(now, OwnDeviceSyncPolicy.fastConfirmationLasts)) {
      return true;
    }
    _fastSyncConsent = null;
    return false;
  }

  /// What was held while paused goes now: its lifetime counts from here (it
  /// would otherwise run out in the first pass after a long pause), and
  /// each other device is told what this one holds, so what a full queue
  /// dropped is asked for again.
  void _resumeOwnDeviceSync() {
    _resumeHistoryRecovery();
    _pausedSavedIntents = null;
    final now = _now().toUtc();
    final refreshed = <PendingAckDelivery>[];
    var changed = false;
    for (final entry in _snapshot.pendingAckDeliveries) {
      final payload = entry.payload;
      // A wait is relative to the original request. Sending it again
      // after a pause would start that delay all over on the peer.
      // Fresh requests still go through the normal quota and power checks.
      if (entry.kind != PendingAckKind.accountSync || payload == null) {
        refreshed.add(entry);
        continue;
      }
      // Only a relative wait requires decoding to resume the queue.
      Object? type;
      if (payload.plaintext.contains('"history_wait"')) {
        type = MessengerController._queuedSyncEvent(entry)?['type'];
      }
      final action = SyncOutbox.plan(
        type,
        age: now.difference(payload.createdAt),
      ).resume;
      if (action == SyncResume.discard) {
        _invalidateSyncEntry(entry);
        changed = true;
        continue;
      }
      if (action == SyncResume.renew) {
        _invalidateSyncEntry(entry);
        refreshed.add(
          entry.copyWith(
            payload: QueuedEnvelopePayload(
              kind: payload.kind,
              messageId: payload.messageId,
              conversationId: payload.conversationId,
              plaintext: payload.plaintext,
              createdAt: now,
              acknowledgedMessageId: payload.acknowledgedMessageId,
            ),
          ),
        );
        changed = true;
      } else {
        refreshed.add(entry);
      }
    }
    if (changed) {
      _snapshot = _snapshot.copyWith(pendingAckDeliveries: refreshed);
    }
    unawaited(_retryPendingAckDeliveries().catchError((Object _) {}));
    for (final device in ownDevices) {
      _sendSyncStatusTo(device.deviceId);
    }
  }
}

/// One reservation follows the same block through deferral and fallback.
/// Only work cancelled before the first transport attempt is refundable.
class _OwnServeTurn {
  _OwnServeTurn(this.gate, this.deviceId);

  final OwnDeviceServeGate gate;
  final String deviceId;
  SyncPermission? _permission;
  int _bytes = 0;
  OwnServeReservation? _pacing;
  bool deferred = false;
  bool handedOff = false;
  QuotaTicket? quota;

  bool get reserved => _permission != null;

  late final AttachmentDescriptor _file;
  late final String _chat;
  late final String _message;

  bool matches(_OutboundAttachmentState state) =>
      identical(_file, state.descriptor) &&
      _chat == state.chatId &&
      _message == state.messageId;

  Duration? admit(
    _OutboundAttachmentState state,
    int bytes,
    SyncPermission permission,
  ) {
    final reservation = gate.reserve(deviceId, bytes, permission);
    if (reservation != null) {
      _file = state.descriptor;
      _chat = state.chatId;
      _message = state.messageId;
      _bytes = bytes;
      _pacing = reservation;
      _permission = permission;
    }
    return reservation?.delay;
  }

  void finish() {
    final permission = _permission;
    if (permission == null || deferred) return;
    _permission = null;
    if (handedOff) {
      quota?.commit();
    } else {
      quota?.refund();
      gate.refund(deviceId, _bytes, permission, reservation: _pacing);
    }
  }
}

/// Captures a rendered choice. An existing grant can outlive a same-owner
/// reload, but a pending prompt cannot authorize a different snapshot.
final class SyncSpeedSelection {
  SyncSpeedSelection._(this._controller)
    : _profile = _controller._contactApprovalOwner,
      _owner = _controller._directInboxOwner,
      _network = _controller._fastNetworkTurn,
      _prefs = _controller.identity?.connectivity,
      _devices = _controller.identity?.accountDeviceList;

  final MessengerController _controller;
  final Object? _profile;
  final Object _owner;
  final Object _network;
  final GlobalConnectivityPreferences? _prefs;
  final Object? _devices;

  bool get sameOwner =>
      !_controller._disposed &&
      _profile != null &&
      identical(_profile, _controller._contactApprovalOwner) &&
      identical(_owner, _controller._directInboxOwner);

  bool get sameChoice =>
      sameOwner &&
      _prefs != null &&
      identical(_prefs, _controller.identity?.connectivity) &&
      identical(_devices, _controller.identity?.accountDeviceList);

  bool get current =>
      sameChoice &&
      _controller.conestActive &&
      identical(_network, _controller._fastNetworkTurn);
}

/// The snapshot may be refreshed only for its original profile and device list.
final class OwnSyncCheck {
  OwnSyncCheck._(this._controller)
    : _profile = _controller._contactApprovalOwner,
      _owner = _controller._directInboxOwner,
      _devices = _controller.identity?.accountDeviceList;

  final MessengerController _controller;
  final Object? _profile;
  final Object _owner;
  final Object? _devices;
  late final Listenable changes = _controller._profileChanges;

  bool get current =>
      !_controller._disposed &&
      _profile != null &&
      _devices != null &&
      identical(_profile, _controller._contactApprovalOwner) &&
      identical(_owner, _controller._directInboxOwner) &&
      identical(_devices, _controller.identity?.accountDeviceList);

  OwnSyncStatus? sample() {
    if (!current) return null;
    final result = _controller.ownSyncStatus();
    return current ? result : null;
  }
}

typedef OwnSyncPeerStatus = ({String name, int queued, int asked, int deferred});
typedef OwnSyncHistoryProgress = ({int active, int waiting, bool partial});

/// Local counters at the time the Devices screen requested them.
class OwnSyncStatus {
  const OwnSyncStatus(
    this.history,
    this.files,
    this.peers, {
    this.quota,
    List<OwnSyncHistoryProgress>? progress,
  }) : _progress = progress;

  final SyncPermission history;
  final SyncPermission files;
  final List<OwnSyncPeerStatus> peers;
  final SyncQuotaUsage? quota;
  final List<OwnSyncHistoryProgress>? _progress;

  OwnSyncHistoryProgress historyFor(int index) =>
      _progress?[index] ??
      (active: peers[index].asked, waiting: 0, partial: false);
}

typedef _PausedSavedIntent = ({
  Object profile,
  _HistoryOwner target,
  WeakReference<ChatMessage> row,
});

typedef _PageReservation = ({int bytes, Set<(int, String)> skipped, bool absent});

// Consumed synchronously during one history page parse. Saved needs no
// contact lookup and ordinary inbound messages need no sibling lookup.
class _DirectHistoryParticipants {
  _DirectHistoryParticipants(this.owner, this.chat);

  final MessengerController owner;
  final String chat;
  late final contact = owner._contactByDeviceId(chat);
  late final _own = _ids((device) => device.ownDevice);
  late final _linked = _ids((device) => device.accountAnchorDeviceId == chat);

  Set<String>? _ids(bool Function(ContactRecord) matches) {
    final ids = <String>{};
    for (final device in owner._snapshot.contacts) {
      if (!matches(device)) continue;
      ids.add(device.deviceId);
      // Preserve older overfull profiles without inferring an answer
      // from only the first matching records.
      if (ids.length > maxAccountDevices) return null;
    }
    return ids;
  }

  bool owns(String id) =>
      owner.identity!.deviceId == id ||
      (_own?.contains(id) ??
          owner._snapshot.contacts.any((d) => d.ownDevice && d.deviceId == id));

  bool linked(String id) =>
      _linked?.contains(id) ??
      owner._snapshot.contacts.any(
        (d) => d.accountAnchorDeviceId == chat && d.deviceId == id,
      );
}

class _DeferredReply {
  _DeferredReply(this.chat, this.owner, this.profile, this.contact, this.asks,
      this.start, this.requestId, this.windowDays, this.scope, this.excluded);
  final String? scope;
  final Set<String>? excluded;
  final String? requestId;
  final int? windowDays;
  final String chat;
  final _HistoryOwner owner;
  final Object profile;
  final ContactRecord? contact;
  final Set<String> asks;
  final DateTime start;
  final Duration ttl = MessengerController.historyAskTimeout;
  final Stopwatch clock = Stopwatch()..start();
  // Captured at the first transport handoff, before a response can arrive.
  // Never restored from an old queued envelope.
  int? issued;
  bool accepted = false;
}

// A distinct lifetime even when a restored certificate has the same keys.
class _HistoryLink {
  _HistoryLink(this.cert);
  final DeviceCert cert;

  bool matches(DeviceCert? current) =>
      current != null &&
      current.accountId == cert.accountId &&
      current.deviceId == cert.deviceId &&
      current.linkedAt.isAtSameMomentAs(cert.linkedAt) &&
      current.encryptionKeyBase64 == cert.encryptionKeyBase64 &&
      current.signingKeyBase64 == cert.signingKeyBase64;
}

typedef _HistoryOwner = ({
  String account,
  String device,
  String? accountKey,
  DateTime linkedAt,
  String encryption,
  String signing,
});

/// One pass over a chat, retaining only offsets requested by queued pages.
/// A replaced list defers further attempts for that chat to the next pass.
class _HistoryRetryIndex {
  _HistoryRetryIndex([this.pending = const []]);
  final List<PendingAckDelivery> pending;
  final _sources = <String, WeakReference<List<ChatMessage>>>{};
  late final _requested = _collect();

  static Map<String, Map<String, dynamic>>? decode(Object? rows) {
    if (rows is! List || rows.length > MessengerController.historyPageMessages) {
      return null;
    }
    final result = <String, Map<String, dynamic>>{};
    var remaining = MessengerController._historyPageChars;
    for (final row in rows) {
      if (row is! String || row.length > remaining) return null;
      remaining -= row.length;
      try {
        final data = jsonDecode(row);
        if (data is! Map<String, dynamic>) return null;
        final id = data['id'];
        if (id is! String || id.isEmpty || result.containsKey(id)) return null;
        result[id] = data;
      } on FormatException {
        return null;
      }
    }
    return result;
  }

  Map<String, Map<String, int>> _collect() {
    final requested = <String, Map<String, int>>{};
    for (final entry in pending) {
      if (entry.kind != PendingAckKind.accountSync ||
          !(entry.payload?.plaintext.contains('"history_page"') ?? false)) {
        continue;
      }
      final event = MessengerController._queuedSyncEvent(entry);
      final chat = event?['chat'];
      if (event?['type'] != 'history_page' || chat is! String) {
        continue;
      }
      final rows = decode(event!['messages']);
      if (rows == null || rows.isEmpty) continue;
      final offsets = requested[chat] ??= {};
      for (final id in rows.keys) {
        offsets[id] = -1;
      }
    }
    return requested;
  }

  Map<String, int>? positions(
    String chat,
    List<ChatMessage> held,
    Iterable<String> ids,
  ) {
    final positions = _requested[chat] ??= {};
    for (final id in ids) {
      positions.putIfAbsent(id, () => -1);
    }
    final previous = _sources[chat];
    if (previous != null) {
      return identical(previous.target, held) ? positions : null;
    }
    _sources[chat] = WeakReference(held);
    for (var i = 0; i < held.length; i++) {
      final id = held[i].id;
      final position = positions[id];
      if (position != null) positions[id] = position == -1 ? i : -2;
    }
    return positions;
  }
}

/// Only mutable nested values need a copy during a slow group handoff.
class _GroupRowCheck {
  _GroupRowCheck(ChatMessage row)
    : waveform = row.groupFile?.voiceMetadata?.waveform.toList(growable: false),
      options = row.poll?.options.toList(growable: false),
      votes = row.pollVote?.optionIndexes.toList(growable: false),
      closed = row.pollClosedCheckpoint.isEmpty
          ? const {}
          : Map.of(row.pollClosedCheckpoint);

  final List<int>? waveform;
  final List<String>? options;
  final List<String>? votes;
  final Map<String, String> closed;

  bool current(ChatMessage row) =>
      listEquals(waveform, row.groupFile?.voiceMetadata?.waveform) &&
      listEquals(options, row.poll?.options) &&
      listEquals(votes, row.pollVote?.optionIndexes) &&
      mapEquals(closed, row.pollClosedCheckpoint);
}

/// Compare authored fields once per attempt. Delivery state, read marks
/// and route changes do not create a new authored revision.
class _HistoryRowCheck {
  _HistoryRowCheck(this.offset, this.message, {required bool group})
    : groupState = group ? _GroupRowCheck(message) : null,
      thumbnail = message.linkPreview?.image?.sublist(0),
      hashes = message.attachment?.chunkHashes.toList(growable: false),
      waveform = message.attachment?.voiceMetadata?.waveform
          .take(256)
          .toList(growable: false);
  final int offset;
  final ChatMessage message;
  final List<int>? thumbnail;
  final List<ChunkHash>? hashes;
  final List<int>? waveform;
  final _GroupRowCheck? groupState;

  bool current(List<ChatMessage> held) =>
      identical(message, held[offset]) &&
      listEquals(thumbnail, message.linkPreview?.image) &&
      listEquals(hashes, message.attachment?.chunkHashes) &&
      listEquals(waveform, message.attachment?.voiceMetadata?.waveform) &&
      (groupState?.current(message) ?? true);

  // Walk only the known descriptor shape. The queued page bounds the
  // number of chunks. Do not encode an arbitrarily large replacement
  // thumbnail or filename just to reject a stale descriptor.
  static bool _sameDescriptor(Object? current, Object? queued) {
    if (current is Map) {
      if (queued is! Map || current.length != queued.length) return false;
      for (final entry in current.entries) {
        if (!queued.containsKey(entry.key) ||
            !_sameDescriptor(entry.value, queued[entry.key])) {
          return false;
        }
      }
      return true;
    }
    if (current is List) {
      if (queued is! List || current.length != queued.length) return false;
      for (var i = 0; i < current.length; i++) {
        if (!_sameDescriptor(current[i], queued[i])) return false;
      }
      return true;
    }
    return current == queued;
  }

  static bool matches(
    ChatMessage m,
    Map<String, dynamic> row, {
    required bool group,
  }) {
    if (group) {
      // Mirrored legacy rooms may include tombstones, manifests and polls.
      // Compare their authored revision without requiring delivery metadata
      // or read receipts to remain unchanged.
      if (m.deleted != (row['deleted'] ?? false) ||
          m.groupHistoryLamport != row['groupHistoryLamport'] ||
          m.groupHistoryAuthorDeviceId != row['groupHistoryAuthorDeviceId'] ||
          m.groupHistorySequence != row['groupHistorySequence'] ||
          m.groupHistoryEventId != row['groupHistoryEventId'] ||
          m.groupHistoryClaimed != (row['groupHistoryClaimed'] ?? false) ||
          m.pollClosed != (row['pollClosed'] ?? false) ||
          (m.groupFile?.voiceMetadata?.waveform.length ?? 0) > 256 ||
          !_sameDescriptor(m.groupFile?.toPayload(), row['groupFile']) ||
          !_sameDescriptor(m.poll?.toJson(), row['poll']) ||
          !_sameDescriptor(m.pollVote?.toJson(), row['pollVote']) ||
          !_sameDescriptor(m.pollClosedCheckpoint, row['pollClosedCheckpoint'] ?? const {})) {
        return false;
      }
    } else if (m.deleted ||
        m.poll != null ||
        m.groupFile != null ||
        row['deleted'] == true ||
        row['poll'] != null ||
        row['groupFile'] != null) {
      return false;
    }
    bool sameTime(DateTime? current, Object? value) => current == null
        ? value == null
        : value is String &&
              DateTime.tryParse(value)?.isAtSameMomentAs(current) == true;
    // Bound encoding and the thumbnail snapshot by the actual queued
    // image. In total the whole page is capped at _historyPageChars.
    final image = m.linkPreview?.image;
    if (image != null) {
      final preview = row['linkPreview'];
      final encoded = preview is Map ? preview['image'] : null;
      if (encoded is! String || encoded.length != (image.length + 2) ~/ 3 * 4) {
        return false;
      }
    }
    final attachment = m.attachment;
    if (attachment != null) {
      final queued = row['attachment'];
      if (queued is! Map ||
          queued['chunkHashes'] is! List ||
          attachment.chunkHashes.length !=
              (queued['chunkHashes'] as List).length ||
          (attachment.voiceMetadata?.waveform.length ?? 0) > 256) {
        return false;
      }
    }
    return m.id == row['id'] &&
        m.body == row['body'] &&
        m.senderDeviceId == row['senderDeviceId'] &&
        m.recipientDeviceId == row['recipientDeviceId'] &&
        m.conversationId == row['conversationId'] &&
        m.outbound == row['outbound'] &&
        m.senderDisplayName == row['senderDisplayName'] &&
        m.untrusted == (row['untrusted'] ?? false) &&
        m.albumId == row['albumId'] &&
        m.replyToMessageId == row['replyToMessageId'] &&
        m.replySnippet == row['replySnippet'] &&
        m.replySenderDeviceId == row['replySenderDeviceId'] &&
        m.replySenderDisplayName == row['replySenderDisplayName'] &&
        sameTime(m.createdAt, row['createdAt']) &&
        sameTime(m.editedAt, row['editedAt']) &&
        _sameDescriptor(m.linkPreview?.toJson(), row['linkPreview']) &&
        _sameDescriptor(attachment?.toJson(), row['attachment']);
  }
}

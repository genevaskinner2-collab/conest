part of 'messenger_controller.dart';

// One startup owns the observations. No history or filename index survives
// startup, and no content keys are calculated for an empty cache.
final class _StartupInventory {
  _StartupInventory(this.controller, this.root)
    : source = controller._snapshot,
      mailbox = controller._deltaLifetime;

  final MessengerController controller;
  final VaultSnapshot source;
  final Object? mailbox;
  final Directory root;
  late final journals = JournalPlan(source.transferSessions.length, (index) {
    final session = source.transferSessions[index];
    return journalClaim(
      state: session.state.index,
      legacy: session.attachment.protocolVersion < 2,
      original: session.sourceKind == TransferSourceKind.originalPath,
      outbound: session.direction == TransferDirection.outbound,
      routable:
          session.peerDeviceIds.isNotEmpty &&
          session.attachment.fileHashBase64.isNotEmpty,
    );
  });
  late final cache = Directory(p.join(root.path, 'cache'));
  late final partial = Directory(p.join(root.path, 'partial'));
  final sampled = DateTime.now();
  final verifiedSizes = <String, int>{};
  int unclaimedBytes = 0;
  bool complete = false;

  bool get sameHistory =>
      identical(source.conversations, controller._snapshot.conversations) &&
      identical(source.linkArchives, controller._snapshot.linkArchives) &&
      identical(
        source.networkChats['deltaChat'],
        controller._snapshot.networkChats['deltaChat'],
      ) &&
      identical(
        source.carrierAccounts['deltaChatProfiles'],
        controller._snapshot.carrierAccounts['deltaChatProfiles'],
      ) &&
      identical(mailbox, controller._deltaLifetime);

  final _keys = <String, String>{};
  String cacheName(String hash) =>
      _keys.putIfAbsent(hash, () => attachmentStorageKey('sha256:$hash'));
  final _ids = <String, String>{};
  String idName(String id) =>
      _ids.putIfAbsent(id, () => attachmentStorageKey(id));
  final protectedKeys = <String>{};
  late final archivedGroups = <String>{
    for (final row in controller._archivedMessages)
      if (row.groupFile != null) row.groupHistoryEventId ?? row.id,
  };
  final archivedIds = <String>{};
  final archivedHashes = <String>{};
  late final files = _index();
  late final claims = _claims();

  Map<String, AttachmentDescriptor> _index() {
    final files = <String, AttachmentDescriptor>{};
    void add(AttachmentDescriptor file) {
      final first = files.putIfAbsent(file.id, () => file);
      if (first.fileHashBase64 != file.fileHashBase64 ||
          first.sizeBytes != file.sizeBytes) {
        // The current chat takes precedence, but a legacy snapshot or
        // imported archive can also name different data under the same ID.
        protectedKeys.add(idName(file.id));
        if (file.fileHashBase64.isNotEmpty) {
          protectedKeys.add(cacheName(file.fileHashBase64));
        }
        if (first.fileHashBase64.isNotEmpty) {
          protectedKeys.add(cacheName(first.fileHashBase64));
        }
      }
    }

    for (final chat in source.conversations) {
      for (final row
          in _startupAttachmentRows[chat.messages] ?? chat.messages) {
        if (row.attachment case final attachment?) add(attachment);
      }
    }
    for (final row in controller._archivedMessages) {
      if (row.attachment case final attachment?) {
        add(attachment);
        archivedIds.add(attachment.id);
        if (attachment.fileHashBase64.isNotEmpty) {
          archivedHashes.add(attachment.fileHashBase64);
        }
      }
    }
    controller._retainedDeltaAttachments.forEach(add);
    return files;
  }

  Map<String, List<AttachmentDescriptor>> _claims() {
    final claims = <String, List<AttachmentDescriptor>>{};
    for (final file in files.values) {
      (claims[idName(file.id)] ??= []).add(file);
      if (file.fileHashBase64.isNotEmpty) {
        (claims[cacheName(file.fileHashBase64)] ??= []).add(file);
      }
    }
    return claims;
  }

  Future<CacheCandidates?> evictionPlan(
    VaultSnapshot current,
    List<CacheObservation> observed,
    bool Function() live,
  ) async {
    final references = <CacheClaim>[];
    if (verifiedSizes.isNotEmpty) {
      final watch = Stopwatch()..start();
      for (final entry in current.attachmentCacheReferences) {
        final alias = idName(entry.attachmentId);
        final hash = entry.fileHashBase64;
        final content = hash.isEmpty ? alias : cacheName(hash);
        final actual = files[entry.attachmentId]?.fileHashBase64;
        // A stale vault reference cannot authorize deletion of either
        // the earlier content or the current descriptor's copy.
        if (actual != null && actual != hash) {
          protectedKeys.add(alias);
          protectedKeys.add(content);
          if (actual.isNotEmpty) protectedKeys.add(cacheName(actual));
        }
        references.add((
          alias: alias,
          content: content,
          accessed: entry.lastAccessedAt,
          pinned: entry.keepOffline || entry.explicitlySaved,
        ));
        if (references.length % 1024 == 0 &&
            watch.elapsedMicroseconds >= 1500) {
          await Future<void>.delayed(Duration.zero);
          if (!live()) return null;
          watch.reset();
        }
      }
      // The transfer queue can change during recovery after the scan.
      for (final session in current.transferSessions) {
        if (!_activeCacheTransfer(session)) continue;
        protectedKeys.add(idName(session.id));
        final hash = session.attachment.fileHashBase64;
        if (hash.isNotEmpty) protectedKeys.add(cacheName(hash));
      }
      protectedKeys.addAll(archivedIds.map(idName));
      protectedKeys.addAll(archivedHashes.map(cacheName));
    }
    return cacheCandidates(
      references,
      observed,
      reserved: protectedKeys,
      unclaimed: unclaimedBytes,
      current: live,
    );
  }

  // Only release availability for IDs that lost their last verified copy.
  // Each descriptor occurs under at most two names, regardless of how
  // many legacy files share the same content.
  Iterable<String> removed(String name) sync* {
    final size = verifiedSizes.remove(name);
    for (final entry in claims[name] ?? const <AttachmentDescriptor>[]) {
      if (entry.sizeBytes != size || verifiedSizes[idName(entry.id)] == size) {
        continue;
      }
      final hash = entry.fileHashBase64;
      if (hash.isNotEmpty && verifiedSizes[cacheName(hash)] == size) continue;
      yield entry.id;
    }
  }
}

final _managedCacheName = RegExp(r'^[0-9a-f]{64}(?:\.tmp)?$');
final _managedCacheCopy = RegExp(r'^copy-[0-9a-f]{20}\.tmp$');
final _managedSpoolName = RegExp(r'^[0-9a-f]{64}\.bin(?:\.tmp)?$');
final _managedPartialName = RegExp(r'^[0-9a-f]{64}\.part(?:\.tmp)?$');
final _managedScheduleName = RegExp(r'^scheduled-[0-9a-f]{20}\.bin(?:\.tmp)?$');

Future<bool> _realDirectory(Directory directory) async =>
    await FileSystemEntity.type(directory.path, followLinks: false) ==
    FileSystemEntityType.directory;

extension _InterruptedJournal on _TransferRecovery {
  JournalAction retire(TransferSession session, {required bool legacy}) {
    final unique = _current(session);
    final peer = session.peerDeviceIds.singleOrNull;
    final outbound = session.direction == TransferDirection.outbound;
    final parent =
        unique &&
            peer != null &&
            session.chatDeviceId == null &&
            session.id == session.attachment.id &&
            session.messageId.isNotEmpty
        ? controller._findFileParent(
            peer,
            session.messageId,
            session.attachment,
            outbound: outbound,
            completeOrdinals: (_counts[peer] ?? 0) >= 16,
          )
        : null;
    final action = settleJournal(
      parent: parent?.action ?? CanceledParent.missing,
      duplicate: parent?.duplicate ?? false,
      outbound: outbound,
      unique: unique,
      direct:
          parent != null &&
          parent.ordinal >= 0 &&
          parent.chat.messages[parent.ordinal].attachment?.protocolVersion ==
              session.attachment.protocolVersion,
      legacy: legacy,
    );
    if (action == JournalAction.cancel || action == JournalAction.fail) {
      if (!_current(session)) return JournalAction.drop;
      controller._updateMessageState(
        peer!,
        session.messageId,
        action == JournalAction.cancel
            ? DeliveryState.canceled
            : DeliveryState.failed,
      );
    }
    return action;
  }
}

extension _ConversationStartup on MessengerController {
  Future<void> _recoverTransferJournal(bool Function() live) async {
    final inventory = await _prepareAttachmentInventory(live);
    if (inventory == null || !live()) return;
    final held = inventory.source.transferSessions;
    // A user action or inbound transfer may publish a different list while
    // a source is being inspected. Never replace that list with old rows.
    bool current() => live() && identical(held, _snapshot.transferSessions);
    if (!current()) return;
    final recovery = _TransferRecovery(this, inventory, current);
    final retained = <TransferSession>[];
    var changed = false;
    for (var index = 0; index < held.length; index++) {
      if (!current()) return;
      final session = held[index];
      final action = inventory.journals[index];
      switch (action) {
        case JournalAction.keep:
          retained.add(session);
        case JournalAction.drop:
          continue;
        case JournalAction.interrupted:
          recovery.retire(session, legacy: false);
          if (!current()) return;
          appendDebugLog(
            'Preparation for ${session.id} was interrupted; source was not sent.',
          );
        case JournalAction.original:
          final path = session.sourcePath;
          if (path != null && await File(path).exists()) {
            if (!current()) return;
            retained.add(session);
          }
        case JournalAction.incoming:
        case JournalAction.outgoing:
          final peer = session.peerDeviceIds.first;
          final contact = _contactByDeviceId(peer);
          if (contact == null ||
              _messageById(session.chatDeviceId ?? peer, session.messageId) ==
                  null) {
            continue;
          }
          final pending = action == JournalAction.outgoing
              ? recovery.restoreOutgoing(session, contact)
              : recovery.restore(session, contact);
          final restored = pending is Future<TransferSession?>
              ? await pending
              : pending;
          if (restored == null || !current()) return;
          retained.add(restored);
          if (!identical(restored, session)) changed = true;
        case JournalAction.migrate:
        case JournalAction.cancel:
        case JournalAction.fail:
          // A legacy entry appeared while its predecessor was being saved.
          // Leave the new queue untouched for the next recovery pass.
          return;
      }
    }
    if (!current()) return;
    if (changed || retained.length != held.length) {
      _snapshot = _snapshot.copyWith(transferSessions: retained);
      await _saveSnapshotSilently(notify: false, retryOnFlush: true);
      if (!live()) return;
    }
    await _finishAttachmentInventory(inventory, live);
  }

  Future<_StartupInventory?> _prepareAttachmentInventory(
    bool Function() live,
  ) async {
    final root = await _attachmentRoot();
    if (!live()) return null;
    final spool = Directory(p.join(root.path, 'spool'));
    final scheduled = Directory(p.join(root.path, 'scheduled'));
    Future<void> prepare(Directory directory) async {
      await directory.create(recursive: true);
      if (!await _realDirectory(directory)) {
        throw StateError('Attachment directory is not available.');
      }
    }

    await Future.wait([
      prepare(spool),
      prepare(scheduled),
      prepare(Directory(p.join(root.path, 'partial'))),
      prepare(Directory(p.join(root.path, 'cache'))),
    ]);
    if (!live()) return null;

    // Legacy partials cannot resume under v2. Retire only canonical app
    // names after the queue update is durable. Never use a restored path
    // as authority to erase an arbitrary file or a later transfer.
    final retired = <String>{};
    final reserved = <String>{};
    void protect(String path) {
      reserved.add(path);
      reserved.add('$path.tmp');
    }

    final first = _StartupInventory(this, root);
    final plan = first.journals;
    if (plan.hasLegacy) {
      final held = first.source.transferSessions;
      bool owned() => live() && identical(held, _snapshot.transferSessions);
      final recovery = _TransferRecovery(this, first, owned);
      final retained = <TransferSession>[];
      for (var index = 0; index < held.length; index++) {
        final session = held[index];
        if (plan[index] != JournalAction.migrate) {
          retained.add(session);
          continue;
        }
        final decision = recovery.retire(session, legacy: true);
        if (!owned()) return null;
        final path = session.relativePath;
        if (session.sourceKind == TransferSourceKind.originalPath &&
            session.sourcePath != null) {
          protect(p.normalize(session.sourcePath!));
        }
        if (_ownsTransferSpool(session) ||
            (session.direction == TransferDirection.inbound &&
                session.sourceKind == TransferSourceKind.partialFile &&
                path ==
                    p.join(
                      'partial',
                      '${attachmentStorageKey(session.id)}.part',
                    ))) {
          final canonical = p.normalize(p.join(root.path, path));
          if (decision == JournalAction.cancel) {
            retired.add(canonical);
          } else {
            protect(canonical);
          }
        }
        appendDebugLog(
          'Canceled legacy attachment ${session.id} during protocol-v2 migration. Resend required.',
        );
      }
      if (!owned()) return null;
      _snapshot = _snapshot.copyWith(transferSessions: retained);
      await _saveSnapshotSilently(notify: false, retryOnFlush: true);
      if (!live()) return null;
    }

    final scan = plan.hasLegacy ? _StartupInventory(this, root) : first;
    final source = scan.source;
    bool current() =>
        live() &&
        _cacheSourceCurrent(source, scan.mailbox) &&
        identical(source.scheduledMessages, _snapshot.scheduledMessages);
    for (final session in source.transferSessions) {
      if (session.sourceKind == TransferSourceKind.originalPath &&
          session.sourcePath != null) {
        final original = p.normalize(session.sourcePath!);
        protect(original);
        if (p.equals(p.dirname(original), scan.cache.path)) {
          scan.protectedKeys.add(p.basename(original));
        }
      }
      if (session.relativePath.isNotEmpty) {
        final path = p.normalize(p.join(root.path, session.relativePath));
        if (session.state == TransferState.canceled &&
            session.recipientBinding != null &&
            _ownsTransferSpool(session)) {
          retired.add(path);
        } else {
          protect(path);
        }
      }
    }
    for (final entry in source.scheduledMessages) {
      if (entry.state != ScheduledMessageState.sent &&
          entry.state != ScheduledMessageState.canceled &&
          entry.attachmentPath?.isNotEmpty == true) {
        protect(p.normalize(p.join(root.path, entry.attachmentPath!)));
      }
    }
    var protectionsIndexed = false;
    void indexProtections() {
      if (protectionsIndexed) return;
      protectionsIndexed = true;
      // A receipt may have promoted a private spool just before a crash.
      for (final session in source.transferSessions) {
        if (!_activeCacheTransfer(session) &&
            session.state != TransferState.failed) {
          continue;
        }
        final key = scan.idName(session.id);
        scan.protectedKeys.add(key);
        protect(p.join(scan.cache.path, key));
        final hash = session.attachment.fileHashBase64;
        if (hash.isNotEmpty) {
          scan.protectedKeys.add(scan.cacheName(hash));
          protect(p.join(scan.cache.path, scan.cacheName(hash)));
        }
      }
      for (final ref in source.attachmentCacheReferences) {
        if (!ref.keepOffline && !ref.explicitlySaved) continue;
        scan.protectedKeys.add(scan.idName(ref.attachmentId));
        if (ref.fileHashBase64.isNotEmpty) {
          scan.protectedKeys.add(scan.cacheName(ref.fileHashBase64));
        }
      }
    }

    await _copyFromLegacyAttachmentRoot(
      root,
      scan.cache,
      () => scan.claims.keys,
      current,
    );
    if (!current()) return scan;
    final graceStart = scan.sampled.subtract(_unreferencedAttachmentGrace);

    Future<void> clean(
      Directory directory,
      RegExp shape, {
      bool cache = false,
    }) async {
      final pending = <Future<void>>[];
      final keys = <(String, int)>[];
      final ids = <String>[];
      Future<void> checkBatch() async {
        final valid = await CacheInventory.check(directory.path, keys);
        if (!current()) return;
        for (var i = 0; i < valid.length; i++) {
          if (valid[i] != 1) continue;
          _locallyAvailableAttachments.add(ids[i]);
          scan.verifiedSizes[keys[i].$1] = keys[i].$2;
        }
        keys.clear();
        ids.clear();
      }

      Future<void> verify(File file, List<AttachmentDescriptor> refs) async {
        final stat = await file.stat();
        if (!current() || stat.type != FileSystemEntityType.file) return;
        for (final entry in refs) {
          if (stat.size != entry.sizeBytes) continue;
          _locallyAvailableAttachments.add(entry.id);
          scan.verifiedSizes[p.basename(file.path)] = stat.size;
        }
      }

      if (!await _realDirectory(directory) || !current()) return;
      await for (final entity in directory.list(followLinks: false)) {
        if (!current()) return;
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        final managed =
            shape.hasMatch(name) || (cache && _managedCacheCopy.hasMatch(name));
        if (cache && managed) indexProtections();
        final temporary = name.endsWith('.tmp');
        final refs = cache && managed && !temporary ? scan.claims[name] : null;
        final path = p.normalize(entity.path);
        CacheStartup action([DateTime? modified]) => cacheStartup(
          managed: managed,
          cache: cache,
          claimed: refs != null,
          reserved:
              reserved.contains(path) ||
              (cache && scan.protectedKeys.contains(name)),
          temporary: temporary,
          retired: retired.contains(path),
          graceStart: graceStart,
          modified: modified,
        );
        final plan = action();
        if (plan == CacheStartup.inspect) {
          final stat = await entity.stat();
          if (!current()) return;
          if (stat.type != FileSystemEntityType.file || stat.size < 0) continue;
          if (action(stat.modified) != CacheStartup.purge) {
            if (cache) scan.unclaimedBytes += stat.size;
            continue;
          }
          // The queue, owner and file itself may all have changed
          // while waiting for metadata. Uncertain observations survive.
          try {
            if (!await _realDirectory(directory) || !current()) return;
            final latest = await entity.stat();
            if (!current()) return;
            if (latest.type == FileSystemEntityType.file &&
                latest.modified == stat.modified &&
                latest.changed == stat.changed &&
                latest.size == stat.size &&
                !latest.modified.isAfter(scan.sampled)) {
              await entity.delete();
            }
          } on FileSystemException {
            // A concurrent move can have already retired the path.
          }
        } else if (plan == CacheStartup.verify && refs != null) {
          if (CacheInventory.isNative) {
            for (final entry in refs) {
              keys.add((name, entry.sizeBytes));
              ids.add(entry.id);
              if (keys.length == CacheInventory.limit) {
                await checkBatch();
                if (!current()) return;
              }
            }
          } else {
            pending.add(verify(entity, refs));
            if (pending.length == 8) {
              await Future.wait(pending);
              pending.clear();
            }
          }
        }
      }
      if (pending.isNotEmpty) await Future.wait(pending);
      if (keys.isNotEmpty && current()) await checkBatch();
    }

    await clean(scan.cache, _managedCacheName, cache: true);
    if (!current()) return scan;
    await clean(spool, _managedSpoolName);
    if (!current()) return scan;
    await clean(scheduled, _managedScheduleName);
    if (!current()) return scan;
    await clean(scan.partial, _managedPartialName);
    scan.complete = current();
    return scan;
  }

  Future<void> _finishAttachmentInventory(
    _StartupInventory scan,
    bool Function() current,
  ) async {
    if (!current() || !scan.complete) return;
    final existing = _snapshot.attachmentCacheReferences;
    var changed = false;
    // Transfer recovery may have rewritten message states. Reuse the
    // observed identities only while the same immutable history is current.
    final index = scan.sameHistory ? scan : _StartupInventory(this, scan.root);
    if (existing.isNotEmpty || _locallyAvailableAttachments.isNotEmpty) {
      final files = index.files;
      final retained = [
        for (final entry in existing)
          if (files.containsKey(entry.attachmentId) ||
              entry.keepOffline ||
              entry.explicitlySaved)
            entry,
      ];
      changed = retained.length != existing.length;
      final known = {for (final entry in retained) entry.attachmentId};
      late final now = _now().toUtc();
      for (final id in _locallyAvailableAttachments) {
        if (known.contains(id)) continue;
        final hash = files[id]?.fileHashBase64;
        if (hash == null || hash.isEmpty) continue;
        retained.add(
          AttachmentCacheReference(
            attachmentId: id,
            fileHashBase64: hash,
            lastAccessedAt: now,
          ),
        );
      }
      if (!current() ||
          !index.sameHistory ||
          !identical(existing, _snapshot.attachmentCacheReferences)) {
        return;
      }
      changed = changed || retained.length != existing.length;
      if (changed) {
        _snapshot = _snapshot.copyWith(attachmentCacheReferences: retained);
      }
    }
    await _evictManagedCacheIfNeeded(index, current);
    if (changed && current()) await _saveSnapshotSilently(notify: false);
  }
}

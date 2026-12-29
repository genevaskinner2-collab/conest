part of 'messenger_controller.dart';

typedef _HistoryCandidate = ({String subject, String? scope});

// One optional journal inside the existing encrypted snapshot. A legacy save
// may discard it. With no journal, a fresh pull must be explicitly initiated.
// No envelope, message body, bearer credential or timer is serialized.
extension _HistoryRecovery on MessengerController {
  String _historyStamp(List<Object?> values) =>
      dart_crypto.sha256.convert(utf8.encode(jsonEncode(values))).toString();

  String? _historyScope(String peer) {
    final me = identity;
    if (me == null) return null;
    // Capturing a snapshot must not sample a clock or call application
    // callbacks. Check the live certificate and touch policy on restore.
    final cert = accountDevices?.deviceFor(peer);
    if (cert == null || cert.accountId != me.accountId) return null;
    return _historyStamp([
      me.accountId,
      me.accountKeyPublicBase64,
      me.deviceId,
      me.publicKeyBase64,
      me.signingPublicKeyBase64,
      peer,
      cert.linkedAt.microsecondsSinceEpoch,
      cert.signingKeyBase64,
      cert.encryptionKeyBase64,
      me.connectivity.ownDeviceSync.toWire(),
    ]);
  }

  // Only immutable identity fields are cached. Every authorization and
  // active membership decision is reevaluated against the current profile.
  static final _historySubjects = Expando<String>();

  String? _historyBinding(String chat) {
    if (!_ownSyncAllowsHistory(chat)) return null;
    if (chat == 'saved') return 'saved';
    if (chat.startsWith('group:')) {
      final group = _historyGroup(chat.substring(6));
      if (group == null || !isActiveInGroup(group)) return null;
      return _historySubjects[group] ??= _historyStamp([
        chat,
        group.ownerDeviceId,
        group.membershipVersion,
      ]);
    }
    final contact = _indexedContactByDeviceId(chat);
    if (contact == null ||
        !MessengerController._historyContactEligible(contact)) {
      return null;
    }
    return _historySubjects[contact] ??= _historyStamp([
      chat,
      contact.accountId,
      contact.publicKeyBase64,
      contact.signingPublicKeyBase64,
      contact.revivedAt?.microsecondsSinceEpoch,
    ]);
  }

  void _queueHistory(String peer, List<String> chats) {
    final active = _historyAsked.putIfAbsent(peer, () => <String>{});
    final queue = _historyQueue[peer] ??= {};
    _appendHistoryQueue(
      peer, _historyScope(peer), active.length, active, queue, chats,
      HistoryOrigin.catalog,
    );
    _historyModified = true;
    _pumpHistory(peer);
  }

  void _appendHistoryQueue(
    String peer,
    String? scope,
    int active,
    Set<String> claimed,
    Map<String, _HistoryCandidate> queue,
    List names,
    HistoryOrigin origin, {
    List? subjects,
  }) {
    if (origin == HistoryOrigin.checkpoint &&
        (subjects == null || subjects.length != names.length)) {
      return;
    }
    final seen = Set.of(claimed);
    final end = min(names.length, MessengerController._maxHistoryChats);
    for (var start = 0; start < end; start += 32) {
      final count = min(32, end - start);
      final bindings = List<String?>.filled(count, null);
      var eligible = 0;
      var occupied = 0;
      var matching = 0;
      var saved = 0;
      for (var i = 0; i < count; i++) {
        final chat = names[start + i];
        if (chat is! String || chat.isEmpty || chat.length > 170) continue;
        final bit = 1 << i;
        if (queue.containsKey(chat) || !seen.add(chat)) {
          occupied |= bit;
          continue;
        }
        if (!_canRequestHistory(chat, peer)) continue;
        final subject = _historyBinding(chat);
        if (subject == null) continue;
        bindings[i] = subject;
        eligible |= bit;
        if (chat == 'saved') saved |= bit;
        if (subjects != null && subjects[start + i] == subject) matching |= bit;
      }
      final keep = HistoryBacklog.select(
        active: active,
        waiting: queue.length,
        eligible: eligible,
        occupied: occupied,
        matching: matching,
        saved: saved,
        origin: origin,
      );
      for (var i = 0; i < count; i++) {
        if (keep & (1 << i) == 0) continue;
        queue[names[start + i] as String] = (subject: bindings[i]!, scope: scope);
      }
    }
  }

  // A newly opened vault can resume a sent request without another
  // round trip. Save its local exclusions in the same commit as the edit.
  void _excludePendingHistory(String deviceId, String id) {
    final chat = deviceId == identity?.deviceId ? 'saved' : deviceId;
    // A long wait may outlive its request and its mutable exclusion set.
    // Revoke both queued and handed-off permissions before recording the
    // deletion on any still-active turn.
    _deferredReplies.removeWhere((_, reply) => reply.chat == chat);
    for (final (peer, _) in _historyWaits.keys.where((k) => k.$2 == chat).toList()) {
      _cancelHistoryWait(peer, chat, resume: true);
    }
    if (id.isEmpty || id.length > 160) return;
    for (final slots in _historyAskedAt.values) {
      final ask = slots[chat];
      if (ask == null) continue;
      ask.exclude(id);
      _historyModified = true;
    }
  }

  void _captureHistoryRecovery() {
    if (!_historyModified ||
        _historyInactive ||
        _contactApprovalOwner == null) {
      return;
    }
    final records = <Map<String, dynamic>>[];
    for (final peer in _historyAsked.keys.take(maxAccountDevices)) {
      final queue = _historyQueue[peer];
      final slots = _historyAskedAt[peer];
      if ((slots == null || slots.isEmpty) &&
          (queue == null || queue.isEmpty)) {
        continue;
      }
      final scope = _historyScope(peer);
      if (scope == null || scope != _historyScopes[peer]) continue;
      final requests = <Map<String, Object?>>[];
      int? sent;
      if (slots != null) {
        for (final entry in slots.entries) {
          final chat = entry.key;
          final ask = entry.value;
          if (ask.requestId != null && ask.scope != scope) continue;
          final time = ask.sentAt.microsecondsSinceEpoch;
          sent = sent == null ? time : max(sent, time);
          final next = ask.prepared;
          // The checkpoint is part of the very same commit as the rows.
          // If this snapshot becomes readable, the terminal page is durable.
          if (next != null && next.cursor == null) continue;
          if (!ask.restoreAllowed ||
              ask.binding == null ||
              ask.binding != _historyBinding(chat)) {
            continue;
          }
          requests.add({
            'chat': chat,
            'subject': ask.binding,
            if (ask.excluded case final ids?) 'excluded': ids.toList(growable: false),
            if (next == null && !ask.resume) ...{
              'rid': ?ask.requestId,
              'windowDays': ?ask.windowDays,
            },
            'generation': ask.generation,
            'attempt': next == null ? ask.tries : 1,
            'at': time,
            'cursor': ?(next?.cursor ?? ask.cursor),
            'issue': next != null || ask.resume,
            'taken': _historyTaken[chat] ?? 0,
          });
        }
      }
      // A paused restore may contain only waiting chats. Preserve their
      // original deadline if another save captures this journal meanwhile.
      sent = _recoveringHistory[peer] ?? sent;
      if (sent == null) continue;
      final names = <String>[];
      final subjects = <String>[];
      if (queue != null) {
        for (final entry in queue.entries) {
          if (entry.value.scope != scope) continue;
          names.add(entry.key);
          subjects.add(entry.value.subject);
        }
      }
      if (requests.isEmpty && names.isEmpty) continue;
      records.add({
        'peer': peer,
        'scope': scope,
        'at': sent,
        'active': requests,
        'waiting': names,
        if (names.isNotEmpty) 'subjects': subjects,
      });
    }
    _historyModified = false;
    _snapshot = _snapshot.copyWith(historyRecovery: records);
  }

  Duration? _recoveryAge(int now, int sent) =>
      sent < 0 || sent > now ? null : Duration(microseconds: now - sent);

  // Parse only the closed v1 shape. Don't revive a deferred permission.
  void _restoreHistoryRecovery() {
    if (_historyInactive ||
        identity == null ||
        _snapshot.historyRecovery.isEmpty) {
      return;
    }
    final profile = _contactApprovalOwner;
    final now = _now().toUtc();
    final permitted = conestActive && _historySyncPermission.allowed;
    if (profile == null ||
        !identical(profile, _contactApprovalOwner) ||
        _historyInactive) {
      return;
    }
    final journal = _snapshot.historyRecovery;
    var complete = 0;
    for (final record in journal.take(maxAccountDevices)) {
      final peer = record['peer'];
      final active = record['active'];
      final waiting = record['waiting'];
      final at = record['at'];
      if (peer is! String ||
          peer.length > 170 ||
          _historyAsked.containsKey(peer) ||
          active is! List ||
          waiting is! List ||
          at is! int ||
          active.length > _historyCore.ready(0, active.length) ||
          waiting.length >
              _historyCore.admit(active.length, 0, waiting.length)) {
        continue;
      }
      final scope = _historyScope(peer);
      if (scope == null ||
          scope != record['scope'] ||
          _historyOwner(peer, account: identity?.accountId) == null ||
          !identical(profile, _contactApprovalOwner)) {
        continue;
      }
      final elapsed = _recoveryAge(now.microsecondsSinceEpoch, at);
      if (elapsed == null ||
          _historyCore.recover(1, 1, elapsed, true, permitted) ==
              HistoryAction.cancel) {
        continue;
      }
      final slots = <String, _HistoryAsk>{};
      // Never restart a rejected turn as a fresh queued chat. The writer
      // emits each subject and each negotiated request id at most once.
      final claimed = <String>{};
      final ids = <String>{};
      final duplicateChats = <String>{};
      final duplicateIds = <String>{};
      for (final entry in active.whereType<Map>()) {
        final chat = entry['chat'];
        final rid = entry['rid'];
        if (chat is String && chat.length <= 170 && !claimed.add(chat)) {
          duplicateChats.add(chat);
        }
        if (rid is String && _validHistoryTag(rid) && !ids.add(rid)) {
          duplicateIds.add(rid);
        }
      }
      for (final entry in active) {
        if (entry is! Map) continue;
        final chat = entry['chat'];
        final request = entry['rid'];
        if (entry.containsKey('rid') &&
            (!_validHistoryTag(request) || duplicateIds.contains(request))) {
          continue;
        }
        final generation = entry['generation'];
        final tries = entry['attempt'];
        final stamp = entry['at'];
        final taken = entry['taken'];
        final raw = entry['cursor'];
        if (chat is! String ||
            !_canRequestHistory(chat, peer) ||
            !_validHistoryWindow(peer, entry) ||
            (entry.containsKey('windowDays') &&
                entry['windowDays'] != _requestedHistoryDays(peer, chat)) ||
            duplicateChats.contains(chat) ||
            generation is! int ||
            tries is! int ||
            stamp is! int ||
            taken is! int ||
            entry['issue'] is! bool) {
          continue;
        }
        Set<String>? excluded;
        if (entry.containsKey('excluded')) {
          final ids = entry['excluded'];
          if (ids is! List ||
              ids.isEmpty ||
              ids.length > _HistoryAsk.maxExclusions ||
              !ids.every((id) => id is String && id.isNotEmpty && id.length <= 160)) {
            continue;
          }
          excluded = ids.cast<String>().toSet();
          if (excluded.length != ids.length) continue;
        }
        final binding = _historyBinding(chat);
        final cursor = raw is Map ? _olderHistoryCursor(raw, null) : null;
        if (raw != null && cursor == null) continue;
        final decision = _historyCore.restore(
          generation: generation,
          attempt: tries,
          taken: taken,
          sentUs: stamp,
          checkpointUs: at,
          nowUs: now.microsecondsSinceEpoch,
          saved: chat == 'saved',
          issue: entry['issue'] == true,
          cursor: cursor != null,
          tagged: request != null,
          current: binding != null && binding == entry['subject'],
          negotiated: request != null && _taggedHistory(peer),
          allowed: permitted,
        );
        if (decision == HistoryAction.cancel) continue;
        _historyTaken[chat] = max(_historyTaken[chat] ?? 0, taken);
        slots[chat] = _HistoryAsk(
          DateTime.fromMicrosecondsSinceEpoch(stamp, isUtc: true),
          cursor,
          tries,
          _historyCore.nextGeneration(),
          binding,
          request as String?,
          entry['windowDays'] as int?,
          scope,
        )
          ..excluded = excluded
          ..resume = entry['issue'] == true;
      }
      final queue = <String, _HistoryCandidate>{};
      final subjects = record['subjects'];
      _appendHistoryQueue(
        peer, scope, slots.length, claimed, queue, waiting,
        record.containsKey('subjects')
            ? HistoryOrigin.checkpoint
            : HistoryOrigin.legacy,
        subjects: subjects is List ? subjects : null,
      );
      if (slots.isEmpty && queue.isEmpty) continue;
      if (_historyInactive || !identical(profile, _contactApprovalOwner)) return;
      if (_historyAsked.containsKey(peer) || _historyScope(peer) != scope) continue;
      if (slots.length == active.length && queue.length == waiting.length) {
        complete++;
      }
      _historyScopes[peer] = scope;
      _historyAsked[peer] = slots.keys.toSet();
      _historyAskedAt[peer] = slots;
      _historyQueue[peer] = queue;
      _recoveringHistory[peer] = at;
    }
    if (_historyInactive || !identical(profile, _contactApprovalOwner)) return;
    // The next encrypted save must omit rejected permissions, including
    // when no other request survived to trigger the usual timeout write.
    if (complete != journal.length) _historyModified = true;
    _resumeHistoryRecovery(justChecked: permitted);
  }

  // The same admission rules apply after a client-only interval and a
  // process restart. Preserve each attempt's original age, even when the
  // user switches between several client-only modes before returning.
  void _suspendHistoryRecovery() {
    _cancelHistoryWaits();
    for (final timer in _historyTimers.values) {
      timer.cancel();
    }
    _historyTimers.clear();
    for (final entry in _historyAskedAt.entries) {
      final slots = entry.value;
      if (slots.isEmpty) continue;
      _recoveringHistory.putIfAbsent(
        entry.key,
        () => slots.values.map((turn) => turn.sentAt.microsecondsSinceEpoch).reduce(max),
      );
    }
  }

  bool _historyTurnAvailable(String peer) =>
      conestActive && !_historyInactive && !_recoveringHistory.containsKey(peer);

  void _resumeHistoryRecovery({bool justChecked = false}) {
    final profile = _contactApprovalOwner;
    if (_recoveringHistory.isEmpty ||
        !conestActive ||
        _historyInactive ||
        profile == null ||
        !_historySyncPermission.allowed) {
      return;
    }
    for (final peer in _recoveringHistory.keys.toList()) {
      final issued = _recoveringHistory[peer];
      final slots = _historyAskedAt[peer];
      if (issued == null || slots == null) continue;
      final owner = _historyOwner(peer, account: identity?.accountId);
      final now = justChecked ? null : _now().microsecondsSinceEpoch;
      // The clock or touch check may have cancelled this restore and
      // installed a fresh run for the same peer.
      if (!conestActive ||
          _historyInactive ||
          !identical(profile, _contactApprovalOwner) ||
          !identical(slots, _historyAskedAt[peer]) ||
          _recoveringHistory[peer] != issued) {
        continue;
      }
      bool expired(int sent, int generation, int tries) {
        if (now == null) return false;
        final age = _recoveryAge(now, sent);
        return age == null ||
            _historyCore.recover(generation, tries, age, true, true) ==
                HistoryAction.cancel;
      }

      _recoveringHistory.remove(peer);
      if (owner == null ||
          _historyScope(peer) != _historyScopes[peer] ||
          expired(issued, 1, 1)) {
        _retireHistoryRequests(peer: peer);
        continue;
      }
      if (now != null) {
        // A younger slot may keep the peer checkpoint valid. Recheck
        // each sent request before the retry planner clamps its age.
        slots.removeWhere((chat, slot) {
          if (!expired(
            slot.sentAt.microsecondsSinceEpoch,
            slot.generation,
            slot.tries,
          )) {
            return false;
          }
          _historyAsked[peer]?.remove(chat);
          _historyModified = true;
          return true;
        });
      }
      // A sent request can still be in the encrypted outbox. Preserve its
      // attempt count and timeout instead of duplicating it on every launch.
      _checkHistoryAsks(peer);
    }
  }
}

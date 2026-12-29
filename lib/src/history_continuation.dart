part of 'messenger_controller.dart';

const _historyIdTrial = bool.fromEnvironment(
  'CONEST_M33_HISTORY_IDS',
  defaultValue: bool.fromEnvironment('CONEST_RAW_CANARY') ||
      String.fromEnvironment('CONEST_BUILD_CHANNEL') == 'canary',
);
const _historyWindowTrial = _historyIdTrial && bool.fromEnvironment(
  'CONEST_M33_HISTORY_WINDOW',
  defaultValue: bool.fromEnvironment('CONEST_RAW_CANARY') ||
      String.fromEnvironment('CONEST_BUILD_CHANNEL') == 'canary',
);
final _historyTag = RegExp(r'^req-[0-9a-f]{20}$');
bool _validHistoryTag(Object? id) =>
    id is String && id.length == 24 && _historyTag.hasMatch(id);

extension _HistoryCorrelation on MessengerController {
  bool _historyTagsAdvertised(String peer) {
    if (!_historyIdTrial || _historyInactive) return false;
    final device = _contactByDeviceId(peer);
    return device != null &&
        device.featureCapabilityVersion >= 1 &&
        device.featureCapabilities.contains(
          ApplicationCapability.ownHistoryRequestV1,
        );
  }

  _HistoryOwner? _taggedHistoryOwner(String peer) =>
      _historyTagsAdvertised(peer)
          ? _historyOwner(peer, account: identity?.accountId)
          : null;

  bool _taggedHistory(String peer) => _taggedHistoryOwner(peer) != null;

  // Called only for a separately authenticated, tagged sibling.
  bool _historyWindowPeer(String peer) =>
      _historyWindowTrial &&
      _contactByDeviceId(peer)?.featureCapabilities.contains(
        ApplicationCapability.ownHistoryWindowV1,
      ) == true;

  // Advertise a finite age only when it can reduce the peer's existing
  // outbound cap. Older siblings see their original request verbatim.
  int? _requestedHistoryDays(String peer, String chat) {
    final me = identity;
    if (me == null || chat.startsWith('group:') || !_historyWindowPeer(peer)) {
      return null;
    }
    final prefs = _effectiveHistoryLimits(me);
    final saved = chat == 'saved' || chat == me.deviceId;
    if (prefs.amount(saved ? SyncCategory.saved : SyncCategory.messages) != SyncAmount.recent) {
      return null;
    }
    return saved || prefs.windowDays < OwnDeviceSyncPrefs.defaultWindowDays
        ? prefs.windowDays : null;
  }

  Duration? _historyPairWindow(String chat, Object? requested) {
    final local = _historyServingWindow(chat);
    if (requested is! int || chat.startsWith('group:')) return local;
    final peer = Duration(days: requested);
    return local == null || peer < local ? peer : local;
  }

  bool _validHistoryWindow(String peer, Map item) {
    if (!item.containsKey('windowDays')) return true;
    final chat = item['chat'];
    final days = item['windowDays'];
    return item['rid'] != null &&
        chat is String &&
        !chat.startsWith('group:') &&
        days is int &&
        OwnDeviceSyncPrefs.windowChoices.contains(days) &&
        _historyWindowPeer(peer);
  }

  Map<String, Object?>? _boundedHistoryRequest(Object? raw, String peer) {
    if (raw is! Map) return null;
    final chat = raw['chat'];
    if (chat is! String || chat.isEmpty || chat.length > 170 ||
        !_ownSyncAllowsHistory(chat, peer: peer)) {
      return null;
    }
    final rid = raw['rid'];
    if (raw.containsKey('rid') &&
        (!_validHistoryTag(rid) || !_taggedHistory(peer))) {
      return null;
    }
    if (!_validHistoryWindow(peer, raw)) return null;
    final days = raw['windowDays'];
    final cursor = raw['cursor'];
    // A negotiated request identifies one specific range. Treating a bad
    // continuation as a first page could spend a grant on the wrong rows.
    // Preserve the deployed parser for untagged peers.
    if (rid != null && raw.containsKey('cursor')) {
      if (cursor is! Map ||
          (cursor.containsKey('id') && cursor['id'] is! String)) {
        return null;
      }
      final checked = _olderHistoryCursor(cursor, null);
      if (checked == null) return null;
      return {'chat': chat, 'rid': rid, 'windowDays': ?days, 'cursor': checked};
    }
    final at = cursor is Map && cursor['at'] is String
        ? cursor['at'] as String
        : null;
    final id = cursor is Map && cursor['id'] is String
        ? cursor['id'] as String
        : '';
    if ((at != null && at.length > 64) || id.length > 160) return null;
    return {
      'chat': chat,
      'rid': ?rid,
      'windowDays': ?days,
      if (at != null && DateTime.tryParse(at) != null)
        'cursor': {'at': at, if (id.isNotEmpty) 'id': id},
    };
  }

  bool _matchesHistoryId(
    String peer,
    String? expected,
    Map event,
    int? days,
    String? scope,
  ) {
    if (!_validHistoryWindow(peer, event) || days != event['windowDays']) return false;
    if (expected == null) return !event.containsKey('rid');
    return expected == event['rid'] &&
        _taggedHistory(peer) &&
        scope != null &&
        scope == _historyScopes[peer] &&
        scope == _historyScope(peer);
  }

  // A queued request can outlive a slot or the entire account. Check
  // immediately before transport handoff, including a retry after restart.
  bool _currentHistoryIds(String? peer, Map<String, Object?> event) {
    final type = event['type'];
    if (type == 'history_page') {
      if (event.containsKey('windowDays') &&
          (peer == null || !_validHistoryWindow(peer, event))) {
        return false;
      }
      return !event.containsKey('rid') ||
          (peer != null &&
              _validHistoryTag(event['rid']) &&
              _taggedHistory(peer));
    }
    if (type != 'history_req' && type != 'history_wait') return true;
    final rows = event['chats'];
    if (rows is! List || rows.length > 32) return false;
    for (final item in rows) {
      if (item is! Map) continue;
      if (item.containsKey('windowDays') &&
          (peer == null || !_validHistoryWindow(peer, item))) {
        return false;
      }
      // A retry can carry several group cursors. Check each group even
      // when the original sibling predates request IDs or we are merely
      // refusing a request. Preserve opaque legacy names outside the group
      // namespace, but never let a missing grp- record restore authority.
      final chat = item['chat'];
      if (chat is String &&
          chat.startsWith('group:') &&
          (chat.startsWith('group:grp-') ||
              _historyGroup(chat.substring(6)) != null) &&
          (peer == null || !_ownSyncAllowsHistory(chat, peer: peer))) {
        return false;
      }
      if (!item.containsKey('rid')) continue;
      if (peer == null ||
          !_validHistoryTag(item['rid']) ||
          !_taggedHistory(peer)) {
        return false;
      }
      if (type == 'history_wait') continue;
      final slot = _historyAskedAt[peer]?[chat];
      if (chat is! String ||
          !_canRequestHistory(chat, peer) ||
          _historyScopes[peer] != _historyScope(peer)) {
        return false;
      }
      if (slot != null) {
        if (slot.requestId != item['rid'] ||
            slot.scope == null ||
            slot.scope != _historyScopes[peer] ||
            slot.windowDays != item['windowDays'] ||
            slot.binding != _historyBinding(chat) ||
            !_sameHistoryCursor(slot.cursor, item['cursor'])) {
          return false;
        }
      } else {
        final reply = _deferredReplies[peer];
        if (reply == null ||
            reply.chat != chat ||
            reply.requestId != item['rid'] ||
            reply.windowDays != item['windowDays'] ||
            !_deferredCurrent(peer, reply)) {
          return false;
        }
      }
    }
    return true;
  }
}

// One slot per existing active request. A retry of that cursor must also
// persist an imported page, even if every row is now a local duplicate.
class _HistoryAsk {
  _HistoryAsk(
    this.sentAt,
    this.cursor,
    this.tries,
    this.generation,
    this.binding,
    this.requestId,
    this.windowDays,
    this.scope,
  );
  final DateTime sentAt;
  final Object? cursor;
  final int tries;
  final int generation;
  final String? binding;
  final String? requestId;
  final int? windowDays;
  // Another chat for the same peer may retry under a newer sharing policy.
  // Its refreshed recovery fingerprint cannot authorize this request.
  final String? scope;
  int? dirty;

  // Deletions made while this pull was outstanding travel with the
  // request, including retries. They never enter a request sent to a peer.
  static const maxExclusions = 64;
  Set<String>? excluded;
  bool restoreAllowed = true;

  void exclude(String id) {
    final ids = excluded ??= <String>{};
    if (ids.length >= maxExclusions && !ids.contains(id)) {
      // Do not recover a request if its guard would have to be truncated.
      restoreAllowed = false;
      return;
    }
    ids.add(id);
  }

  // A prepared page already occupies this request while the vault write
  // is pending. A second event dispatched before that page cannot answer
  // the continuation, even though its request has yet to be issued.
  int get replyGeneration => dirty ?? generation;

  _HistoryAdvance? prepared;
  bool resume = false;
  // A retry rotates the request id and starts its own wait generation.
  bool waitScheduled = false;

  // Non-null only during a live negotiated continuation timer. The
  // encrypted checkpoint retains the ordinary attempt until actual wake.
  int? cursorRetry;

  // Only for the lifetime of this pull. A replaced conversation invalidates
  // the index. Do not retain snapshots or carry ids across an owner change.
  (WeakReference<List<ChatMessage>>, Set<String>)? index;
}

// At most one entry per admitted event in this authenticated bundle. Only the
// last marker on a still-live slot can advance it after a successful write.
class _HistoryAdvance {
  _HistoryAdvance(
    this.chat,
    this.ask,
    this.wait,
    this.cursor,
    this.profile,
    this.prefs,
    this.subject,
    this.marker,
  );
  final String chat;
  final _HistoryAsk ask;
  final Timer? wait;
  // Null completes a final page instead of requesting the next one.
  final Map? cursor;
  final Object profile;
  final OwnDeviceSyncPrefs prefs;
  final Object? subject;
  final int marker;
}

// Verify the actual snapshot passed to the vault, after synchronous pruning
// and any injected clock callbacks. Keep no extra snapshot across the await.
class _HistoryWrite {
  _HistoryWrite(VaultSnapshot source)
    : _rows = source.conversations,
      _identity = source.identity;
  List<ConversationRecord>? _rows;
  IdentityRecord? _identity;
  bool captured = false;

  void observe(VaultSnapshot snapshot) {
    captured =
        identical(_rows, snapshot.conversations) &&
        identical(_identity, snapshot.identity);
    _rows = null;
    _identity = null;
  }
}

extension _HistoryContinuation on MessengerController {
  Object? _historySubject(String chat) => chat == 'saved'
      ? null
      : chat.startsWith('group:')
      ? _groupById(chat.substring(6))
      : _contactByDeviceId(chat);

  // Route, display and reachability updates replace the contact object
  // while a page is being flushed. Keep its exact durable chat binding and
  // live trust decision. A new pairing or a new key cannot finish the turn.
  bool _sameHistorySubject(_HistoryAdvance page) {
    final prior = page.subject;
    final live = _historySubject(page.chat);
    if (identical(prior, live)) return true;
    return prior is ContactRecord &&
        live is ContactRecord &&
        prior.canSendOutbound &&
        live.canSendOutbound &&
        !prior.accountKeysDiffer &&
        !live.accountKeysDiffer &&
        prior.accountKeyBase64 == live.accountKeyBase64 &&
        prior.pairingRequestId == live.pairingRequestId &&
        prior.trustedAt == live.trustedAt &&
        page.ask.binding != null &&
        page.ask.binding == _historyBinding(page.chat);
  }

  Future<void> _commitHistoryPages(
    String peer,
    List<_HistoryAdvance> pages,
    bool Function() currentLink,
    bool changed,
  ) => _historyCore.commit(pages, () async {
    final write = _HistoryWrite(_snapshot);
    await _saveSnapshotSilently(notify: changed, historyWrite: write);
    return write.captured;
  }, (page) => _advancePersistedHistory(peer, page, currentLink));

  void _advancePersistedHistory(
    String peer,
    _HistoryAdvance page,
    bool Function() currentLink,
  ) {
    final snapshot = _snapshot;
    final now = _now();
    final chat = page.chat;
    final allowed = _historySyncPermission.allowed && currentLink();
    final active = _historyAskedAt[peer]?[chat];
    final valid =
        allowed &&
        _historyTurnAvailable(peer) &&
        identical(snapshot, _snapshot) &&
        identical(page.profile, _contactApprovalOwner) &&
        identical(page.prefs, identity?.connectivity.ownDeviceSync) &&
        identical(_historyWaits[(peer, chat)], page.wait) &&
        _historyAsked[peer]?.contains(chat) == true &&
        _ownSyncAllowsHistory(chat, peer: peer) &&
        _sameHistorySubject(page);
    final decision = _historyCore.persisted(
      active?.generation ?? 0,
      active?.dirty ?? 0,
      page.ask.generation,
      page.marker,
      valid,
      page.cursor == null,
    );
    if (decision == HistoryAction.ignore) return;
    // The just-committed checkpoint already omits a finished slot. Only
    // newly issued requests need another checkpoint.
    _cancelHistoryWait(peer, chat);
    if (decision == HistoryAction.complete) {
      _historyAsked[peer]!.remove(chat);
      _historyAskedAt[peer]!.remove(chat);
      _pumpHistory(peer);
    } else if (decision == HistoryAction.advance) {
      _askHistory(peer, chat, cursor: page.cursor, sampled: now);
    }
  }

  /// Asks [deviceId] for the recent history of every chat shown here.
  void _requestHistoryFrom(String deviceId) {
    if (_historyInactive || !conestActive) return;
    _cancelHistoryWaits(deviceId: deviceId);
    _historyTimers.remove(deviceId)?.cancel();
    _historyAskedAt.remove(deviceId);
    _historyScopes.remove(deviceId);
    _recoveringHistory.remove(deviceId);
    _historyModified = true;
    _historyQueue[deviceId] = {};
    _historyAsked[deviceId] = {};
    _queueHistory(deviceId, _historyChats);
  }

  /// Asks for the next chats while fewer than a few are under way.
  void _pumpHistory(String deviceId) {
    final queue = _historyQueue[deviceId];
    final asked = _historyAsked[deviceId];
    if (!_historyTurnAvailable(deviceId) || queue == null || asked == null) return;
    while (_historyCore.ready(asked.length, queue.length) > 0) {
      final chat = queue.keys.first;
      final candidate = queue.remove(chat)!;
      _historyModified = true;
      // The catalog can outlive a contact or a group's delegation to
      // this sibling. _askHistory rechecks each popped name before use.
      _cancelHistoryWait(deviceId, chat);
      asked.add(chat);
      _askHistory(deviceId, chat, queued: candidate);
      if (!_historyTurnAvailable(deviceId) || !identical(_historyAsked[deviceId], asked)) return;
    }
    // A pump can immediately fill the vacated slot. Stop only when no
    // ordinary requests remain, keeping both the empty set and long waits.
    if (asked.isEmpty) {
      _historyTimers.remove(deviceId)?.cancel();
      _historyAskedAt.remove(deviceId);
    }
  }

  void _armHistoryTimer(String deviceId, [Duration? remaining]) {
    if (_historyTimers.containsKey(deviceId) || !_historyTurnAvailable(deviceId)) return;
    late final Timer timer;
    timer = Timer(remaining ?? MessengerController.historyAskTimeout, () {
      if (identical(_historyTimers[deviceId], timer)) {
        _checkHistoryAsks(deviceId);
      }
    });
    _historyTimers[deviceId] = timer;
  }

  void _askHistory(
    String deviceId,
    String chat, {
    Object? cursor,
    int tries = 1,
    SavedHistoryRequest? manual,
    DateTime? sampled,
    _HistoryCandidate? queued,
  }) {
    if (!_historyTurnAvailable(deviceId)) return;
    if (!_canRequestHistory(chat, deviceId)) {
      _historyAsked[deviceId]?.remove(chat);
      _historyAskedAt[deviceId]?.remove(chat);
      return;
    }
    _deferredReplies.remove(deviceId);
    final asks = _historyAsked[deviceId];
    final now = sampled ?? _now();
    final tagged = _taggedHistory(deviceId);
    if (asks == null ||
        !asks.contains(chat) ||
        !identical(asks, _historyAsked[deviceId])) {
      return;
    }
    if (!_historyTurnAvailable(deviceId)) {
      // A callback switched modes between popping a queued name and
      // issuing its first request. No attempt has been spent on it.
      if (!conestActive && !_historyInactive && _historyAskedAt[deviceId]?[chat] == null) {
        asks.remove(chat);
        final scope = _historyScope(deviceId);
        final binding = _historyBinding(chat);
        if (binding != null) {
          (_historyQueue[deviceId] ??= {})[chat] =
              queued ?? (subject: binding, scope: scope);
        }
        _historyAskedAt[deviceId] ??= {};
        _recoveringHistory.putIfAbsent(deviceId, () => now.microsecondsSinceEpoch);
        if (scope != null) _historyScopes.putIfAbsent(deviceId, () => scope);
        _historyModified = true;
      }
      return;
    }
    if (!_canRequestHistory(chat, deviceId)) {
      asks.remove(chat);
      _historyAskedAt[deviceId]?.remove(chat);
      return;
    }
    final turns = _historyAskedAt[deviceId] ??= {};
    final prior = turns[chat];
    final binding = _historyBinding(chat);
    final scope = _historyScope(deviceId);
    // Sampling the clock can run application callbacks. A fresh request
    // must not adopt a different contact or grant from the queued name.
    if (queued != null && (queued.subject != binding || queued.scope != scope)) {
      asks.remove(chat);
      return;
    }
    if (scope != null) _historyScopes[deviceId] = scope;
    _historyModified = true;
    final turn = _HistoryAsk(
      now,
      cursor,
      tries,
      _historyCore.nextGeneration(),
      binding,
      tagged ? _randomId('req') : null,
      tagged ? _requestedHistoryDays(deviceId, chat) : null,
      scope,
    );
    if (tries > 1 && prior?.dirty != null && identical(prior!.cursor, cursor)) {
      turn.dirty = _historyCore.nextGeneration();
    }
    if (prior != null && prior.binding == binding) {
      turn.index = prior.index;
      turn.excluded = prior.excluded;
      turn.restoreAllowed = prior.restoreAllowed;
    }
    turns[chat] = turn;
    historyAsksForTesting++;
    _armHistoryTimer(deviceId);
    _syncToOwnDevices(
      {
        'type': 'history_req',
        'chats': [
          {
            'chat': chat,
            'cursor': ?cursor,
            'rid': ?turn.requestId,
            'windowDays': ?turn.windowDays,
          },
        ],
      },
      only: deviceId,
      manual: manual,
    );
  }

  /// Chats asked of [deviceId] with no page back in time: asked again, or
  /// given up after a few tries.
  void _checkHistoryAsks(String deviceId) {
    _historyTimers.remove(deviceId);
    final asked = _historyAsked[deviceId];
    final at = _historyAskedAt[deviceId];
    if (!_historyTurnAvailable(deviceId) || asked == null || at == null) return;
    bool current() =>
        _historyTurnAvailable(deviceId) &&
        identical(asked, _historyAsked[deviceId]) &&
        identical(at, _historyAskedAt[deviceId]);
    final now = _now();
    if (!current()) return;
    // All four decisions use one clock sample. On recovery or when a
    // younger request survives a timeout, preserve its remaining deadline.
    final active = [
      for (final chat in asked)
        if (at[chat] case final turn?) (chat, turn),
    ];
    bool eligible(String chat, _HistoryAsk turn) =>
        _canRequestHistory(chat, deviceId) &&
        (turn.binding == null || turn.binding == _historyBinding(chat));
    // A held continuation already has its own wakeup. Keep processing
    // other chats and retire an invalidated turn through the normal path.
    active.removeWhere((entry) =>
        entry.$2.cursorRetry != null && eligible(entry.$1, entry.$2));
    final plan = HistoryWindow.plan(MessengerController.historyAskTimeout, [
      for (final (chat, turn) in active)
        (
          age: now.difference(turn.sentAt),
          attempt: turn.tries,
          eligible: eligible(chat, turn),
          issue: turn.resume,
        ),
    ]);
    if (!current()) return;
    if (plan.wakeAfter case final delay?) _armHistoryTimer(deviceId, delay);
    for (var index = 0; index < active.length; index++) {
      final (chat, turn) = active[index];
      if (!identical(at[chat], turn)) continue;
      final decision = plan[index];
      if (decision == HistoryTurn.wait) continue;
      if (decision == HistoryTurn.cancel || !eligible(chat, turn)) {
        _historyModified = true;
        if (turn.cursorRetry != null) _cancelHistoryWait(deviceId, chat);
        asked.remove(chat);
        at.remove(chat);
        continue;
      }
      _askHistory(
        deviceId,
        chat,
        cursor: turn.cursor,
        sampled: now,
        tries: decision == HistoryTurn.issue ? 1 : turn.tries + 1,
      );
      if (!current()) return;
    }
    _pumpHistory(deviceId);
    if (current() && asked.any((chat) => at[chat]?.cursorRetry == null)) {
      _armHistoryTimer(deviceId);
    }
    if (asked.isEmpty && _historyModified && !_historyInactive) {
      unawaited(
        _saveSnapshotSilently(
          notify: false,
          debounce: true,
        ).catchError((Object _) {}),
      );
    }
  }

  /// A page of [chat]'s history from [sender], when asked for: what is not
  /// here yet is added, already read; the next page is asked for while
  /// there is more (through pages that were all here already, too).
  bool _importHistoryPage(
    ContactRecord sender,
    Map<String, dynamic> event, {
    int? atDispatch,
    int? encodedBytes,
    void Function(_HistoryAdvance)? afterWrite,
  }) {
    if (!_historyTurnAvailable(sender.deviceId)) return false;
    final me = identity;
    final chat = event['chat'];
    final raw = event['messages'];
    final original = _historyAskedAt[sender.deviceId]?[chat];
    final late = original == null ? _deferredReplies[sender.deviceId] : null;
    if (!_matchesHistoryId(
      sender.deviceId,
      original?.requestId ?? late?.requestId,
      event,
      original?.windowDays ?? late?.windowDays,
      original?.scope ?? late?.scope,
    )) {
      return false;
    }
    if (atDispatch != null &&
        original != null &&
        !_historyCore.canReply(original.replyGeneration, atDispatch)) {
      return false;
    }
    if (chat is String && !_ownSyncAllowsHistory(chat, peer: sender.deviceId)) {
      _cancelHistoryWait(sender.deviceId, chat);
      _historyAsked[sender.deviceId]?.remove(chat);
      _historyAskedAt[sender.deviceId]?.remove(chat);
      _historyQueue[sender.deviceId]?.remove(chat);
      _historyModified = true;
      _pumpHistory(sender.deviceId);
      if (_historyAsked[sender.deviceId]?.isEmpty ?? true) {
        _historyTimers.remove(sender.deviceId)?.cancel();
      }
      return false;
    }
    // A reply cannot create its own authorization after a restart.
    final asked = _historyAsked[sender.deviceId];
    if (me == null || chat is! String || raw is! List || asked == null) {
      return false;
    }
    _DeferredReply? deferred;
    if (!asked.contains(chat)) {
      deferred = _deferredReplies[sender.deviceId];
      if (deferred == null || !deferred.accepted || deferred.chat != chat) {
        return false;
      }
      // A dispatch already in progress before handoff cannot be a reply.
      // Leave the single permission for a page sent after this retry.
      if (atDispatch == null ||
          !_historyCore.canReply(deferred.issued ?? 0, atDispatch)) {
        return false;
      }
      // The first matching page uses this permission even if empty or invalid.
      // No later page can reuse it while the initial one is being parsed.
      deferred.accepted = false;
      if (!_deferredCurrent(
        sender.deviceId,
        deferred,
        rows: raw.length,
        terminal: event['more'] == false,
      )) {
        return false;
      }
    }
    final historyOwner = _contactApprovalOwner;
    final slot = _historyAskedAt[sender.deviceId]?[chat];
    if (afterWrite != null && slot == null && deferred == null) {
      return false;
    }
    if (slot != null &&
        afterWrite != null &&
        slot.binding != _historyBinding(chat)) {
      return false;
    }
    final held = _historyMessages(chat);
    if (held == null) {
      if (deferred != null) return false;
      _cancelHistoryWait(sender.deviceId, chat);
      asked.remove(chat);
      _historyAskedAt[sender.deviceId]?.remove(chat);
      _historyModified = true;
      _pumpHistory(sender.deviceId);
      return false;
    }
    if (encodedBytes != null && !_recordReceivedPage(sender, encodedBytes)) {
      return false;
    }
    // Ordinary peers echo no request ID. A reply for an earlier range
    // must not import rows or end the current continuation, even on retry.
    final requested = slot?.cursor;
    final subject = _historySubject(chat);
    final before = requested is Map
        ? DateTime.parse(requested['at'] as String)
        : null;
    final beforeId = requested is Map ? requested['id'] as String? ?? '' : '';
    final cursor = event['cursor'];
    final directNext = cursor is Map
        ? _olderHistoryCursor(cursor, requested)
        : null;
    // A negotiated frame must fit what its producer can actually send.
    // Charge received bytes even on refusal. A malformed frame cannot
    // import a valid prefix, spend a row slot, or finish a request.
    final tagged = event.containsKey('rid');
    if (tagged && !HistoryInbound.admits(
      raw,
      limit: MessengerController.historyPageMessages,
      more: event['more'],
      cursor: !event.containsKey('cursor')
          ? null
          : directNext != null && cursor is Map &&
              (!cursor.containsKey('id') || cursor['id'] is String),
    )) {
      return false;
    }
    var crossed =
        before != null &&
        ((cursor != null && directNext == null) ||
            raw.length > MessengerController.historyPageMessages * 2);
    // A tagged producer visits strictly descending timestamp/id pairs.
    // The request cursor is exclusive. The response cursor is inclusive
    // and may be older than every encoded row if the producer skipped one.
    var ceiling = before;
    var ceilingId = beforeId;
    final pageIds = tagged && raw.length > 1 ? <String>{} : null;
    final previous = slot?.index;
    late final known = previous != null && identical(previous.$1.target, held)
        ? previous.$2
        : {for (final message in held) message.id};
    final now = _now().toUtc();
    var participants = _DirectHistoryParticipants(this, chat);
    final imported = <ChatMessage>[];
    var remaining = MessengerController._historyPageChars;
    for (final item in raw.take(MessengerController.historyPageMessages * 2)) {
      if (crossed) break;
      if (deferred != null &&
          (item is! String || (remaining -= item.length) < 0)) {
        return false;
      }
      if (item is! String ||
          item.length > MessengerController._historyPageChars) {
        continue;
      }
      final ChatMessage message;
      try {
        final json = jsonDecode(item) as Map<String, dynamic>;
        // No time from another device's clock lies ahead of this one's.
        final created = DateTime.tryParse(json['createdAt'] as String? ?? '');
        // Preserve wire order before clamping future dates or ignoring a
        // duplicate of a previously *stored* message.
        if (tagged) {
          final id = json['id'];
          if (created == null ||
              id is! String ||
              id.isEmpty ||
              pageIds?.add(id) == false) {
            return false;
          }
          if (ceiling != null &&
              !_historyCore.before(
                created,
                ceiling,
                created.isAtSameMomentAs(ceiling) ? id.compareTo(ceilingId) : 0,
              )) {
            return false;
          }
          ceiling = created;
          ceilingId = id;
        } else if (before != null &&
            created != null &&
            (created.isAfter(before) ||
                (created.isAtSameMomentAs(before) &&
                    (json['id'] as String).compareTo(beforeId) >= 0))) {
          crossed = true;
          break;
        }
        if (created != null && created.isAfter(now)) {
          json['createdAt'] = now.toIso8601String();
        }
        message = ChatMessage.fromJson(json, forSync: true);
      } catch (_) {
        if (deferred != null || tagged) return false;
        continue;
      }
      if (deferred != null &&
          (message.attachment != null ||
              message.poll != null ||
              message.groupFile != null ||
              message.deleted)) {
        return false;
      }
      if (known.contains(message.id) ||
          (slot?.excluded ?? deferred?.excluded)?.contains(message.id) == true ||
          !_historyMessageFits(chat, message, participants)) {
        continue;
      }
      // Import metadata first. Fetch bytes only if this profile has opted
      // into the matching media or file category for history.
      final attached = message.attachment;
      if (attached != null) {
        // Validation consults the injected clock. Never carry cached contact
        // lookups across a callback.
        participants = _DirectHistoryParticipants(this, chat);
        try {
          // Saved keeps everything, however old.
          _validateIncomingAttachmentDescriptor(
            attached,
            allowOld: chat == 'saved',
          );
        } catch (_) {
          continue;
        }
        if (chat.startsWith('group:')) continue;
      }
      final arrived = message.receivedAt ?? message.createdAt;
      imported.add(
        message.copyWith(receivedAt: arrived.isAfter(now) ? now : arrived),
      );
    }
    if (tagged && raw.isNotEmpty && directNext != null &&
        _historyCore.before(
          ceiling!,
          DateTime.parse(directNext['at']!),
          ceilingId.compareTo(directNext['id'] ?? ''),
        )) {
      return false;
    }
    // Descriptor validation can consult external state. Recheck the current
    // preference after parsing the entire page, immediately before admission.
    {
      if (!identical(subject, _historySubject(chat))) return false;
      if (crossed) {
        if (tagged) return false;
        imported.clear();
      }
      // Even an empty page can change the pending request or ask again.
      // No rows means no current history scan is needed for an append.
      final admissionTime = imported.isEmpty ? now : _now().toUtc();
      final currentHeld = imported.isEmpty ? held : _historyMessages(chat);
      final current = identity;
      if (!_historyTurnAvailable(sender.deviceId) ||
          historyOwner == null ||
          !identical(historyOwner, _contactApprovalOwner) ||
          current == null ||
          current.deviceId != me.deviceId ||
          current.accountId != me.accountId ||
          current.accountKeyPublicBase64 != me.accountKeyPublicBase64 ||
          !_ownSyncAllowsHistory(chat, peer: sender.deviceId) ||
          !identical(subject, _historySubject(chat)) ||
          !identical(_historyAsked[sender.deviceId], asked) ||
          !identical(_historyAskedAt[sender.deviceId]?[chat], slot) ||
          (deferred == null
              ? !asked.contains(chat)
              : !_deferredCurrent(sender.deviceId, deferred)) ||
          !identical(currentHeld, held)) {
        return false;
      }
      imported.removeWhere(
        (message) => !_withinLocalHistoryWindow(chat, message, admissionTime),
      );
    }
    if (deferred != null) _deferredReplies.remove(sender.deviceId);
    final appended = _appendDirectHistoryBatch(chat, me, held, imported);
    if (slot != null && appended != null) {
      // The new list belongs to the controller and cannot be mutated by
      // callers. Leave exceptionally large chats uncached between events.
      slot.index = appended.length <= 100000
          ? (WeakReference(appended), known..addAll(imported.map((m) => m.id)))
          : null;
    }
    for (final message in appended != null ? const <ChatMessage>[] : imported) {
      if (chat.startsWith('group:')) {
        _upsertGroupMessage(chat.substring(6), message);
      } else {
        final chatId = chat == 'saved' ? me.deviceId : chat;
        _upsertMessage(chatId, message);
        if (message.attachment != null) {
          unawaited(
            _fetchFileFromOwnDevice(
              sender,
              chatId,
              message,
              detailsOnly: !_automaticOwnFile(
                chatId,
                message.attachment!,
                history: true,
                messageTime: message.createdAt,
              ),
            ).catchError((Object _) {}),
          );
        }
      }
    }
    _markHistoryRead(chat, imported);
    final advances = event['more'] == true && directNext != null;
    final taken = HistoryInbound.progress(
      _historyTaken[chat] ?? 0, raw.length,
      saved: chat == 'saved', advances: advances,
    );
    _historyModified = true;
    _historyTaken[chat] = taken;
    if (deferred != null) return imported.isNotEmpty;
    final active = _historyAskedAt[sender.deviceId]?[chat];
    final changed = imported.isNotEmpty;
    if (!identical(slot, active)) return changed;
    final track = afterWrite != null && active != null;
    final decision = _historyCore.prepare(
      generation: active?.generation ?? 0,
      tries: active?.tries ?? 0,
      pending: track ? active.dirty ?? 0 : 0,
      rows: raw.length,
      taken: taken,
      saved: chat == 'saved',
      crossed: crossed,
      more: advances,
      terminal:
          event['more'] == false &&
          raw.length <= MessengerController.historyPageMessages,
      // A paid reply changes the encrypted ledger even when every row is
      // already present. Commit its debit and cursor together before
      // handing the slot to another chat or issuing the next request.
      changed: track && (changed || (encodedBytes != null && !crossed)),
    );
    if (decision == HistoryAction.ignore) {
      if (track && changed) {
        active.dirty = _historyCore.nextGeneration();
        active.prepared = null;
      }
      return changed;
    }
    if (decision == HistoryAction.persistNext ||
        decision == HistoryAction.persistLast) {
      if (!track) return changed;
      final marker = _historyCore.nextGeneration();
      active.dirty = marker;
      final proposal = _HistoryAdvance(
        chat,
        active,
        _historyWaits[(sender.deviceId, chat)],
        decision == HistoryAction.persistLast ? null : directNext,
        historyOwner,
        me.connectivity.ownDeviceSync,
        subject,
        marker,
      );
      active.prepared = proposal;
      afterWrite(proposal);
      return changed;
    }
    if (decision == HistoryAction.advance) {
      _cancelHistoryWait(sender.deviceId, chat);
      _askHistory(sender.deviceId, chat, cursor: directNext);
      return changed;
    }
    _cancelHistoryWait(sender.deviceId, chat);
    asked.remove(chat);
    _historyAskedAt[sender.deviceId]?.remove(chat);
    _pumpHistory(sender.deviceId);
    return imported.isNotEmpty;
  }
}

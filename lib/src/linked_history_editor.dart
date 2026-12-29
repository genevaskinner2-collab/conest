part of 'messenger_controller.dart';

/// Date limits and category choices bound to the profile and signed device
/// list that opened the editor. Date-only edits cannot enable categories.
final class LinkedHistoryEditor {
  LinkedHistoryEditor._(this._controller, IdentityRecord me)
    : _profile = _controller._contactApprovalOwner,
      _owner = _controller._directInboxOwner,
      _devices = me.accountDeviceList,
      _connection = me.connectivity,
      _network = _controller._fastNetworkTurn,
      _before = me.connectivity.ownDeviceSync;

  final MessengerController _controller;
  final Object? _profile;
  final Object _owner;
  final Object? _devices;
  final GlobalConnectivityPreferences _connection;
  final Object _network;
  final OwnDeviceSyncPrefs _before;

  int get days => _before.windowDays;
  bool get savedAll => _before.amount(SyncCategory.saved) == SyncAmount.all;

  bool get _sameOwner =>
      !_controller._disposed &&
      identical(_owner, _controller._directInboxOwner);
  bool get _sameView =>
      _sameOwner &&
      identical(_profile, _controller._contactApprovalOwner) &&
      identical(_devices, _controller.identity?.accountDeviceList);
  bool get current =>
      _sameView &&
      _controller._pendingHistoryLimits == null &&
      identical(_before, _controller.identity?.connectivity.ownDeviceSync);

  Map<SyncCategory, SyncAmount> get categories => _before.categories;
  bool get sharesSettings => _connection.shareSettings;
  Map<SyncCategory, SyncAmount> presetChoices(OwnDeviceSyncMode preset) =>
      _before.presetChoices(preset, shareSettings: sharesSettings);

  bool get categoriesCurrent =>
      current &&
      _controller.conestActive &&
      identical(_network, _controller._fastNetworkTurn) &&
      identical(_connection, _controller.identity?.connectivity);

  Set<SyncCategory>? expansions(
    Map<SyncCategory, SyncAmount> choices, {
    int? days,
  }) => _before.planCategories(
    choices,
    shareSettings: sharesSettings,
    days: days,
  )?.expanded;

  /// Publish only the categories reviewed on this device. Existing manual
  /// download grants and the independent settings-sharing choice stay local.
  Future<bool> saveCategories(
    Map<SyncCategory, SyncAmount> choices, {
    int? days,
    OwnDeviceSyncMode preset = OwnDeviceSyncMode.custom,
    bool confirmed = false,
    bool Function()? visible,
  }) async {
    if (!categoriesCurrent) return false;
    final plan = _before.planCategories(
      choices,
      shareSettings: sharesSettings,
      days: days,
      preset: preset,
      confirmed: confirmed,
    );
    if (plan == null || !plan.allowed) return false;
    if (identical(plan.next, _before)) return true;
    final c = _controller;
    var next = _connection.copyWith(ownDeviceSync: plan.next);
    final tell = c._sharedSettingsChanged(_connection, next);
    if (tell) next = c._stampSharedSettings(_connection, next);
    if (!categoriesCurrent) return false;
    await c._publishVaultDecision(
      current: () => categoriesCurrent,
      withinWindow: visible,
      apply: (vault) => vault.copyWith(
        identity: vault.identity!.copyWith(connectivity: next),
      ),
    );
    if (!_sameView || !identical(c.identity?.connectivity, next)) return false;
    if (_connection.sharesOwnDeviceSettings && !next.sharesOwnDeviceSettings) {
      c._withdrawQueuedSettings();
    }
    final contactsChanged = c._refreshLinkedPreferences(_connection, next);
    if (tell && _sameView && identical(c.identity?.connectivity, next)) {
      c._tellSharedSettings(next, persisted: true);
    }
    if (_contactTrial && contactsChanged && _sameView) {
      for (final peer in c.ownDevices) {
        c._advertiseOwnCapabilities(peer);
      }
    }
    if (!c._disposed) c.notifyListeners();
    return _sameView;
  }

  bool expands(int period, bool unlimitedSaved) =>
      _before.planHistory(period, unlimitedSaved)?.expands ?? false;

  /// Returns false for a retired or unsupported edit. A write failure throws.
  Future<bool> save(
    int period,
    bool unlimitedSaved, {
    bool confirmed = false,
  }) async {
    if (!current) return false;
    final plan = _before.planHistory(period, unlimitedSaved, confirmed: confirmed);
    if (plan == null || !plan.allowed) return false;
    if (plan.unchanged) return true;
    final next = _before
        .withWindowDays(period)
        .withCategory(
          SyncCategory.saved,
          unlimitedSaved ? SyncAmount.all : SyncAmount.recent,
        );
    final pending = _PendingHistoryLimits(
      next,
      _before
          .withWindowDays(plan.days)
          .withCategory(
            SyncCategory.saved,
            plan.all ? SyncAmount.all : SyncAmount.recent,
          ),
    );
    final c = _controller;
    c._pendingHistoryLimits = pending;
    c._setHistoryLimits(next);
    bool ownsWrite() =>
        _sameOwner &&
        identical(c._pendingHistoryLimits, pending) &&
        identical(c.identity?.connectivity.ownDeviceSync, next);
    try {
      await c._saveSnapshotSilently(notify: false);
      return ownsWrite() && _sameView;
    } catch (_) {
      if (ownsWrite()) c._setHistoryLimits(_before);
      rethrow;
    } finally {
      if (identical(c._pendingHistoryLimits, pending)) {
        c._pendingHistoryLimits = null;
        if (!c._disposed) c.notifyListeners();
      }
    }
  }
}

final class _PendingHistoryLimits {
  _PendingHistoryLimits(this.choice, this.conservative);
  final OwnDeviceSyncPrefs choice;
  final OwnDeviceSyncPrefs conservative;
}

extension LinkedHistoryPreferences on MessengerController {
  LinkedHistoryEditor? get linkedHistoryEditor {
    final editor = linkedSyncEditor;
    if (editor == null ||
        editor._before.planHistory(editor.days, editor.savedAll) == null) {
      return null;
    }
    return editor;
  }

  LinkedHistoryEditor? get linkedSyncEditor {
    final me = identity;
    if (me == null ||
        _disposed ||
        _contactApprovalOwner == null ||
        _pendingHistoryLimits != null) {
      return null;
    }
    final list = accountDevices;
    if (list == null ||
        list.revoked.containsKey(me.deviceId) ||
        !list.devices.any((d) => d.deviceId == me.deviceId) ||
        !list.devices.any(
          (d) =>
              d.deviceId != me.deviceId &&
              !list.revoked.containsKey(d.deviceId),
        )) {
      return null;
    }
    return LinkedHistoryEditor._(this, me);
  }

  // Shared by full connectivity updates and the category-only vault write.
  // Retire pending transfers without resetting already-spent pacing.
  bool _refreshLinkedPreferences(
    GlobalConnectivityPreferences before,
    GlobalConnectivityPreferences prefs,
  ) {
    _cancelHistoryWaits(disallowedOnly: true);
    final contactsChanged =
        before.ownDeviceSync.allows(SyncCategory.contacts) !=
        _syncContactsAllowed;
    if (contactsChanged) _withdrawContactReports();
    final scopeChanged = before.ownDeviceSync != prefs.ownDeviceSync;
    if (scopeChanged) {
      _lastOwnInboundAllowed = null;
      _clearOwnServing(keepPacing: true);
      _digestCache = null;
    }
    if (scopeChanged ||
        before.autoDownloadPreset != prefs.autoDownloadPreset ||
        before.automaticDownloads != prefs.automaticDownloads) {
      _refreshAutomaticDownloads();
    }
    _refreshOwnInboundPolicy();
    if (scopeChanged) {
      _resumeFileCheckpoints();
    }
    return contactsChanged;
  }

  void _setHistoryLimits(OwnDeviceSyncPrefs prefs) {
    final me = _requireIdentity();
    _snapshot = _snapshot.copyWith(
      identity: me.copyWith(
        connectivity: me.connectivity.copyWith(ownDeviceSync: prefs),
      ),
    );
  }

  // Serial vault writes snapshot the candidate immediately. Apply any tighter
  // limit now but don't admit older pages before a successful write.
  OwnDeviceSyncPrefs _effectiveHistoryLimits(IdentityRecord me) {
    final choice = me.connectivity.ownDeviceSync;
    final pending = _pendingHistoryLimits;
    return pending != null && identical(choice, pending.choice)
        ? pending.conservative
        : choice;
  }
}

// Only offer a single, unambiguous other device. Neither displaying this
// choice nor saving the date limits asks the peer for anything.
extension SavedHistorySource on LinkedHistoryEditor {
  SavedHistoryRequest? get savedSource {
    if (!current) return null;
    final c = _controller;
    final me = c.identity!;
    final list = c.accountDevices!;
    final peers = list.devices.where(
      (d) => d.deviceId != me.deviceId && !list.revoked.containsKey(d.deviceId),
    );
    if (peers.length != 1) return null;
    final peer = peers.single;
    final epoch = c._historyPeerEpochs[peer.deviceId];
    final asked = c._historyAsked[peer.deviceId];
    if (epoch == null || !epoch.matches(peer) || asked == null) return null;
    return SavedHistoryRequest._(this, peer, epoch, asked);
  }
}

/// Explicit local admission only. Existing history requests have no response
/// ID and admission does not imply a transport accepted the request.
final class SavedHistoryRequest {
  SavedHistoryRequest._(this._editor, this._peer, this._epoch, this._asked);
  final LinkedHistoryEditor _editor;
  final DeviceCert _peer;
  final _HistoryLink _epoch;
  final Set<String> _asked;
  bool get _inScope {
    final c = _editor._controller;
    return _editor.current &&
        c._historyPeerCurrent(_peer.deviceId, _epoch) &&
        identical(c._historyAsked[_peer.deviceId], _asked) &&
        _asked.contains('saved');
  }

  bool start() {
    final c = _editor._controller;
    final peer = _peer.deviceId;
    if (!_editor.current) return false;
    final snapshot = c._snapshot;
    final now = c._now();
    final owner = c._historyOwner(peer, account: c.identity?.accountId);
    final permit = c._historySyncPermission.allowed && !c._liveSyncHeld;
    final cooldown = c._lastSavedRequest;
    // Run all callback-bearing checks before relying on the snapshot.
    if (!permit ||
        !c.conestActive ||
        owner == null ||
        !_editor.current ||
        !identical(snapshot, c._snapshot) ||
        !c._historyPeerCurrent(peer, _epoch) ||
        !_epoch.matches(c.accountDevices?.deviceFor(peer)) ||
        (cooldown != null && cooldown.elapsed < const Duration(minutes: 30)) ||
        !c._ownSyncAllowsHistory('saved') ||
        snapshot.contacts.where((d) => d.deviceId == peer).length != 1 ||
        c._outgoingHistoryRequests != 0 ||
        !identical(c._historyAsked[peer], _asked) ||
        _asked.isNotEmpty ||
        c._historyQueue[peer]?.isEmpty != true ||
        c._historyAskedAt.containsKey(peer) ||
        c._historyTimers.containsKey(peer) ||
        c._deferredReplies.containsKey(peer) ||
        c._historyWaits.isNotEmpty ||
        c._historyAsked.values.any((asks) => asks.contains('saved')) ||
        c._historyQueue.values.any((queue) => queue.containsKey('saved')) ||
        (c._historyTaken['saved'] ?? 0) +
                MessengerController.historyPageMessages * 2 >
            MessengerController._historyMaxSaved) {
      return false;
    }
    // Never make room by dropping work, or collide with a replayable ask.
    bool pending(PendingAckDelivery entry) =>
        entry.targetDeviceId == peer &&
        entry.kind == PendingAckKind.accountSync;
    if (snapshot.pendingAckDeliveries.any(pending) ||
        c._sendingSync.any(pending) ||
        c._activeSyncRetryEntries.any(pending)) {
      return false;
    }
    final cutoff = now.subtract(const Duration(minutes: 30));
    for (final (entry, at)
        in c._recentControls[peer] ??
            const <(PendingAckDelivery, DateTime)>[]) {
      if (!pending(entry) || at.isBefore(cutoff)) continue;
      final text = entry.payload?.plaintext;
      if (text == null || text.length > 4096) return false;
      Map<String, dynamic>? single;
      MessengerController._queuedSyncEvent(entry, onSingle: (e) => single = e);
      final kind = single?['type'];
      if (kind is! String || kind == 'history_req') return false;
    }
    c._lastSavedRequest = Stopwatch()..start();
    _asked.add('saved');
    c._askHistory(peer, 'saved', manual: this, sampled: now);
    return _inScope;
  }
}

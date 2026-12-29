part of 'messenger_controller.dart';

// Only the paid-data preset travels between devices. The legacy copyWith
// shorthand for Manual would also disable this device's unmetered limits.
GlobalConnectivityPreferences _withSharedDownloadPreset(
  GlobalConnectivityPreferences local,
  AutoDownloadPreset preset,
) => local.copyWith(
  autoDownloadPreset: preset,
  automaticDownloads: local.automaticDownloads,
);

// Only the latest local edit can be waiting for publication. Keep the
// outgoing message IDs without retaining a whole vault image.
final class _SettingsPublication {
  _SettingsPublication(this.owner);
  final Object owner;
  final ids = <String>{};
}

/// The legacy event has one timestamp for the three shared settings.
/// Its author is the authenticated device, never a field from the payload.
extension OwnDeviceSettingsController on MessengerController {
  // Keep the choices the user retained. Their previous account's writers
  // have no standing to decide the order of edits on a new account.
  GlobalConnectivityPreferences _settingsForNewAccount(
    GlobalConnectivityPreferences local,
  ) => local.copyWith(
    clearSettingsChangedAt: true,
    settingsClocks: {
      for (final entry in local.settingsClocks.entries)
        if (!SettingsCore.keys.contains(entry.key)) entry.key: entry.value,
    },
  );

  // Only on a confirmed change of account. A reload or roster update
  // keeps deliveries for the same owner. No message or file is deleted.
  void _retirePreviousAccountSync() {
    _settingsPublication = null;
    _settingsShareEpoch++;
    _settingsConsentEpoch++;
    _lastSharedSettingsNotice = null;
    _cancelContactWakes();
    _pausedSavedIntents = null;
    _ownReach.clear();
    _reachSentAt = null;
    _withdrawSyncControls((row) => row.kind == PendingAckKind.accountSync);
    _encryptingSent.clear();
    _sendingSync.clear();
    _activeSyncRetryEntries.clear();
  }

  void _tellSharedSettings(
    GlobalConnectivityPreferences prefs, {
    bool persisted = false,
  }) {
    // Older bundles may still be encrypting before they enter the queue.
    _settingsShareEpoch++;
    final publication = _settingsPublication =
        persisted ? null : _SettingsPublication(_contactApprovalGeneration);
    _syncToOwnDevices({
      'type': 'settings',
      'at': prefs.settingsChangedAt!.toIso8601String(),
      'values': MessengerController._sharedSettingsOf(prefs),
    }, publication: publication);
    if (publication != null && publication.ids.isEmpty &&
        identical(publication, _settingsPublication)) {
      _settingsPublication = null;
    }
  }

  bool _currentPublication(_SettingsPublication publication) =>
      !_disposed &&
      identical(publication, _settingsPublication) &&
      identical(publication.owner, _contactApprovalGeneration) &&
      identity?.connectivity.sharesOwnDeviceSettings == true;

  bool _settingsAwaitingWrite(PendingAckDelivery entry) {
    final publication = _settingsPublication;
    return publication != null &&
        identical(publication.owner, _contactApprovalGeneration) &&
        publication.ids.contains(entry.acknowledgedMessageId);
  }

  // The clocks and their outgoing rows share the same vault commit. A
  // failed save leaves the rows parked until a successful write contains
  // them. On restart only committed rows exist.
  void _publishSettingsRows(VaultSnapshot stored) {
    final publication = _settingsPublication;
    if (publication == null) return;
    if (!_currentPublication(publication)) {
      _settingsPublication = null;
      return;
    }
    final saved = {
      for (final row in stored.pendingAckDeliveries)
        if (row.kind == PendingAckKind.accountSync &&
            publication.ids.contains(row.acknowledgedMessageId))
          row.acknowledgedMessageId: row,
    };
    final waiting = <String>{};
    final due = Set<PendingAckDelivery>.identity();
    for (final row in _snapshot.pendingAckDeliveries) {
      final id = row.acknowledgedMessageId;
      if (row.kind != PendingAckKind.accountSync || !publication.ids.contains(id)) {
        continue;
      }
      final committed = saved[id];
      if (committed != null &&
          committed.targetDeviceId == row.targetDeviceId &&
          committed.payload?.plaintext == row.payload?.plaintext) {
        due.add(row);
      } else {
        waiting.add(id);
      }
    }
    publication.ids.retainAll(waiting);
    if (publication.ids.isEmpty) _settingsPublication = null;
    if (due.isEmpty || _liveSyncHeld) return;
    final epoch = _settingsShareEpoch;
    scheduleMicrotask(() {
      if (_disposed ||
          !identical(publication.owner, _contactApprovalGeneration) ||
          epoch != _settingsShareEpoch ||
          _liveSyncHeld) {
        return;
      }
      unawaited(_retryPendingAckDeliveries(force: true, selected: due)
          .catchError((Object error) {
        appendDebugLog('Settings retry deferred: ${error.runtimeType}');
      }));
    });
  }

  // Only legacy settings use this path. Leave other account events alone,
  // including unrelated messages that happen to contain the word settings.
  bool _isQueuedSettingsBundle(PendingAckDelivery entry) =>
      entry.kind == PendingAckKind.accountSync &&
      (entry.payload?.plaintext.contains('"settings"') ?? false) &&
      MessengerController._queuedSyncEvent(entry)?['type'] == 'settings';

  void _withdrawQueuedSettings() {
    _settingsPublication = null;
    _settingsShareEpoch++;
    _settingsConsentEpoch++;
    // A session reset can replay accepted controls for 30 minutes. Never
    // restore an earlier opt-in after settings sharing has been turned off.
    _withdrawSyncControls(_isQueuedSettingsBundle);
  }

  void _withdrawSyncControls(bool Function(PendingAckDelivery) matches) {
    for (final recent in _recentControls.values) {
      recent.removeWhere((item) => matches(item.$1));
    }
    final pending = _snapshot.pendingAckDeliveries;
    final retained = pending.where((entry) {
      if (!matches(entry)) return true;
      _invalidateSyncEntry(entry);
      return false;
    }).toList();
    if (retained.length != pending.length) {
      _snapshot = _snapshot.copyWith(pendingAckDeliveries: retained);
    }
  }

  // Encryption and retry can outlive an opt-out. Recheck before handing
  // the envelope to a transport, including when a retry holds an old list.
  bool _settingsWithdrawn(PendingAckDelivery entry, int epoch) =>
      entry.kind == PendingAckKind.accountSync &&
      (epoch != _settingsShareEpoch ||
          identity?.connectivity.sharesOwnDeviceSettings != true) &&
      _isQueuedSettingsBundle(entry);

  // Returning the original event means every field is still current.
  // Never synthesize a replacement from unknown keys or another author's
  // newer edit. A partial replacement keeps the original edit timestamp.
  Map<String, dynamic>? _projectSharedSettings(
    Map<String, dynamic> event, {
    bool renew = false,
  }) {
    final me = identity;
    final at = event['at'];
    final offered = event['values'];
    if (me == null ||
        !me.connectivity.sharesOwnDeviceSettings ||
        event['type'] != 'settings' ||
        event.length != 3 ||
        at is! String || at.length > 64 ||
        offered is! Map ||
        offered.isEmpty || offered.length > SettingsCore.keys.length) {
      return null;
    }
    final stamp = DateTime.tryParse(at)?.toUtc();
    if (stamp == null) return null;
    final prefs = me.connectivity;
    final live = MessengerController._sharedSettingsOf(prefs);
    var present = 0;
    var unchanged = 0;
    for (final item in offered.entries) {
      final key = item.key;
      if (key is! String) return null;
      final index = SettingsCore.keys.indexOf(key);
      if (index < 0) return null;
      present |= 1 << index;
      if (live[key] == item.value) unchanged |= 1 << index;
    }
    final keep = SettingsCore.projection(
      offered: stamp,
      deviceId: me.deviceId,
      last: prefs.settingsChangedAt,
      clocks: prefs.settingsClocks,
      unchanged: unchanged,
      renew: renew,
    );
    if (keep == 0) return null;
    if (keep == present) return event;
    return {
      'type': 'settings',
      'at': at,
      'values': {
        for (var i = 0; i < SettingsCore.keys.length; i++)
          if (keep & (1 << i) != 0)
            SettingsCore.keys[i]: live[SettingsCore.keys[i]],
      },
    };
  }

  // A sibling can return after its pending envelope expires. Only an
  // explicit reconfirmation can trigger a fresh offer. A parked edit may
  // already have replaced part of the old bundle. Never impersonate the
  // author of that edit, or turn the confirmation time into an edit.
  void _offerExpiredSettings(String peer, DateTime confirmedAt) {
    final me = identity;
    if (me == null || !me.connectivity.sharesOwnDeviceSettings) return;
    Map<String, dynamic>? bundle;
    for (final entry in _snapshot.pendingAckDeliveries) {
      if (entry.targetDeviceId != peer || !_isQueuedSettingsBundle(entry)) {
        continue;
      }
      if (_settingsAwaitingWrite(entry)) return;
      final payload = entry.payload!;
      if (bundle != null ||
          !SyncOutbox.plan(
            'settings',
            age: confirmedAt.difference(payload.createdAt),
          ).expired) {
        return;
      }
      MessengerController._queuedSyncEvent(
        entry,
        onSingle: (single) => bundle = single,
      );
      if (bundle == null) return;
    }
    final event = bundle;
    if (event == null) return;
    final at = event['at'];
    if (at is! String || at.length > 64) return;
    final stamp = DateTime.tryParse(at)?.toUtc();
    if (stamp == null || stamp.microsecond != 0 || stamp.isAfter(confirmedAt)) {
      return;
    }
    final projected = _projectSharedSettings(event, renew: true);
    if (projected != null) _syncToOwnDevices(projected, only: peer);
  }

  GlobalConnectivityPreferences _stampSharedSettings(
    GlobalConnectivityPreferences before,
    GlobalConnectivityPreferences after,
  ) {
    final me = _requireIdentity();
    final generation = _contactApprovalGeneration;
    final now = _now().millisecondsSinceEpoch;
    if (_disposed ||
        !identical(generation, _contactApprovalGeneration) ||
        !identical(me, identity) ||
        !identical(before, me.connectivity)) {
      throw StateError('Settings changed. Please retry the update.');
    }
    final revision = SettingsCore.next(
      now: now,
      deviceId: me.deviceId,
      last: before.settingsChangedAt,
      clocks: before.settingsClocks,
    );
    final encoded = revision.encode();
    // A legacy peer receives the entire bundle, even for a single toggle.
    return after.copyWith(
      settingsChangedAt: DateTime.fromMillisecondsSinceEpoch(
        revision.milliseconds,
        isUtc: true,
      ),
      settingsClocks: {
        ...before.settingsClocks,
        for (final key in SettingsCore.keys) key: encoded,
      },
    );
  }

  Future<void> _takeSharedSettings(
    ContactRecord sender,
    Map<String, dynamic> event,
    bool Function() currentLink,
    int consentEpoch, {
    bool retry = true,
  }) async {
    // Another authenticated write may be publishing new per-field clocks.
    // Read the winners from the committed snapshot after that turn.
    while (_publishingDecision != null) {
      await _publishingDecision!.future;
    }
    final owner = _contactApprovalOwner;
    if (owner == null ||
        consentEpoch != _settingsConsentEpoch ||
        !currentLink()) {
      return;
    }
    final me = identity;
    final current = _contactByDeviceId(sender.deviceId);
    final values = event['values'];
    final at = event['at'];
    if (_disposed ||
        me == null ||
        !me.connectivity.sharesOwnDeviceSettings ||
        current == null ||
        !current.ownDevice ||
        !current.canSendOutbound ||
        !MessengerController._sameKeys(current, sender) ||
        current.accountId != sender.accountId ||
        accountDevices?.deviceFor(sender.deviceId) == null ||
        isOwnDeviceUnconfirmed(current) ||
        at is! String ||
        at.length > 64 ||
        values is! Map) {
      return;
    }
    final when = DateTime.tryParse(at)?.toUtc();
    if (when == null) return;
    final before = me.connectivity;
    final last = before.settingsChangedAt;
    final wins = SettingsCore.winningMask(
      offered: when,
      writer: sender.deviceId,
      now: _now().millisecondsSinceEpoch,
      last: last,
      clocks: before.settingsClocks,
    );
    if (wins == 0) return;
    final encoded = HybridClock(
      when.millisecondsSinceEpoch,
      sender.deviceId,
    ).encode();
    final clocks = {...before.settingsClocks};
    var next = before;
    var accepted = false;
    for (var i = 0; i < SettingsCore.keys.length; i++) {
      if (wins & (1 << i) == 0) continue;
      final key = SettingsCore.keys[i];
      final value = values[key];
      switch (key) {
        case SettingsCore.downloads:
          final preset = AutoDownloadPreset.values
              .where((p) => p.name == value)
              .firstOrNull;
          if (preset == null) continue;
          next = _withSharedDownloadPreset(next, preset);
        case SettingsCore.reserve:
          if (value is! bool) continue;
          next = next.copyWith(storageReserveEnabled: value);
        case SettingsCore.limit:
          if (value is! bool) continue;
          next = next.copyWith(irohTransferLimitEnabled: value);
        default:
          continue;
      }
      clocks[key] = encoded;
      accepted = true;
    }
    if (!accepted || !currentLink() || !identical(identity, me)) return;
    final limitLifted =
        before.irohTransferLimitEnabled && !next.irohTransferLimitEnabled;
    final downloadsChanged = before.autoDownloadPreset != next.autoDownloadPreset;
    final changed = downloadsChanged ||
        before.storageReserveEnabled != next.storageReserveEnabled ||
        before.irohTransferLimitEnabled != next.irohTransferLimitEnabled;
    // Publish values and clocks together. A failed write must leave the
    // old revision eligible for a retry of the same authenticated envelope.
    final committed = next.copyWith(
      settingsChangedAt: last == null || when.isAfter(last) ? when : last,
      settingsClocks: clocks,
    );
    var stale = false;
    bool sameView() =>
        identical(owner, _contactApprovalOwner) &&
        consentEpoch == _settingsConsentEpoch;
    bool unchanged() {
      if (sameView() && identical(identity?.connectivity, before)) return true;
      stale = true;
      return false;
    }

    bool authorized() {
      if (currentLink() && unchanged()) return true;
      stale = true;
      return false;
    }

    try {
      await _publishVaultDecision(
        current: unchanged,
        // A revocation before publication vetoes the write. A subsequent
        // revocation must still preserve an already committed preference.
        withinWindow: authorized,
        apply: (source) => source.copyWith(
          identity: source.identity!.copyWith(connectivity: committed),
        ),
      );
    } on StateError {
      if (!stale) rethrow;
      if (!sameView() || !currentLink()) return;
      // A concurrent local setting changed. Compare revisions once more
      // over the new choices, preserving unrelated device-local values.
      if (!retry) rethrow;
      return _takeSharedSettings(
        sender, event, currentLink, consentEpoch, retry: false,
      );
    }
    if (!sameView() || !identical(identity?.connectivity, committed)) return;
    if (downloadsChanged) _refreshAutomaticDownloads();
    if (changed) notifyListeners();
    if (!currentLink()) return;
    if (limitLifted &&
        identity?.connectivity.irohTransferLimitEnabled == false) {
      _resumeTransfersAfterIrohLimitLifted();
      if (!currentLink()) return;
    }
    final applied = identity?.connectivity;
    if (changed &&
        applied != null &&
        applied.sharesOwnDeviceSettings &&
        mapEquals(applied.settingsClocks, clocks)) {
      _lastSharedSettingsNotice =
          'Settings were changed from your other device '
          '${sender.deviceName ?? sender.alias}.';
      _setTransientStatus(_lastSharedSettingsNotice!);
    }
  }
}

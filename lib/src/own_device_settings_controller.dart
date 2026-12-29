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

/// The legacy event has one timestamp for the three shared settings.
/// Its author is the authenticated device, never a field from the payload.
extension OwnDeviceSettingsController on MessengerController {
  // Only legacy settings use this path. Leave other account events alone,
  // including unrelated messages that happen to contain the word settings.
  bool _isQueuedSettingsBundle(PendingAckDelivery entry) =>
      entry.kind == PendingAckKind.accountSync &&
      (entry.payload?.plaintext.contains('"settings"') ?? false) &&
      MessengerController._queuedSyncEvent(entry)?['type'] == 'settings';

  void _withdrawQueuedSettings() {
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
    final at = bundle?['at'];
    final old = bundle?['values'];
    if (at is! String || at.length > 64 || old is! Map) return;
    final stamp = DateTime.tryParse(at)?.toUtc();
    if (stamp == null || stamp.microsecond != 0 || stamp.isAfter(confirmedAt)) {
      return;
    }
    final prefs = me.connectivity;
    final author = HybridClock(stamp.millisecondsSinceEpoch, me.deviceId).encode();
    final live = MessengerController._sharedSettingsOf(prefs);
    live.removeWhere((key, value) =>
        prefs.settingsClocks[key] != author || old[key] != value);
    if (live.isEmpty) return;
    _syncToOwnDevices({
      'type': 'settings',
      'at': at,
      'values': live,
    }, only: peer);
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

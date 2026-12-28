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

/// A restored profile can carry per-setting stamps without a complete
/// legacy bundle timestamp. A new bundle must sort after every known edit.
HybridClock _nextSettingsClock({
  required GlobalConnectivityPreferences before,
  required Iterable<String> sharedKeys,
  required String deviceId,
  required int now,
}) {
  final previous = before.settingsChangedAt?.millisecondsSinceEpoch;
  var lastSeen = HybridClock.fromPeer(
    milliseconds: previous,
    deviceId: deviceId,
    nowMilliseconds: now,
  );
  for (final key in sharedKeys) {
    final clock = HybridClock.parse(before.settingsClocks[key]);
    if (clock == null ||
        (lastSeen != null && clock.milliseconds <= lastSeen.milliseconds)) {
      continue;
    }
    // A clock correction can put a previously accepted edit outside the
    // peer skew limit. Only trust it there when the saved bundle agrees.
    // Ignore an unadvanceable outlier, as with legacy vault recovery.
    if (clock.milliseconds > now + HybridClock.maxAhead.inMilliseconds &&
        (clock.milliseconds != previous || !clock.canAdvance)) {
      continue;
    }
    lastSeen = clock;
  }
  return HybridClock.next(
    nowMilliseconds: now,
    deviceId: deviceId,
    lastSeen: lastSeen,
  );
}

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
    final keys = MessengerController._sharedSettingsOf(after).keys;
    final revision = _nextSettingsClock(
      before: before,
      sharedKeys: keys,
      deviceId: me.deviceId,
      now: now,
    );
    // A legacy peer receives the entire bundle, even for a single toggle.
    return after.copyWith(
      settingsChangedAt: DateTime.fromMillisecondsSinceEpoch(
        revision.milliseconds,
        isUtc: true,
      ),
      settingsClocks: {
        ...before.settingsClocks,
        for (final key in keys) key: revision.encode(),
      },
    );
  }

  Future<void> _takeSharedSettings(
    ContactRecord sender,
    Map<String, dynamic> event,
    bool Function() currentLink,
  ) async {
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
    final remote = HybridClock.fromPeer(
      milliseconds: when.millisecondsSinceEpoch,
      deviceId: sender.deviceId,
      nowMilliseconds: _now().millisecondsSinceEpoch,
    );
    if (remote == null) return;

    final before = me.connectivity;
    final last = before.settingsChangedAt;
    final clocks = {...before.settingsClocks};
    var next = before;
    var accepted = false;
    for (final key in MessengerController._sharedSettingsOf(before).keys) {
      if (!values.containsKey(key)) continue;
      final local = HybridClock.parse(clocks[key]);
      if (local != null) {
        if (!remote.isAfter(local)) continue;
      } else if (last != null && !when.isAfter(last)) {
        // Old vaults have a bundle timestamp but no attributable writer.
        continue;
      }
      final value = values[key];
      switch (key) {
        case 'autoDownloadPreset':
          final preset = AutoDownloadPreset.values
              .where((p) => p.name == value)
              .firstOrNull;
          if (preset == null) continue;
          next = _withSharedDownloadPreset(next, preset);
        case 'storageReserveEnabled':
          if (value is! bool) continue;
          next = next.copyWith(storageReserveEnabled: value);
        case 'irohTransferLimitEnabled':
          if (value is! bool) continue;
          next = next.copyWith(irohTransferLimitEnabled: value);
        default:
          continue;
      }
      clocks[key] = remote.encode();
      accepted = true;
    }
    if (!accepted || !currentLink() || !identical(identity, me)) return;
    final limitLifted =
        before.irohTransferLimitEnabled && !next.irohTransferLimitEnabled;
    final changed = !mapEquals(
      MessengerController._sharedSettingsOf(before),
      MessengerController._sharedSettingsOf(next),
    );
    await _updateGlobalConnectivity(
      next.copyWith(
        settingsChangedAt: last == null || when.isAfter(last) ? when : last,
        settingsClocks: clocks,
      ),
      fromOwnDevice: true,
    );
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

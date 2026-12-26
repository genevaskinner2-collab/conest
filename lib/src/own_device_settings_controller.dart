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
    // A session reset can replay accepted controls for 30 minutes. Never
    // restore an earlier opt-in after settings sharing has been turned off.
    for (final recent in _recentControls.values) {
      recent.removeWhere((item) => _isQueuedSettingsBundle(item.$1));
    }
    final pending = _snapshot.pendingAckDeliveries;
    final retained = pending.where((entry) {
      if (!_isQueuedSettingsBundle(entry)) return true;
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
    final now = _now().millisecondsSinceEpoch;
    final previous = before.settingsChangedAt?.millisecondsSinceEpoch;
    final keys = MessengerController._sharedSettingsOf(after).keys;
    var lastSeen = HybridClock.fromPeer(
      milliseconds: previous,
      deviceId: me.deviceId,
      nowMilliseconds: now,
    );
    // A clock correction, or one local edit at the peer skew limit, can
    // put an already accepted revision beyond that limit after a restart.
    // Only carry it forward if a stored shared key confirms the stamp.
    if (lastSeen == null && previous != null) {
      for (final key in keys) {
        final clock = HybridClock.parse(before.settingsClocks[key]);
        if (clock != null &&
            clock.milliseconds == previous &&
            clock.canAdvance) {
          lastSeen = clock;
          break;
        }
      }
    }
    final revision = HybridClock.next(
      nowMilliseconds: now,
      deviceId: me.deviceId,
      lastSeen: lastSeen,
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
    if (limitLifted && identity?.connectivity.irohTransferLimitEnabled == false) {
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

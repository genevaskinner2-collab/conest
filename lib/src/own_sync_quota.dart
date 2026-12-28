part of 'messenger_controller.dart';

// One ledger per open vault. The account shares each directional allowance
// across peers and routes. A replacement has a new peer key but cannot erase
// what its predecessor already spent today.
extension _OwnSyncQuota on MessengerController {
  SyncQuota? _quotaForCurrentProfile() {
    final me = identity;
    if (me == null || _historyInactive || _contactApprovalOwner == null) {
      return null;
    }
    if (identical(_quotaIdentity?.target, me)) return _syncQuota;
    final owner = _historyStamp([
      me.accountId,
      me.accountKeyPublicBase64,
      me.deviceId,
      me.publicKeyBase64,
      me.signingPublicKeyBase64,
    ]);
    if (_syncQuota?.owner != owner) {
      _syncQuota?.close();
      _syncQuota = SyncQuota(owner, _snapshot.syncQuota);
      _historyService?.close();
      _historyService = HistoryService(owner, _snapshot.historyService);
    }
    _quotaIdentity = WeakReference(me);
    return _syncQuota;
  }

  QuotaRate _quotaRate(bool file) {
    final conditions = _syncConditions;
    final permission = ownDeviceSyncPolicy.permitFor(
      file ? SyncTraffic.files : SyncTraffic.bulk,
      conditions,
    );
    if (!permission.allowed) return QuotaRate.held;
    if (file) return QuotaRate.file;
    if (conditions.metered) return QuotaRate.metered;
    return permission.speed == SyncSpeed.fast
        ? QuotaRate.fast
        : QuotaRate.steady;
  }

  QuotaTicket? _reserveQuota(
    ContactRecord contact,
    QuotaFlow flow,
    int bytes, {
    bool batch = true,
  }) {
    final ledger = _quotaForCurrentProfile();
    final device = contact.deviceId;
    final owner = _historyOwner(device, account: identity?.accountId);
    if (ledger == null ||
        owner == null ||
        owner.encryption != contact.publicKeyBase64 ||
        owner.signing != contact.signingPublicKeyBase64) {
      return null;
    }
    final peer = _historyStamp([
      device,
      owner.linkedAt.microsecondsSinceEpoch,
      owner.encryption,
      owner.signing,
    ]);
    final now = _now();
    final rate = _quotaRate(
      flow == QuotaFlow.sentFile || flow == QuotaFlow.receivedFile,
    );
    if (!identical(ledger, _syncQuota) ||
        owner != _historyOwner(device, account: identity?.accountId)) {
      return null;
    }
    return ledger.reserve(peer, flow, rate, bytes, now, batch: batch);
  }

  Future<void> _saveQuota() => _saveSnapshotSilently(notify: false);

  bool _quotaCurrent(QuotaTicket ticket, bool file) {
    if (_historyInactive) return false;
    final now = _now();
    return !_historyInactive && ticket.permits(_quotaRate(file), now);
  }

  // A received history page is accounted for in the same encrypted
  // transaction that persists its contents and continuation.
  bool _recordReceivedPage(ContactRecord sender, int bytes) {
    final ticket = _reserveQuota(
      sender,
      QuotaFlow.receivedHistory,
      bytes,
      batch: false,
    );
    if (ticket == null) return false;
    ticket.commit();
    final ledger = _syncQuota!;
    // A crossed range or a cancelled contact import consumes the inbound
    // budget too. The normal synchronous commit already captured its ledger
    // before this microtask. Batch only debits left without that commit.
    scheduleMicrotask(() {
      if (_historyInactive ||
          !identical(ledger, _syncQuota) ||
          !ledger.dirty ||
          identical(_snapshot.syncQuota, ledger.snapshot)) {
        return;
      }
      unawaited(_saveSnapshotSilently(notify: false, debounce: true)
          .catchError((Object error) {
        appendDebugLog('Could not save inbound allowance: ${error.runtimeType}');
      }));
    });
    return true;
  }
}

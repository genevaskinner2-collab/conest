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
      _syncQuota = _vaultStore.openSyncQuota(owner, _snapshot.syncQuota);
      _historyService?.close();
      _historyService = _vaultStore.openHistoryService(
        owner,
        _snapshot.historyService,
      );
    }
    _quotaIdentity = WeakReference(me);
    return _syncQuota;
  }

  bool _meteredHistoryHeld() =>
      _quotaForCurrentProfile()?.meteredHeld(_now()) == true;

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

  String _quotaPeer(String device, _HistoryOwner owner) => _historyStamp([
    device,
    owner.linkedAt.microsecondsSinceEpoch,
    owner.encryption,
    owner.signing,
  ]);

  String? _filePeerStamp(ContactRecord peer) {
    final owner = _historyOwner(peer.deviceId, account: peer.accountId);
    if (owner == null ||
        owner.encryption != peer.publicKeyBase64 ||
        owner.signing != peer.signingPublicKeyBase64) {
      return null;
    }
    return _quotaPeer(peer.deviceId, owner);
  }

  Duration? _filePullDelay(
    ContactRecord peer,
    int bytes,
    DateTime now,
    FilePullRange range,
    void Function() onRelease,
  ) {
    final ledger = _quotaForCurrentProfile();
    if (ledger == null) return null;
    String? stamp;
    if (ledger.needsFilePeer) {
      stamp = _filePeerStamp(peer);
      if (stamp == null) return null;
    }
    return ledger.filePullDelay(
      bytes,
      now,
      peer: stamp,
      range: range,
      onRelease: onRelease,
    );
  }

  // A per-device refusal leaves other paid siblings available. Network,
  // speed and shared byte restrictions still hold all linked paths.
  bool _filePeerFull(ContactRecord peer) {
    final ledger = _quotaForCurrentProfile();
    if (ledger == null || ledger.locked || !ledger.needsFilePeer) return false;
    final stamp = _filePeerStamp(peer);
    return stamp != null && !ledger.hasFileSlot(stamp);
  }

  QuotaTicket? _reserveQuota(
    ContactRecord contact,
    QuotaFlow flow,
    int bytes, {
    bool batch = true,
    FilePullRange? range,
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
    final peer = _quotaPeer(device, owner);
    final now = _now();
    final rate = _quotaRate(
      flow == QuotaFlow.sentFile || flow == QuotaFlow.receivedFile,
    );
    if (!identical(ledger, _syncQuota) ||
        owner != _historyOwner(device, account: identity?.accountId)) {
      return null;
    }
    return ledger.reserve(
      peer,
      flow,
      rate,
      bytes,
      now,
      batch: batch,
      range: range,
    );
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
      unawaited(
        _saveSnapshotSilently(notify: false, debounce: true).catchError((
          Object error,
        ) {
          appendDebugLog(
            'Could not save inbound allowance: ${error.runtimeType}',
          );
        }),
      );
    });
    return true;
  }
}

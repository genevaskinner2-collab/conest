part of 'messenger_controller.dart';

extension _ConversationPersistence on MessengerController {
  void _retireSnapshotSaves() {
    _snapshotSaves.retire();
    _snapshotSaves = SnapshotSaves(_saveDebounceWindow);
  }

  Future<void> _saveSnapshotSilently({
    bool notify = true,
    bool debounce = false,
    bool retryOnFlush = false,
    _HistoryWrite? historyWrite,
    _VaultDecision? stageDecision,
  }) {
    final owner = _snapshotSaves;
    return owner.request(
      debounce: debounce,
      staged: stageDecision != null,
      notify: notify,
      retryOnFlush: retryOnFlush && historyWrite == null,
      write: () async {
        if (!identical(owner, _snapshotSaves)) {
          throw StateError('The profile changed before the snapshot save.');
        }
        _prunePendingRouteUpdateProbes();
        _pruneRelayHealthScores();
        await _writeCurrentSnapshot(
          historyWrite: historyWrite,
          stageDecision: stageDecision,
        );
      },
      committed: () {
        _vaultSaveCount++;
        _lastVaultSaveAt = _now();
      },
      changed: notifyListeners,
      delayedFailure: (error) =>
          appendDebugLog('Could not save deferred local changes: $error'),
    );
  }
}

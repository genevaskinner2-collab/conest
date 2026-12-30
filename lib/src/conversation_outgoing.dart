part of 'messenger_controller.dart';

extension _ConversationOutgoing on MessengerController {
  /// One drain takes an ordered snapshot. The queue is replaced on mutation,
  /// including successful sends that finish while this pass is waiting.
  Future<void> _retryPendingAckDeliveries({
    bool force = false,
    Set<PendingAckDelivery>? selected,
  }) async {
    final initial = _snapshot.pendingAckDeliveries;
    final me = _snapshot.identity;
    if (initial.isEmpty ||
        me == null ||
        _disposed ||
        _contactApprovalResets != 0) {
      return;
    }
    final owner = _contactApprovalGeneration;
    bool current() =>
        !_disposed &&
        _contactApprovalResets == 0 &&
        identical(owner, _contactApprovalGeneration);

    final now = _now();
    final settingsEpoch = _settingsShareEpoch;
    final pending = List<PendingAckDelivery>.of(
      selected == null ? initial : initial.where(selected.contains),
      growable: false,
    );
    if (pending.isEmpty) return;
    final unreachableOwnDevices = <String>{};
    late final historyIndex = _HistoryRetryIndex(pending);

    // Rebuild only when another operation publishes a different list.
    // Own-device sync already has a live index shared by all retry passes.
    List<PendingAckDelivery>? indexed;
    late Set<PendingAckDelivery> live;
    bool queued(PendingAckDelivery entry) {
      if (!current()) return false;
      if (entry.kind == PendingAckKind.accountSync) {
        return _activeSyncRetryEntries.contains(entry);
      }
      final rows = _snapshot.pendingAckDeliveries;
      if (!identical(rows, indexed)) {
        indexed = rows;
        live = Set<PendingAckDelivery>.identity()..addAll(rows);
      }
      return live.contains(entry);
    }

    _activeSyncRetryPasses++;
    _activeSyncRetryEntries.addAll(
      pending.where((entry) => entry.kind == PendingAckKind.accountSync),
    );
    try {
      for (var entry in pending) {
        if (!current()) return;
        final key = MessengerController._receiptKey(entry);
        if (entry.requiresPeerUpdate ||
            _receiptsInFlight.contains(key) ||
            !queued(entry)) {
          continue;
        }
        final peer = entry.targetDeviceId;
        final sync = entry.kind == PendingAckKind.accountSync;
        if (sync && _settingsAwaitingWrite(entry)) continue;
        if (_settingsWithdrawn(entry, settingsEpoch)) {
          _retireAckAttempt(entry);
          continue;
        }
        Map<String, dynamic>? syncEvent;
        Map<String, dynamic>? settings;
        bool Function()? historyCurrent;
        HistoryMetadata? Function()? scopedDigest;
        if (sync) {
          final hook = beforeOwnSyncRetryForTesting;
          if (hook != null) {
            await hook(
              MessengerController._queuedSyncEvent(entry)?['type'] as String?,
            );
            if (!queued(entry)) continue;
          }
          if (_liveSyncHeld) continue;
          syncEvent = MessengerController._queuedSyncEvent(
            entry,
            onBatch: (events) => historyCurrent = _mixedSyncGuard(events, peer),
            onSingle: (single) {
              if (single['type'] == 'settings') {
                settings = _projectSharedSettings(single);
              } else {
                historyCurrent = _historyMetadataGuard(
                  single,
                  peer,
                  onScopedDigest: (plan) => scopedDigest = plan,
                );
              }
            },
          );
          if (!_syncTrafficAllowed(syncEvent?['type'])) continue;
          final target = _contactByDeviceId(peer);
          if (target != null && isOwnDeviceUnconfirmed(target)) continue;
          // One failed sync send per device per pass.
          if (unreachableOwnDevices.contains(peer)) continue;
        }
        final syncPlan = sync
            ? SyncOutbox.plan(
                syncEvent?['type'],
                age: now.difference(
                  entry.payload?.createdAt ?? entry.lastAttemptedAt,
                ),
                attempts: entry.attempts,
              )
            : null;
        final kind = switch (entry.kind) {
          PendingAckKind.accountSync => RetryKind.sync,
          PendingAckKind.delivered || PendingAckKind.read => RetryKind.receipt,
          PendingAckKind.attachmentComplete
              when entry.payload?.kind == 'attachment_complete' =>
            RetryKind.completion,
          _ => RetryKind.control,
        };
        final waited = now.difference(entry.lastAttemptedAt);
        final delay =
            syncPlan?.retryDelay ??
            (entry.attempts <= 1
                ? _pendingMessageRetryDelay
                : _acceptedMessageRetryDelay);
        final failure = kind == RetryKind.receipt
            ? _receiptFailedAt[peer]
            : null;
        final rest = failure == null
            ? Duration.zero
            : MessengerController._receiptFailureRest -
                  now.difference(failure.restedAt);
        final expired = syncPlan?.expired ?? false;
        final digest = expired ? null : scopedDigest?.call();
        final action = planRetry(
          kind,
          attempts: entry.attempts,
          waited: waited,
          delay: delay,
          force: force,
          expired: expired,
          held:
              sync &&
              !expired &&
              ((settings == null && !_syncContentAllowed(syncEvent, peer: peer)) ||
                  (scopedDigest == null
                      ? historyCurrent?.call() == false
                      : digest?.complete != true && digest?.project != true)),
          resting: rest > Duration.zero,
        );
        if (action == RetryAction.discard) {
          _retireAckAttempt(entry);
          continue;
        }
        if (action == RetryAction.hold) continue;
        if (!force) _receiptDiagnostics?.retry(key, delay - waited);
        if (action == RetryAction.wait) continue;
        final group = _groupById(entry.conversationId);
        final contact = group == null
            ? _contactByDeviceId(peer)
            : group.hasActiveMember(me.deviceId) && group.hasActiveMember(peer)
            ? _groupMemberContact(group, peer)
            : null;
        if (contact == null || contact.isArchived) {
          _retireAckAttempt(entry);
          continue;
        }
        if (contact.pendingVerification) continue;
        if (action == RetryAction.rest) {
          _receiptDiagnostics?.rest(key, failure!, rest);
          continue;
        }
        if (action == RetryAction.schedule) {
          _receiptRetryDue.add(key);
          _scheduleReceiptSend(peer, entry.conversationId);
          continue;
        }
        if (action == RetryAction.dispatchCompletion) {
          await _dispatchFileCompletion(contact, entry);
          continue;
        }

        // Controls are encrypted afresh. Older queues can still contain
        // ciphertext, which must be pushed without rewriting the payload.
        final fresh = settings;
        if (fresh != null && !identical(fresh, syncEvent)) {
          bool currentSettings() =>
              settingsEpoch == _settingsShareEpoch &&
              identical(fresh, _projectSharedSettings(fresh));
          final next = _replaceQueuedSync(
            entry, fresh, currentSettings, _contactApprovalOwner,
          );
          if (next == null) continue;
          entry = next.entry;
          syncEvent = next.event;
        } else if (digest != null && digest.project) {
          final next = _narrowQueuedDigest(entry, syncEvent!, digest);
          if (next == null) continue;
          entry = next.entry;
          syncEvent = next.event;
          historyCurrent = next.current;
        }
        if (syncEvent?['type'] == 'history_page') {
          historyCurrent ??= _queuedHistoryGuard(syncEvent, historyIndex, peer);
        }
        if (historyCurrent?.call() == false) continue;
        final payload = entry.payload;
        final editCurrent = payload == null
            ? null
            : switch (entry.kind) {
                PendingAckKind.voiceCallSignal => _queuedCallCurrent(
                  contact,
                  payload,
                ),
                PendingAckKind.messageEdit => _outgoingEditCurrent(
                  contact,
                  payload,
                ),
                PendingAckKind.messageReaction => _outgoingReactionCurrent(
                  contact,
                  payload,
                ),
                _ => null,
              };
        if (editCurrent != null && !contact.canSendOutbound) continue;
        if (editCurrent?.call() == false) {
          _retireAckAttempt(entry);
          continue;
        }
        bool authorized(PendingAckDelivery row) {
          if (!queued(row) ||
              editCurrent?.call() == false ||
              _settingsWithdrawn(row, settingsEpoch) ||
              historyCurrent?.call() == false) {
            return false;
          }
          if (!sync && group != null) {
            final live = _groupById(row.conversationId);
            return live != null && _groupReceiptCurrent(live, contact);
          }
          final live = _contactByDeviceId(peer);
          return live != null &&
              live.accountId == contact.accountId &&
              live.canSendOutbound &&
              MessengerController._sameKeys(live, contact) &&
              (!sync ||
                  (_syncRetryAllowed(syncEvent, peer) &&
                      live.ownDevice &&
                      !isOwnDeviceUnconfirmed(live)));
        }

        // A busy page must not delay receipts, re-encrypt its payload,
        // advance retry counters or prepay another quota grant.
        if (sync && !_paceQueuedPage(entry, syncEvent?['type'])) continue;
        final RelayEnvelope envelope;
        if (payload != null) {
          try {
            if (sync) _pausedSavedIntents?[entry] = null;
            envelope = await _encryptQueuedPayload(contact, payload);
          } catch (_) {
            if (authorized(entry)) {
              _enqueuePendingAckDelivery(
                entry.copyWith(
                  lastAttemptedAt: now,
                  attempts: entry.attempts + 1,
                ),
              );
            }
            continue;
          }
        } else {
          final legacy = entry.envelopeJson;
          if (legacy == null) {
            _retireAckAttempt(entry);
            continue;
          }
          try {
            envelope = RelayEnvelope.fromJson(legacy);
          } catch (_) {
            _retireAckAttempt(entry);
            continue;
          }
        }
        if (!authorized(entry)) continue;
        if (sync) onOwnSyncRetrySendForTesting?.call(syncEvent);
        final attempted = entry.copyWith(
          lastAttemptedAt: now,
          attempts: entry.attempts + 1,
        );
        _enqueuePendingAckDelivery(attempted);
        try {
          if (sync) {
            await _deliverQueuedSync(
              contact,
              attempted,
              envelope,
              settingsEpoch,
              historyCurrent: historyCurrent,
              retry: true,
            );
          } else {
            void check() {
              if (!authorized(attempted)) {
                throw const TransportSendCancelled('Queued control changed.');
              }
            }

            await _deliverToContact(
              contact: contact,
              recipientDeviceId: contact.deviceId,
              envelope: envelope,
              beforeHandoff: check,
            );
            check();
            _rememberAcceptedControl(attempted);
          }
          if (queued(attempted)) _retireAckAttempt(attempted);
        } on TransportSendCancelled {
          // A local cancellation says nothing about reachability.
          continue;
        } catch (_) {
          if (sync) unreachableOwnDevices.add(peer);
        }
      }
      if (current()) await _saveSnapshotSilently(notify: false);
    } finally {
      if (--_activeSyncRetryPasses == 0) {
        _activeSyncRetryEntries.clear();
        onOwnSyncRetryPassDoneForTesting?.call();
      }
    }
  }

  void _retireAckAttempt(PendingAckDelivery entry) {
    _clearPendingAckDelivery(
      targetDeviceId: entry.targetDeviceId,
      acknowledgedMessageId: entry.acknowledgedMessageId,
      kind: entry.kind,
      expected: entry,
    );
  }
}

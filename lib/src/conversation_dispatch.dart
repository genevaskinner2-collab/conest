part of 'messenger_controller.dart';

extension _ConversationDispatch on MessengerController {
  /// Sends what is queued for one contact and conversation: the delivered
  /// receipts as one envelope when the contact takes it
  /// ([ApplicationCapability.batchedAcksV1]), then the read receipts. What
  /// is queued while a send waits goes in the next send. A pass does at most
  /// a few sends, or runs a few seconds, and then gives its place in the
  /// queue to the next contact; one whose send fails stops the pass and
  /// leaves the rest to the retry loop for a while.
  Future<void> _sendQueuedReceipts(
    String targetDeviceId,
    String conversationId,
    String queueKey, {
    required bool groupFilesOnly,
  }) async {
    final owner = _directInboxOwner;
    bool current() => !_disposed && identical(owner, _directInboxOwner);
    final receiptTrace = _receiptDiagnostics;
    final skipped = <String>{};
    final clock = Stopwatch()..start();
    var sends = 0;
    var yielded = false;
    while (current()) {
      if (sends >= MessengerController._receiptSendsPerPass ||
          clock.elapsed > MessengerController._receiptPassTime) {
        yielded = true;
        break;
      }
      final me = _snapshot.identity;
      if (me == null) return;
      final failure = _receiptFailedAt[targetDeviceId];
      final resting =
          failure != null &&
          _now().difference(failure.restedAt) <
              MessengerController._receiptFailureRest;
      if (!current()) return;
      final source = _snapshot;
      final scoped = <PendingAckDelivery>[];
      for (final entry in source.pendingAckDeliveries) {
        if (entry.targetDeviceId != targetDeviceId ||
            entry.conversationId != conversationId ||
            entry.kind.carriesEnvelope) {
          continue;
        }
        if (groupFilesOnly &&
            (entry.kind != PendingAckKind.delivered ||
                _groupFileSessions[entry.acknowledgedMessageId]
                        ?.event
                        .groupId !=
                    conversationId)) {
          continue;
        }
        scoped.add(entry);
      }
      if (scoped.isEmpty) break;
      // Resolve the current contact before each send. Removed or blocked
      // contacts need all eligible entries to clear or hold, never a send.
      final group = _groupById(conversationId);
      final contact = group == null
          ? _contactByDeviceId(targetDeviceId)
          : group.hasActiveMember(me.deviceId) &&
                group.hasActiveMember(targetDeviceId)
          ? _groupMemberContact(group, targetDeviceId)
          : null;
      final all =
          contact == null ||
          contact.isArchived ||
          contact.pendingVerification ||
          !contact.canSendOutbound;
      // A fresh pass usually has no retry tickets or concurrent sends.
      // Avoid encoding every queue key when there is nothing to compare.
      final checkKeys =
          _receiptRetryDue.isNotEmpty ||
          _receiptsInFlight.isNotEmpty ||
          skipped.isNotEmpty ||
          (resting && failure.recoveryKey != null);
      final unit = ReceiptCore.next(
        scoped,
        urgentKeys: all || _urgentReceiptKeys.isEmpty
            ? const {}
            : {
                for (final key in _urgentReceiptKeys)
                  if (key.$1 == targetDeviceId && key.$2 == conversationId)
                    '$targetDeviceId|${key.$3}',
              },
        batched:
            contact?.featureCapabilities.contains(
              ApplicationCapability.batchedAcksV1,
            ) ??
            false,
        batchLimit: MessengerController.receiptBatchLimit,
        pass: (
          resting: resting,
          all: all,
          status: (entry) {
            if (!checkKeys) return (due: false, recovery: false, held: false);
            final key = MessengerController._receiptKey(entry);
            return (
              due: _receiptRetryDue.contains(key),
              recovery: resting && failure.recoveryKey == key,
              held: _receiptsInFlight.contains(key) || skipped.contains(key),
            );
          },
          onRest: (entry, defer) {
            if (failure == null) return;
            if (defer &&
                failure.deferredChats.length <
                    MessengerController._receiptSendsPerPass) {
              failure.deferredChats.add(conversationId);
            }
            receiptTrace?.rest(
              MessengerController._receiptKey(entry),
              failure,
              MessengerController._receiptFailureRest -
                  _now().difference(failure.restedAt),
            );
          },
        ),
      );
      if (!current()) return;
      if (!identical(
            source.pendingAckDeliveries,
            _snapshot.pendingAckDeliveries,
          ) ||
          !identical(source.groups, _snapshot.groups) ||
          !identical(source.contacts, _snapshot.contacts) ||
          !identical(failure, _receiptFailedAt[targetDeviceId])) {
        continue;
      }
      if (unit.isEmpty) break;
      if (contact == null || contact.isArchived) {
        // A single stale chat can contain a whole offline backlog. Drop
        // only the selected instances and keep all other chats in order.
        final retired = Set<PendingAckDelivery>.identity()..addAll(unit);
        final remaining = [
          for (final row in source.pendingAckDeliveries)
            if (!retired.contains(row)) row,
        ];
        _snapshot = _snapshot.copyWith(pendingAckDeliveries: remaining);
        for (final entry in retired) {
          _invalidateSyncEntry(entry);
          _receiptDiagnostics?.clear(MessengerController._receiptKey(entry));
        }
        continue;
      }
      if (all) break;
      final unitKeys = unit
          .map(MessengerController._receiptKey)
          .toList(growable: false);
      final recovery = resting && unitKeys.contains(failure.recoveryKey)
          ? failure
          : null;
      // Spend the one permit before awaiting: other successful sends cannot
      // queue another probe, even while this one is still being encrypted.
      if (recovery != null) {
        final proof = recovery.recoveryProof;
        recovery.recoveryKey = null;
        recovery.recoveryProof = null;
        // A queue wait may have outlived a policy/key/membership change.
        if (proof == null ||
            unit.any((entry) => entry.attempts >= 30) ||
            !_receiptRecoveryRouteAllowed(
              proof.contact,
              proof.route,
              unit.first,
            )) {
          skipped.addAll(unitKeys);
          continue;
        }
      }
      final now = _now();
      if (!current()) return;
      final reading = unit.first.kind == PendingAckKind.read;
      final batch = ReceiptBatch<PendingAckDelivery>();
      final queued = batch.begin(
        _snapshot.pendingAckDeliveries,
        unit,
        attempt: (entry) =>
            entry.copyWith(lastAttemptedAt: now, attempts: entry.attempts + 1),
        covered: !reading
            ? null
            : (entry) =>
                  entry.kind == PendingAckKind.delivered &&
                  entry.targetDeviceId == targetDeviceId &&
                  entry.conversationId == conversationId &&
                  entry.acknowledgedMessageId ==
                      unit.first.acknowledgedMessageId,
      );
      if (queued == null) continue;
      for (final entry in unit) {
        _observeReceipt(entry, preexisting: true);
      }
      _snapshot = _snapshot.copyWith(pendingAckDeliveries: queued);
      _receiptRetryDue.removeAll(unitKeys);
      _receiptsInFlight.addAll(unitKeys);
      final observation = receiptTrace?.attempt(queueKey, unitKeys);
      Object? failureReason;
      try {
        if (reading) {
          await _deliverReadReceipt(
            me: me,
            contact: contact,
            conversationId: conversationId,
            acknowledgedMessageId: unit.first.acknowledgedMessageId,
            observation: observation,
          );
        } else {
          await _sendDeliveredReceipts(
            me,
            contact,
            conversationId,
            unit,
            observation,
          );
        }
      } catch (error) {
        failureReason = error;
      } finally {
        observation?.finish(failureReason);
        if (current()) {
          _receiptsInFlight.removeAll(unitKeys);
          for (final entry in unit) {
            _urgentReceiptKeys.remove(_arrivalKey(entry));
          }
        }
      }
      if (!current()) return;
      final outcome = switch (failureReason) {
        null => ReceiptOutcome.accepted,
        LimiterRefused(sendAttempted: false) => ReceiptOutcome.refused,
        LimiterRefused() => ReceiptOutcome.attemptedRefusal,
        _ => ReceiptOutcome.failed,
      };
      final sent = outcome == ReceiptOutcome.accepted;
      final result = finishReceipt(
        outcome,
        sameFailure: identical(_receiptFailedAt[targetDeviceId], failure),
        recovery: recovery != null,
        maximum: MessengerController._receiptFailureRest,
        retryIn: failureReason is LimiterRefused ? failureReason.retryIn : null,
      );
      final delivered = <PendingAckDelivery>[];
      final next = batch.finish(
        _snapshot.pendingAckDeliveries,
        sent: sent,
        refund: result.restore
            ? (before, attempted) =>
                  attempted.copyWith(attempts: before.attempts)
            : null,
        removed: (entry) {
          receiptTrace?.clear(MessengerController._receiptKey(entry));
          if (!reading) delivered.add(entry);
        },
      );
      if (next != null) {
        _snapshot = _snapshot.copyWith(pendingAckDeliveries: next);
      }
      if (sent) receiptEnvelopesSent++;
      sends++;
      skipped.addAll(unitKeys);
      if (delivered.isNotEmpty) {
        _sendRouteFollowUps(delivered, conversationId);
      } else if (reading || !sent) {
        for (final entry in unit) {
          _routeReceiptAfterFlight.remove(_arrivalKey(entry));
        }
      }
      if (!sent) {
        if (result.rest > Duration.zero) {
          final now = _now();
          if (!current()) return;
          final epoch = _ReceiptFailure(
            failedAt: now,
            restedAt: now.subtract(
              MessengerController._receiptFailureRest - result.rest,
            ),
          );
          _receiptFailedAt[targetDeviceId] = epoch;
          receiptTrace?.failure(epoch, targetDeviceId, result.rest);
        }
        while (_receiptFailedAt.length > 256) {
          _receiptFailedAt.remove(_receiptFailedAt.keys.first);
        }
        break;
      }
      if (result.recover) {
        if (failure != null) receiptTrace?.recovered(failure);
        _receiptFailedAt.remove(targetDeviceId);
        if (!_disposed && result.wake && recovery != null) {
          // A successful recovery ends the peer-wide rest. Wake other
          // deferred chats through the usual queue, which rechecks current
          // membership and policy. Overflow keeps the normal retry cadence.
          for (final chat in recovery.deferredChats) {
            if (chat != conversationId) {
              _scheduleReceiptSend(targetDeviceId, chat);
            }
          }
        }
      }
    }
    if (!current()) return;
    // Still more to send: back of the queue, so other contacts go first.
    if (yielded) {
      _scheduleReceiptSend(
        targetDeviceId,
        conversationId,
        urgent: _urgentReceiptKeys.any(
          (k) => k.$1 == targetDeviceId && k.$2 == conversationId,
        ),
        groupFile: groupFilesOnly,
      );
    }
    try {
      await _saveSnapshotSilently(notify: false, debounce: true);
    } catch (error) {
      // The queue is saved with the next change.
      recordError('vault', 'Receipt queue not saved: $error');
    }
  }

  Future<void> _sendDeliveredReceipts(
    IdentityRecord me,
    ContactRecord contact,
    String conversationId,
    List<PendingAckDelivery> entries,
    ReceiptDiagnosticAttempt? observation,
  ) async {
    List<String>? routesOf(String id) {
      final key = (contact.deviceId, conversationId, id);
      final arrivals = _arrivals[key];
      if (arrivals == null || arrivals.arrived.isEmpty) return null;
      arrivals.acked.addAll(arrivals.arrived.keys);
      final names = [for (final route in arrivals.arrived.keys) route.name];
      _receiptRoutesNamed.remove(key);
      _receiptRoutesNamed[key] = names.toSet();
      while (_receiptRoutesNamed.length > 512) {
        _receiptRoutesNamed.remove(_receiptRoutesNamed.keys.first);
      }
      return names;
    }

    final first = entries.first.acknowledgedMessageId;
    final firstRoutes = routesOf(first);
    final Map<String, Object?> plaintext = {
      'receipt': 'delivered',
      'acknowledgedMessageId': first,
      'routes': ?firstRoutes,
      'arrivedAt': ?_arrivedAtOf(contact, conversationId, first),
    };
    if (entries.length > 1) {
      plaintext['acknowledgedMessageIds'] = [
        for (final entry in entries) entry.acknowledgedMessageId,
      ];
      final routes = <String, List<String>?>{
        for (final entry in entries.skip(1))
          entry.acknowledgedMessageId: routesOf(entry.acknowledgedMessageId),
      }..removeWhere((_, named) => named == null);
      if (routes.isNotEmpty) plaintext['routesById'] = routes;
      final arrived = <String, String>{
        for (final entry in entries.skip(1))
          entry.acknowledgedMessageId: ?_arrivedAtOf(
            contact,
            conversationId,
            entry.acknowledgedMessageId,
          ),
      };
      if (arrived.isNotEmpty) plaintext['arrivedAtById'] = arrived;
    }
    final guard = _receiptGuard(contact, conversationId);
    guard();
    final nonce = _randomId('ack');
    final returns = _fileReturns;
    if (returns != null) {
      for (final entry in entries) {
        returns.link(nonce, entry.acknowledgedMessageId, group: true);
      }
    }
    final ack = await _crypto.encryptPayloadEnvelope(
      kind: 'ack',
      messageId: nonce,
      conversationId: conversationId,
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: contact.deviceId,
      contact: contact,
      plaintext: jsonEncode(plaintext),
      createdAt: _now().toUtc(),
      acknowledgedMessageId: first,
    );
    observation?.encrypted();
    observation?.transport();
    await _deliverToContact(
      contact: contact,
      recipientDeviceId: contact.deviceId,
      envelope: ack,
      beforeHandoff: guard,
    );
    guard();
  }

  Future<void> _deliverReadReceipt({
    required IdentityRecord me,
    required ContactRecord contact,
    required String conversationId,
    required String acknowledgedMessageId,
    ReceiptDiagnosticAttempt? observation,
  }) async {
    final guard = _receiptGuard(contact, conversationId);
    guard();
    final receipt = await _crypto.encryptPayloadEnvelope(
      kind: 'ack',
      messageId: _randomId('read'),
      conversationId: conversationId,
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: contact.deviceId,
      contact: contact,
      plaintext: jsonEncode({
        'receipt': 'read',
        'acknowledgedMessageId': acknowledgedMessageId,
        if (_arrivals[(contact.deviceId, conversationId, acknowledgedMessageId)]
                ?.arrived
                .keys
            case final routes? when routes.isNotEmpty)
          'routes': [for (final route in routes) route.name],
      }),
      createdAt: _now().toUtc(),
      acknowledgedMessageId: acknowledgedMessageId,
    );
    observation?.encrypted();
    observation?.transport();
    await _deliverToContact(
      contact: contact,
      recipientDeviceId: contact.deviceId,
      envelope: receipt,
      beforeHandoff: guard,
    );
    guard();
  }
}

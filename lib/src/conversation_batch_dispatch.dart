part of 'messenger_controller.dart';

extension _ConversationBatchDispatch on MessengerController {
  void _pulseConversations() {
    if (!_disposed) conversationRevision.value++;
  }

  Future<_EnvelopeProcessingOutcome> _processEnvelopeBatch(
    List<RelayEnvelope> envelopes, {
    PeerRouteKind ingressKind = PeerRouteKind.relay,
    required bool failOnProcessingError,
    bool callerSavesBeforeAck = false,
    MessageRoute? route,
  }) async {
    const retired = _EnvelopeProcessingOutcome(contended: true);
    if (_historyInactive) return retired;
    final batches = _inboxBatches;
    bool current() => !_historyInactive && identical(batches, _inboxBatches);
    batches.enter();
    var outcome = const _EnvelopeProcessingOutcome();
    final handling = Stopwatch()..start();
    late final BatchActions actions;
    try {
      // The route travels with this batch even when different carriers
      // process envelopes concurrently.
      outcome = await runZoned(
        () => _measureEnvelopeStage(
          EnvelopeStage.batchDispatch,
          () => _processEnvelopesInternal(envelopes, ingressKind),
        ),
        zoneValues: {MessengerController._ingressRouteKey: route},
      );
    } finally {
      final durable = _needsEnvelopeDurability(envelopes);
      actions = batches.leave(
        parked: outcome.parked > 0,
        durable: durable,
        callerSavesBeforeAck: callerSavesBeforeAck,
        strict: failOnProcessingError,
        failed: outcome.failed > 0,
      );
      if (durable && !actions.retired) {
        envelopeHandling.add(handling.elapsedMicroseconds);
      }
      if (actions.publish && current()) {
        _publishEnvelopeShell();
        if (current()) {
          if (actions.refresh) _pulseConversations();
          if (current()) _scheduleTransferForegroundSync();
        }
      }
    }
    if (actions.retired || !current()) return retired;
    // Leased text normally has a mandatory caller write. Parked transfer
    // telemetry also needs a write before its lease can be acknowledged.
    if (actions.save) {
      try {
        await _measureEnvelopeStage(
          EnvelopeStage.parkedSave,
          () => _saveSnapshotSilently(notify: false),
        );
      } catch (error) {
        if (!current()) return retired;
        recordError('vault', 'Parked envelopes not saved: $error');
        if (failOnProcessingError) rethrow;
      }
    }
    if (!current()) return retired;
    if (actions.fail) {
      throw StateError(
        '${outcome.failed} relay envelope(s) failed during processing.',
      );
    }
    return outcome;
  }
}

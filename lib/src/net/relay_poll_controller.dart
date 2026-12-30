part of '../messenger_controller.dart';

/// Captured once per request. Replacing a profile retires the inbox even
/// when the original device returns. A lease belongs to its original key.
final class _MailboxTurn {
  _MailboxTurn(this.controller, this.me)
    : owner = controller._relayOwner,
      inbox = controller._directInboxOwner,
      runtime = controller._runtimeStart;

  final MessengerController controller;
  final IdentityRecord me;
  final Object? owner;
  final Object inbox;
  final Object? runtime;

  bool get current =>
      !controller._disposed &&
      controller.conestActive &&
      identical(owner, controller._relayOwner) &&
      identical(inbox, controller._directInboxOwner) &&
      identical(runtime, controller._runtimeStart) &&
      controller.identity?.deviceId == me.deviceId;

  bool permits(PeerEndpoint route) {
    if (!current) return false;
    final user = controller.identity!;
    if (route.kind == PeerRouteKind.lan) {
      return controller._localRelayNode.isRunning &&
          route.port == user.localRelayPort;
    }
    if (!controller._mailboxRoutes(user).contains(route)) return false;
    // A configured lease still belongs to that configuration even if
    // someone else also advertised the same address.
    if (!identical(user.configuredRelays, me.configuredRelays) &&
        me.configuredRelays.any((r) => r.routeKey == route.routeKey)) {
      return user.configuredRelays.any((r) => r.routeKey == route.routeKey);
    }
    return true;
  }

  bool accepts(PeerEndpoint route, String? pin) =>
      permits(route) &&
      (route.kind == PeerRouteKind.lan ||
          controller._pinnedIdentityKeyForRoute(route) == pin);
}

/// Mailbox traffic uses the user's current relay list and live contact
/// routes they allow. A health sample only describes a past operation.
/// Immutable input identities let each batch recheck consent in O(1).
final class _MailboxRoutes {
  _MailboxRoutes(
    IdentityRecord me,
    this.contacts,
    bool Function(PeerEndpoint) allowed,
  ) : configured = me.configuredRelays,
      automatic = me.autoUseContactRelays,
      online = me.connectivity.onlineEnabled {
    if (!online) return;
    void include(PeerEndpoint route) {
      if (route.kind == PeerRouteKind.relay &&
          allowed(route) &&
          !_byAddress.containsKey(route.routeKey)) {
        _byAddress[route.routeKey] = route;
        routes.add(route);
      }
    }

    configured.forEach(include);
    if (!automatic) return;
    for (final contact in contacts) {
      if (contact.isHiddenDevice ||
          contact.isArchived ||
          contact.accountKeysDiffer ||
          contact.pairingState == ContactPairingState.declined ||
          contact.pairingState == ContactPairingState.cancelled) {
        continue;
      }
      // A pending invite may still receive its answer through this route.
      contact.prioritizedRouteHints.forEach(include);
    }
  }

  final List<PeerEndpoint> configured;
  final List<ContactRecord> contacts;
  final bool automatic;
  final bool online;
  final routes = <PeerEndpoint>[];
  final _byAddress = <String, PeerEndpoint>{};
  late final invitations = InviteRelayPlan(configured, routes);

  bool contains(PeerEndpoint route) {
    final active = _byAddress[route.routeKey];
    return active != null && active.path == route.path;
  }

  bool matches(IdentityRecord me, List<ContactRecord> rows) =>
      identical(configured, me.configuredRelays) &&
      identical(contacts, rows) &&
      automatic == me.autoUseContactRelays &&
      online == me.connectivity.onlineEnabled;
}

extension _RelayPollController on MessengerController {
  _MailboxRoutes _mailboxRoutes(IdentityRecord me) {
    final contacts = _snapshot.contacts;
    final cached = _mailboxes;
    if (cached != null && cached.matches(me, contacts)) return cached;
    return _mailboxes = _MailboxRoutes(me, contacts, _allowsAdvertisedRoute);
  }

  void _retireMailboxPolling() {
    _mailboxes = null;
    _pollCompleter = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _nextScheduledPollAt = null;
    _pollCadence = null;
    _stopLongPoll();
    _relayTiming.clear();
    _subscriptionBackoff.clear();
  }

  PollCadence _cadence({bool polling = false}) {
    final mode = _runtimeMode;
    final background = mode == _RuntimeMode.backgroundEnabled;
    final android = kIsWeb || Platform.isAndroid;
    final traffic = polling && !_cold.active
        ? _transferPollTraffic()
        : PollTraffic.quiet;
    return pollCadence(
      foreground: _appInForeground,
      busy: mode == _RuntimeMode.foregroundActive,
      android: android,
      backgroundAllowed: background,
      cold: _cold.active,
      receiptDue:
          polling &&
          background &&
          !android &&
          !_cold.active &&
          traffic == PollTraffic.quiet &&
          _hasAwaitingRecipientAck,
      factor: _appInForeground ? 1 : _backgroundEnergyFactor,
      traffic: traffic,
    );
  }

  Duration? _currentPollInterval() =>
      hasIdentity ? _cadence(polling: true).poll : null;

  Duration _heartbeatIntervalForCurrentRuntime(IdentityRecord me) =>
      _cadence().heartbeat;

  // A reload can retire the poll after decryption yet preserve the direct
  // inbox. Only finish the lease for exact copies that inbox still holds.
  // A seen ID alone also covers discarded traffic and is insufficient.
  bool _holdsDirectLease(_MailboxTurn original, List<RelayEnvelope> rows) {
    if (_historyInactive ||
        !identical(original.inbox, _directInboxOwner) ||
        rows.isEmpty) {
      return false;
    }
    for (final row in rows) {
      if (row.kind != 'direct_message' ||
          !_seenEnvelopeIdSet.contains(row.messageId) ||
          _receiptSender(original.inbox, row) == null ||
          _snapshot.seenMessageDigests[row.messageId] !=
              MessengerController._envelopeDigest(row)) {
        return false;
      }
    }
    return true;
  }

  /// Polls, long polls and subscriptions share one durable handoff.
  /// A failed save, a contended batch or a stale owner leaves the lease
  /// at the relay for replay. Transfer-only telemetry can be replayed.
  Future<({int processed, bool durable, bool acknowledged})?> _acceptRelayBatch(
    _MailboxTurn turn,
    PeerEndpoint route,
    String? pin,
    RelayFetchBatch batch, {
    RelayPollSlot? slot,
  }) async {
    var delivery = turn;
    bool current() => (slot?.active ?? true) && delivery.accepts(route, pin);
    if (!current()) return null;
    final envelopes = batch.envelopes;
    final outcome = await _processEnvelopeBatch(
      envelopes,
      failOnProcessingError: true,
      callerSavesBeforeAck: true,
      route: _routeForPolled(route),
    );
    if (!current()) {
      // Only a completed, direct-only dispatch may cross a same-owner
      // reload. A late fetch, canceled watcher or mixed batch never can.
      if (slot != null ||
          batch.leaseId == null ||
          outcome.contended ||
          outcome.failed != 0 ||
          outcome.parked != 0 ||
          _relayOwner == null ||
          identical(turn.owner, _relayOwner) ||
          !_holdsDirectLease(turn, envelopes)) {
        return null;
      }
      // Keep the original route configuration and pin through the fresh
      // save. Do not revive the old poll or its remaining routes.
      delivery = _MailboxTurn(this, turn.me);
      if (!current()) return null;
    }
    final durable = _needsEnvelopeDurability(envelopes);
    if (durable) {
      await _saveSnapshotSilently(notify: false);
      if (!current() ||
          !identical(turn, delivery) && !_holdsDirectLease(turn, envelopes)) {
        return null;
      }
    }
    var acknowledged = false;
    if (batch.leaseId case final leaseId? when !outcome.contended) {
      await _relayClient.acknowledgeLease(
        host: route.host,
        port: route.port,
        protocol: route.protocol,
        recipientDeviceId: turn.me.deviceId,
        leaseId: leaseId,
        expectedIdentityPublicKeyBase64: pin,
      );
      if (!current()) return null;
      acknowledged = true;
    }
    return (
      processed: outcome.processed,
      durable: durable,
      acknowledged: acknowledged,
    );
  }

  void _reschedulePolling() {
    final enabled = !_disposed && conestActive && hasIdentity;
    final interval = enabled && _pollCompleter == null
        ? _currentPollInterval()
        : null;
    // Do not slide a pending poll forward on every progress notification.
    // A changed cadence still takes effect immediately in either direction.
    if (_pollTimer?.isActive == true &&
        interval != null &&
        interval == _pollCadence) {
      notifyListeners();
      return;
    }
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollCadence = interval;
    _nextScheduledPollAt = null;
    if (_disposed || !conestActive) return;
    if (interval != null) {
      _nextScheduledPollAt = _now().add(interval);
      _pollTimer = Timer(interval, () {
        _pollTimer = null;
        _nextScheduledPollAt = null;
        unawaited(pollNow());
      });
    }
    notifyListeners();
  }

  Future<void> _pollMailbox() async {
    if (_disposed || !hasIdentity || !conestActive) {
      return;
    }
    final activePoll = _pollCompleter;
    if (activePoll != null) {
      await activePoll.future;
      return;
    }
    final pollCompleter = Completer<void>();
    _pollCompleter = pollCompleter;
    final turn = _MailboxTurn(this, _requireIdentity());
    bool current() => identical(_pollCompleter, pollCompleter) && turn.current;
    // An explicit refresh supersedes the pending timer. One follow-up
    // will be armed in finally using the then-current policy.
    _pollTimer?.cancel();
    _pollTimer = null;
    _nextScheduledPollAt = null;
    notifyListeners();
    // Plugging a laptop in or out changes what Automatic is (once a minute
    // at most).
    unawaited(_energyPolicy.refresh());
    try {
      if (!current()) return;
      _schedulePendingContactPairingRetries();
      await _ensureLocalRelayRunning();
      if (!current()) return;
      await _refreshLanAddresses(persist: false);
      if (!current()) return;
      await _ensurePairingBeaconRunning();
      if (!current()) return;
      await _sendPairingRouteBeacon();
      if (!current()) return;
      unawaited(_announcePairingAvailabilityIfNeeded());
      final me = _requireIdentity();
      final pollRoutes = _pollRoutesForIdentity(me);
      var processed = 0;
      var displayableProcessed = 0;
      var attemptedRelay = false;
      var relaySuccess = false;
      final routeNotes = <String>[];

      for (final route in pollRoutes) {
        if (!current()) return;
        try {
          if (!turn.permits(route) || _shouldSkipSlowPollRoute(route)) {
            continue;
          }
          if (route.kind == PeerRouteKind.relay) {
            attemptedRelay = true;
          }
          _fetchCallCount++;
          final expectedRelayKey = await _requireOperationalRelayPin(route);
          if (!turn.accepts(route, expectedRelayKey)) continue;
          final stopwatch = Stopwatch()..start();
          final batch = await _relayClient
              .fetchLeasedEnvelopes(
                host: route.host,
                port: route.port,
                protocol: route.protocol,
                recipientDeviceId: me.deviceId,
                expectedIdentityPublicKeyBase64: expectedRelayKey,
                timeout: route.kind == PeerRouteKind.lan
                    ? const Duration(milliseconds: 900)
                    : _relayFetchTimeout(route),
                leaseFor: _relayLeaseFor(route),
              )
              .catchError((Object error) {
                if (current() &&
                    error is TimeoutException &&
                    route.kind != PeerRouteKind.lan) {
                  _relayTiming.timedOut(route.routeKey);
                }
                throw error;
              });
          if (!turn.accepts(route, expectedRelayKey)) continue;
          final envelopes = batch.envelopes;
          stopwatch.stop();
          _relayTiming.elapsed(route.routeKey, stopwatch.elapsed);
          _routeHealthTracker.recordSuccess(
            route,
            fetch: true,
            latency: stopwatch.elapsed,
          );
          if (route.kind == PeerRouteKind.relay) {
            relaySuccess = true;
          }
          final outcome = await _acceptRelayBatch(
            turn,
            route,
            expectedRelayKey,
            batch,
          );
          if (outcome == null) continue;
          processed += outcome.processed;
          if (outcome.durable) displayableProcessed += outcome.processed;
          if (envelopes.isNotEmpty) {
            routeNotes.add('${route.kind.name}:${route.host}');
          }
        } catch (error) {
          if (!current()) return;
          if (!turn.permits(route)) continue;
          _routeHealthTracker.recordFailure(route, error: error.toString());
          if (route.kind == PeerRouteKind.relay) {
            attemptedRelay = true;
            if (_debugBuildId != null) {
              appendDebugLog('Relay fetch from ${route.host} failed: $error');
            }
          }
        }
      }
      if (!current()) return;
      final lobbyProcessed = await _pollLanLobbyMailbox();
      if (!current()) return;
      processed += lobbyProcessed;
      displayableProcessed += lobbyProcessed;
      await _retryUnacknowledgedMessages();
      if (!current()) return;
      _catchUpGroupsNow();
      _noticeUnconfirmedOwnDevices();
      _maybePeriodicRouteRecheck();
      final heartbeatResult = await _runHeartbeatPass();
      if (!current()) return;

      _lastRelayStatus = _networkSummary(
        me,
        internetRelayHealthy: attemptedRelay ? relaySuccess : null,
      );
      if (processed > 0) {
        if (displayableProcessed > 0) {
          _markRuntimeActivity();
          _setTransientStatus(
            'Received $displayableProcessed item(s) via ${routeNotes.isEmpty ? 'known routes' : routeNotes.join(', ')}.',
          );
        }
      } else if (heartbeatResult.changed) {
        await _saveSnapshotSilently(debounce: true);
      } else {
        notifyListeners();
      }
    } catch (error) {
      if (!current()) return;
      _lastRelayStatus = 'poll failed';
      _statusMessage = 'Route poll failed: $error';
      notifyListeners();
    } finally {
      if (!pollCompleter.isCompleted) pollCompleter.complete();
      if (identical(_pollCompleter, pollCompleter)) {
        _pollCompleter = null;
        if (!_disposed && conestActive) _reschedulePolling();
      }
    }
  }

  DateTime? _relayReadyAt(PeerEndpoint route) {
    final backoff = _routeHealthTracker.runtimeFor(route)?.backoffUntil;
    // A reply can put all addresses of the same relay on hold, including
    // addresses whose own most recent attempt succeeded.
    final wait = (_relayClient as _ScoringRelayClient).rateLimitedUntil(
      route.host,
      route.port,
      _pinnedIdentityKeyForRoute(route),
    );
    return backoff == null || (wait != null && wait.isAfter(backoff))
        ? wait
        : backoff;
  }

  RelayWatchChoice _watchChoice(IdentityRecord me, int slot) {
    var plan = _watchPlan;
    if (plan == null || !identical(plan.source, me.configuredRelays)) {
      _watchPlan = plan = RelayWatchPlan(me.configuredRelays);
    }
    return plan.select(slot, _now(), _relayReadyAt);
  }

  bool _shouldSkipSlowPollRoute(PeerEndpoint route) {
    if (route.kind != PeerRouteKind.relay) {
      return !_routeHealthTracker.isEligibleNow(route);
    }
    return _relayReadyAt(route)?.isAfter(_now()) == true;
  }

  Future<void> _runLongPollLoop(RelayPollSlot slot) async {
    final empty = RelayPollBackoff();
    while (slot.active && !_disposed && conestActive) {
      final me = identity;
      if (me == null || !me.connectivity.onlineEnabled) break;
      if (!_watchAllowed(slot)) {
        await slot.park();
        continue;
      }
      final choice = _watchChoice(me, slot.index);
      final route = choice.route;
      if (route == null) {
        await slot.park(choice.retry);
        continue;
      }
      // A relay with v2 sessions pushes instead (M26): one subscription.
      if (_relayClient.supportsSubscribe(
        host: route.host,
        port: route.port,
        protocol: route.protocol,
        expectedIdentityPublicKeyBase64: _pinnedIdentityKeyForRoute(route),
      )) {
        empty.reset();
        await _watchRelaySubscription(route, me, slot);
        continue;
      }
      final turn = _MailboxTurn(this, me);
      final stopwatch = Stopwatch()..start();
      late final Duration started;
      String? expectedRelayKey;
      RelayFetchBatch batch = const RelayFetchBatch(envelopes: []);
      try {
        expectedRelayKey = await _requireOperationalRelayPin(route);
        if (!slot.active) return;
        final current = identity;
        if (!turn.accepts(route, expectedRelayKey) ||
            !_watchAllowed(slot) ||
            current == null ||
            _pickPrimaryRelayForLongPoll(current, slot: slot.index)?.routeKey !=
                route.routeKey) {
          continue;
        }
        slot.fetching(route.routeKey);
        started = stopwatch.elapsed;
        try {
          batch = await _relayClient
              .fetchLeasedEnvelopes(
                host: route.host,
                port: route.port,
                protocol: route.protocol,
                recipientDeviceId: me.deviceId,
                waitFor: const Duration(seconds: 25),
                timeout: _relayFetchTimeout(route),
                leaseFor: _relayLeaseFor(route),
                expectedIdentityPublicKeyBase64: expectedRelayKey,
              )
              .catchError((Object error) {
                if (slot.active && turn.current && error is TimeoutException) {
                  _relayTiming.timedOut(route.routeKey);
                }
                throw error;
              });
        } finally {
          slot.fetched();
        }
        stopwatch.stop();
        if (!slot.active) return;
        if (!turn.accepts(route, expectedRelayKey)) continue;
        _routeHealthTracker.recordSuccess(
          route,
          fetch: true,
          latency: stopwatch.elapsed,
        );
        _noteRelayFetched(route.host);
      } catch (error) {
        stopwatch.stop();
        if (!slot.active) return;
        if (!turn.permits(route)) continue;
        empty.reset();
        _routeHealthTracker.recordFailure(route, error: error.toString());
        if (_debugBuildId != null) {
          appendDebugLog(
            'Relay long poll to ${route.host} failed after '
            '${stopwatch.elapsedMilliseconds} ms: $error',
          );
        }
        await slot.backoff(const Duration(seconds: 2));
        continue;
      }
      final envelopes = batch.envelopes;
      if (envelopes.isNotEmpty) {
        empty.reset();
        try {
          final outcome = await _acceptRelayBatch(
            turn,
            route,
            expectedRelayKey,
            batch,
            slot: slot,
          );
          if (outcome == null) continue;
          if (outcome.durable) {
            _markRuntimeActivity();
            notifyListeners();
          }
        } catch (error) {
          if (!turn.current) continue;
          // The lease expires and replays. Message-id deduplication makes
          // that safe, while preserving at-least-once delivery. This also
          // covers a failed vault commit or envelope handler.
          appendDebugLog(
            'Relay lease retained after processing/save failure: $error',
          );
          continue;
        }
      } else {
        // Relay returned empty almost instantly: it does not wait (an older
        // build), or this address already holds its share of waiting polls
        // (many devices behind one NAT). Each time longer (up to 10 s), so
        // the polls do not use up the address's budget.
        // Waiting for a relay pin is independent of the actual fetch.
        final wait = empty.empty(route, stopwatch.elapsed - started);
        if (wait > Duration.zero) await slot.backoff(wait);
      }
    }
  }

  /// Takes what [route] pushes over a subscription (a relay with v2
  /// sessions), processing and acknowledging each batch as a long poll
  /// would, until the subscription ends, the loop stops, or another relay
  /// should be watched in this slot (checked at least every heartbeat).
  Future<void> _watchRelaySubscription(
    PeerEndpoint route,
    IdentityRecord me,
    RelayPollSlot slot,
  ) async {
    final turn = _MailboxTurn(this, me);
    bool selected() {
      final current = identity;
      return slot.active &&
          turn.current &&
          current != null &&
          _watchAllowed(slot) &&
          _pickPrimaryRelayForLongPoll(current, slot: slot.index)?.routeKey ==
              route.routeKey;
    }

    final stopwatch = Stopwatch()..start();
    var stoppedOnPurpose = false;
    try {
      final expectedRelayKey = await _requireOperationalRelayPin(route);
      if (!selected() || !turn.accepts(route, expectedRelayKey)) return;
      final batches = _relayClient.subscribeEnvelopes(
        host: route.host,
        port: route.port,
        protocol: route.protocol,
        recipientDeviceId: me.deviceId,
        leaseFor: _relayLeaseFor(route),
        expectedIdentityPublicKeyBase64: expectedRelayKey,
      );
      await for (final batch in slot.watch(
        route.host,
        route.routeKey,
        batches,
      )) {
        if (!slot.active || !turn.accepts(route, expectedRelayKey)) return;
        _routeHealthTracker.recordSuccess(
          route,
          fetch: true,
          latency: stopwatch.elapsed,
        );
        _noteRelayFetched(route.host);
        stopwatch.reset();
        final envelopes = batch.envelopes;
        if (envelopes.isNotEmpty) {
          try {
            final outcome = await _acceptRelayBatch(
              turn,
              route,
              expectedRelayKey,
              batch,
              slot: slot,
            );
            if (outcome == null) return;
            _subscriptionBackoff.delivered(
              route.routeKey,
              acknowledged: outcome.acknowledged,
            );
            if (outcome.durable) {
              _markRuntimeActivity();
              notifyListeners();
            }
          } catch (error) {
            if (!turn.current) return;
            // The lease runs out and the relay pushes the batch again.
            appendDebugLog('Relay lease retained after a pushed batch: $error');
          }
        }
        if (!selected()) {
          stoppedOnPurpose = true;
          break;
        }
      }
      // The relay ended the subscription cleanly: not again at once (a
      // relay that does so in a loop must not be hammered).
      if (!stoppedOnPurpose && selected()) {
        await slot.backoff(const Duration(seconds: 2));
      }
    } catch (error) {
      if (!slot.active || !turn.current) return;
      if (error is RelayV2Unavailable && error.message.contains('too slow')) {
        // This device was the slow one: not the relay's fault, and not to
        // be retried at once. The wait grows each time, up to a minute.
        await slot.backoff(_subscriptionBackoff.cutOff(route.routeKey));
        return;
      }
      _routeHealthTracker.recordFailure(route, error: error.toString());
      if (_debugBuildId != null) {
        appendDebugLog('Relay subscription to ${route.host} ended: $error');
      }
      await slot.backoff(const Duration(seconds: 2));
    }
  }
}

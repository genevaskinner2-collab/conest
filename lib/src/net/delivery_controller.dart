part of '../messenger_controller.dart';

extension _DeliveryController on MessengerController {
  Future<_DeliveryRoute> _deliverToContact({
    Map<TransportKind, HolderTurn>? holderCarriers,
    required ContactRecord contact,
    required String recipientDeviceId,
    required RelayEnvelope envelope,
    bool allowRelayedPaths = true,
    bool allowLegacyRoutes = true,
    Set<TransportKind>? allowedUnifiedKinds,
    bool irohFirst = false,
    bool background = false,
    bool allowForwarding = true,
    // Routes this message already went on (an extra copy takes another).
    Set<String> excludeRouteKeys = const {},
    // An extra copy: the caller notes the route itself.
    bool extraCopy = false,
    bool initialText = false,
    // Kinds of direct routes to leave out (one LAN address is as good as
    // another for a copy).
    Set<PeerRouteKind> skipLegacyKinds = const {},
    // For file blocks: the file's size, which picks its content class.
    int? fileSizeBytes,
    // Session setup (bundles, hellos) tries every allowed route, also the
    // ones resting after failures: a route that works one way must not
    // keep the other side from learning this device's session keys.
    bool ignoreRouteBackoff = false,
    // A retry that leaves out the stores holding the message: finding no
    // other route to try is no error to report.
    bool quietWithoutOtherRoute = false,
    void Function()? beforeHandoff,
    _TextSend? textSend,
  }) async {
    // Nothing is allocated or timed on the normal path without a failure.
    final owner = _contactApprovalGeneration;
    final peer = _indexedContactByDeviceId(contact.deviceId);
    // A group member may be represented by a group profile without a
    // usable private contact. Its group's own admission guards still apply.
    final direct = peer != null && peer.canSendOutbound;
    bool currentOwner() {
      if (_disposed ||
          !conestActive ||
          !identical(owner, _contactApprovalGeneration)) {
        return false;
      }
      final live = _indexedContactByDeviceId(contact.deviceId);
      if (peer == null) return live == null;
      if (direct && !contact.sameRecipientAs(peer)) return false;
      return identical(peer, live) ||
          (live != null &&
              !live.isArchived &&
              !live.pendingVerification &&
              (!direct || live.canSendOutbound) &&
              peer.sameRecipientAs(live));
    }

    void requireOwner() {
      if (!currentOwner()) {
        throw const TransportSendCancelled('Delivery owner changed.');
      }
    }

    final previousPause = initialText ? _irohPauses[contact.deviceId] : null;
    final returns = _fileReturns;
    returns?.handingOff(envelope.messageId);
    // History pulls and receipt traffic can run automatically in response
    // to an incoming message. They must not spend that peer's one early
    // retry. Only a new primary message handoff can supply this proof.
    final primaryMessage = !extraCopy &&
        (envelope.kind == 'direct_message' || envelope.kind == 'group_message');
    final receiptFailure = primaryMessage
        ? _receiptFailedAt[recipientDeviceId]
        : null;
    final freshReceiptRecovery =
        receiptFailure != null && _now().isAfter(receiptFailure.failedAt);
    // Defense in depth: the crypto layer already can't derive a shared
    // secret for a pending or archived contact (publicKeyBase64 is empty
    // / superseded), so any encrypt would fail with a base64 decode
    // error. Surface a useful message before the crypto throw, and keep
    // retry loops quiet by failing fast.
    if (contact.pendingVerification) {
      throw StateError(
        'Refusing to send to ${contact.alias}: identity is awaiting verification.',
      );
    }
    if (contact.isArchived) {
      throw StateError(
        'Refusing to send to ${contact.alias}: this contact has been replaced.',
      );
    }
    if (!conestActive) {
      throw StateError('Conest is off on this device (Matrix-only mode).');
    }
    // A retry or copy decided before its receipt came: nothing to send.
    if (_receiptCameFor(contact.deviceId, envelope)) {
      throw const TransportSendCancelled('Its receipt already came.');
    }
    // A receipt can arrive during sealing, a limiter wait or the first
    // stream attempt. An adapter may retry without returning to the route
    // selector. Recheck at the actual handoff, including those retries.
    final checkHandoff = beforeHandoff;
    beforeHandoff = () {
      requireOwner();
      if (_receiptCameFor(contact.deviceId, envelope)) {
        throw const TransportSendCancelled('Its receipt already came.');
      }
      textSend?.check();
      checkHandoff?.call();
    };
    // Cold mode: the routes this needs come up first, and stay up a while
    // for the receipt.
    // (Not awaited when cold mode is off: an await would give up a turn on
    // every send for nothing.)
    if (_cold.active) await _wakeColdRoutesFor(contact, envelope);
    requireOwner();
    // A cold contact that was found asleep is left to its storing routes
    // for a while, when it has any.
    if (_skipDirectToColdPeer(contact.deviceId) && !ignoreRouteBackoff) {
      final direct = _coldDirectKindsFor(contact.deviceId);
      allowedUnifiedKinds = {
        for (final kind in allowedUnifiedKinds ?? TransportKind.values)
          if (!direct.contains(kind)) kind,
      };
      skipLegacyKinds = {
        ...skipLegacyKinds,
        if (direct.contains(TransportKind.lan)) PeerRouteKind.lan,
        if (direct.contains(TransportKind.lan)) PeerRouteKind.directInternet,
      };
    }
    final effective = _effectiveTransports(contact);
    final connectivity = identity?.connectivity;
    final content = contentClassOfEnvelope(
      envelope.kind,
      fileSizeBytes: fileSizeBytes,
    );
    final policies = _contentPolicies(contact, content);
    // Rank the same snapshot used for actual dispatch. A route excluded
    // by this envelope's policy cannot hold back a permitted alternative.
    final paths = DeliveryRoutes.paths(
      identity?.connectivity ?? const GlobalConnectivityPreferences(),
      contact.routing,
      policies: policies,
      skip: skipLegacyKinds,
      allowRelay: allowRelayedPaths,
    );
    // A route may be waiting in discovery or behind a limiter when a
    // setting changes. Only recompute content policy for changed inputs.
    // The frozen plan remains an upper bound even if permission expands.
    bool unchanged(ContactRecord row) =>
        identical(connectivity, identity?.connectivity) &&
        identical(contact.routing, row.routing) &&
        identical(contact.peerContentRefusals, row.peerContentRefusals);

    bool permittedAdapter(TransportKind kind) {
      requireOwner();
      final live = _indexedContactByDeviceId(contact.deviceId) ?? contact;
      if (direct && !identical(live, contact)) {
        if (kind.isCarrier &&
            live.carrierAddress(kind) != contact.carrierAddress(kind)) {
          return false;
        }
        if (kind == TransportKind.iroh &&
            (live.irohEndpointId != contact.irohEndpointId ||
                live.hasPinnedIrohIdentity != contact.hasPinnedIrohIdentity)) {
          return false;
        }
      }
      if (unchanged(live)) return true;
      final now = identity?.connectivity;
      if (now == null) return false;
      if (kind == TransportKind.iroh &&
          paths.allowIrohRelay &&
          !DeliveryRoutes.paths(now, live.routing).allowIrohRelay) {
        return false;
      }
      final current = _contentPolicies(live, content)[kind];
      return current == TransportPolicy.automatic ||
          current == TransportPolicy.preferred;
    }

    bool permittedEndpoint(PeerEndpoint route) {
      if (!currentOwner()) return false;
      final live = _indexedContactByDeviceId(contact.deviceId) ?? contact;
      if (!_allowsAdvertisedRoute(route)) return false;
      // The public route key excludes the private path. Rotating that
      // path must retire an in-flight handoff to the previous address.
      if (direct &&
          route.kind != PeerRouteKind.lan &&
          !identical(live.routeHints, contact.routeHints) &&
          !live.routeHints.any(
            (hint) =>
                hint.kind == route.kind &&
                hint.host == route.host &&
                hint.port == route.port &&
                hint.protocol == route.protocol &&
                hint.path == route.path,
          )) {
        return false;
      }
      if (unchanged(live)) return true;
      final now = identity?.connectivity;
      return now != null &&
          DeliveryRoutes.paths(
            now,
            live.routing,
            policies: _contentPolicies(live, content),
          ).sends(route.kind);
    }

    final candidateRoutes = allowLegacyRoutes
        ? [
            for (final route in _candidateRoutesForContact(contact))
              if (paths.sends(route.kind)) route,
          ]
        : const <PeerEndpoint>[];
    final canTryRegistry =
        _transportRegistry != null &&
        policies.values.any(
          (policy) =>
              policy == TransportPolicy.automatic ||
              policy == TransportPolicy.preferred,
        );
    if (candidateRoutes.isEmpty && !canTryRegistry) {
      throw NoAllowedRouteException(
        'Connectivity is disabled for ${contact.alias} — no allowed routes.',
      );
    }
    final preferredRoutes = _preferredDeliveryRoutes(
      candidateRoutes,
      effective,
    );
    Object? lastError;
    var sendMayHaveStarted = false;
    _DeliveryRoute? deliveredVia;
    final attemptedRouteKeys = <String>{...excludeRouteKeys};
    // Routes that took messages no receipt confirmed (a one-way link: a
    // firewall dropping what arrives, say) go last, after every other.
    // Routes this network blocks (as far as its history tells) go last too.
    final blockedHere = _networkHistory.blockedHere(now: _now());
    final suspects = {
      ..._suspectRoutes(contact.deviceId),
      for (final route in candidateRoutes)
        if (blockedHere.contains(MessengerController._historyRouteOf(route)))
          route.routeKey,
    };
    final skippedSuspects = <PeerEndpoint>[];

    // Take a fresh adapter snapshot for every pass. A contact-specific
    // restriction or a retired holder cannot count as a backup for Iroh.
    AdapterPass admission({bool deferred = false}) {
      var live = 0;
      final registry = _transportRegistry;
      if (registry != null) {
        for (final adapter in registry.adapters) {
          final kind = adapter.kind;
          if (adapter.capabilities.requiresUserAction) continue;
          if (kind == TransportKind.iroh && !contact.hasPinnedIrohIdentity) {
            continue;
          }
          if (holderCarriers != null &&
              kind.isCarrier &&
              holderCarriers[kind]?.current != true) {
            continue;
          }
          live |= 1 << kind.index;
        }
      }
      final until = _irohPauses[contact.deviceId]?.until;
      final resting = until != null && _now().isBefore(until);
      final alternative =
          background &&
          resting &&
          candidateRoutes.any(
            (route) =>
                !attemptedRouteKeys.contains(route.routeKey) &&
                (ignoreRouteBackoff ||
                    _routeHealthTracker.isEligibleNow(route)),
          );
      return DeliveryRoutes.adapters(
        policies: policies,
        allowed: allowedUnifiedKinds,
        live: live,
        background: background,
        probe: envelope.kind == 'route_probe',
        paused: resting,
        extra: extraCopy,
        hasAlternative: alternative,
        initialText: initialText,
        deferred: deferred,
        adaptersFirst: irohFirst,
        cold: _cold.active,
        automaticPower: _energyPolicy.setting == EnergyBudgetSetting.automatic,
        unmetered: _networkCostClass == NetworkCostClass.unmetered,
        sleepingPeer: initialText && _peerIsCold(contact.deviceId),
      );
    }

    bool canReorder() => initialText && currentOwner() && admission().rescue;

    _IrohPause? failedDial;
    Future<void> tryLegacy(
      Iterable<PeerEndpoint> routes, {
      bool suspectsToo = false,
    }) async {
      if (deliveredVia != null) return;
      final untried = routes
          .where((route) {
            if (!suspectsToo && suspects.contains(route.routeKey)) {
              skippedSuspects.add(route);
              return false;
            }
            return attemptedRouteKeys.add(route.routeKey);
          })
          .toList(growable: false);
      if (untried.isEmpty) return;
      sendMayHaveStarted = true;
      try {
        final pause = failedDial;
        final endpoint = await _deliverAcrossRoutes(
          routes: untried,
          routeAllowed: permittedEndpoint,
          beforeHandoff: beforeHandoff,
          recipientDeviceId: recipientDeviceId,
          envelope: envelope,
          onPinnedStore: pause == null
              ? null
              : (relay, pin) {
                  if (identical(pause, _irohPauses[contact.deviceId]) &&
                      canReorder()) {
                    pause.store = (
                      route: relay.routeKey,
                      pin: pin,
                      endpoint: contact.irohEndpointId,
                      signingKey: contact.signingPublicKeyBase64,
                      publicKey: contact.publicKeyBase64,
                    );
                  }
                },
        );
        deliveredVia = _DeliveryRoute.legacy(endpoint);
      } on TransportSendCancelled {
        // It arrived another way: no other route takes over.
        rethrow;
      } catch (error) {
        lastError = error;
      }
    }

    Future<void> tryUnifiedTransports({bool suspectsToo = false}) async {
      if (deliveredVia != null || !canTryRegistry) return;
      final plan = admission(deferred: suspectsToo);
      try {
        final registryPolicies = <TransportKind, TransportPolicy>{
          for (final entry in policies.entries)
            entry.key: plan.permits(entry.key)
                ? entry.value
                : TransportPolicy.disabled,
        };
        Future<_DeliveryRoute> send(void Function()? check) =>
            _deliverViaTransportRegistry(
              contact: contact,
              envelope: envelope,
              policies: registryPolicies,
              holderCarriers: holderCarriers,
              beforeHandoff: check == null
                  ? beforeHandoff
                  : () {
                      beforeHandoff?.call();
                      check();
                    },
              allowRelay: paths.allowIrohRelay,
              routeAllowed: permittedAdapter,
              onlyRouteIds: suspectsToo ? suspects : null,
              skipRouteIds: suspectsToo
                  ? excludeRouteKeys
                  : {...suspects, ...excludeRouteKeys},
            );
        // Only the first foreground text attempt, and only when this
        // handoff is unambiguously Iroh (never a carrier or radio).
        final lan = plan.overlap
            ? candidateRoutes
                  .where(
                    (route) =>
                        route.kind == PeerRouteKind.lan &&
                        isValidLanDirectHost(route.host) &&
                        !attemptedRouteKeys.contains(route.routeKey) &&
                        !suspects.contains(route.routeKey) &&
                        _routeHealthTracker.isEligibleNow(route),
                  )
                  .firstOrNull
            : null;
        deliveredVia = lan == null
            ? await send(null)
            : await _tryLanDuringIroh(
                contact,
                envelope,
                lan,
                attemptedRouteKeys,
                send,
                textSend,
              );
      } on TransportSendCancelled {
        // It arrived another way: no other route takes over.
        rethrow;
      } catch (error) {
        final pause = _irohPauses[contact.deviceId];
        if (pause != null && !identical(pause, previousPause) && canReorder()) {
          failedDial = pause;
        }
        if (error is! LimiterRefused || error.sendAttempted) {
          sendMayHaveStarted = true;
        }
        // "No eligible route" says nothing new when another route already
        // failed for a reason (a relay's rate limit, say): keep that one.
        if (lastError == null || !'$error'.contains('No eligible transport')) {
          lastError = error;
        }
      }
    }

    final preferredLan = <PeerEndpoint>[];
    final preferredDirectInternet = <PeerEndpoint>[];
    final preferredConestRelays = <PeerEndpoint>[];
    for (final route in preferredRoutes) {
      switch (route.kind) {
        case PeerRouteKind.lan:
          preferredLan.add(route);
        case PeerRouteKind.directInternet:
          preferredDirectInternet.add(route);
        case PeerRouteKind.relay:
          preferredConestRelays.add(route);
      }
    }
    var pass = DeliveryRoutes.schedule(
      registry: canTryRegistry,
      adaptersFirst: irohFirst,
      legacy: candidateRoutes.isNotEmpty,
      lan: preferredLan.isNotEmpty,
      direct: preferredDirectInternet.isNotEmpty,
      relay: preferredConestRelays.isNotEmpty,
      advertisedRelay: candidateRoutes.any(
        (r) => r.kind == PeerRouteKind.relay,
      ),
      force: ignoreRouteBackoff,
      deferred: suspects.isNotEmpty,
    );
    while (!pass.isEmpty && deliveredVia == null) {
      requireOwner();
      final step = pass.first;
      pass = pass.rest;
      switch (step) {
        case DeliveryStep.lan:
          // An unconfirmed private address must not delay a live dial.
          await tryLegacy(
            preferredLan.where(
              (route) =>
                  !(allowedUnifiedKinds?.contains(TransportKind.iroh) ??
                      true) ||
                  !_canUseIrohForContact(contact) ||
                  _routeHealthTracker.healthFor(route)?.available == true,
            ),
          );
        case DeliveryStep.rescue:
          final store = previousPause?.store;
          if (deliveredVia == null &&
              store != null &&
              identical(previousPause, _irohPauses[contact.deviceId]) &&
              previousPause!.until.isAfter(_now()) &&
              store.endpoint == contact.irohEndpointId &&
              store.signingKey == contact.signingPublicKeyBase64 &&
              store.publicKey == contact.publicKeyBase64 &&
              canReorder() &&
              _transportRegistry!
                      .statsFor(contact.deviceId, TransportKind.iroh)
                      ?.coolingAt(_now()) ==
                  true) {
            final relay = preferredConestRelays
                .where((route) => route.routeKey == store.route)
                .firstOrNull;
            if (relay != null &&
                !suspects.contains(relay.routeKey) &&
                _routeHealthTracker.hasFreshHealthyCache(relay) &&
                _routeHealthTracker.hasRecentRouteSuccess(relay) &&
                _routeHealthTracker.isEligibleNow(relay) &&
                _pinnedIdentityKeyForRoute(relay) == store.pin) {
              final check = beforeHandoff!;
              final settings = identity?.connectivity;
              var storing = true;
              beforeHandoff = () {
                check();
                final live = _pendingTextPeer(contact, envelope)?.peer;
                if (live == null ||
                    !identical(settings, identity?.connectivity) ||
                    !identical(contact.routing, live.routing) ||
                    live.irohEndpointId != contact.irohEndpointId ||
                    live.peerContentRefusals != contact.peerContentRefusals ||
                    !canReorder() ||
                    storing &&
                        (!identical(
                              previousPause,
                              _irohPauses[contact.deviceId],
                            ) ||
                            !previousPause.until.isAfter(_now()) ||
                            !_routeHealthTracker.isEligibleNow(relay) ||
                            _pinnedIdentityKeyForRoute(relay) != store.pin ||
                            !live.prioritizedRouteHints.any(
                              (route) => route.routeKey == store.route,
                            ))) {
                  throw const TransportSendCancelled('Text route changed.');
                }
              };
              beforeHandoff();
              await tryLegacy([relay]);
              // A failed store falls through to the ordinary dial. tryLegacy
              // has already marked the store as attempted for this pass.
              storing = false;
              if (deliveredVia == null) beforeHandoff();
            }
          }

        case DeliveryStep.adapters:
          await tryUnifiedTransports();
        case DeliveryStep.direct:
          await tryLegacy(preferredDirectInternet);
        case DeliveryStep.relay:
          await tryLegacy(preferredConestRelays);
        case DeliveryStep.aliases:
          await tryLegacy(_knownHealthyRelayAliasesFor(candidateRoutes));
        case DeliveryStep.probes:
          // A failed store may still identify a configured alias. Never
          // bypass backoff for paths excluded by the original caller.
          final candidates = [
            for (final route in candidateRoutes)
              if (!excludeRouteKeys.contains(route.routeKey) &&
                  (route.kind == PeerRouteKind.relay &&
                          attemptedRouteKeys.contains(route.routeKey) ||
                      _routeHealthTracker.isEligibleNow(route)))
                route,
          ];
          if (candidates.isEmpty) continue;
          final ranked = await _rankRouteHealthForDelivery(
            candidates,
            failedStores: attemptedRouteKeys,
          );
          requireOwner();
          await tryLegacy(ranked.map((check) => check.route));
        case DeliveryStep.forced:
          await tryLegacy(candidateRoutes);
        case DeliveryStep.deferredLegacy:
          await tryLegacy(skippedSuspects, suspectsToo: true);
        case DeliveryStep.deferredAdapters:
          await tryUnifiedTransports(suspectsToo: true);
      }
    }
    final result = deliveredVia;
    if (result == null) {
      // No route of ours reaches them: a contact who carries for us might.
      if (allowForwarding && !_receiptCameFor(contact.deviceId, envelope)) {
        if (_forwardersFor(contact).isNotEmpty) sendMayHaveStarted = true;
        final forwarded = await _deliverViaForwarders(
          contact,
          envelope,
          background: background,
          textSend: textSend,
          // A receipt still depends on the original group membership
          // when a carrier retries it on another route.
          beforeHandoff: beforeHandoff,
        );
        if (forwarded != null) return forwarded;
      }
      // Nothing could even be tried while routes exist: they wait after
      // earlier failures. Say which, and why they failed, rather than only
      // that no route was eligible (a relay's rate limit, say).
      final waiting = [
        for (final route in candidateRoutes)
          if (!attemptedRouteKeys.contains(route.routeKey) &&
              _routeHealthTracker.isBackedOff(route))
            if (_routeHealthTracker.healthFor(route)?.error case final error?)
              '${route.host}: ${_boundedLogValue(error, 160)}',
      ];
      if (waiting.isNotEmpty &&
          (lastError == null ||
              '$lastError'.contains('No eligible transport'))) {
        lastError = StateError(
          'Routes wait after earlier failures (${waiting.take(3).join('; ')}).',
        );
      }
      final failure = lastError;
      if (failure is LimiterRefused &&
          !failure.sendAttempted &&
          sendMayHaveStarted) {
        lastError = LimiterRefused(
          failure.reason,
          retryIn: failure.retryIn,
          sendAttempted: true,
        );
      }
      if (!background &&
          !(quietWithoutOtherRoute &&
              '$lastError'.contains('No eligible transport'))) {
        recordError(
          'send',
          '${_boundedLogValue(envelope.kind)} to ${contact.alias} '
              '(${_shortId(contact.deviceId)}) found no route: '
              '${lastError ?? 'none'}',
          subject: contact.deviceId,
        );
      }
      throw lastError ?? StateError('No reachable route for recipient.');
    }
    // Return the accepted route for pending-delete handling, but never
    // attribute it to a replacement or start probes in a new profile.
    if (!currentOwner() || (textSend != null && !textSend.current)) {
      return result;
    }
    if (primaryMessage) {
      _noteHandedOff(contact.deviceId, envelope.messageId, result);
    }
    // A cold contact took it by a storing route: it was not awake for the
    // direct ones.
    if (_peerIsCold(contact.deviceId) &&
        result.path == TransportPathKind.storeForward) {
      _noteColdPeerAsleep(contact.deviceId);
    }
    final deliveredEndpoint = result.endpoint;
    if (deliveredEndpoint?.kind == PeerRouteKind.lan) {
      _cable?.touch(contact.deviceId, deliveredEndpoint!.host);
      await _rememberLanRoutesForContact(
        deviceId: contact.deviceId,
        routes: [deliveredEndpoint!],
      );
    }
    // Iroh works, so LAN is only tried once proven: prove it in the
    // background when the contact has LAN hints nothing has checked.
    if (result.transportKind == TransportKind.iroh &&
        contact.lanRouteHints.any(
          (route) => _routeHealthTracker.healthFor(route) == null,
        )) {
      unawaited(_probeLanRoutesFor(contact));
    }
    if (freshReceiptRecovery) {
      _recoverReceiptsAfterDirectSend(contact, result, receiptFailure);
    }
    returns?.accepted(envelope.messageId);
    return result;
  }

  Future<_DeliveryRoute> _deliverViaTransportRegistry({
    Map<TransportKind, HolderTurn>? holderCarriers,
    required ContactRecord contact,
    required RelayEnvelope envelope,
    required Map<TransportKind, TransportPolicy> policies,
    required bool Function(TransportKind) routeAllowed,
    bool allowRelay = true,
    Set<String>? onlyRouteIds,
    Set<String> skipRouteIds = const {},
    void Function()? beforeHandoff,
  }) async {
    final registry = _transportRegistry;
    final global = _snapshot.identity?.connectivity;
    if (registry == null || global == null) {
      throw StateError('No unified transport adapter is running.');
    }
    final result = await registry.deliverEnvelope(
      holderCarriers: holderCarriers,
      routeAllowed: routeAllowed,
      stillWanted: () => !_receiptCameFor(contact.deviceId, envelope),
      peer: _transportPeerForContact(contact, allowRelay: allowRelay),
      // File chunks stay on transports built for volume: the content
      // table turned the others off (_contentPolicies).
      policies: policies,
      envelope: TransportEnvelope(
        id: envelope.messageId,
        recipientDeviceId: envelope.recipientDeviceId,
        // For a session-encrypted envelope not sealed yet: the placeholder,
        // as big as the sealed one can be (admission counts on it); the
        // adapter asks for the sealed bytes when its turn has come.
        bytes: Uint8List.fromList(utf8.encode(jsonEncode(envelope.toJson()))),
        beforeHandoff: beforeHandoff,
        sealIsStale: () => envelope.lazy?.isStale ?? false,
        seal: envelope.lazy == null
            ? null
            : () async => Uint8List.fromList(
                utf8.encode(jsonEncode((await envelope.sealed()).toJson())),
              ),
        createdAt: envelope.createdAt,
      ),
      onlyRouteIds: onlyRouteIds,
      skipRouteIds: skipRouteIds,
    );
    return _DeliveryRoute.transport(result.receipt);
  }
}

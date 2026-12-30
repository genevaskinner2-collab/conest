part of '../messenger_controller.dart';

/// Bounded volatile metadata from first local receipt of an encrypted
/// bundle. Deferring it for confirmation or decryption cannot renew it.
final class _ReachReceipt {
  _ReachReceipt(ContactRecord sender, this.consent, this.received)
    : trustedAt = sender.trustedAt,
      revivedAt = sender.revivedAt,
      request = sender.pairingRequestId;

  final Object consent;
  final DateTime received;
  final DateTime trustedAt;
  final DateTime? revivedAt;
  final String? request;
}

typedef _ParkedSyncEntry = ({RelayEnvelope envelope, _ReachReceipt reach});

/// The device list owns each link lifetime. An old report cannot keep a
/// retired certificate alive or transfer its evidence to a new pairing.
final class _OwnReachReport {
  _OwnReachReport(_HistoryLink epoch, this.receipt, this.heard)
    : link = WeakReference(epoch);

  final WeakReference<_HistoryLink> link;
  final _ReachReceipt receipt;
  final Map<String, int> heard;
}

extension _SiblingReach on MessengerController {
  /// Classify reports at admission and again whenever used for routing.
  /// The confirmation check reads the clock and may invalidate the link.
  ReachEvidence _reachEvidence(
    ContactRecord peer,
    AccountDeviceList list,
    _OwnReachReport report,
    DateTime now,
    String? target,
  ) {
    final snapshot = _snapshot;
    final id = peer.deviceId;
    final receipt = report.receipt;
    final link = report.link.target;
    final cert = list.deviceFor(id);
    final confirmed =
        peer.ownDevice &&
        peer.canSendOutbound &&
        peer.accountId == identity?.accountId &&
        peer.accountId == cert?.accountId &&
        peer.publicKeyBase64 == cert?.encryptionKeyBase64 &&
        peer.signingPublicKeyBase64 == cert?.signingKeyBase64 &&
        !isOwnDeviceUnconfirmed(peer);
    return MeshOwner.reach(
      contactsAllowed:
          _syncContactsAllowed && identical(_reachConsent, receipt.consent),
      currentLink:
          !list.revoked.containsKey(id) &&
          link != null &&
          link.matches(cert) &&
          _historyPeerCurrent(id, link),
      confirmed: confirmed && identical(snapshot, _snapshot),
      samePairing:
          peer.trustedAt == receipt.trustedAt &&
          peer.revivedAt == receipt.revivedAt &&
          peer.pairingRequestId == receipt.request,
      elapsed: now.difference(receipt.received),
      heardSeconds: target == null ? null : report.heard[target],
    );
  }

  /// Parse the signed list once per plan, even when every linked sibling
  /// needs a message passed on. A clock callback may retire the entire plan.
  Map<String, ReachEvidence> _reachByPeer(
    String? target,
    DateTime now, [
    Iterable<ContactRecord>? peers,
  ]) {
    if (_ownReach.isEmpty || !_syncContactsAllowed) return const {};
    final snapshot = _snapshot;
    final list = accountDevices;
    if (list == null) return const {};
    final result = <String, ReachEvidence>{};
    for (final peer in peers ?? ownDevices) {
      final id = peer.deviceId;
      final report = _ownReach[id];
      if (report == null) continue;
      final evidence = _reachEvidence(peer, list, report, now, target);
      if (!identical(snapshot, _snapshot) ||
          !identical(report, _ownReach[id])) {
        return const {};
      }
      if (evidence.reported) {
        result[id] = evidence;
      } else if (!report.receipt.received.isAfter(now)) {
        // Keep the high-water mark through a backwards clock correction.
        _ownReach.remove(id);
      }
    }
    return result;
  }

  Map<String, int>? _currentReachReport(String id) {
    final now = _now().toUtc();
    final peer = _contactByDeviceId(id);
    if (peer == null || !_reachByPeer(null, now, [peer]).containsKey(id)) {
      return null;
    }
    return _ownReach[id]?.heard;
  }

  void _takeReach(
    ContactRecord sender,
    Object? heard,
    _HistoryLink? epoch,
    _ReachReceipt receipt,
  ) {
    if (epoch == null ||
        !_syncContactsAllowed ||
        !identical(receipt.consent, _reachConsent) ||
        heard is! Map ||
        heard.length > MessengerController._maxReachContacts) {
      return;
    }
    final id = sender.deviceId;
    final now = _now().toUtc();
    final held = _ownReach[id];
    if (held != null && held.receipt.received.isAfter(receipt.received)) return;
    if (held == null && _ownReach.length >= maxAccountDevices) return;
    final list = accountDevices;
    final peer = _contactByDeviceId(id);
    if (list == null || peer == null) return;
    final report = _OwnReachReport(epoch, receipt, {
      for (final entry in heard.entries)
        if (entry.key is String &&
            (entry.key as String).length <= 160 &&
            entry.value is int &&
            (entry.value as int) >= 0 &&
            (entry.value as int) <= 24 * 3600)
          entry.key as String: entry.value as int,
    });
    if (!_reachEvidence(peer, list, report, now, null).reported ||
        !identical(held, _ownReach[id])) {
      return;
    }
    _ownReach[id] = report;
    _resumeGroupPassOn(id);
  }

  /// Keep the normal delay until a current report says the sibling is
  /// missing this path. Then the best placed device passes it on first.
  Map<String, Duration> _passOnDelaysTo(
    Iterable<ContactRecord> devices,
    String contactId,
    DateTime now,
  ) {
    final reports = _reachByPeer(contactId, now, devices);
    if (!reports.values.any((row) => row.heardAgo == null)) return const {};
    final me = _requireIdentity();
    final scores = <String, RouteScore>{
      me.deviceId: const RouteScore(heardAgo: Duration.zero),
      for (final MapEntry(key: id, value: row) in reports.entries)
        if (id != me.deviceId && row.heardAgo != null)
          id: RouteScore(heardAgo: row.heardAgo),
    };
    final delay = passOnDelay(me.deviceId, rankGateways(contactId, scores));
    return {
      for (final MapEntry(key: id, value: row) in reports.entries)
        if (row.heardAgo == null) id: delay,
    };
  }
}

/// A temporary reply hint. A known sibling remains tied to the exact
/// link and choice under which the endpoint was observed.
typedef _ForwardReturnPath = (
  String,
  DateTime, {
  int order,
  String recipient,
  WeakReference<_HistoryLink>? link,
  WeakReference<PrivateHolderSettings>? choice,
});

typedef _HolderOffer = ({
  ContactRecord peer,
  Set<TransportKind> routes,
  bool Function()? membership,
  Map<TransportKind, HolderObservation>? observations,
});

extension _PrivateHolderRouting on MessengerController {
  static int _carrierBit(TransportKind kind) => switch (kind) {
    TransportKind.xmpp => HolderPlan.xmpp,
    TransportKind.matrix => HolderPlan.matrix,
    TransportKind.deltaChat => HolderPlan.email,
    _ => 0,
  };

  /// A report describes the sibling's path to the destination. Our
  /// first hop also needs an automatic adapter or an eligible legacy
  /// endpoint. Discovery, dialing and any charge stay with delivery.
  bool _otherHolderPath(_HolderOffer row, DateTime now) {
    final peer = row.peer;
    final registry = _transportRegistry;
    if (registry != null) {
      for (final kind in row.routes) {
        if (kind.isCarrier ||
            (kind == TransportKind.iroh && !peer.hasPinnedIrohIdentity)) {
          continue;
        }
        final adapter = registry.adapterFor(kind);
        if (adapter != null &&
            !adapter.capabilities.requiresUserAction &&
            !(registry.statsFor(peer.deviceId, kind)?.coolingAt(now) ??
                false)) {
          return true;
        }
      }
    }
    final lan = row.routes.contains(TransportKind.lan);
    final online = row.routes.contains(TransportKind.conestRelay);
    if (!lan && !online) return false;
    return _candidateRoutesForContact(peer).any(
      (route) =>
          (route.kind == PeerRouteKind.lan ? lan : online) &&
          _routeHealthTracker.isEligibleNow(route),
    );
  }

  /// Plan the entire bounded sibling list in one call. Only one candidate
  /// moves ahead of ordinary consenting contacts. Missing or retired routes
  /// do not count as one of the three allowed external attempts.
  Iterable<_HolderOffer> _preferredHolders(
    ContactRecord target,
    Set<TransportKind> Function(ContactRecord) routesFor,
  ) sync* {
    final available = _forwardersFor(target);
    final siblings = <_HolderOffer>[];
    final observations = <TransportKind, HolderObservation>{};
    final scores = <String, RouteScore>{};
    final now = _now();
    final reports = _reachByPeer(target.deviceId, now, available);
    for (final peer in available) {
      if (!peer.ownDevice) continue;
      final member = _forwardPermission(peer);
      if (member == null) continue;
      // The signed list has at most 16 members, including this device.
      if (siblings.length == HolderPlan.capacity) {
        siblings.clear();
        break;
      }
      siblings.add((
        peer: peer,
        routes: routesFor(peer),
        membership: member,
        observations: observations,
      ));
      final id = peer.deviceId;
      final age = reports[id]?.heardAgo;
      if (age != null) {
        scores[id] = RouteScore(
          heardAgo: age,
          rttMs: _transportRegistry?.statsFor(id, TransportKind.iroh)?.rttMs,
        );
      }
    }

    final offers = <ContactRecord, _HolderOffer>{};
    _HolderOffer? preferred;
    if (siblings.isNotEmpty) {
      // Preserve the established RTT and target-specific tie break. The
      // planner handles freshness, failed paths and explicit relay choices.
      final ranked = scores.length > 1
          ? rankGateways(target.deviceId, scores)
          : scores.keys.toList();
      final ranks = {for (var i = 0; i < ranked.length; i++) ranked[i]: i};
      var busy = 0;
      for (final kind in PrivateHolderSettings.supported) {
        if (!siblings.any((row) => row.peer.carrierAddress(kind) != null)) {
          continue;
        }
        // Observe each local session once. A send requires a separate
        // live turn below, scoped to the exact target and sibling.
        final observed = _privateCarrierTurn(kind, () => true);
        if (observed == null) continue;
        observations[kind] = HolderObservation(observed);
        observed.cancel();
        if (_limiters.peek(_snapshot, kind)?.nearLimit ?? true) {
          busy |= _carrierBit(kind);
        }
      }
      final candidates = <HolderCandidate>[];
      for (final row in siblings) {
        final peer = row.peer;
        var reachable = 0;
        var policy = 0;
        var enabled = 0;
        var relay = 0;
        var resting = busy;
        var alternate = false;
        for (final kind in observations.keys) {
          final bit = _carrierBit(kind);
          if (peer.carrierAddress(kind) != null) reachable |= bit;
          if (row.routes.contains(kind)) policy |= bit;
          final mode = _privateRouteMode(peer, kind);
          if (mode == PrivateHolderMode.off) continue;
          enabled |= bit;
          if (mode == PrivateHolderMode.relay) relay |= bit;
          if (_transportRegistry
                  ?.statsFor(peer.deviceId, kind)
                  ?.coolingAt(now) ??
              false) {
            if (mode == PrivateHolderMode.relay &&
                row.routes.contains(kind) &&
                _preferPrivatePath(peer, kind, now)) {
              alternate = true;
            } else {
              resting |= bit;
            }
          }
        }
        final age = scores[peer.deviceId]?.heardAgo;
        candidates.add(
          HolderCandidate(
            reachable: reachable,
            policy: policy,
            enabled: enabled,
            relay: relay,
            busy: resting,
            otherRoute: age != null && _otherHolderPath(row, now),
            failing:
                !alternate &&
                (_transportRegistry?.failingToReach(peer.deviceId) ?? false),
            gatewayRank: ranks[peer.deviceId] ?? 0,
            heardAgo: age,
          ),
        );
      }
      final plan = HolderPlan.select(candidates);
      for (var index = 0; index < siblings.length; index++) {
        final row = siblings[index];
        final mask = plan.carriers(index);
        row.routes.removeWhere(
          (kind) => kind.isCarrier && mask & _carrierBit(kind) == 0,
        );
        if (row.routes.isEmpty) continue;
        offers[row.peer] = row;
        if (plan.first == index) preferred = row;
      }
    }
    if (preferred != null) yield preferred;
    for (final peer in available) {
      if (peer.ownDevice) {
        final row = offers[peer];
        if (row != null && peer.deviceId != preferred?.peer.deviceId) {
          yield row;
        }
      } else {
        yield (
          peer: peer,
          routes: routesFor(peer),
          membership: null,
          observations: null,
        );
      }
    }
  }

  /// A detached route must not inherit the authorization of a later
  /// pairing or use a new set of addresses after encryption.
  bool _sameForwardContact(ContactRecord original, {bool holder = false}) {
    final live = _contactByDeviceId(original.deviceId);
    return live != null &&
        live.canSendOutbound &&
        !live.isArchived &&
        original.sameRecipientAs(live) &&
        original.pairingRequestId == live.pairingRequestId &&
        original.irohEndpointId == live.irohEndpointId &&
        identical(original.routing, live.routing) &&
        original.peerContentRefusals == live.peerContentRefusals &&
        (!holder ||
            (live.featureCapabilities.contains(
                  ApplicationCapability.forwardForContactsV1,
                ) &&
                (live.ownDevice || _forwardDestinationAllowed(live.deviceId))));
  }

  String _returnRecipient(ContactRecord contact) => _historyStamp([
    'forward-return-v1',
    contact.deviceId,
    contact.accountId,
    contact.accountKeyBase64,
    contact.accountAnchorDeviceId,
    contact.trustedAt.microsecondsSinceEpoch,
    contact.pairingRequestId,
    contact.revivedAt?.microsecondsSinceEpoch,
    contact.publicKeyBase64,
    contact.signingPublicKeyBase64,
    contact.ownDevice,
  ]);

  /// A contact asks this device to pass a message on. Only contacts this
  /// device carries for, only their own envelopes, within quotas. Returns
  /// whether the request is settled (accepted or malformed); a request
  /// refused for now is not, so its retry can succeed later.
  Future<bool> _handleForwardRequest(
    RelayEnvelope envelope, {
    _PrivateTerminal? terminal,
  }) async {
    final sender = _contactByDeviceId(envelope.senderDeviceId);
    if (sender == null || sender.isArchived || !sender.canSendOutbound) {
      return true;
    }
    // Contacts the user agreed to carry for, and this account's own
    // (confirmed) devices: a mesh of one's own devices.
    final permitted = terminal == null
        ? _forwardRequestPermission(sender)
        : terminal.permitted;
    if (permitted == null) {
      appendDebugLog('Not carrying for ${sender.alias}: not allowed.');
      return false;
    }
    final Object? decoded;
    late int wireBytes;
    try {
      final plaintext = await _crypto.decryptMessage(
        contact: sender,
        envelope: envelope,
      );
      if (!permitted()) return false;
      if (plaintext.length > 96 * 1024) return true;
      decoded = jsonDecode(plaintext);
      if (decoded is Map<String, dynamic> && decoded['v'] == 2) {
        if (terminal != null ||
            !sender.ownDevice ||
            !MeshOwner.isPrivatePathNative ||
            envelope.protocolVersion == 1 ||
            envelope.senderAccountId != sender.accountId ||
            envelope.recipientDeviceId != identity?.deviceId ||
            envelope.conversationId !=
                _crypto.conversationIdFor(sender.deviceId)) {
          return true;
        }
        wireBytes = utf8.encode(plaintext).length;
        return await _receivePrivatePacket(
          sender,
          decoded,
          wireBytes,
          permitted,
        );
      }
    } on FormatException {
      return true;
    }
    if (decoded is! Map<String, dynamic> || decoded['v'] != 1) return true;
    final to = decoded['to'];
    final innerJson = decoded['envelope'];
    final rawHints = decoded['hints'];
    if (to is! String ||
        innerJson is! Map<String, dynamic> ||
        rawHints is! Map<String, dynamic>) {
      return true;
    }
    if (!_validForwardHintShape(rawHints)) return true;
    final RelayEnvelope inner;
    try {
      inner = RelayEnvelope.fromJson(innerJson);
    } catch (_) {
      return true;
    }
    final frame = _forwards.frame(
      inner,
      from: sender.deviceId,
      to: to,
      hintsEmpty: rawHints.isEmpty,
      received: innerJson,
    );
    final me = _requireIdentity();
    // A contact may only have its own messages carried, and only messages.
    if (frame == null ||
        frame.reply ||
        inner.senderAccountId != sender.accountId) {
      appendDebugLog('Refused a malformed forward from ${sender.alias}.');
      return true;
    }
    if (terminal != null &&
        (terminal.members.contains(to) ||
            envelope.messageId != 'fwd-${inner.messageId}' ||
            terminal.content != contentClassOfEnvelope(inner.kind) ||
            !terminal.permitted())) {
      return false;
    }
    if (to == me.deviceId) {
      // It was for this device after all.
      await _processEnvelopes([inner], route: MessageRoute.viaContact);
      return true;
    }
    if (!_forwardDestinationAllowed(to)) return true;
    final accepted = await _queueForward(
      PendingForward(
        fromDeviceId: sender.deviceId,
        toDeviceId: to,
        envelope: inner,
        ownerBinding: terminal == null
            ? _forwardBinding(inner)
            : _pairBinding(sender.deviceId, to, terminal.kind),
        hints: _sanitizedForwardHints(rawHints),
        receivedAt: _now(),
      ),
      size: frame.bytes,
      permit: permitted,
    );
    if (accepted) terminal?.accepted();
    return accepted;
  }

  /// Publish the new envelope and its charge atomically. Neither the drain
  /// nor unrelated saves can observe an uncommitted row. A retry already in
  /// the queue consumes no new allowance, even after profile restoration.
  Future<bool> _queueForward(
    PendingForward entry, {
    int? size,
    bool Function()? permit,
  }) async {
    final owner = _forwards;
    final session = _contactApprovalOwner;
    if (session == null) return false;
    final reply = _forwardReply(entry);
    final sender = _contactByDeviceId(
      reply ? entry.toDeviceId : entry.fromDeviceId,
    );
    if (sender == null || reply != (size == null)) return false;
    if (reply && !owner.accepts(entry, reply: true)) return false;
    final allowed = permit ?? _forwardPermission(sender, reply: reply);
    if (allowed == null) return false;
    final pair = reply ? _carriedAtForReply(entry.envelope) : null;
    bool current() =>
        !_disposed &&
        identical(session, _contactApprovalOwner) &&
        identical(owner, _forwards);
    bool eligible() =>
        current() &&
        allowed() &&
        _bindingCurrent(entry) &&
        _forwardDestinationAllowed(entry.toDeviceId) &&
        (!reply ||
            (pair != null &&
                pair == _carriedAtForReply(entry.envelope) &&
                _now().difference(pair) <=
                    MessengerController._forwardLifetime));

    // Evaluate expiry against the incoming receipt time once per queue
    // snapshot. An interrupted write leaves both the old rows and debit
    // in place. A concurrent settlement changes the list and forces a rebase.
    List<PendingForward>? checked;
    late List<PendingForward> retained;
    List<PendingForward> remaining(VaultSnapshot source) {
      final rows = source.pendingForwards;
      if (!identical(checked, rows)) {
        retained = ForwardingCore.retainedForAdmission(rows, entry.receivedAt);
        checked = rows;
      }
      return retained;
    }

    var duplicate = false;
    ForwardUsage? debit;
    bool admissible() {
      if (!eligible()) return false;
      if (_snapshot.pendingForwards.length >
          MessengerController._maxPendingForwards) {
        return false;
      }
      final pending = remaining(_snapshot);
      if (_forwardPending(entry.envelope, pending)) {
        duplicate = true;
        return false;
      }
      if (owner.full ||
          pending.length >= MessengerController._maxPendingForwards) {
        return false;
      }
      final now = _now();
      if (now.isBefore(entry.receivedAt) ||
          now.difference(entry.receivedAt) >
              MessengerController._forwardLifetime) {
        return false;
      }
      if (reply) return true;
      if (ForwardUsage.dayOf(now) != ForwardUsage.dayOf(entry.receivedAt)) {
        return false;
      }
      debit ??= ForwardUsage.reserve(
        previous: _snapshot.forwardUsage,
        sender: entry.fromDeviceId,
        at: entry.receivedAt,
        size: size!,
        senderPending: pending
            .where((row) => row.fromDeviceId == entry.fromDeviceId)
            .length,
        totalPending: pending.length,
      );
      return debit != null;
    }

    var staged = false;
    var withdrawn = false;
    VaultSnapshot apply(VaultSnapshot source) {
      // Rebase over edits made while storage was completing. A withdrawal
      // after publication suppresses dispatch but never refunds the write.
      if (staged && !eligible()) withdrawn = true;
      staged = true;
      return source.copyWith(
        pendingForwards: [...remaining(source), if (!withdrawn) entry],
        forwardUsage: debit,
      );
    }

    var rejected = false;
    try {
      await _publishVaultDecision(
        current: current,
        withinWindow: () {
          if (!admissible()) rejected = true;
          return !rejected;
        },
        apply: apply,
      );
    } on StateError {
      if (!current()) return false;
      if (rejected) return duplicate;
      rethrow;
    }
    if (!current()) return false;
    if (withdrawn) {
      // Publication spent the turn. Persist the rebased queue without
      // the cancelled row even if a failed cleanup needs a later flush.
      await _saveSnapshotSilently(notify: false, retryOnFlush: true);
      return true;
    }
    if (!_snapshot.pendingForwards.contains(entry)) return true;
    final run = _reserveForward(entry);
    if (run != null) {
      unawaited(() async {
        if (await run() && current()) {
          await _saveSnapshotSilently(notify: false, debounce: true);
        }
      }());
    }
    return true;
  }

  /// A forwarded envelope over Iroh. For this device: accepted when sealed
  /// by one of its contacts. For one of our contacts we carry for: a reply
  /// or receipt coming back from someone we carried for them, queued on.
  Future<bool> _handleForwardedIroh(TransportInboundEnvelope inbound) async {
    final bytes = inbound.bytes;
    final prefix = MessengerController._forwardedIrohPrefix;
    if (bytes.length <= prefix.length ||
        bytes.length > MessengerController._maxForwardEnvelopeBytes + 4096) {
      return false;
    }
    for (var index = 0; index < prefix.length; index++) {
      if (bytes[index] != prefix[index]) return false;
    }
    final from = inbound.senderTransportIdentity;
    if (!_forwardedIngress.take(from, _now())) return true;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      final innerJson = decoded is Map<String, dynamic>
          ? decoded['envelope']
          : null;
      if (innerJson is! Map<String, dynamic>) return true;
      final inner = RelayEnvelope.fromJson(innerJson);
      if (!MessengerController._forwardableKinds.contains(inner.kind)) {
        return true;
      }
      final me = _snapshot.identity?.deviceId;
      if (inner.recipientDeviceId != me) {
        await _carryBack(inner, fromEndpoint: from);
        return true;
      }
      final sender = _contactByDeviceId(inner.senderDeviceId);
      if (sender == null || sender.isArchived) return true;
      final remember =
          _directSenderCurrent(sender, PeerRouteKind.relay) &&
              inner.conversationId == _crypto.conversationIdFor(sender.deviceId)
          ? _prepareForwardReturn(sender, inner.senderAccountId, from)
          : null;
      final outcome = await _processEnvelopeBatch(
        [inner],
        ingressKind: PeerRouteKind.relay,
        failOnProcessingError: false,
        route: MessageRoute.viaContact,
      );
      // Duplicates may still be acknowledged, but they cannot teach a
      // new route. Failed, deferred or concurrently processed copies must
      // leave any previous reply path untouched.
      if (outcome.processed == 1 &&
          outcome.failed == 0 &&
          outcome.parked == 0 &&
          !outcome.contended &&
          _seenEnvelopeIdSet.contains(inner.messageId) &&
          _directSenderCurrent(sender, PeerRouteKind.relay)) {
        remember?.call();
      }
    } catch (error) {
      appendDebugLog(
        'Dropped a forwarded envelope: '
        '${_boundedLogValue(error.toString(), 160)}',
      );
    }
    return true;
  }

  /// The inner recipient is authenticated separately from the Iroh hop.
  /// If the hop was a sibling, losing its certificate or withdrawing its
  /// choice must not turn it into an unrestricted external endpoint.
  bool Function()? _prepareForwardReturn(
    ContactRecord sender,
    String accountId,
    String endpoint,
  ) {
    final owner = _forwards;
    final session = _contactApprovalOwner;
    if (session == null ||
        !sender.canSendOutbound ||
        sender.accountId != accountId ||
        !MessengerController._irohEndpointPattern.hasMatch(endpoint)) {
      return null;
    }
    final sibling = ownDevices
        .where((peer) => peer.irohEndpointId == endpoint)
        .firstOrNull;
    final choice = sibling?.routing.privateHolder;
    final permit = sibling == null ? null : _forwardPermission(sibling);
    final epoch = sibling == null ? null : _historyPeerEpochs[sibling.deviceId];
    if (sibling != null &&
        (permit == null || choice?.permitsUnscoped != true || epoch == null)) {
      return null;
    }
    final recipient = _returnRecipient(sender);
    final expires = _now().add(MessengerController._forwardLifetime);
    final order = ++owner.nextReturn;
    var completed = false;
    return () {
      if (completed) return false;
      completed = true;
      if (_disposed ||
          (_forwardReturnPaths[sender.deviceId]?.order ?? 0) > order ||
          !identical(session, _contactApprovalOwner) ||
          !identical(owner, _forwards) ||
          !_sameForwardContact(sender) ||
          (permit != null && !permit())) {
        return false;
      }
      final path = (
        endpoint,
        expires,
        order: order,
        recipient: recipient,
        link: epoch == null ? null : WeakReference(epoch),
        choice: choice == null ? null : WeakReference(choice),
      );
      if (!_returnLinkCurrent(path)) return false;
      _forwardReturnPaths[sender.deviceId] = path;
      return true;
    };
  }

  bool _returnLinkCurrent(_ForwardReturnPath path) {
    final remaining = path.$2.difference(_now());
    if (remaining <= Duration.zero ||
        remaining > MessengerController._forwardLifetime) {
      return false;
    }
    ContactRecord? sibling;
    for (final peer in ownDevices) {
      if (peer.irohEndpointId != path.$1) continue;
      if (sibling != null) return false;
      sibling = peer;
    }
    if (sibling == null) return path.link == null;
    return path.link != null &&
        _historyPeerCurrent(sibling.deviceId, path.link!.target) &&
        identical(path.choice?.target, sibling.routing.privateHolder);
  }

  /// A v1 request carries an already sealed direct envelope. The outer
  /// transport also has to allow the content of that envelope. Each holder
  /// uses its existing local registration and account limiter.
  Future<_DeliveryRoute?> _deliverViaForwarders(
    ContactRecord recipient,
    RelayEnvelope envelope, {
    bool background = false,
    _TextSend? textSend,
    void Function()? beforeHandoff,
  }) async {
    final owner = _forwards;
    final global = identity?.connectivity;
    if (!MessengerController._forwardableKinds.contains(envelope.kind) ||
        global == null ||
        !global.onlineEnabled ||
        !recipient.routing.onlineEnabled ||
        envelope.recipientDeviceId != recipient.deviceId ||
        envelope.senderDeviceId != identity?.deviceId ||
        envelope.senderAccountId != identity?.accountId) {
      return null;
    }
    final content = contentClassOfEnvelope(envelope.kind);
    bool automatic(TransportPolicy? policy) =>
        policy == TransportPolicy.automatic ||
        policy == TransportPolicy.preferred;

    bool targetCurrent() =>
        identical(owner, _forwards) &&
        identical(global, identity?.connectivity) &&
        !_historyInactive &&
        conestActive &&
        _sameForwardContact(recipient) &&
        _forwardDestinationAllowed(recipient.deviceId);

    void requireTarget() {
      beforeHandoff?.call();
      if (!targetCurrent()) {
        throw const TransportSendCancelled('Forward recipient retired.');
      }
    }

    final targetPolicy = _contentPolicies(recipient, content);
    // V1 carries no per-hop refusal map. Even a holder that knows the
    // target independently must never be asked to bypass a disabled route
    // set. Check before advancing a lazy session or revealing the target.
    if (!automatic(targetPolicy[TransportKind.iroh]) &&
        !automatic(targetPolicy[TransportKind.conestRelay])) {
      return null;
    }
    requireTarget();
    // Defer this until at least one eligible holder or return path exists.
    // A failed dial may advance the session while we try another holder.
    // Both paths must nevertheless carry the same sealed bytes.
    Future<(RelayEnvelope, Map<String, dynamic>)?> prepare() async {
      const limit = MessengerController._maxForwardEnvelopeBytes;
      if (envelope.lazy != null && _forwards.wireSize(envelope) > limit) {
        return null;
      }
      final sealed = await envelope.sealed();
      requireTarget();
      if (sealed.lazy != null ||
          sealed.protocolVersion != envelope.protocolVersion ||
          sealed.kind != envelope.kind ||
          sealed.messageId != envelope.messageId ||
          sealed.conversationId != envelope.conversationId ||
          sealed.acknowledgedMessageId != envelope.acknowledgedMessageId ||
          sealed.createdAt != envelope.createdAt ||
          sealed.senderAccountId != envelope.senderAccountId ||
          sealed.senderDeviceId != envelope.senderDeviceId ||
          sealed.recipientDeviceId != recipient.deviceId) {
        return null;
      }
      final inner = sealed.toJson();
      return _forwards.wireSize(sealed, inner) <= limit
          ? (sealed, inner)
          : null;
    }

    late final prepared = prepare();
    final me = _requireIdentity();
    final hints = _forwardHintsFor(recipient);
    if (!automatic(targetPolicy[TransportKind.iroh])) {
      hints.remove('iroh');
      hints.remove('direct');
    }
    if (!automatic(targetPolicy[TransportKind.conestRelay])) {
      hints.remove('routes');
    }

    Set<TransportKind> routesFor(ContactRecord peer) => {
      for (final entry in _contentPolicies(peer, content).entries)
        if (automatic(entry.value) &&
            automatic(targetPolicy[entry.key]) &&
            (!peer.ownDevice ||
                peer.routing.privateHolder.permitsUnscoped ||
                entry.key.isCarrier))
          entry.key,
    };

    var tried = 0;
    for (final row in _preferredHolders(recipient, routesFor)) {
      if (tried == 3) break;
      requireTarget();
      final forwarder = row.peer;
      final member = row.membership;
      final allowed = row.routes;
      if (allowed.isEmpty || (forwarder.ownDevice && member == null)) continue;
      bool holderCurrent() =>
          _sameForwardContact(forwarder, holder: true) &&
          (member?.call() ?? true);
      void requireHolder() {
        requireTarget();
        if (!holderCurrent()) {
          throw const TransportSendCancelled('Forward holder retired.');
        }
      }

      // Private sibling requests can only use an account that is already
      // registered for this device. Existing LAN/Iroh/relay fallback is
      // independent of account availability. Never spend the account's
      // turn here, since the adapter paces each frame itself.
      final holderCarriers = member == null
          ? null
          : <TransportKind, HolderTurn>{};
      RelayEnvelope? terminalRequest;
      Future<_DeliveryRoute?> tryPrivate({required bool coolingOnly}) async {
        final request = terminalRequest;
        if (request == null ||
            holderCarriers == null ||
            !holderCurrent() ||
            !MeshOwner.isPrivatePathNative) {
          return null;
        }
        for (final kind in holderCarriers.keys) {
          if (tried >= 3) break;
          if (coolingOnly && !_preferPrivatePath(forwarder, kind, _now())) {
            continue;
          }
          try {
            final path = await _tryPrivatePath(
              request,
              forwarder,
              kind,
              content,
              requireHolder,
              () => tried++,
            );
            if (path != null) return path;
          } catch (_) {
            requireTarget();
          }
        }
        return null;
      }

      try {
        requireHolder();
        if (holderCarriers != null) {
          for (final kind in allowed) {
            final plan = row.observations?[kind];
            if (!kind.isCarrier ||
                plan == null ||
                forwarder.carrierAddress(kind) == null ||
                _privateRouteMode(forwarder, kind) == PrivateHolderMode.off) {
              continue;
            }
            final address = forwarder.carrierAddress(kind);
            final pin = _privateCarrierTurn(
              kind,
              () =>
                  targetCurrent() &&
                  holderCurrent() &&
                  address ==
                      _contactByDeviceId(
                        forwarder.deviceId,
                      )?.carrierAddress(kind),
              privateRoute: (
                peer: forwarder.deviceId,
                recipient: recipient.deviceId,
                choice: forwarder.routing.privateHolder,
              ),
            );
            if (pin == null) continue;
            if (!plan.matches(pin)) {
              pin.cancel();
              continue;
            }
            holderCarriers[kind] = pin;
          }
          allowed.removeWhere(
            (kind) => kind.isCarrier && !holderCarriers.containsKey(kind),
          );
          if (allowed.isEmpty) continue;
        }
        final payload = await prepared;
        if (payload == null) return null;
        requireHolder();
        tried++;
        final request = await _crypto.encryptPayloadEnvelope(
          kind: 'forward_request',
          messageId: 'fwd-${envelope.messageId}',
          conversationId: _crypto.conversationIdFor(forwarder.deviceId),
          senderAccountId: me.accountId,
          senderDeviceId: me.deviceId,
          recipientDeviceId: forwarder.deviceId,
          contact: forwarder,
          plaintext: jsonEncode({
            'v': 1,
            'to': recipient.deviceId,
            'envelope': payload.$2,
            'hints': hints,
          }),
        );
        requireHolder();
        terminalRequest = request;
        if (holderCarriers != null &&
            MeshOwner.isPrivatePathNative &&
            _forwards.paths.routes.isNotEmpty) {
          final path = await tryPrivate(coolingOnly: true);
          if (path != null) return path;
          requireHolder();
        }
        final route = await _deliverToContact(
          contact: forwarder,
          recipientDeviceId: forwarder.deviceId,
          envelope: request,
          background: background,
          allowForwarding: false,
          allowedUnifiedKinds: allowed,
          holderCarriers: holderCarriers,
          skipLegacyKinds: {
            if (!allowed.contains(TransportKind.lan)) PeerRouteKind.lan,
            if (!allowed.contains(TransportKind.conestRelay)) ...[
              PeerRouteKind.relay,
              PeerRouteKind.directInternet,
            ],
          },
          textSend: textSend,
          beforeHandoff: requireHolder,
        );
        return _DeliveryRoute(
          transportKind: route.transportKind,
          path: route.path,
          label: 'via ${forwarder.alias} (${route.label})',
          routeKey: 'via:${forwarder.deviceId}:${route.routeKey}',
          endpoint: route.endpoint,
          routeOverride: MessageRoute.viaContact,
        );
      } catch (error) {
        // An unavailable holder can still have an eligible replacement.
        requireTarget();
        if (error is! TransportSendCancelled) {
          final path = await tryPrivate(coolingOnly: false);
          if (path != null) return path;
          appendDebugLog(
            'Forwarder ${forwarder.alias} not reached: '
            '${_boundedLogValue(error.toString(), 160)}',
          );
        }
      } finally {
        if (holderCarriers != null) {
          for (final pin in holderCarriers.values) {
            pin.cancel();
          }
        }
      }
    }
    final back = _forwardReturnPaths[recipient.deviceId];
    if (back == null || !automatic(targetPolicy[TransportKind.iroh])) {
      return null;
    }
    if (!_returnLinkCurrent(back) ||
        back.recipient != _returnRecipient(recipient)) {
      _forwardReturnPaths.remove(recipient.deviceId);
      return null;
    }
    final sibling = ownDevices
        .where((peer) => peer.irohEndpointId == back.$1)
        .firstOrNull;
    if (sibling != null && !sibling.routing.privateHolder.permitsUnscoped) {
      return null;
    }
    final permitted = sibling == null ? null : _forwardPermission(sibling);
    if (sibling != null && permitted == null) return null;
    final turn = _transportRegistry?.holderTurn(
      defaultTransportInstance(TransportKind.iroh),
      authorized: () {
        requireTarget();
        return _forwardReturnPaths[recipient.deviceId] == back &&
            _returnLinkCurrent(back) &&
            (permitted?.call() ?? true);
      },
    );
    if (turn == null) return null;
    try {
      turn.check();
      final payload = await prepared;
      if (payload == null) return null;
      turn.check();
      final endpoint = back.$1;
      if (await _sendForwarded(
        endpoint: endpoint,
        direct: const [],
        deviceId: 'forwarder:$endpoint',
        inner: payload.$1,
        beforeHandoff: turn.check,
      )) {
        return _DeliveryRoute(
          transportKind: TransportKind.iroh,
          path: TransportPathKind.relayed,
          label: 'back through the contact who passed their message on',
          routeKey: 'via-back:$endpoint',
          routeOverride: MessageRoute.viaContact,
        );
      }
    } finally {
      turn.cancel();
    }
    return null;
  }
}

part of 'messenger_controller.dart';

/// Only an opaque registration and two in-memory lifetime markers survive
/// the send. A stopped carrier must never leave a usable return permission.
typedef _CarriedPair = ({
  DateTime at,
  String binding,
  TransportRegistration? registration,
  HolderConnection? connection,
});

/// The stored v1 queue has two directions. A request carries its sender's
/// sealed envelope. A reply is carried *to* the consenting contact, never
/// to addresses supplied by the reporting Iroh endpoint.
bool _forwardReply(PendingForward entry) =>
    entry.fromDeviceId != entry.envelope.senderDeviceId &&
    entry.fromDeviceId.startsWith('iroh:') &&
    entry.hints.isEmpty;

bool _validForwardHintShape(Map<String, dynamic> hints) {
  final routes = hints['routes'];
  final direct = hints['direct'];
  return (routes == null || (routes is List && routes.length <= 4)) &&
      (direct == null || (direct is List && direct.length <= 8));
}

/// Count the same compact UTF-8 JSON sent to a relay without retaining a
/// second envelope or allocating an encoded string. A restored field can
/// already exceed the whole frame budget before escaping.
final class _ForwardBytes implements Sink<List<int>> {
  static final _encoder = JsonUtf8Encoder(null, null, 2048);
  int _length = 0;

  static int count(Map<String, dynamic> json) {
    var lowerBound = 0;
    for (final value in json.values) {
      if (value is String) lowerBound += value.length;
      if (lowerBound > MeshOwner.maxEnvelopeBytes) return lowerBound;
    }
    final sink = _ForwardBytes();
    _encoder.startChunkedConversion(sink)
      ..add(json)
      ..close();
    return sink._length;
  }

  @override
  void add(List<int> data) => _length += data.length;

  @override
  void close() {}
}

class _ForwardBroker {
  late final paths = _PrivatePathBook();

  // Retry copies share one immutable envelope. Cache its length alone,
  // never a dispatch decision or an owning reference to its payload.
  final _wireSizes = Expando<int>();
  int wireSize(RelayEnvelope inner, [Map<String, dynamic>? json]) =>
      _wireSizes[inner] ??= _ForwardBytes.count(json ?? inner.toJson());

  ({bool reply, int bytes})? frame(
    RelayEnvelope inner, {
    required String from,
    required String to,
    required bool hintsEmpty,
    Map<String, dynamic>? received,
  }) {
    final normalized = received == null ? null : inner.toJson();
    final wire = wireSize(inner, normalized);
    // Both integer fields are normalized by the model. Dart map equality
    // alone would consider 1.0 and 1 equal despite their different lengths.
    final source = received == null
        ? 0
        : received['protocolVersion'] is int &&
              (received['ratchetType'] == null ||
                  received['ratchetType'] is int) &&
              mapEquals(received, normalized)
        ? wire
        : _ForwardBytes.count(received);
    return MeshOwner.forwardFrame(
      sealed: inner.lazy == null,
      supported: MessengerController._forwardableKinds.contains(inner.kind),
      addressed: to.isNotEmpty,
      recipientMatches: to == inner.recipientDeviceId,
      toSender: to == inner.senderDeviceId,
      fromSender: from == inner.senderDeviceId,
      returnEndpoint:
          from.length == 69 &&
          from.startsWith('iroh:') &&
          MessengerController._irohEndpointPattern.hasMatch(from.substring(5)),
      hintsEmpty: hintsEmpty,
      wire: wire,
      received: source,
    );
  }

  bool accepts(PendingForward row, {required bool reply}) =>
      frame(
        row.envelope,
        from: row.fromDeviceId,
        to: row.toDeviceId,
        hintsEmpty: row.hints.isEmpty,
      )?.reply ==
      reply;

  final active = Set<PendingForward>.identity();
  // A grant is unusable until the vault has committed it. A later
  // withdrawal supersedes the write without waiting for storage.
  final holderWrites = <String, Object>{};
  Object? review;
  bool draining = false;
  // A retired profile owns its own cursor. Never retain a cancelled row
  // or its sealed payload solely to remember where the next drain starts.
  WeakReference<PendingForward>? nextDue;
  Expando<bool>? unfinished;
  int nextReturn = 0;

  bool get full => active.length >= MessengerController._maxPendingForwards;
}

extension _ForwardRequests on MessengerController {
  /// A durable retry belongs to exactly one installation and pair of
  /// contacts. Changing addresses or reconnecting a transport is harmless.
  /// A relink, replacement pairing or previously unknown device becoming a
  /// contact must not readdress already queued ciphertext.
  String _forwardBinding(RelayEnvelope inner) {
    final requester = _contactByDeviceId(inner.senderDeviceId);
    final ingress = _ingressRoute?.carrierKind;
    final via =
        requester?.ownDevice == true &&
            PrivateHolderSettings.supported.contains(ingress)
        ? ingress
        : null;
    return _pairBinding(inner.senderDeviceId, inner.recipientDeviceId, via);
  }

  String _pairBinding(
    String requester,
    String target,
    TransportKind? via, {
    bool legacy = false,
  }) {
    final me = _requireIdentity();
    List<Object?> party(String id) {
      final peer = _contactByDeviceId(id);
      return [
        id,
        if (peer != null) ...[
          peer.accountId,
          peer.publicKeyBase64,
          peer.signingPublicKeyBase64,
          peer.pairingRequestId,
          // A replacement may retain the device keys and an old request
          // id. Bind the exact local confirmation encoded in the vault.
          if (!legacy) peer.trustedAt.toIso8601String(),
          peer.revivedAt?.microsecondsSinceEpoch,
          peer.ownDevice,
          if (peer.ownDevice) _privateLinkBinding(peer),
        ],
      ];
    }

    final origin = _contactByDeviceId(requester);
    if (origin == null) return '';
    final owner = via == null ? null : _privateRouteOwner(origin, via);
    if (via != null &&
        (owner == null ||
            _privateRouteMode(origin, via) == PrivateHolderMode.off)) {
      return '';
    }
    final digest = _historyStamp([
      legacy ? 'forward-owner-v1' : 'forward-owner-v2',
      me.accountId,
      me.accountKeyPublicBase64,
      me.deviceId,
      me.publicKeyBase64,
      me.signingPublicKeyBase64,
      owner,
      party(requester),
      party(target),
    ]);
    return via == null ? digest : '${via.name}:$digest';
  }

  TransportKind? _bindingCarrier(String? binding) =>
      binding == null || binding.length <= 64 || binding.length > 96
      ? null
      : PrivateHolderSettings.supported
            .where((kind) => binding.startsWith('${kind.name}:'))
            .firstOrNull;

  /// Older rows retain their original witness. A successful retry can
  /// authorize a new return only for the confirmation observed at dispatch.
  /// Never replace the saved proof or grant a return to an unbound row.
  String? _verifiedForwardOwner(PendingForward row) {
    final binding = row.ownerBinding;
    if (binding == null || binding.length < 64 || binding.length > 96) {
      return null;
    }
    final reply = _forwardReply(row);
    final requester = reply ? row.toDeviceId : row.fromDeviceId;
    final target = reply ? row.envelope.senderDeviceId : row.toDeviceId;
    final via = _bindingCarrier(binding);
    final current = _pairBinding(requester, target, via);
    if (current.isEmpty) return null;
    if (binding == current) return current;
    return binding == _pairBinding(requester, target, via, legacy: true)
        ? current
        : null;
  }

  bool _bindingCurrent(PendingForward row) =>
      row.ownerBinding == null || _verifiedForwardOwner(row) != null;

  bool _forwardPending(RelayEnvelope inner, List<PendingForward> retained) {
    return retained.any((row) {
      final previous = row.envelope;
      return previous.messageId == inner.messageId &&
          previous.senderDeviceId == inner.senderDeviceId &&
          previous.senderAccountId == inner.senderAccountId &&
          previous.recipientDeviceId == inner.recipientDeviceId &&
          _bindingCurrent(row);
    });
  }

  bool _localHolderConfirmed(IdentityRecord me, AccountDeviceList? list) {
    final self = list?.deviceFor(me.deviceId);
    return self != null &&
        list!.accountId == me.accountId &&
        !list.revoked.containsKey(me.deviceId) &&
        self.accountId == me.accountId &&
        self.encryptionKeyBase64 == me.publicKeyBase64 &&
        self.signingKeyBase64 == me.signingPublicKeyBase64;
  }

  /// Carry one sealed envelope over the current destination's own routes
  /// or a bounded set of public hints for an otherwise unknown destination.
  Future<bool> _deliverForward(
    PendingForward entry,
    void Function({bool iroh}) check,
  ) async {
    final inner = entry.envelope;
    final recipient = _contactByDeviceId(entry.toDeviceId);
    final content = contentClassOfEnvelope(inner.kind);

    bool allowed(TransportKind kind) {
      final settings = identity?.connectivity;
      if (settings == null) return false;
      final contact = _contactByDeviceId(entry.toDeviceId);
      final policy =
          contact?.routing.effectivePolicy(kind, settings) ??
          settings.policyFor(kind);
      return (policy == TransportPolicy.automatic ||
              policy == TransportPolicy.preferred) &&
          contentAllowed(
            kind,
            content,
            device: settings.contentRefusals,
            contact: contact?.routing.contentRefusals ?? ContentRefusals.none,
            peer: contact?.peerContentRefusals ?? ContentRefusals.none,
          );
    }

    Future<bool> sendIroh(
      String endpoint,
      String device,
      List<String> direct,
    ) async {
      void beforeHandoff() {
        check(iroh: true);
        if (!allowed(TransportKind.iroh)) {
          throw const TransportSendCancelled('Forwarding route disabled.');
        }
      }

      beforeHandoff();
      final accepted = await _sendForwarded(
        endpoint: endpoint,
        direct: direct,
        deviceId: device,
        inner: inner,
        beforeHandoff: beforeHandoff,
      );
      // Discovery and an internal redial can both outlive this binding.
      // Keep an issued success, but never charge a retired route as a failure.
      if (!accepted) beforeHandoff();
      return accepted;
    }

    if (recipient != null) {
      if (!recipient.canSendOutbound || recipient.isArchived) return false;
      // Local network and relay stores carry the sealed envelope as is.
      // Iroh would present this device's identity, so it goes wrapped.
      try {
        await _deliverToContact(
          contact: recipient,
          recipientDeviceId: recipient.deviceId,
          envelope: inner,
          allowedUnifiedKinds: const <TransportKind>{},
          allowForwarding: false,
          beforeHandoff: check,
        );
        return true;
      } catch (_) {}
      check();
      final endpoint = recipient.irohEndpointId;
      return endpoint != null &&
          recipient.hasPinnedIrohIdentity &&
          await sendIroh(endpoint, recipient.deviceId, const []);
    }

    // Revalidate the stored v1 hints on restore. Invalid list shapes never
    // reach the casts in the existing sanitizer or the network.
    if (!_validForwardHintShape(entry.hints)) {
      throw const TransportSendCancelled('Invalid forwarding hints.');
    }
    final hints = _sanitizedForwardHints(entry.hints);
    var withheld = false;
    for (final json in hints['routes'] as List<dynamic>? ?? const []) {
      final route = json is Map<String, dynamic>
          ? MessengerController._peerEndpointOrNull(json)
          : null;
      if (route == null) continue;
      check();
      if (!allowed(TransportKind.conestRelay)) {
        withheld = true;
        break;
      }
      try {
        if (await _relayClient.storeEnvelope(
          host: route.host,
          port: route.port,
          protocol: route.protocol,
          recipientDeviceId: entry.toDeviceId,
          envelope: inner,
        )) {
          return true;
        }
      } catch (_) {}
    }
    check();
    final iroh = hints['iroh'];
    if (iroh is String) {
      return sendIroh(iroh, 'forward:$iroh', [
        for (final address in hints['direct'] as List<dynamic>? ?? const [])
          if (address is String) address,
      ]);
    }
    if (withheld) {
      throw const TransportSendCancelled('Forwarding route disabled.');
    }
    return false;
  }

  /// Plan queue timers once against a single snapshot. Live authorization
  /// and exact row ownership are checked again after every awaited send.
  Future<void> _drainForwards() async {
    final owner = _forwards;
    final queue = _snapshot.pendingForwards;
    if (owner.draining || queue.isEmpty || !conestActive || identity == null) {
      return;
    }
    owner.draining = true;
    try {
      final elapsed = Stopwatch()..start();
      const limit = MessengerController._maxPendingForwards;
      final plan = ForwardingCore.plan(
        queue.length <= limit ? queue : queue.sublist(0, limit),
        _now(),
      );
      if (plan.expired.isNotEmpty) {
        _snapshot = _snapshot.copyWith(
          pendingForwards: [
            for (final entry in queue)
              if (!plan.expired.contains(entry)) entry,
          ],
        );
      }
      var tried = 0;
      var changed = plan.expired.isNotEmpty;
      // Canceled attempts remain due. Finish the rest of that bounded
      // round first, even if all rows belong to one sender. A replacement
      // or withdrawn row cannot inherit its predecessor's turn.
      final previous = owner.unfinished;
      owner.unfinished = null;
      final rest = previous == null
          ? const <PendingForward>[]
          : plan.due.where((entry) => previous[entry] == true).toList();
      var interrupted = rest.isNotEmpty;
      final ordered = ForwardingCore.roundRobin(
        interrupted ? rest : plan.due,
        // A return request belongs to the consenting recipient, not to
        // the transient endpoint of the reporting carrier.
        ownerOf: (entry) =>
            _forwardReply(entry) ? entry.toDeviceId : entry.fromDeviceId,
        resume: owner.nextDue?.target,
      );
      owner.nextDue = null;
      for (var index = 0; index < ordered.length; index++) {
        if (!identical(owner, _forwards)) return;
        final entry = ordered[index];
        if (tried >= MessengerController._forwardDrainBatch ||
            elapsed.elapsed > MessengerController._forwardDrainBudget) {
          // Policy-held rows remain due. A prefix of them must not consume
          // the entire budget every time the transport is woken.
          owner.nextDue = WeakReference(entry);
          if (interrupted) {
            final remaining = owner.unfinished = Expando<bool>();
            for (var i = index; i < ordered.length; i++) {
              remaining[ordered[i]] = true;
            }
          }
          break;
        }
        final run = _reserveForward(entry);
        if (run == null) continue;
        tried++;
        if (await run()) {
          changed = true;
        } else {
          interrupted = true;
        }
      }
      if (changed && identical(owner, _forwards)) {
        await _saveSnapshotSilently(notify: false, debounce: true);
      }
    } finally {
      owner.draining = false;
    }
  }

  // Keep the most recent return permissions. One full sender budget
  // across every UTC day touched by the seven-day lifetime fits even
  // when every forward has a different destination.
  void _rememberCarriedPair(
    PendingForward entry,
    HolderTurn? ingress,
    String proof,
  ) {
    final sender = entry.fromDeviceId;
    final target = entry.toDeviceId;
    if (sender.length > 160 || target.length > 160) return;
    final key = (sender, target);
    final limit =
        MessengerController._maxForwardsPerSenderPerDay *
        (MessengerController._forwardLifetime.inDays + 1);
    _carriedPairs.remove(key);
    if (_carriedPairs.length >= limit) {
      _carriedPairs.remove(_carriedPairs.keys.first);
    }
    _carriedPairs[key] = (
      at: _now(),
      binding: proof,
      registration: ingress?.registration,
      connection: ingress?.connection,
    );
  }

  String? _replyOwnerBinding(RelayEnvelope inner) =>
      _carriedPairs[(inner.recipientDeviceId, inner.senderDeviceId)]?.binding;

  DateTime? _carriedAtForReply(RelayEnvelope inner) {
    final key = (inner.recipientDeviceId, inner.senderDeviceId);
    final pair = _carriedPairs[key];
    if (pair == null || _now().isBefore(pair.at)) return null;
    final target = _contactByDeviceId(key.$2);
    if (target != null && target.accountId != inner.senderAccountId) {
      return null;
    }
    final via = _bindingCarrier(pair.binding);
    if (via != null) {
      final pin = _privateCarrierTurn(via, () => true);
      final active =
          pin != null &&
          identical(pin.registration, pair.registration) &&
          pin.connection != null &&
          sameHolderConnection(pin.connection, pair.connection);
      pin?.cancel();
      if (!active) {
        _carriedPairs.remove(key);
        return null;
      }
    }
    if (!_forwardDestinationAllowed(key.$2) ||
        pair.binding != _pairBinding(key.$1, key.$2, via)) {
      _carriedPairs.remove(key);
      return null;
    }
    return pair.at;
  }

  /// Consent is directional. Removing it also cancels replies already
  /// queued for this contact and prevents reuse on a later opt-in.
  void _withdrawForwards(
    bool Function(String) removed, {
    bool destinations = false,
    bool Function(String? binding)? retain,
  }) {
    // All unspent turns belong to the old decision. Independent durable
    // work can retry only by obtaining a new turn on its original route.
    if (MeshOwner.isPrivatePathNative) _forwards.paths.retire(removed);
    _transportRegistry?.withdrawQueuedHolders(
      removed,
      destinations: destinations,
    );
    bool withdraw(String sender, String? binding) =>
        removed(sender) && (destinations || retain?.call(binding) != true);
    _carriedPairs.removeWhere(
      (pair, row) =>
          withdraw(pair.$1, row.binding) || (destinations && removed(pair.$2)),
    );
    if (destinations) {
      final endpoints = {
        for (final peer in ownDevices)
          if (removed(peer.deviceId)) ?peer.irohEndpointId,
      };
      _forwardReturnPaths.removeWhere(
        (device, path) => removed(device) || endpoints.contains(path.$1),
      );
    }
    if (_snapshot.pendingForwards.isEmpty) return;
    // Both directions belong to the same pair. On a reply the contact
    // who granted consent is the recipient, and the original destination
    // is in the sealed envelope, not in the reporting endpoint.
    bool keep(PendingForward entry) {
      final reply = _forwardReply(entry);
      final requester = reply ? entry.toDeviceId : entry.fromDeviceId;
      final target = reply ? entry.envelope.senderDeviceId : entry.toDeviceId;
      return !withdraw(requester, entry.ownerBinding) &&
          (!destinations || !removed(target));
    }

    final retained = [
      for (final entry in _snapshot.pendingForwards)
        if (keep(entry)) entry,
    ];
    if (retained.length != _snapshot.pendingForwards.length) {
      _snapshot = _snapshot.copyWith(pendingForwards: retained);
    }
  }

  /// Losing the local record for a sibling must never make that device
  /// look like an unknown contact reachable via supplied public hints.
  bool _forwardDestinationAllowed(String id) {
    final me = identity;
    if (id.isEmpty || me == null || me.deviceId == id) return false;
    return _forwardPeerAllowed(
      ForwardSide.destination,
      me,
      id,
      accountDevices,
      _contactByDeviceId(id),
    );
  }

  bool _forwardPeerAllowed(
    ForwardSide side,
    IdentityRecord me,
    String id,
    AccountDeviceList? list,
    ContactRecord? contact,
  ) {
    final cert = list?.deviceFor(id);
    final sibling = contact != null && contact.ownDevice;
    final private = sibling && side != ForwardSide.destination;
    return MeshOwner.forwardAllowed(
      side,
      known: contact != null,
      active: contact != null && contact.canSendOutbound && !contact.isArchived,
      sibling: sibling,
      listed: cert != null,
      revoked: list?.revoked.containsKey(id) == true,
      removed:
          contact == null && _snapshot.contactRemovalTombstones.containsKey(id),
      currentLink:
          sibling && cert != null && _historyDispatchCurrent(me, contact, cert),
      localConfirmed: private && _localHolderConfirmed(me, list),
      sharing: private && _privateHolderAllowed(contact),
      consent: contact?.routing.carryForContact == true,
    );
  }

  /// Inbound v1 traffic still belongs to the account that received it.
  /// A later allowed route cannot supply a missing permission during
  /// decryption. Keep ordinary consent and legacy behavior intact.
  bool Function()? _forwardRequestPermission(ContactRecord sender) {
    final allowed = _forwardPermission(sender);
    final kind = _ingressRoute?.carrierKind;
    if (kind == null &&
        sender.ownDevice &&
        !sender.routing.privateHolder.permitsUnscoped) {
      return null;
    }
    if (allowed == null ||
        kind == null ||
        !sender.ownDevice ||
        (!PrivateHolderSettings.supported.contains(kind) &&
            sender.routing.privateHolder.isLegacy)) {
      return allowed;
    }
    if (_privateRouteMode(sender, kind) == PrivateHolderMode.off) return null;
    final address = sender.carrierAddress(kind);
    final turn = _privateCarrierTurn(
      kind,
      () =>
          allowed() &&
          _contactByDeviceId(sender.deviceId)?.carrierAddress(kind) == address,
    );
    return turn == null ? null : () => turn.current;
  }

  /// Capture one permission lifetime, including the M33 link epoch. A
  /// withdrawn sibling cannot fall back to ordinary contact permission.
  bool Function()? _forwardPermission(
    ContactRecord sender, {
    bool reply = false,
  }) {
    final owner = _forwards;
    final id = sender.deviceId;
    final me = identity;
    final explicit = !sender.ownDevice || reply;
    if (me == null ||
        _contactApprovalOwner == null ||
        _historyInactive ||
        !conestActive ||
        me.deviceId == id) {
      return null;
    }
    final list = accountDevices;
    final side = reply ? ForwardSide.reply : ForwardSide.request;
    if (!_forwardPeerAllowed(side, me, id, list, sender)) return null;
    _HistoryLink? epoch;
    if (sender.ownDevice) {
      final cert = list?.deviceFor(id);
      if (cert == null) return null;
      epoch = _captureHistoryPeer(cert);
      if (epoch == null) return null;
    }

    // Only the signed list changes which devices are still members. Do
    // not reparse an unchanged list at each hop through the same attempt.
    final devices = me.accountDeviceList;
    return () {
      if (!identical(owner, _forwards) || _historyInactive || !conestActive) {
        return false;
      }
      final live = _contactByDeviceId(id);
      if (live == null ||
          !live.canSendOutbound ||
          live.isArchived ||
          !sender.sameRecipientAs(live) ||
          live.pairingRequestId != sender.pairingRequestId ||
          (explicit &&
              (!identical(live.routing, sender.routing) ||
                  !live.routing.carryForContact))) {
        return false;
      }
      if (live.ownDevice &&
          (!_historyPeerCurrent(id, epoch) ||
              isOwnDeviceUnconfirmed(live) ||
              owner.holderWrites.containsKey(id) ||
              !identical(
                sender.routing.privateHolder,
                live.routing.privateHolder,
              ))) {
        return false;
      }
      if (identical(devices, identity?.accountDeviceList)) return true;
      final current = accountDevices;
      return _forwardPeerAllowed(side, me, id, current, live) &&
          (!live.ownDevice || epoch!.matches(current?.deviceFor(id)));
    };
  }

  /// Reserve before the initial vault write. A synchronous retry may see
  /// that snapshot while the write is still pending. No second dispatcher
  /// may start the same entry or claim an old completion by message ID.
  Future<bool> Function()? _reserveForward(PendingForward entry) {
    final owner = _forwards;
    if (owner.full ||
        owner.active.contains(entry) ||
        entry.attempts < 0 ||
        entry.attempts >= MessengerController._maxForwardAttempts) {
      return null;
    }
    final reply = _forwardReply(entry);
    final sender = _contactByDeviceId(
      reply ? entry.toDeviceId : entry.fromDeviceId,
    );
    if (sender == null ||
        (!reply && entry.envelope.senderAccountId != sender.accountId)) {
      return null;
    }
    final permitted = _forwardPermission(sender, reply: reply);
    if (permitted == null) return null;
    if (!_forwardDestinationAllowed(entry.toDeviceId)) return null;
    // A reply already admitted to the queue survives a restart without
    // an in-memory return grant. Recheck the original destination even for
    // a legacy row whose vault predates owner bindings.
    final remoteId = entry.envelope.senderDeviceId;
    final origin = reply ? _contactByDeviceId(remoteId) : null;
    if (reply &&
        (!_forwardDestinationAllowed(remoteId) ||
            (origin != null &&
                origin.accountId != entry.envelope.senderAccountId))) {
      return null;
    }
    final proof = _verifiedForwardOwner(entry);
    if (entry.ownerBinding != null && proof == null) return null;
    final via = _bindingCarrier(entry.ownerBinding);
    if (via == null &&
        sender.ownDevice &&
        !sender.routing.privateHolder.permitsUnscoped) {
      return null;
    }
    // The durable binding permits a fresh retry by the same account. Each
    // individual attempt must stay inside the exact live carrier lifetime,
    // even if the next hop itself is an ordinary relay.
    final ingress = via == null ? null : _privateCarrierTurn(via, permitted);
    if (via != null && ingress?.connection == null) return null;
    final address = via == null ? null : sender.carrierAddress(via);
    final target = _contactByDeviceId(entry.toDeviceId);
    final devices = identity?.accountDeviceList;
    final removals = _snapshot.contactRemovalTombstones;
    final settings = identity?.connectivity;
    final instance = defaultTransportInstance(TransportKind.iroh);
    final registration = _transportRegistry?.registrationFor(instance);
    final holder = sender.ownDevice
        ? _transportRegistry?.holderTurn(instance, authorized: permitted)
        : null;
    owner.active.add(entry);

    bool sameParty(ContactRecord? initial, ContactRecord? live) {
      if (initial == null) return live == null;
      return live != null &&
          live.canSendOutbound &&
          !live.isArchived &&
          initial.sameRecipientAs(live) &&
          !isOwnDeviceUnconfirmed(live) &&
          live.pairingRequestId == initial.pairingRequestId;
    }

    bool membershipChanged() =>
        !identical(devices, identity?.accountDeviceList) ||
        !identical(removals, _snapshot.contactRemovalTombstones);

    bool current() {
      if (!(ingress?.current ?? permitted())) return false;
      if (reply &&
          (!sameParty(origin, _contactByDeviceId(remoteId)) ||
              (membershipChanged() && !_forwardDestinationAllowed(remoteId)))) {
        return false;
      }
      if (via != null &&
          address != _contactByDeviceId(sender.deviceId)?.carrierAddress(via)) {
        return false;
      }
      final age = _now().difference(entry.receivedAt);
      return !age.isNegative &&
          age <= MessengerController._forwardLifetime &&
          _snapshot.pendingForwards.contains(entry);
    }

    bool destinationCurrent() {
      if (membershipChanged() &&
          !_forwardDestinationAllowed(entry.toDeviceId)) {
        return false;
      }
      final live = _contactByDeviceId(entry.toDeviceId);
      return sameParty(target, live) &&
          live?.peerContentRefusals == target?.peerContentRefusals &&
          identical(live?.routing, target?.routing) &&
          live?.irohEndpointId == target?.irohEndpointId;
    }

    void check({bool iroh = false}) {
      if (!current() ||
          !identical(settings, identity?.connectivity) ||
          !destinationCurrent() ||
          (iroh &&
              !identical(
                registration,
                _transportRegistry?.registrationFor(instance),
              ))) {
        throw const TransportSendCancelled('Forward no longer authorized.');
      }
      if (iroh && sender.ownDevice) {
        if (holder == null) {
          throw const TransportSendCancelled('No local holder available.');
        }
        holder.check();
      }
    }

    return () async {
      try {
        bool delivered;
        try {
          check();
          // Validate restored frames inside a drain turn. Even a full
          // queue of invalid records has bounded work per wakeup.
          if (!owner.accepts(entry, reply: reply)) return false;
          delivered = await _deliverForward(entry, check);
        } on TransportSendCancelled {
          return false;
        }
        if (!current()) return false;
        if (delivered && !reply && proof != null && destinationCurrent()) {
          _rememberCarriedPair(entry, ingress, proof);
        }
        _settleForward(entry, delivered: delivered);
        return true;
      } finally {
        ingress?.cancel();
        holder?.cancel();
        owner.active.remove(entry);
      }
    };
  }
}

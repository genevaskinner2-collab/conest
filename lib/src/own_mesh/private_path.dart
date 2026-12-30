part of '../messenger_controller.dart';

/// No willingness or route travels in a public profile, the contact
/// capability list, a generic sync queue or a restored vault.
final class _PrivatePathBook {
  final ingress = ForwardIngress();
  final hints = <String, _PrivatePathHint>{};
  final routes = <String, _PrivatePathLease>{};
  final attempts = <(String, TransportKind), (DateTime, int)>{};

  void retire(bool Function(String) removed, {bool keepHint = false}) {
    if (!keepHint) hints.removeWhere((id, _) => removed(id));
    routes.removeWhere((_, lease) {
      if (!lease.proof.members.any(removed)) return false;
      lease.cancel();
      return true;
    });
    attempts.removeWhere((key, _) => removed(key.$1));
  }
}

final class _PrivatePathHint {
  _PrivatePathHint(
    this.link,
    this.choice,
    this.at,
    this.received,
    this.carriers,
  );
  final WeakReference<_HistoryLink> link;
  final WeakReference<PrivateHolderSettings> choice;
  final DateTime at;
  final DateTime received;
  final int carriers;
}

/// A route is negotiated for this exact list of certified account devices.
/// Each receiver contributes a fresh challenge. The terminal signs them all.
/// Only the terminal opens the independently sealed origin request.
final class _PrivatePathPacket {
  const _PrivatePathPacket({
    required this.phase,
    required this.issued,
    required this.kind,
    required this.members,
    required this.challenges,
    required this.origin,
    this.answer,
    this.content,
    this.body,
    this.handoff,
  });

  final PrivatePathPhase phase;
  final int issued;
  final TransportKind kind;
  final List<String> members;
  final List<String> challenges;
  final String origin;
  final String? answer;
  final ContentClass? content;
  final String? body;
  final String? handoff;

  String get key => challenges.first;
  DateTime get created =>
      DateTime.fromMillisecondsSinceEpoch(issued, isUtc: true);

  _PrivatePathPacket next({
    List<String>? questions,
    String? signedProbe,
    String? ticket,
    ContentClass? type,
    String? sealed,
    String? signature,
  }) => _PrivatePathPacket(
    phase: sealed != null
        ? PrivatePathPhase.carry
        : ticket != null
        ? PrivatePathPhase.answer
        : phase,
    issued: issued,
    kind: kind,
    members: members,
    challenges: questions ?? challenges,
    origin: signedProbe ?? origin,
    answer: ticket ?? answer,
    content: type,
    body: sealed,
    handoff: signature,
  );

  Map<String, Object> toJson() => {
    'v': 2,
    'p': phase.index,
    'at': issued,
    'kind': kind.name,
    'via': members,
    'questions': challenges,
    'origin': origin,
    'answer': ?answer,
    'content': ?content?.name,
    'body': ?body,
    'handoff': ?handoff,
  };

  static final _nonce = RegExp(r'^[A-Za-z0-9_-]{22}==$');
  static String challenge() {
    final random = Random.secure();
    return base64Url.encode(List.generate(16, (_) => random.nextInt(256)));
  }

  static _PrivatePathPacket? read(Map<String, dynamic> raw) {
    final index = raw['p'];
    final at = raw['at'];
    final via = raw['via'];
    final questions = raw['questions'];
    final signature = raw['origin'];
    if (raw['v'] is! int ||
        raw['v'] != 2 ||
        index is! int ||
        index < 0 ||
        index >= PrivatePathPhase.values.length ||
        at is! int ||
        at < 0 ||
        at > 8640000000000000 ||
        via is! List ||
        via.length < 3 ||
        via.length > 4 ||
        questions is! List ||
        questions.isEmpty ||
        questions.length > 4 ||
        signature is! String ||
        signature.length != 88) {
      return null;
    }
    final phase = PrivatePathPhase.values[index];
    if (raw.length !=
        switch (phase) {
          PrivatePathPhase.probe => 7,
          PrivatePathPhase.answer => 8,
          PrivatePathPhase.carry => 11,
        }) {
      return null;
    }
    final kind = PrivateHolderSettings.supported
        .where((kind) => kind.name == raw['kind'])
        .firstOrNull;
    if (kind == null ||
        via.any((id) => id is! String || id.isEmpty || id.length > 160) ||
        questions.any(
          (word) =>
              word is! String || word.length != 24 || !_nonce.hasMatch(word),
        ) ||
        questions.toSet().length != questions.length) {
      return null;
    }
    final answer = raw['answer'];
    if (phase != PrivatePathPhase.probe &&
        (answer is! String || answer.length != 88)) {
      return null;
    }
    final handoff = raw['handoff'];
    final body = raw['body'];
    ContentClass? content;
    if (phase == PrivatePathPhase.carry) {
      content = switch (raw['content']) {
        'text' => ContentClass.text,
        'receipt' => ContentClass.receipt,
        _ => null,
      };
      if (content == null ||
          handoff is! String ||
          handoff.length != 88 ||
          body is! String ||
          body.isEmpty ||
          body.length > 96 * 1024) {
        return null;
      }
    }
    return _PrivatePathPacket(
      phase: phase,
      issued: at,
      kind: kind,
      members: List.unmodifiable(via.cast<String>()),
      challenges: List.unmodifiable(questions.cast<String>()),
      origin: signature,
      answer: answer as String?,
      content: content,
      body: body as String?,
      handoff: handoff as String?,
    );
  }

  List<int> probeBytes(String scope) => utf8.encode(
    jsonEncode([
      'conest-private-path-probe-v1',
      scope,
      issued,
      kind.name,
      members,
      key,
    ]),
  );

  List<int> answerBytes(String scope) => utf8.encode(
    jsonEncode(['conest-private-path-answer-v1', scope, origin, challenges]),
  );

  List<int> carryBytes(String scope) => utf8.encode(
    jsonEncode([
      'conest-private-path-carry-v1',
      scope,
      answer,
      content?.name,
      dart_crypto.sha256.convert(utf8.encode(body!)).toString(),
    ]),
  );
}

final class _PrivatePathLease {
  _PrivatePathLease(this.proof, this.scope, this.live, this.state);
  _PrivatePathPacket proof;
  final String scope;
  final bool Function() live;
  PrivatePathState state;
  final sending = <HolderTurn>{};

  void cancel() {
    for (final turn in sending) {
      turn.cancel();
    }
    sending.clear();
  }
}

/// Always use the selected, independently authorized local account. A
/// forwarded hop may not drop to an unscoped LAN, Iroh or relay route.
extension _PrivateTransport on MessengerController {
  bool _pathContentAllowed(
    ContactRecord peer,
    TransportKind kind,
    ContentClass content,
  ) {
    final policy = _contentPolicies(peer, content)[kind];
    return policy == TransportPolicy.automatic ||
        policy == TransportPolicy.preferred;
  }

  bool _pathFresh(_PrivatePathPacket packet, DateTime now) {
    final age = now.difference(packet.created);
    return !age.isNegative && age < const Duration(minutes: 2);
  }

  _PrivatePathBook _prunePrivatePaths(DateTime now) {
    final book = _forwards.paths;
    book.routes.removeWhere((_, lease) {
      if (_pathFresh(lease.proof, now)) return false;
      lease.cancel();
      return true;
    });
    book.attempts.removeWhere(
      (_, row) =>
          now.isBefore(row.$1) ||
          now.difference(row.$1) > const Duration(hours: 1),
    );
    return book;
  }

  Future<_DeliveryRoute?> _sendPrivatePacket(
    _PrivatePathPacket packet,
    _PrivatePathLease lease,
    String destination, {
    void Function()? beforeHandoff,
  }) async {
    final book = _forwards.paths;
    final peer = _contactByDeviceId(destination);
    final kind = packet.kind;
    if (peer == null) return null;
    final me = _requireIdentity();
    bool current() =>
        identical(book, _forwards.paths) &&
        identical(book.routes[packet.key], lease) &&
        lease.live() &&
        _pathFresh(packet, _now().toUtc()) &&
        _sameForwardContact(peer, holder: true) &&
        _pathContentAllowed(peer, kind, ContentClass.control) &&
        (packet.content == null ||
            _pathContentAllowed(peer, kind, packet.content!));
    if (!current()) return null;
    final pin = _privateCarrierTurn(
      kind,
      current,
      privateRoute: (
        peer: destination,
        recipient: packet.members.last,
        choice: peer.routing.privateHolder,
      ),
    );
    if (pin == null) return null;
    lease.sending.add(pin);
    try {
      void requireLive() {
        beforeHandoff?.call();
        pin.check();
      }

      final json = packet.toJson();
      final bytes = _ForwardBytes.count(json);
      if (bytes > (packet.phase == PrivatePathPhase.carry ? 96 * 1024 : 4096)) {
        return null;
      }
      requireLive();
      final outer = await _crypto.encryptPayloadEnvelope(
        kind: 'forward_request',
        messageId: _randomId('path'),
        conversationId: _crypto.conversationIdFor(destination),
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: destination,
        contact: peer,
        plaintext: jsonEncode(json),
      );
      requireLive();
      final delivered = await _deliverToContact(
        contact: peer,
        recipientDeviceId: destination,
        envelope: outer,
        allowForwarding: false,
        allowLegacyRoutes: false,
        background: true,
        allowedUnifiedKinds: {kind},
        holderCarriers: {kind: pin},
        beforeHandoff: requireLive,
      );
      requireLive();
      return delivered.transportKind == kind ? delivered : null;
    } catch (_) {
      // No automatic repeat. A later direct send may negotiate again.
      return null;
    } finally {
      lease.sending.remove(pin);
      pin.cancel();
    }
  }

  /// Bound metadata, authorize every member and verify the proof before
  /// recording a challenge, spending a turn or exposing a sealed request.
  Future<bool> _receivePrivatePacket(
    ContactRecord sender,
    Map<String, dynamic> raw,
    int bytes,
    bool Function() permitted,
  ) async {
    if (!MeshOwner.isPrivatePathNative || !sender.ownDevice || !permitted()) {
      return true;
    }
    final packet = _PrivatePathPacket.read(raw);
    if (packet == null ||
        packet.kind != _ingressRoute?.carrierKind ||
        !_pathContentAllowed(sender, packet.kind, ContentClass.control) ||
        (packet.content != null &&
            !_pathContentAllowed(sender, packet.kind, packet.content!))) {
      return true;
    }
    final context = _privatePathContext(packet.members, packet.kind);
    if (context == null || !permitted()) return true;
    final now = _now().toUtc();
    final book = _prunePrivatePaths(now);
    final prior = book.routes[packet.key];
    final index = context.position;
    final action = context.action(
      packet,
      sender.deviceId,
      prior,
      book.routes.length,
      now,
      bytes,
    );
    if (action == PrivatePathAction.refuse) return true;
    final before = prior?.state;
    bool current() =>
        permitted() &&
        identical(book, _forwards.paths) &&
        identical(book.routes[packet.key], prior) &&
        prior?.state == before &&
        _pathFresh(packet, _now().toUtc()) &&
        context.live() &&
        (prior?.live() ?? true);
    Future<bool> verified(List<int> data, String signature, String signer) =>
        _crypto.verifyInstallationBytes(
          bytes: data,
          signatureBase64: signature,
          publicKeyBase64: signer,
        );
    if (prior == null) {
      if (!await verified(
        packet.probeBytes(context.scope),
        packet.origin,
        context.originKey,
      )) {
        return true;
      }
    } else {
      final original = prior.proof;
      if (packet.origin != original.origin ||
          packet.issued != original.issued ||
          packet.kind != original.kind ||
          !listEquals(packet.members, original.members) ||
          packet.challenges.length < original.challenges.length ||
          !listEquals(
            packet.challenges.take(original.challenges.length).toList(),
            original.challenges,
          )) {
        return true;
      }
      if (packet.phase == PrivatePathPhase.answer) {
        if (!await verified(
          packet.answerBytes(context.scope),
          packet.answer!,
          context.terminalKey,
        )) {
          return true;
        }
      } else if (packet.answer != original.answer ||
          !await verified(
            packet.carryBytes(context.scope),
            packet.handoff!,
            context.originKey,
          )) {
        return true;
      }
    }
    if (!current() || !book.ingress.take(sender.deviceId, now)) return true;
    switch (action) {
      case PrivatePathAction.refuse:
        return true;
      case PrivatePathAction.probe:
      case PrivatePathAction.answer:
        var response = packet.next(
          questions: [...packet.challenges, _PrivatePathPacket.challenge()],
        );
        final terminal = action == PrivatePathAction.answer;
        if (terminal) {
          final proof = await _crypto.signInstallationBytes(
            response.answerBytes(context.scope),
          );
          response = response.next(ticket: proof);
        }
        if (!current() || book.routes.length >= 32) return true;
        final lease = _PrivatePathLease(
          response,
          context.scope,
          context.live,
          terminal ? PrivatePathState.ready : PrivatePathState.waiting,
        );
        book.routes[packet.key] = lease;
        final next = packet.members[terminal ? index - 1 : index + 1];
        _deferPrivatePacket(response, lease, next);
        return true;
      case PrivatePathAction.ready:
      case PrivatePathAction.relayAnswer:
        prior!.proof = packet;
        prior.state = PrivatePathState.ready;
        if (action == PrivatePathAction.relayAnswer) {
          _deferPrivatePacket(packet, prior, packet.members[index - 1]);
        }
        return true;
      case PrivatePathAction.carry:
        prior!.state = PrivatePathState.spent;
        _deferPrivatePacket(packet, prior, packet.members[index + 1]);
        return true;
      case PrivatePathAction.admit:
        prior!.state = PrivatePathState.spent;
        return _admitPrivateTerminal(packet, prior, permitted);
    }
  }

  void _deferPrivatePacket(
    _PrivatePathPacket packet,
    _PrivatePathLease lease,
    String next,
  ) {
    _afterProcessing('Private holder handoff', () async {
      await _sendPrivatePacket(packet, lease, next);
    });
  }
}

typedef _PrivateTerminal = ({
  TransportKind kind,
  ContentClass content,
  List<String> members,
  bool Function() permitted,
  void Function() accepted,
});

extension _PrivateTerminalDispatch on MessengerController {
  /// Authentication of the last hop cannot stand in for the origin's own
  /// signed, sealed request. Charge and deduplicate it as that origin.
  Future<bool> _admitPrivateTerminal(
    _PrivatePathPacket packet,
    _PrivatePathLease lease,
    bool Function() ingress,
  ) async {
    final book = _forwards.paths;
    final origin = _contactByDeviceId(packet.members.first);
    if (origin == null || !origin.ownDevice) return true;
    final authority = _forwardPermission(origin);
    if (authority == null) return true;
    final RelayEnvelope request;
    try {
      final inner = jsonDecode(packet.body!);
      if (inner is! Map<String, dynamic> || inner['protocolVersion'] is! int) {
        return true;
      }
      request = RelayEnvelope.fromJson(inner);
    } on FormatException {
      return true;
    } on TypeError {
      return true;
    }
    final flights = _inFlightEnvelopeIds;
    final id = request.messageId;
    bool permitted() =>
        identical(book, _forwards.paths) &&
        identical(book.routes[packet.key], lease) &&
        identical(flights, _inFlightEnvelopeIds) &&
        ingress() &&
        authority() &&
        lease.live() &&
        _pathFresh(packet, _now().toUtc()) &&
        _sameForwardContact(origin, holder: true) &&
        _pathContentAllowed(origin, packet.kind, ContentClass.control) &&
        _pathContentAllowed(origin, packet.kind, packet.content!);
    if (!permitted() ||
        !_isValidInboundEnvelope(request) ||
        request.kind != 'forward_request' ||
        request.protocolVersion == 1 ||
        request.conversationId != _crypto.conversationIdFor(origin.deviceId) ||
        request.senderDeviceId != origin.deviceId ||
        request.senderAccountId != origin.accountId ||
        request.recipientDeviceId != identity?.deviceId ||
        _seenEnvelopeIdSet.contains(id) ||
        _locallyDeletedMessageIds.contains(id) ||
        !flights.begin(request)) {
      return true;
    }
    try {
      await _handleForwardRequest(
        request,
        terminal: (
          kind: packet.kind,
          content: packet.content!,
          members: packet.members,
          permitted: permitted,
          accepted: () {
            if (permitted()) _markSeen(id);
          },
        ),
      );
      return true;
    } finally {
      _finishEnvelopeFlight(flights, request, false);
    }
  }
}

extension _PrivatePathOrigin on MessengerController {
  /// Discover only a specifically reviewed relay, using one bounded
  /// challenge at a time. A proposed path is not a route. Only a signed
  /// round trip through every adjacent pair can make it available.
  Future<void> _probePrivatePath(String terminal, TransportKind kind) async {
    final target = _contactByDeviceId(terminal);
    final me = identity;
    if (!MeshOwner.isPrivatePathNative ||
        me == null ||
        target == null ||
        !_privatePathPeer(target, kind) ||
        _privateRouteMode(target, kind) != PrivateHolderMode.relay) {
      return;
    }
    final now = _now().toUtc();
    final book = _prunePrivatePaths(now);
    final key = (terminal, kind);
    final previous = book.attempts[key];
    if (book.routes.length >= 32 ||
        (previous == null && book.attempts.length >= 48) ||
        (previous != null &&
            now.difference(previous.$1) < const Duration(minutes: 2))) {
      return;
    }
    final peers = <String>[];
    for (final peer in ownDevices) {
      if (peer.deviceId != terminal &&
          peer.deviceId != me.deviceId &&
          _privatePathPeer(peer, kind) &&
          _pathContentAllowed(peer, kind, ContentClass.control) &&
          _forwardPermission(peer) != null) {
        peers.add(peer.deviceId);
      }
    }
    final n = peers.length;
    if (n == 0 || n > maxAccountDevices - 2) return;
    // Attempt every two-hop proposal before any three-hop proposal.
    // The local list is bounded, so no graph or quadratic table is stored.
    final cursor = (previous?.$2 ?? 0) % (n * n);
    final first = cursor % n;
    final members = [
      me.deviceId,
      peers[first],
      if (cursor >= n) peers[(first + cursor ~/ n) % n],
      terminal,
    ];
    final context = _privatePathContext(members, kind);
    if (context == null || !context.live()) return;
    book.attempts[key] = (now, cursor + 1);
    final unsigned = _PrivatePathPacket(
      phase: PrivatePathPhase.probe,
      issued: now.millisecondsSinceEpoch,
      kind: kind,
      members: members,
      challenges: [_PrivatePathPacket.challenge()],
      origin: '',
    );
    final signed = await _crypto.signInstallationBytes(
      unsigned.probeBytes(context.scope),
    );
    final packet = unsigned.next(signedProbe: signed);
    if (!identical(book, _forwards.paths) ||
        book.routes.containsKey(packet.key) ||
        context.action(
              packet,
              me.deviceId,
              null,
              book.routes.length,
              _now().toUtc(),
              _ForwardBytes.count(packet.toJson()),
            ) !=
            PrivatePathAction.probe) {
      return;
    }
    final lease = _PrivatePathLease(
      packet,
      context.scope,
      context.live,
      PrivatePathState.waiting,
    );
    book.routes[packet.key] = lease;
    await _sendPrivatePacket(packet, lease, members[1]);
  }

  _PrivatePathLease? _readyPrivatePath(
    ContactRecord terminal,
    TransportKind kind,
    DateTime now,
  ) {
    final me = identity;
    if (me == null || !MeshOwner.isPrivatePathNative) return null;
    for (final lease in _forwards.paths.routes.values) {
      final packet = lease.proof;
      if (lease.state == PrivatePathState.ready &&
          packet.members.first == me.deviceId &&
          packet.members.last == terminal.deviceId &&
          packet.kind == kind &&
          _pathFresh(packet, now) &&
          lease.live()) {
        return lease;
      }
    }
    return null;
  }

  /// A recent failure to this specific destination can prefer a live
  /// round trip via another device. Account-wide backoff still applies.
  bool _preferPrivatePath(
    ContactRecord terminal,
    TransportKind kind,
    DateTime now,
  ) {
    if (!MeshOwner.isPrivatePathNative ||
        !terminal.routing.privateHolder.reviewedFor(kind)) {
      return false;
    }
    final registry = _transportRegistry;
    final path = registry?.statsFor(terminal.deviceId, kind);
    if (path == null ||
        !path.coolingAt(now) ||
        path.failureStreak == 0 ||
        (_limiters.peek(_snapshot, kind)?.nearLimit ?? true)) {
      return false;
    }
    final ready = _readyPrivatePath(terminal, kind, now);
    if (ready == null) return false;
    final first = ready.proof.members[1];
    return !(registry!.statsFor(first, kind)?.coolingAt(now) ?? false) &&
        !registry.failingToReach(first);
  }

  /// The selected direct path has failed. No challenge or
  /// unconfirmed transport is allowed to hold up normal fallback.
  Future<_DeliveryRoute?> _tryPrivatePath(
    RelayEnvelope request,
    ContactRecord terminal,
    TransportKind kind,
    ContentClass content,
    void Function() requireOrigin,
    void Function() attempted,
  ) async {
    if (!MeshOwner.isPrivatePathNative ||
        !_privatePathPeer(terminal, kind) ||
        _privateRouteMode(terminal, kind) != PrivateHolderMode.relay) {
      return null;
    }
    final me = _requireIdentity();
    final now = _now().toUtc();
    final book = _prunePrivatePaths(now);
    final lease = _readyPrivatePath(terminal, kind, now);
    if (lease == null) {
      unawaited(
        _probePrivatePath(terminal.deviceId, kind).catchError((Object _) {}),
      );
      return null;
    }
    final proof = lease.proof;
    final context = _privatePathContext(proof.members, kind);
    if (context == null) return null;
    final sealed = await request.sealed();
    requireOrigin();
    if (sealed.lazy != null ||
        sealed.kind != 'forward_request' ||
        sealed.recipientDeviceId != terminal.deviceId ||
        sealed.senderDeviceId != me.deviceId ||
        sealed.senderAccountId != me.accountId ||
        sealed.messageId != request.messageId ||
        sealed.conversationId != _crypto.conversationIdFor(terminal.deviceId)) {
      return null;
    }
    final body = jsonEncode(sealed.toJson());
    if (body.length > 96 * 1024) return null;
    final unsigned = proof.next(type: content, sealed: body);
    final signature = await _crypto.signInstallationBytes(
      unsigned.carryBytes(context.scope),
    );
    requireOrigin();
    final packet = proof.next(
      type: content,
      sealed: body,
      signature: signature,
    );
    if (!identical(book, _forwards.paths) ||
        !identical(book.routes[packet.key], lease) ||
        context.action(
              packet,
              me.deviceId,
              lease,
              book.routes.length,
              _now().toUtc(),
              _ForwardBytes.count(packet.toJson()),
            ) !=
            PrivatePathAction.carry) {
      return null;
    }
    lease.state = PrivatePathState.spent;
    attempted();
    final result = await _sendPrivatePacket(
      packet,
      lease,
      packet.members[1],
      beforeHandoff: requireOrigin,
    );
    requireOrigin();
    if (result == null) return null;
    return _DeliveryRoute(
      transportKind: kind,
      path: result.path,
      label: 'via ${terminal.alias} (${result.label})',
      routeKey: 'via:${terminal.deviceId}:${result.routeKey}',
      routeOverride: MessageRoute.viaContact,
    );
  }
}

final class _PrivatePathContext {
  const _PrivatePathContext(
    this.position,
    this.slots,
    this.scope,
    this.live,
    this.originKey,
    this.terminalKey,
  );

  final int position;
  final List<int> slots;
  final String scope;
  final bool Function() live;
  final String originKey;
  final String terminalKey;

  PrivatePathAction action(
    _PrivatePathPacket packet,
    String sender,
    _PrivatePathLease? prior,
    int retained,
    DateTime now,
    int bytes,
  ) {
    final from = packet.members.indexOf(sender);
    if (from < 0 ||
        !live() ||
        (prior != null && (prior.scope != scope || !prior.live()))) {
      return PrivatePathAction.refuse;
    }
    return MeshOwner.privatePath(
      members: slots,
      authorized: slots.fold(0, (mask, slot) => mask | (1 << slot)),
      local: slots[position],
      sender: slots[from],
      carrier: switch (packet.kind) {
        TransportKind.xmpp => SessionCarrier.xmpp,
        TransportKind.matrix => SessionCarrier.matrix,
        TransportKind.deltaChat => SessionCarrier.email,
        _ => throw StateError('Unsupported private path.'),
      },
      phase: packet.phase,
      state: prior?.state ?? PrivatePathState.absent,
      witnesses: packet.challenges.length,
      retained: retained,
      elapsed: now.difference(packet.created),
      bytes: bytes,
    );
  }
}

extension _PrivatePaths on MessengerController {
  /// Only a reviewed route on a live, confirmed pair can opt into this
  /// protocol. Existing direct holders do not advertise by default.
  ({int carriers, bool Function() current})? _privatePathOffer(
    ContactRecord peer,
  ) {
    if (!MeshOwner.isPrivatePathNative || !peer.ownDevice) return null;
    final choice = peer.routing.privateHolder;
    if (!PrivateHolderSettings.supported.any(choice.reviewedFor)) return null;
    final allowed = _forwardPermission(peer);
    if (allowed == null) return null;
    int willing() {
      final live = _contactByDeviceId(peer.deviceId);
      if (live == null || !allowed()) return 0;
      var mask = 0;
      for (final kind in PrivateHolderSettings.supported) {
        if (choice.reviewedFor(kind) &&
            _privateRouteMode(live, kind) != PrivateHolderMode.off) {
          mask |= _PrivateHolderRouting._carrierBit(kind);
        }
      }
      return mask;
    }

    final carriers = willing();
    return carriers == 0
        ? null
        : (carriers: carriers, current: () => willing() == carriers);
  }

  /// Capture before decrypting. A later pairing, a new vault or a
  /// superseding consent cannot receive this response on its behalf.
  void Function(int, DateTime)? _privatePathReceipt(ContactRecord peer) {
    if (!MeshOwner.isPrivatePathNative || !peer.ownDevice) return null;
    final permitted = _forwardPermission(peer);
    final id = peer.deviceId;
    final link = _historyPeerEpochs[id];
    if (link == null || permitted == null) return null;
    final received = _now().toUtc();
    final book = _forwards.paths;
    return (carriers, at) {
      if (!permitted() ||
          !_historyPeerCurrent(id, link) ||
          !identical(book, _forwards.paths)) {
        return;
      }
      final previous = book.hints[id];
      final same =
          previous != null &&
          identical(previous.link.target, link) &&
          identical(previous.choice.target, peer.routing.privateHolder);
      if (same &&
          (at.isBefore(previous.at) ||
              (at == previous.at && carriers & ~previous.carriers != 0))) {
        return;
      }
      if (previous == null && book.hints.length >= maxAccountDevices) {
        book.hints.removeWhere(
          (key, hint) => !_historyPeerCurrent(key, hint.link.target),
        );
        if (book.hints.length >= maxAccountDevices) return;
      }
      book.hints[id] = _PrivatePathHint(
        WeakReference(link),
        WeakReference(peer.routing.privateHolder),
        at,
        received,
        carriers,
      );
      final was = same ? previous.carriers : 0;
      if (!same || was & ~carriers != 0) {
        _retirePrivatePaths(id, keepHint: true);
      }
      if (carriers & ~was == 0) return;
      for (final kind in PrivateHolderSettings.supported) {
        if (carriers & ~was & _PrivateHolderRouting._carrierBit(kind) != 0 &&
            _privateRouteMode(peer, kind) == PrivateHolderMode.relay) {
          _afterProcessing(
            'Private holder offer',
            () => _probePrivatePath(id, kind),
          );
        }
      }
    };
  }

  void _retirePrivatePaths(String id, {bool keepHint = false}) {
    _forwards.paths.retire((member) => member == id, keepHint: keepHint);
  }

  bool _privatePathKnown(ContactRecord peer, TransportKind kind) {
    final hint = _forwards.paths.hints[peer.deviceId];
    if (hint == null ||
        hint.carriers & _PrivateHolderRouting._carrierBit(kind) == 0 ||
        !identical(hint.choice.target, peer.routing.privateHolder) ||
        !_historyPeerCurrent(peer.deviceId, hint.link.target)) {
      return false;
    }
    final age = _now().toUtc().difference(hint.received);
    return !age.isNegative && age < const Duration(hours: 24);
  }

  bool _privatePathPeer(ContactRecord peer, TransportKind kind) =>
      peer.ownDevice &&
      peer.routing.privateHolder.reviewedFor(kind) &&
      peer.featureCapabilities.contains(
        ApplicationCapability.forwardForContactsV1,
      ) &&
      _privatePathKnown(peer, kind) &&
      _privateRouteMode(peer, kind) != PrivateHolderMode.off;

  /// The signature commits to the actual paired keys and certificate
  /// lifetimes, independent of how each member orders its signed list.
  _PrivatePathContext? _privatePathContext(
    List<String> members,
    TransportKind kind,
  ) {
    if (!MeshOwner.isPrivatePathNative ||
        members.length < 3 ||
        members.length > 4 ||
        !PrivateHolderSettings.supported.contains(kind)) {
      return null;
    }
    final me = identity;
    final list = accountDevices;
    final owner = _forwards;
    if (me == null ||
        list == null ||
        !_localHolderConfirmed(me, list) ||
        list.devices.length > maxAccountDevices) {
      return null;
    }
    final position = members.indexOf(me.deviceId);
    if (position < 0 || members.toSet().length != members.length) return null;
    final slots = <int>[];
    final stamps = <Object?>[
      'private-path-scope-v1',
      me.accountId,
      me.accountKeyPublicBase64,
    ];
    final grants = <bool Function()>[];
    for (final id in members) {
      final cert = list.deviceFor(id);
      if (cert == null || list.revoked.containsKey(id)) return null;
      final ordinal = list.devices.indexOf(cert);
      if (ordinal < 0 || ordinal >= 16) return null;
      slots.add(ordinal);
      stamps.add([
        id,
        cert.linkedAt.toUtc().microsecondsSinceEpoch,
        cert.encryptionKeyBase64,
        cert.signingKeyBase64,
      ]);
      if (id == me.deviceId) continue;
      final peer = _contactByDeviceId(id);
      if (peer == null || !_privatePathPeer(peer, kind)) return null;
      if (position == 0 &&
          id == members.last &&
          _privateRouteMode(peer, kind) != PrivateHolderMode.relay) {
        return null;
      }
      final allowed = _forwardPermission(peer);
      if (allowed == null) return null;
      final address = peer.carrierAddress(kind);
      grants.add(() {
        final live = _contactByDeviceId(id);
        return live != null &&
            allowed() &&
            live.carrierAddress(kind) == address &&
            _privatePathPeer(live, kind);
      });
    }
    final turn = _privateCarrierTurn(kind, () => true);
    if (turn == null) return null;
    final session = HolderObservation(turn);
    turn.cancel();
    bool current() {
      if (!identical(owner, _forwards) ||
          !identical(me.accountDeviceList, identity?.accountDeviceList) ||
          !grants.every((live) => live())) {
        return false;
      }
      final pin = _privateCarrierTurn(kind, () => true);
      if (pin == null) return false;
      final matches = session.matches(pin);
      pin.cancel();
      return matches;
    }

    return _PrivatePathContext(
      position,
      slots,
      _historyStamp(stamps),
      current,
      list.deviceFor(members.first)!.signingKeyBase64,
      list.deviceFor(members.last)!.signingKeyBase64,
    );
  }
}

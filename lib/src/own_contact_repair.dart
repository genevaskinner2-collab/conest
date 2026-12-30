part of 'messenger_controller.dart';

// Canary peers can offer repair. The authenticated sibling must separately
// advertise support and both devices must allow contact synchronization.
const _contactTrial = bool.fromEnvironment(
  'CONEST_M33_CONTACT_TRIAL',
  defaultValue: bool.fromEnvironment('CONEST_RAW_CANARY') ||
      String.fromEnvironment('CONEST_BUILD_CHANNEL') == 'canary',
);
const _contactPull = 'contact_pull_v1';
const _contactPage = 'contact_page_v1';

// Match the plaintext outbox boundary. An older batch has no independent
// wire count for each page, so charge one standard envelope per page.
const _linkedPageFraming = '{"events":[]}'.length;
int _linkedPageBytes(Map<String, dynamic> event, String? framed) =>
    framed == null
        ? utf8.encode(jsonEncode(event)).length + _linkedPageFraming
        : utf8.encode(framed).length;

/// The displayed identity and its authority are one decision. A dialog that
/// outlives a reload, a roster change or a revised draft cannot authorize it.
final class ContactIdentityReview {
  ContactIdentityReview._(
    this.contact,
    this.predecessor,
    this._owner,
    this._roster,
    this._evidence,
  );

  final ContactRecord contact;
  final ContactRecord? predecessor;
  final Object _owner;
  final Map<String, Object?>? _roster;
  final String? _evidence;
}

extension OwnContactRepair on MessengerController {
  ContactIdentityReview? reviewContactIdentity(ContactRecord displayed) {
    final owner = _contactApprovalOwner;
    if (_disposed ||
        owner == null ||
        _reviewingContact != null ||
        !displayed.pendingVerification ||
        !identical(displayed, _contactByDeviceId(displayed.deviceId))) {
      return null;
    }
    final prior = displayed.replacesDeviceId;
    return ContactIdentityReview._(
      displayed,
      prior == null ? null : _contactByDeviceId(prior),
      owner,
      identity?.accountDeviceList,
      _snapshot.contactProposals[displayed.deviceId],
    );
  }

  bool _currentContactReview(ContactIdentityReview review) {
    final displayed = review.contact;
    final prior = displayed.replacesDeviceId;
    return !_disposed &&
        identical(review._owner, _contactApprovalOwner) &&
        identical(displayed, _contactByDeviceId(displayed.deviceId)) &&
        identical(review._roster, identity?.accountDeviceList) &&
        identical(review.predecessor, prior == null ? null : _contactByDeviceId(prior)) &&
        review._evidence == _snapshot.contactProposals[displayed.deviceId];
  }

  Future<void> decideContactIdentity(
    ContactIdentityReview review, {
    required bool accept,
  }) async {
    if (_reviewingContact != null || !_currentContactReview(review)) {
      throw StateError('The contact changed. Review it again.');
    }
    await _commitContactDecision(review.contact, accept: accept);
  }

  static const _count = 20;
  // At most five pages in any 24 h, even across a restart. No timer or
  // mailbox success moves the offset. The next status retries a lost page.
  static final _id = RegExp(r'^dev-[0-9a-f]{20}$');
  static final _ticket = RegExp(r'^pull-[0-9a-f]{20}$');
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  static final _hash = RegExp(r'^[0-9a-f]{64}$');
  static const _slots = 4096;

  String? _mutationBinding(String peer) {
    final sibling = _contactByDeviceId(peer);
    if (sibling == null ||
        !sibling.featureCapabilities.contains(
          ApplicationCapability.ownContactMutationV1,
        )) {
      return null;
    }
    final me = identity!;
    final devices = accountDevices;
    final pair = [me.deviceId, peer]..sort();
    final members = <Object?>[me.accountId, me.accountKeyPublicBase64];
    for (final id in pair) {
      final cert = devices?.deviceFor(id);
      if (cert == null) return null;
      members.add([
        id,
        cert.linkedAt.microsecondsSinceEpoch,
        cert.encryptionKeyBase64,
        cert.signingKeyBase64,
      ]);
    }
    return _historyStamp(members);
  }

  String _fingerprint(ContactRecord c) => _historyStamp([
    c.deviceId,
    c.accountId,
    c.pendingVerification ? c.unverifiedPublicKeyBase64 : c.publicKeyBase64,
    c.signingPublicKeyBase64,
  ]);

  // These names live only inside the encrypted vault. A synchronized row
  // with the same device id cannot release an approval for another key.
  String _inboxStamp(ContactRecord peer) {
    final me = identity!;
    return _historyStamp([
      'contact-inbox-v1',
      me.accountId,
      me.deviceId,
      me.accountKeyPublicBase64,
      me.publicKeyBase64,
      me.signingPublicKeyBase64,
      _fingerprint(peer),
      peer.revivedAt?.microsecondsSinceEpoch,
    ]);
  }

  HeldAction _heldAction(
    HeldEnvelope entry,
    InboxReview review,
    String stamp,
    DateTime now,
  ) {
    final key = entry.peerKey;
    final binding = key.isEmpty
        ? InboxBinding.legacy
        : key == 'pending:$stamp'
        ? InboxBinding.draft
        : key == 'approved:$stamp'
        ? InboxBinding.approved
        : InboxBinding.mismatch;
    return ContactCore.held(
      review,
      binding,
      entry.receivedAt.millisecondsSinceEpoch,
      now.millisecondsSinceEpoch,
    );
  }

  List<HeldEnvelope> _approveInbox(
    List<HeldEnvelope> entries,
    ContactRecord peer,
    DateTime now,
  ) {
    if (entries.isEmpty) return entries;
    final stamp = _inboxStamp(peer);
    return [
      for (final entry in entries)
        if (entry.senderDeviceId != peer.deviceId)
          entry
        else if (_heldAction(entry, InboxReview.approving, stamp, now) ==
            HeldAction.seal)
          HeldEnvelope(
            senderDeviceId: entry.senderDeviceId,
            conversationId: entry.conversationId,
            envelopeJson: entry.envelopeJson,
            receivedAt: entry.receivedAt,
            peerKey: 'approved:$stamp',
            lanIngress: entry.lanIngress,
          ),
    ];
  }

  void _resumeContactInbox() {
    final owner = _contactApprovalOwner;
    if (owner == null || _historyInactive ||
        _snapshot.heldUnverifiedEnvelopes.isEmpty) {
      return;
    }
    if (identical(_drainingContactInbox, owner)) {
      _contactInboxChanged = true;
      return;
    }
    _drainingContactInbox = owner;
    _contactInboxTask = _drainContactInbox(owner);
  }

  @visibleForTesting
  Future<void> settleContactInboxForTesting() async {
    await _contactInboxTask;
  }

  Future<void> _drainContactInbox(Object owner) async {
    bool current() => !_historyInactive && identical(owner, _contactApprovalOwner);
    try {
      do {
        _contactInboxChanged = false;
        // Allow unlock and peer startup to finish before doing inbox work.
        await Future<void>.delayed(Duration.zero);
        if (!current()) return;
        final batch = _snapshot.heldUnverifiedEnvelopes;
        final completed = Set<HeldEnvelope>.identity();
        final stamps = Map<ContactRecord, String>.identity();
        var live = batch;
        var membership = Set<HeldEnvelope>.identity()..addAll(live);
        for (final entry in batch) {
          if (!current()) return;
          if (!identical(live, _snapshot.heldUnverifiedEnvelopes)) {
            live = _snapshot.heldUnverifiedEnvelopes;
            membership = Set<HeldEnvelope>.identity()..addAll(live);
          }
          if (!membership.contains(entry)) continue;
          final peer = _indexedContactByDeviceId(entry.senderDeviceId);
          if (peer == null || peer.isArchived || peer.isHiddenDevice ||
              peer.accountKeysDiffer ||
              _snapshot.contactRemovalTombstones.containsKey(entry.senderDeviceId)) {
            completed.add(entry);
            continue;
          }
          final review = peer.pendingVerification
              ? InboxReview.pending
              : peer.canComposeOutbound && peer.publicKeyBase64.isNotEmpty
              ? InboxReview.active
              : InboxReview.unavailable;
          final stamp = stamps.putIfAbsent(peer, () => _inboxStamp(peer));
          final action = _heldAction(entry, review, stamp, _now().toUtc());
          if (action == HeldAction.hold) continue;
          if (action != HeldAction.replay ||
              entry.envelopeJson.length > 384 * 1024) {
            completed.add(entry);
            continue;
          }
          final RelayEnvelope envelope;
          try {
            envelope = RelayEnvelope.fromJson(
              jsonDecode(entry.envelopeJson) as Map<String, dynamic>,
            );
          } catch (_) {
            completed.add(entry);
            continue;
          }
          if (envelope.senderDeviceId != peer.deviceId ||
              envelope.senderAccountId != peer.accountId ||
              envelope.recipientDeviceId != identity?.deviceId ||
              envelope.conversationId != entry.conversationId) {
            completed.add(entry);
            continue;
          }
          if (!current()) return;
          if (_inFlightEnvelopeIds.contains(envelope.messageId)) {
            // The dispatch that owns this id wakes replay when it finishes.
            // Recheck the approved binding then, even on a failed delivery.
            _waitingContactInbox.add(envelope.messageId);
            continue;
          }
          try {
            // The approved copy stays in every intervening save. A crash
            // after delivery re-enters normal authenticated deduplication.
            await _processEnvelopes(
              [envelope],
              ingressKind: entry.lanIngress
                  ? PeerRouteKind.lan
                  : PeerRouteKind.relay,
              route: entry.lanIngress ? MessageRoute.lanDirect : null,
              failOnProcessingError: true,
            );
            completed.add(entry);
          } catch (_) {
            // Keep this copy until a later restart or its original expiry.
            // One failure cannot prevent unrelated deliveries.
          }
        }
        if (!current()) return;
        if (completed.isNotEmpty) {
          final remaining = _snapshot.heldUnverifiedEnvelopes
              .where((entry) => !completed.contains(entry))
              .toList(growable: false);
          if (remaining.length != _snapshot.heldUnverifiedEnvelopes.length) {
            _snapshot = _snapshot.copyWith(heldUnverifiedEnvelopes: remaining);
            await _saveSnapshotSilently();
          }
        }
      } while (current() && _contactInboxChanged);
    } catch (_) {
      if (current()) recordError('vault', 'Could not finish contact inbox recovery.');
    } finally {
      if (identical(owner, _drainingContactInbox)) {
        _drainingContactInbox = null;
        _contactInboxTask = null;
      }
    }
  }

  // A local decision retires the draft's editing authority in the same
  // encrypted write. Retain withdrawals, including after a restart.
  Map<String, String>? _retireContactDrafts(
    VaultSnapshot source,
    Iterable<String> ids,
  ) {
    Map<String, String>? next;
    for (final id in ids) {
      final proof = source.contactProposals[id];
      if (proof != null && !proof.startsWith('-')) {
        (next ??= Map.of(source.contactProposals)).remove(id);
      }
    }
    return next;
  }

  String? _removalFingerprint(ContactRecord c) {
    if (!_contactTrial ||
        identity?.connectivity.ownDeviceSync.allows(SyncCategory.contacts) !=
            true ||
        c.isHiddenDevice ||
        c.isArchived ||
        c.accountKeysDiffer ||
        !_id.hasMatch(c.deviceId) ||
        c.signingPublicKeyBase64?.length != 44 ||
        (!c.canSendOutbound &&
            !_snapshot.contactProposals.containsKey(c.deviceId))) {
      return null;
    }
    return _fingerprint(c);
  }

  // Bind the original draft to its authenticated source. A local change,
  // even a label or routing edit, turns the draft into protected local data.
  String _evidence(String peer, String binding, ContactRecord c) =>
      '$peer/$binding/${_historyStamp([c.toJson()])}';

  ProposalState _classify(
    String peer,
    String? binding,
    String id,
    String fingerprint,
    ContactRecord? local, {
    required bool invited,
    required bool ownAccount,
    required Map<String, String> sources,
  }) {
    final evidence = _snapshot.contactProposals[id];
    final source = evidence?.length == 154 ? evidence!.substring(0, 24) : null;
    final original = source == null || binding == null
        ? null
        : source == peer ? binding : _mutationBinding(source);
    final same = original != null && local != null && _fingerprint(local) == fingerprint;
    final unedited = same && _evidence(source!, original, local) == evidence;
    final authorized = unedited && (source == peer || _repairAllowed(source));
    if (authorized && source != peer) sources[source] = original;
    return ContactCore.source(
      present: local != null,
      pending: local?.pendingVerification == true,
      archived: local?.isArchived == true,
      conflictingKeys: local?.accountKeysDiffer == true,
      hidden: local?.isHiddenDevice == true,
      trustedKey: local?.publicKeyBase64.isNotEmpty == true,
      replacement: local?.replacesDeviceId != null,
      verified: local?.transportIdentityVerifiedAt != null,
      accountDevice: ownAccount ||
          id == identity?.deviceId ||
          accountDevices?.deviceFor(id) != null,
      removed: _snapshot.contactRemovalTombstones.containsKey(id),
      withdrawn: evidence?.startsWith('-') == true,
      invited: invited,
      sameIdentity: same,
      unedited: unedited,
      authorized: authorized,
      sourceOrder: source == null ? 0 : peer.compareTo(source),
    );
  }

  // The wire stamp already covers the terminal bit. An unchanged reply
  // has no rows to recompute it from, so retain that bit with the digest
  // inside the vault. Older bare digests cause one full page refresh.
  static final _pageProof = RegExp(r'^[01][0-9a-f]{64}$');

  ({String stamp, bool end})? _knownPage(Map<String, dynamic> state, int offset) {
    final pages = state['pages'];
    final value = pages is Map ? pages['$offset'] : null;
    if (value is! String || !_pageProof.hasMatch(value)) return null;
    return (stamp: value.substring(1), end: value.startsWith('1'));
  }

  void _advertiseOwnCapabilities(ContactRecord peer) {
    if (!conestActive ||
        !peer.ownDevice ||
        _historyOwner(peer.deviceId, account: identity?.accountId) == null) {
      return;
    }
    unawaited(_sendReciprocalContactExchange(
      peer,
      recipientKnowsIdentity: true,
      requestPeerCapabilities: true,
    ).catchError((Object _) => false));
  }

  // Pair capabilities are carried by the same authenticated structured
  // profile that sets or clears the Matrix address on every exchange.
  // Its bounded timestamp is already persisted across roster changes.
  SiblingProtocols _siblingProtocols(
    ContactRecord current,
    ContactRecord incoming,
    DateTime at,
  ) {
    int flags(ContactRecord contact) {
      final caps = contact.featureCapabilities;
      return (caps.contains(ApplicationCapability.ownContactRepairV1)
              ? ContactCore.repair : 0) |
          (caps.contains(ApplicationCapability.ownContactMutationV1)
              ? ContactCore.mutations : 0) |
          (caps.contains(ApplicationCapability.ownHistoryRequestV1)
              ? ContactCore.history : 0) |
          (caps.contains(ApplicationCapability.ownHistoryWindowV1)
              ? ContactCore.window : 0);
    }
    final prior = current.matrixAddressAt;
    return ContactCore.protocolsWithWindow(
      flags(current),
      flags(incoming),
      prior == null ? 1 : at.compareTo(prior),
    );
  }

  ContactRecord _withSiblingProtocols(ContactRecord incoming, int mask) {
    final caps = incoming.featureCapabilities;
    const private = {
      ApplicationCapability.ownContactRepairV1: ContactCore.repair,
      ApplicationCapability.ownContactMutationV1: ContactCore.mutations,
      ApplicationCapability.ownHistoryRequestV1: ContactCore.history,
      ApplicationCapability.ownHistoryWindowV1: ContactCore.window,
    };
    if (private.entries.every((e) => caps.contains(e.key) == (e.value & mask != 0))) {
      return incoming;
    }
    return incoming.copyWith(featureCapabilities: [
      for (final cap in caps)
        if (!private.containsKey(cap)) cap,
      for (final entry in private.entries)
        if (entry.value & mask != 0) entry.key,
    ]);
  }

  // The reconnect comparison runs before the authenticated profile is
  // merged. A newly negotiated contact repair would otherwise have to wait
  // for another reconnect. Let our reciprocal profile go out first.
  Future<void> Function()? _firstContactPull(
    ContactRecord prior,
    SiblingProtocols? update,
  ) {
    if (!_contactTrial ||
        update == null ||
        update.accepted & ContactCore.repair == 0 ||
        (prior.featureCapabilityVersion >= 1 &&
            prior.featureCapabilities.contains(
              ApplicationCapability.ownContactRepairV1,
            ))) {
      return null;
    }
    final peer = prior.deviceId;
    final owner = _contactApprovalOwner;
    final scope = _historyScope(peer);
    if (owner == null ||
        scope == null ||
        !conestActive ||
        !_repairAllowed(peer) ||
        !identical(owner, _contactApprovalOwner) ||
        (_contactStarts.length >= maxAccountDevices &&
            !_contactStarts.containsKey(peer))) {
      return null;
    }
    final turn = _contactStarts[peer] = Object();
    bool current() =>
        identical(_contactStarts[peer], turn) &&
        identical(owner, _contactApprovalOwner) &&
        _historyScope(peer) == scope;
    return () async {
      if (!current()) return;
      try {
        await _pullContacts(peer, due: current);
      } finally {
        if (identical(_contactStarts[peer], turn)) _contactStarts.remove(peer);
      }
    };
  }

  void _retireSiblingProtocols(String peer, SiblingProtocols update) {
    if (update.retireRepair) _retireContactRepairs(peer);
    if (!_historyIdTrial || !update.retireHistory) return;
    _retireHistoryRequests(peer: peer);
    _withdrawSyncControls((entry) {
      if (entry.kind != PendingAckKind.accountSync ||
          entry.targetDeviceId != peer ||
          !(entry.payload?.plaintext.contains('"history_') ?? false)) {
        return false;
      }
      final type = MessengerController._queuedSyncEvent(entry)?['type'];
      return type == 'history_req' || type == 'history_wait' || type == 'history_page';
    });
  }

  // Withdrawing permission retires requests and replies, including those
  // kept for replay after a session reset. Keep the durable rate debits.
  void _retireContactRepairs([String? peer]) {
    _cancelContactWakes(peer);
    final prior = _snapshot.contactRepair;
    if (prior.isNotEmpty && (peer == null || prior.containsKey(peer))) {
      _snapshot = _snapshot.copyWith(contactRepair: {
        for (final entry in prior.entries)
          entry.key: peer != null && peer != entry.key
              ? entry.value
              : {
                  for (final key in ['scope', 'requestAt', 'sentAt', 'receivedAt'])
                    if (entry.value.containsKey(key)) key: entry.value[key],
                  'offset': 0,
                },
      });
    }
    _withdrawSyncControls((entry) {
      if (entry.kind != PendingAckKind.accountSync ||
          (peer != null && entry.targetDeviceId != peer) ||
          !(entry.payload?.plaintext.contains('"contact_') ?? false)) {
        return false;
      }
      final type = MessengerController._queuedSyncEvent(entry)?['type'];
      return type == _contactPull || type == _contactPage;
    });
  }

  bool _offerContactTrial(ContactRecord c) =>
      _contactTrial &&
      c.ownDevice &&
      identity?.connectivity.ownDeviceSync.allows(SyncCategory.contacts) ==
          true &&
      !isOwnDeviceUnconfirmed(c);

  bool _repairAllowed(String peer) {
    if (!_contactTrial ||
        _historyInactive ||
        _contactApprovalOwner == null ||
        !_historySyncPermission.allowed) {
      return false;
    }
    final c = _contactByDeviceId(peer);
    return c != null &&
        c.featureCapabilityVersion >= 1 &&
        c.featureCapabilities.contains(
          ApplicationCapability.ownContactRepairV1,
        ) &&
        _offerContactTrial(c) &&
        _historyOwner(peer, account: identity?.accountId) != null;
  }

  Map<String, dynamic> _repairState(String peer, String scope) {
    final prior = _snapshot.contactRepair[peer];
    if (prior != null && prior['scope'] == scope) return prior;
    // Preference changes invalidate tickets, never the existing rate debit.
    return {
      'scope': scope,
      'offset': 0,
      if (prior != null)
        for (final name in ['requestAt', 'sentAt', 'receivedAt'])
          if (prior.containsKey(name)) name: prior[name],
    };
  }

  Map<String, Map<String, dynamic>> _repairStates(
    VaultSnapshot source,
    String peer,
    Map<String, dynamic> next,
  ) => {
    for (final entry in source.contactRepair.entries.take(maxAccountDevices))
      if (accountDevices?.deviceFor(entry.key) != null)
        entry.key: entry.value,
    peer: next,
  };

  // A sibling may ask us for a page while our own pull is being saved.
  // Match only the reservation being used. The opposite direction has
  // separate tickets and debits in the same encrypted peer record.
  bool _sameRepairTurn(
    Map<String, dynamic>? live,
    Map<String, dynamic> expected, {
    bool serving = false,
  }) {
    if (live == null || live['scope'] != expected['scope']) return false;
    if (serving) {
      return live['response'] == expected['response'] &&
          live['sentAt'] == expected['sentAt'] &&
          live['responseOffset'] == expected['responseOffset'] &&
          live['responseBinding'] == expected['responseBinding'];
    }
    return live['ticket'] == expected['ticket'] &&
        live['replacement'] == expected['replacement'] &&
        live['requestAt'] == expected['requestAt'] &&
        live['receivedAt'] == expected['receivedAt'] &&
        live['offset'] == expected['offset'] &&
        live['binding'] == expected['binding'] &&
        identical(live['pages'], expected['pages']);
  }

  // Reserve the outgoing turn before another caller can offer it. Nothing
  // is sent until the debit is durable and still belongs to this link.
  Future<bool> _reserveContactTurn(
    String peer,
    Map<String, dynamic> prior,
    Map<String, dynamic> next, {
    bool serving = false,
  }) async {
    final owner = _contactApprovalOwner;
    final scope = _historyScope(peer);
    if (!conestActive || owner == null || scope == null || scope != next['scope']) return false;
    final live = _repairState(peer, scope);
    if (!_sameRepairTurn(live, prior, serving: serving)) return false;
    final states = _repairStates(_snapshot, peer, next);
    if (states.length > maxAccountDevices) return false;
    _snapshot = _snapshot.copyWith(contactRepair: states);
    try {
      await _saveSnapshotSilently(notify: false);
    } catch (_) {
      if (identical(owner, _contactApprovalOwner) &&
          identical(_snapshot.contactRepair[peer], next)) {
        _snapshot = _snapshot.copyWith(
          contactRepair: {..._snapshot.contactRepair, peer: prior},
        );
      }
      rethrow;
    }
    return _repairAllowed(peer) &&
        conestActive &&
        identical(owner, _contactApprovalOwner) &&
        next['scope'] == _historyScope(peer) &&
        _sameRepairTurn(_snapshot.contactRepair[peer], next, serving: serving);
  }

  void _cancelContactWakes([String? peer]) {
    if (peer != null) {
      _contactStarts.remove(peer);
      _contactWakes.remove(peer)?.cancel();
      return;
    }
    _contactStarts.clear();
    for (final timer in _contactWakes.values) {
      timer.cancel();
    }
    _contactWakes.clear();
  }

  // A quiet link may have no further status event. Resume only a partial
  // repair or a lost ticket. A completed page at offset zero stays idle.
  ({int request, int? receipt, int offset, String scope, String? binding,
      String? ticket})? _partialRepair(String peer) {
    final state = _snapshot.contactRepair[peer];
    final offset = state?['offset'];
    if (state == null || offset is! int || offset < 0 ||
        state.containsKey('replacement') ||
        !conestActive || !_repairAllowed(peer)) {
      return null;
    }
    final scope = state['scope'];
    final request = state['requestAt'];
    final receipt = state['receivedAt'];
    final binding = state['binding'];
    final ticket = state['ticket'];
    if (scope is! String || scope != _historyScope(peer) ||
        request is! int ||
        (offset == 0 && ticket == null) ||
        (receipt is! int && (offset != 0 || state.containsKey('receivedAt'))) ||
        binding != _mutationBinding(peer) ||
        (ticket != null && !_validTicket(ticket))) {
      return null;
    }
    return (
      request: request,
      receipt: receipt as int?,
      offset: offset,
      scope: scope,
      binding: binding as String?,
      ticket: ticket as String?,
    );
  }

  void _refreshContactWakes({bool restored = false}) {
    if (!_contactTrial ||
        (_contactWakes.isEmpty &&
            _contactStarts.isEmpty &&
            _snapshot.contactRepair.isEmpty)) {
      return;
    }
    if (!conestActive || _historyInactive || _contactApprovalOwner == null ||
        !_syncContactsAllowed || !_historySyncPermission.allowed) {
      _cancelContactWakes();
      return;
    }
    for (final peer in _contactWakes.keys.toList(growable: false)) {
      if (_partialRepair(peer) == null) _cancelContactWakes(peer);
    }
    for (final peer in _snapshot.contactRepair.keys.take(maxAccountDevices)) {
      if (!_contactWakes.containsKey(peer)) {
        _armContactWake(peer, allowPending: restored);
      }
    }
  }

  void _armContactWake(String peer, {bool allowPending = false, int? sampled}) {
    final profile = _contactApprovalOwner;
    if (profile == null || _contactWakes.length >= maxAccountDevices ||
        _contactWakes.containsKey(peer)) {
      return;
    }
    final page = _partialRepair(peer);
    // A successful outbox handoff does not guarantee a reply. Only the
    // issuing turn or its restored journal may arm a replacement.
    if (page == null || (page.ticket != null && !allowPending)) return;
    Duration? delay(int now) => ContactCore.wake(
      now: now,
      request: page.request,
      receipt: page.receipt,
      offset: page.offset,
      pending: page.ticket != null,
      mutations: page.binding != null,
    );
    bool current() => identical(profile, _contactApprovalOwner) &&
        _partialRepair(peer) == page &&
        identical(profile, _contactApprovalOwner);
    final wait = delay(sampled ?? _now().millisecondsSinceEpoch);
    if (wait == null || !current()) return;
    late final Timer timer;
    timer = (contactWakeTimerForTesting ?? Timer.new)(wait, () {
      if (!identical(_contactWakes[peer], timer)) return;
      _contactWakes.remove(peer);
      final now = _now().millisecondsSinceEpoch;
      if (!current()) return;
      final remaining = delay(now);
      if (remaining == Duration.zero) {
        // The normal pull path rechecks permissions and persists a new
        // ticket before sending. The timer only decides when to try.
        unawaited(_pullContacts(peer, due: current).catchError((Object _) {}));
      } else if (remaining != null) {
        _armContactWake(peer, allowPending: true, sampled: now);
      }
    });
    if (!current() || _contactWakes.containsKey(peer)) {
      timer.cancel();
      return;
    }
    _contactWakes[peer] = timer;
  }

  Future<void> _pullContacts(String peer, {bool Function()? due}) async {
    if (!conestActive || !_repairAllowed(peer)) return;
    final scope = _historyScope(peer);
    if (scope == null) return;
    final owner = _contactApprovalOwner;
    final now = _now().millisecondsSinceEpoch;
    if (!identical(owner, _contactApprovalOwner) || due?.call() == false) return;
    final state = _repairState(peer, scope);
    final binding = _mutationBinding(peer);
    final offset = ContactCore.cursor(
      ContactTurn.pull,
      now,
      state['requestAt'],
      state['receivedAt'],
      state['offset'],
      binding != null,
    );
    if (offset == null) return;
    final ticket = _randomId('pull');
    final next = {
      ...state,
      // Once per lost page, including across restart. A new status
      // event can still request a normal turn after the existing debit.
      if (state['ticket'] != null) 'replacement': true,
      'requestAt': now,
      'ticket': ticket,
      'offset': offset,
      'binding': binding,
    };
    final known = binding == null ? null : _knownPage(state, offset)?.stamp;
    if (!await _reserveContactTurn(peer, state, next)) return;
    _cancelContactWakes(peer);
    _syncToOwnDevices({
      'type': _contactPull,
      'binding': ?binding,
      'known': ?known,
      'to': peer,
      'ticket': ticket,
      'offset': offset,
      'scope': scope,
    }, only: peer);
    if (identical(owner, _contactApprovalOwner) &&
        _sameRepairTurn(_snapshot.contactRepair[peer], next)) {
      _armContactWake(peer, allowPending: true, sampled: now);
    }
  }

  // A legacy contact may contain fields the wire format does not admit.
  // Never send a page that would make the receiver reject every other row.
  static bool _repairText(Object? value, int limit) =>
      value is String &&
      value.isNotEmpty &&
      value.length <= limit &&
      !_control.hasMatch(value);

  static bool _repairKey(Object? value) {
    if (value is! String || value.length != 44) return false;
    try {
      return base64Decode(value).length == 32;
    } on FormatException {
      return false;
    }
  }

  // The vault owns an immutable removal map. Its replacement invalidates
  // this index even if the new map has exactly the same number of records.
  // Never cache private refusal contents or a reference to a prior vault.
  static final _withdrawalIds = Expando<List<String>>();

  static List<String> _visibleWithdrawals(Map<String, ContactRemovalTombstone> source) {
    if (source.isEmpty) return const [];
    final prior = _withdrawalIds[source];
    if (prior != null) return prior;
    final visible = <String>[];
    for (final entry in source.entries) {
      final marker = entry.value;
      final proof = marker.repairFingerprint;
      if (proof == null ||
          entry.key != marker.deviceId ||
          !_id.hasMatch(entry.key) ||
          !_hash.hasMatch(proof)) {
        continue;
      }
      visible.add(entry.key);
      if (visible.length == 2 * _slots) break;
    }
    return _withdrawalIds[source] = visible;
  }

  ({List<Map<String, Object?>> items, bool end}) _projectContacts(
    int offset,
    bool mutations,
  ) {
    final contacts = _snapshot.contacts;
    final removals = _snapshot.contactRemovalTombstones;
    final withdrawals = mutations && offset + _count >= min(contacts.length, _slots)
        ? _visibleWithdrawals(removals)
        : null;
    final page = ContactCore.project(
      offset, contacts.length, mutations, withdrawals: withdrawals?.length,
    );
    final rows = <Map<String, Object?>>[];
    for (var i = offset; i < offset + page.live; i++) {
      final c = contacts[i];
      if (!MessengerController._historyContactEligible(c) ||
          !c.canSendOutbound ||
          c.accountKeysDiffer ||
          !_id.hasMatch(c.deviceId) ||
          !_repairText(c.accountId, 160) ||
          !_repairText(c.alias, 128) ||
          !_repairText(c.displayName, 128) ||
          !_repairKey(c.publicKeyBase64) ||
          !_repairKey(c.signingPublicKeyBase64)) {
        continue;
      }
      rows.add({
        'id': c.deviceId,
        'account': c.accountId,
        'alias': c.alias,
        'name': c.displayName,
        'key': c.publicKeyBase64,
        'signing': c.signingPublicKeyBase64,
      });
    }
    // Keep live positions stable. Only eligible withdrawals use the
    // negotiated suffix, including spare positions beyond the first 4096.
    for (var i = page.skip; i < page.skip + page.take; i++) {
      final id = withdrawals![i];
      final mark = removals[id]!.repairFingerprint!;
      rows.add({'id': id, 'withdraw': mark});
    }
    return (items: rows, end: page.terminal!);
  }

  static bool _validTicket(Object? ticket) =>
      ticket is String && ticket.length == 25 && _ticket.hasMatch(ticket);

  // Also runs on retry and immediately before handing off an old envelope.
  bool _currentRepair(Map<String, Object?> event) {
    final peer = event['to'];
    final offset = event['offset'];
    if (peer is! String ||
        !_validTicket(event['ticket']) ||
        !_repairAllowed(peer) ||
        offset is! int ||
        offset < 0 ||
        offset >= 2 * _slots) {
      return false;
    }
    final scope = _historyScope(peer);
    if (scope == null || scope != event['scope']) return false;
    final owner = _contactApprovalOwner;
    final now = _now().millisecondsSinceEpoch;
    if (!conestActive ||
        !identical(owner, _contactApprovalOwner) ||
        scope != _historyScope(peer)) {
      return false;
    }
    final state = _repairState(peer, scope);
    final pull = event['type'] == _contactPull;
    final binding = event['binding'];
    if (binding != null && binding != _mutationBinding(peer)) return false;
    if (state[pull ? 'ticket' : 'response'] != event['ticket']) return false;
    // Older response journals had no explicit range. Their original
    // projection and receipt still have to match below.
    final legacy = !pull && !state.containsKey('responseOffset') &&
        !state.containsKey('responseBinding');
    if (!legacy && binding != state[pull ? 'binding' : 'responseBinding']) return false;
    if (ContactCore.finish(
          now: now,
          debit: state[pull ? 'requestAt' : 'sentAt'],
          offset: offset,
          reserved: legacy ? offset : state[pull ? 'offset' : 'responseOffset'],
          mutations: binding != null,
        ) == null) {
      return false;
    }
    if (pull) {
      final known = event['known'];
      return known == null ||
          (binding != null && known == _knownPage(state, offset)?.stamp);
    }
    final same = event['same'];
    final rows = event['items'];
    if (rows is! List ||
        rows.length > _count ||
        (same != null && (same != true || binding == null || rows.isNotEmpty))) {
      return false;
    }
    final (:items, :end) = _projectContacts(offset, binding != null);
    return end == event['end'] &&
        (binding == null ||
            event['stamp'] == _historyStamp([binding, offset, end, items])) &&
        (event['same'] == true ||
            jsonEncode(items) == jsonEncode(event['items']));
  }

  Future<void> _receiveContactRepair(
    String peer,
    Map<String, dynamic> event,
    bool Function() current, {
    String? framed,
  }) async {
    if (!conestActive || !_repairAllowed(peer) || event['to'] != identity?.deviceId) return;
    final offset = event['offset'];
    final ticket = event['ticket'];
    final tag = event['binding'];
    if (tag != null && (tag is! String || tag != _mutationBinding(peer))) {
      return;
    }
    final binding = tag as String?;
    final scope = _historyScope(peer);
    if (offset is! int ||
        offset < 0 ||
        offset >= (binding == null ? _slots : 2 * _slots) ||
        offset % _count != 0 ||
        !_validTicket(ticket) ||
        scope == null) {
      return;
    }
    final now = _now().toUtc();
    final ms = now.millisecondsSinceEpoch;
    if (!conestActive || !current()) return;
    final state = _repairState(peer, scope);
    if (event['type'] == _contactPull) {
      if (ContactCore.cursor(
            ContactTurn.serve, ms, state['sentAt'], null, offset, binding != null,
          ) == null) {
        return;
      }
      final next = {
        ...state,
        'response': ticket,
        'sentAt': ms,
        'responseOffset': offset,
        'responseBinding': binding,
      };
      if (!await _reserveContactTurn(peer, state, next, serving: true) || !current()) return;
      if (binding != null && binding != _mutationBinding(peer)) return;
      final (:items, :end) = _projectContacts(offset, binding != null);
      final stamp = binding == null
          ? null
          : _historyStamp([binding, offset, end, items]);
      final same = stamp != null && event['known'] == stamp;
      _syncToOwnDevices({
        'type': _contactPage,
        'ticket': ticket,
        'to': peer,
        'offset': offset,
        'scope': scope,
        'binding': ?binding,
        'stamp': ?stamp,
        if (same) 'same': true,
        'items': same ? const [] : items,
        'end': end,
      }, only: peer);
      return;
    }
    final requestAt = state['requestAt'];
    if (binding != state['binding'] ||
        state['ticket'] != ticket ||
        state['offset'] != offset ||
        ContactCore.cursor(
          ContactTurn.accept,
          ms,
          requestAt,
          state['receivedAt'],
          offset,
          binding != null,
        ) == null) {
      return;
    }
    // Match the history boundary. A stale ticket pays nothing. All bytes
    // of an authenticated answer to a live pull count, even if its rows or
    // receipt are invalid. Do not spend the ticket until the page commits.
    final owner = _contactApprovalOwner;
    final sender = _contactByDeviceId(peer);
    if (sender == null ||
        scope != _historyScope(peer) ||
        !_recordReceivedPage(sender, _linkedPageBytes(event, framed)) ||
        !current() ||
        !conestActive ||
        !identical(owner, _contactApprovalOwner) ||
        !_sameRepairTurn(_snapshot.contactRepair[peer], state)) {
      return;
    }
    final rows = event['items'];
    if (rows is! List || rows.length > _count || event['end'] is! bool) return;
    final me = identity!;
    final held = _snapshot.contacts;
    final removals = _snapshot.contactRemovalTombstones;
    final drafts = _snapshot.contactProposals;
    final stamp = event['stamp'];
    if (stamp != null && (stamp is! String || !_hash.hasMatch(stamp))) return;
    if (event['same'] != null && event['same'] is! bool) return;
    final same = event['same'] == true;
    final proof = same ? _knownPage(state, offset) : null;
    final end = event['end'] as bool;
    if (!ContactCore.receipt(
      offset: offset,
      count: rows.length,
      mutations: binding != null,
      stamped: stamp != null,
      same: same,
      end: end,
      rememberedEnd: stamp == proof?.stamp ? proof?.end : null,
    )) {
      return;
    }
    if (held.length > _slots || drafts.length > _slots) return;
    final ids = <String>{};
    final requests = _snapshot.pendingContactRequests;
    final pending = requests.isEmpty
        ? const <String>{}
        : {for (final request in requests) request.senderDeviceId};
    var retryPage = false;
    final classifications = <ProposalState>[];
    final sources = <String, String>{};
    final prior = <ContactRecord?>[];
    var withdrawn = 0;
    var recorded = 0;
    for (final item in rows) {
      if (item is! Map) return;
      final id = item['id'];
      if (id is! String ||
          id.length != 24 ||
          !_id.hasMatch(id) ||
          !ids.add(id)) {
        return;
      }
      final local = _indexedContactByDeviceId(id);
      if (binding != null && drafts.containsKey(id)) {
        recorded |= 1 << classifications.length;
      }
      prior.add(local);
      // A pending invitation has its own local accept/reject flow. Do not
      // let a repair draft take its place or retire it with a withdrawal.
      final invited = pending.contains(id);
      if (invited) retryPage = true;
      final mark = item['withdraw'];
      if (mark != null) {
        if (binding == null ||
            item.length != 2 ||
            mark is! String ||
            !_hash.hasMatch(mark)) {
          return;
        }
        withdrawn |= 1 << classifications.length;
        classifications.add(
          _classify(
            peer,
            binding,
            id,
            mark,
            local,
            invited: invited,
            ownAccount: false,
            sources: sources,
          ),
        );
        continue;
      }
      final account = item['account'];
      final key = item['key'];
      final signing = item['signing'];
      if (item.length != 6 ||
          !_repairText(account, 160) ||
          !_repairText(item['name'], 128) ||
          !_repairText(item['alias'], 128) ||
          !_repairKey(key) ||
          !_repairKey(signing)) {
        return;
      }
      classifications.add(
        _classify(
          peer,
          binding,
          id,
          _historyStamp([id, account, key, signing]),
          local,
          invited: invited,
          ownAccount: account == me.accountId,
          sources: sources,
        ),
      );
    }
    // Validate every row before re-encoding the page for a receipt.
    if (binding != null &&
        !same &&
        stamp != _historyStamp([binding, offset, end, rows])) {
      return;
    }
    if (!current() || !conestActive || !identical(owner, _contactApprovalOwner)) return;
    final decisions = ContactCore.decide(
      classifications,
      withdrawn,
      _slots - held.length,
      evidenceRoom: binding == null ? _slots : _slots - drafts.length,
      recorded: recorded,
    );
    final changes = <String, ContactRecord?>{};
    final observed = <String, ContactRecord?>{};
    Map<String, String>? evidence;
    for (var i = 0; i < decisions.length; i++) {
      final decision = decisions[i];
      if (decision == ProposalAction.keep) {
        if (classifications[i] == ProposalState.vacant) retryPage = true;
        continue;
      }
      final item = rows[i] as Map;
      final id = item['id'] as String;
      // Preserve the original references while safety numbers are derived.
      observed[id] = prior[i];
      if (decision == ProposalAction.withdraw ||
          decision == ProposalAction.remember) {
        if (decision == ProposalAction.withdraw) changes[id] = null;
        (evidence ??= Map.of(drafts))[id] = '-${item['withdraw']}';
        continue;
      }
      final ContactRecord proposal;
      if (decision == ProposalAction.revise) {
        final current = prior[i]!;
        proposal = current.copyWith(
          alias: item['alias'] as String,
          displayName: item['name'] as String,
        );
      } else {
        final key = item['key'] as String;
        final safety = await _crypto.deriveSafetyNumber([
          base64Decode(me.publicKeyBase64),
          base64Decode(key),
        ]);
        if (!current()) return;
        proposal = ContactRecord(
          deviceId: id,
          accountId: item['account'] as String,
          alias: item['alias'] as String,
          displayName: item['name'] as String,
          bio: '',
          relayCapable: false,
          publicKeyBase64: '',
          unverifiedPublicKeyBase64: key,
          signingPublicKeyBase64: item['signing'] as String,
          routeHints: const [],
          pendingVerification: true,
          safetyNumber: safety,
          trustedAt: now,
        );
      }
      if (binding != null) {
        final proof = _evidence(peer, binding, proposal);
        if (decision == ProposalAction.revise && drafts[id] == proof) continue;
        (evidence ??= Map.of(drafts))[id] = proof;
      }
      changes[id] = proposal;
    }
    if ((evidence?.length ?? 0) > _slots) return;
    final removing = {
      for (final row in changes.entries)
        if (row.value == null) row.key,
    };
    final adding = {
      for (final row in changes.entries)
        if (observed[row.key] == null && row.value != null) row.key,
    };
    final progress = ContactCore.finish(
      now: ms,
      debit: requestAt,
      received: state['receivedAt'],
      offset: offset,
      reserved: state['offset'],
      mutations: binding != null,
      end: end,
      deferred: retryPage,
    );
    if (progress == null) return;
    final updates = {
      if (binding != null)
        'pages': {
          if (state['pages'] case final Map pages)
            for (final e in pages.entries.take(410))
              if (e.key is String &&
                  e.key != '$offset' &&
                  (e.key as String).length <= 4 &&
                  e.value is String &&
                  _pageProof.hasMatch(e.value as String))
                e.key as String: e.value as String,
          // Revisit deferred rows when space opens up or an invitation
          // expires. A receipt would suppress that page indefinitely.
          if (progress.remember) '$offset': '${end ? 1 : 0}$stamp',
        },
      'receivedAt': ms,
      'offset': progress.offset,
    };
    bool authorized() {
      if (!identical(owner, _contactApprovalOwner) ||
          !current() ||
          !_repairAllowed(peer) ||
          _historyScope(peer) != scope ||
          (binding != null && _mutationBinding(peer) != binding) ||
          !identical(drafts, _snapshot.contactProposals) ||
          (!identical(requests, _snapshot.pendingContactRequests) &&
              _snapshot.pendingContactRequests.any(
                (r) => changes.containsKey(r.senderDeviceId),
              )) ||
          !identical(removals, _snapshot.contactRemovalTombstones) ||
          !_sameRepairTurn(_snapshot.contactRepair[peer], state) ||
          _snapshot.contacts.length + adding.length > _slots) {
        return false;
      }
      if (identical(held, _snapshot.contacts)) return true;
      return observed.entries.every(
        (row) => identical(row.value, _indexedContactByDeviceId(row.key)),
      );
    }

    if (!authorized()) return;
    // The cursor, draft evidence, withdrawals and visible rows are one
    // vault commit. No interim contact is exposed to a review or a save.
    await _publishVaultDecision(
      current: authorized,
      withinWindow: () {
        // Deriving a safety number or staging a vault can outlive the
        // sibling whose draft an incoming edit would replace or withdraw.
        if (ContactCore.cursor(
          ContactTurn.accept,
          _now().millisecondsSinceEpoch,
          requestAt,
          state['receivedAt'],
          offset,
          binding != null,
        ) == null) {
          return false;
        }
        for (final entry in sources.entries) {
          if (!_repairAllowed(entry.key) || _mutationBinding(entry.key) != entry.value) {
            return false;
          }
        }
        return conestActive && identical(owner, _contactApprovalOwner);
      },
      apply: (source) {
        // Preserve a sibling response reserved during the local commit.
        final next = {...source.contactRepair[peer]!, ...updates}
          ..remove('ticket')
          ..remove('replacement');
        final states = _repairStates(source, peer, next);
        if (states.length > maxAccountDevices) {
          throw StateError('Too many contact repair sources.');
        }
        return source.copyWith(
          contactRepair: states,
          contactProposals: evidence,
          contacts: changes.isEmpty ? null : [
            for (final row in source.contacts)
              if (!removing.contains(row.deviceId)) changes[row.deviceId] ?? row,
            for (final id in adding) changes[id]!,
          ],
          heldUnverifiedEnvelopes: removing.isEmpty ? null : [
            for (final entry in source.heldUnverifiedEnvelopes)
              if (!removing.contains(entry.senderDeviceId)) entry,
          ],
        );
      },
    );
    if (identical(owner, _contactApprovalOwner)) {
      _cancelContactWakes(peer);
      // The vault write may have run a lifecycle or clock callback.
      // Begin the autonomous wait at the accepted receipt, never shorten
      // it on an unconfirmed clock jump at the point of publication.
      _armContactWake(peer, sampled: ms);
    }
    if (changes.isNotEmpty && !_historyInactive) notifyListeners();
  }

  @visibleForTesting
  bool contactRetryAllowedForTesting(String peer, Map<String, Object?> event) =>
      _syncContentAllowed(event, peer: peer);

  @visibleForTesting
  Future<void> pullContactsForTesting(String peer) => _pullContacts(peer);
}

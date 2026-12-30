import 'dart:async';

import 'group_history_event.dart';
import 'group_history_journal.dart';
import 'group_inventory.dart';
import 'account/account_model.dart';
import 'group_accounts.dart';
import 'group_membership_history.dart';
import 'models.dart';

export 'group_inventory.dart';

/// The current bounded pull stopped at a checkpoint. Only an advancing
/// checkpoint can schedule another turn without a new peer notice.
final class GroupHistoryWorkBudget extends StateError {
  GroupHistoryWorkBudget({required this.canResume, this.imported = 0})
    : super('History exchange work budget reached; resume later.');

  final bool canResume;
  final int imported;
}

typedef _ForwardProof = ({
  GroupHistoryEvent event,
  bool Function(String recipient) allows,
});

extension GroupMessageOrder on ChatMessage {
  bool get hasNoGroupHistoryOrder =>
      !groupHistoryClaimed &&
      groupHistoryEventId == null &&
      groupHistoryAuthorDeviceId == null &&
      groupHistorySequence == null &&
      groupHistoryLamport == null;
}

/// Implement this interface using encrypted, group-scoped peer envelopes.
/// The network adapter must bind requesterDeviceId to its authenticated sender,
/// never to an identity supplied in an untrusted request body.
abstract interface class GroupHistoryExchange {
  Future<List<GroupHistoryEvent>> membershipPage(
    String requesterDeviceId, {
    String? afterEventId,
  });
  Future<GroupSyncInventory> inventory(
    String requesterDeviceId, {
    GroupSyncCursor? cursor,
  });
  Future<List<GroupHistoryEvent>> events(
    String requesterDeviceId,
    List<String> ids,
  );
}

/// Optional: a peer that also serves the device lists a membership record
/// pins by digest (accounts mode). A peer without it is asked for nothing.
abstract interface class DeviceListExchange {
  Future<List<AccountDeviceList>> deviceLists(
    String requesterDeviceId,
    List<String> digests,
  );
}

/// Durable, transport-independent catch-up. Journal contents are the persisted
/// progress: an interrupted exchange restarts metadata paging but requests only
/// missing events. A carrier need not be the author or the group owner.
///
/// The controller still owns local group-removal state and payload projection
/// (edit ownership, receipt targets, etc.). Construct this only for an approved
/// group, and stop using it when the local group is explicitly removed.
class GroupHistoryReplica implements GroupHistoryExchange, DeviceListExchange {
  GroupHistoryReplica._(
    this.journal,
    this.localDeviceId,
    this._membership, {
    this.beforeAppend,
    this.onImported,
    this.missingLists = const [],
  });

  /// Told of every event that became durable here (once each): the account's
  /// other devices hear of it.
  final void Function(GroupHistoryEvent event)? onImported;

  /// Called before a membership record is appended to the journal: the
  /// device lists it pins must be durable first, or a restart could not
  /// rebuild the history.
  final Future<void> Function()? beforeAppend;

  /// Digests of device lists the retained records pin that are not held
  /// (after a crash between the append and the save of the lists). The
  /// replica is behind until a catch-up fetches them; nothing is signed
  /// meanwhile.
  List<String> missingLists;
  bool get behind => missingLists.isNotEmpty;
  String? _restoreAfter;
  // The vault's list store spans all groups. Only evidence already named
  // by a durable signed record of this group may travel with its history.
  final _retainedDigests = <String>{};

  final GroupHistoryJournal journal;
  final String localDeviceId;

  // New backfill can land on either side of an active page cursor.
  // Local writes at the tail do not rewind someone reading older pages.
  int _incomingRows = 0;
  int get incomingRows => _incomingRows;
  GroupMembershipHistory _membership;
  Future<void> _tail = Future.value();
  GroupMembershipHistory get membership => _membership.fork();

  /// Returned records contain only immutable signed fields. Reading one
  /// does not require cloning the entire verified membership graph.
  GroupMembershipRecord? get currentRecord => _membership.current;

  bool hasNewerAccountMembership(GroupRecord stored) {
    final head = publishableHead();
    if (head == null) return false;
    final signed = _membership.groupOf(head);
    return signed.membershipVersion > stored.membershipVersion &&
        (signed.memberAccounts.isNotEmpty || stored.memberAccounts.isNotEmpty);
  }

  /// A repeated send can reuse the verified proof at the same version.
  /// Admission boundaries and upgrade proofs come from the signed record.
  GroupHistoryEvent? matchingProof(GroupRecord base) {
    final current = currentRecord;
    if (current == null) return null;
    final signed = _membership.groupOf(current);
    if (signed.membershipVersion != base.membershipVersion) return null;
    if ((base.memberAccounts.isNotEmpty || signed.memberAccounts.isNotEmpty) &&
        !GroupMembershipHistory.sameMembership(signed, base)) {
      throw StateError('The group changed meanwhile; try again.');
    }
    return current.proof;
  }

  /// An exact historical retry also needs one complete effective head.
  GroupMembershipRecord? publishableHead({String? proofId}) =>
      behind ? null : _membership.currentProof(proofId: proofId);

  bool mayDeliverMembership(
    GroupMembershipRecord head,
    ContactRecord peer,
    bool departing,
  ) =>
      !behind &&
      _membership.mayDeliverMembership(head, peer, departing: departing);

  bool hasCurrentHead(String id) => _membership.current?.id == id;

  bool get hasMembershipConflict => _membership.hasConflict;

  String? get rootId => _membership.rootId;

  String? invitationRoot(String owner, String proof) {
    if (behind || owner == _membership.trustedOwner.deviceId) return null;
    final head = _membership.current;
    if (head == null ||
        _membership.groupOf(head).ownerDeviceId != owner ||
        head.proof.encode() != proof) {
      return null;
    }
    return rootId;
  }

  GroupMembershipRecord? invitationHead(
    String invitation,
    GroupMemberProfile recipient,
    String? accountKey, {
    String? issuer,
  }) => behind
      ? null
      : _membership.invitationHead(
          invitation,
          recipient,
          accountKey,
          issuer: issuer,
        );

  bool hasDeputyHeads(List<String> heads) =>
      !behind && _membership.hasExactHeads(heads);

  /// A merge can cover only a bounded subset of the effective heads.
  /// Pin the whole replica state, including any heads outside that subset.
  bool Function() membershipGuard() {
    final history = _membership;
    final epoch = history.view?.epoch;
    return () =>
        !behind &&
        identical(history, _membership) &&
        epoch == history.view?.epoch;
  }

  /// A projection may span several journal reads. Keep one authority for
  /// the original and its mutations, including changes to the live view
  /// that do not append a new membership record.
  bool Function()? projectionAuthority(DeviceListView? expected) {
    final history = _membership;
    if (behind ||
        !identical(history.view, expected) ||
        !history.isActiveOrSibling(localDeviceId)) {
      return null;
    }
    return membershipGuard();
  }

  /// A list-only sibling leaves under its account's admission. A
  /// device-only member leaves under the grant for that exact device.
  ({String grant, String? head})? departureAuthority(
    String deviceId,
    String? accountId,
  ) {
    if (behind) return null;
    final grant = accountId == null
        ? _membership.nextAdmission(deviceId)
        : _membership.nextAccountAdmission(accountId);
    return grant == null ? null : (grant: grant, head: _membership.current?.id);
  }

  Future<bool> canProject(GroupHistoryEvent event) => behind
      ? Future.value(false)
      : _membership.canReceive(event, recipientDeviceId: localDeviceId);

  Set<String> accountIdsAt(String membershipId) =>
      _membership.accountIdsAt(membershipId);

  /// See [GroupMembershipHistory.admittedByRevokedAuthors] (cached).
  Future<Set<String>> admittedByRevoked() =>
      _membership.admittedByRevokedAuthors();

  static Future<GroupHistoryReplica> restore({
    required GroupHistoryJournal journal,
    required String groupId,
    required String localDeviceId,
    required GroupMemberProfile trustedOwner,
    PinnedListStore? lists,
    DeviceListView? view,
    Future<void> Function()? beforeAppend,
    void Function(GroupHistoryEvent event)? onImported,
  }) async {
    final membership = GroupMembershipHistory(
      groupId: groupId,
      trustedOwner: trustedOwner,
      lists: lists,
      view: view,
      chainAdmits: (event, cutoff) => journal.onSignedChain(
        author: event.authorDeviceId,
        anchor: cutoff.eventId,
        anchorSequence: cutoff.sequence,
        candidate: event.eventId,
        sequence: event.sequence,
      ),
    );
    String? cursor;
    final retained = <String>{};
    var missing = const <String>[];
    scan:
    while (true) {
      final page = await journal.readMembershipPage(afterEventId: cursor);
      if (page.isEmpty) break;
      for (final proof in page) {
        final record = GroupMembershipRecord.fromEvent(proof);
        final result = await membership.import(record);
        if (result == GroupMembershipImport.missingDeviceLists) {
          // The records are durable but a list they pin is not: stop here
          // and let a catch-up fetch it by digest. Nothing is thrown away.
          missing = membership.missingListDigests(record);
          break scan;
        }
        if (result == GroupMembershipImport.missingParents) {
          throw const FormatException(
            'Journal is missing a membership dependency.',
          );
        }
        for (final entry in record.group.memberAccounts) {
          retained.add(entry.listDigest);
        }
        cursor = proof.eventId;
      }
    }
    return GroupHistoryReplica._(
      journal,
      localDeviceId,
      membership,
      beforeAppend: beforeAppend,
      onImported: onImported,
      missingLists: missing,
    )
      .._restoreAfter = missing.isEmpty ? null : cursor
      .._retainedDigests.addAll(retained);
  }

  /// Device lists the record named by digest are fetched with the proofs
  /// (the caller puts them into the list store before importing).
  PinnedListStore get lists => _membership.lists;

  Future<T> _serialize<T>(Future<T> Function() work) {
    final result = _tail.then((_) => work());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<GroupMembershipImport> importMembership(
    GroupHistoryEvent proof, {
    void Function()? validateDecision,
  }) => _importMembership(proof, validateDecision: validateDecision);

  Future<GroupMembershipImport> _importMembership(
    GroupHistoryEvent proof, {
    void Function()? validateDecision,
    String? invitationRoot,
  }) => _serialize(() async {
    validateDecision?.call();
    final record = GroupMembershipRecord.fromEvent(proof);
    final GroupMembershipHistory candidate;
    if (invitationRoot != null &&
        _membership.rootId == null &&
        record.parents.isEmpty) {
      // Only a new history may use the root of an authenticated handoff
      // invitation. The digest covers the old owner's complete signed
      // record. Import below still checks that original owner's signature.
      if (record.id != invitationRoot) {
        throw const FormatException('Group invitation root mismatch.');
      }
      final initial = record.group;
      final owner = initial.memberProfileFor(initial.ownerDeviceId);
      if (owner == null || owner.signingPublicKeyBase64 == null) {
        throw const FormatException('Missing original group owner.');
      }
      candidate = GroupMembershipHistory(
        groupId: _membership.groupId,
        trustedOwner: owner,
        lists: lists,
        view: _membership.view,
        chainAdmits: _membership.chainAdmits,
      );
    } else {
      if (invitationRoot != null &&
          _membership.rootId != null &&
          _membership.rootId != invitationRoot) {
        throw const FormatException('Group invitation root mismatch.');
      }
      // Peers can replay an entire verified prefix. Avoid copying all
      // membership indexes once per known proof during catch-up.
      if (_membership.hasAcceptedProof(record)) {
        return GroupMembershipImport.duplicate;
      }
      candidate = _membership.fork();
    }
    final result = await candidate.import(record);
    validateDecision?.call();
    if (result == GroupMembershipImport.accepted) {
      // The vault is rewritten whole: only a record that pins a list the
      // vault does not hold yet waits for a save.
      if (record.group.memberAccounts.any(
        (entry) => !lists.isSaved(entry.listDigest),
      )) {
        await beforeAppend?.call();
      }
      // A local device decision may have lost its authority while the
      // vault saved its list. No await before the journal command.
      validateDecision?.call();
      await journal.append(proof);
      _membership = candidate;
      for (final entry in record.group.memberAccounts) {
        _retainedDigests.add(entry.listDigest);
      }
    }
    return result;
  });

  /// Already signed membership proofs are handled separately. The caller binds
  /// carrierDeviceId to the authenticated transport session before this call.
  Future<bool> importEvent(
    GroupHistoryEvent event, {
    required String carrierDeviceId,
    void Function()? validatePublication,
  }) => _serialize(() async {
    if (behind ||
        !await _membership.canForward(
          event,
          carrierDeviceId: carrierDeviceId,
          recipientDeviceId: localDeviceId,
        )) {
      throw const FormatException('Unauthorized group history event.');
    }
    // Both the replica queue and forwarding checks may have suspended.
    // The journal dispatches its command synchronously on entry.
    validatePublication?.call();
    final added = await journal.append(event);
    if (added) {
      if (carrierDeviceId != localDeviceId &&
          event.kind != GroupEventKind.receipt &&
          event.kind != GroupEventKind.membership) {
        _incomingRows++;
      }
      onImported?.call(event);
    }
    return added;
  });

  void _requirePeer(String peer) {
    final head = _membership.current;
    if (behind ||
        head == null ||
        !_membership.isActiveOrSibling(peer) ||
        !_membership.isActiveOrSibling(localDeviceId)) {
      throw StateError(
        'Group membership must be current and undisputed before serving history.',
      );
    }
  }

  @override
  Future<List<GroupHistoryEvent>> membershipPage(
    String requesterDeviceId, {
    String? afterEventId,
  }) async {
    // During a fork, existing peers common to every head may exchange the
    // signed control records needed for resolution; ordinary history stays shut.
    final history = _membership;
    final epoch = history.view?.epoch;
    if (behind ||
        !history.activeInEveryHead(requesterDeviceId) ||
        !history.activeInEveryHead(localDeviceId)) {
      throw StateError('Unauthorized membership history request.');
    }
    final page = await journal.readMembershipPage(afterEventId: afterEventId);
    if (!identical(history, _membership) || epoch != history.view?.epoch) {
      throw StateError('Membership changed during history request.');
    }
    return page;
  }

  @override
  Future<List<AccountDeviceList>> deviceLists(
    String requesterDeviceId,
    List<String> digests,
  ) async {
    if (behind ||
        digests.isEmpty ||
        digests.length > 16 ||
        !_membership.activeInEveryHead(requesterDeviceId) ||
        !_membership.activeInEveryHead(localDeviceId)) {
      throw StateError('Unauthorized device list request.');
    }
    return [
      for (final digest in digests.toSet())
        if (_retainedDigests.contains(digest)) ?_membership.lists.get(digest),
    ];
  }

  /// Fetches the lists [proof]'s record pins that are not held, from [peer].
  /// The digest is recomputed from the content, so a peer cannot slip in a
  /// different list under a wanted digest.
  Future<void> _fetchLists(
    GroupHistoryExchange peer,
    GroupHistoryEvent proof, {
    void Function()? current,
  }) async {
    if (peer is! DeviceListExchange) return;
    final wanted = _membership
        .missingListDigests(GroupMembershipRecord.fromEvent(proof))
        .toSet();
    if (wanted.isEmpty || wanted.length > 16) return;
    final received = await (peer as DeviceListExchange).deviceLists(
      localDeviceId,
      wanted.toList(),
    );
    current?.call();
    if (received.length > 16) {
      throw const FormatException('Oversized device list response.');
    }
    for (final list in received) {
      if (wanted.contains(deviceListDigest(list))) _membership.lists.put(list);
    }
  }

  // Only concurrent deliveries share decryption and signature verification.
  // Never reuse a result across attempts, even if the journal is unchanged.
  final _forwardProofs =
      <
        (GroupMembershipHistory, int?, GroupEventKind, String),
        Future<_ForwardProof?>
      >{};

  Future<_ForwardProof?> _forwardProof(
    GroupMembershipHistory history,
    GroupEventKind kind,
    String eventId,
  ) {
    final key = (history, history.view?.epoch, kind, eventId);
    final existing = _forwardProofs[key];
    if (existing != null) return existing;
    final current = membershipGuard();

    Future<_ForwardProof?> verify() async {
      final rows = await journal.readEvents([eventId]);
      if (!current() || rows.length != 1) return null;
      final event = rows.single;
      final outgoing = kind == GroupEventKind.message;
      if (event.eventId != eventId ||
          event.groupId != history.groupId ||
          event.kind != kind ||
          (outgoing && event.authorDeviceId != localDeviceId)) {
        return null;
      }
      final allows = await history.forwardingAuthority(
        event,
        carrierDeviceId: localDeviceId,
        originalGrant: outgoing,
      );
      return allows != null && current()
          ? (event: event, allows: allows)
          : null;
    }

    if (_forwardProofs.length >= 32) return verify();
    return _forwardProofs[key] = verify().whenComplete(() {
      _forwardProofs.remove(key);
    });
  }

  /// A pending message is bound to the sender and recipient grants that
  /// were active when it was signed. A legacy row has no ordering fields
  /// at all. Losing the event for a signed row must never downgrade it.
  Future<bool Function()?> textAuthority(
    GroupRecord snapshot,
    ChatMessage message,
    String recipient,
    DeviceListView? expectedView,
  ) async {
    final history = _membership;
    final current = projectionAuthority(expectedView);
    final head = history.current;
    if (current == null ||
        head == null ||
        !history.isActiveOrSibling(recipient) ||
        !GroupMembershipHistory.sameMembership(
          history.groupOf(head),
          snapshot.signedView,
        ) ||
        history.groupOf(head).membershipVersion != snapshot.membershipVersion) {
      return null;
    }
    final eventId = message.verifiedGroupHistoryEventId;
    if (eventId == null) {
      if (!message.hasNoGroupHistoryOrder ||
          (await history.admittedByRevokedAuthors()).contains(recipient)) {
        return null;
      }
    } else {
      final proof = await _forwardProof(
        history,
        GroupEventKind.message,
        eventId,
      );
      if (!current() || proof == null) return null;
      final event = proof.event;
      if (event.payload['messageId'] != message.id ||
          (message.groupHistoryAuthorDeviceId != null &&
              message.groupHistoryAuthorDeviceId != event.authorDeviceId) ||
          (message.groupHistorySequence != null &&
              message.groupHistorySequence != event.sequence) ||
          (message.groupHistoryLamport != null &&
              message.groupHistoryLamport != event.lamport) ||
          !proof.allows(recipient)) {
        return null;
      }
    }
    return current() ? current : null;
  }

  /// The signature and carrier check can be shared by concurrent reads.
  /// Each recipient still needs its own current admission. A file can be
  /// served by a member other than the original author.
  Future<({GroupHistoryEvent event, bool Function() current})?>
  storedFileAuthority(
    String eventId,
    String recipient,
    DeviceListView? expectedView, {
    required bool requireLocal,
  }) async {
    final history = _membership;
    if (behind || !identical(history.view, expectedView)) return null;
    final current = membershipGuard();
    final proof = await _forwardProof(
      history,
      GroupEventKind.attachment,
      eventId,
    );
    if (proof == null ||
        !current() ||
        (requireLocal &&
            recipient != localDeviceId &&
            !proof.allows(localDeviceId)) ||
        !proof.allows(recipient) ||
        !current()) {
      return null;
    }
    return (event: proof.event, current: current);
  }

  /// Keep the exact signed history used by canForward across later waits.
  /// Every accepted membership import replaces _membership. A device-list
  /// change can revoke access without replacing it or changing its head.
  Future<bool Function()?> fileAuthority(
    GroupHistoryEvent event,
    String recipient,
    DeviceListView? expectedView,
  ) async {
    final history = _membership;
    final view = history.view;
    final epoch = view?.epoch;
    bool current() =>
        !behind && identical(history, _membership) && view?.epoch == epoch;
    if (behind ||
        !identical(view, expectedView) ||
        event.kind != GroupEventKind.attachment ||
        !await history.canForward(
          event,
          carrierDeviceId: localDeviceId,
          recipientDeviceId: recipient,
        ) ||
        !current()) {
      return null;
    }
    return current;
  }

  // A page may already contain rows selected before a device revocation.
  // Never publish that partial answer under a later account view.
  bool Function() _pageAuthority() {
    final head = _membership.current!.id;
    final view = _membership.view;
    final epoch = view?.epoch;
    return () =>
        head == _membership.current?.id &&
        identical(view, _membership.view) &&
        epoch == view?.epoch;
  }

  @override
  Future<GroupSyncInventory> inventory(
    String requesterDeviceId, {
    GroupSyncCursor? cursor,
  }) async {
    _requirePeer(requesterDeviceId);
    final current = _pageAuthority();
    if (cursor?.valid == false) {
      throw const FormatException('Invalid inventory cursor.');
    }
    final page = await journal.readInventoryPage(
      author: cursor?.authorDeviceId,
      afterSequence: cursor?.afterSequence ?? 0,
      limit: groupSyncPageSize,
    );
    final entries = <GroupSyncInventoryEntry>[];
    for (final event in page.events) {
      if (event.kind != GroupEventKind.membership &&
          await _membership.canForward(
            event,
            carrierDeviceId: localDeviceId,
            recipientDeviceId: requesterDeviceId,
          )) {
        entries.add(
          GroupSyncInventoryEntry(
            eventId: event.eventId,
            authorDeviceId: event.authorDeviceId,
            sequence: event.sequence,
          ),
        );
      }
    }
    GroupSyncCursor? next;
    if (page.more) {
      final last = page.events.last;
      next = GroupSyncCursor(
        authorDeviceId: last.authorDeviceId,
        afterSequence: last.sequence,
      );
    }
    if (!current()) {
      throw StateError('Membership changed during inventory.');
    }
    return GroupSyncInventory(entries: entries, next: next);
  }

  @override
  Future<List<GroupHistoryEvent>> events(
    String requesterDeviceId,
    List<String> ids,
  ) async {
    _requirePeer(requesterDeviceId);
    if (ids.isEmpty ||
        ids.length > groupSyncPageSize ||
        ids.toSet().length != ids.length) {
      throw const FormatException('Invalid history request size.');
    }
    final current = _pageAuthority();
    final result = <GroupHistoryEvent>[];
    for (final event in await journal.readEvents(ids)) {
      if (event.kind != GroupEventKind.membership &&
          await _membership.canForward(
            event,
            carrierDeviceId: localDeviceId,
            recipientDeviceId: requesterDeviceId,
          )) {
        result.add(event);
      }
    }
    if (!current()) {
      throw StateError('Membership changed during event request.');
    }
    return result;
  }

  /// A revoked author's events count only along its own chain below the
  /// cutoff (see [GroupMembershipHistory.chainTargets]). Ascending inventory
  /// would offer the early ones before their successors are held, so fetch
  /// the cutoff event by id first and walk back by `previousEventId`.
  Future<int> _backfillChains(
    GroupHistoryExchange peer,
    String carrierDeviceId,
    int budget,
    void Function() check,
  ) async {
    var imported = 0;
    final earlier = <(String, String)>{};
    final latest = _membership.chainTargets(
      earlier: (author, eventId) {
        if (earlier.length < budget) earlier.add((author, eventId));
      },
    );
    final anchors = latest.entries.map((e) => (e.key, e.value.eventId));
    final visited = <(String, String)>{};
    for (final (author, anchor) in anchors.followedBy(earlier)) {
      var wanted = anchor;
      // A long durable suffix must not exhaust the next pull's budget.
      // Charge only the missing predecessor at its exact signed boundary.
      while (visited.length < budget) {
        check();
        final missing = await journal.firstMissingPredecessor(author, wanted);
        check();
        if (missing == null || !visited.add((author, missing))) break;
        wanted = missing;
        final received = await peer.events(localDeviceId, [wanted]);
        check();
        if (received.length != 1 ||
            received.single.eventId != wanted ||
            received.single.authorDeviceId != author) {
          break;
        }
        try {
          if (await importEvent(
            received.single,
            carrierDeviceId: carrierDeviceId,
            validatePublication: check,
          )) {
            imported++;
          }
        } on FormatException {
          // Not on the chain after all: leave it, the inventory decides.
          break;
        }
        final previous = received.single.previousEventId;
        if (previous == null) break;
        wanted = previous;
      }
      if (visited.length >= budget) break;
    }
    return imported;
  }

  /// Replay the local suffix that could not be verified at restore. A
  /// peer can be older than us or resume at a saved inventory cursor.
  /// Neither an empty page nor its cursor proves this suffix was repaired.
  Future<int> _recoverRetained(
    GroupHistoryExchange peer,
    int budget,
    void Function() check,
  ) async {
    var pages = 0;
    final initial = _restoreAfter;
    while (behind) {
      check();
      if (++pages > budget) {
        throw GroupHistoryWorkBudget(canResume: _restoreAfter != initial);
      }
      final start = _restoreAfter;
      final page = await journal.readMembershipPage(afterEventId: start);
      check();
      if (!behind || _restoreAfter != start) continue;
      if (page.isEmpty) {
        missingLists = const [];
        _restoreAfter = null;
        break;
      }
      for (final proof in page) {
        final cursor = _restoreAfter;
        if (_membership.record(proof.eventId) == null) {
          check();
          await _fetchLists(peer, proof, current: check);
          final result = await importMembership(
            proof,
            validateDecision: check,
          );
          check();
          if (result == GroupMembershipImport.missingDeviceLists ||
              result == GroupMembershipImport.missingParents) {
            throw const FormatException('Peer omitted a retained dependency.');
          }
        }
        // A parallel catch-up can have moved past this proof already.
        if (!behind || cursor != _restoreAfter) break;
        _restoreAfter = proof.eventId;
      }
    }
    return pages;
  }

  /// Returns the number of newly durable ordinary events. Batches can be
  /// interrupted safely: the next invocation derives missing IDs from disk.
  Future<int> pullFrom(
    GroupHistoryExchange peer, {
    required String carrierDeviceId,
    int maxPages = 256,
    ({String? root, void Function() check})? invitation,
    void Function()? checkConnection,
  }) async {
    void check() {
      checkConnection?.call();
      invitation?.check();
    }

    check();
    if (maxPages < 1 || maxPages > 4096) {
      throw ArgumentError('Invalid sync work budget.');
    }
    // Every valid root is device-only and can be verified without a
    // missing list. Refuse a different root before asking for any digest.
    final expected = invitation?.root;
    if (expected != null && rootId != null && expected != rootId) {
      throw const FormatException('Group invitation root mismatch.');
    }
    var pages = behind ? await _recoverRetained(peer, maxPages, check) : 0;
    check();
    final progress = await journal.syncProgress(carrierDeviceId);
    check();
    final sameHead = progress['head'] == _membership.current?.id;
    var membershipComplete =
        invitation == null && sameHead && progress['phase'] == 'inventory';
    String? membershipCursor = sameHead && progress['membershipAfter'] is String
        ? progress['membershipAfter'] as String
        : null;
    GroupSyncCursor? cursor;
    if (sameHead &&
        progress['author'] is String &&
        progress['sequence'] is int) {
      final resume = GroupSyncCursor(
        authorDeviceId: progress['author'] as String,
        afterSequence: progress['sequence'] as int,
      );
      if (resume.valid) cursor = resume;
    }
    Future<void> saveProgress() => journal.saveSyncProgress(carrierDeviceId, {
      'phase': membershipComplete ? 'inventory' : 'membership',
      'head': _membership.current?.id,
      'membershipAfter': membershipCursor,
      'author': cursor?.authorDeviceId,
      'sequence': cursor?.afterSequence,
    });
    final beforeHead = _membership.current?.id;
    var advanced = pages > 0;
    var ordered = true;
    while (!membershipComplete) {
      check();
      if (++pages > maxPages) {
        throw GroupHistoryWorkBudget(canResume: advanced && ordered);
      }
      final page = await peer.membershipPage(
        localDeviceId,
        afterEventId: membershipCursor,
      );
      check();
      if (page.length > groupSyncPageSize) {
        throw const FormatException('Oversized membership page.');
      }
      if (page.isEmpty) {
        // The next turn can start inventory even if the last membership
        // page was empty and exhausted this turn's allowance.
        membershipComplete = true;
        advanced = true;
        break;
      }
      if (membershipCursor != null) {
        final previous = _membership.record(membershipCursor)?.proof;
        if (previous == null ||
            GroupHistoryEvent.compare(previous, page.last) >= 0) {
          // A legacy provider can still finish this pull, but an
          // alternating cursor must never keep background work alive.
          ordered = false;
        }
      }
      for (final proof in page) {
        Future<GroupMembershipImport> accept() => _importMembership(
          proof,
          validateDecision: check,
          invitationRoot: invitation?.root,
        );
        var result = await accept();
        if (result == GroupMembershipImport.missingDeviceLists) {
          check();
          await _fetchLists(peer, proof, current: check);
          result = await accept();
        }
        if (result == GroupMembershipImport.missingParents ||
            result == GroupMembershipImport.missingDeviceLists) {
          throw const FormatException('Peer omitted a membership dependency.');
        }
      }
      check();
      if (membershipCursor == page.last.eventId) {
        throw const FormatException('Membership cursor did not advance.');
      }
      membershipCursor = page.last.eventId;
      if (beforeHead != _membership.current?.id) cursor = null;
      await saveProgress();
      advanced = true;
    }
    check();
    membershipCursor = null;
    if (beforeHead != _membership.current?.id) cursor = null;
    final sameHistory = membershipGuard();
    await saveProgress();
    check();
    if (invitation != null) {
      // The controller verifies the exact invitation and the live grant
      // before requesting any ordinary history, including attachments.
      return 0;
    }
    _requirePeer(carrierDeviceId);
    // A concurrent membership update can make previously filtered rows
    // visible. Never carry a partially consumed inventory to the new head.
    void checkPage() {
      check();
      if (!sameHistory()) {
        throw StateError('Membership changed during catch-up.');
      }
    }

    checkPage();
    var imported = await _backfillChains(
      peer,
      carrierDeviceId,
      (maxPages * groupSyncPageSize).clamp(1, 1024),
      checkPage,
    );
    do {
      checkPage();
      if (++pages > maxPages) {
        throw GroupHistoryWorkBudget(
          canResume: advanced || imported > 0,
          imported: imported,
        );
      }
      final page = await peer.inventory(localDeviceId, cursor: cursor);
      checkPage();
      final advertisedById = page.checkedEntries();
      final ids = advertisedById.keys.toList();
      final retained = ids.isEmpty
          ? <String>{}
          : await journal.retainedIds(ids);
      checkPage();
      final missing = page.missing(cursor, retained);
      if (missing.isNotEmpty) {
        final wanted = missing.toSet();
        while (wanted.isNotEmpty) {
          checkPage();
          final received = await peer.events(localDeviceId, wanted.toList());
          checkPage();
          if (received.length > groupSyncPageSize) {
            throw const FormatException('Oversized history response.');
          }
          if (received.isEmpty) {
            throw StateError(
              'History provider is missing requested events; retry another peer.',
            );
          }
          for (final event in received) {
            if (!wanted.remove(event.eventId)) {
              throw const FormatException('Unrequested history event.');
            }
            final advertised = advertisedById[event.eventId]!;
            if (event.authorDeviceId != advertised.authorDeviceId ||
                event.sequence != advertised.sequence) {
              throw const FormatException(
                'History response does not match inventory.',
              );
            }
            if (await importEvent(
              event,
              carrierDeviceId: carrierDeviceId,
              validatePublication: checkPage,
            )) {
              imported++;
            }
          }
        }
      }
      checkPage();
      cursor = page.next;
      // A retry can recover a partially received page from durable IDs.
      // Only a fully imported page can advance this peer's cursor.
      if (cursor != null) {
        await saveProgress();
        // Empty filtered ranges can advance a peer cursor, but repeating
        // them alone is insufficient reason for automatic polling.
        if (page.entries.isNotEmpty) advanced = true;
      }
    } while (cursor != null);
    checkPage();
    await journal.saveSyncProgress(carrierDeviceId, {});
    checkPage();
    return imported;
  }
}

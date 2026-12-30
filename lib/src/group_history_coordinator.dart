import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'group_accounts.dart';
import 'account/account_model.dart';
import 'group_history_event.dart';
import 'group_file_manifest.dart';
import 'group_history_journal.dart';
import 'group_history_sync.dart';
import 'group_history_wire.dart';
import 'group_membership_history.dart';
import 'group_message_projection.dart';
import 'models.dart';
import 'storage.dart';

export 'group_history_sync.dart' show GroupHistoryWorkBudget;

/// Immutable snapshot of an election. The same replica and the entire
/// ordered set of effective heads must still be current at journal append.
class GroupDeputyClaim {
  GroupDeputyClaim._(
    this._replica,
    this.authority,
    this._heads,
    this.nextVersion,
  );

  final GroupHistoryReplica _replica;
  final GroupMembershipRecord authority;
  final List<String> _heads;
  final int nextVersion;
  bool get resolving => _heads.length > 1;

  bool _current(GroupHistoryReplica replica) =>
      identical(replica, _replica) && replica.hasDeputyHeads(_heads);
}

/// The owner's proposed resolution and its recipients come from one
/// ordered set of heads. No new proof or revocation may join it in flight.
class GroupOwnerMerge {
  GroupOwnerMerge._(this._replica, this.group, this.members, this._current);

  final GroupHistoryReplica _replica;
  final GroupRecord group;
  final Set<String> members;
  final bool Function() _current;

  void _check() {
    if (!_current()) {
      throw StateError('The group changed meanwhile; try again.');
    }
  }
}

/// Application bridge for the durable history protocol. All signing writes for
/// a group are serialized so concurrent sends cannot reuse an author sequence.
class GroupHistoryCoordinator {
  GroupHistoryCoordinator({
    required this.vault,
    required this.identity,
    required this.group,
    this.contactFor,
    required this.send,
    required this.onMessage,
    required this.retainedMessages,
    this.onAttachment,
    this.lists,
    this.viewFor,
    this.persistLists,
    this.onEventImported,
  });

  /// Told of each event that became durable in a group's journal.
  final void Function(String groupId, GroupHistoryEvent event)?
  onEventImported;

  /// Saves the device lists durably (called before a membership record that
  /// pins them is appended to the journal).
  final Future<void> Function()? persistLists;

  /// Device lists by digest (accounts mode), shared by every group, and the
  /// per group view of the lists seen. Both belong to the controller, which
  /// keeps them in the vault.
  final PinnedListStore? lists;
  final DeviceListView Function(String groupId)? viewFor;

  final VaultStore vault;
  final IdentityRecord Function() identity;
  final GroupRecord Function(String groupId) group;
  final ContactRecord? Function(GroupRecord group, String device)? contactFor;
  final Future<void> Function(
    String groupId,
    String peer,
    Map<String, Object?> payload,
  )
  send;
  final void Function(String groupId, GroupMessageProjection projection)
  onMessage;
  final Iterable<ChatMessage> Function(String groupId) retainedMessages;
  final void Function(
    String groupId,
    GroupHistoryEvent event,
    GroupFileManifest manifest,
  )?
  onAttachment;

  /// Persist original authorship before advertising a file. The signed event ID
  /// is the transfer identity; provider identities never replace its author.
  /// [current] binds preparation to the sender and destination that the
  /// controller checked before hashing. It can expire while the journal runs.
  Future<GroupHistoryEvent> publishFile(
    GroupRecord snapshot,
    GroupFileManifest manifest, {
    String? scheduledOperationId,
    bool Function()? current,
  }) async {
    if (scheduledOperationId != null &&
        (scheduledOperationId.isEmpty || scheduledOperationId.length > 160)) {
      throw ArgumentError('Invalid scheduled file operation id.');
    }
    final check = current == null
        ? null
        : () {
            if (_closed || !current()) {
              throw StateError('The group file destination changed.');
            }
          };
    check?.call();
    final proof = await _prepareMembership(
      snapshot,
      validatePublication: check,
    );
    check?.call();
    return _write(snapshot.groupId, () async {
      check?.call();
      final live = group(snapshot.groupId);
      if (live.localRemovedAt != null ||
          !live.hasActiveMember(identity().deviceId)) {
        throw StateError('You are no longer a member of this group.');
      }
      final replica = await _replica(snapshot.groupId);
      final membership = replica.currentRecord;
      if (membership == null) {
        throw StateError('Waiting for signed membership history.');
      }
      // Another serialized write can advance the signed head before the
      // controller projects it. Keep this send on the prepared membership.
      final validate = check == null
          ? null
          : () {
              check();
              if (replica.behind ||
                  proof?.eventId != membership.id ||
                  !replica.hasCurrentHead(membership.id)) {
                throw StateError('The group membership changed.');
              }
            };
      validate?.call();
      if (scheduledOperationId != null) {
        final match = await replica.journal.scheduledAttachment(
          identity().deviceId,
          scheduledOperationId,
        );
        validate?.call();
        if (match != null) {
          final prior = GroupFileManifest.fromEvent(match);
          if (jsonEncode(prior.toPayload()) !=
              jsonEncode(manifest.toPayload())) {
            throw StateError(
              'This scheduled file identity was already used for different content.',
            );
          }
          return match;
        }
      }
      final event = await _sign(
        replica.journal,
        groupId: snapshot.groupId,
        membershipId: membership.id,
        kind: GroupEventKind.attachment,
        beforeSign: validate,
        payload: {
          ...manifest.toPayload(),
          'scheduledOperationId': ?scheduledOperationId,
        },
      );
      validate?.call();
      await replica.importEvent(
        event,
        carrierDeviceId: identity().deviceId,
        validatePublication: validate,
      );
      return event;
    });
  }

  /// A refreshed contact can occupy the same device slot as an admitted
  /// member. Check the actual encryption recipient against the verified
  /// roster, then pin it through the journal read and every handoff.
  bool Function(GroupRecord)? _recipientGuard(
    GroupHistoryReplica replica,
    GroupRecord snapshot,
    String device,
  ) {
    final resolve = contactFor;
    if (resolve == null || device == replica.localDeviceId) return (_) => true;
    final head = replica.currentRecord;
    final recipient = resolve(snapshot, device);
    if (head == null ||
        recipient == null ||
        recipient.deviceId != device ||
        recipient.pendingVerification ||
        recipient.isArchived ||
        !replica.mayDeliverMembership(head, recipient, false)) {
      return null;
    }
    return (group) {
      final live = resolve(group, device);
      return live != null &&
          !live.pendingVerification &&
          !live.isArchived &&
          live.irohEndpointId == recipient.irohEndpointId &&
          recipient.sameRecipientAs(live);
    };
  }

  /// Pin the exact signed authority through encryption and routing.
  /// Legacy device-only groups can send without a history journal.
  Future<bool Function()?> authorizeTextDelivery(
    GroupRecord snapshot,
    ChatMessage message,
    String recipient,
  ) async {
    if (_closed) return null;
    final id = snapshot.groupId;
    final me = identity();
    bool active(GroupRecord live) =>
        live.localRemovedAt == null &&
        !live.isDissolved &&
        live.membershipVersion == snapshot.membershipVersion &&
        live.hasActiveMember(me.deviceId) &&
        live.hasActiveMember(recipient);
    if (!active(snapshot) ||
        !message.outbound ||
        message.deleted ||
        message.senderDeviceId != me.deviceId ||
        message.recipientDeviceId != id) {
      return null;
    }
    final view = viewFor?.call(id);
    final epoch = view?.epoch;
    bool Function()? allowed;
    bool Function(GroupRecord)? recipientCurrent;
    if (snapshot.memberAccounts.isNotEmpty || !message.hasNoGroupHistoryOrder) {
      final replica = await _replica(id);
      if (_closed || replica.localDeviceId != me.deviceId) return null;
      recipientCurrent = _recipientGuard(replica, snapshot, recipient);
      if (recipientCurrent == null) return null;
      allowed = await replica.textAuthority(snapshot, message, recipient, view);
      if (allowed == null) return null;
    }
    bool current() {
      if (_closed || allowed?.call() == false || view?.epoch != epoch) {
        return false;
      }
      try {
        final local = identity();
        final live = group(id);
        return local.deviceId == me.deviceId &&
            local.accountId == me.accountId &&
            local.publicKeyBase64 == me.publicKeyBase64 &&
            local.signingPublicKeyBase64 == me.signingPublicKeyBase64 &&
            identical(viewFor?.call(id), view) &&
            active(live) &&
            recipientCurrent?.call(live) != false &&
            (identical(live, snapshot) ||
                GroupMembershipHistory.sameMembership(
                  live.signedView,
                  snapshot.signedView,
                ));
      } on ArgumentError {
        return false;
      } on StateError {
        return false;
      }
    }

    return current() ? current : null;
  }

  /// Resolve a transfer only through retained, authenticated history. This gate
  /// applies to availability requests and every piece served, including partial
  /// files. An approved private contact alone is insufficient authorization.
  Future<
    ({
      GroupHistoryEvent event,
      GroupFileManifest manifest,
      bool Function() current,
    })?
  >
  authorizeFile(
    String id,
    String eventId,
    String peer, {
    bool requireLocal = false,
  }) async {
    if (_closed) return null;
    final me = identity();
    final snapshot = group(id);
    bool active(GroupRecord record) =>
        record.groupId == id &&
        !record.isDissolved &&
        record.localRemovedAt == null &&
        record.hasActiveMember(me.deviceId) &&
        record.hasActiveMember(peer);
    if (!active(snapshot)) return null;
    final view = viewFor?.call(id);
    final epoch = view?.epoch;
    final replica = await _replica(id);
    if (_closed || replica.localDeviceId != me.deviceId || view?.epoch != epoch) {
      return null;
    }
    final recipientCurrent = _recipientGuard(replica, snapshot, peer);
    if (recipientCurrent == null) return null;
    final proof = await replica.storedFileAuthority(
      eventId,
      peer,
      view,
      requireLocal: requireLocal,
    );
    if (proof == null) return null;
    final event = proof.event;
    bool current() {
      if (_closed || view?.epoch != epoch || !proof.current()) return false;
      try {
        final local = identity();
        final latest = group(id);
        return local.deviceId == me.deviceId &&
            local.accountId == me.accountId &&
            local.publicKeyBase64 == me.publicKeyBase64 &&
            local.signingPublicKeyBase64 == me.signingPublicKeyBase64 &&
            latest.membershipVersion == snapshot.membershipVersion &&
            active(latest) &&
            recipientCurrent(latest) &&
            identical(viewFor?.call(id), view);
      } on ArgumentError {
        // The group was removed while this frame was being prepared.
        return false;
      } on StateError {
        return false;
      }
    }

    if (!current()) return null;
    try {
      return (
        event: event,
        manifest: GroupFileManifest.fromEvent(event),
        current: current,
      );
    } on FormatException {
      return null;
    }
  }

  Future<GroupFileManifest?> fileForPeer(
    String id,
    String eventId,
    String peer,
  ) async {
    final access = await authorizeFile(id, eventId, peer);
    return access != null && access.current() ? access.manifest : null;
  }

  Future<GroupHistoryEvent?> fileEventForPeer(
    String id,
    String eventId,
    String peer,
  ) async {
    final access = await authorizeFile(id, eventId, peer);
    return access != null && access.current() ? access.event : null;
  }

  bool? supportsMessageMutations(String groupId, String peer) =>
      _wires[groupId]?.supportsMessageMutations(peer);
  final _replicas = <String, FutureOr<GroupHistoryReplica>>{};
  final _writes = <String, Future<void>>{};
  final _wires = <String, GroupHistoryWire>{};
  final _pulls = <String, Future<int>>{};
  final _revisions = <String, Object>{};
  final _projectedHeads = <String, ({String? next, bool Function() current})>{};

  /// An interrupted pull can make earlier pages available too.
  Object? pageRevision(String id) => _revisions[id];

  /// Report only the verified journal already open in this session. A
  /// presentation read never starts a restore or queues a journal write.
  bool loadedMembershipConflict(String id) {
    final replica = _replicas[id];
    return !_closed &&
        replica is GroupHistoryReplica &&
        replica.hasMembershipConflict;
  }

  /// The owner may have signed the next head just before a vault write
  /// failed. Read the verified replica without copying the signed graph.
  bool loadedMembershipAhead(GroupRecord stored) {
    final replica = _replicas[stored.groupId];
    return !_closed &&
        replica is GroupHistoryReplica &&
        replica.hasNewerAccountMembership(stored);
  }

  Future<String?> projectOlderPage(String id, {String? beforeEventId}) async {
    if (_closed) return null;
    final restored = _projectedHeads[id];
    if (beforeEventId == null && restored != null && restored.current()) {
      beforeEventId = restored.next;
      if (beforeEventId == null) return null;
    }
    return projectPage(id, beforeEventId: beforeEventId);
  }

  bool _closed = false;
  Object _connection = Object();
  Object get connectionRevision => _connection;

  void _requireConnection(Object connection) {
    if (_closed || !identical(connection, _connection)) {
      throw StateError('The group history connection changed.');
    }
  }

  Future<T> _write<T>(String id, Future<T> Function() action) {
    final result = (_writes[id] ?? Future<void>.value()).then((_) {
      if (_closed) throw StateError('Group history is closed.');
      return action();
    });
    _writes[id] = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<GroupHistoryReplica> _replica(String id) async {
    final existing = _replicas[id];
    if (existing != null) return existing;
    final opening = _openReplica(id);
    _replicas[id] = opening;
    try {
      final replica = await opening;
      if (!_closed && identical(_replicas[id], opening)) _replicas[id] = replica;
      return replica;
    } catch (_) {
      if (identical(_replicas[id], opening)) _replicas.remove(id);
      rethrow;
    }
  }

  /// Owners of groups this device is still joining (not stored yet): the
  /// profile the invitation named, which the signed root must be anchored to.
  final _ownerHints = <String, GroupMemberProfile>{};

  void hintOwner(String id, GroupMemberProfile owner) {
    while (_ownerHints.length >= 16 && !_ownerHints.containsKey(id)) {
      _ownerHints.remove(_ownerHints.keys.first);
    }
    _ownerHints[id] = owner;
  }

  void dropOwnerHint(String id) => _ownerHints.remove(id);

  /// Ordinary membership messages retain their original wire payload.
  /// A handoff needs the authenticated original root ID so a fresh device
  /// can verify history from the predecessor through the current owner.
  Future<String?> invitationRoot(GroupRecord group, String? proof) async {
    if (_closed || proof == null || group.memberAccounts.isEmpty) return null;
    final known = _replicas[group.groupId];
    if (known == null) return null;
    final replica = await known;
    if (_closed) return null;
    return replica.invitationRoot(group.ownerDeviceId, proof);
  }

  /// Pull only membership proofs until the invitation itself is verified.
  Future<int> pullMembership(
    String id,
    String peer, {
    required String? root,
    required bool Function() current,
  }) async {
    final connection = _connection;
    void check() {
      _requireConnection(connection);
      if (!_ownerHints.containsKey(id) || !current()) {
        throw StateError('The group invitation changed.');
      }
    }

    check();
    final replica = await _replica(id);
    check();
    if (root != null && replica.rootId != null && root != replica.rootId) {
      throw const FormatException('Group invitation root mismatch.');
    }
    return replica.pullFrom(
      _wire(id).remote(peer),
      carrierDeviceId: peer,
      invitation: (root: root, check: check),
    );
  }

  Future<GroupHistoryReplica> _openReplica(String id) async {
    final hinted = _ownerHints[id];
    final snapshot = hinted == null ? group(id) : null;
    final journal = await vault.openGroupHistory(id);
    final retainedRoot = await journal.readMembershipPage(limit: 1);
    // A retained root is authenticated by this vault's encryption and was
    // validated at import. New groups anchor to their approved owner profile.
    final owner = retainedRoot.isEmpty
        ? (hinted ?? snapshot!.memberProfileFor(snapshot.ownerDeviceId))
        : GroupMembershipRecord.fromEvent(
            retainedRoot.single,
          ).group.memberProfileFor(
            GroupMembershipRecord.fromEvent(
              retainedRoot.single,
            ).group.ownerDeviceId,
          );
    if (owner?.signingPublicKeyBase64 == null) {
      throw StateError(
        'The group owner needs a signed identity before history can synchronize.',
      );
    }
    return GroupHistoryReplica.restore(
      journal: journal,
      groupId: id,
      localDeviceId: identity().deviceId,
      trustedOwner: owner!,
      lists: lists,
      view: viewFor?.call(id),
      beforeAppend: persistLists,
      onImported: onEventImported == null
          ? null
          : (event) => onEventImported!(id, event),
    );
  }

  Future<GroupHistoryEvent> _sign(
    GroupHistoryJournal journal, {
    required String groupId,
    required String membershipId,
    required GroupEventKind kind,
    required Map<String, Object?> payload,
    int seenLamport = 0,
    void Function()? beforeSign,
  }) async {
    final me = identity();
    final previous = await journal.authorHead(me.deviceId);
    final latest = await journal.readPage(limit: 1);
    if (me.signingPublicKeyBase64 == null ||
        me.signingPrivateKeyBase64 == null) {
      throw StateError('Signing identity is unavailable.');
    }
    beforeSign?.call();
    return GroupHistoryEvent.sign(
      groupId: groupId,
      authorAccountId: me.accountId,
      authorDeviceId: me.deviceId,
      keyPair: SimpleKeyPairData(
        base64Decode(me.signingPrivateKeyBase64!),
        publicKey: SimplePublicKey(
          base64Decode(me.signingPublicKeyBase64!),
          type: KeyPairType.ed25519,
        ),
        type: KeyPairType.ed25519,
      ),
      sequence: (previous?.sequence ?? 0) + 1,
      previousEventId: previous?.eventId,
      lamport: max(latest.isEmpty ? 0 : latest.first.lamport, seenLamport) + 1,
      membershipId: membershipId,
      kind: kind,
      payload: payload,
    );
  }

  /// Whether the owner's signed membership history for [id] is held.
  Future<bool> hasSignedMembership(String id) =>
      _write(id, () async => (await _replica(id)).currentRecord != null);

  Future<GroupHistoryVisibility> historyVisibility(String id) async =>
      (await _replica(id)).currentRecord?.historyVisibility ??
      GroupHistoryVisibility.allRetained;

  /// Whether this device can sign a cutoff for an earlier removal that has
  /// none, because its journal holds history from that departed author.
  Future<bool> needsDepartureCheckpoints(String id) async {
    final replica = await _replica(id);
    for (final author in replica.membership.departuresMissingCheckpoints()) {
      if (await replica.journal.authorHead(author) != null) return true;
    }
    return false;
  }

  Future<GroupHistoryEvent?> prepareMembership(
    GroupRecord given, {
    GroupHistoryVisibility? visibility,
    void Function(String head)? validateDecision,
    GroupDeputyClaim? deputy,
    GroupOwnerMerge? merge,
    void Function()? validatePublication,
  }) => _prepareMembership(
    given,
    visibility: visibility,
    validateDecision: validateDecision,
    deputy: deputy,
    merge: merge,
    validatePublication: () {
      validatePublication?.call();
      merge?._check();
    },
  );

  Future<GroupHistoryEvent?> _prepareMembership(
    GroupRecord given, {
    GroupHistoryVisibility? visibility,
    void Function(String head)? validateDecision,
    GroupDeputyClaim? deputy,
    GroupOwnerMerge? merge,
    void Function()? validatePublication,
  }) => _write(given.groupId, () async {
    validatePublication?.call();
    // What is signed is the record as members hold it, never this device's
    // resolved view with its effective siblings.
    final base = given.signedView;
    final replica = await _replica(base.groupId);
    validatePublication?.call();
    if (replica.behind) {
      throw StateError('Waiting for the device lists of this group.');
    }
    final decision = deputy?.authority ?? replica.currentRecord;
    void checkDecision() {
      if (_closed ||
          decision == null ||
          validateDecision == null ||
          !(deputy?._current(replica) ?? replica.hasCurrentHead(decision.id))) {
        throw StateError('The group changed meanwhile; try again.');
      }
      validateDecision(decision.id);
    }

    if (validateDecision != null || deputy != null) {
      checkDecision();
      final signed = decision!.group;
      if ((deputy?.nextVersion ?? signed.membershipVersion + 1) !=
              base.membershipVersion ||
          !GroupMembershipHistory.sameMembership(
            signed,
            group(base.groupId).signedView,
          )) {
        throw StateError('The group changed meanwhile; try again.');
      }
    }
    // A resolution must be signed by its resulting owner. A deputy can
    // only become that owner via a validated account handoff.
    final fork = replica.hasMembershipConflict;
    final me = identity();
    if (fork &&
        (base.ownerDeviceId != me.deviceId ||
            (merge == null && deputy == null))) {
      throw StateError('Group membership conflict needs owner resolution.');
    }
    if (merge != null &&
        (!fork ||
            !identical(merge._replica, replica) ||
            deputy != null ||
            validateDecision != null ||
            visibility != null ||
            merge.group.groupId != base.groupId ||
            merge.group.membershipVersion != base.membershipVersion ||
            !GroupMembershipHistory.sameMembership(merge.group, base))) {
      throw StateError('The group changed meanwhile; try again.');
    }
    if (visibility != null && base.ownerDeviceId != me.deviceId) {
      throw StateError('Only the group owner can change history visibility.');
    }
    final existing = replica.matchingProof(base);
    if (existing != null) return existing;

    // Only a new signed record needs the graph snapshot and its boundaries.
    final unchanged = replica.membershipGuard();
    final history = replica.membership;
    final snapshot = history.forNextRecord(base);
    if (fork && snapshot.membershipVersion != history.nextVersion) {
      throw StateError('The group changed meanwhile; try again.');
    }
    if (history.heads.isEmpty && snapshot.ownerDeviceId != me.deviceId) {
      return null;
    }
    final parents = history.heads;
    final checkpoints = <String, GroupHistoryCheckpoint>{};
    final needsAdmissionBoundary =
        snapshot.activeMemberDeviceIds.any(
          (device) => history.nextAdmission(device) == null,
        ) ||
        snapshot.memberAccounts.any(
          (entry) =>
              entry.admission == null && !history.holdsAccount(entry.accountId),
        );
    final departedMembers = parents.isEmpty || needsAdmissionBoundary
        ? const <String>{}
        : {
            ...history.activeInSomeHead.difference(
              snapshot.activeMemberDeviceIds.toSet(),
            ),
            ...history.departingSiblings(snapshot),
          };
    final accountDeparture = parents.isEmpty || needsAdmissionBoundary
        ? null
        : history.accountDepartureFilter(snapshot);
    // Admission and departure fences use signed author-sequence checkpoints,
    // never wall clocks. New admissions need a boundary for every author;
    // removals need at least the departing author's last retained event.
    if (needsAdmissionBoundary || accountDeparture != null) {
      String? afterAuthor;
      while (true) {
        final authors = await replica.journal.authors(after: afterAuthor);
        if (authors.isEmpty) break;
        for (final author in authors) {
          final head = await replica.journal.authorHead(author);
          if (head != null &&
              (needsAdmissionBoundary ||
                  departedMembers.contains(author) ||
                  accountDeparture!(head.authorAccountId, author))) {
            checkpoints[author] = GroupHistoryCheckpoint(
              sequence: head.sequence,
              eventId: head.eventId,
            );
          }
        }
        afterAuthor = authors.last;
      }
    } else {
      for (final author in departedMembers) {
        final head = await replica.journal.authorHead(author);
        if (head != null) {
          checkpoints[author] = GroupHistoryCheckpoint(
            sequence: head.sequence,
            eventId: head.eventId,
          );
        }
      }
    }
    // Earlier removals may predate departure checkpoints. Any record signed
    // now carries this journal's head for those authors, so their authentic
    // pre-removal history becomes retrievable again (see
    // GroupMembershipHistory._departureCheckpoint).
    for (final author in history.departuresMissingCheckpoints()) {
      if (snapshot.hasActiveMember(author) || checkpoints.containsKey(author)) {
        continue;
      }
      final head = await replica.journal.authorHead(author);
      if (head != null) {
        checkpoints[author] = GroupHistoryCheckpoint(
          sequence: head.sequence,
          eventId: head.eventId,
        );
      }
    }
    // Ordinary role and roster edits need the same live publication
    // boundary as reviewed approvals, including during a pinned-list save.
    void validateWrite() {
      if (_closed || !unchanged()) {
        throw StateError('The group changed meanwhile; try again.');
      }
      validatePublication?.call();
      if (validateDecision != null) checkDecision();
    }

    final proof = await _sign(
      replica.journal,
      groupId: snapshot.groupId,
      membershipId: parents.isEmpty
          ? GroupMembershipRecord.rootReference(
              snapshot.groupId,
              me.signingPublicKeyBase64!,
            )
          : parents.first,
      kind: GroupEventKind.membership,
      beforeSign: validateWrite,
      payload: GroupMembershipRecord.payload(
        group: snapshot,
        parents: parents,
        historyVisibility:
            visibility ??
            (parents.isEmpty
                ? null
                : fork
                ? history.mergedVisibility
                : history.record(parents.first)?.historyVisibility) ??
            GroupHistoryVisibility.allRetained,
        admissions: {
          for (final device in snapshot.activeMemberDeviceIds)
            device: history.nextAdmission(device),
        },
        checkpoints: checkpoints,
      ),
    );
    final result = await replica.importMembership(
      proof,
      validateDecision: validateWrite,
    );
    // A signature alone is not a commit. Missing lists or parents mean
    // there is no corresponding journal record to project or distribute.
    if (result != GroupMembershipImport.accepted) {
      throw StateError('This group change could not be recorded.');
    }
    return proof;
  });

  /// Whether the signed membership of [id] has competing heads.
  Future<bool> hasConflict(String id) =>
      _write(id, () async => (await _replica(id)).hasMembershipConflict);

  /// Capture the signed fork and the owner's session before any signing.
  Future<GroupOwnerMerge?> ownerMerge(
    String id, {
    required bool Function() current,
  }) => _write(id, () async {
    final replica = await _replica(id);
    if (_closed || replica.behind || !current()) return null;
    final history = replica.membership;
    final candidate = history.mergedHeads();
    if (candidate == null || candidate.ownerDeviceId != identity().deviceId) {
      return null;
    }
    final unchanged = replica.membershipGuard();
    return GroupOwnerMerge._(
      replica,
      candidate,
      Set.unmodifiable(history.activeInSomeHead),
      () => !_closed && current() && unchanged(),
    );
  });

  /// Devices admitted by a record whose author is revoked in the local view.
  Future<Set<String>> devicesAdmittedByRevoked(String id) async =>
      (await _replica(id)).admittedByRevoked();

  /// Which of [ids] the journal of [id] holds.
  Future<Set<String>> retainedIdsOf(String id, List<String> ids) async =>
      ids.isEmpty ? <String>{} : (await _replica(id)).journal.retainedIds(ids);

  /// The last event of [deviceId] this device holds in the history of [id]:
  /// where a cutoff for a revoked device of this account can end.
  Future<GroupHistoryEvent?> authorHeadOf(String id, String deviceId) async =>
      (await _replica(id)).journal.authorHead(deviceId);

  /// Whether the history of [id] lacks device lists its records pin (a
  /// restart after a crash): a catch-up must fetch them before anything is
  /// signed.
  Future<bool> isBehind(String id) async => (await _replica(id)).behind;

  /// A single head, or a redundant fork whose heads all preserve the
  /// unique common authority. Real disagreements need the owner's merge.
  Future<GroupDeputyClaim?> deputyClaim(String id) => _write(id, () async {
    final replica = await _replica(id);
    if (replica.behind) return null;
    final history = replica.membership;
    final authority = history.current ?? history.deputyForkAuthority();
    if (authority == null) return null;
    return GroupDeputyClaim._(
      replica,
      authority,
      List.unmodifiable(history.heads),
      history.nextVersion,
    );
  });

  Future<({String grant, String? head})?> departureAuthority(
    String id,
    String deviceId,
    String? accountId,
  ) => _write(id, () async {
    final replica = await _replica(id);
    return _closed ? null : replica.departureAuthority(deviceId, accountId);
  });

  /// Publish only a current, fully reconstructed invitation. The visitor
  /// uses the head synchronously under the same serialized writer.
  Future<void> visitInvitation(
    String id,
    String invitation,
    String? root,
    String issuer,
    GroupMemberProfile recipient,
    String? accountKey,
    void Function(GroupMembershipRecord head) visit,
  ) => _write(id, () async {
    final replica = await _replica(id);
    if (_closed || (root != null && root != replica.rootId)) return;
    final head = replica.invitationHead(
      invitation,
      recipient,
      accountKey,
      issuer: issuer,
    );
    if (head != null) visit(head);
  });

  /// The current signed membership record of [id], if any.
  Future<GroupMembershipRecord?> currentMembership(String id) =>
      _write(id, () async => (await _replica(id)).currentRecord);

  /// An imported proof may be valid yet belong to a superseded or revoked
  /// branch. Keep a single verified head and its live device evidence pinned
  /// across the asynchronous handoff to the controller. An explicit
  /// [proofId] retrieves only that signed ancestor for a removal retry.
  Future<
    ({
      GroupMembershipRecord head,
      bool Function() current,
      bool Function(ContactRecord, bool) mayDeliver,
    })?
  >
  membershipPublication(String id, {String? proofId}) => _write(id, () async {
    final replica = await _replica(id);
    final head = replica.publishableHead(proofId: proofId);
    if (_closed || head == null) return null;
    final unchanged = replica.membershipGuard();
    bool current() => !_closed && unchanged();
    return (
      head: head,
      current: current,
      mayDeliver: (peer, departing) =>
          current() && replica.mayDeliverMembership(head, peer, departing),
    );
  });

  /// A pending device review must name the exact signed membership from
  /// which the displayed group was resolved.
  Future<String?> reviewMembershipHead(GroupRecord expected) async {
    String? id;
    await visitCurrentMembership(expected.groupId, (record) {
      final signed = record.group;
      if (signed.membershipVersion == expected.membershipVersion &&
          GroupMembershipHistory.sameMembership(signed, expected.signedView)) {
        id = record.id;
      }
    });
    return id;
  }

  /// Use the accepted head synchronously while this group's writes are
  /// serialized. The visitor must not await or re-enter the group writer.
  Future<void> visitCurrentMembership(
    String id,
    void Function(GroupMembershipRecord) visit,
  ) => _write(id, () async {
    final replica = await _replica(id);
    if (_closed || replica.behind) return;
    final head = replica.currentRecord;
    if (head != null) visit(head);
  });

  /// [deviceLists]: the lists the record pins (they travel beside the proof).
  /// Missing lists are not an error: the caller parks the record.
  Future<GroupMembershipImport> importMembership(
    String id,
    String encoded, {
    List<AccountDeviceList> deviceLists = const [],
    ({String? root, void Function() check})? invitation,
  }) => _write(id, () async {
    invitation?.check();
    final proof = GroupHistoryEvent.decode(encoded);
    final replica = await _replica(id);
    invitation?.check();
    final expected = invitation?.root;
    if (expected != null) {
      final known = replica.rootId;
      if ((known != null && known != expected) ||
          (known == null &&
              proof.eventId != expected &&
              GroupMembershipRecord.fromEvent(proof).parents.isEmpty)) {
        throw const FormatException('Group invitation root mismatch.');
      }
    }
    for (final list in deviceLists.take(16)) {
      replica.lists.put(list);
    }
    // Recover the durable signed prefix first. A duplicate invitation in
    // that prefix cannot establish a current grant while pins are missing.
    if (invitation != null && replica.behind) {
      return GroupMembershipImport.missingDeviceLists;
    }
    final result = await replica.importMembership(
      proof,
      validateDecision: invitation?.check,
    );
    if (result == GroupMembershipImport.missingParents) {
      throw StateError('Group history needs earlier membership records.');
    }
    return result;
  });

  /// A queued write may cross a membership change after preparing the
  /// signed roster, or a revocation while reading the journal. Keep the
  /// exact proof and live device view until the append is dispatched.
  void Function() _messagePublication(
    GroupHistoryReplica replica,
    GroupRecord snapshot,
    String proof,
  ) {
    final id = snapshot.groupId;
    final author = identity();
    final view = viewFor?.call(id);
    final current = replica.projectionAuthority(view);
    if (current == null ||
        !replica.hasCurrentHead(proof) ||
        replica.localDeviceId != author.deviceId) {
      throw StateError('The group membership changed.');
    }
    void check() {
      if (_closed || !current() || !identical(view, viewFor?.call(id))) {
        throw StateError('The group membership changed.');
      }
      final me = identity();
      final live = group(id);
      if (author.deviceId != me.deviceId ||
          author.accountId != me.accountId ||
          author.publicKeyBase64 != me.publicKeyBase64 ||
          author.signingPublicKeyBase64 != me.signingPublicKeyBase64 ||
          live.membershipVersion != snapshot.membershipVersion ||
          live.localRemovedAt != null ||
          !live.hasActiveMember(me.deviceId)) {
        throw StateError('The group membership changed.');
      }
    }

    check();
    return check;
  }

  /// [seenLamport]: the highest place this device has seen in the group
  /// from live messages not yet in its journal; the new event goes after
  /// it, so a reply orders after what it answers.
  Future<GroupHistoryEvent?> recordOutgoing(
    GroupRecord snapshot,
    ChatMessage message, {
    int seenLamport = 0,
  }) async {
    final membership = await prepareMembership(snapshot);
    if (membership == null) {
      throw StateError('Waiting for the owner’s signed membership history.');
    }
    return _write(snapshot.groupId, () async {
      final replica = await _replica(snapshot.groupId);
      final check = _messagePublication(replica, snapshot, membership.eventId);
      final existing = await replica.journal.sourceMessage(
        message.senderDeviceId,
        message.id,
      );
      check();
      if (existing != null) {
        return existing;
      }
      if (!message.outbound ||
          message.senderDeviceId != identity().deviceId ||
          message.attachment != null ||
          message.groupFile != null) {
        return null;
      }
      final event = await _sign(
        replica.journal,
        groupId: snapshot.groupId,
        membershipId: membership.eventId,
        kind: GroupEventKind.message,
        beforeSign: check,
        seenLamport: seenLamport,
        payload: {
          'messageId': message.id,
          'body': message.body,
          'createdAt': message.createdAt.toUtc().toIso8601String(),
          'senderDisplayName': message.senderDisplayName,
          'replyToMessageId': message.replyToMessageId,
          'replySnippet': message.replySnippet,
          'replySenderDeviceId': message.replySenderDeviceId,
          'replySenderDisplayName': message.replySenderDisplayName,
          if (message.poll != null) 'poll': message.poll!.toJson(),
          if (message.pollVote != null) 'pollVote': message.pollVote!.toJson(),
          if (message.pollClosed) 'pollClosed': true,
          if (message.pollClosedCheckpoint.isNotEmpty || message.pollClosed)
            'pollClosedCheckpoint': message.pollClosedCheckpoint,
        },
      );
      await replica.importEvent(
        event,
        carrierDeviceId: replica.localDeviceId,
        validatePublication: check,
      );
      return event;
    });
  }

  final _searches = <String, Object>{};

  /// Mutation terms index the original event, whose live projection still
  /// decides the displayed body. Stop superseded work before publication,
  /// including after a file manifest or message mutation read.
  Future<void> searchAndProject(
    String id,
    String query, {
    int limit = 64,
  }) async {
    _searches.remove(id);
    final trimmed = query.trim();
    if (_closed ||
        trimmed.isEmpty ||
        limit <= 0 ||
        group(id).localRemovedAt != null) {
      return;
    }
    final request = _searches[id] = Object();
    bool active() => !_closed && identical(_searches[id], request);
    try {
      final replica = await _replica(id);
      if (!active()) return;
      final view = viewFor?.call(id);
      final allowed = replica.projectionAuthority(view);
      if (allowed == null) return;
      bool current() =>
          active() &&
          allowed() &&
          identical(viewFor?.call(id), view) &&
          group(id).localRemovedAt == null;
      final ids = await replica.journal.searchIds(
        trimmed,
        limit: min(limit, 128),
      );
      await _visitIndexed(replica.journal, ids, current, (event) async {
        if (event.kind == GroupEventKind.attachment) {
          final manifest = await fileForPeer(
            id,
            event.eventId,
            replica.localDeviceId,
          );
          if (current() && manifest != null) {
            onAttachment?.call(id, event, manifest);
          }
        } else if (event.kind == GroupEventKind.message) {
          await _projectOriginal(id, replica, event, stillWanted: current);
        }
      });
    } finally {
      if (identical(_searches[id], request)) _searches.remove(id);
    }
  }

  /// IDs come from the append-only worker index in batches of at most
  /// 128. A read may stop at the byte limit before consuming all IDs.
  Future<void> _visitIndexed(
    GroupHistoryJournal journal,
    List<String> ids,
    bool Function() current,
    Future<void> Function(GroupHistoryEvent event) visit,
  ) async {
    var start = 0;
    while (start < ids.length && current()) {
      final events = await journal.readEvents(
        start == 0 ? ids : ids.sublist(start),
      );
      if (events.isEmpty) break;
      for (final event in events) {
        if (!current()) return;
        if (start >= ids.length || ids[start++] != event.eventId) {
          throw StateError('Unexpected group journal row.');
        }
        await visit(event);
      }
    }
  }

  /// Give pre-journal outgoing text an authenticated event without inventing
  /// proofs for messages authored by another device. Re-running this is safe:
  /// [recordOutgoing] skips source messages already retained in the journal.
  Future<int> migrateLegacyOutgoing(
    GroupRecord snapshot,
    Iterable<ChatMessage> messages,
  ) async {
    var migrated = 0;
    for (final message in messages) {
      if (!message.outbound ||
          message.senderDeviceId != identity().deviceId ||
          message.body.trim().isEmpty ||
          message.attachment != null ||
          message.groupFile != null) {
        continue;
      }
      final before = await (await _replica(
        snapshot.groupId,
      )).journal.sourceMessage(message.senderDeviceId, message.id);
      await recordOutgoing(snapshot, message);
      if (before == null) migrated++;
    }
    return migrated;
  }

  GroupHistoryWire _wire(String id) => _wires.putIfAbsent(
    id,
    () => GroupHistoryWire(
      groupId: id,
      localExchange: () => _replica(id),
      send: (peer, payload) => send(id, peer, payload),
    ),
  );

  /// The other devices of the member account that [deviceId] belongs to.
  Set<String> _siblingIds(GroupRecord snapshot, String deviceId) {
    final accountId = snapshot.memberProfileFor(deviceId)?.accountId;
    if (accountId == null ||
        !snapshot.memberAccounts.any((e) => e.accountId == accountId)) {
      return const {};
    }
    return {
      for (final id in snapshot.activeMemberDeviceIds)
        if (snapshot.memberProfileFor(id)?.accountId == accountId) id,
    };
  }

  bool _ownAccountSibling(GroupRecord snapshot, String senderDeviceId) =>
      senderDeviceId != identity().deviceId &&
      _siblingIds(snapshot, identity().deviceId).contains(senderDeviceId);

  Set<String> _accountIdsOf(GroupRecord snapshot) => {
    for (final entry in snapshot.memberAccounts) entry.accountId,
  };

  /// Archive display, edits and reactions all see the same authorized
  /// original and mutations, including changes by another account device.
  /// Project only after the final byte- and row-bounded page. In particular
  /// a later tombstone cannot be hidden behind a large reaction history.
  Future<GroupMessageProjection?> _authorizedProjection(
    GroupHistoryReplica replica,
    GroupRecord snapshot,
    GroupHistoryEvent original, {
    bool requireMutation = false,
    bool Function()? stillWanted,
  }) async {
    if (original.kind != GroupEventKind.message ||
        original.payload['body'] is! String) {
      return null;
    }
    final view = viewFor?.call(snapshot.groupId);
    final allowed = replica.projectionAuthority(view);
    if (allowed == null) return null;
    bool current() =>
        !_closed &&
        allowed() &&
        identical(viewFor?.call(snapshot.groupId), view) &&
        stillWanted?.call() != false;
    // A departed account still counts for earlier edits by its devices.
    final account =
        _accountIdsOf(snapshot).contains(original.authorAccountId) ||
        replica
            .accountIdsAt(original.membershipId)
            .contains(original.authorAccountId);
    final reducer = GroupMutationReducer(
      original,
      accountIdsAt: (event) => replica.accountIdsAt(event.membershipId),
    );
    String? after;
    do {
      final page = await replica.journal.readMutationPage(
        original.eventId,
        author: account ? null : original,
        afterEventId: after,
      );
      if (!current()) return null;
      if (after == null &&
          ((requireMutation && page.events.isEmpty) ||
              !await replica.canProject(original))) {
        return null;
      }
      final permitted = <GroupHistoryEvent>[];
      for (final mutation in page.events) {
        if (await replica.canProject(mutation)) permitted.add(mutation);
      }
      if (!current()) return null;
      reducer.add(permitted);
      after = page.next;
    } while (after != null);
    return reducer.finish();
  }

  Future<
    ({
      String membershipId,
      GroupHistoryEvent original,
      GroupMessageProjection projection,
      void Function() check,
    })
  >
  _prepareMutation(
    GroupHistoryReplica replica,
    GroupRecord snapshot,
    ChatMessage message, {
    required bool requireAuthor,
  }) async {
    final proof = replica.matchingProof(snapshot.signedView);
    if (proof == null) throw StateError('Waiting for signed group history.');
    final current = _messagePublication(replica, snapshot, proof.eventId);
    void check() {
      current();
      if (requireAuthor &&
          message.senderDeviceId != replica.localDeviceId &&
          !_ownAccountSibling(
            group(snapshot.groupId),
            message.senderDeviceId,
          )) {
        throw StateError('The author is no longer on this account.');
      }
    }

    check();
    final original = await replica.journal.sourceMessage(
      message.senderDeviceId,
      message.id,
    );
    if (original == null) throw StateError('Waiting for signed group history.');
    final projection = await _authorizedProjection(replica, snapshot, original);
    check();
    if (projection == null || projection.deleted) {
      throw StateError('This message is no longer available.');
    }
    return (
      membershipId: proof.eventId,
      original: original,
      projection: projection,
      check: check,
    );
  }

  Future<void> mutateMessage(
    GroupRecord snapshot,
    ChatMessage message, {
    String? body,
    required bool delete,
  }) async {
    if (snapshot.localRemovedAt != null ||
        !snapshot.hasActiveMember(identity().deviceId) ||
        message.conversationId != snapshot.groupId ||
        !(message.outbound && message.senderDeviceId == identity().deviceId ||
            _ownAccountSibling(snapshot, message.senderDeviceId)) ||
        message.hasAttachment ||
        message.groupFile != null ||
        message.deleted) {
      throw StateError(
        'Only your own active group text messages can be changed.',
      );
    }
    if (!delete && (body == null || body.trim().isEmpty)) {
      throw ArgumentError('The edited message cannot be empty.');
    }
    // Only the original author may sign retained pre-upgrade outgoing text.
    if (message.senderDeviceId == identity().deviceId) {
      await recordOutgoing(snapshot, message);
    }
    await _write(snapshot.groupId, () async {
      final replica = await _replica(snapshot.groupId);
      final change = await _prepareMutation(
        replica,
        snapshot,
        message,
        requireAuthor: true,
      );
      final mutation = await _sign(
        replica.journal,
        groupId: snapshot.groupId,
        membershipId: change.membershipId,
        beforeSign: change.check,
        kind: delete ? GroupEventKind.deletion : GroupEventKind.edit,
        payload: {
          'targetEventId': change.original.eventId,
          'changedAt': DateTime.now().toUtc().toIso8601String(),
          if (!delete) 'body': body!.trim(),
        },
      );
      await replica.importEvent(
        mutation,
        carrierDeviceId: replica.localDeviceId,
        validatePublication: change.check,
      );
    });
    await projectPage(snapshot.groupId);
  }

  Future<void> toggleReaction(
    GroupRecord snapshot,
    ChatMessage message, {
    required String emoji,
  }) async {
    final trimmed = emoji.trim();
    if (trimmed.isEmpty || trimmed.length > 32) {
      throw ArgumentError('Invalid reaction.');
    }
    if (snapshot.localRemovedAt != null ||
        !snapshot.hasActiveMember(identity().deviceId) ||
        message.conversationId != snapshot.groupId ||
        message.groupFile != null ||
        message.attachment != null) {
      throw StateError('This group message cannot receive reactions.');
    }
    await recordOutgoing(snapshot, message);
    await _write(snapshot.groupId, () async {
      final replica = await _replica(snapshot.groupId);
      final change = await _prepareMutation(
        replica,
        snapshot,
        message,
        requireAuthor: false,
      );
      // One reaction per account: it is mine if any of my devices set it.
      final mine = {
        replica.localDeviceId,
        ..._siblingIds(group(snapshot.groupId), replica.localDeviceId),
      };
      final active =
          change.projection.reactions[trimmed]?.any(mine.contains) ?? false;
      final reaction = await _sign(
        replica.journal,
        groupId: snapshot.groupId,
        membershipId: change.membershipId,
        beforeSign: change.check,
        kind: GroupEventKind.reaction,
        payload: {
          'targetEventId': change.original.eventId,
          'changedAt': DateTime.now().toUtc().toIso8601String(),
          'emoji': trimmed,
          'active': !active,
        },
      );
      await replica.importEvent(
        reaction,
        carrierDeviceId: replica.localDeviceId,
        validatePublication: change.check,
      );
    });
    await projectPage(snapshot.groupId);
  }

  /// Tells [peer] this device's history of [id] changed. [heads] (author
  /// → newest sequence held here) lets a peer that has them all skip the
  /// pull.
  ///
  /// [passTo]: members this device cannot reach, whom [peer] is asked to
  /// tell in turn.
  Future<void> announceChange(
    String id,
    String peer, {
    Map<String, int> heads = const {},
    List<String> passTo = const [],
    // Sent because another member asked (it cannot reach [peer]).
    bool asked = false,
    // An explicit publication can use a durable delivery route without
    // changing ordinary online-only notices or their on-wire meaning.
    Future<void> Function(String groupId, String peer, Map<String, Object?> payload)?
    sendVia,
  }) => (sendVia ?? send)(id, peer, {
    'version': 1,
    'groupId': id,
    'type': 'changed',
    if (heads.isNotEmpty) 'heads': heads,
    if (passTo.isNotEmpty) 'passTo': passTo,
    if (asked) 'asked': true,
  });

  /// Most authors named in one announcement.
  static const int maxAnnouncedHeads = groupNoticeLimit;

  /// The newest sequence this device holds from each of [authors].
  Future<Map<String, int>> authorHeads(
    String id,
    Iterable<String> authors,
  ) async {
    final replica = await _replica(id);
    final windows = await replica.journal.authorWindows(
      authors.take(maxAnnouncedHeads),
    );
    return {for (final row in windows.entries) row.key: row.value.newest};
  }

  /// Whether [heads] (from an announcement) name anything this device does
  /// not hold yet. Malformed ones count as new, so the pull decides.
  Future<bool> hasNewerThanHeld(String id, Object? heads) async {
    if (heads is! Map || heads.isEmpty || heads.length > maxAnnouncedHeads) {
      return true;
    }
    final announced = <String, int>{};
    for (final MapEntry(key: author, value: sequence) in heads.entries) {
      if (author is! String ||
          author.isEmpty ||
          author.length > 128 ||
          sequence is! int ||
          sequence < 1 ||
          sequence > groupEventMaxCounter) {
        return true;
      }
      announced[author] = sequence;
    }
    final replica = await _replica(id);
    final held = await replica.journal.authorWindows(announced.keys);
    return GroupSyncInventory.needsPull(announced, held);
  }

  Future<bool> handle(String id, String peer, Map<String, Object?> payload) {
    final snapshot = group(id);
    if (_closed ||
        snapshot.localRemovedAt != null ||
        !snapshot.hasActiveMember(identity().deviceId) ||
        !snapshot.hasActiveMember(peer)) {
      return Future.value(false);
    }
    return _wire(id).handle(peer, payload);
  }

  Future<int>? activePull(String id, String peer) =>
      _pulls[jsonEncode([id, peer])];

  Future<int> synchronize(String id, String peer) {
    final key = jsonEncode([id, peer]);
    return _pulls.putIfAbsent(key, () {
      final connection = _connection;
      void check() => _requireConnection(connection);
      final result = () async {
        check();
        final snapshot = group(id);
        if (snapshot.localRemovedAt != null ||
            !snapshot.hasActiveMember(identity().deviceId) ||
            !snapshot.hasActiveMember(peer)) {
          throw StateError('Group history is not available to this peer.');
        }
        final replica = await _replica(id);
        check();
        // A missing retained list forbids signing. The authenticated pull
        // itself is how we recover that list after an interrupted save.
        // The peer may already have the owner's resolution. Do not try to
        // sign the local projection while the effective heads disagree.
        if (!replica.behind && !replica.hasMembershipConflict) {
          await prepareMembership(snapshot);
          check();
        }
        final incoming = replica.incomingRows;
        final int count;
        try {
          count = await replica.pullFrom(
            _wire(id).remote(peer),
            carrierDeviceId: peer,
            checkConnection: check,
          );
          check();
        } catch (error, stack) {
          // A lost response must not hide an earlier durable page until
          // reconnect. Projection reads the current local journal only.
          if (!_closed && incoming != replica.incomingRows) {
            _invalidatePages(id);
            try {
              await restoreCurrentProjection(id);
            } catch (_) {
              // Preserve the original pull failure. The journal remains
              // available for the next local restore or peer.
            }
          }
          Error.throwWithStackTrace(error, stack);
        }
        if (incoming != replica.incomingRows) _invalidatePages(id);
        await restoreCurrentProjection(id);
        return count;
      }();
      unawaited(
        result.then<void>(
          (_) {
            if (identical(_pulls[key], result)) _pulls.remove(key);
          },
          onError: (Object _, StackTrace _) {
            if (identical(_pulls[key], result)) _pulls.remove(key);
          },
        ),
      );
      return result;
    });
  }

  void _invalidatePages(String id) {
    _revisions[id] = Object();
    _projectedHeads.remove(id);
  }

  Future<String?> projectPage(String id, {String? beforeEventId}) =>
      _projectPage(id, beforeEventId: beforeEventId);

  Future<String?> _projectPage(
    String id, {
    String? beforeEventId,
    bool restoreMutations = false,
  }) async {
    if (_closed || group(id).localRemovedAt != null) return null;
    final replica = await _replica(id);
    if (_closed) return null;
    final incoming = replica.incomingRows;
    final view = viewFor?.call(id);
    final valid = replica.projectionAuthority(view);
    if (valid == null) return null;
    bool current() =>
        !_closed &&
        valid() &&
        identical(viewFor?.call(id), view) &&
        identity().deviceId == replica.localDeviceId &&
        group(id).localRemovedAt == null;
    final page = await replica.journal.readConversationPage(
      beforeEventId: beforeEventId,
    );
    for (final event in page.events.reversed) {
      if (!current()) return null;
      if (event.kind == GroupEventKind.attachment) {
        final manifest = await fileForPeer(
          id,
          event.eventId,
          replica.localDeviceId,
        );
        if (!current()) return null;
        if (manifest != null) onAttachment?.call(id, event, manifest);
      } else {
        await _projectOriginal(id, replica, event);
      }
    }
    if (!current()) return null;
    if (restoreMutations && await replica.journal.hasMutations()) {
      if (!current()) return null;
      final projected = {
        if (replica.incomingRows == incoming)
          for (final row in page.events) row.eventId,
      };
      await _restoreMutations(id, replica, projected, current);
    }
    if (!current()) return null;
    if (beforeEventId == null && replica.incomingRows == incoming) {
      _projectedHeads[id] = (
        next: page.next,
        current: () => replica.incomingRows == incoming && current(),
      );
    }
    return page.next;
  }

  /// A durable edit, reaction or deletion can fall behind the newest
  /// page before the vault projection is saved. Repair retained messages
  /// on local open and after both complete and interrupted exchanges.
  Future<void> restoreCurrentProjection(String id) async {
    await _projectPage(id, restoreMutations: true);
  }

  Future<void> _restoreMutations(
    String id,
    GroupHistoryReplica replica,
    Set<String> projected,
    bool Function() current,
  ) async {
    final retained = retainedMessages(id).toList(growable: false);
    for (var start = 0; start < retained.length && current(); start += 128) {
      final sources = [
        for (var i = start; i < min(start + 128, retained.length); i++)
          if (!retained[i].deleted)
            (retained[i].senderDeviceId, retained[i].id),
      ];
      if (sources.isEmpty) continue;
      final ids = await replica.journal.mutatedSourceIds(sources);
      final missing = [
        for (final eventId in ids)
          if (!projected.contains(eventId)) eventId,
      ];
      await _visitIndexed(
        replica.journal,
        missing,
        current,
        (event) => _projectOriginal(
          id,
          replica,
          event,
          requireMutation: true,
          stillWanted: current,
        ),
      );
    }
  }

  Future<void> _projectOriginal(
    String id,
    GroupHistoryReplica replica,
    GroupHistoryEvent original, {
    bool requireMutation = false,
    bool Function()? stillWanted,
  }) async {
    if (_closed) return;
    final view = viewFor?.call(id);
    final current = replica.projectionAuthority(view);
    if (current == null) return;
    final projection = await _authorizedProjection(
      replica,
      group(id),
      original,
      requireMutation: requireMutation,
      stillWanted: stillWanted,
    );
    if (_closed ||
        stillWanted?.call() == false ||
        !current() ||
        !identical(viewFor?.call(id), view) ||
        identity().deviceId != replica.localDeviceId) {
      return;
    }
    final latest = group(id);
    if (latest.localRemovedAt != null ||
        !latest.hasActiveMember(replica.localDeviceId)) {
      return;
    }
    if (projection != null) {
      onMessage(id, projection);
    }
  }

  Future<void> close() async {
    _closed = true;
    for (final wire in _wires.values) {
      wire.close();
    }
    await Future.wait(_writes.values);
    await vault.closeGroupHistory();
  }

  void onConnectivityChanged() {
    // Requests accepted by the old transport may never receive a response.
    // Also retire pulls awaiting a local read before their first request.
    _connection = Object();
    for (final wire in _wires.values) {
      wire.close();
    }
    _wires.clear();
    _pulls.clear();
  }
}

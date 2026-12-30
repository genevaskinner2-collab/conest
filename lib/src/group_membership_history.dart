import 'dart:convert';

import 'package:crypto/crypto.dart' as hashes;

import 'account/account_model.dart';
import 'group_account_member.dart';
import 'group_accounts.dart';
import 'group_admission_graph.dart';
import 'group_authority_core.dart';
import 'group_departure.dart';
import 'group_history_event.dart';
import 'models.dart';

enum GroupHistoryVisibility { allRetained, sinceAdmission }

/// [missingDeviceLists]: the record pins a device list this device does not
/// have yet. Retriable like [missingParents]; never a refusal.
enum GroupMembershipImport {
  accepted,
  duplicate,
  missingParents,
  missingDeviceLists,
}

class GroupHistoryCheckpoint {
  const GroupHistoryCheckpoint({required this.sequence, required this.eventId});

  final int sequence;
  final String eventId;

  Map<String, Object?> toJson() => {'sequence': sequence, 'eventId': eventId};
}

/// Owner/admin-signed membership evidence carried beside historical events.
/// Its enclosing event uses the first parent as its membership reference, or
/// [rootReference] for a root explicitly anchored by the approved group owner.
class GroupMembershipRecord {
  GroupMembershipRecord._(
    this.proof,
    this.parents,
    this.historyVisibility,
    this.admissions,
    this.checkpoints,
  );

  final GroupHistoryEvent proof;
  final List<String> parents;
  final GroupHistoryVisibility historyVisibility;

  /// Resolved admission record IDs. Null wire references mean this record.
  final Map<String, String> admissions;
  final Map<String, GroupHistoryCheckpoint> checkpoints;
  String get id => proof.eventId;

  /// The record that admitted [entry]'s account.
  String accountAdmission(GroupAccountMember entry) => entry.admission ?? id;

  // Return a fresh snapshot: GroupRecord currently owns mutable lists. The
  // signed event's deeply immutable payload remains the authority.
  GroupRecord get group => GroupRecord.fromJson(
    Map<String, dynamic>.from(proof.payload['group'] as Map)
      ..remove('mirroredVia'),
  );

  static String rootReference(String groupId, String ownerSigningKey) => hashes
      .sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'conest.group-membership-root.v1',
            groupId,
            ownerSigningKey,
          ]),
        ),
      )
      .toString();

  static Map<String, Object?> payload({
    required GroupRecord group,
    required List<String> parents,
    required GroupHistoryVisibility historyVisibility,
    required Map<String, String?> admissions,
    Map<String, GroupHistoryCheckpoint> checkpoints = const {},
  }) {
    final snapshot = group.toJson()
      ..remove('localRemovedAt')
      ..remove('mirroredVia');
    return {
      'group': snapshot,
      'parents': List<String>.of(parents)..sort(),
      'historyVisibility': historyVisibility.name,
      'admissions': admissions,
      'checkpoints': {
        for (final entry in checkpoints.entries)
          entry.key: entry.value.toJson(),
      },
    };
  }

  factory GroupMembershipRecord.fromEvent(GroupHistoryEvent proof) {
    if (proof.kind != GroupEventKind.membership) {
      throw const FormatException('Expected a signed membership event.');
    }
    try {
      final data = proof.payload;
      final parents = (data['parents'] as List).cast<String>();
      final rawAdmissions = (data['admissions'] as Map).cast<String, String?>();
      final checkpoints = <String, GroupHistoryCheckpoint>{};
      for (final entry in (data['checkpoints'] as Map).entries) {
        final value = entry.value as Map;
        final sequence = value['sequence'] as int;
        final id = value['eventId'] as String;
        if (sequence < 1 || sequence > groupEventMaxCounter || !_digest(id)) {
          throw const FormatException('Invalid admission checkpoint.');
        }
        checkpoints[entry.key as String] = GroupHistoryCheckpoint(
          sequence: sequence,
          eventId: id,
        );
      }
      final record = GroupMembershipRecord._(
        proof,
        List.unmodifiable(parents),
        GroupHistoryVisibility.values.byName(
          data['historyVisibility'] as String,
        ),
        Map.unmodifiable({
          for (final entry in rawAdmissions.entries)
            entry.key: entry.value ?? proof.eventId,
        }),
        Map.unmodifiable(checkpoints),
      );
      final group = record.group;
      final rawGroup = data['group'] as Map;
      final rawAccounts = rawGroup['memberAccounts'];
      final rawConfirm = rawGroup['confirmNewDevices'];
      if (GroupAccountMember.tryParseAll(rawAccounts) == null ||
          (rawAccounts is List ? rawAccounts.length : 0) !=
              group.memberAccounts.length ||
          (rawConfirm != null && rawConfirm is! bool)) {
        throw const FormatException('Invalid account members.');
      }
      final active = group.activeMemberDeviceIds.toSet();
      if (data.length != 5 ||
          parents.length > 16 ||
          parents.toSet().length != parents.length ||
          !parents.every(_digest) ||
          checkpoints.length > 256 ||
          group.groupId != proof.groupId ||
          group.membershipVersion < 1 ||
          group.activeMemberDeviceIds.length > 16 ||
          group.memberProfiles.length > 256 ||
          group.localRemovedAt != null ||
          record.admissions.length != active.length ||
          !active.every(record.admissions.containsKey) ||
          !record.admissions.values.every(_digest)) {
        throw const FormatException('Invalid membership snapshot.');
      }
      for (final device in active) {
        final member = group.memberProfileFor(device);
        if (member == null ||
            member.signingPublicKeyBase64 == null ||
            base64Decode(member.signingPublicKeyBase64!).length != 32 ||
            base64Decode(member.publicKeyBase64).length != 32 ||
            member.irohEndpointId !=
                base64Decode(member.signingPublicKeyBase64!)
                    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
                    .join()) {
          throw const FormatException(
            'Membership requires pinned signing and transport identities.',
          );
        }
      }
      return record;
    } on TypeError {
      throw const FormatException('Invalid membership fields.');
    } on ArgumentError {
      throw const FormatException('Invalid membership fields.');
    }
  }
}

typedef _AccountDeparture = ({
  String parent,
  String accountId,
  bool left,
  bool Function(String device) applies,
});

typedef _GrantPlan = ({
  bool account,
  GroupDepartureVerdict verdict,
  List<GroupHistoryCheckpoint> checkpoints,
});

/// Authenticated membership DAG. Missing dependencies are retriable; competing
/// heads freeze history serving until the owner of their common ancestor signs
/// a resolution. An ordinary carrier cannot grant itself membership.
///
/// Persist proofs in the journal before advertising them as durable. Rebuild
/// this index by importing retained proofs in dependency order on restart.
class GroupMembershipHistory {
  GroupMembershipHistory({
    required this.groupId,
    required this.trustedOwner,
    PinnedListStore? lists,
    this.view,
    this.chainAdmits,
  }) : lists = lists ?? PinnedListStore();

  final String groupId;
  final GroupMemberProfile trustedOwner;

  /// Device lists by digest. Shared with every fork and (per account) with
  /// the other groups of this device.
  final PinnedListStore lists;

  /// The device lists seen so far. Used only to decide message events; a
  /// membership record is never accepted or refused because of it.
  final DeviceListView? view;

  /// Whether [event], by an author whose events end at [cutoff], is on the
  /// author's `previousEventId` chain below the cutoff event (a revoked
  /// author's backdated fill-ins must not count). Null means unknown, which
  /// fails closed for such authors.
  final Future<bool> Function(
    GroupHistoryEvent event,
    GroupHistoryCheckpoint cutoff,
  )?
  chainAdmits;
  final _records = <String, GroupMembershipRecord>{};
  final _heads = <String>{};
  // What each record's ancestry says about accounts and identities. A pure
  // function of the record and its ancestors, so acceptance never depends on
  // the order records arrived in.
  final _facts = <String, _Facts>{};
  final _groups = <String, GroupRecord>{};
  // A record's parents must be imported before it and never change, so its
  // ancestor set and departures are fixed once computed. canReceive runs per
  // history event, so these avoid re-walking the DAG and re-decoding groups.
  final _ancestorCache = <String, Set<String>>{};
  int _cachedAncestorCount = 0;
  final _departureCache = <String, Map<String, List<String>>>{};
  final _accountDepartures = <String, Map<String, List<_AccountDeparture>>>{};
  final _activeCache = <String, Set<String>>{};
  final _departureEpochs =
      <(String, String, String), GroupHistoryCheckpoint?>{};
  String? _repairHead;
  Set<String> _missingRepairs = const {};
  // Keep one signed head and bound both the keys and retained checkpoint
  // references. An event's signature, chain and live cutoff are never cached.
  String? _grantHead;
  final _grantPlans = <(String, String, String, bool), _GrantPlan>{};
  int _grantCheckpointCount = 0;
  Future<void> _tail = Future.value();

  /// Competing heads that count. A head whose branch holds a record signed
  /// by a device that is revoked (in the DAG, or in the local view) does not
  /// count: it is kept, never merged and never a reason to freeze the group,
  /// so a revoked device cannot fork the group by signing on old parents.
  bool get hasConflict => _heads.length > 1 && _effectiveHeads.length > 1;

  /// The heads a record signed now has as parents: the effective ones, at
  /// most [maxMergeParents] (the newest first), sorted.
  List<String> get heads {
    final effective = _effectiveHeads;
    if (effective.length <= maxMergeParents) return effective;
    final byVersion = List<String>.of(effective)
      ..sort((a, b) {
        final c = groupOf(
          _records[b]!,
        ).membershipVersion.compareTo(groupOf(_records[a]!).membershipVersion);
        return c != 0 ? c : a.compareTo(b);
      });
    return byVersion.take(maxMergeParents).toList()..sort();
  }

  GroupMembershipRecord? get current {
    if (_heads.length == 1) return _records[_heads.first];
    final effective = _effectiveHeads;
    return effective.length == 1 ? _records[effective.single] : null;
  }

  GroupMembershipRecord? record(String id) => _records[id];

  /// A retry can carry its exact signed roster only if a unique effective
  /// head still follows it. Equal versions on another branch are unrelated.
  GroupMembershipRecord? currentProof({String? proofId}) {
    final head = current;
    if (head == null || proofId == null || proofId == head.id) return head;
    final proof = _records[proofId];
    if (proof == null || !_isAncestor(proofId, head.id)) return null;
    return proof;
  }

  /// Verified imports are parent-before-child and there is exactly one root.
  String? get rootId => _records.keys.firstOrNull;

  /// Compare *all* effective heads, including any beyond the merge cap.
  /// A deputy cannot elect a subset and leave another authority behind.
  bool hasExactHeads(List<String> expected) {
    final actual = _effectiveHeads;
    if (expected.isEmpty ||
        expected.length > maxMergeParents ||
        actual.length != expected.length) {
      return false;
    }
    for (var i = 0; i < actual.length; i++) {
      if (expected[i] != actual[i]) return false;
    }
    return true;
  }

  /// Whether two groups name the same members, roles and account entries
  /// (member profile details such as routes do not count).
  static bool sameMembership(GroupRecord a, GroupRecord b) {
    bool same(Iterable<String> x, Iterable<String> y) {
      final left = x.toSet();
      final right = y.toSet();
      return left.length == right.length && left.containsAll(right);
    }

    if (a.ownerDeviceId != b.ownerDeviceId ||
        a.title != b.title ||
        a.isDissolved != b.isDissolved ||
        a.confirmNewDevices != b.confirmNewDevices ||
        !same(a.activeMemberDeviceIds, b.activeMemberDeviceIds) ||
        !same(a.removedDeviceIds, b.removedDeviceIds) ||
        !same(a.adminDeviceIds, b.adminDeviceIds) ||
        !same(a.moderatorDeviceIds, b.moderatorDeviceIds) ||
        a.memberAccounts.length != b.memberAccounts.length) {
      return false;
    }
    for (final entry in a.memberAccounts) {
      final other = b.memberAccounts
          .where((candidate) => candidate.accountId == entry.accountId)
          .firstOrNull;
      if (other == null ||
          other.accountKeyBase64 != entry.accountKeyBase64 ||
          other.role != entry.role ||
          other.listDigest != entry.listDigest ||
          other.listVersion != entry.listVersion ||
          !same(other.approvedDeviceIds, entry.approvedDeviceIds) ||
          !same(other.excludedDeviceIds, entry.excludedDeviceIds)) {
        return false;
      }
    }
    return true;
  }

  /// A deputy cannot choose between competing updates. Only redundant
  /// heads that still agree on the common authority, device and account
  /// admission boundaries and every signed policy field can be collapsed.
  /// The handoff itself still has to pass the signed record validator.
  GroupMembershipRecord? deputyForkAuthority() {
    final ids = _effectiveHeads;
    if (ids.length < 2 || ids.length > maxMergeParents) return null;
    final records = [for (final id in ids) _records[id]!];
    final GroupMembershipRecord authority;
    try {
      authority = _resolutionAuthority(records);
    } on FormatException {
      return null;
    }
    final base = groupOf(authority);
    if (base.isDissolved ||
        !base.memberAccounts.any((e) => e.role == GroupAccountRole.owner)) {
      return null;
    }
    for (final record in records) {
      final branch = groupOf(record);
      if (record.historyVisibility != authority.historyVisibility ||
          !sameMembership(base, branch)) {
        return null;
      }
      for (final id in base.activeMemberDeviceIds) {
        if (record.admissions[id] != authority.admissions[id] ||
            !_capable(branch, id)) {
          return null;
        }
      }
      for (final previous in base.memberAccounts) {
        final held = branch.memberAccounts.firstWhere(
          (entry) => entry.accountId == previous.accountId,
        );
        if (record.accountAdmission(held) !=
                authority.accountAdmission(previous) ||
            accountFacts(record.id, held.accountKeyBase64).compromised) {
          return null;
        }
      }
    }
    return authority;
  }

  /// A record has at most 16 parents and 16 active members (see
  /// [GroupMembershipRecord.fromEvent]).
  static const int maxMergeParents = GroupDeviceMerge.maxBranches;
  static const int maxMergedMembers = GroupDeviceMerge.maxMembers;

  (int, int?)? _effectiveKey;
  List<String> _effectiveCache = const [];

  List<String> get _effectiveHeads {
    // Every head change appends a verified record. Read-only observers
    // can reuse this projection without sorting all heads or joining IDs.
    final key = (_records.length, view?.epoch);
    if (_effectiveKey == key) return _effectiveCache;
    final all = _heads.toList()..sort();
    if (all.length < 2) return all;
    // What a record on a branch since the fork shows about its author, over
    // every head's ancestry.
    final union = <String, AccountFacts>{};
    for (final id in all) {
      for (final entry in (_facts[id]?.accounts ?? const {}).entries) {
        union[entry.key] = union[entry.key]?.merge(entry.value) ?? entry.value;
      }
    }
    final local = view;
    final revoked = <String>{};
    var compromised = false;
    void consider(AccountFacts facts) {
      compromised |= facts.compromised;
      revoked.addAll(facts.revoked);
    }

    union.values.forEach(consider);
    if (local != null) {
      for (final account in local.accountIds) {
        consider(local.facts(account));
      }
    }
    if (!compromised && revoked.isEmpty) {
      _effectiveKey = key;
      return _effectiveCache = all;
    }

    bool revokedAuthor(GroupMembershipRecord record) {
      final author = record.proof.authorDeviceId;
      if (!compromised && !revoked.contains(author)) return false;
      final groups = [
        groupOf(record),
        for (final parent in record.parents)
          if (_records[parent] case final known?) groupOf(known),
      ];
      for (final group in groups) {
        final profile = group.memberProfileFor(author);
        if (profile == null) continue;
        for (final entry in group.memberAccounts) {
          if (entry.accountId != profile.accountId) continue;
          final facts = union[entry.accountKeyBase64] ?? AccountFacts.empty;
          if (facts.compromised || facts.revoked.contains(author)) return true;
          final seen = view?.factsFor(entry);
          return seen != null &&
              (seen.compromised || seen.revoked.contains(author));
        }
        return false;
      }
      return false;
    }

    final effective = GroupAdmissionGraph.effectiveHeads(
      _records,
      all,
      (record) => record.parents,
      revokedAuthor,
    );
    if (effective == null) {
      throw const FormatException('Invalid signed membership graph.');
    }
    _effectiveKey = key;
    return _effectiveCache = effective;
  }

  /// The decoded group of a record, cached (a record never changes).
  GroupRecord groupOf(GroupMembershipRecord record) =>
      _groups[record.id] ?? record.group;

  /// What the ancestry of [recordId] says about the account with key
  /// [accountKeyBase64]: the lists pinned by that record or any ancestor.
  AccountFacts accountFacts(String recordId, String accountKeyBase64) =>
      _facts[recordId]?.accounts[accountKeyBase64] ?? AccountFacts.empty;

  /// Digests [record] pins that the list store does not hold yet.
  List<String> missingListDigests(GroupMembershipRecord record) => [
    for (final entry in record.group.memberAccounts)
      if (lists.get(entry.listDigest) == null) entry.listDigest,
  ];

  // ---- A fork and the owner's merge ----------------------------------

  /// The version of a record that has every current head as a parent.
  int get nextVersion {
    var highest = 0;
    for (final id in heads) {
      final version = groupOf(_records[id]!).membershipVersion;
      if (version > highest) highest = version;
    }
    return highest + 1;
  }

  /// The admission record of [deviceId] in a record that has every current
  /// head as a parent: the one all heads agree on, or null when that record
  /// itself admits the device.
  String? nextAdmission(String deviceId) {
    final parents = heads;
    final prior = {
      for (final id in parents) _records[id]!.admissions[deviceId],
    };
    return parents.isNotEmpty && !prior.contains(null) && prior.length == 1
        ? prior.single
        : null;
  }

  /// Whether some current head holds the account.
  bool holdsAccount(String accountId) => heads.any(
    (id) => groupOf(
      _records[id]!,
    ).memberAccounts.any((entry) => entry.accountId == accountId),
  );

  /// The same for an account entry.
  String? nextAccountAdmission(String accountId) {
    final seen = <String?>{};
    for (final id in heads) {
      final record = _records[id]!;
      final held = groupOf(record).memberAccounts
          .where((entry) => entry.accountId == accountId)
          .firstOrNull;
      seen.add(held == null ? null : record.accountAdmission(held));
    }
    return seen.length == 1 && !seen.contains(null) ? seen.single : null;
  }

  /// A contact refresh can replace a device's local keys just as it leaves.
  /// Retain the former profiles from the preceding roster. A contact alone
  /// never introduces a new profile for an already departed device.
  static GroupRecord retainFormerProfiles(
    GroupRecord next,
    Iterable<GroupRecord> authorities,
  ) {
    if (next.removedDeviceIds.isEmpty && !next.isDissolved) return next;
    final former = {
      ...next.removedDeviceIds,
      if (next.isDissolved) ...next.memberDeviceIds,
    };
    final included = {
      for (final profile in next.memberProfiles)
        if (former.contains(profile.deviceId)) profile.deviceId,
    };
    // Omitted former profiles stay omitted. Copying an entire ancestor's
    // removed roster into every later record grows beyond the wire limit.
    if (included.isEmpty) return next;
    final held = <String, GroupMemberProfile>{};
    for (final prior in authorities) {
      for (final profile in prior.memberProfiles) {
        if (included.remove(profile.deviceId)) held[profile.deviceId] = profile;
      }
      if (included.isEmpty) break;
    }
    return next.copyWith(
      memberProfiles: [
        for (final profile in next.memberProfiles)
          if (!former.contains(profile.deviceId))
            profile
          else
            ?held[profile.deviceId],
      ],
    );
  }

  /// [snapshot] as the next record writes its accounts: an account a head
  /// holds keeps the admission boundary all heads agree on (none: this
  /// record admits it) and does not repeat the proof of its fold.
  GroupRecord forNextRecord(GroupRecord snapshot) {
    if (_heads.isEmpty) return snapshot;
    if (snapshot.removedDeviceIds.isNotEmpty || snapshot.isDissolved) {
      snapshot = retainFormerProfiles(
        snapshot,
        heads.map((id) => groupOf(_records[id]!)),
      );
    }
    if (snapshot.memberAccounts.isEmpty) return snapshot;
    return snapshot.copyWith(
      memberAccounts: [
        for (final entry in snapshot.memberAccounts)
          if (holdsAccount(entry.accountId))
            entry.copyWith(
              admission: nextAccountAdmission(entry.accountId),
              clearAdmission: nextAccountAdmission(entry.accountId) == null,
              clearUpgrade: true,
            )
          else
            entry,
      ],
    );
  }

  /// The member accounts the record [membershipId] names (none when it is
  /// unknown). Who may act for an account is judged at the record an event
  /// names, so an account that left later does not undo what its devices
  /// did while it was a member.
  Set<String> accountIdsAt(String membershipId) {
    final record = _records[membershipId];
    if (record == null) return const {};
    return {
      for (final entry in groupOf(record).memberAccounts) entry.accountId,
    };
  }

  /// Devices that are members in some current head.
  Set<String> get activeInSomeHead => {
    for (final id in heads) ...groupOf(_records[id]!).activeMemberDeviceIds,
  };

  /// A signed list can remove or exclude a sibling that never fit in
  /// the projection. Capture that author's journal head at the same time
  /// as projected departures, before a later grant can replace it.
  Set<String> departingSiblings(GroupRecord next) {
    final remaining = _pinnedMembers(next);
    return {
      for (final head in heads)
        for (final device in _active(head))
          if (!remaining.contains(device)) device,
    };
  }

  /// An automatic sibling can write before its first signed list pin.
  /// A writer needs the matching journal authors even if the device has
  /// already disappeared from this machine's live view.
  bool Function(String account, String device)? accountDepartureFilter(
    GroupRecord next,
  ) {
    final rules = _accountBoundaries(heads, next);
    if (rules.isEmpty) return null;
    final byAccount = <String, List<_AccountDeparture>>{};
    for (final changes in rules.values) {
      for (final change in changes) {
        (byAccount[change.accountId] ??= []).add(change);
      }
    }
    return (account, device) =>
        byAccount[account]?.any((change) => change.applies(device)) ?? false;
  }

  /// Every group of a current head (the owner's merge reads removals and
  /// lists from all of them).
  List<GroupRecord> get headGroups => [
    for (final id in heads) groupOf(_records[id]!),
  ];

  /// The history visibility a merge record carries: the latest head that
  /// changed it from what the common ancestor had.
  GroupHistoryVisibility get mergedVisibility {
    final records = [for (final id in heads) _records[id]!];
    if (records.isEmpty) return GroupHistoryVisibility.allRetained;
    GroupMembershipRecord? authority;
    try {
      authority = records.length < 2
          ? records.single
          : _resolutionAuthority(records);
    } on FormatException {
      authority = null;
    }
    final base =
        authority?.historyVisibility ?? records.first.historyVisibility;
    GroupMembershipRecord? latest;
    for (final record in records) {
      if (record.historyVisibility == base) continue;
      if (latest == null || record.proof.lamport > latest.proof.lamport) {
        latest = record;
      }
    }
    return latest?.historyVisibility ?? base;
  }

  /// The group the owner signs to resolve a fork (a record with every
  /// effective head, at most 16, as a parent), merged field by field from
  /// what each branch changed since the common ancestor:
  /// - members and roles: additions and role changes of every branch are
  ///   kept, unless another branch removed that member; a removal on any
  ///   branch is never undone by another branch's old copy of the member;
  /// - title and the owner's switches: the latest head (by lamport) that
  ///   changed them;
  /// - every account at its newest pinned list; projected devices that list
  ///   and the revocations no longer allow are dropped.
  /// Branches signed by a revoked device are no heads (see [hasConflict]).
  /// Null for incompatible grants or identities, a dissolved head or
  /// an ownership handoff requiring a separate resolution.
  GroupRecord? mergedHeads() {
    final parents = heads;
    if (parents.length < 2) return null;
    final records = [for (final id in parents) _records[id]!];
    final GroupMembershipRecord authority;
    try {
      authority = _resolutionAuthority(records);
    } on FormatException {
      return null;
    }
    final base = groupOf(authority);
    final groups = [for (final record in records) groupOf(record)];
    if (groups.any(
      (group) => group.isDissolved || group.ownerDeviceId != base.ownerDeviceId,
    )) {
      return null;
    }
    // Latest head first: its copy of a member and its changes win.
    final order = List<int>.generate(records.length, (i) => i)
      ..sort((a, b) {
        final c = records[b].proof.lamport.compareTo(records[a].proof.lamport);
        return c != 0 ? c : records[a].id.compareTo(records[b].id);
      });
    T pick<T>(T baseValue, T Function(GroupRecord group) of) {
      for (final i in order) {
        final value = of(groups[i]);
        if (value != baseValue) return value;
      }
      return baseValue;
    }

    // Accounts: kept when some branch holds them and none removed them.
    final previous = {
      for (final entry in base.memberAccounts) entry.accountId: entry,
    };
    final goneAccounts = <String>{};
    for (final group in groups) {
      final held = {for (final entry in group.memberAccounts) entry.accountId};
      goneAccounts.addAll(previous.keys.where((id) => !held.contains(id)));
    }
    final branches = <String, List<GroupAccountBranch>>{
      for (final id in previous.keys)
        if (!goneAccounts.contains(id)) id: [],
    };
    for (final i in order) {
      for (final entry in groups[i].memberAccounts) {
        if (goneAccounts.contains(entry.accountId)) continue;
        final list = lists.get(entry.listDigest);
        if (list == null) return null;
        (branches[entry.accountId] ??= []).add((
          entry: entry,
          list: list,
          admission: records[i].accountAdmission(entry),
        ));
      }
    }
    if (branches.length > maxGroupAccounts) return null;
    final confirm = pick(base.confirmNewDevices, (g) => g.confirmNewDevices);
    final entries = <GroupAccountMember>[];
    final keys = <String>{};
    final grants = <String, GroupDeviceGrant>{};
    // Each parent pins identities independently. Check every pin before
    // constructing a proposal, including certificates outside the roster.
    bool agrees(String id, _Ident expected) {
      for (final record in records) {
        final pin = _facts[record.id]!.identities[id];
        if (pin != null && pin != expected) return false;
      }
      return true;
    }

    for (final branch in branches.entries) {
      final accountId = branch.key;
      final key = branch.value.first.entry.accountKeyBase64;
      if (!keys.add(key)) return null;
      var facts = AccountFacts.empty;
      for (final record in records) {
        facts = facts.merge(accountFacts(record.id, key));
      }
      final merged = GroupAuthorityCore.mergeAccount(
        branches: branch.value,
        prior: previous[accountId]?.role,
        previouslyConfirmed: base.confirmNewDevices,
        confirm: confirm,
        compromised: facts.compromised,
        revoked: facts.revoked,
      );
      if (merged == null) return null;
      for (final cert in lists.get(merged.entry.listDigest)!.devices) {
        if (!agrees(cert.deviceId, _Ident.ofCert(cert))) return null;
      }
      entries.add(merged.entry);
      grants[accountId] = (role: merged.entry.role, eligible: merged.eligible);
    }
    final roster = GroupDeviceMerge.select(
      base: base,
      branches: [
        for (final i in order)
          (group: groups[i], admissions: records[i].admissions),
      ],
      accounts: grants,
      goneAccounts: goneAccounts,
      identityAgrees: (profile) =>
          agrees(profile.deviceId, _Ident.ofProfile(profile)),
    );
    if (roster == null) return null;
    return base.copyWith(
      title: pick(base.title, (g) => g.title),
      confirmNewDevices: confirm,
      memberDeviceIds: [
        for (final profile in roster.profiles) profile.deviceId,
      ],
      memberProfiles: roster.profiles,
      adminDeviceIds: roster.admins,
      moderatorDeviceIds: roster.moderators,
      removedDeviceIds: roster.removed,
      memberAccounts: entries,
      membershipVersion: nextVersion,
    );
  }

  String? _admittedByRevokedKey;
  Set<String> _admittedByRevokedCache = const {};

  /// Devices whose current admission was signed by a device that is
  /// revoked (or in a compromised account) in the local view, and
  /// that the owner has not answered: no new message is delivered to them
  /// until it does. A local rule, not consensus. A record the author signed
  /// on its own chain at or below its cutoff (the earlier of the owner's
  /// checkpoint and the one a sibling signed) was signed before the
  /// compromise and counts for nothing. An owner-signed record strictly
  /// after the record that pins the revocation, which still lists the
  /// device, is the owner's answer.
  Future<Set<String>> admittedByRevokedAuthors() async {
    final head = current;
    final lists = view;
    if (head == null || lists == null) return const {};
    final key = '${head.id}|${lists.epoch}';
    if (_admittedByRevokedKey == key) return _admittedByRevokedCache;
    final result = <String>{};
    final headGroup = groupOf(head);
    // Admission ids refer to the current grant, including a re-admission
    // after departure. The previous record in Lamport order can be on a
    // different branch and need not identify the admitting authority.
    final checked = <String, GroupAccountMember?>{};
    GroupAccountMember? revokedAuthor(GroupMembershipRecord record) {
      if (checked.containsKey(record.id)) return checked[record.id];
      final author = record.proof.authorDeviceId;
      for (final parent in record.parents) {
        final entry = groupOf(_records[parent]!).accountOf(author);
        if (entry == null) continue;
        final local = lists.factsFor(entry);
        final signed = accountFacts(head.id, entry.accountKeyBase64);
        if (local.compromised ||
            local.revoked.contains(author) ||
            signed.compromised ||
            signed.revoked.contains(author)) {
          return checked[record.id] = entry;
        }
      }
      return checked[record.id] = null;
    }

    for (final device in headGroup.activeMemberDeviceIds) {
      if (device == headGroup.ownerDeviceId) continue;
      final admission = _records[head.admissions[device]]!;
      final revoked = revokedAuthor(admission);
      if (revoked != null &&
          !await _signedBeforeCutoff(head, admission, revoked) &&
          !_answeredByOwner(
            head,
            admission,
            revoked,
            (group) => group.hasActiveMember(device),
          )) {
        result.add(device);
      }
    }
    // An automatic sibling may never appear in the signed projection.
    // It receives on the same grant as its account, even after re-pins.
    for (final entry in headGroup.memberAccounts) {
      final admission = _records[head.accountAdmission(entry)]!;
      final revoked = revokedAuthor(admission);
      if (revoked == null ||
          await _signedBeforeCutoff(head, admission, revoked) ||
          _answeredByOwner(
            head,
            admission,
            revoked,
            (group) => group.memberAccounts.any(
              (held) =>
                  held.accountId == entry.accountId &&
                  held.accountKeyBase64 == entry.accountKeyBase64,
            ),
          )) {
        continue;
      }
      for (final profile in headGroup.memberProfiles) {
        if (profile.accountId == entry.accountId &&
            profile.deviceId != headGroup.ownerDeviceId &&
            headGroup.hasActiveMember(profile.deviceId)) {
          result.add(profile.deviceId);
        }
      }
      for (final cert in lists.effectiveCerts(
        entry,
        confirmNewDevices: headGroup.confirmNewDevices,
        pins: this.lists,
      )) {
        if (_siblingProfile(head, cert.deviceId)?.accountId ==
            entry.accountId) {
          result.add(cert.deviceId);
        }
      }
    }
    _admittedByRevokedKey = key;
    return _admittedByRevokedCache = Set.unmodifiable(result);
  }

  /// Whether [record] (by a revoked author of [entry]'s account) is on the
  /// author's own chain at or below where its signing ends: the earlier of
  /// the earliest checkpoint of a record that pins the revocation or follows
  /// one, and the cutoff a sibling signed. A sequence number alone proves
  /// nothing (a revoked device can fill free numbers), so the chain is
  /// walked from the cutoff event.
  Future<bool> _signedBeforeCutoff(
    GroupMembershipRecord head,
    GroupMembershipRecord record,
    GroupAccountMember entry,
  ) async {
    final author = record.proof.authorDeviceId;
    GroupHistoryCheckpoint? cutoff;
    for (final id in _ancestors(head.id)) {
      final checkpoint = _records[id]!.checkpoints[author];
      if (checkpoint == null ||
          !accountFacts(id, entry.accountKeyBase64).revoked.contains(author)) {
        continue;
      }
      if (cutoff == null || checkpoint.sequence < cutoff.sequence) {
        cutoff = checkpoint;
      }
    }
    final signed = view?.cutoffFor(entry.accountId, author);
    if (signed != null &&
        (cutoff == null || signed.sequence < cutoff.sequence)) {
      cutoff = GroupHistoryCheckpoint(
        sequence: signed.sequence,
        eventId: signed.eventId,
      );
    }
    return cutoff != null && await _onChain(record.proof, cutoff);
  }

  /// Whether a record the owner signed strictly after the record that
  /// pins the revocation of [admitting]'s author still lists the grantee: the
  /// owner's answer. The owner's own pin is not an answer, nobody has looked
  /// at the device yet.
  bool _answeredByOwner(
    GroupMembershipRecord head,
    GroupMembershipRecord admitting,
    GroupAccountMember entry,
    bool Function(GroupRecord group) stillListed,
  ) {
    final author = admitting.proof.authorDeviceId;
    bool pins(GroupMembershipRecord record) {
      final facts = accountFacts(record.id, entry.accountKeyBase64);
      if (!(facts.compromised || facts.revoked.contains(author))) return false;
      return !record.parents.any((parent) {
        final before = accountFacts(parent, entry.accountKeyBase64);
        return before.compromised || before.revoked.contains(author);
      });
    }

    final phases = _epoch(admitting.id, pins);
    for (final id in _ancestors(head.id)) {
      if (phases[id] != GroupGrantPhase.afterChange) continue;
      final record = _records[id]!;
      final group = groupOf(record);
      if (record.proof.authorDeviceId == group.ownerDeviceId &&
          stillListed(group)) {
        return true;
      }
    }
    return false;
  }

  Map<String, GroupGrantPhase> _epoch(
    String origin,
    bool Function(GroupMembershipRecord record) changed,
  ) {
    final phases = GroupAdmissionGraph.epoch(
      _records,
      origin,
      (record) => record.parents,
      changed,
    );
    if (phases == null) {
      throw const FormatException('Invalid signed membership graph.');
    }
    return phases;
  }

  /// An invitation must still name this exact device under the same signed
  /// admission. History may advance while a new member fetches the chain.
  /// A later re-admission must arrive through its own invitation.
  GroupMembershipRecord? invitationHead(
    String invitation,
    GroupMemberProfile recipient,
    String? accountKey, {
    String? issuer,
  }) {
    final invited = _records[invitation];
    final head = current;
    if (invited == null ||
        head == null ||
        (invited.id != head.id && !_isAncestor(invited.id, head.id))) {
      return null;
    }
    if (issuer != null) {
      final original = groupOf(invited);
      final issuingGrant = _admissionFor(invited, original, issuer);
      if (!original.hasActiveMember(issuer) ||
          (original.ownerDeviceId != issuer &&
              original.roleFor(issuer) != GroupMemberRole.admin) ||
          !_mayReceive(head, issuer) ||
          issuingGrant == null ||
          issuingGrant.id != _admissionFor(head, groupOf(head), issuer)?.id) {
        return null;
      }
    }
    final id = recipient.deviceId;
    String? grant(GroupMembershipRecord record) {
      final signed = groupOf(record);
      if (signed.isDissolved || signed.removedDeviceIds.contains(id)) {
        return null;
      }
      final projected = signed.hasActiveMember(id);
      if (projected) {
        final profile = signed.memberProfileFor(id);
        if (profile == null ||
            profile.accountId != recipient.accountId ||
            profile.publicKeyBase64 != recipient.publicKeyBase64 ||
            profile.signingPublicKeyBase64 !=
                recipient.signingPublicKeyBase64) {
          return null;
        }
      }
      final entry = signed.memberAccounts
          .where((account) => account.accountId == recipient.accountId)
          .firstOrNull;
      if (entry == null) return projected ? record.admissions[id] : null;
      final list = lists.pinnedListFor(entry);
      if (accountKey != entry.accountKeyBase64 || list == null) return null;
      final index = list.devices.indexWhere((cert) => cert.deviceId == id);
      if (index < 0) return null;
      final cert = list.devices[index];
      if (cert.accountId != recipient.accountId ||
          cert.encryptionKeyBase64 != recipient.publicKeyBase64 ||
          cert.signingKeyBase64 != recipient.signingPublicKeyBase64 ||
          _pinnedAdmission(signed, entry, list, record.id) & (1 << index) ==
              0 ||
          (identical(record, head) &&
              _suspended(signed, entry.accountId, id))) {
        return null;
      }
      return record.accountAdmission(entry);
    }

    final admission = grant(head);
    if (admission == null ||
        (!identical(invited, head) && grant(invited) != admission)) {
      return null;
    }
    return head;
  }

  /// Whether [deviceId] takes part in the current membership: a member
  /// device of the head, or an effective sibling of a member account.
  bool isActiveOrSibling(String deviceId) {
    final head = current;
    return head != null && _mayReceive(head, deviceId);
  }

  /// Bind a roster handoff to the identity that held this grant. A
  /// departing device is absent from the new projection, so consult its
  /// verified direct parents and the immutable identities in their ancestry.
  bool mayDeliverMembership(
    GroupMembershipRecord record,
    ContactRecord recipient, {
    required bool departing,
  }) {
    if (!identical(record, currentProof(proofId: record.id))) return false;
    final device = recipient.deviceId;
    final group = groupOf(record);
    final left =
        group.removedDeviceIds.contains(device) ||
        (group.isDissolved && group.memberDeviceIds.contains(device));
    if (left != departing) return false;
    bool matches(_Ident identity) => GroupAuthorityCore.matchesRecipient(
      recipient,
      device: device,
      account: identity.accountId,
      encryption: identity.encryptionKey,
      signer: identity.signingKey,
      endpoint: identity.iroh,
    );

    // The original owner is anchored outside the inherited device map.
    // Use the same source of identity as the signed record validator.
    _Ident? identityAt(GroupMembershipRecord source) =>
        _identityPin(device, _facts[source.id]?.identities ?? const {});

    bool? grant(GroupMembershipRecord source) {
      final snapshot = groupOf(source);
      if (_active(source.id).contains(device)) {
        final identity = identityAt(source);
        return identity != null &&
            !_suspended(snapshot, identity.accountId, device) &&
            matches(identity);
      }
      final sibling = _siblingProfile(source, device);
      return sibling == null ? null : matches(_Ident.ofProfile(sibling));
    }

    var held = 0;
    var matching = 0;
    if (departing) {
      for (final (index, id) in record.parents.indexed) {
        final parent = _records[id];
        if (parent == null) return false;
        final claim = grant(parent);
        if (claim == null) continue;
        held |= 1 << index;
        if (claim) matching |= 1 << index;
      }
    }
    final pin = identityAt(record);
    return GroupAuthorityCore.membershipRecipient(
      current: identical(record, current),
      departed: departing,
      pinMatches: pin == null ? null : matches(pin),
      liveMatches: departing ? null : grant(record),
      parents: departing ? record.parents.length : 0,
      held: held,
      matching: matching,
    );
  }

  /// Whether [deviceId] is active in every head (during a fork).
  bool activeInEveryHead(String deviceId) =>
      _heads.isNotEmpty &&
      _effectiveHeads.every((id) => _mayReceive(_records[id]!, deviceId));

  /// A candidate index can be validated before its proof is flushed, then
  /// published only after the journal append succeeds.
  GroupMembershipHistory fork() {
    final copy = GroupMembershipHistory(
      groupId: groupId,
      trustedOwner: trustedOwner,
      lists: lists,
      view: view,
      chainAdmits: chainAdmits,
    );
    copy._records.addAll(_records);
    copy._heads.addAll(_heads);
    copy._facts.addAll(_facts);
    copy._groups.addAll(_groups);
    return copy;
  }

  Future<GroupMembershipImport> import(GroupMembershipRecord record) {
    final result = _tail.then((_) => _import(record));
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// The event digest covers the signed body, not the signature. Reuse
  /// earlier verification only for the same signed proof in this group.
  bool hasAcceptedProof(GroupMembershipRecord incoming) {
    if (incoming.proof.groupId != groupId) {
      throw const FormatException('Membership belongs to another group.');
    }
    final prior = _records[incoming.id];
    if (prior == null) return false;
    if (prior.proof.signatureBase64 != incoming.proof.signatureBase64) {
      throw const FormatException('Conflicting membership signature.');
    }
    return true;
  }

  Future<GroupMembershipImport> _import(GroupMembershipRecord incoming) async {
    if (hasAcceptedProof(incoming)) return GroupMembershipImport.duplicate;
    final group = incoming.group;
    if (incoming.parents.any((id) => !_records.containsKey(id))) {
      return GroupMembershipImport.missingParents;
    }
    // Unknown is retriable, never a refusal: the record pins lists by digest
    // and its meaning is fixed once they are here.
    if (group.memberAccounts.any(
      (entry) => lists.get(entry.listDigest) == null,
    )) {
      return GroupMembershipImport.missingDeviceLists;
    }
    final parents = incoming.parents.map((id) => _records[id]!).toList();
    final parentGroups = [for (final parent in parents) groupOf(parent)];
    final facts = _factsFor(group, parents);
    GroupMemberProfile? actor;
    GroupMembershipRecord? authority;
    GroupRecord? authorityGroup;
    var ownerAction = false;
    var exempt = false;
    if (parents.isEmpty) {
      if (_records.isNotEmpty ||
          group.ownerDeviceId != trustedOwner.deviceId ||
          group.isDissolved ||
          group.memberAccounts.isNotEmpty ||
          group.confirmNewDevices ||
          incoming.proof.membershipId !=
              GroupMembershipRecord.rootReference(
                groupId,
                trustedOwner.signingPublicKeyBase64 ?? '',
              )) {
        throw const FormatException(
          'Membership root is not anchored to the approved owner.',
        );
      }
      actor = trustedOwner;
    } else {
      if (incoming.proof.membershipId != incoming.parents.first ||
          parents.any(
            (parent) => parent.proof.lamport >= incoming.proof.lamport,
          ) ||
          parentGroups.any((parent) => parent.isDissolved) ||
          group.membershipVersion !=
              parentGroups
                      .map((parent) => parent.membershipVersion)
                      .reduce((a, b) => a > b ? a : b) +
                  1) {
        throw const FormatException('Invalid membership parent/version.');
      }
      authority = parents.length == 1
          ? parents.single
          : _resolutionAuthority(parents);
      authorityGroup = groupOf(authority);
      actor = authorityGroup.memberProfileFor(incoming.proof.authorDeviceId);
      // A device revoked by any list pinned in the incoming record's whole
      // ancestry cannot sign, even when the authority record still projects
      // it (a thief owner's resolution must not hand ownership on).
      if (actor != null && _isRevokedAuthor(authorityGroup, actor, facts)) {
        throw const FormatException('Membership author is revoked.');
      }
      ownerAction =
          incoming.proof.authorDeviceId == authorityGroup.ownerDeviceId;
      exempt =
          !ownerAction &&
          actor != null &&
          _deputyChange(parentGroups, authority, incoming, group, actor, facts);
      if (parents.length > 1 && !ownerAction && !exempt) {
        throw const FormatException(
          'Conflicting membership requires an owner-signed resolution.',
        );
      }
      if (!ownerAction &&
          !exempt &&
          !GroupAuthorityCore.permitsAdminUpdate(
            authorityGroup,
            group,
            actor: incoming.proof.authorDeviceId,
            visibilityChanged:
                authority.historyVisibility != incoming.historyVisibility,
          )) {
        throw const FormatException('Unauthorized membership change.');
      }
      if (group.ownerDeviceId != authorityGroup.ownerDeviceId &&
          !parentGroups.any(
            (parent) => parent.hasActiveMember(group.ownerDeviceId),
          )) {
        throw const FormatException(
          'Ownership may only pass to an existing member.',
        );
      }
      // A resolution must merge genuinely competing branches, not list an
      // ancestor next to its descendant to circumvent normal admin rules.
      for (final parent in parents) {
        if (parents.any(
          (other) => other.id != parent.id && _isAncestor(parent.id, other.id),
        )) {
          throw const FormatException(
            'Redundant membership resolution parent.',
          );
        }
      }
    }
    if (actor == null || actor.signingPublicKeyBase64 == null) {
      throw const FormatException('Invalid membership author signature.');
    }
    // Everything below up to the signature is pure given the record, its
    // ancestors and the lists their digests name.
    await _verifyPinnedLists(group);
    if (authority != null) {
      await _checkAccounts(
        incoming: incoming,
        next: group,
        parents: parents,
        parentGroups: parentGroups,
        prev: authorityGroup!,
        authority: authority,
        ownerAction: ownerAction,
        exempt: exempt,
        facts: facts,
      );
    }
    final identities = _checkIdentities(group, facts);
    if (!await incoming.proof.verify(
      expectedGroupId: groupId,
      expectedAccountId: actor.accountId,
      expectedDeviceId: actor.deviceId,
      expectedSigningKeyBase64: actor.signingPublicKeyBase64!,
    )) {
      throw const FormatException('Invalid membership author signature.');
    }
    for (final device in group.activeMemberDeviceIds) {
      final priorAdmissions = parents
          .map((parent) => parent.admissions[device])
          .toSet();
      final continuouslyAdmitted =
          parents.isNotEmpty &&
          !priorAdmissions.contains(null) &&
          priorAdmissions.length == 1;
      final expectedAdmission = continuouslyAdmitted
          ? priorAdmissions.single
          : incoming.id;
      if (incoming.admissions[device] != expectedAdmission) {
        throw const FormatException(
          'An admission boundary cannot change for an existing member.',
        );
      }
    }
    for (final entry in group.memberAccounts) {
      lists.markPinned(entry.listDigest);
    }
    _records[incoming.id] = incoming;
    _groups[incoming.id] = group;
    _facts[incoming.id] = facts.withIdentities(identities);
    _heads.removeAll(incoming.parents);
    _heads.add(incoming.id);
    return GroupMembershipImport.accepted;
  }

  // ---- Accounts (M29): pure checks on a record ------------------------

  /// What the incoming record's ancestry says: the union of its parents'
  /// facts, plus the lists the record itself pins.
  _Facts _factsFor(GroupRecord group, List<GroupMembershipRecord> parents) {
    var accounts = const <String, AccountFacts>{};
    var identities = const <String, _Ident>{};
    var banned = const <String>{};
    for (final parent in parents) {
      final theirs = _facts[parent.id];
      if (theirs == null) continue;
      if (accounts.isEmpty) {
        accounts = theirs.accounts;
      } else if (!identical(accounts, theirs.accounts)) {
        final merged = Map<String, AccountFacts>.of(accounts);
        for (final entry in theirs.accounts.entries) {
          merged[entry.key] =
              merged[entry.key]?.merge(entry.value) ?? entry.value;
        }
        accounts = merged;
      }
      if (identities.isEmpty) {
        identities = theirs.identities;
      } else if (!identical(identities, theirs.identities)) {
        identities = {...identities, ...theirs.identities};
      }
    }
    // A key is banned from re-entering once its ancestry shows a fork.
    banned = {
      for (final entry in accounts.entries)
        if (entry.value.compromised) entry.key,
    };
    if (group.memberAccounts.isNotEmpty) {
      final merged = Map<String, AccountFacts>.of(accounts);
      for (final entry in group.memberAccounts) {
        final list = lists.get(entry.listDigest)!;
        merged[entry.accountKeyBase64] =
            (merged[entry.accountKeyBase64] ?? AccountFacts.empty).withList(
              list,
            );
      }
      accounts = merged;
    }
    return _Facts(accounts, identities, banned);
  }

  Set<String> _revokedOf(_Facts facts, GroupAccountMember entry) =>
      facts.accounts[entry.accountKeyBase64]?.revoked ?? const <String>{};

  bool _isRevokedAuthor(
    GroupRecord authority,
    GroupMemberProfile actor,
    _Facts facts,
  ) {
    for (final entry in authority.memberAccounts) {
      if (entry.accountId == actor.accountId &&
          _revokedOf(facts, entry).contains(actor.deviceId)) {
        return true;
      }
    }
    return false;
  }

  bool _capable(GroupRecord group, String deviceId) =>
      group
          .memberProfileFor(deviceId)
          ?.featureCapabilities
          .contains(ApplicationCapability.groupAccountsV1) ==
      true;

  Future<void> _verifyPinnedLists(GroupRecord group) async {
    for (final entry in group.memberAccounts) {
      final list = lists.get(entry.listDigest)!;
      if (list.accountId != entry.accountId ||
          list.version != entry.listVersion) {
        throw const FormatException('Pinned device list does not match.');
      }
      if (!lists.isVerified(entry.listDigest, entry.accountKeyBase64)) {
        if (!await list.verify(entry.accountKeyBase64)) {
          throw const FormatException('Invalid pinned device list.');
        }
        lists.markVerified(entry.listDigest, entry.accountKeyBase64);
      }
    }
  }

  static GroupAccountRole _entryRoleFor(GroupMemberRole role) => switch (role) {
    GroupMemberRole.owner => GroupAccountRole.owner,
    GroupMemberRole.admin => GroupAccountRole.admin,
    GroupMemberRole.moderator => GroupAccountRole.moderator,
    GroupMemberRole.member => GroupAccountRole.member,
  };

  /// Whether [after] is [before] unchanged in a record that follows
  /// [authority]: an admission the authority itself made is written out in
  /// the next record, and a fold's proof is not repeated.
  bool _sameEntry(
    GroupMembershipRecord authority,
    GroupAccountMember before,
    GroupAccountMember after,
  ) =>
      canonicalGroupJson(
        before
            .copyWith(
              admission: authority.accountAdmission(before),
              clearUpgrade: true,
            )
            .toJson(),
      ) ==
      canonicalGroupJson(after.toJson());

  /// A deputy can pin only its own account. The same signed envelope
  /// constraints apply to a sibling revocation and an owner handoff.
  bool _deputyChange(
    List<GroupRecord> parents,
    GroupMembershipRecord authority,
    GroupMembershipRecord incoming,
    GroupRecord next,
    GroupMemberProfile actor,
    _Facts facts,
  ) {
    final prev = groupOf(authority);
    final entry = prev.memberAccounts
        .where((candidate) => candidate.accountId == actor.accountId)
        .firstOrNull;
    if (entry == null ||
        next.title != prev.title ||
        next.isDissolved ||
        next.confirmNewDevices != prev.confirmNewDevices ||
        incoming.historyVisibility != authority.historyVisibility ||
        next.memberAccounts.length != prev.memberAccounts.length) {
      return false;
    }
    final revoked = _revokedOf(facts, entry);
    if (revoked.isEmpty) return false;
    final proposed = {
      for (final member in next.memberAccounts) member.accountId: member,
    };
    final nextEntry = proposed[entry.accountId];
    if (nextEntry == null ||
        nextEntry.accountKeyBase64 != entry.accountKeyBase64 ||
        nextEntry.role != entry.role ||
        nextEntry.admission != authority.accountAdmission(entry) ||
        canonicalGroupJson(nextEntry.approvedDeviceIds) !=
            canonicalGroupJson(entry.approvedDeviceIds) ||
        canonicalGroupJson(nextEntry.excludedDeviceIds) !=
            canonicalGroupJson(entry.excludedDeviceIds)) {
      return false;
    }
    for (final other in prev.memberAccounts) {
      if (other.accountId == entry.accountId) continue;
      final theirs = proposed[other.accountId];
      if (theirs == null || !_sameEntry(authority, other, theirs)) {
        return false;
      }
    }
    var newest = entry.listVersion;
    if (parents.length > 1) {
      // A fork's authority can predate every parent. Preserve the signed
      // rule that the comparison is against the actual parent pins.
      newest = 0;
      for (final parent in parents) {
        for (final held in parent.memberAccounts) {
          if (held.accountId == entry.accountId && held.listVersion > newest) {
            newest = held.listVersion;
          }
        }
      }
    }
    return GroupAuthorityCore.permitsDeputyChange(
      prev,
      next,
      entry,
      revoked,
      actor: actor.deviceId,
      newestParentVersion: newest,
      proposedVersion: nextEntry.listVersion,
      resolving: parents.length > 1,
    );
  }

  _Ident? _identityPin(String device, Map<String, _Ident> inherited) =>
      device == trustedOwner.deviceId
      ? _Ident.ofProfile(trustedOwner)
      : inherited[device];

  /// Identity pinning over the whole ancestry: a device id keeps the keys it
  /// first appeared with in any ancestor (member profile or certificate).
  Map<String, _Ident> _checkIdentities(GroupRecord group, _Facts facts) {
    final known = facts.identities;
    var next = known;
    void pin(String deviceId, _Ident ident) {
      final pinned = _identityPin(deviceId, next);
      if (pinned != null && pinned != ident) {
        throw const FormatException(
          'Membership cannot replace a pinned identity.',
        );
      }
      if (pinned == null) {
        if (identical(next, known)) next = Map<String, _Ident>.of(known);
        next[deviceId] = ident;
      }
    }

    for (final device in group.activeMemberDeviceIds) {
      pin(device, _Ident.ofProfile(group.memberProfileFor(device)!));
    }
    for (final entry in group.memberAccounts) {
      final list = lists.get(entry.listDigest)!;
      for (final cert in list.devices) {
        pin(cert.deviceId, _Ident.ofCert(cert));
      }
    }
    return next;
  }

  Future<void> _checkAccounts({
    required GroupMembershipRecord incoming,
    required GroupRecord next,
    required List<GroupMembershipRecord> parents,
    required List<GroupRecord> parentGroups,
    required GroupRecord prev,
    required GroupMembershipRecord authority,
    required bool ownerAction,
    required bool exempt,
    required _Facts facts,
  }) async {
    final before = parentGroups.any((g) => g.memberAccounts.isNotEmpty);
    if (next.memberAccounts.isEmpty &&
        !before &&
        !next.confirmNewDevices &&
        !prev.confirmNewDevices) {
      return;
    }
    final limited = !ownerAction && !exempt;
    if (next.confirmNewDevices != prev.confirmNewDevices && !ownerAction) {
      throw const FormatException('Only the owner changes device approval.');
    }
    if (next.memberAccounts.isNotEmpty) {
      if (!_capable(next, next.ownerDeviceId) ||
          !next.adminDeviceIds.every((device) => _capable(next, device))) {
        throw const FormatException(
          'Account members need an owner and admins that know accounts.',
        );
      }
    }
    final byId = {
      for (final entry in next.memberAccounts) entry.accountId: entry,
    };
    final activeNext = next.activeMemberDeviceIds;
    final projectedBy = <String, List<GroupMemberProfile>>{};
    for (final device in activeNext) {
      final profile = next.memberProfileFor(device)!;
      (projectedBy[profile.accountId] ??= []).add(profile);
    }
    // An account that left takes all its devices with it.
    for (final parentGroup in parentGroups) {
      for (final entry in parentGroup.memberAccounts) {
        if (byId.containsKey(entry.accountId)) continue;
        if (projectedBy.containsKey(entry.accountId)) {
          throw const FormatException('A removed account keeps devices.');
        }
        if (limited &&
            (entry.role == GroupAccountRole.admin ||
                entry.role == GroupAccountRole.owner)) {
          throw const FormatException('Only the owner removes an admin.');
        }
      }
    }
    final evidence = <SignedAccountEvidence>[];
    for (final entry in next.memberAccounts) {
      final list = lists.get(entry.listDigest)!;
      final accountFacts =
          facts.accounts[entry.accountKeyBase64] ?? AccountFacts.empty;
      var holders = 0;
      var matchingKeys = 0;
      var matchingGrants = 0;
      for (var i = 0; i < parents.length; i++) {
        final theirs = parentGroups[i].memberAccounts
            .where((candidate) => candidate.accountId == entry.accountId)
            .firstOrNull;
        if (theirs == null) continue;
        holders++;
        if (theirs.accountKeyBase64 == entry.accountKeyBase64) matchingKeys++;
        if (parents[i].accountAdmission(theirs) == entry.admission) {
          matchingGrants++;
        }
      }
      final projected =
          projectedBy[entry.accountId] ?? const <GroupMemberProfile>[];
      if (entry.excludedDeviceIds.length > maxGroupAccountDeviceIds ||
          entry.approvedDeviceIds.length > maxGroupAccountDeviceIds) {
        throw const FormatException('Too many approved or excluded devices.');
      }
      final authorityEntry = prev.memberAccounts
          .where((candidate) => candidate.accountId == entry.accountId)
          .firstOrNull;
      final folded = holders == 0
          ? [
              for (final profile in projected)
                if (prev.hasActiveMember(profile.deviceId)) profile,
            ]
          : const <GroupMemberProfile>[];
      final change = classifySignedAccountChange(
        entry: entry,
        authority: authorityEntry,
        parents: parents.length,
        holders: holders,
        matchingKeys: matchingKeys,
        matchingGrants: matchingGrants,
        folded: folded.length,
        limited: limited,
        banned: facts.banned.contains(entry.accountKeyBase64),
      );
      if (change.verifyFold) {
        await _checkFold(entry, list, folded.single, prev, next, authority);
      }
      evidence.add((
        entry: entry,
        limitedBy: change.limitedBy,
        list: list,
        revoked: accountFacts.revoked,
        compromised: accountFacts.compromised,
        projected: projected,
      ));
    }
    validateSignedGroupAccounts(
      group: next,
      accounts: evidence,
      deviceOnly: {
        for (final profiles in projectedBy.entries)
          if (!byId.containsKey(profiles.key))
            for (final profile in profiles.value) profile.deviceId,
      },
      previouslyConfirmed: prev.confirmNewDevices,
      sameIdentity: (cert, profile) =>
          _Ident.ofCert(cert) == _Ident.ofProfile(profile),
    );
  }

  Future<void> _checkFold(
    GroupAccountMember entry,
    AccountDeviceList list,
    GroupMemberProfile folded,
    GroupRecord prev,
    GroupRecord next,
    GroupMembershipRecord authority,
  ) async {
    final upgrade = AccountUpgrade.fromJson(entry.upgrade);
    final before = prev.memberProfileFor(folded.deviceId);
    final cert = list.deviceFor(folded.deviceId);
    final role = prev.roleFor(folded.deviceId);
    if (upgrade == null ||
        before == null ||
        before.signingPublicKeyBase64 == null ||
        cert == null ||
        role == null ||
        upgrade.accountKeyBase64 != entry.accountKeyBase64 ||
        !await upgrade.verify(
          accountId: entry.accountId,
          deviceId: folded.deviceId,
          pinnedDeviceSigningKeyBase64: before.signingPublicKeyBase64!,
        ) ||
        _Ident.ofCert(cert) != _Ident.ofProfile(before) ||
        _Ident.ofProfile(folded) != _Ident.ofProfile(before) ||
        entry.role != _entryRoleFor(role) ||
        entry.admission != authority.admissions[folded.deviceId]) {
      throw const FormatException('Invalid fold of a member into an account.');
    }
  }

  // The parents and ancestry of a verified record are immutable. Reuse
  // only this exact parent set across merge construction and validation.
  String? _resolutionKey;
  GroupMembershipRecord? _resolvedAuthority;

  GroupMembershipRecord _resolutionAuthority(
    List<GroupMembershipRecord> parents,
  ) {
    final ids = [for (final parent in parents) parent.id];
    final key = ids.join(',');
    if (_resolutionKey != key) {
      _resolvedAuthority = GroupAdmissionGraph.authority(
        _records,
        ids,
        (record) => record.parents,
      );
      _resolutionKey = key;
    }
    final authority = _resolvedAuthority;
    if (authority == null) {
      throw const FormatException('Ambiguous membership resolution authority.');
    }
    return authority;
  }

  Set<String> _ancestors(String id) {
    final cached = _ancestorCache[id];
    if (cached != null) return cached;
    final result = <String>{};
    final pending = [id];
    while (pending.isNotEmpty) {
      final next = pending.removeLast();
      if (result.add(next)) pending.addAll(_records[next]?.parents ?? const []);
    }
    // Unknown IDs may still arrive later with parents; only cache records.
    if (!_records.containsKey(id)) return result;
    // Historical grant checks and mixed-parent imports can touch many
    // different descendants. Keep one full current chain or a small set
    // of shorter paths, never the transitive closure of a long history.
    final budget = _records.length > 65536 ? _records.length : 65536;
    while (_ancestorCache.length >= 64 ||
        _cachedAncestorCount + result.length > budget) {
      final evicted = _ancestorCache.remove(_ancestorCache.keys.first)!;
      _cachedAncestorCount -= evicted.length;
    }
    _cachedAncestorCount += result.length;
    return _ancestorCache[id] = Set.unmodifiable(result);
  }

  /// Devices active in some parent but not in [recordId], each mapped to the
  /// parents in which it was still active.
  Map<String, List<String>> _departures(String recordId) =>
      _departureCache.putIfAbsent(recordId, () {
        final remaining = _active(recordId);
        final result = <String, List<String>>{};
        for (final parentId in _records[recordId]!.parents) {
          for (final device in _active(parentId)) {
            if (!remaining.contains(device)) {
              (result[device] ??= <String>[]).add(parentId);
            }
          }
        }
        return result;
      });

  Set<String> _active(String recordId) => _activeCache.putIfAbsent(
    recordId,
    () => Set.unmodifiable(
      _pinnedMembers(groupOf(_records[recordId]!), recordId: recordId),
    ),
  );

  /// A signed list is its own identity pin. Apply the same device policy
  /// to invitations and to the membership boundaries used by history.
  /// A prospective local record has no accumulated facts until import.
  int _pinnedAdmission(
    GroupRecord group,
    GroupAccountMember entry,
    AccountDeviceList list,
    String? recordId,
  ) {
    if (list.devices.length > maxGroupAccountDeviceIds) return 0;
    final facts = recordId == null
        ? AccountFacts.empty
        : accountFacts(recordId, entry.accountKeyBase64);
    var listed = 0;
    var revoked = 0;
    var excluded = 0;
    var approved = 0;
    for (final (i, cert) in list.devices.indexed) {
      if (cert.accountId != entry.accountId) continue;
      final bit = 1 << i;
      final id = cert.deviceId;
      listed |= bit;
      if (facts.revoked.contains(id)) revoked |= bit;
      if (group.removedDeviceIds.contains(id) ||
          entry.excludedDeviceIds.contains(id)) {
        excluded |= bit;
      }
      if (group.confirmNewDevices && entry.approvedDeviceIds.contains(id)) {
        approved |= bit;
      }
    }
    return GroupAuthorityCore.deviceAdmission(
      listed: listed,
      revoked: revoked,
      excluded: excluded,
      approved: approved,
      known: listed,
      matching: listed,
      confirm: group.confirmNewDevices,
      compromised: facts.compromised,
    ).current;
  }

  // The signed device list outlives projection changes made to fit old
  // clients. Never consult the mutable live view for a historical grant.
  Set<String> _pinnedMembers(GroupRecord group, {String? recordId}) {
    final result = group.activeMemberDeviceIds.toSet();
    if (group.isDissolved) return result;
    for (final entry in group.memberAccounts) {
      // The writer's prospective list becomes pinned only after the new
      // proof is accepted. Its digest is already available in the store.
      final pinned = recordId == null
          ? lists.get(entry.listDigest)
          : lists.pinnedListFor(entry);
      if (pinned == null ||
          pinned.accountId != entry.accountId ||
          pinned.version != entry.listVersion) {
        continue;
      }
      final eligible = _pinnedAdmission(group, entry, pinned, recordId);
      for (var mask = eligible; mask != 0; mask &= mask - 1) {
        final index = (mask & -mask).bitLength - 1;
        result.add(pinned.devices[index].deviceId);
      }
    }
    return result;
  }

  /// The account grant can end without a projected or pinned device
  /// departing. Use only signed restrictions and the original account key.
  Map<String, List<_AccountDeparture>> _departedAccounts(String recordId) =>
      _accountDepartures.putIfAbsent(recordId, () {
        final record = _records[recordId]!;
        return _accountBoundaries(record.parents, groupOf(record));
      });

  Map<String, List<_AccountDeparture>> _accountBoundaries(
    Iterable<String> parents,
    GroupRecord next,
  ) {
    final remaining = {
      for (final entry in next.memberAccounts) entry.accountKeyBase64: entry,
    };
    final result = <String, List<_AccountDeparture>>{};
    for (final parent in parents) {
      final before = groupOf(_records[parent]!);
      if (before.memberAccounts.isEmpty) continue;
      final removed = next.removedDeviceIds.toSet()
        ..removeAll(before.removedDeviceIds);
      for (final prior in before.memberAccounts) {
        final key = prior.accountKeyBase64;
        final held = remaining[key];
        if (held == null || held.accountId != prior.accountId) {
          (result[key] ??= []).add((
            parent: parent,
            accountId: prior.accountId,
            left: true,
            applies: (_) => true,
          ));
          continue;
        }
        // Confirmed devices were necessarily pinned. Ordinary signed
        // departures already cover them, including older checkpoint repair.
        if (before.confirmNewDevices) continue;
        final pin = held.listDigest == prior.listDigest
            ? null
            : lists.get(held.listDigest);
        final facts = accountFacts(parent, key);
        if (!next.confirmNewDevices &&
            removed.isEmpty &&
            held.excludedDeviceIds.every(prior.excludedDeviceIds.contains) &&
            (pin == null || pin.revoked.keys.every(facts.revoked.contains))) {
          continue;
        }
        (result[key] ??= []).add((
          parent: parent,
          accountId: prior.accountId,
          left: false,
          applies: (device) =>
              !_active(parent).contains(device) &&
              !before.removedDeviceIds.contains(device) &&
              !prior.excludedDeviceIds.contains(device) &&
              !facts.revoked.contains(device) &&
              (removed.contains(device) ||
                  held.excludedDeviceIds.contains(device) ||
                  (pin?.revoked.containsKey(device) ?? false) ||
                  (next.confirmNewDevices &&
                      !held.approvedDeviceIds.contains(device))),
        ));
      }
    }
    return result;
  }

  /// The signed cutoff for [author]'s departure at [removalId], as seen from
  /// [headId]. Removal records created before departure checkpoints existed
  /// carry none; for those, the earliest later record signed while [author]
  /// stayed departed supplies it. Admission records already capture every
  /// author's journal head, and owners sign a dedicated record otherwise, so
  /// authentic pre-removal history stays retrievable while anything signed
  /// past the cutoff is still rejected.
  GroupHistoryCheckpoint? _departureCheckpoint(
    String removalId,
    String author,
    String headId,
  ) {
    return _records[removalId]!.checkpoints[author] ??
        _departureEpoch(removalId, author, headId);
  }

  /// Legacy removal without a signed checkpoint. Preserve traversal order
  /// for tied sequences and ignore attestations after *any* readmission
  /// descending from this removal, even when another branch stayed clear.
  GroupHistoryCheckpoint? _departureEpoch(
    String removalId,
    String author,
    String headId,
  ) {
    if (removalId == headId) return null;
    final key = (headId, removalId, author);
    if (_departureEpochs.containsKey(key)) return _departureEpochs[key];
    final phases = _epoch(
      removalId,
      (record) => _active(record.id).contains(author),
    );
    GroupHistoryCheckpoint? earliest;
    for (final id in _ancestors(headId)) {
      if (id == removalId || phases[id] != GroupGrantPhase.uninterrupted) {
        continue;
      }
      final attested = _records[id]!.checkpoints[author];
      if (attested != null &&
          (earliest == null || attested.sequence < earliest.sequence)) {
        earliest = attested;
      }
    }
    if (_departureEpochs.length >= 4096) {
      _departureEpochs.remove(_departureEpochs.keys.first);
    }
    return _departureEpochs[key] = earliest;
  }

  /// Departed authors whose removal has no signed cutoff from the current
  /// head, and who stayed departed so a new record can still supply one.
  /// Their history from before removal stays rejected until a record carries
  /// a cutoff; group owners sign that record from their own journal.
  Set<String> departuresMissingCheckpoints() {
    final head = current;
    if (head == null) return const <String>{};
    if (_repairHead == head.id) return _missingRepairs;
    final candidates = <String>{};
    final active = _active(head.id);
    for (final recordId in _ancestors(head.id)) {
      for (final author in _departures(recordId).keys) {
        if (!_records[recordId]!.checkpoints.containsKey(author) &&
            !active.contains(author)) {
          candidates.add(author);
        }
      }
    }
    final missing = GroupAdmissionGraph.missingCheckpoints(
      _records,
      head.id,
      candidates,
      parents: (record) => record.parents,
      active: (record) => _active(record.id),
      hasCheckpoint: (record, author) => record.checkpoints.containsKey(author),
    );
    if (missing == null) {
      throw const FormatException('Invalid signed membership graph.');
    }
    _repairHead = head.id;
    return _missingRepairs = Set.unmodifiable(missing);
  }

  _GrantPlan _grantPlan(
    GroupHistoryEvent event,
    GroupMembershipRecord head, {
    required bool suspended,
  }) {
    if (_grantHead != head.id) {
      _grantHead = head.id;
      _grantPlans.clear();
      _grantCheckpointCount = 0;
    }
    final key = (
      event.membershipId,
      event.authorAccountId,
      event.authorDeviceId,
      suspended,
    );
    final cached = _grantPlans[key];
    if (cached != null) return cached;
    final atEvent = groupOf(_records[event.membershipId]!);
    final entry = atEvent.memberAccounts
        .where((entry) => entry.accountId == event.authorAccountId)
        .firstOrNull;
    final siblingKey = atEvent.memberDeviceIds.contains(event.authorDeviceId)
        ? null
        : entry?.accountKeyBase64;
    final admission = entry == null
        ? null
        : _records[event.membershipId]!.accountAdmission(entry);
    bool coversGrant(String parent) {
      if (!_isAncestor(event.membershipId, parent)) return false;
      if (entry == null) return true;
      final record = _records[parent]!;
      return groupOf(record).memberAccounts.any(
        (held) =>
            held.accountKeyBase64 == entry.accountKeyBase64 &&
            held.accountId == entry.accountId &&
            record.accountAdmission(held) == admission,
      );
    }

    final author = event.authorDeviceId;
    final rows = <GroupDepartureFacts>[];
    final cutoffs = <GroupHistoryCheckpoint?>[];
    for (final recordId in _ancestors(head.id)) {
      final departures = _departures(recordId)[author];
      final changes = siblingKey == null
          ? null
          : _departedAccounts(recordId)[siblingKey];
      if (departures == null && changes == null) continue;
      final record = _records[recordId]!;
      var pinned = 0;
      var projected = 0;
      var automatic = 0;
      var left = 0;
      var eligible = 0;
      if (departures != null) {
        for (final parent in departures) {
          final bit = 1 << record.parents.indexOf(parent);
          pinned |= bit;
          if (groupOf(_records[parent]!).hasActiveMember(author)) {
            projected |= bit;
          }
        }
      }
      if (changes != null) {
        for (final change in changes) {
          if (!change.applies(author)) continue;
          final bit = 1 << record.parents.indexOf(change.parent);
          automatic |= bit;
          if (change.left) left |= bit;
        }
      }
      for (final (i, parent) in record.parents.indexed) {
        final bit = 1 << i;
        if ((pinned | automatic) & bit != 0 && coversGrant(parent)) {
          eligible |= bit;
        }
      }
      if (eligible == 0) continue;
      // Only a signed device departure can establish continuous absence
      // for an older repair. Later admissions cannot attest a prior grant.
      final direct = record.checkpoints[author];
      final repaired = direct == null && pinned & eligible != 0
          ? _departureCheckpoint(recordId, author, head.id)
          : null;
      cutoffs.add(direct ?? repaired);
      rows.add((
        parents: record.parents.length,
        eligible: eligible,
        pinned: pinned,
        projected: projected,
        automatic: automatic,
        left: left,
        direct: direct != null,
        repaired: repaired != null,
        revoked:
            siblingKey != null &&
            accountFacts(recordId, siblingKey).revoked.contains(author),
      ));
    }
    final plan = GroupDepartureCore.plan(
      rows,
      sibling: siblingKey != null,
      suspended: suspended,
    );
    final _GrantPlan grant = (
      account: entry != null,
      verdict: plan.verdict,
      checkpoints: [for (final index in plan.selected) cutoffs[index]!],
    );
    final count = grant.checkpoints.length;
    if (count <= 4096) {
      while (_grantPlans.length >= 512 ||
          _grantCheckpointCount + count > 4096) {
        final old = _grantPlans.remove(_grantPlans.keys.first)!;
        _grantCheckpointCount -= old.checkpoints.length;
      }
      _grantPlans[key] = grant;
      _grantCheckpointCount += count;
    }
    return grant;
  }

  Future<bool> _isBeforeRemovalFences(
    GroupHistoryEvent event,
    GroupMembershipRecord head, {
    required bool suspended,
  }) async {
    final grant = _grantPlan(event, head, suspended: suspended);
    if (grant.verdict == GroupDepartureVerdict.deny) return false;
    for (final checkpoint in grant.checkpoints) {
      if (grant.account) {
        if (!await _onChain(event, checkpoint)) return false;
      } else if (event.sequence > checkpoint.sequence ||
          (event.sequence == checkpoint.sequence &&
              event.eventId != checkpoint.eventId)) {
        return false;
      }
    }
    // Only a departure covering this exact grant replaces the provisional
    // sibling cutoff. A departure before a re-admission says nothing about
    // events authored on the later grant.
    if (grant.verdict == GroupDepartureVerdict.checkSelected) return true;
    final cutoff = view?.cutoffFor(event.authorAccountId, event.authorDeviceId);
    return cutoff != null &&
        await _onChain(
          event,
          GroupHistoryCheckpoint(
            sequence: cutoff.sequence,
            eventId: cutoff.eventId,
          ),
        );
  }

  /// A revoked author's event counts only if it is the cutoff event or
  /// precedes it on the author's own chain. Sequence numbers alone would
  /// let a revoked device fill free numbers below its cutoff.
  Future<bool> _onChain(
    GroupHistoryEvent event,
    GroupHistoryCheckpoint cutoff,
  ) async {
    if (event.sequence > cutoff.sequence) return false;
    if (event.sequence == cutoff.sequence) {
      return event.eventId == cutoff.eventId;
    }
    final oracle = chainAdmits;
    return oracle != null && await oracle(event, cutoff);
  }

  bool _isAncestor(String ancestor, String descendant) =>
      _ancestors(descendant).contains(ancestor);

  /// History sync starts at the latest checkpoint of each departed author.
  /// A later chain may cross an interval when the author was not allowed to
  /// publish. Keep earlier signed anchors so sync can resume below that gap.
  Map<String, GroupHistoryCheckpoint> chainTargets({
    void Function(String author, String eventId)? earlier,
  }) {
    final head = current;
    if (head == null) return const {};
    final targets = <String, GroupHistoryCheckpoint>{};
    void target(String author, GroupHistoryCheckpoint checkpoint) {
      final previous = targets[author];
      if (previous == null || checkpoint.sequence > previous.sequence) {
        if (previous != null) earlier?.call(author, previous.eventId);
        targets[author] = checkpoint;
      } else if (checkpoint.eventId != previous.eventId) {
        earlier?.call(author, checkpoint.eventId);
      }
    }

    for (final recordId in _ancestors(head.id)) {
      for (final removal in _departures(recordId).entries) {
        final author = removal.key;
        final account = _facts[head.id]?.identities[author]?.accountId;
        if (account == null ||
            !removal.value.any(
              (id) => groupOf(
                _records[id]!,
              ).memberAccounts.any((entry) => entry.accountId == account),
            )) {
          continue;
        }
        final checkpoint = _departureCheckpoint(recordId, author, head.id);
        if (checkpoint != null) target(author, checkpoint);
      }
      // Some automatic siblings first appeared in the live view, before
      // any signed projection or device-list pin could include them.
      final departed = _departedAccounts(recordId);
      if (departed.isEmpty || view == null) continue;
      final record = _records[recordId]!;
      for (final grant in departed.entries) {
        for (final checkpoint in record.checkpoints.entries) {
          if (grant.value.any(
            (change) =>
                change.applies(checkpoint.key) &&
                view!.certFor(
                      change.accountId,
                      checkpoint.key,
                      accountKey: grant.key,
                    ) !=
                    null,
          )) {
            target(checkpoint.key, checkpoint.value);
          }
        }
      }
    }
    for (final cutoff in view?.allCutoffs ?? const <AccountCutoff>[]) {
      if (_active(head.id).contains(cutoff.deviceId) ||
          !targets.containsKey(cutoff.deviceId)) {
        final signed = targets[cutoff.deviceId];
        if (signed != null && signed.eventId != cutoff.eventId) {
          earlier?.call(cutoff.deviceId, signed.eventId);
        }
        targets[cutoff.deviceId] = GroupHistoryCheckpoint(
          sequence: cutoff.sequence,
          eventId: cutoff.eventId,
        );
      }
    }
    return targets;
  }

  /// A device acting for a member account without being in the signed
  /// projection: effective in the newest list of the first account that
  /// holds it (a later claimant of the same device id is ignored). Message
  /// events only; the signed projection never depends on this.
  GroupMemberProfile? _siblingProfile(
    GroupMembershipRecord head,
    String deviceId,
  ) {
    final group = groupOf(head);
    final lists = view;
    if (group.isDissolved ||
        lists == null ||
        group.memberAccounts.isEmpty ||
        group.memberDeviceIds.contains(deviceId) ||
        group.removedDeviceIds.contains(deviceId)) {
      return null;
    }
    for (final entry in group.memberAccounts) {
      // The signed head can move before the controller absorbs its lists.
      // An older live view must not restore a just-revoked projection as
      // an automatic sibling during that interval.
      final facts = accountFacts(head.id, entry.accountKeyBase64);
      if (facts.compromised || facts.revoked.contains(deviceId)) continue;
      for (final cert in lists.effectiveCerts(
        entry,
        confirmNewDevices: group.confirmNewDevices,
        pins: this.lists,
      )) {
        if (cert.deviceId != deviceId) continue;
        if (group.confirmNewDevices &&
            !matchesGroupDevicePin(
              cert,
              this.lists.pinnedListFor(entry)?.deviceFor(deviceId),
            )) {
          return null;
        }
        return profileFromCert(cert);
      }
    }
    return null;
  }

  /// Whether an account listed before [entry] holds [deviceId] effectively.
  bool _claimedByEarlier(
    GroupRecord group,
    GroupAccountMember entry,
    String deviceId,
  ) {
    final lists = view;
    if (lists == null) return false;
    for (final earlier in group.memberAccounts) {
      if (earlier.accountId == entry.accountId) return false;
      if (lists
          .effectiveCerts(
            earlier,
            confirmNewDevices: group.confirmNewDevices,
            pins: this.lists,
          )
          .any((cert) => cert.deviceId == deviceId)) {
        return true;
      }
    }
    return false;
  }

  /// Whether the view says [deviceId] no longer counts for its account
  /// (revoked, excluded or the account is compromised) at the current head.
  bool _suspended(GroupRecord group, String accountId, String deviceId) {
    final lists = view;
    if (lists == null) return false;
    for (final entry in group.memberAccounts) {
      if (entry.accountId != accountId) continue;
      final facts = lists.factsFor(entry);
      final local = lists.knows(entry) ? lists.current(accountId) : null;
      final pinned = this.lists.pinnedListFor(entry);
      final newest =
          pinned != null && (local == null || pinned.version > local.version)
          ? pinned
          : local;
      return lists.compromisedWith(entry, this.lists) ||
          facts.revoked.contains(deviceId) ||
          entry.excludedDeviceIds.contains(deviceId) ||
          (newest != null && newest.deviceFor(deviceId) == null);
    }
    return false;
  }

  /// The profile of an event's author as the referenced record vouches for
  /// it, or null when the author did not count then. A projected device is
  /// vouched for by the signed projection; any other device by its account's
  /// certificate in a verified list (message events only).
  ({GroupMemberProfile profile, bool suspended})? _authorProfile(
    GroupRecord group,
    GroupHistoryEvent event,
    GroupMembershipRecord head,
  ) {
    final accountId = event.authorAccountId;
    final deviceId = event.authorDeviceId;
    final projected = group.hasActiveMember(deviceId)
        ? group.memberProfileFor(deviceId)
        : null;
    final entry = group.memberAccounts
        .where((candidate) => candidate.accountId == accountId)
        .firstOrNull;
    if (entry == null) {
      return projected == null ? null : (profile: projected, suspended: false);
    }
    final lists = view;
    if (lists != null) {
      final latestEntry = groupOf(head).memberAccounts
          .where(
            (candidate) =>
                candidate.accountId == entry.accountId &&
                candidate.accountKeyBase64 == entry.accountKeyBase64,
          )
          .firstOrNull;
      if (lists.compromisedWith(latestEntry ?? entry, this.lists)) return null;
    }
    final atEvent = accountFacts(event.membershipId, entry.accountKeyBase64);
    if (atEvent.compromised || atEvent.revoked.contains(deviceId)) return null;
    final latest = accountFacts(head.id, entry.accountKeyBase64);
    if (latest.compromised) return null;
    final suspended =
        latest.revoked.contains(deviceId) ||
        _suspended(group, accountId, deviceId);
    var profile = projected;
    if (profile == null) {
      if (group.memberDeviceIds.contains(deviceId) ||
          group.removedDeviceIds.contains(deviceId) ||
          entry.excludedDeviceIds.contains(deviceId) ||
          lists == null ||
          _claimedByEarlier(group, entry, deviceId)) {
        return null;
      }
      // A sibling counts through the account's *effective* devices; a
      // revoked one only through the certificate it had, up to its cutoff.
      final cert = suspended
          ? this.lists.pinnedListFor(entry)?.deviceFor(deviceId) ??
                lists.certFor(
                  accountId,
                  deviceId,
                  accountKey: entry.accountKeyBase64,
                )
          : lists
                .effectiveCerts(
                  entry,
                  confirmNewDevices: group.confirmNewDevices,
                  pins: this.lists,
                )
                .where((c) => c.deviceId == deviceId)
                .firstOrNull;
      if (cert == null) return null;
      // The live list establishes eligibility, but the referenced record
      // pins the author key of an approved sibling, even after a refresh.
      if (group.confirmNewDevices) {
        if (!entry.approvedDeviceIds.contains(deviceId)) return null;
        final pinned = this.lists.pinnedListFor(entry)?.deviceFor(deviceId);
        if (pinned == null) return null;
        profile = profileFromCert(pinned);
      } else {
        profile = profileFromCert(cert);
      }
    }
    return profile == null ? null : (profile: profile, suspended: suspended);
  }

  /// Whether [deviceId] may receive history now: an active member of the
  /// head (not suspended in the view) or an effective sibling.
  bool _mayReceive(GroupMembershipRecord head, String deviceId) {
    final group = groupOf(head);
    final profile = group.memberProfileFor(deviceId);
    if (group.hasActiveMember(deviceId) && profile != null) {
      return !_suspended(group, profile.accountId, deviceId);
    }
    return _siblingProfile(head, deviceId) != null;
  }

  /// The record whose boundary governs what [deviceId] may read: the
  /// account's admission for a device of a member account, else the
  /// device's own.
  GroupMembershipRecord? _admissionFor(
    GroupMembershipRecord head,
    GroupRecord group,
    String deviceId,
  ) {
    final accountId =
        group.memberProfileFor(deviceId)?.accountId ??
        _siblingProfile(head, deviceId)?.accountId;
    if (accountId != null) {
      for (final entry in group.memberAccounts) {
        if (entry.accountId == accountId) {
          return _records[head.accountAdmission(entry)];
        }
      }
    }
    return _records[head.admissions[deviceId]];
  }

  /// A pending live copy was addressed under a specific membership.
  /// Group-wide history visibility may allow a new grant to read old
  /// history, but does not transfer a stale delivery obligation to it.
  bool _sameDeliveryGrant(String membershipId, String deviceId) {
    final head = current;
    final original = _records[membershipId];
    if (head == null ||
        original == null ||
        !_isAncestor(membershipId, head.id) ||
        !_mayReceive(head, deviceId)) {
      return false;
    }
    final then = _admissionFor(original, groupOf(original), deviceId);
    return then != null &&
        then.id == _admissionFor(head, groupOf(head), deviceId)?.id;
  }

  bool _withinAdmission(
    GroupHistoryEvent event,
    GroupMembershipRecord? admission,
  ) {
    if (admission == null) return false;
    return admission.historyVisibility == GroupHistoryVisibility.allRetained ||
        (_isAncestor(admission.id, event.membershipId) &&
            event.sequence >
                (admission.checkpoints[event.authorDeviceId]?.sequence ?? 0));
  }

  /// Current membership gates the recipient; the referenced historical record
  /// gates the original author. This permits legitimate older membership epochs
  /// without letting removed recipients request further history. Payload rules
  /// such as edit ownership and receipt recipients belong to the projection
  /// layer; this check establishes membership and authorship only.
  Future<bool> canReceive(
    GroupHistoryEvent event, {
    required String recipientDeviceId,
  }) async {
    final head = current;
    final membership = _records[event.membershipId];
    if (head == null ||
        membership == null ||
        event.kind == GroupEventKind.membership ||
        !_isAncestor(membership.id, head.id)) {
      return false;
    }
    final epoch = view?.epoch;
    final headGroup = groupOf(head);
    if (!_mayReceive(head, recipientDeviceId)) return false;
    final author = _authorProfile(groupOf(membership), event, head);
    if (author == null || epoch != view?.epoch) return false;
    final admission = _admissionFor(head, headGroup, recipientDeviceId);
    if (!_withinAdmission(event, admission)) return false;
    if (!await _isBeforeRemovalFences(
      event,
      head,
      suspended: author.suspended,
    )) {
      return false;
    }
    final verified = await event.verify(
      expectedGroupId: groupId,
      expectedAccountId: author.profile.accountId,
      expectedDeviceId: author.profile.deviceId,
      expectedSigningKeyBase64: author.profile.signingPublicKeyBase64!,
    );
    // A removal, conflict or revocation may arrive while signature
    // verification yields.
    return verified && current?.id == head.id && epoch == view?.epoch;
  }

  /// A carrier needs current group authorization too. This permission never
  /// authorizes a private conversation with either endpoint.
  Future<bool> canForward(
    GroupHistoryEvent event, {
    required String carrierDeviceId,
    required String recipientDeviceId,
  }) async {
    final allowed = await forwardingAuthority(
      event,
      carrierDeviceId: carrierDeviceId,
    );
    return allowed != null && allowed(recipientDeviceId);
  }

  /// Concurrent deliveries may share the same historical signature and
  /// carrier checks. Each recipient still needs a current read boundary.
  Future<bool Function(String)?> forwardingAuthority(
    GroupHistoryEvent event, {
    required String carrierDeviceId,
    bool originalGrant = false,
  }) async {
    final head = current;
    if (head == null) return null;
    final accounts = view;
    final epoch = accounts?.epoch;
    bool unchanged() =>
        current?.id == head.id &&
        identical(view, accounts) &&
        epoch == accounts?.epoch;
    if ((originalGrant &&
            !_sameDeliveryGrant(event.membershipId, carrierDeviceId)) ||
        !await canReceive(event, recipientDeviceId: carrierDeviceId) ||
        !unchanged()) {
      return null;
    }
    final group = groupOf(head);
    final held = accounts == null || group.memberAccounts.isEmpty
        ? const <String>{}
        : await admittedByRevokedAuthors();
    if (!unchanged()) return null;

    // Control proofs remain available for owner repair. An admitted
    // recipient under review receives no live or replayed message.
    return (recipient) =>
        unchanged() &&
        !held.contains(recipient) &&
        (originalGrant
            ? _sameDeliveryGrant(event.membershipId, recipient)
            : _mayReceive(head, recipient)) &&
        _withinAdmission(event, _admissionFor(head, group, recipient)) &&
        unchanged();
  }
}

/// A device's keys as a record or certificate pins them.
class _Ident {
  const _Ident(this.accountId, this.signingKey, this.encryptionKey, this.iroh);

  factory _Ident.ofProfile(GroupMemberProfile profile) => _Ident(
    profile.accountId,
    profile.signingPublicKeyBase64 ?? '',
    profile.publicKeyBase64,
    profile.irohEndpointId ?? '',
  );

  factory _Ident.ofCert(DeviceCert cert) => _Ident(
    cert.accountId,
    cert.signingKeyBase64,
    cert.encryptionKeyBase64,
    cert.irohEndpointId ?? signingKeyHex(cert.signingKeyBase64),
  );

  final String accountId;
  final String signingKey;
  final String encryptionKey;
  final String iroh;

  @override
  bool operator ==(Object other) =>
      other is _Ident &&
      other.accountId == accountId &&
      other.signingKey == signingKey &&
      other.encryptionKey == encryptionKey &&
      other.iroh == iroh;

  @override
  int get hashCode => Object.hash(accountId, signingKey, encryptionKey, iroh);
}

/// What a record's ancestry fixes, shared between records whenever a record
/// adds nothing.
class _Facts {
  _Facts(this.accounts, this.identities, this.banned);

  /// Account key -> what the lists pinned in the ancestry say.
  final Map<String, AccountFacts> accounts;
  final Map<String, _Ident> identities;

  /// Account keys whose ancestry shows a fork: they cannot rejoin.
  final Set<String> banned;

  _Facts withIdentities(Map<String, _Ident> next) =>
      identical(next, identities) ? this : _Facts(accounts, next, banned);
}

bool _digest(String value) => RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

part of 'group_authority_core.dart';

typedef GroupDeviceBranch = ({
  GroupRecord group,
  Map<String, String> admissions,
});
typedef GroupDeviceGrant = ({GroupAccountRole role, Set<String> eligible});
typedef GroupDeviceRoster = ({
  List<GroupMemberProfile> profiles,
  List<String> admins,
  List<String> moderators,
  List<String> removed,
});

_Owner? _loadDeviceMerge(DynamicLibrary library) {
  const symbol = 'conest_group_merge_devices_v1';
  if (!library.providesSymbol(symbol)) return null;
  final merge = library.lookupFunction<_OwnerNative, _Owner>(
    symbol,
    isLeaf: true,
  );
  final buffer = calloc<Int64>(3);
  try {
    final words = buffer.asTypedList(3);
    const owner = 4 | (4 << 10) | (4 << 13);
    const promotion = 1 | (1 << 10) | (3 << 13);
    words.setAll(0, [2, owner, promotion]);
    if (merge(buffer, 3) != 2 || words[1] != 4 || words[2] != 3) {
      throw StateError('Group device merge ABI mismatch');
    }
    words.setAll(0, [2, owner, promotion | (1 << 8)]);
    if (merge(buffer, 3) != 0 || merge(buffer, 1) != -1) {
      throw StateError('Group device merge conflict ABI mismatch');
    }
    return merge;
  } finally {
    calloc.free(buffer);
  }
}

class _DeviceChoice {
  int word = 0;
  GroupMemberProfile? profile;
  String? admission;
}

/// Evidence for the owner's automatic merge. The signed validator remains
/// independent. No account IDs, device addresses or keys leave the caller.
abstract final class GroupDeviceMerge {
  static const maxMembers = 16;
  static const maxBranches = 16;
  static const _maxRows = 1 + (maxMembers - 1) * (maxBranches + 1);
  static const _roleOffset = 10;
  static const _removed = 1 << 6;
  static const _identityConflict = 1 << 7;
  static const _admissionConflict = 1 << 8;
  static const _capable = 1 << 9;
  static const _denied = 5;

  static int _role(GroupRecord group, String id) => switch (group.roleFor(id)) {
    GroupMemberRole.owner => 4,
    GroupMemberRole.admin => 3,
    GroupMemberRole.moderator => 2,
    GroupMemberRole.member => 1,
    null => 0,
  };

  /// Keep the ancestor's order first, then additions from the newest head
  /// first. The same row's role and display profile can come from different
  /// heads. A profile change can never replace a pinned identity.
  static GroupDeviceRoster? select({
    required GroupRecord base,
    required List<GroupDeviceBranch> branches,
    required Map<String, GroupDeviceGrant> accounts,
    required Set<String> goneAccounts,
    required bool Function(GroupMemberProfile profile) identityAgrees,
  }) {
    if (branches.length < 2 ||
        branches.length > maxBranches ||
        base.isDissolved) {
      return null;
    }
    final rows = <String, _DeviceChoice>{
      for (final id in base.activeMemberDeviceIds)
        id: _DeviceChoice()..word = _role(base, id),
    };
    final previous = base.removedDeviceIds.toSet();
    final removed = <String>{};
    for (final (index, branch) in branches.indexed) {
      final group = branch.group;
      if (group.isDissolved || group.ownerDeviceId != base.ownerDeviceId) {
        return null;
      }
      for (final id in group.removedDeviceIds) {
        if (!previous.contains(id)) removed.add(id);
      }
      for (final id in group.activeMemberDeviceIds) {
        final row = rows[id] ??= _DeviceChoice();
        final admission = branch.admissions[id];
        if (admission == null) return null;
        row.profile ??= group.memberProfileFor(id);
        row.admission ??= admission;
        if (row.admission != admission) row.word |= _admissionConflict;
        row.word |= _role(group, id) << (_roleOffset + 3 * index);
      }
    }
    // At most fifteen different non-owners per signed roster, plus the
    // owner shared by the ancestor and every branch.
    if (rows.isEmpty || rows.length > _maxRows) return null;
    final merge = GroupAuthorityCore._native?.mergeDevices;
    final count = rows.length + 1;
    final buffer = merge == null ? null : calloc<Int64>(count);
    try {
      final words = buffer?.asTypedList(count) ?? Int64List(count);
      words[0] = branches.length | (accounts.isEmpty ? 0 : 32);
      for (final (index, entry) in rows.entries.indexed) {
        final id = entry.key;
        final row = entry.value;
        if (removed.contains(id)) row.word |= _removed;
        final profile = row.profile;
        if (profile != null) {
          if (!identityAgrees(profile)) row.word |= _identityConflict;
          if (profile.featureCapabilities.contains(
            ApplicationCapability.groupAccountsV1,
          )) {
            row.word |= _capable;
          }
          final account = accounts[profile.accountId];
          if (goneAccounts.contains(profile.accountId) ||
              (account != null && !account.eligible.contains(id))) {
            row.word |= _denied << 3;
          } else if (account != null) {
            final role = switch (account.role) {
              GroupAccountRole.owner => id == base.ownerDeviceId ? 4 : 3,
              GroupAccountRole.admin => 3,
              GroupAccountRole.moderator => 2,
              GroupAccountRole.member => 1,
            };
            row.word |= role << 3;
          }
        }
        words[index + 1] = row.word;
      }
      final selected = merge == null
          ? _compatibility(words)
          : merge(buffer!, count);
      if (selected == 0) return null;
      if (selected < 0 || selected > maxMembers || words[1] != 4) {
        throw StateError('Invalid device merge response');
      }
      final profiles = <GroupMemberProfile>[];
      final admins = <String>[];
      final moderators = <String>[];
      for (final (index, row) in rows.values.indexed) {
        final role = words[index + 1];
        if (role == 0) continue;
        final profile = row.profile;
        final account = (row.word >> 3) & 7;
        if (profile == null ||
            role < 1 ||
            role > 4 ||
            (role == 4) != (profile.deviceId == base.ownerDeviceId) ||
            (row.word & (_identityConflict | _removed)) != 0 ||
            (account != 0 && role != account)) {
          throw StateError('Device merge expanded a grant');
        }
        profiles.add(profile);
        previous.remove(profile.deviceId);
        if (role == 3) admins.add(profile.deviceId);
        if (role == 2) moderators.add(profile.deviceId);
      }
      if (profiles.length != selected) {
        throw StateError('Invalid device merge count');
      }
      return (
        profiles: profiles,
        admins: admins,
        moderators: moderators,
        removed: [...previous, ...removed],
      );
    } finally {
      if (buffer != null) calloc.free(buffer);
    }
  }

  // Older libraries lack the device roster decision. Only locally packed,
  // verified rows use this path.
  static int _compatibility(Int64List words) {
    final branches = words[0] & 31;
    var count = 0;
    for (var i = 1; i < words.length; i++) {
      final row = words[i];
      final before = row & 7;
      final account = (row >> 3) & 7;
      var drop = account == _denied || row & _removed != 0;
      var role = before;
      var seen = 0;
      for (var j = 0; j < branches; j++) {
        final next = (row >> (_roleOffset + 3 * j)) & 7;
        if (next == 0) {
          if (before != 0) drop = true;
          continue;
        }
        seen |= 1 << next;
        if (role == before) role = next;
      }
      if (drop || count == maxMembers) {
        if (i == 1) return 0;
        words[i] = 0;
        continue;
      }
      if (account != 0) role = account;
      if (row & _identityConflict != 0 ||
          (account == 0 &&
              row & _admissionConflict != 0 &&
              seen & (seen - 1) != 0) ||
          (words[0] & 32 != 0 && role >= 3 && row & _capable == 0) ||
          (role == 4) != (i == 1)) {
        return 0;
      }
      words[i] = role;
      count++;
    }
    return count;
  }
}

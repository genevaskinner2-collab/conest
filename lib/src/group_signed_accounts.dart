part of 'group_authority_core.dart';

typedef _SignedAccountsNative = Int32 Function(Pointer<Uint16>, UintPtr, Uint8);
typedef _SignedAccounts = int Function(Pointer<Uint16>, int, int);
const _accountWidth = 16;

_SignedAccounts? _loadSignedAccounts(DynamicLibrary library) {
  const symbol = 'conest_group_signed_accounts_v1';
  if (!library.providesSymbol(symbol)) return null;
  final check = library.lookupFunction<_SignedAccountsNative, _SignedAccounts>(
    symbol,
    isLeaf: true,
  );
  final probe = calloc<Uint16>(_accountWidth);
  try {
    // Two listed devices. Only the first is approved and projected.
    probe[1] = 3;
    for (final i in [2, 3, 4, 10, 11]) {
      probe[i] = 1;
    }
    if (check(probe, _accountWidth, 1) != 0 ||
        check(probe, _accountWidth, 2) != 9 ||
        check(probe, _accountWidth - 1, 1) != -1) {
      throw StateError('Signed group account ABI mismatch');
    }
    return check;
  } finally {
    calloc.free(probe);
  }
}

int _roleWord(GroupAccountRole role) => switch (role) {
  GroupAccountRole.member => 0,
  GroupAccountRole.moderator => 1,
  GroupAccountRole.admin => 2,
  GroupAccountRole.owner => 3,
};

_Decide? _loadAccountChange(DynamicLibrary library) {
  const symbol = 'conest_group_account_change_v1';
  if (!library.providesSymbol(symbol)) return null;
  final check = library.lookupFunction<_Native, _Decide>(symbol, isLeaf: true);
  if (check(2, 2, 2, 2, 4, 0, 5) != 3 ||
      check(2, 2, 2, 1, 4, 0, 5) != -3 ||
      check(1, 0, 0, 0, 0, 1, 12) != 1 ||
      check(1, 2, 2, 2, 4, 0, 5) != -1) {
    throw StateError('Signed group account change ABI mismatch');
  }
  return check;
}

/// Select the proof requirements for one signed account. The caller
/// compares the proposed key and admission to every verified parent.
({bool verifyFold, GroupAccountMember? limitedBy}) classifySignedAccountChange({
  required GroupAccountMember entry,
  required GroupAccountMember? authority,
  required int parents,
  required int holders,
  required int matchingKeys,
  required int matchingGrants,
  required int folded,
  required bool limited,
  required bool banned,
}) {
  bool differs(List<String> a, List<String> b) {
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return true;
    }
    return false;
  }

  final pinChanged =
      authority != null && entry.listDigest != authority.listDigest;
  final policyChanged =
      authority != null &&
      (differs(entry.approvedDeviceIds, authority.approvedDeviceIds) ||
          differs(entry.excludedDeviceIds, authority.excludedDeviceIds));
  final newer = pinChanged && entry.listVersion > authority.listVersion;
  final roles =
      _roleWord(entry.role) |
      (authority == null ? 0 : (_roleWord(authority.role) + 1) << 2);
  final flags =
      (limited ? 1 : 0) |
      (banned ? 2 : 0) |
      (entry.admission != null ? 4 : 0) |
      (entry.upgrade != null ? 8 : 0) |
      (pinChanged ? 16 : 0) |
      (newer ? 32 : 0) |
      (policyChanged ? 64 : 0);
  final check =
      GroupAuthorityCore._native?.accountChange ?? _legacyAccountChange;
  final code = check(
    parents,
    holders,
    matchingKeys,
    matchingGrants,
    roles,
    folded,
    flags,
  );
  if (code < 0 || code > 3) {
    throw FormatException(switch (code) {
      -2 => 'An account key cannot change.',
      -3 => 'An admission boundary cannot change for an existing account.',
      -4 => 'Invalid account admission.',
      -5 => 'An upgrade proof only folds a member.',
      -6 => 'Only the owner changes roles.',
      -7 => 'Only the owner changes an admin account.',
      -8 => 'A device list cannot go back.',
      -9 => 'An account with a forked device list cannot rejoin.',
      -10 => 'Only one member folds into an account.',
      -11 => 'A new account joins as a member.',
      -12 => 'Invalid new account entry.',
      _ => 'Invalid signed account change.',
    });
  }
  return (verifyFold: code == 1, limitedBy: code == 3 ? authority : null);
}

int _legacyAccountChange(
  int parents,
  int holders,
  int keys,
  int grants,
  int roles,
  int folded,
  int flags,
) {
  final prior = (roles >> 2) - 1;
  final role = roles & 3;
  final limited = flags & 1 != 0;
  if (parents < 1 ||
      parents > 16 ||
      holders < 0 ||
      holders > parents ||
      keys < 0 ||
      keys > holders ||
      grants < 0 ||
      grants > holders ||
      (flags & 4 == 0 && grants != 0) ||
      folded < 0 ||
      folded > 16 ||
      (holders != 0 && folded != 0)) {
    return -1;
  }
  if (holders == 0) {
    if (flags & 2 != 0) return -9;
    if (folded > 1) return -10;
    if (folded == 1) return 1;
    if (limited && role != 0) return -11;
    return flags & 12 == 0 ? 0 : -12;
  }
  if (keys != holders) return -2;
  if (holders == parents && grants != holders) return -3;
  if (holders < parents && flags & 4 != 0) return -4;
  if (flags & 8 != 0) return -5;
  if (!limited || prior < 0) return 2;
  if (role != prior) return -6;
  if (role != 0 && flags & (16 | 64) != 0) return -7;
  if (flags & (16 | 32) == 16) return -8;
  return 3;
}

/// One verified list and the signed facts for its account. The caller has
/// already checked signer authority, list digests and admission boundaries.
typedef SignedAccountEvidence = ({
  GroupAccountMember entry,
  GroupAccountMember? limitedBy,
  AccountDeviceList list,
  Set<String> revoked,
  bool compromised,
  List<GroupMemberProfile> projected,
});

/// Validate the entire record at once. Device identifiers, keys and local
/// account observations never cross the boundary.
void validateSignedGroupAccounts({
  required GroupRecord group,
  required List<SignedAccountEvidence> accounts,
  required Set<String> deviceOnly,
  required bool previouslyConfirmed,
  required bool Function(DeviceCert, GroupMemberProfile) sameIdentity,
}) {
  if (accounts.length > maxGroupAccounts ||
      accounts.length != group.memberAccounts.length) {
    throw const FormatException('Invalid account members.');
  }
  if (accounts.isEmpty) return;
  final mode = !group.confirmNewDevices
      ? 0
      : previouslyConfirmed
      ? 1
      : 2;
  final check = GroupAuthorityCore._native?.signed;
  final count = _accountWidth * accounts.length;
  final buffer = check == null ? null : calloc<Uint16>(count);
  try {
    final words = buffer?.asTypedList(count) ?? Uint16List(count);
    for (final (index, account) in accounts.indexed) {
      final start = index * _accountWidth;
      final entry = account.entry;
      final prior = account.limitedBy;
      final devices = account.list.devices;
      if (devices.length > maxAccountDevices ||
          account.projected.length > 16 ||
          entry.approvedDeviceIds.length > maxGroupAccountDeviceIds ||
          entry.excludedDeviceIds.length > maxGroupAccountDeviceIds ||
          (prior?.excludedDeviceIds.length ?? 0) > maxGroupAccountDeviceIds) {
        throw const FormatException('Invalid signed group account.');
      }
      final role = _roleWord(entry.role);
      words[start] =
          role | (account.compromised ? 4 : 0) | (prior == null ? 0 : 8);
      words[start + 1] = (1 << devices.length) - 1;
      words[start + 2] = entry.approvedDeviceIds.length;
      words[start + 3] = account.projected.length;
      final positions = <String, int>{};
      for (final (i, cert) in devices.indexed) {
        final id = cert.deviceId;
        final bit = 1 << i;
        positions[id] = i;
        if (account.revoked.contains(id)) words[start + 6] |= bit;
        if (deviceOnly.contains(id)) words[start + 15] |= bit;
      }
      int mask(List<String> ids) {
        var result = 0;
        for (final id in ids) {
          final i = positions[id];
          if (i != null) result |= 1 << i;
        }
        return result;
      }

      words[start + 4] = mask(entry.approvedDeviceIds);
      words[start + 5] = mask(entry.excludedDeviceIds);
      if (prior != null) {
        words[start + 7] = mask(prior.approvedDeviceIds);
        // A prior exclusion may refer to a now unlisted device. Give
        // these two masks their own slots so it cannot disappear silently.
        for (final (i, id) in prior.excludedDeviceIds.indexed) {
          if (!entry.excludedDeviceIds.contains(id)) words[start + 8] |= 1 << i;
          if (account.revoked.contains(id)) words[start + 9] |= 1 << i;
        }
      }
      for (final profile in account.projected) {
        final id = profile.deviceId;
        final i = positions[id];
        if (i == null) continue;
        final bit = 1 << i;
        words[start + 10] |= bit;
        if (sameIdentity(devices[i], profile)) words[start + 11] |= bit;
        if (id == group.ownerDeviceId) {
          words[start + 12] |= bit;
        } else if (group.adminDeviceIds.contains(id)) {
          words[start + 13] |= bit;
        } else if (group.moderatorDeviceIds.contains(id)) {
          words[start + 14] |= bit;
        }
      }
    }
    final code = check == null
        ? _legacySignedAccounts(words, mode)
        : check(buffer!, count, mode);
    if (code != 0) {
      throw FormatException(switch (code) {
        1 => 'Approvals need device confirmation.',
        2 => 'Approved devices must be listed.',
        3 => 'Approvals only grow.',
        4 => 'A projected device is not effective for its account.',
        5 => 'A projected device must have its account role.',
        6 => 'The owner account must project its owner.',
        7 => 'Only the owner account holds the owner.',
        8 => 'Only one account holds the owner.',
        9 => 'Switching on confirmation approves every current device.',
        10 => 'A device-only member appears in an account list.',
        _ => 'Invalid signed group account.',
      });
    }
  } finally {
    if (buffer != null) calloc.free(buffer);
  }
}

// Libraries predating the batch ABI receive the same signed evidence.
int _legacySignedAccounts(Uint16List words, int mode) {
  int population(int bits) {
    var count = 0;
    while (bits != 0) {
      bits &= bits - 1;
      count++;
    }
    return count;
  }

  var owners = 0;
  var incomplete = false;
  var deviceOnly = false;
  for (var i = 0; i < words.length; i += _accountWidth) {
    final flags = words[i];
    final role = flags & 3;
    final approved = words[i + 4];
    final present = words[i + 1] & ~(words[i + 5] | words[i + 6]);
    final projected = words[i + 10];
    if (mode == 0 && words[i + 2] != 0) return 1;
    if (population(approved) != words[i + 2]) return 2;
    if (flags & 8 != 0 &&
        (words[i + 7] & present & ~approved != 0 ||
            words[i + 8] & ~words[i + 9] != 0)) {
      return 3;
    }
    final allowed = flags & 4 != 0
        ? 0
        : mode == 0
        ? present
        : present & approved;
    if (population(projected) != words[i + 3] ||
        projected & ~(allowed & words[i + 11]) != 0) {
      return 4;
    }
    final owner = words[i + 12];
    if (role != 3 && owner != 0) return 7;
    if (words[i + 13] != (role >= 2 ? projected & ~owner : 0) ||
        words[i + 14] != (role == 1 ? projected : 0)) {
      return 5;
    }
    if (role == 3) {
      owners++;
      if (owner == 0) return 6;
    }
    incomplete |= mode == 2 && approved != present;
    deviceOnly |= words[i + 15] != 0;
  }
  if (owners > 1) return 8;
  if (incomplete) return 9;
  if (deviceOnly) return 10;
  return 0;
}

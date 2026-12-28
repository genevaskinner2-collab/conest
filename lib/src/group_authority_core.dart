import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'account/account_model.dart';
import 'group_account_member.dart';
import 'models.dart';
import 'native_library.dart' show conestNativeLibraryCandidates;

part 'group_signed_accounts.dart';

typedef GroupDeputy = ({String signer, Set<String> removed, bool handoff});
typedef GroupOwnerProjection = ({
  Set<String> removed,
  List<String> added,
  DateTime? wakeAt,
  bool pin,
});

typedef _Native =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Decide = int Function(int, int, int, int, int, int, int);
typedef _OwnerNative = Int64 Function(Pointer<Int64>, UintPtr);
typedef _Owner = int Function(Pointer<Int64>, int);
typedef _Authority = ({
  _Decide elect,
  _Decide admin,
  _Owner? owner,
  _SignedAccounts? signed,
});

_Owner? _loadOwner(DynamicLibrary library) {
  const symbol = 'conest_group_owner_projection_v1';
  if (!library.providesSymbol(symbol)) return null;
  final owner = library.lookupFunction<_OwnerNative, _Owner>(
    symbol,
    isLeaf: true,
  );
  // Keep the owner, remove slot two, add the first due sibling and wake
  // one microsecond later for the other. The delay must agree across ABIs.
  final probe = calloc<Int64>(11);
  try {
    probe[0] = 4;
    probe[1] = 2;
    probe[2] = 1;
    probe[3] = 1;
    probe[4] = GroupAuthorityCore.adminProjectionDelay.inMicroseconds;
    probe[5] = 1;
    probe[10] = 1;
    if (owner(probe, 11) != (2 | (2 << 16) | (3 << 32) | (1 << 37)) ||
        owner(probe, 5) != -2) {
      throw StateError('Group owner projection ABI mismatch');
    }
    return owner;
  } finally {
    calloc.free(probe);
  }
}

_Authority? _load() {
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    const deputySymbol = 'conest_group_deputy_v1';
    const adminSymbol = 'conest_group_admin_v1';
    if (!library.providesSymbol(deputySymbol) ||
        !library.providesSymbol(adminSymbol)) {
      return null;
    }
    final elect = library.lookupFunction<_Native, _Decide>(
      deputySymbol,
      isLeaf: true,
    );
    final admin = library.lookupFunction<_Native, _Decide>(
      adminSymbol,
      isLeaf: true,
    );
    if (elect(4, 15, 1, 4, 7, 1, 0) != (4 | (1 << 16) | (1 << 32)) ||
        elect(4, 7, 1, 4, 7, 1, 0) != 0 ||
        admin(2, 2, 4, 2, 0, 3, 0) != 1 ||
        admin(2, 2, 4, 2, 0, 7, 0) != 0) {
      throw StateError('Group authority ABI mismatch');
    }
    return (
      elect: elect,
      admin: admin,
      owner: _loadOwner(library),
      signed: _loadSignedAccounts(library),
    );
  }
  return null;
}

/// The validator supplies revocations from signed ancestry and the writer
/// proposes a pin using verified local lists. Device keys and identities
/// stay on this side of the ABI.
class GroupAuthorityCore {
  static final _Authority? _native = _load();
  static bool get isNative => _native != null;
  static bool get isOwnerNative => _native?.owner != null;
  static bool get isSignedNative => _native?.signed != null;
  static const adminProjectionDelay = Duration(hours: 24);
  static const _unknown = -0x8000000000000000;
  static const _maxTime = 8640000000000000000;

  /// One command per verified account, after all approval and pin checks.
  /// Existing devices are numbered within this account's signed projection.
  /// Additions are numbered separately, in effective certificate order.
  /// A null result retires the writer because the owner would be removed.
  static GroupOwnerProjection? ownerProjection({
    required int groupSize,
    required String ownerId,
    required Set<String> projected,
    required List<String> effective,
    required GroupAccountRole role,
    required bool newerList,
    required bool newRevocations,
    required DateTime now,
    required DateTime? Function(String) firstSeen,
  }) {
    final privileged = role != GroupAccountRole.member;
    if (groupSize < 1 ||
        groupSize > 16 ||
        projected.length > groupSize ||
        effective.length > 16 ||
        (projected.length == groupSize && !projected.contains(ownerId)) ||
        (projected.contains(ownerId) && !privileged)) {
      throw StateError('Invalid signed group projection');
    }
    final native = _native?.owner;
    if (native == null) {
      // Libraries that already support deputy and admin validation can
      // still predate the owner writer. Keep their signed order and cap.
      final removed = projected.difference(effective.toSet());
      if (removed.contains(ownerId)) return null;
      final room = 16 - groupSize + removed.length;
      final added = <String>[];
      var pin = removed.isNotEmpty || newRevocations;
      DateTime? wakeAt;
      for (final id in effective) {
        if (projected.contains(id)) continue;
        if (privileged) {
          final first = firstSeen(id);
          if (first == null ||
              first.microsecondsSinceEpoch >
                  _maxTime - adminProjectionDelay.inMicroseconds) {
            continue;
          }
          final due = first.add(adminProjectionDelay);
          if (due.isAfter(now)) {
            if (wakeAt == null || due.isBefore(wakeAt)) wakeAt = due;
            continue;
          }
        }
        if (newerList) pin = true;
        if (added.length < room) added.add(id);
      }
      return (
        removed: removed,
        added: added,
        wakeAt: wakeAt,
        pin: pin || added.isNotEmpty,
      );
    }
    final positions = <String, int>{};
    for (final id in projected) {
      positions[id] = 1 << positions.length;
    }
    final count = 5 + 2 * effective.length;
    final input = calloc<Int64>(count);
    try {
      final words = input.asTypedList(count);
      words[0] = groupSize;
      words[1] = projected.length;
      words[2] = positions[ownerId] ?? 0;
      words[3] =
          (privileged ? 1 : 0) | (newerList ? 2 : 0) | (newRevocations ? 4 : 0);
      words[4] = now.microsecondsSinceEpoch;
      for (var i = 0; i < effective.length; i++) {
        final id = effective[i];
        final old = positions[id] ?? 0;
        words[5 + i * 2] = old;
        words[6 + i * 2] = privileged && old == 0
            ? firstSeen(id)?.microsecondsSinceEpoch ?? _unknown
            : _unknown;
      }
      final result = native(input, count);
      if (result == -2) return null;
      final removed = result & 0xffff;
      final added = (result >> 16) & 0xffff;
      final wake = (result >> 32) & 31;
      final pin = result & (1 << 37) != 0;
      if (result < 0 ||
          result >> 38 != 0 ||
          removed >> projected.length != 0 ||
          added >> effective.length != 0 ||
          wake > effective.length ||
          removed & words[2] != 0 ||
          (!pin && (removed != 0 || added != 0))) {
        throw StateError('Invalid group owner projection');
      }
      return (
        removed: {
          for (final entry in positions.entries)
            if (removed & entry.value != 0) entry.key,
        },
        added: [
          for (var i = 0; i < effective.length; i++)
            if (added & (1 << i) != 0) effective[i],
        ],
        wakeAt: wake == 0
            ? null
            : DateTime.fromMicrosecondsSinceEpoch(
                words[6 + (wake - 1) * 2] + adminProjectionDelay.inMicroseconds,
                isUtc: true,
              ),
        pin: pin,
      );
    } finally {
      calloc.free(input);
    }
  }

  /// One command for an ordinary admin edit. The union of the two signed
  /// projections has at most 32 device IDs. Resolve IDs once on this side
  /// and keep keys and profile data out of the ABI.
  static bool permitsAdminUpdate(
    GroupRecord previous,
    GroupRecord next, {
    required String actor,
    required bool visibilityChanged,
  }) {
    final before = previous.signedView;
    final after = next.signedView;
    final oldMembers = before.activeMemberDeviceIds;
    final newMembers = after.activeMemberDeviceIds;
    if (oldMembers.length > 16 || newMembers.length > 16) return false;
    final positions = <String, int>{};
    int members(List<String> devices) {
      var bits = 0;
      for (final id in devices) {
        bits |= positions[id] ??= 1 << positions.length;
      }
      return bits;
    }

    int roles(List<String> ids, int active) {
      var bits = 0;
      for (final id in ids) {
        bits |= positions[id] ?? 0;
      }
      return bits & active;
    }

    final previousMask = members(oldMembers);
    final actorBit = positions[actor];
    if (actorBit == null) return false;
    final nextMask = members(newMembers);
    final admins = roles(before.adminDeviceIds, previousMask);
    final moderators = roles(before.moderatorDeviceIds, previousMask);
    final nextAdmins = roles(after.adminDeviceIds, nextMask);
    final nextModerators = roles(after.moderatorDeviceIds, nextMask);
    final policyChanged =
        after.ownerDeviceId != before.ownerDeviceId ||
        after.title != before.title ||
        after.isDissolved ||
        visibilityChanged;
    final native = _native;
    if (native == null) {
      // Older libraries use the same policy for retained roles.
      return !policyChanged &&
          actorBit & admins != 0 &&
          admins == nextAdmins &&
          moderators & nextMask == nextModerators;
    }
    return switch (native.admin(
      actorBit,
      admins,
      moderators,
      nextAdmins,
      nextModerators,
      nextMask,
      policyChanged ? 1 : 0,
    )) {
      0 => false,
      1 => true,
      _ => throw StateError('Invalid group admin response'),
    };
  }

  static GroupDeputy? deputy(
    GroupRecord group,
    GroupAccountMember entry,
    Set<String> revoked,
  ) {
    final signed = group.signedView;
    final devices = signed.activeMemberDeviceIds;
    final n = devices.length;
    if (n == 0 || n > 16) return null;
    devices.sort();
    var capable = 0;
    var owner = 0;
    var admins = 0;
    var projected = 0;
    var suspended = 0;
    var excluded = 0;
    for (var i = 0; i < n; i++) {
      final device = devices[i];
      final profile = signed.memberProfileFor(device);
      if (profile == null) return null;
      final bit = 1 << i;
      if (profile.featureCapabilities.contains(
        ApplicationCapability.groupAccountsV1,
      )) {
        capable |= bit;
      }
      if (device == signed.ownerDeviceId) owner |= bit;
      if (signed.adminDeviceIds.contains(device)) admins |= bit;
      if (profile.accountId == entry.accountId) projected |= bit;
      if (revoked.contains(device)) suspended |= bit;
      if (entry.excludedDeviceIds.contains(device)) excluded |= bit;
    }
    if (owner == 0 || owner & admins != 0) return null;
    final elect = _native?.elect ?? _legacy;
    final result = elect(
      n,
      capable,
      owner,
      admins,
      projected,
      suspended,
      excluded,
    );
    if (result == 0) return null;
    final signer = result & 0xffff;
    final removed = (result >> 16) & 0xffff;
    final handoff = result >> 32;
    if (result < 0 ||
        handoff > 1 ||
        signer == 0 ||
        signer & (signer - 1) != 0 ||
        (signer | removed) >> n != 0 ||
        removed == 0 ||
        signer & removed != 0) {
      throw StateError('Invalid group authority response');
    }
    return (
      signer: devices[signer.bitLength - 1],
      removed: {
        for (var i = 0; i < n; i++)
          if (removed & (1 << i) != 0) devices[i],
      },
      handoff: handoff == 1,
    );
  }

  // Compatibility with libraries predating conest_group_deputy_v1.
  static int _legacy(
    int n,
    int capable,
    int owner,
    int admins,
    int projected,
    int revoked,
    int excluded,
  ) {
    if (capable != (1 << n) - 1) return 0;
    final removed = projected & revoked;
    if (removed == 0) return 0;
    final handoff = removed & owner != 0;
    var eligible = projected & ~(owner | removed | excluded);
    if (handoff) eligible &= admins;
    if (eligible == 0) return 0;
    return (eligible & -eligible) | (removed << 16) | (handoff ? 1 << 32 : 0);
  }
}

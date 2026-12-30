import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'account/account_model.dart';
import 'group_account_member.dart';
import 'models.dart';
import 'native_library.dart' show conestNativeLibraryCandidates;

part 'group_device_merge.dart';
part 'group_signed_accounts.dart';

typedef GroupDeputy = ({String signer, Set<String> removed, bool handoff});
typedef GroupAccountBranch = ({
  GroupAccountMember entry,
  AccountDeviceList list,
  String admission,
});
typedef GroupOwnerProjection = ({
  Set<String> removed,
  List<String> added,
  DateTime? wakeAt,
  bool pin,
});

typedef _Native =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Decide = int Function(int, int, int, int, int, int, int);
typedef _DeliveryNative = Int32 Function(Int32);
typedef _Delivery = int Function(int);
typedef _RecipientNative = Int32 Function(Int32, Int32, Int32, Int32);
typedef _Recipient = int Function(int, int, int, int);
typedef _OwnerNative = Int64 Function(Pointer<Int64>, UintPtr);
typedef _Owner = int Function(Pointer<Int64>, int);
typedef _Electorate = ({
  List<String> devices,
  int capable,
  int owner,
  int admins,
  int projected,
  int suspended,
  int excluded,
});
typedef _Authority = ({
  _Decide elect,
  _Decide? change,
  _Decide? admission,
  _Decide admin,
  _Delivery? delivery,
  _Delivery? identity,
  _Recipient? recipient,
  _Owner? owner,
  _Owner? mergeAccount,
  _Owner? mergeDevices,
  _SignedAccounts? signed,
  _Decide? accountChange,
});

_Owner? _loadAccountMerge(DynamicLibrary library) {
  const symbol = 'conest_group_merge_account_v1';
  if (!library.providesSymbol(symbol)) return null;
  final merge = library.lookupFunction<_OwnerNative, _Owner>(
    symbol,
    isLeaf: true,
  );
  final probe = calloc<Int64>(7);
  try {
    probe.asTypedList(7).setAll(0, [0, 16, 0x10003, 0, 33, 0x10003, 0]);
    if (merge(probe, 7) != (34 | (3 << 24)) || merge(probe, 5) != -1) {
      throw StateError('Group account merge ABI mismatch');
    }
    probe[0] = 16;
    if (merge(probe, 7) != 0) {
      throw StateError('Group account merge conflict ABI mismatch');
    }
    return merge;
  } finally {
    calloc.free(probe);
  }
}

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
    const changeSymbol = 'conest_group_deputy_change_v1';
    final change = library.providesSymbol(changeSymbol)
        ? library.lookupFunction<_Native, _Decide>(changeSymbol, isLeaf: true)
        : null;
    // The projected admin may take over the revoked owner's account,
    // resolving with the newest pinned list. An older pin is refused.
    if (change != null &&
        (change(0x70007, 0x40001, 0x10005, 0x40006, 4, 0, 3) != 1 ||
            change(0x70007, 0x40001, 0x10005, 0x40006, 4, -1, 3) != 0)) {
      throw StateError('Group deputy transition ABI mismatch');
    }
    const admissionSymbol = 'conest_group_device_admission_v1';
    final admission = library.providesSymbol(admissionSymbol)
        ? library.lookupFunction<_Native, _Decide>(
            admissionSymbol,
            isLeaf: true,
          )
        : null;
    if (admission != null &&
        (admission(15, 1, 2, 4, 12, 4, 0) != (4 | (8 << 16)) ||
            admission(15, 1, 2, 4, 12, 4, 1) != (4 | (8 << 32)) ||
            admission(15, 1, 2, 4, 12, 4, 2) != 0)) {
      throw StateError('Group device admission ABI mismatch');
    }
    const deliverySymbol = 'conest_group_delivery_v1';
    final delivery = library.providesSymbol(deliverySymbol)
        ? library.lookupFunction<_DeliveryNative, _Delivery>(
            deliverySymbol,
            isLeaf: true,
          )
        : null;
    if (delivery != null &&
        (delivery(41) != 0x808 ||
            delivery(71) != 0x704 ||
            delivery(128) != -1)) {
      throw StateError('Group delivery ABI mismatch');
    }
    const identitySymbol = 'conest_group_recipient_identity_v1';
    final identity = library.providesSymbol(identitySymbol)
        ? library.lookupFunction<_DeliveryNative, _Delivery>(
            identitySymbol,
            isLeaf: true,
          )
        : null;
    if (identity != null &&
        (identity(7) != 1 ||
            identity(15) != 0 ||
            identity(63) != 1 ||
            identity(127) != 0 ||
            identity(255) != 1 ||
            identity(23) != -1)) {
      throw StateError('Group recipient identity ABI mismatch');
    }
    const recipientSymbol = 'conest_group_recipient_v1';
    final recipient = library.providesSymbol(recipientSymbol)
        ? library.lookupFunction<_RecipientNative, _Recipient>(
            recipientSymbol,
            isLeaf: true,
          )
        : null;
    if (recipient != null &&
        (recipient(49, 0, 0, 0) != 1 ||
            recipient(53, 0, 0, 0) != 0 ||
            recipient(14, 2, 3, 3) != 1 ||
            recipient(14, 2, 3, 1) != 0 ||
            recipient(2, 1, 2, 2) != -1)) {
      throw StateError('Group recipient ABI mismatch');
    }
    return (
      elect: elect,
      change: change,
      admission: admission,
      admin: admin,
      delivery: delivery,
      identity: identity,
      recipient: recipient,
      owner: _loadOwner(library),
      mergeAccount: _loadAccountMerge(library),
      mergeDevices: _loadDeviceMerge(library),
      signed: _loadSignedAccounts(library),
      accountChange: _loadAccountChange(library),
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
  static bool get isDeputyChangeNative => _native?.change != null;
  static bool get isDeviceAdmissionNative => _native?.admission != null;
  static bool get isOwnerNative => _native?.owner != null;
  static bool get isAccountMergeNative => _native?.mergeAccount != null;
  static bool get isDeviceMergeNative => _native?.mergeDevices != null;
  static bool get isSignedNative => _native?.signed != null;
  static bool get isAccountChangeNative => _native?.accountChange != null;
  static bool get isRecipientNative => _native?.recipient != null;
  static bool get isRecipientIdentityNative => _native?.identity != null;
  static const adminProjectionDelay = Duration(hours: 24);

  /// An absent endpoint leaves other routes usable. A different endpoint
  /// cannot replace a known pin, even with unchanged envelope keys.
  static bool matchesRecipient(
    ContactRecord peer, {
    required String device,
    required String account,
    required String encryption,
    required String? signer,
    required String? endpoint,
  }) {
    final sameDevice = peer.deviceId == device;
    final sameAccount = peer.accountId == account;
    final sameEncryption = peer.publicKeyBase64 == encryption;
    final signed = signer != null && signer.isNotEmpty;
    final matchesSigner = signed && peer.signingPublicKeyBase64 == signer;
    final pinned = endpoint != null && endpoint.isNotEmpty;
    final supplied = peer.irohEndpointId?.isNotEmpty == true;
    final matchesEndpoint =
        pinned && supplied && peer.irohEndpointId == endpoint;
    final native = _native?.identity;
    if (native == null) {
      return sameDevice &&
          sameAccount &&
          sameEncryption &&
          (!signed || matchesSigner) &&
          (!pinned || !supplied || matchesEndpoint);
    }
    return native(
          (sameDevice ? 1 : 0) |
              (sameAccount ? 2 : 0) |
              (sameEncryption ? 4 : 0) |
              (signed ? 8 : 0) |
              (matchesSigner ? 16 : 0) |
              (pinned ? 32 : 0) |
              (supplied ? 64 : 0) |
              (matchesEndpoint ? 128 : 0),
        ) ==
        1;
  }

  /// Parent bits describe direct grants to the departing device. A known
  /// ancestral identity cannot be replaced by an effective sibling claim.
  static bool membershipRecipient({
    required bool current,
    required bool departed,
    required bool? pinMatches,
    required bool? liveMatches,
    required int parents,
    required int held,
    required int matching,
  }) {
    if (parents < 0 || parents > 16 || (held | matching) >> 16 != 0) {
      return false;
    }
    final native = _native?.recipient;
    if (native != null) {
      final flags =
          (current ? 1 : 0) |
          (departed ? 2 : 0) |
          (pinMatches == null
              ? 0
              : pinMatches
              ? 12
              : 4) |
          (liveMatches == null
              ? 0
              : liveMatches
              ? 48
              : 16);
      return native(flags, parents, held, matching) == 1;
    }
    if (pinMatches == false) return false;
    if (departed) {
      return liveMatches == null &&
          held != 0 &&
          held >> parents == 0 &&
          held == matching;
    }
    return current &&
        liveMatches == true &&
        parents == 0 &&
        (held | matching) == 0;
  }

  /// Verified branches arrive latest first, with ties broken by record ID.
  /// Approval and exclusion sets use device IDs, so map them separately
  /// onto each list before Rust selects the newest pin and the merged role.
  static ({GroupAccountMember entry, Set<String> eligible})? mergeAccount({
    required List<GroupAccountBranch> branches,
    required GroupAccountRole? prior,
    required bool previouslyConfirmed,
    required bool confirm,
    required bool compromised,
    required Set<String> revoked,
  }) {
    if (branches.isEmpty || branches.length > 16) return null;
    final first = branches.first;
    final approved = <String>{};
    final excluded = <String>{};
    for (final branch in branches) {
      if (branch.entry.accountId != first.entry.accountId ||
          branch.list.accountId != first.entry.accountId ||
          branch.list.version != branch.entry.listVersion ||
          branch.list.devices.length > maxAccountDevices) {
        return null;
      }
      approved.addAll(branch.entry.approvedDeviceIds);
      excluded.addAll(branch.entry.excludedDeviceIds);
    }
    final mode = !confirm
        ? 0
        : previouslyConfirmed
        ? 1
        : 2;
    final merge = _native?.mergeAccount;
    final count = 1 + branches.length * 3;
    final buffer = merge == null ? null : calloc<Int64>(count);
    try {
      final words = buffer?.asTypedList(count) ?? Int64List(count);
      words[0] =
          (prior == null ? 4 : _roleWord(prior)) |
          (mode << 3) |
          (compromised ? 32 : 0) |
          (excluded.length << 6);
      for (final (index, branch) in branches.indexed) {
        final start = 1 + 3 * index;
        final entry = branch.entry;
        words[start] =
            (entry.listVersion << 4) |
            _roleWord(entry.role) |
            (entry.accountKeyBase64 == first.entry.accountKeyBase64 ? 0 : 4) |
            (branch.admission == first.admission ? 0 : 8);
        final devices = branch.list.devices;
        words[start + 1] = (1 << devices.length) - 1;
        for (final (slot, device) in devices.indexed) {
          final id = device.deviceId;
          if (approved.contains(id)) words[start + 1] |= 1 << (16 + slot);
          if (excluded.contains(id)) words[start + 2] |= 1 << slot;
          if (revoked.contains(id)) words[start + 2] |= 1 << (16 + slot);
        }
      }
      final plan = merge == null
          ? _legacyAccountMerge(words)
          : merge(buffer!, count);
      if (plan == 0) return null;
      final index = (plan & 31) - 1;
      if (plan >> 40 != 0 ||
          plan & 128 != 0 ||
          index < 0 ||
          index >= branches.length) {
        throw StateError('Invalid account merge response');
      }
      final chosen = branches[index];
      final offset = 1 + index * 3;
      final evidence = words[offset + 1];
      final refusals = words[offset + 2];
      final approvals = (plan >> 8) & 0xffff;
      final eligible = plan >> 24;
      if (approvals & ~(evidence >> 16) != 0 ||
          (!confirm && approvals != 0) ||
          (approvals | eligible) & refusals != 0 ||
          eligible & (refusals >> 16) != 0 ||
          eligible & ~(evidence & 0xffff) != 0 ||
          (confirm && eligible & ~approvals != 0) ||
          (compromised && eligible != 0)) {
        throw StateError('Account merge expanded a grant');
      }
      List<String> ids(int mask) => [
        for (final (slot, device) in chosen.list.devices.indexed)
          if (mask & (1 << slot) != 0) device.deviceId,
      ];
      return (
        entry: chosen.entry.copyWith(
          role: GroupAccountRole.values[(plan >> 5) & 3],
          approvedDeviceIds: ids(approvals)..sort(),
          excludedDeviceIds: excluded.toList()..sort(),
        ),
        eligible: ids(eligible).toSet(),
      );
    } finally {
      if (buffer != null) calloc.free(buffer);
    }
  }

  // Compatibility with libraries predating conest_group_merge_account_v1.
  static int _legacyAccountMerge(Int64List words) {
    if (words[0] >> 6 > maxGroupAccountDeviceIds) return 0;
    final prior = words[0] & 7;
    final mode = (words[0] >> 3) & 3;
    var role = prior;
    var chosen = 1;
    for (var i = 1; i < words.length; i += 3) {
      if (words[i] & 12 != 0) return 0;
      if (role == prior) role = words[i] & 3;
      if (words[i] >> 4 > words[chosen] >> 4) chosen = i;
    }
    final list = words[chosen + 1];
    final excluded = words[chosen + 2] & 0xffff;
    final present = list & 0xffff & ~(excluded | (words[chosen + 2] >> 16));
    final approved = mode == 0 ? 0 : (list >> 16) & ~excluded;
    if (mode == 2 && approved != present) return 0;
    final eligible = words[0] & 32 != 0
        ? 0
        : mode == 0
        ? present
        : present & approved;
    return (chosen ~/ 3 + 1) | (role << 5) | (approved << 8) | (eligible << 24);
  }

  static const _unknown = -0x8000000000000000;
  static const _maxTime = 8640000000000000000;

  static bool get isDeliveryNative => _native?.delivery != null;

  // Explicit ABI values are independent of DeliveryState declaration order.
  static int deliveryBit(DeliveryState? state) => switch (state) {
    null => 0,
    DeliveryState.pending => 1,
    DeliveryState.local => 2,
    DeliveryState.relayed => 4,
    DeliveryState.delivered => 8,
    DeliveryState.read => 16,
    DeliveryState.canceled => 32,
    DeliveryState.failed => 64,
  };

  /// Distinct receipt states of one account. No device count or ordering
  /// limit applies to old conversations or projected siblings.
  static ({DeliveryState? best, int gateways}) accountDelivery(int states) {
    if (states < 0 || states > 127) throw RangeError.range(states, 0, 127);
    final native = _native?.delivery;
    final int result;
    if (native != null) {
      result = native(states);
    } else {
      // Older libraries lack the per-account delivery decision.
      final confirmed = states & (8 | 16);
      final gateways = confirmed != 0 ? confirmed : states & (1 | 2 | 4);
      var best = 0;
      for (final bit in const [16, 8, 4, 2, 1, 64, 32]) {
        if (states & bit == 0) continue;
        best = bit;
        break;
      }
      result = best | (gateways << 8);
    }
    final best = switch (result & 255) {
      0 => null,
      1 => DeliveryState.pending,
      2 => DeliveryState.local,
      4 => DeliveryState.relayed,
      8 => DeliveryState.delivered,
      16 => DeliveryState.read,
      32 => DeliveryState.canceled,
      64 => DeliveryState.failed,
      _ => throw StateError('Invalid account delivery state'),
    };
    return (best: best, gateways: result >> 8);
  }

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

  /// One command over the account's verified certificate order. A retained
  /// bit selects the old identity rather than a new key under the same ID.
  static ({int current, int retained, int pending}) deviceAdmission({
    required int listed,
    required int revoked,
    required int excluded,
    required int approved,
    required int known,
    required int matching,
    required bool confirm,
    required bool compromised,
  }) {
    if (listed & ~0xffff != 0 ||
        (revoked | excluded | approved | known) & ~listed != 0 ||
        matching & ~known != 0) {
      throw ArgumentError('Invalid group device evidence');
    }
    final admit = _native?.admission;
    if (admit == null) {
      final eligible = compromised ? 0 : listed & ~(revoked | excluded);
      return (
        current: eligible & (confirm ? approved : matching),
        retained: confirm ? 0 : eligible & known & ~matching,
        pending: confirm ? eligible & ~approved : 0,
      );
    }
    final bits = admit(
      listed,
      revoked,
      excluded,
      approved,
      known,
      matching,
      (confirm ? 1 : 0) | (compromised ? 2 : 0),
    );
    final current = bits & 0xffff;
    final retained = (bits >> 16) & 0xffff;
    final pending = (bits >> 32) & 0xffff;
    if (bits >> 48 != 0 ||
        (current | retained | pending) & (~listed | revoked | excluded) != 0 ||
        (compromised && bits != 0) ||
        current & ~(confirm ? approved : matching) != 0 ||
        retained & ~(confirm ? 0 : known & ~matching) != 0 ||
        pending & ~(confirm ? listed & ~approved : 0) != 0) {
      throw StateError('Invalid group device admission response');
    }
    return (current: current, retained: retained, pending: pending);
  }

  static _Electorate? _electorate(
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
    return (
      devices: devices,
      capable: capable,
      owner: owner,
      admins: admins,
      projected: projected,
      suspended: suspended,
      excluded: excluded,
    );
  }

  static int _elect(_Electorate e) => (_native?.elect ?? _legacy)(
    e.devices.length,
    e.capable,
    e.owner,
    e.admins,
    e.projected,
    e.suspended,
    e.excluded,
  );

  /// The history validator checks account keys, approvals, admission and
  /// unrelated entries. Only signed device ordinals cross this boundary.
  /// A deputy may remove devices but may never add a new ordinal.
  static bool permitsDeputyChange(
    GroupRecord previous,
    GroupRecord next,
    GroupAccountMember entry,
    Set<String> revoked, {
    required String actor,
    required int newestParentVersion,
    required int proposedVersion,
    required bool resolving,
  }) {
    final e = _electorate(previous, entry, revoked);
    if (e == null) return false;
    final after = next.signedView;
    int bit(String id) {
      final index = e.devices.indexOf(id);
      return index < 0 ? 0 : 1 << index;
    }

    int mask(List<String> ids) {
      var result = 0;
      for (final id in ids) {
        final device = bit(id);
        if (device == 0) return -1;
        result |= device;
      }
      return result;
    }

    final author = bit(actor);
    final owner = bit(after.ownerDeviceId);
    final active = mask(after.activeMemberDeviceIds);
    final admins = mask(after.adminDeviceIds);
    final moderators = mask(after.moderatorDeviceIds);
    final beforeModerators = mask(previous.moderatorDeviceIds);
    if (author == 0 ||
        owner == 0 ||
        active <= 0 ||
        admins < 0 ||
        moderators < 0 ||
        beforeModerators < 0) {
      return false;
    }
    final members = (1 << e.devices.length) - 1;
    final pin = proposedVersion.compareTo(newestParentVersion);
    final ownerAccount = entry.role == GroupAccountRole.owner;
    final change = _native?.change;
    if (change == null) {
      // The election is still available in earlier native libraries.
      final grant = _elect(e);
      if (grant <= 0 || grant & 0xffff != author) return false;
      final handoff = grant >> 32 == 1;
      final removed = (grant >> 16) & 0xffff;
      return (handoff ? ownerAccount && pin >= 0 : !resolving && pin > 0) &&
          owner == (handoff ? author : e.owner) &&
          active == members & ~removed &&
          admins == e.admins & ~owner & active &&
          moderators == beforeModerators & active;
    }
    return switch (change(
      members | (e.capable << 16),
      e.owner | (e.admins << 16) | (beforeModerators << 32),
      e.projected | (e.suspended << 16) | (e.excluded << 32),
      active | (author << 16),
      owner | (admins << 16) | (moderators << 32),
      pin,
      (ownerAccount ? 1 : 0) | (resolving ? 2 : 0),
    )) {
      0 => false,
      1 => true,
      _ => throw StateError('Invalid group deputy transition response'),
    };
  }

  static GroupDeputy? deputy(
    GroupRecord group,
    GroupAccountMember entry,
    Set<String> revoked,
  ) {
    final e = _electorate(group, entry, revoked);
    if (e == null) return null;
    final devices = e.devices;
    final n = devices.length;
    final result = _elect(e);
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

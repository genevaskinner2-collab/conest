import 'dart:io';
import 'dart:math';

import 'package:conest/src/account/account_model.dart';
import 'package:conest/src/group_account_member.dart';
import 'package:conest/src/group_authority_core.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime.utc(2026, 12, 27);

// These fixtures enter at the same boundary as a verified pinned list.
// Cryptographic import and older-validator replay have separate tests.
SignedAccountEvidence _account({
  String account = 'a',
  GroupAccountRole role = GroupAccountRole.member,
  List<String> listed = const ['a0', 'a1'],
  List<String> projected = const ['a0'],
  List<String> approved = const ['a0'],
  List<String> excluded = const [],
  Set<String> revoked = const {},
  bool compromised = false,
  bool limited = false,
  List<String> oldApproved = const [],
  List<String> oldExcluded = const [],
  String? replacement,
}) {
  final entry = GroupAccountMember(
    accountId: account,
    accountKeyBase64: 'account',
    role: role,
    listVersion: 2,
    listDigest: 'digest',
    approvedDeviceIds: approved,
    excludedDeviceIds: excluded,
  );
  return (
    entry: entry,
    limitedBy: !limited
        ? null
        : entry.copyWith(
            listVersion: 1,
            approvedDeviceIds: oldApproved,
            excludedDeviceIds: oldExcluded,
          ),
    list: AccountDeviceList(
      accountId: account,
      version: 2,
      devices: [
        for (final id in listed)
          DeviceCert(
            accountId: account,
            deviceId: id,
            signingKeyBase64: id,
            encryptionKeyBase64: id,
            linkedAt: _now,
            name: id,
            signatureBase64: 'signed',
            proofSignatureBase64: 'proof',
          ),
      ],
      revoked: const {},
      issuedAt: _now,
      signatureBase64: 'list',
    ),
    revoked: revoked,
    compromised: compromised,
    projected: [
      for (final id in projected)
        GroupMemberProfile(
          accountId: account,
          deviceId: id,
          displayName: id,
          bio: '',
          relayCapable: false,
          publicKeyBase64: id == replacement ? 'different' : id,
          routeHints: const [],
        ),
    ],
  );
}

bool _accepts(
  List<SignedAccountEvidence> rows, {
  String owner = 'owner',
  List<String> admins = const [],
  List<String> moderators = const [],
  bool confirmed = true,
  bool before = true,
  Set<String> deviceOnly = const {},
}) {
  final group = GroupRecord(
    groupId: 'group',
    title: 'Signed',
    ownerDeviceId: owner,
    memberAccounts: [for (final row in rows) row.entry],
    confirmNewDevices: confirmed,
    adminDeviceIds: admins,
    moderatorDeviceIds: moderators,
    memberDeviceIds: [
      ...deviceOnly,
      for (final row in rows)
        for (final profile in row.projected) profile.deviceId,
    ],
    removedDeviceIds: const [],
    membershipVersion: 2,
    createdAt: _now,
    updatedAt: _now,
  );
  try {
    validateSignedGroupAccounts(
      group: group,
      accounts: rows,
      deviceOnly: deviceOnly,
      previouslyConfirmed: before,
      sameIdentity: (cert, profile) =>
          cert.encryptionKeyBase64 == profile.publicKeyBase64,
    );
    return true;
  } on FormatException {
    return false;
  }
}

void main() {
  test('M29 changes require the admission held by every signed parent', () {
    final mode = Platform.environment['CONEST_GROUP_ACCOUNT_CHANGE_NATIVE'];
    if (mode != null) {
      expect(GroupAuthorityCore.isAccountChangeNative, mode == '1');
    }
    final prior = _account().entry;
    final retained = prior.copyWith(admission: 'grant');
    ({bool verifyFold, GroupAccountMember? limitedBy}) change(
      GroupAccountMember entry, {
      int holders = 16,
      int? keys,
      int? grants,
      int folded = 0,
      bool banned = false,
    }) => classifySignedAccountChange(
      entry: entry,
      authority: prior,
      parents: 16,
      holders: holders,
      matchingKeys: keys ?? holders,
      matchingGrants: grants ?? (entry.admission == null ? 0 : holders),
      folded: folded,
      limited: true,
      banned: banned,
    );
    expect(change(retained).limitedBy, same(prior));
    expect(() => change(retained, keys: 15), throwsFormatException);
    expect(() => change(retained, grants: 15), throwsFormatException);
    expect(() => change(retained, holders: 15), throwsFormatException);
    expect(change(prior, holders: 15).limitedBy, same(prior));
    expect(
      () => change(retained.copyWith(listDigest: 'other')),
      throwsFormatException,
    );
    expect(
      () => change(retained.copyWith(role: GroupAccountRole.admin)),
      throwsFormatException,
    );
    final fold = retained.copyWith(upgrade: const {'proof': 'unchecked'});
    expect(change(fold, holders: 0, folded: 1).verifyFold, isTrue);
    expect(() => change(fold), throwsFormatException);
    expect(() => change(fold, holders: 0, folded: 2), throwsFormatException);
    expect(
      () => change(fold, holders: 0, folded: 1, banned: true),
      throwsFormatException,
    );
  });

  test('M29 signed account validator uses the selected library generation', () {
    final mode = Platform.environment['CONEST_SIGNED_ACCOUNTS_NATIVE'];
    if (mode != null) expect(GroupAuthorityCore.isSignedNative, mode == '1');
    expect(_accepts([_account()]), isTrue);
    expect(_accepts([_account()], before: false), isFalse);
    expect(
      _accepts([
        _account(excluded: ['a1']),
      ], before: false),
      isTrue,
    );
    expect(_accepts([_account()], confirmed: false), isFalse);
    expect(_accepts([_account(approved: [])], confirmed: false), isTrue);
    expect(_accepts([_account(replacement: 'a0')]), isFalse);
    expect(_accepts([_account()], deviceOnly: {'a1'}), isFalse);
    expect(
      _accepts([
        _account(approved: ['a0', 'absent']),
      ]),
      isFalse,
    );
    expect(
      _accepts([
        _account(projected: ['absent']),
      ]),
      isFalse,
    );
  });

  test('M29 a full signed record retains all exclusion slots', () {
    final rows = <SignedAccountEvidence>[];
    for (var i = 0; i < 16; i++) {
      final ids = [for (var j = 0; j < 16; j++) 'a$i-$j'];
      final old = [for (var j = 0; j < 16; j++) 'old$i-$j'];
      rows.add(
        _account(
          account: 'a$i',
          role: i == 0 ? GroupAccountRole.owner : GroupAccountRole.member,
          listed: ids,
          projected: [ids.last],
          approved: [ids.last],
          excluded: ids.take(15).toList(),
          limited: true,
          oldApproved: ids,
          oldExcluded: old,
          revoked: old.toSet(),
        ),
      );
    }
    expect(_accepts(rows, owner: 'a0-15', before: false), isTrue);
    rows.last.revoked.remove('old15-15');
    expect(_accepts(rows, owner: 'a0-15', before: false), isFalse);
    rows.last.revoked.add('old15-15');
    expect(_accepts(rows, owner: 'a0-15', admins: ['a15-15']), isFalse);
    expect(_accepts([...rows, rows.last], owner: 'a0-15'), isFalse);
  });

  test('M29 signed sibling roles match their account owner and moderators', () {
    final owner = _account(
      role: GroupAccountRole.owner,
      projected: ['a0', 'a1'],
      approved: ['a0', 'a1'],
    );
    final moderator = _account(
      account: 'm',
      role: GroupAccountRole.moderator,
      listed: ['m0'],
      projected: ['m0'],
      approved: ['m0'],
    );
    final rows = [owner, moderator];
    expect(
      _accepts(rows, owner: 'a0', admins: ['a1'], moderators: ['m0']),
      isTrue,
    );
    expect(_accepts(rows, owner: 'a0', moderators: ['m0']), isFalse);
    expect(_accepts(rows, owner: 'a0', admins: ['a1', 'm0']), isFalse);
    expect(_accepts(rows, owner: 'm0', admins: ['a0', 'a1']), isFalse);
  });

  test('M29 signed snapshots match the list-based validator', () {
    final random = Random(290033);
    var accepted = 0;
    for (var sample = 0; sample < 1500; sample++) {
      final count = 1 + random.nextInt(16);
      final listed = [for (var i = 0; i < count; i++) 'd$i']..shuffle(random);
      List<String> pick(Iterable<String> values) =>
          values.where((_) => random.nextBool()).toList();
      final approved = pick(listed);
      final excluded = pick(listed);
      final revoked = pick(listed).toSet();
      final limited = random.nextBool();
      final confirm = random.nextBool();
      final before = random.nextBool();
      final compromised = random.nextBool();
      final oldApproved = pick(listed);
      final oldExcluded = pick([...listed, if (listed.length < 16) 'departed']);
      final projected = pick(listed);
      final changed = random.nextBool() ? listed.first : null;
      final active = listed
          .toSet()
          .difference(revoked)
          .difference(excluded.toSet());
      if (!confirm && random.nextBool()) approved.clear();
      final expected =
          (confirm || approved.isEmpty) &&
          (!confirm ||
              before ||
              (approved.length == active.length &&
                  approved.every(active.contains))) &&
          (!limited ||
              (oldApproved.where(active.contains).every(approved.contains) &&
                  oldExcluded
                      .where((id) => !revoked.contains(id))
                      .every(excluded.contains))) &&
          projected.every(
            (id) =>
                !compromised &&
                id != changed &&
                active.contains(id) &&
                (!confirm || approved.contains(id)),
          );
      final actual = _accepts(
        [
          _account(
            listed: listed,
            projected: projected,
            approved: approved,
            revoked: revoked,
            excluded: excluded,
            oldApproved: oldApproved,
            oldExcluded: oldExcluded,
            limited: limited,
            compromised: compromised,
            replacement: changed,
          ),
        ],
        confirmed: confirm,
        before: before,
      );
      expect(actual, expected, reason: 'signed sample $sample');
      if (actual) accepted++;
    }
    expect(accepted, greaterThan(0));
    expect(accepted, lessThan(1500));
  });
}

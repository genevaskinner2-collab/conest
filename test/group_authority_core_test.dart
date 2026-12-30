import 'dart:io';

import 'package:conest/src/group_account_member.dart';
import 'package:conest/src/group_accounts.dart';
import 'package:conest/src/group_authority_core.dart';
import 'package:conest/src/group_membership_history.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/group_accounts_fixture.dart';

void main() {
  test(
    'M29 omission suspends projected readers until a fresh valid list',
    () async {
      final fx = GroupFixture();
      final account = await TestAccount.create('member');
      final owner = await TestDevice.create('owner', 'owner-account');
      final desk = await TestDevice.create('desk', account.id);
      final phone = await TestDevice.create('phone', account.id);
      final root = await fx.record(owner: owner, author: owner);
      final initial = await account.list(1, [desk, phone]);
      final admitted = await fx.record(
        owner: owner,
        author: owner,
        parents: [root],
        accounts: [
          AccountSpec(account, initial, [desk, phone]),
        ],
      );
      final view = DeviceListView(groupId: fx.groupId);
      final key = account.keys.publicKeyBase64;
      final history = fx.history(owner: owner, view: view);
      await history.import(root);
      await history.import(admitted);
      final event = await fx.message(admitted, owner);
      Future<void> check(
        int version,
        bool present, {
        bool revoked = false,
      }) async {
        final list = await account.list(
          version,
          [desk, if (present) phone],
          revoked: [if (revoked) phone.id],
        );
        expect(await list.verify(key), isTrue);
        view.offerVerified(list, accountKey: key);
        final group = resolveGroup(
          admitted.group,
          view,
          pinnedLists: fx.lists,
        ).group;
        expect(group.hasActiveMember(phone.id), present);
        expect(history.isActiveOrSibling(phone.id), present);
        expect(
          await history.canReceive(event, recipientDeviceId: phone.id),
          present,
        );
        expect(
          await history.canForward(
            event,
            carrierDeviceId: phone.id,
            recipientDeviceId: desk.id,
          ),
          present,
        );
        expect(
          await history.canReceive(event, recipientDeviceId: desk.id),
          isTrue,
        );
      }

      await check(1, true);
      await check(2, false);
      await check(3, true);
      await check(4, false, revoked: true);
      view.offerVerified(initial, accountKey: key);
      expect(history.isActiveOrSibling(phone.id), isFalse);
    },
  );

  test(
    'M29 revoked and substituted signers cannot vouch for a cutoff',
    () async {
      final fx = GroupFixture();
      final account = await TestAccount.create('member');
      final desk = await TestDevice.create('desk', account.id);
      final spare = await TestDevice.create('spare', account.id);
      final replacement = await TestDevice.create(spare.id, account.id);
      final view = DeviceListView(groupId: fx.groupId);
      final key = account.keys.publicKeyBase64;
      Future<void> apply(
        int version,
        List<TestDevice> live, {
        bool revoke = false,
      }) async {
        final list = await account.list(
          version,
          live,
          revoked: ['phone', if (revoke) spare.id],
        );
        expect(await list.verify(key), isTrue);
        expect(view.offerVerified(list, accountKey: key), isTrue);
      }

      Future<AccountCutoff> cutoff(TestDevice signer, int n) =>
          AccountCutoff.sign(
            groupId: fx.groupId,
            accountId: account.id,
            deviceId: 'phone',
            sequence: n,
            eventId: 'a' * 64,
            signerDeviceId: signer.id,
            signerPublicKeyBase64: signer.signingPublicKey,
            signerPrivateKeyBase64: signer.signingPrivateKey,
          );

      await apply(1, [desk, spare]);
      expect(await view.offerCutoff(await cutoff(spare, 2)), isTrue);
      await apply(2, [desk, replacement]);
      expect(await view.offerCutoff(await cutoff(replacement, 1)), isFalse);
      await apply(3, [desk], revoke: true);
      expect(view.cutoffFor(account.id, 'phone'), isNull);
      expect(view.allCutoffs, isEmpty);
      expect(await view.offerCutoff(await cutoff(desk, 4)), isTrue);
      expect(view.cutoffFor(account.id, 'phone')?.sequence, 4);
    },
  );

  test('M29 ordinary admin updates preserve all retained privileges', () {
    final before = GroupRecord(
      groupId: 'group',
      title: 'Title',
      ownerDeviceId: 'owner',
      adminDeviceIds: ['admin', 'other-admin'],
      moderatorDeviceIds: ['moderator'],
      memberDeviceIds: ['owner', 'admin', 'other-admin', 'moderator', 'member'],
      removedDeviceIds: [],
      membershipVersion: 1,
      createdAt: fixtureEpoch,
      updatedAt: fixtureEpoch,
    );
    bool permits(
      GroupRecord change, {
      String actor = 'admin',
      bool visibility = false,
    }) => GroupAuthorityCore.permitsAdminUpdate(
      before,
      change,
      actor: actor,
      visibilityChanged: visibility,
    );
    final valid = before.copyWith(
      memberDeviceIds: ['member', 'other-admin', 'admin', 'owner', 'new'],
      membershipVersion: 2,
    );
    expect(permits(valid), isTrue);
    expect(permits(valid, actor: 'member'), isFalse);
    expect(permits(valid, actor: 'moderator'), isFalse);
    expect(permits(valid, actor: 'new'), isFalse);
    expect(permits(valid, visibility: true), isFalse);
    expect(permits(valid.copyWith(title: 'Changed')), isFalse);
    expect(permits(valid.copyWith(ownerDeviceId: 'admin')), isFalse);
    expect(permits(valid.copyWith(removedDeviceIds: ['other-admin'])), isFalse);
    expect(permits(valid.copyWith(moderatorDeviceIds: ['new'])), isFalse);
    expect(permits(before.copyWith(moderatorDeviceIds: [])), isFalse);
    expect(permits(before.copyWith(adminDeviceIds: ['admin'])), isFalse);
    expect(permits(before.copyWith(dissolvedAt: fixtureEpoch)), isFalse);
  });

  test('M29 admin decision timing on two full signed projections', () {
    final before = GroupRecord(
      groupId: 'group',
      title: 'Title',
      ownerDeviceId: 'owner',
      adminDeviceIds: ['admin'],
      moderatorDeviceIds: ['old-5'],
      memberDeviceIds: [
        'owner',
        'admin',
        for (var i = 0; i < 14; i++) 'old-$i',
      ],
      removedDeviceIds: [],
      membershipVersion: 1,
      createdAt: fixtureEpoch,
      updatedAt: fixtureEpoch,
    );
    final next = before.copyWith(
      memberDeviceIds: [
        'owner',
        'admin',
        for (var i = 0; i < 14; i++) 'new-$i',
      ],
      membershipVersion: 2,
    );
    final denied = next.copyWith(moderatorDeviceIds: ['new-13']);
    int decide(int count) {
      var accepted = 0;
      for (var i = 0; i < count; i++) {
        if (GroupAuthorityCore.permitsAdminUpdate(
          before,
          i.isOdd ? next : denied,
          actor: 'admin',
          visibilityChanged: false,
        )) {
          accepted++;
        }
      }
      return accepted;
    }

    expect(decide(1000), 500);
    const samples = 10000;
    final watch = Stopwatch()..start();
    final actual = decide(samples);
    watch.stop();
    expect(actual, samples ~/ 2);
    // ignore: avoid_print
    print(
      'M29_ADMIN native=${GroupAuthorityCore.isNative} records=$samples us=${watch.elapsedMicroseconds}',
    );
  });

  test('M29 loads the requested authority backend', () {
    final devices = Platform.environment['CONEST_GROUP_MERGE_DEVICES_NATIVE'];
    if (devices != null) {
      expect(GroupAuthorityCore.isDeviceMergeNative, devices == '1');
    }
    final merge = Platform.environment['CONEST_GROUP_MERGE_ACCOUNT_NATIVE'];
    if (merge != null) {
      expect(GroupAuthorityCore.isAccountMergeNative, merge == '1');
    }
    final delivery = Platform.environment['CONEST_GROUP_DELIVERY_NATIVE'];
    if (delivery != null) {
      expect(GroupAuthorityCore.isDeliveryNative, delivery == '1');
    }
    final live = Platform.environment['CONEST_DEVICE_ADMISSION_NATIVE'];
    if (live != null) {
      expect(GroupAuthorityCore.isDeviceAdmissionNative, live == '1');
    }
    final transition = Platform.environment['CONEST_DEPUTY_CHANGE_NATIVE'];
    if (transition != null) {
      expect(GroupAuthorityCore.isDeputyChangeNative, transition == '1');
    }
    final expected = Platform.environment['CONEST_AUTHORITY_NATIVE'];
    if (expected != null) {
      expect(GroupAuthorityCore.isNative, expected == '1');
    }
  });

  test(
    'M29 competing signed merges have no unique resolution authority',
    () async {
      final graph = GroupFixture();
      final owner = await TestDevice.create('owner', 'owner-account');
      Future<GroupMembershipRecord> make(
        String title,
        List<GroupMembershipRecord> parents,
      ) => graph.record(
        owner: owner,
        author: owner,
        parents: parents,
        title: title,
      );
      final root = await make('Root', []);
      final left = await make('Left', [root]);
      final right = await make('Right', [root]);
      final first = await make('First', [left, right]);
      final second = await make('Second', [left, right]);
      final disputed = await make('Disputed', [first, second]);
      for (final order in [
        [root, left, right, first, second],
        [root, right, left, second, first],
      ]) {
        final history = graph.history(owner: owner);
        for (final record in order) {
          expect(await history.import(record), GroupMembershipImport.accepted);
        }
        expect(history.hasConflict, isTrue);
        expect(history.mergedHeads(), isNull);
        expect(history.deputyForkAuthority(), isNull);
        await expectLater(history.import(disputed), throwsFormatException);
        expect(history.hasConflict, isTrue);
      }
    },
  );

  test('M29 effective identities, retained pins and pending approvals', () {
    for (final bit in [1, 8, 32768]) {
      for (var flags = 0; flags < 128; flags++) {
        final revoked = flags & 1 != 0;
        final excluded = flags & 2 != 0;
        final approved = flags & 4 != 0;
        final known = flags & 8 != 0;
        final matches = known && flags & 16 != 0;
        final confirm = flags & 32 != 0;
        final compromised = flags & 64 != 0;
        final eligible = !revoked && !excluded && !compromised;
        final result = GroupAuthorityCore.deviceAdmission(
          listed: bit,
          revoked: revoked ? bit : 0,
          excluded: excluded ? bit : 0,
          approved: approved ? bit : 0,
          known: known ? bit : 0,
          matching: matches ? bit : 0,
          confirm: confirm,
          compromised: compromised,
        );
        expect(
          result.current,
          eligible && (confirm ? approved : matches) ? bit : 0,
        );
        expect(
          result.retained,
          eligible && !confirm && known && !matches ? bit : 0,
        );
        expect(result.pending, eligible && confirm && !approved ? bit : 0);
      }
    }
  });

  test('M29 a revoked owner hands off only its own account devices', () async {
    final fx = GroupFixture();
    final account = await TestAccount.create('owner');
    final owner = await TestDevice.create('owner', account.id);
    final first = await TestDevice.create('alpha', account.id);
    final other = await TestDevice.create('zeta', account.id);
    final guest = await TestDevice.create('guest', 'guest-account');
    final root = await fx.record(
      owner: owner,
      author: owner,
      deviceOnly: [guest],
    );
    final before = await account.list(1, [owner, other, first]);
    final admitted = await fx.record(
      owner: owner,
      author: owner,
      parents: [root],
      deviceOnly: [guest],
      accounts: [
        AccountSpec(
          account,
          before,
          [owner, other, first],
          role: GroupAccountRole.owner,
          admission: root.id,
          upgrade: await account.upgrade(owner),
        ),
      ],
    );
    final history = fx.history(owner: owner);
    await history.import(root);
    await history.import(admitted);
    // The guest happens to have the ID of an old device of this account.
    final after = await account.list(
      2,
      [other, first],
      revoked: [owner.id, guest.id],
    );
    final signed = admitted.group;
    final entry = signed.memberAccounts.single;
    final revoked = after.revoked.keys.toSet();
    final election = GroupAuthorityCore.deputy(signed, entry, revoked)!;
    expect(election.handoff, isTrue);
    expect(election.signer, first.id);
    expect(election.removed, {owner.id});
    final mixed = signed.copyWith(
      memberProfiles: [
        for (final profile in signed.memberProfiles)
          if (profile.deviceId == guest.id)
            guest.profile(capable: false)
          else
            profile,
      ],
    );
    expect(GroupAuthorityCore.deputy(mixed, entry, revoked), isNull);
    Future<GroupMembershipRecord> handoff(TestDevice actor, bool keepGuest) =>
        fx.record(
          owner: actor,
          author: actor,
          parents: [admitted],
          deviceOnly: [if (keepGuest) guest],
          accounts: [
            AccountSpec(account, after, [
              other,
              first,
            ], role: GroupAccountRole.owner),
          ],
        );
    await expectLater(
      history.import(await handoff(other, true)),
      throwsFormatException,
    );
    await expectLater(
      history.import(await handoff(first, false)),
      throwsFormatException,
    );
    expect(history.current?.id, admitted.id);
    final next = await handoff(first, true);
    bool permits(
      GroupRecord proposed, {
      GroupRecord? base,
      String? actor,
      int newest = 2,
    }) => GroupAuthorityCore.permitsDeputyChange(
      base ?? signed,
      proposed,
      entry,
      revoked,
      actor: actor ?? first.id,
      newestParentVersion: newest,
      proposedVersion: 2,
      resolving: true,
    );
    expect(permits(next.group), isTrue);
    expect(permits(next.group, base: mixed), isFalse);
    expect(permits(next.group, newest: 3), isFalse);
    expect(permits(next.group, actor: other.id), isFalse);
    expect(permits(next.group.copyWith(adminDeviceIds: [])), isFalse);
    expect(
      permits(next.group.copyWith(moderatorDeviceIds: [guest.id])),
      isFalse,
    );
    expect(
      permits(
        next.group.copyWith(
          memberDeviceIds: [...next.group.memberDeviceIds, 'new'],
        ),
      ),
      isFalse,
    );
    expect(await history.import(next), GroupMembershipImport.accepted);
    expect(history.current!.group.hasActiveMember(guest.id), isTrue);
    expect(history.current!.group.hasActiveMember(owner.id), isFalse);
    expect(history.current!.group.ownerDeviceId, first.id);
  });

  test(
    'M29 a sibling pin uses signed projections and survives offline replay',
    () async {
      final fx = GroupFixture();
      final account = await TestAccount.create('member');
      final owner = await TestDevice.create('owner', 'owner-account');
      final first = await TestDevice.create('alpha', account.id);
      final other = await TestDevice.create('zeta', account.id);
      final gone = await TestDevice.create('gone', account.id);
      final root = await fx.record(owner: owner, author: owner);
      final before = await account.list(1, [other, gone, first]);
      final admitted = await fx.record(
        owner: owner,
        author: owner,
        parents: [root],
        accounts: [
          AccountSpec(account, before, [other, gone, first]),
        ],
      );
      final after = await account.list(2, [other, first], revoked: [gone.id]);
      final history = fx.history(owner: owner);
      await history.import(root);
      await history.import(admitted);
      Future<GroupMembershipRecord> pin(TestDevice actor) => fx.record(
        owner: owner,
        author: actor,
        parents: [admitted],
        accounts: [
          AccountSpec(account, after, [other, first]),
        ],
      );
      await expectLater(
        history.import(await pin(other)),
        throwsFormatException,
      );
      final accepted = await pin(first);
      bool permits(
        GroupRecord change, {
        int newest = 1,
        bool conflict = false,
      }) => GroupAuthorityCore.permitsDeputyChange(
        admitted.group.copyWith(suppressedDeviceIds: [gone.id]),
        change,
        admitted.group.memberAccounts.single,
        after.revoked.keys.toSet(),
        actor: first.id,
        newestParentVersion: newest,
        proposedVersion: 2,
        resolving: conflict,
      );
      expect(permits(accepted.group), isTrue);
      expect(permits(accepted.group, newest: 2), isFalse);
      expect(permits(accepted.group, conflict: true), isFalse);
      expect(permits(admitted.group), isFalse);
      expect(
        permits(accepted.group.copyWith(adminDeviceIds: [first.id])),
        isFalse,
      );
      expect(await history.import(accepted), GroupMembershipImport.accepted);
      final late = fx.history(owner: owner, store: PinnedListStore());
      await late.import(root);
      expect(await late.import(accepted), GroupMembershipImport.missingParents);
      late.lists.put(before);
      await late.import(admitted);
      expect(
        await late.import(accepted),
        GroupMembershipImport.missingDeviceLists,
      );
      late.lists.put(after);
      expect(await late.import(accepted), GroupMembershipImport.accepted);
      expect(late.current?.id, history.current?.id);
      final message = await fx.message(accepted, owner);
      expect(
        await late.canReceive(message, recipientDeviceId: gone.id),
        isFalse,
      );
      expect(
        await late.canReceive(message, recipientDeviceId: first.id),
        isTrue,
      );
      expect(
        await late.canForward(
          message,
          carrierDeviceId: gone.id,
          recipientDeviceId: first.id,
        ),
        isFalse,
      );
    },
  );

  test(
    'M29 a new list cannot substitute an automatically admitted sibling key',
    () async {
      final fx = GroupFixture();
      final owner = await TestDevice.create('owner', 'owner-account');
      final account = await TestAccount.create('member');
      final desk = await TestDevice.create('desk', account.id);
      final phone = await TestDevice.create('phone', account.id);
      final replacement = await TestDevice.create(phone.id, account.id);
      final root = await fx.record(owner: owner, author: owner);
      final initial = await account.list(1, [desk]);
      final admitted = await fx.record(
        owner: owner,
        author: owner,
        parents: [root],
        accounts: [
          AccountSpec(account, initial, [desk]),
        ],
      );
      final original = await account.list(2, [desk, phone]);
      final changed = await account.list(3, [desk, replacement]);
      final dropped = await account.list(4, [desk], revoked: [phone.id]);
      final view = DeviceListView(groupId: fx.groupId);
      final key = account.keys.publicKeyBase64;
      final history = fx.history(owner: owner, view: view);
      await history.import(root);
      await history.import(admitted);
      final entry = admitted.group.memberAccounts.single;
      for (final list in [initial, original, changed]) {
        expect(await list.verify(key), isTrue);
        view.offerVerified(list, accountKey: key);
      }
      expect(view.canPinCurrent(entry, fx.lists), isFalse);
      final group = resolveGroup(
        admitted.group,
        view,
        pinnedLists: fx.lists,
      ).group;
      final actual = group.memberProfileFor(phone.id)!;
      expect(actual.signingPublicKeyBase64, phone.signingPublicKey);
      expect(actual.publicKeyBase64, phone.encryptionPublicKey);
      expect(actual.irohEndpointId, phone.iroh);
      final honest = await fx.message(admitted, phone);
      final replaced = await fx.message(admitted, replacement);
      expect(
        await history.canReceive(honest, recipientDeviceId: owner.id),
        isTrue,
      );
      expect(
        await history.canReceive(replaced, recipientDeviceId: owner.id),
        isFalse,
      );
      expect(await dropped.verify(key), isTrue);
      view.offerVerified(dropped, accountKey: key);
      expect(view.canPinCurrent(entry, fx.lists), isTrue);
      expect(
        await history.canReceive(honest, recipientDeviceId: owner.id),
        isFalse,
      );
      expect(
        resolveGroup(
          admitted.group,
          view,
          pinnedLists: fx.lists,
        ).group.hasActiveMember(phone.id),
        isFalse,
      );
    },
  );
}

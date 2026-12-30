import 'package:conest/src/group_history_event.dart';
import 'package:conest/src/group_membership_history.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/group_accounts_fixture.dart';

void main() {
  late GroupFixture fixture;
  late TestDevice owner, member;
  late GroupMembershipRecord root;

  setUp(() async {
    fixture = GroupFixture();
    owner = await TestDevice.create('owner', 'owner-account');
    member = await TestDevice.create('member', 'member-account');
    root = await fixture.record(
      owner: owner,
      author: owner,
      deviceOnly: [member],
    );
  });

  Future<GroupMembershipRecord> branch({
    GroupMembershipRecord? parent,
    List<TestDevice>? devices,
    List<String> admins = const [],
    List<String> moderators = const [],
    List<String> removed = const [],
    List<AccountSpec> accounts = const [],
    Map<String, GroupMemberProfile> profiles = const {},
    String title = 'Group',
  }) => fixture.record(
    owner: owner,
    author: owner,
    parents: [parent ?? root],
    deviceOnly: devices ?? [member],
    admins: admins,
    moderators: moderators,
    removed: removed,
    accounts: accounts,
    profileOverrides: profiles,
    title: title,
  );

  Future<GroupMembershipHistory> read(
    List<GroupMembershipRecord> records,
  ) async {
    final history = fixture.history(owner: owner);
    for (final record in [root, ...records]) {
      expect(await history.import(record), GroupMembershipImport.accepted);
    }
    expect(history.hasConflict, isTrue);
    return history;
  }

  test('M29 a dissolved branch cannot authorize a new signed roster', () async {
    final dissolved = GroupMembershipRecord.fromEvent(
      await fixture.sign(
        author: owner,
        membershipId: root.id,
        kind: GroupEventKind.membership,
        payload: GroupMembershipRecord.payload(
          group: root.group.copyWith(
            membershipVersion: 2,
            dissolvedAt: fixtureEpoch,
          ),
          parents: [root.id],
          historyVisibility: root.historyVisibility,
          admissions: {},
        ),
      ),
    );
    final renamed = await branch(title: 'New name');
    final history = await read([dissolved, renamed]);
    expect(history.mergedHeads(), isNull);
  });

  test(
    'M29 competing device keys cannot win by arrival order or clock',
    () async {
      final a = await TestDevice.create('new', 'shared');
      final b = await TestDevice.create('new', 'shared');
      final left = await branch(devices: [member, a]);
      final right = await branch(devices: [member, b], admins: [b.id]);
      for (final order in [
        [left, right],
        [right, left],
      ]) {
        final history = await read(order);
        expect(history.mergedHeads(), isNull);
      }
    },
  );

  test(
    'M29 unprojected certificates still pin their device identity',
    () async {
      Future<GroupMembershipRecord> admit(String accountId) async {
        final account = await TestAccount.create(accountId);
        final device = await TestDevice.create('offline-device', accountId);
        final list = await account.list(1, [device]);
        return branch(accounts: [AccountSpec(account, list, [])]);
      }

      final left = await admit('first-account');
      final right = await admit('second-account');
      final history = await read([left, right]);
      expect(history.mergedHeads(), isNull);
    },
  );

  test('M29 agreeing parallel additions keep a single device', () async {
    final added = await TestDevice.create('new', 'shared');
    final left = await branch(devices: [member, added]);
    final right = await branch(devices: [member, added], title: 'New');
    final history = await read([left, right]);
    expect(history.nextAdmission(added.id), isNull);
    final merged = history.mergedHeads()!;
    expect(merged.activeMemberDeviceIds, [owner.id, member.id, added.id]);
    expect(merged.roleFor(added.id), GroupMemberRole.member);
  });

  test('M29 a role edit cannot cross a separate device readmission', () async {
    final removed = await branch(devices: [], removed: [member.id]);
    final returned = await branch(parent: removed);
    final oldGrant = await branch(admins: [member.id]);
    final history = await read([removed, returned, oldGrant]);
    expect(
      returned.admissions[member.id],
      isNot(oldGrant.admissions[member.id]),
    );
    expect(history.mergedHeads(), isNull);
  });

  test('M29 an account and an incompatible promotion cannot merge', () async {
    final account = await TestAccount.create('other');
    final device = await TestDevice.create('other', account.id);
    final list = await account.list(1, [device]);
    final admission = await branch(
      accounts: [
        AccountSpec(account, list, [device]),
      ],
    );
    final promotion = await branch(
      admins: [member.id],
      profiles: {member.id: member.profile(capable: false)},
    );
    final history = await read([admission, promotion]);
    expect(history.mergedHeads(), isNull);
  });

  test(
    'M29 an ordinary profile refresh preserves the separately edited role',
    () async {
      final changed = await branch(moderators: [member.id]);
      final refreshed = await branch(
        title: 'Renamed',
        profiles: {
          member.id: member.profile().copyWith(displayName: 'New name'),
        },
      );
      for (final order in [
        [changed, refreshed],
        [refreshed, changed],
      ]) {
        final history = await read(order);
        final merged = history.mergedHeads()!;
        expect(merged.activeMemberDeviceIds, [owner.id, member.id]);
        expect(merged.memberProfileFor(member.id)?.displayName, 'New name');
        expect(merged.roleFor(member.id), GroupMemberRole.moderator);
        expect(merged.title, 'Renamed');
        final parents = history.heads;
        final signed = GroupMembershipRecord.fromEvent(
          await fixture.sign(
            author: owner,
            membershipId: parents.first,
            kind: GroupEventKind.membership,
            payload: GroupMembershipRecord.payload(
              group: merged,
              parents: parents,
              historyVisibility: history.mergedVisibility,
              admissions: {
                for (final id in merged.activeMemberDeviceIds)
                  id: history.nextAdmission(id),
              },
            ),
          ),
        );
        expect(await history.import(signed), GroupMembershipImport.accepted);
        expect(history.hasConflict, isFalse);
      }
    },
  );
}

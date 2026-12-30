import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/group_account_member.dart';
import 'package:conest/src/group_accounts.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/ui/group_accounts_summary.dart';
import 'package:conest/src/ui/seal_avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('conflicts stay visible without attributing a contact name', (
    tester,
  ) async {
    GroupMemberProfile profile(String id, String account) => GroupMemberProfile(
      accountId: account,
      deviceId: id,
      displayName: 'Same name',
      bio: '',
      relayCapable: false,
      publicKeyBase64: 'opaque',
      routeHints: [],
    );
    final group = GroupRecord(
      groupId: 'group',
      title: 'Mixed',
      ownerDeviceId: 'legacy',
      adminDeviceIds: [],
      memberDeviceIds: ['legacy', 'one', 'two', 'three', 'four'],
      removedDeviceIds: [],
      suppressedDeviceIds: ['four'],
      memberProfiles: [
        for (final id in ['legacy', 'one', 'two', 'three', 'four'])
          profile(id, id),
      ],
      memberAccounts: [
        for (final id in ['one', 'two', 'three', 'four'])
          GroupAccountMember(
            accountId: id,
            accountKeyBase64: 'secret-key',
            role: GroupAccountRole.member,
            listVersion: 1,
            listDigest: 'secret-digest',
          ),
      ],
      membershipVersion: 1,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    final status = GroupResolution(
      group: group,
      unverifiedAccountIds: ['three'],
      compromisedAccountIds: ['four'],
      unverifiedDeviceIds: ['other'],
      pendingDeviceIds: [],
    );
    Future<void> show(GroupResolution? result) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 240,
              child: GroupAccountsSummary(
                palette: ConestPalette(),
                group: group,
                status: result,
                activeIds: group.activeMemberDeviceIds,
              ),
            ),
          ),
        ),
      ),
    );
    await show(status);
    expect(find.text('Member accounts (4)'), findsOneWidget);
    expect(find.text('Linked devices join automatically.'), findsOneWidget);
    expect(find.text('Same name'), findsNWidgets(2));
    final avatars = tester.widgetList<SealAvatar>(find.byType(SealAvatar));
    expect(avatars.map((avatar) => avatar.seed), ['one', 'two']);
    expect(avatars.every((avatar) => !avatar.animate), isTrue);
    expect(find.text('View pending devices'), findsNothing);
    expect(find.text('Account 3'), findsOneWidget);
    expect(
      find.text('Account key differs from your contact’s key'),
      findsOneWidget,
    );
    expect(find.text('Account 4'), findsOneWidget);
    expect(find.text('Conflicting device lists'), findsOneWidget);
    expect(find.text('Member · Devices in group: 0'), findsOneWidget);
    expect(find.text('Member · Devices in group: 1'), findsNWidgets(3));
    expect(find.text('Some devices could not be verified.'), findsOneWidget);
    expect(find.textContaining('secret-'), findsNothing);
    const warning = 'Membership updates conflict. Device approvals are paused.';
    expect(find.text(warning), findsNothing);
    final split = status.withMembershipConflict(true);
    await show(split);
    expect(find.text(warning), findsOneWidget);
    expect(find.text('Conflicting device lists'), findsOneWidget);
    expect(find.text('Linked devices join automatically.'), findsNothing);
    await show(split.withMembershipConflict(false));
    expect(find.text(warning), findsNothing);
    expect(find.text('Linked devices join automatically.'), findsOneWidget);
    for (final stale in [
      null,
      GroupResolution(
        group: group.copyWith(),
        unverifiedDeviceIds: [],
        pendingDeviceIds: [],
        compromisedAccountIds: [],
      ),
    ]) {
      await show(stale);
      expect(find.text('Account status unavailable'), findsOneWidget);
      expect(find.text('Same name'), findsNothing);
    }
  });
}

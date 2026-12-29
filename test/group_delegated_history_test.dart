import 'dart:io';

import 'package:conest/src/group_account_member.dart';
import 'package:conest/src/group_accounts.dart';
import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_history_coordinator.dart';
import 'package:conest/src/group_history_event.dart';
import 'package:conest/src/group_history_journal.dart';
import 'package:conest/src/group_history_sync.dart';
import 'package:conest/src/group_membership_history.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/group_accounts_fixture.dart';

IdentityRecord _identity(TestDevice device) => IdentityRecord(
  accountId: device.accountId,
  deviceId: device.id,
  displayName: device.id,
  bio: '',
  pairingNonce: '',
  pairingEpochMs: 0,
  publicKeyBase64: device.encryptionPublicKey,
  privateKeyBase64: '',
  signingPublicKeyBase64: device.signingPublicKey,
  signingPrivateKeyBase64: device.signingPrivateKey,
  configuredRelays: [],
  localRelayPort: 0,
  relayModeEnabled: false,
  autoUseContactRelays: false,
  notificationsEnabled: false,
  androidBackgroundRuntimeEnabled: false,
  suppressReadReceipts: false,
  lanAddresses: [],
  safetyNumber: '',
  createdAt: fixtureEpoch,
);

void main() {
  late Directory dir;
  late GroupFixture fx;
  late TestDevice owner, carrier, desk, phone;
  late TestAccount account;
  late GroupMembershipRecord root, joined, left;
  late DeviceListView view;
  late void Function() revoke;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('group-delegation-');
    addTearDown(() => dir.delete(recursive: true));
    fx = GroupFixture();
    owner = await TestDevice.create('owner', 'owner-account');
    carrier = await TestDevice.create('carrier', 'other-account');
    account = await TestAccount.create('linked');
    desk = await TestDevice.create('desk', account.id);
    phone = await TestDevice.create('phone', account.id);
    final list = await account.list(1, [desk, phone]);
    final current = await account.list(2, [desk], revoked: [phone.id]);
    final key = account.keys.publicKeyBase64;
    expect(await list.verify(key), isTrue);
    expect(await current.verify(key), isTrue);
    view = DeviceListView(groupId: fx.groupId)
      ..offerVerified(list, accountKey: key);
    revoke = () => expect(view.offerVerified(current, accountKey: key), isTrue);
    root = await fx.record(owner: owner, author: owner, deviceOnly: [carrier]);
    joined = await fx.record(
      owner: owner,
      author: owner,
      parents: [root],
      deviceOnly: [carrier],
      accounts: [
        AccountSpec(account, list, [desk, phone]),
      ],
    );
    left = await fx.record(
      owner: owner,
      author: owner,
      parents: [joined],
      deviceOnly: [carrier],
      accounts: [
        AccountSpec(account, current, [desk]),
      ],
    );
  });

  test(
    'M29 invitations require a current grant and exact recipient keys',
    () async {
      final history = fx.history(owner: owner);
      final key = account.keys.publicKeyBase64;
      final laptop = desk.profile();
      for (final record in [root, joined]) {
        expect(await history.import(record), GroupMembershipImport.accepted);
      }
      expect(
        history.invitationHead(root.id, carrier.profile(), null)?.id,
        joined.id,
      );
      expect(history.invitationHead(root.id, laptop, key), isNull);
      expect(history.invitationHead(joined.id, laptop, key)?.id, joined.id);
      expect(history.invitationHead(joined.id, laptop, 'another-key'), isNull);
      final different = await TestDevice.create(desk.id, account.id);
      expect(
        history.invitationHead(joined.id, different.profile(), key),
        isNull,
      );
      expect(
        history.invitationHead(joined.id, phone.profile(), key)?.id,
        joined.id,
      );
      expect(await history.import(left), GroupMembershipImport.accepted);
      expect(history.invitationHead(joined.id, phone.profile(), key), isNull);
      expect(history.invitationHead(joined.id, laptop, key)?.id, left.id);
      final removed = await fx.record(
        owner: owner,
        author: owner,
        parents: [left],
        deviceOnly: [carrier],
      );
      final latest = fx.lists.get(left.group.memberAccounts.single.listDigest)!;
      final rejoined = await fx.record(
        owner: owner,
        author: owner,
        parents: [removed],
        deviceOnly: [carrier],
        accounts: [
          AccountSpec(account, latest, [desk]),
        ],
      );
      for (final record in [removed, rejoined]) {
        expect(await history.import(record), GroupMembershipImport.accepted);
      }
      expect(history.invitationHead(joined.id, laptop, key), isNull);
      expect(history.invitationHead(rejoined.id, laptop, key)?.id, rejoined.id);
    },
  );

  test(
    'M29 a list-only invitation requires the pinned sibling certificate',
    () async {
      final history = fx.history(owner: owner, view: view);
      final key = account.keys.publicKeyBase64;
      final grant = await fx.record(
        owner: owner,
        author: owner,
        parents: [root],
        deviceOnly: [carrier],
        accounts: [
          AccountSpec(account, view.current(account.id)!, [desk]),
        ],
      );
      for (final record in [root, grant]) {
        expect(await history.import(record), GroupMembershipImport.accepted);
      }
      expect(
        history.invitationHead(grant.id, phone.profile(), key)?.id,
        grant.id,
      );
      final different = await TestDevice.create(phone.id, account.id);
      expect(
        history.invitationHead(grant.id, different.profile(), key),
        isNull,
      );
      GroupMembershipRecord? fromCarrier(String id) =>
          history.invitationHead(id, phone.profile(), key, issuer: carrier.id);
      expect(fromCarrier(grant.id), isNull);
      final promoted = await fx.record(
        owner: owner,
        author: owner,
        parents: [grant],
        deviceOnly: [carrier],
        admins: [carrier.id],
        accounts: [
          AccountSpec(account, view.current(account.id)!, [desk]),
        ],
      );
      expect(await history.import(promoted), GroupMembershipImport.accepted);
      expect(fromCarrier(promoted.id)?.id, promoted.id);
      final departed = await fx.record(
        owner: owner,
        author: owner,
        parents: [promoted],
        accounts: [
          AccountSpec(account, view.current(account.id)!, [desk]),
        ],
        removed: [carrier.id],
      );
      expect(await history.import(departed), GroupMembershipImport.accepted);
      expect(fromCarrier(promoted.id), isNull);
      final returned = await fx.record(
        owner: owner,
        author: owner,
        parents: [departed],
        deviceOnly: [carrier],
        admins: [carrier.id],
        accounts: [
          AccountSpec(account, view.current(account.id)!, [desk]),
        ],
      );
      expect(await history.import(returned), GroupMembershipImport.accepted);
      expect(fromCarrier(promoted.id), isNull);
      expect(fromCarrier(returned.id)?.id, returned.id);
      expect(
        history
            .invitationHead(grant.id, phone.profile(), key, issuer: owner.id)
            ?.id,
        returned.id,
      );
      revoke();
      expect(history.invitationHead(grant.id, phone.profile(), key), isNull);
    },
  );

  test(
    'M29 deputy resolves agreeing offline heads and rejects stale claims',
    () async {
      final graph = GroupFixture(groupId: 'offline-handoff');
      final id = graph.groupId;
      final family = await TestAccount.create('family');
      final old = await TestDevice.create('old', family.id);
      final alpha = await TestDevice.create('alpha', family.id);
      final zeta = await TestDevice.create('zeta', family.id);
      final initial = await graph.record(owner: old, author: old);
      final devices = [old, alpha, zeta];
      final list = await family.list(1, devices);
      final admitted = await graph.record(
        owner: old,
        author: old,
        parents: [initial],
        accounts: [
          AccountSpec(
            family,
            list,
            devices,
            role: GroupAccountRole.owner,
            admission: initial.id,
            upgrade: await family.upgrade(old),
          ),
        ],
      );
      Future<GroupMembershipRecord> branch(
        TestDevice actor, {
        bool invite = false,
      }) => graph.record(
        owner: old,
        author: actor,
        parents: [admitted],
        deviceOnly: [if (invite) carrier],
        accounts: [
          AccountSpec(family, list, devices, role: GroupAccountRole.owner),
        ],
      );
      final first = await branch(alpha);
      final second = await branch(zeta);
      final third = await branch(alpha);
      final changed = await branch(zeta, invite: true);
      final divergent = graph.history(owner: old);
      for (final record in [initial, admitted, first, changed]) {
        expect(await divergent.import(record), GroupMembershipImport.accepted);
      }
      expect(divergent.hasConflict, isTrue);
      expect(divergent.deputyForkAuthority(), isNull);

      final vault = VaultStore(
        vaultFileProvider: () async => File('${dir.path}/handoff.vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/handoff.key'),
        ),
      );
      final journal = await vault.openGroupHistory(id);
      for (final record in [initial, admitted, first, second]) {
        await journal.append(record.proof);
      }
      final me = _identity(alpha);
      var stored = first.group;
      final coordinator = GroupHistoryCoordinator(
        vault: vault,
        identity: () => me,
        group: (_) => stored,
        lists: graph.lists,
        send: (_, _, _) async => fail('Unexpected network'),
        onMessage: (_, _) => fail('Unexpected projection'),
        retainedMessages: (_) => const [],
      );
      addTearDown(coordinator.close);
      final stale = (await coordinator.deputyClaim(id))!;
      expect(stale.authority.id, admitted.id);
      expect(stale.resolving, isTrue);
      expect(stale.nextVersion, first.group.membershipVersion + 1);
      final updated = await family.list(2, [alpha, zeta], revoked: [old.id]);
      final digest = graph.lists.put(updated);
      final next = stored.copyWith(
        ownerDeviceId: alpha.id,
        memberDeviceIds: [alpha.id, zeta.id],
        memberProfiles: [alpha.profile(), zeta.profile()],
        memberAccounts: [
          stored.memberAccounts.single.copyWith(
            listDigest: digest,
            listVersion: updated.version,
          ),
        ],
        membershipVersion: stale.nextVersion,
      );
      Future<GroupHistoryEvent?> write(GroupDeputyClaim claim) =>
          coordinator.prepareMembership(
            next,
            deputy: claim,
            validateDecision: (head) => expect(head, admitted.id),
          );
      expect(
        await coordinator.importMembership(id, third.proof.encode()),
        GroupMembershipImport.accepted,
      );
      await expectLater(write(stale), throwsStateError);
      expect(await coordinator.hasConflict(id), isTrue);
      final fresh = (await coordinator.deputyClaim(id))!;
      final proof = await write(fresh);
      final accepted = GroupMembershipRecord.fromEvent(proof!);
      expect(
        accepted.parents,
        unorderedEquals([first.id, second.id, third.id]),
      );
      expect(accepted.group.ownerDeviceId, alpha.id);
      expect(accepted.group.adminDeviceIds, [zeta.id]);
      expect(accepted.group.hasActiveMember(old.id), isFalse);
      stored = accepted.group;
      expect(await coordinator.hasConflict(id), isFalse);
      await expectLater(write(fresh), throwsStateError);
      final replay = await GroupHistoryReplica.restore(
        journal: journal,
        groupId: id,
        localDeviceId: alpha.id,
        trustedOwner: old.profile(),
        lists: graph.lists,
      );
      expect(replay.membership.current?.id, proof.eventId);
    },
  );

  test(
    'M29 owner merge refuses a late branch and an expired writer at append',
    () async {
      final graph = GroupFixture(groupId: 'offline-merge');
      final id = graph.groupId;
      final initial = await graph.record(
        owner: owner,
        author: owner,
        deviceOnly: [carrier],
      );
      final spec = AccountSpec(account, view.current(account.id)!, [
        desk,
        phone,
      ]);
      final admitted = await graph.record(
        owner: owner,
        author: owner,
        parents: [initial],
        deviceOnly: [carrier],
        accounts: [spec],
      );
      Future<GroupMembershipRecord> branch(String title, {bool drop = false}) =>
          graph.record(
            owner: owner,
            author: owner,
            parents: [admitted],
            deviceOnly: [if (!drop) carrier],
            removed: [if (drop) carrier.id],
            title: title,
            accounts: [spec],
          );
      final first = await branch('First');
      final second = await branch('Second');
      final third = await branch('Third', drop: true);
      final vault = VaultStore(
        vaultFileProvider: () async => File('${dir.path}/merge.vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/merge.key'),
        ),
      );
      final journal = await vault.openGroupHistory(id);
      for (final record in [initial, admitted, first]) {
        await journal.append(record.proof);
      }
      final me = _identity(owner);
      var stored = first.group;
      var session = 0;
      var replaceOnSave = false;
      final coordinator = GroupHistoryCoordinator(
        vault: vault,
        identity: () => me,
        group: (_) => stored,
        lists: graph.lists,
        persistLists: () async {
          if (replaceOnSave) {
            replaceOnSave = false;
            session++;
          }
        },
        send: (_, _, _) async => fail('Unexpected network'),
        onMessage: (_, _) => fail('Unexpected projection'),
        retainedMessages: (_) => const [],
      );
      addTearDown(coordinator.close);
      Future<GroupOwnerMerge> proposal() async {
        final captured = session;
        return (await coordinator.ownerMerge(
          id,
          current: () => captured == session,
        ))!;
      }

      Future<GroupHistoryEvent?> write(GroupOwnerMerge merge) =>
          coordinator.prepareMembership(merge.group, merge: merge);
      final original = (await coordinator.membershipPublication(id))!;
      expect(original.head.id, first.id);
      final previous = (await coordinator.membershipPublication(
        id,
        proofId: admitted.id,
      ))!;
      expect(previous.head.proof.encode(), admitted.proof.encode());
      expect(previous.current(), isTrue);
      expect(
        await coordinator.membershipPublication(id, proofId: second.id),
        isNull,
      );
      expect(
        await coordinator.importMembership(id, first.proof.encode()),
        GroupMembershipImport.duplicate,
      );
      final changedSignature = first.proof.encode().replaceFirst(
        first.proof.signatureBase64,
        second.proof.signatureBase64,
      );
      await expectLater(
        coordinator.importMembership(id, changedSignature),
        throwsFormatException,
      );
      expect(original.current(), isTrue);
      expect(
        await coordinator.importMembership(id, second.proof.encode()),
        GroupMembershipImport.accepted,
      );
      expect(original.current(), isFalse);
      expect(previous.current(), isFalse);
      expect(await coordinator.membershipPublication(id), isNull);
      expect(
        await coordinator.membershipPublication(id, proofId: first.id),
        isNull,
      );
      final old = await proposal();
      expect(old.group.hasActiveMember(carrier.id), isTrue);
      expect(
        await coordinator.importMembership(id, third.proof.encode()),
        GroupMembershipImport.accepted,
      );
      await expectLater(write(old), throwsStateError);
      await expectLater(
        coordinator.prepareMembership(old.group),
        throwsStateError,
      );
      final expiring = await proposal();
      expect(expiring.group.membershipVersion, old.group.membershipVersion);
      await expectLater(
        coordinator.prepareMembership(old.group, merge: expiring),
        throwsStateError,
      );
      replaceOnSave = true;
      await expectLater(write(expiring), throwsStateError);
      expect(session, 1);
      expect((await journal.authorHead(owner.id))?.eventId, third.id);
      expect(await coordinator.hasConflict(id), isTrue);
      final fresh = await proposal();
      expect(fresh.members, contains(carrier.id));
      final proof = await write(fresh);
      final accepted = GroupMembershipRecord.fromEvent(proof!);
      expect(
        accepted.parents,
        unorderedEquals([first.id, second.id, third.id]),
      );
      expect(accepted.group.hasActiveMember(carrier.id), isFalse);
      expect(accepted.group.title, 'Third');
      stored = accepted.group;
      final merged = (await coordinator.membershipPublication(id))!;
      expect(merged.head.id, accepted.id);
      expect(merged.current(), isTrue);
      final retry = (await coordinator.membershipPublication(
        id,
        proofId: first.id,
      ))!;
      expect(retry.head.proof.encode(), first.proof.encode());
      expect(retry.head.group.title, 'First');
      expect(retry.current(), isTrue);
      expect(await coordinator.hasConflict(id), isFalse);
      await expectLater(write(fresh), throwsStateError);
      final replay = await GroupHistoryReplica.restore(
        journal: journal,
        groupId: id,
        localDeviceId: owner.id,
        trustedOwner: owner.profile(),
        lists: graph.lists,
      );
      expect(replay.membership.current?.id, proof.eventId);
    },
  );

  Future<GroupHistoryJournal> open(String name) async {
    final journal = await GroupHistoryJournal.open(
      file: File('${dir.path}/$name.journal'),
      key: List.generate(32, (i) => i),
      groupId: fx.groupId,
    );
    addTearDown(journal.close);
    return journal;
  }

  test('M29 a handoff invitation binds the historical root before first import', () async {
    final graph = GroupFixture(groupId: fx.groupId);
    final list = view.current(account.id)!;
    final initial = await graph.record(owner: owner, author: owner);
    final admitted = await graph.record(
      owner: owner,
      author: owner,
      parents: [initial],
      accounts: [AccountSpec(account, list, [desk, phone])],
    );
    final held = AccountSpec(
      account,
      list,
      [desk, phone],
      role: GroupAccountRole.owner,
    );
    final handed = await graph.record(
      owner: desk,
      author: owner,
      parents: [admitted],
      deviceOnly: [owner],
      accounts: [held],
    );
    final invitation = await graph.record(
      owner: desk,
      author: desk,
      parents: [handed],
      deviceOnly: [owner, carrier],
      accounts: [held],
    );
    final source = await GroupHistoryReplica.restore(
      journal: await open('handoff-origin'),
      groupId: graph.groupId,
      localDeviceId: desk.id,
      trustedOwner: owner.profile(),
      lists: graph.lists,
      view: view,
    );
    for (final record in [initial, admitted, handed, invitation]) {
      expect(await source.importMembership(record.proof), GroupMembershipImport.accepted);
    }
    final anchor = source.invitationRoot(desk.id, invitation.proof.encode());
    expect(anchor, initial.id);
    expect(source.invitationRoot(desk.id, handed.proof.encode()), isNull);
    final journal = await open('handoff-join');
    final target = await GroupHistoryReplica.restore(
      journal: journal,
      groupId: graph.groupId,
      localDeviceId: carrier.id,
      trustedOwner: desk.profile(),
    );
    Future<int> accept(String? root) => target.pullFrom(
      source,
      carrierDeviceId: desk.id,
      invitation: (root: root, check: () {}),
    );
    await expectLater(accept(null), throwsFormatException);
    await expectLater(accept(handed.id), throwsFormatException);
    expect(target.rootId, isNull);
    expect(await journal.readMembershipPage(), isEmpty);
    await accept(anchor);
    expect(target.rootId, initial.id);
    expect(target.invitationHead(invitation.id, carrier.profile(), null)?.id, invitation.id);
    final unchanged = target.membershipGuard();
    expect(await accept(anchor), 0);
    for (final record in [initial, admitted, handed, invitation]) {
      expect(
        await target.importMembership(record.proof),
        GroupMembershipImport.duplicate,
      );
    }
    await expectLater(accept(handed.id), throwsFormatException);
    expect(unchanged(), isTrue);
    expect((await journal.readMembershipPage()).length, 4);
    expect(target.rootId, initial.id);
    final replay = await GroupHistoryReplica.restore(
      journal: journal,
      groupId: graph.groupId,
      localDeviceId: carrier.id,
      trustedOwner: owner.profile(),
      lists: target.lists,
    );
    expect(replay.membership.current?.id, invitation.id);
  });

  Future<GroupHistoryReplica> restore(
    GroupHistoryJournal journal,
    TestDevice device,
    PinnedListStore lists,
  ) => GroupHistoryReplica.restore(
    journal: journal,
    groupId: fx.groupId,
    localDeviceId: device.id,
    trustedOwner: owner.profile(),
    lists: lists,
    view: view,
  );

  Future<GroupHistoryEvent> file(GroupMembershipRecord grant) => fx.sign(
    author: phone,
    membershipId: grant.id,
    kind: GroupEventKind.attachment,
    payload: GroupFileManifest(
      fileName: 'phone.bin',
      mimeType: 'application/octet-stream',
      sizeBytes: 1,
      fileHash: 'a' * 64,
      pieceHashes: ['a' * 64],
    ).toPayload(),
  );

  for (final projected in [false, true]) {
    test(
      'M29 a prior departure cannot clear a new revocation, projected=$projected',
      () async {
        final original = await fx.message(joined, phone);
        final removed = await fx.record(
          owner: owner,
          author: owner,
          parents: [joined],
          deviceOnly: [carrier],
          checkpoints: {
            phone.id: GroupHistoryCheckpoint(
              sequence: original.sequence,
              eventId: original.eventId,
            ),
          },
        );
        final readmitted = await fx.record(
          owner: owner,
          author: owner,
          parents: [removed],
          deviceOnly: [carrier],
          accounts: [
            AccountSpec(account, view.current(account.id)!, [
              desk,
              if (projected) phone,
            ]),
          ],
        );
        final first = await fx.message(readmitted, phone);
        final last = await file(readmitted);
        final late = await file(readmitted);
        final journal = await open('readmission');
        for (final record in [root, joined, removed, readmitted]) {
          await journal.append(record.proof);
        }
        final source = await restore(journal, carrier, fx.lists);
        for (final event in [original, first, last]) {
          expect(
            await source.importEvent(event, carrierDeviceId: owner.id),
            isTrue,
          );
        }
        final pending = (await source.fileAuthority(last, owner.id, view))!;
        expect(pending(), isTrue);
        revoke();
        expect(pending(), isFalse);
        final reopened = await restore(journal, carrier, fx.lists);
        Future<Set<String>> published() async =>
            (await reopened.inventory(owner.id)).entries
                .map((row) => row.eventId)
                .toSet();
        expect(await published(), {original.eventId});
        expect(await reopened.canProject(first), isFalse);
        expect(await reopened.fileAuthority(last, owner.id, view), isNull);
        await expectLater(
          reopened.importEvent(late, carrierDeviceId: owner.id),
          throwsFormatException,
        );
        final cutoff = await AccountCutoff.sign(
          groupId: fx.groupId,
          accountId: account.id,
          deviceId: phone.id,
          sequence: last.sequence,
          eventId: last.eventId,
          signerDeviceId: desk.id,
          signerPublicKeyBase64: desk.signingPublicKey,
          signerPrivateKeyBase64: desk.signingPrivateKey,
        );
        expect(await view.offerCutoff(cutoff), isTrue);
        expect(
          reopened.membership.chainTargets()[phone.id]?.eventId,
          last.eventId,
        );
        expect(await published(), {
          original.eventId,
          first.eventId,
          last.eventId,
        });
        expect(await reopened.fileAuthority(last, owner.id, view), isNotNull);
        expect(await reopened.fileAuthority(late, owner.id, view), isNull);
        if (projected) {
          // The owner's second removal has no author checkpoint. It can
          // suspend this grant but cannot erase the earlier signed grant.
          final second = await fx.record(
            owner: owner,
            author: owner,
            parents: [readmitted],
            deviceOnly: [carrier],
            accounts: [
              AccountSpec(account, view.current(account.id)!, [desk]),
            ],
          );
          await reopened.importMembership(second.proof);
          expect(await published(), {original.eventId});
        }
      },
    );
  }

  test(
    'M33 signed exclusion fences a list-only author and restores its chain',
    () async {
      final list = view.current(account.id)!;
      final grant = await fx.record(
        owner: owner,
        author: owner,
        parents: [root],
        deviceOnly: [carrier],
        accounts: [
          AccountSpec(account, list, [desk]),
        ],
      );
      final first = await fx.message(grant, phone);
      final last = await file(grant);
      final fork = await fx.sign(
        author: phone,
        membershipId: grant.id,
        kind: GroupEventKind.message,
        sequence: first.sequence,
        payload: {'text': 'not on the signed chain'},
        track: false,
      );
      final late = await file(grant);
      final vault = VaultStore(
        vaultFileProvider: () async => File('${dir.path}/exclude.vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/exclude.key'),
        ),
      );
      final journal = await vault.openGroupHistory(fx.groupId);
      for (final event in [root.proof, grant.proof, first, last]) {
        await journal.append(event);
      }
      final me = _identity(owner);
      var group = grant.group;
      var active = true;
      final coordinator = GroupHistoryCoordinator(
        persistLists: () async {
          active = false;
        },
        vault: vault,
        identity: () => me,
        group: (_) => group,
        lists: fx.lists,
        viewFor: (_) => view,
        send: (_, _, _) async => fail('Unexpected network'),
        onMessage: (_, _) => fail('Unexpected projection'),
        retainedMessages: (_) => const [],
      );
      addTearDown(coordinator.close);
      final entry = group.memberAccounts.single;
      final next = group.copyWith(
        membershipVersion: group.membershipVersion + 1,
        memberAccounts: [
          entry.copyWith(excludedDeviceIds: [phone.id]),
        ],
      );
      // A local signature cannot be published without a durable admission
      // record, even on an ordinary edit with no deputy or owner merge.
      final missing = next.copyWith(
        memberAccounts: [entry.copyWith(listDigest: '0' * 64)],
      );
      await expectLater(
        coordinator.prepareMembership(missing),
        throwsStateError,
      );
      expect(active, isTrue);
      await expectLater(
        coordinator.prepareMembership(
          next,
          validatePublication: () {
            if (!active) throw StateError('The profile changed.');
          },
        ),
        throwsStateError,
      );
      expect(active, isFalse);
      expect((await coordinator.currentMembership(fx.groupId))!.id, grant.id);
      expect((await journal.authorHead(owner.id))!.eventId, grant.id);
      final proof = await coordinator.prepareMembership(next);
      final removal = GroupMembershipRecord.fromEvent(proof!);
      expect(removal.checkpoints[phone.id]?.eventId, last.eventId);
      group = removal.group;
      final source = await restore(journal, owner, fx.lists);
      expect(await source.canProject(first), isTrue);
      expect(await source.canProject(fork), isFalse);
      expect(await source.canProject(late), isFalse);
      expect(await source.fileAuthority(last, carrier.id, view), isNotNull);
      expect(await source.fileAuthority(late, carrier.id, view), isNull);
      await expectLater(source.inventory(phone.id), throwsStateError);
      final target = await restore(await open('absent'), carrier, fx.lists);
      expect(await target.pullFrom(source, carrierDeviceId: owner.id), 2);
      expect(await target.canProject(first), isTrue);
      expect(await target.fileAuthority(last, desk.id, view), isNotNull);
      expect(await target.fileAuthority(late, desk.id, view), isNull);
      expect(await target.pullFrom(source, carrierDeviceId: owner.id), 0);
    },
  );

  for (final change in ['exclusion', 'confirmation', 'revocation']) {
    test('M29 a live-only sibling stops at signed $change', () async {
      final pin = await account.list(3, [desk]);
      final live = await account.list(4, [desk, phone]);
      final revoked = await account.list(5, [desk], revoked: [phone.id]);
      final key = account.keys.publicKeyBase64;
      expect(await live.verify(key), isTrue);
      view = DeviceListView(groupId: fx.groupId)
        ..offerVerified(pin, accountKey: key)
        ..offerVerified(live, accountKey: key);
      final grant = await fx.record(
        owner: owner,
        author: owner,
        parents: [root],
        deviceOnly: [carrier],
        accounts: [
          AccountSpec(account, pin, [desk]),
        ],
      );
      final first = await fx.message(grant, phone);
      final last = await file(grant);
      final late = await file(grant);
      final vault = VaultStore(
        vaultFileProvider: () async => File('${dir.path}/live.vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/live.key'),
        ),
      );
      final journal = await vault.openGroupHistory(fx.groupId);
      for (final event in [root.proof, grant.proof, first, last]) {
        await journal.append(event);
      }
      final me = _identity(owner);
      var group = grant.group;
      final coordinator = GroupHistoryCoordinator(
        vault: vault,
        identity: () => me,
        group: (_) => group,
        lists: fx.lists,
        viewFor: (_) => view,
        send: (_, _, _) async => fail('Unexpected network'),
        onMessage: (_, _) => fail('Unexpected projection'),
        retainedMessages: (_) => const [],
      );
      addTearDown(coordinator.close);
      final initial = await restore(journal, owner, fx.lists);
      expect(initial.membership.isActiveOrSibling(phone.id), isTrue);
      expect(await initial.canProject(late), isTrue);
      final confirm = change == 'confirmation';
      final updated = switch (change) {
        'revocation' => revoked,
        'exclusion' => live,
        _ => pin,
      };
      final entry = group.memberAccounts.single;
      final next = group.copyWith(
        membershipVersion: group.membershipVersion + 1,
        confirmNewDevices: confirm,
        memberAccounts: [
          entry.copyWith(
            listDigest: fx.lists.put(updated),
            listVersion: updated.version,
            excludedDeviceIds: [if (change == 'exclusion') phone.id],
            approvedDeviceIds: [if (confirm) desk.id],
          ),
        ],
      );
      final proof = await coordinator.prepareMembership(next);
      final removal = GroupMembershipRecord.fromEvent(proof!);
      expect(removal.checkpoints[phone.id]?.eventId, last.eventId);
      expect(removal.checkpoints.containsKey(owner.id), isFalse);
      group = removal.group;
      final source = await restore(journal, owner, fx.lists);
      expect(source.membership.isActiveOrSibling(phone.id), isFalse);
      expect(source.membership.chainTargets()[phone.id]?.eventId, last.eventId);
      expect(await source.canProject(first), isTrue);
      expect(await source.canProject(late), isFalse);
      expect(await source.fileAuthority(last, carrier.id, view), isNotNull);
      expect(await source.fileAuthority(late, carrier.id, view), isNull);
      await expectLater(source.inventory(phone.id), throwsStateError);
      await expectLater(
        source.importEvent(late, carrierDeviceId: carrier.id),
        throwsFormatException,
      );
      final target = await restore(await open('absent'), carrier, fx.lists);
      expect(await target.pullFrom(source, carrierDeviceId: owner.id), 2);
      expect(await target.canProject(first), isTrue);
      expect(await target.canProject(late), isFalse);
      if (change == 'revocation') return;

      // Reinstating a device never moves its earlier signed boundary.
      final restored = group.copyWith(
        membershipVersion: group.membershipVersion + 1,
        memberAccounts: [
          group.memberAccounts.single.copyWith(
            listDigest: fx.lists.put(live),
            listVersion: live.version,
            excludedDeviceIds: const [],
            approvedDeviceIds: confirm ? [desk.id, phone.id] : const [],
          ),
        ],
      );
      final allowed = await coordinator.prepareMembership(restored);
      final renewed = GroupMembershipRecord.fromEvent(allowed!);
      final fresh = await fx.sign(
        author: phone,
        membershipId: renewed.id,
        sequence: last.sequence + 1,
        previousEventId: last.eventId,
        kind: GroupEventKind.message,
        payload: {'text': 'new grant'},
      );
      final reopened = await restore(journal, carrier, fx.lists);
      expect(reopened.membership.isActiveOrSibling(phone.id), isTrue);
      expect(await reopened.canProject(first), isTrue);
      expect(await reopened.canProject(late), isFalse);
      expect(await reopened.canProject(fresh), isTrue);
    });
  }

  for (final projected in [false, true]) {
    test(
      'M29 mixed-parent revocation respects projection=$projected',
      () async {
        final pin = await account.list(3, [desk]);
        final live = await account.list(4, [desk, phone]);
        final revoked = await account.list(5, [desk], revoked: [phone.id]);
        final key = account.keys.publicKeyBase64;
        final grant = await fx.record(
          owner: owner,
          author: owner,
          parents: [root],
          deviceOnly: [carrier],
          accounts: [
            AccountSpec(account, pin, [desk]),
          ],
        );
        final first = await fx.message(grant, phone);
        final later = await file(grant);
        final auto = await fx.record(
          owner: owner,
          author: owner,
          parents: [grant],
          deviceOnly: [carrier],
          accounts: [
            AccountSpec(account, pin, [desk]),
          ],
          title: 'Automatic branch',
        );
        final pinned = await fx.record(
          owner: owner,
          author: owner,
          parents: [grant],
          deviceOnly: [carrier],
          accounts: [
            AccountSpec(account, live, [desk, if (projected) phone]),
          ],
        );
        final resolution = await fx.record(
          owner: owner,
          author: owner,
          parents: [auto, pinned],
          deviceOnly: [carrier],
          accounts: [
            AccountSpec(account, revoked, [desk]),
          ],
        );
        final provisional = await AccountCutoff.sign(
          groupId: fx.groupId,
          accountId: account.id,
          deviceId: phone.id,
          sequence: first.sequence,
          eventId: first.eventId,
          signerDeviceId: desk.id,
          signerPublicKeyBase64: desk.signingPublicKey,
          signerPrivateKeyBase64: desk.signingPrivateKey,
        );
        for (final parents in [
          [auto, pinned],
          [pinned, auto],
        ]) {
          final local = DeviceListView(groupId: fx.groupId)
            ..offerVerified(live, accountKey: key)
            ..offerVerified(revoked, accountKey: key);
          final history = fx.history(owner: owner, view: local);
          // The helper normally sorts parents. Sign both legal wire orders.
          final merge = GroupMembershipRecord.fromEvent(
            await fx.sign(
              author: owner,
              membershipId: parents.first.id,
              kind: GroupEventKind.membership,
              payload: {
                ...resolution.proof.payload,
                'parents': [for (final parent in parents) parent.id],
              },
            ),
          );
          for (final record in [root, grant, ...parents, merge]) {
            expect(
              await history.import(record),
              GroupMembershipImport.accepted,
            );
          }
          Future<bool> receives(GroupHistoryEvent event) => history.canForward(
            event,
            carrierDeviceId: carrier.id,
            recipientDeviceId: owner.id,
          );
          expect(await receives(first), isFalse);
          expect(await local.offerCutoff(provisional), isTrue);
          expect(await receives(first), !projected);
          expect(await receives(later), isFalse);
          final repair = await fx.record(
            owner: owner,
            author: owner,
            parents: [merge],
            deviceOnly: [carrier],
            accounts: [
              AccountSpec(account, revoked, [desk]),
            ],
            checkpoints: {
              phone.id: GroupHistoryCheckpoint(
                sequence: first.sequence,
                eventId: first.eventId,
              ),
            },
          );
          expect(await history.import(repair), GroupMembershipImport.accepted);
          expect(await receives(first), isTrue);
          expect(await receives(later), isFalse);
        }
      },
    );
  }

  test('M29 a full retained page cannot starve the next signed predecessor', () async {
    final chain = [
      for (var i = 0; i < groupSyncPageSize + 1; i++)
        await fx.message(joined, phone),
    ];
    final cutoff = chain.last;
    final removed = await fx.record(
      owner: owner,
      author: owner,
      parents: [joined],
      deviceOnly: [carrier],
      checkpoints: {
        phone.id: GroupHistoryCheckpoint(
          sequence: cutoff.sequence,
          eventId: cutoff.eventId,
        ),
      },
    );
    final sourceJournal = await open('chain-source');
    final suffix = await open('chain-suffix');
    for (final event in [root.proof, joined.proof, removed.proof]) {
      await sourceJournal.append(event);
      await suffix.append(event);
    }
    for (final event in chain) {
      await sourceJournal.append(event);
    }
    for (final event in chain.skip(1).toList().reversed) {
      await suffix.append(event);
    }
    // A previous pull reached the end of the inventory. The missing event
    // can now arrive only through a signed predecessor request.
    await suffix.saveSyncProgress(owner.id, {
      'head': removed.id,
      'phase': 'inventory',
      'author': phone.id,
      'sequence': cutoff.sequence,
    });
    await suffix.close();
    final journal = await open('chain-suffix');
    final source = await restore(sourceJournal, owner, fx.lists);
    final target = await restore(journal, carrier, fx.lists);
    expect(await journal.firstMissingPredecessor(phone.id, cutoff.eventId),
        chain.first.eventId);
    expect(await target.pullFrom(source, carrierDeviceId: owner.id, maxPages: 1), 1);
    expect(await journal.firstMissingPredecessor(phone.id, cutoff.eventId), isNull);
    expect(await target.canProject(chain.first), isTrue);
    expect(await target.pullFrom(source, carrierDeviceId: owner.id), 0);
  });

  test(
    'M29 earlier signed checkpoints survive an unreachable grant gap',
    () async {
      final first = await fx.message(joined, phone);
      final earlier = await file(joined);
      Future<GroupMembershipRecord> remove(
        GroupMembershipRecord grant,
        GroupHistoryEvent last,
      ) => fx.record(
        owner: owner,
        author: owner,
        parents: [grant],
        deviceOnly: [carrier],
        checkpoints: {
          phone.id: GroupHistoryCheckpoint(
            sequence: last.sequence,
            eventId: last.eventId,
          ),
        },
      );
      final left = await remove(joined, earlier);
      // An offline author keeps signing locally. Nobody may serve this event,
      // even as an intermediate step toward the older checkpoint.
      final gap = await file(joined);
      final renewed = await fx.record(
        owner: owner,
        author: owner,
        parents: [left],
        deviceOnly: [carrier],
        accounts: [
          AccountSpec(account, view.current(account.id)!, [desk, phone]),
        ],
      );
      final next = await fx.message(renewed, phone);
      expect(next.previousEventId, gap.eventId);
      final latest = await file(renewed);
      final removed = await remove(renewed, latest);
      final sourceJournal = await open('two-grants');
      final events = [first, earlier, next, latest];
      for (final event in [
        root.proof,
        joined.proof,
        left.proof,
        renewed.proof,
        removed.proof,
        ...events,
      ]) {
        await sourceJournal.append(event);
      }
      final source = await restore(sourceJournal, owner, fx.lists);
      expect(await source.canProject(gap), isFalse);
      expect(await source.fileAuthority(gap, carrier.id, view), isNull);
      final journal = await open('grants-recovered');
      final target = await restore(journal, carrier, fx.lists);
      expect(await target.pullFrom(source, carrierDeviceId: owner.id), 4);
      final reopened = await restore(journal, carrier, fx.lists);
      final ids = [for (final event in events) event.eventId];
      expect(await journal.retainedIds([...ids, gap.eventId]), ids.toSet());
      for (final event in events) {
        expect(await reopened.canProject(event), isTrue);
      }
      expect(await reopened.canProject(gap), isFalse);
      expect(await reopened.fileAuthority(gap, owner.id, view), isNull);
      expect(await reopened.pullFrom(source, carrierDeviceId: owner.id), 0);
    },
  );

  for (final early in [false, true]) {
    test(
      'M29 legacy cutoff cannot cross a merged readmission, early=$early',
      () async {
        final message = await fx.message(joined, phone);
        final cutoff = {
          phone.id: GroupHistoryCheckpoint(
            sequence: message.sequence,
            eventId: message.eventId,
          ),
        };
        final removed = await fx.record(
          owner: owner,
          author: owner,
          parents: [joined],
          deviceOnly: [carrier],
        );
        final uninterrupted = await fx.record(
          owner: owner,
          author: owner,
          parents: [removed],
          deviceOnly: [carrier],
          checkpoints: early ? cutoff : const {},
        );
        final restored = await fx.record(
          owner: owner,
          author: owner,
          parents: [removed],
          deviceOnly: [carrier],
          accounts: [
            AccountSpec(account, view.current(account.id)!, [desk, phone]),
          ],
        );
        // The merge may attest the second removal directly. Only the
        // uninterrupted branch could have repaired the original departure.
        final merge = await fx.record(
          owner: owner,
          author: owner,
          parents: [uninterrupted, restored],
          deviceOnly: [carrier],
          checkpoints: cutoff,
        );
        for (final pair in [
          [uninterrupted, restored],
          [restored, uninterrupted],
        ]) {
          final history = fx.history(owner: owner, view: view);
          for (final record in [root, joined, removed, ...pair, merge]) {
            expect(
              await history.import(record),
              GroupMembershipImport.accepted,
            );
            if (record == removed) {
              final first = history.departuresMissingCheckpoints();
              expect(first, contains(phone.id));
              expect(history.departuresMissingCheckpoints(), same(first));
            }
          }
          expect(
            history.departuresMissingCheckpoints(),
            isNot(contains(phone.id)),
          );
          expect(
            await history.canReceive(message, recipientDeviceId: owner.id),
            early,
          );
        }
      },
    );
  }

  test('M29 moving a sibling out of projection retains its grant', () async {
    final old = await fx.message(joined, phone);
    final compact = await fx.record(
      owner: owner,
      author: owner,
      parents: [joined],
      deviceOnly: [carrier],
      accounts: [
        AccountSpec(account, view.current(account.id)!, [desk]),
      ],
    );
    final history = fx.history(owner: owner, view: view);
    for (final record in [root, joined, compact]) {
      expect(await history.import(record), GroupMembershipImport.accepted);
    }
    expect(history.departuresMissingCheckpoints(), isEmpty);
    expect(await history.canReceive(old, recipientDeviceId: owner.id), isTrue);
    expect(
      await history.canReceive(
        await fx.message(compact, phone),
        recipientDeviceId: carrier.id,
      ),
      isTrue,
    );
  });

  test(
    'M29 providers serve only durable lists of the requested group',
    () async {
      final journal = await open('provider');
      final replica = await restore(journal, carrier, fx.lists);
      await replica.importMembership(root.proof);
      await replica.importMembership(joined.proof);
      final previous = joined.group.memberAccounts.single.listDigest;
      final next = left.group.memberAccounts.single.listDigest;
      final unrelated = fx.lists.put(await account.list(3, [desk]));
      Future<List<String>> digests(String device) async => [
        for (final list in await replica.deviceLists(device, [
          previous,
          next,
          unrelated,
          previous,
        ]))
          deviceListDigest(list),
      ];
      expect(await digests(phone.id), [previous]);
      final page = replica.membershipPage(phone.id);
      revoke();
      await expectLater(page, throwsStateError);
      await expectLater(digests(phone.id), throwsStateError);
      expect(await digests(desk.id), [previous]);
      await replica.importMembership(left.proof);
      expect(await digests(desk.id), [previous, next]);
      final reopened = await restore(journal, carrier, fx.lists);
      final durable = await reopened.deviceLists(desk.id, [
        previous,
        next,
        unrelated,
      ]);
      expect(durable.map(deviceListDigest), [previous, next]);
      await expectLater(reopened.inventory(phone.id), throwsStateError);
    },
  );

  test('M29 a stale provider cannot clear a retained revocation gap', () async {
    final old = await restore(await open('old'), owner, fx.lists);
    await old.importMembership(root.proof);
    await old.importMembership(joined.proof);
    final journal = await open('stale');
    for (final record in [root, joined, left]) {
      await journal.append(record.proof);
    }
    final digest = joined.group.memberAccounts.single.listDigest;
    final local = PinnedListStore()..put(fx.lists.get(digest)!);
    final stale = await restore(journal, carrier, local);
    expect(stale.membership.current?.id, joined.id);
    await journal.saveSyncProgress(owner.id, {
      'phase': 'inventory',
      'head': joined.id,
      'membershipAfter': 'missing-at-peer',
    });
    expect(stale.behind, isTrue);
    expect(await stale.canProject(await fx.message(joined, desk)), isFalse);
    await expectLater(stale.inventory(phone.id), throwsStateError);
    await expectLater(stale.membershipPage(phone.id), throwsStateError);
    await expectLater(stale.deviceLists(phone.id, [digest]), throwsStateError);
    await expectLater(
      stale.pullFrom(old, carrierDeviceId: owner.id),
      throwsFormatException,
    );
    expect(stale.behind, isTrue);
    await old.importMembership(left.proof);
    await stale.pullFrom(old, carrierDeviceId: owner.id);
    expect(stale.behind, isFalse);
    expect(stale.membership.current?.id, left.id);
    await expectLater(stale.inventory(phone.id), throwsStateError);
    expect(
      (await restore(journal, carrier, local)).membership.current?.id,
      left.id,
    );
  });

  test(
    'M29 re-admission by a revoked admin holds signed replay for all siblings',
    () async {
      final admins = await TestAccount.create('admins');
      final admin = await TestDevice.create('admin', admins.id);
      final deputy = await TestDevice.create('deputy', admins.id);
      final members = await admins.list(1, [admin, deputy]);
      final old = AccountSpec(admins, members, [
        admin,
      ], role: GroupAccountRole.admin);
      final removed = await fx.record(
        owner: owner,
        author: owner,
        parents: [joined],
        deviceOnly: [carrier],
        accounts: [old],
      );
      // The first admission came from the owner. After departure the
      // second one is a separate grant, even for the same identities.
      final granted = await fx.record(
        owner: owner,
        author: admin,
        parents: [removed],
        deviceOnly: [carrier],
        accounts: [
          old,
          AccountSpec(account, view.current(account.id)!, [desk]),
        ],
      );
      final key = admins.keys.publicKeyBase64;
      view.offerVerified(members, accountKey: key);
      final journal = await open('readmit');
      final replica = await restore(journal, carrier, fx.lists);
      for (final record in [root, joined, removed, granted]) {
        expect(
          await replica.importMembership(record.proof),
          GroupMembershipImport.accepted,
        );
      }
      final event = await fx.message(granted, owner);
      await journal.append(event);
      final attachment = await fx.sign(
        author: owner,
        membershipId: granted.id,
        kind: GroupEventKind.attachment,
        payload: {'id': 'manifest'},
      );
      Future<void> check(bool allowed) async {
        for (final target in [desk.id, phone.id]) {
          expect(
            (await replica.inventory(target)).entries.map((e) => e.eventId),
            allowed ? [event.eventId] : isEmpty,
          );
          expect(
            (await replica.events(target, [event.eventId])).length,
            allowed ? 1 : 0,
          );
          expect(
            await replica.fileAuthority(attachment, target, view),
            allowed ? isNotNull : isNull,
          );
        }
      }

      await check(true);
      final revoked = await admins.list(2, [deputy], revoked: [admin.id]);
      expect(await revoked.verify(key), isTrue);
      view.offerVerified(revoked, accountKey: key);
      expect(await replica.admittedByRevoked(), {desk.id, phone.id});
      await check(false);
      // The sibling vouches for the exact event on the admin's chain.
      final cutoff = await AccountCutoff.sign(
        groupId: fx.groupId,
        accountId: admins.id,
        deviceId: admin.id,
        sequence: granted.proof.sequence,
        eventId: granted.id,
        signerDeviceId: deputy.id,
        signerPublicKeyBase64: deputy.signingPublicKey,
        signerPrivateKeyBase64: deputy.signingPrivateKey,
      );
      expect(await view.offerCutoff(cutoff), isTrue);
      expect(await replica.admittedByRevoked(), isEmpty);
      await check(true);
    },
  );

  test(
    'M29 a restored signed omission outranks stale sibling metadata',
    () async {
      final omitted = await account.list(2, [desk]);
      final dropped = await fx.record(
        owner: owner,
        author: owner,
        parents: [joined],
        deviceOnly: [carrier],
        accounts: [
          AccountSpec(account, omitted, [desk]),
        ],
      );
      final listed = await account.list(3, [desk, phone]);
      final readmit = await fx.record(
        owner: owner,
        author: owner,
        parents: [dropped],
        deviceOnly: [carrier],
        accounts: [
          AccountSpec(account, listed, [desk, phone]),
        ],
      );
      final replica = await restore(await open('omission'), carrier, fx.lists);
      for (final record in [root, joined, dropped]) {
        await replica.importMembership(record.proof);
      }
      bool visible(GroupMembershipRecord record) => resolveGroup(
        record.group,
        view,
        pinnedLists: fx.lists,
      ).group.hasActiveMember(phone.id);
      expect(visible(dropped), isFalse);
      await expectLater(replica.inventory(phone.id), throwsStateError);
      view.offerVerified(omitted, accountKey: account.keys.publicKeyBase64);
      await replica.importMembership(readmit.proof);
      expect(visible(readmit), isTrue);
      expect(replica.membership.isActiveOrSibling(phone.id), isTrue);
      expect((await replica.inventory(phone.id)).entries, isEmpty);
    },
  );

  test(
    'M33 unprojected authors retain only their signed pre-departure history',
    () async {
      final spec = AccountSpec(account, view.current(account.id)!, [desk]);
      final admitted = await fx.record(
        owner: owner,
        author: owner,
        parents: [root],
        deviceOnly: [carrier],
        accounts: [spec],
      );
      final earlier = await fx.message(admitted, phone);
      for (final attested in [false, true]) {
        final removed = await fx.record(
          owner: owner,
          author: owner,
          parents: [admitted],
          deviceOnly: [carrier],
          checkpoints: {
            if (attested)
              phone.id: GroupHistoryCheckpoint(
                sequence: earlier.sequence,
                eventId: earlier.eventId,
              ),
          },
        );
        final later = await fx.message(admitted, phone);
        final rejoined = await fx.record(
          owner: owner,
          author: owner,
          parents: [removed],
          deviceOnly: [carrier],
          accounts: [spec],
          checkpoints: {
            phone.id: GroupHistoryCheckpoint(
              sequence: later.sequence,
              eventId: later.eventId,
            ),
          },
        );
        final history = fx.history(owner: owner, view: view);
        for (final record in [root, admitted, removed, rejoined]) {
          expect(await history.import(record), GroupMembershipImport.accepted);
        }
        Future<bool> receives(GroupHistoryEvent event) => history.canForward(
          event,
          carrierDeviceId: carrier.id,
          recipientDeviceId: owner.id,
        );
        expect(await receives(earlier), attested);
        expect(await receives(later), isFalse);
        expect(await receives(await fx.message(rejoined, phone)), isTrue);
      }
    },
  );

  test(
    'M33 signed catch-up repairs an incomplete vault before projecting',
    () async {
      final coordinators = <String, GroupHistoryCoordinator>{};
      final projected = <String>[];
      final operations = <String>[];
      final recovered = PinnedListStore();
      final message = await fx.sign(
        author: owner,
        membershipId: left.id,
        kind: GroupEventKind.message,
        payload: {
          'messageId': 'resume',
          'body': 'resumed',
          'createdAt': fixtureEpoch.toIso8601String(),
        },
      );
      for (final device in [owner, carrier]) {
        final path = '${dir.path}/${device.id}';
        final vault = VaultStore(
          vaultFileProvider: () async => File('$path.vault'),
          keyProvider: FileVaultKeyProvider(
            fileProvider: () async => File('$path.key'),
          ),
        );
        final journal = await vault.openGroupHistory(fx.groupId);
        for (final record in [root, joined, left]) {
          await journal.append(record.proof);
        }
        if (device == owner) await journal.append(message);
        final me = _identity(device);
        final coordinator = GroupHistoryCoordinator(
          vault: vault,
          identity: () => me,
          group: (_) => left.group,
          lists: device == owner ? fx.lists : recovered,
          viewFor: (_) => view,
          send: (id, peer, payload) async {
            if (payload['type'] == 'request') {
              operations.add(payload['operation'] as String);
            }
            await coordinators[peer]!.handle(id, device.id, payload);
          },
          onMessage: (_, projection) => projected.add(projection.body),
          retainedMessages: (_) => const [],
        );
        coordinators[device.id] = coordinator;
        addTearDown(coordinator.close);
      }
      final local = coordinators[carrier.id]!;
      expect(await local.isBehind(fx.groupId), isTrue);
      await local.restoreCurrentProjection(fx.groupId);
      expect(projected, isEmpty);
      expect(await local.synchronize(fx.groupId, owner.id), 1);
      expect(await local.isBehind(fx.groupId), isFalse);
      expect((await local.currentMembership(fx.groupId))?.id, left.id);
      expect(projected, ['resumed']);
      expect(
        operations,
        containsAllInOrder(['lists', 'lists', 'inventory', 'events']),
      );
      expect(recovered.length, 2);
    },
  );
}

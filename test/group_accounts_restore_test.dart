// A crash between the journal append of a record and the save of the device
// lists it pins must not lock a group out of its history (M29, N2).
import 'dart:io';

import 'package:conest/src/account/account_model.dart';
import 'package:conest/src/group_accounts.dart';
import 'package:conest/src/group_history_event.dart';
import 'package:conest/src/group_history_journal.dart';
import 'package:conest/src/group_history_sync.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/group_accounts_fixture.dart';

class _InvitationPeer extends Fake
    implements GroupHistoryExchange, DeviceListExchange {
  _InvitationPeer(this.source);

  final GroupHistoryReplica source;
  int requests = 0;
  void Function()? afterLists;

  @override
  Future<List<AccountDeviceList>> deviceLists(
    String requesterDeviceId,
    List<String> digests,
  ) async {
    requests++;
    final rows = await source.deviceLists(requesterDeviceId, digests);
    afterLists?.call();
    return rows;
  }

  @override
  Future<List<GroupHistoryEvent>> membershipPage(
    String requesterDeviceId, {
    String? afterEventId,
  }) => source.membershipPage(requesterDeviceId, afterEventId: afterEventId);
}

void main() {
  late Directory directory;
  final vaultKey = List<int>.generate(32, (index) => index);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('conest-accounts-');
  });
  tearDown(() => directory.delete(recursive: true));

  Future<GroupHistoryReplica> open(
    String name,
    TestDevice owner,
    String localDevice,
    PinnedListStore lists, {
    Future<void> Function()? beforeAppend,
  }) async => GroupHistoryReplica.restore(
    journal: await GroupHistoryJournal.open(
      file: File('${directory.path}/$name.journal'),
      key: vaultKey,
      groupId: 'group-acc',
    ),
    groupId: 'group-acc',
    localDeviceId: localDevice,
    trustedOwner: owner.profile(),
    lists: lists,
    beforeAppend: beforeAppend,
  );

  test('lists are saved before the record is appended, and a restart that '
      'lost them catches up instead of failing', () async {
    final fx = GroupFixture(groupId: 'group-acc');
    final alice = await TestDevice.create('alice', 'acc-alice');
    final carol = await TestDevice.create('carol', 'acc-carol');
    final bobAcc = await TestAccount.create('acc-bob');
    final bob1 = await TestDevice.create('bob1', 'acc-bob');
    final r1 = await fx.record(
      owner: alice,
      author: alice,
      deviceOnly: [carol],
    );
    final l1 = await bobAcc.list(1, [bob1]);
    final r2 = await fx.record(
      owner: alice,
      author: alice,
      parents: [r1],
      deviceOnly: [carol],
      accounts: [
        AccountSpec(bobAcc, l1, [bob1]),
      ],
    );
    // Alice holds everything.
    final aliceReplica = await open('alice', alice, 'alice', fx.lists);
    await aliceReplica.importMembership(r1.proof);
    await aliceReplica.importMembership(r2.proof);

    // Carol saves the lists before each append.
    final carolLists = PinnedListStore();
    var savedBeforeAppend = false;
    var journalHadRecord = true;
    late GroupHistoryJournal carolJournal;
    carolJournal = await GroupHistoryJournal.open(
      file: File('${directory.path}/carol.journal'),
      key: vaultKey,
      groupId: 'group-acc',
    );
    final carolReplica = await GroupHistoryReplica.restore(
      journal: carolJournal,
      groupId: 'group-acc',
      localDeviceId: 'carol',
      trustedOwner: alice.profile(),
      lists: carolLists,
      beforeAppend: () async {
        journalHadRecord =
            (await carolJournal.readMembershipPage(limit: 8)).length >= 2;
        savedBeforeAppend = carolLists.length > 0;
      },
    );
    await carolReplica.importMembership(r1.proof);
    carolLists.put(l1);
    expect(await carolReplica.importMembership(r2.proof), anything);
    expect(savedBeforeAppend, isTrue);
    expect(journalHadRecord, isFalse);
    await carolJournal.close();

    // The restart finds the record but not the list (the vault save was
    // lost): the replica is behind, not broken.
    final restarted = await open('carol', alice, 'carol', PinnedListStore());
    expect(restarted.behind, isTrue);
    expect(restarted.membership.current!.id, r1.id);
    // Nothing is signed while it is behind; a catch-up from a member fixes it.
    final pulled = await restarted.pullFrom(
      aliceReplica,
      carrierDeviceId: 'alice',
    );
    expect(pulled, greaterThanOrEqualTo(0));
    expect(restarted.behind, isFalse);
    expect(restarted.membership.current!.id, r2.id);
  });

  for (final boundary in ['list', 'save']) {
    test('M29 restart cancels stale invitation repair at $boundary', () async {
      final fx = GroupFixture(groupId: 'group-acc');
      final alice = await TestDevice.create('alice', 'acc-alice');
      final carol = await TestDevice.create('carol', 'acc-carol');
      final account = await TestAccount.create('acc-bob');
      final bob = await TestDevice.create('bob', account.id);
      final root = await fx.record(
        owner: alice,
        author: alice,
        deviceOnly: [carol],
      );
      final list = await account.list(1, [bob]);
      final grant = await fx.record(
        owner: alice,
        author: alice,
        parents: [root],
        deviceOnly: [carol],
        accounts: [
          AccountSpec(account, list, [bob]),
        ],
      );
      final source = await open('alice', alice, alice.id, fx.lists);
      addTearDown(source.journal.close);
      final target = await open('carol', alice, carol.id, fx.lists);
      for (final record in [root, grant]) {
        await source.importMembership(record.proof);
        await target.importMembership(record.proof);
      }
      await target.journal.close();

      var active = true;
      var interrupt = true;
      final local = PinnedListStore();
      final restarted = await open(
        'carol',
        alice,
        carol.id,
        local,
        beforeAppend: () async {
          if (interrupt && boundary == 'save') active = false;
        },
      );
      addTearDown(restarted.journal.close);
      final peer = _InvitationPeer(source)
        ..afterLists = () {
          if (interrupt && boundary == 'list') active = false;
        };

      Future<int> repair(String expected) => restarted.pullFrom(
        peer,
        carrierDeviceId: alice.id,
        invitation: (
          root: expected,
          check: () {
            if (!active) throw StateError('Canceled invitation');
          },
        ),
      );
      await expectLater(repair(grant.id), throwsFormatException);
      expect(peer.requests, 0);
      await expectLater(repair(root.id), throwsStateError);
      expect(peer.requests, 1);
      expect(local.length, boundary == 'list' ? 0 : 1);
      expect(restarted.behind, isTrue);
      expect(restarted.currentRecord!.id, root.id);

      interrupt = false;
      active = true;
      expect(await repair(root.id), 0);
      expect(peer.requests, boundary == 'list' ? 2 : 1);
      expect(restarted.behind, isFalse);
      expect(restarted.currentRecord!.id, grant.id);
      expect((await restarted.journal.readMembershipPage()).length, 2);
    });
  }

  test('the vault is saved only before a record that pins a list not saved '
      'yet', () async {
    final fx = GroupFixture(groupId: 'group-acc');
    final alice = await TestDevice.create('alice', 'acc-alice');
    final carol = await TestDevice.create('carol', 'acc-carol');
    final dave = await TestDevice.create('dave', 'acc-dave');
    final bobAcc = await TestAccount.create('acc-bob');
    final bob1 = await TestDevice.create('bob1', 'acc-bob');
    final bob2 = await TestDevice.create('bob2', 'acc-bob');
    final l1 = await bobAcc.list(1, [bob1]);
    final l2 = await bobAcc.list(2, [bob1, bob2]);
    final r1 = await fx.record(
      owner: alice,
      author: alice,
      deviceOnly: [carol],
    );
    final r2 = await fx.record(
      owner: alice,
      author: alice,
      parents: [r1],
      deviceOnly: [carol],
      accounts: [
        AccountSpec(bobAcc, l1, [bob1]),
      ],
    );
    // Same pinned list as r2: only a device-only member comes.
    final r3 = await fx.record(
      owner: alice,
      author: alice,
      parents: [r2],
      deviceOnly: [carol, dave],
      accounts: [
        AccountSpec(bobAcc, l1, [bob1]),
      ],
    );
    final r4 = await fx.record(
      owner: alice,
      author: alice,
      parents: [r3],
      deviceOnly: [carol, dave],
      accounts: [
        AccountSpec(bobAcc, l2, [bob1, bob2]),
      ],
    );
    final lists = PinnedListStore();
    for (final list in [l1, l2]) {
      lists.put(list);
    }
    var saves = 0;
    final replica = await open(
      'saves',
      alice,
      'alice',
      lists,
      // What the controller does: save the vault, then note the lists saved.
      beforeAppend: () async {
        saves++;
        lists.markSaved(lists.digests.toList());
      },
    );
    await replica.importMembership(r1.proof);
    expect(saves, 0, reason: 'no list pinned');
    await replica.importMembership(r2.proof);
    expect(saves, 1, reason: 'a new list');
    await replica.importMembership(r3.proof);
    expect(saves, 1, reason: 'the list is saved already');
    await replica.importMembership(r4.proof);
    // l2 was put before r2 and saved with l1: the store marks what it held.
    expect(saves, 1);
    // A list put after the last save needs one.
    final l3 = await bobAcc.list(3, [bob1, bob2]);
    lists.put(l3);
    final r5 = await fx.record(
      owner: alice,
      author: alice,
      parents: [r4],
      deviceOnly: [carol, dave],
      accounts: [
        AccountSpec(bobAcc, l3, [bob1, bob2]),
      ],
    );
    await replica.importMembership(r5.proof);
    expect(saves, 2);
  });
}

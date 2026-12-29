import 'dart:convert';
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

// Keep the signed, encrypted journal and expire the operation on a chosen
// read. The fixture's original vault still owns and closes the worker.
class _FileJournal extends Fake implements GroupHistoryJournal {
  _FileJournal(this.source);
  final GroupHistoryJournal source;
  final attempts = <String>[];
  void Function(int)? afterPage;

  @override
  Future<List<GroupHistoryEvent>> readMembershipPage({
    String? afterEventId,
    int limit = 32,
  }) => source.readMembershipPage(afterEventId: afterEventId, limit: limit);

  @override
  Future<GroupHistoryEvent?> authorHead(String author) =>
      source.authorHead(author);

  @override
  Future<GroupHistoryEvent?> sourceMessage(String author, String id) =>
      source.sourceMessage(author, id);

  @override
  Future<List<GroupHistoryEvent>> messageMutations(
    GroupHistoryEvent original,
  ) => source.messageMutations(original);

  @override
  Future<List<GroupHistoryEvent>> targetMutations(String target) =>
      source.targetMutations(target);

  @override
  Future<List<GroupHistoryEvent>> readPage({
    String? beforeEventId,
    int limit = 50,
  }) async {
    final page = await source.readPage(
      beforeEventId: beforeEventId,
      limit: limit,
    );
    afterPage?.call(limit);
    return page;
  }

  @override
  Future<bool> append(GroupHistoryEvent event) {
    attempts.add(event.eventId);
    return source.append(event);
  }
}

class _FileVault extends Fake implements VaultStore {
  _FileVault(this.journal);
  final _FileJournal journal;

  @override
  Future<GroupHistoryJournal> openGroupHistory(String groupId) async => journal;

  @override
  Future<void> closeGroupHistory() async {}
}

// Count the real checks, including failures. Unexpected calls fail in Fake.
class _CountedEvent extends Fake implements GroupHistoryEvent {
  _CountedEvent(this.event);

  final GroupHistoryEvent event;
  int checks = 0;
  @override
  String get eventId => event.eventId;
  @override
  String get membershipId => event.membershipId;
  @override
  String get authorAccountId => event.authorAccountId;
  @override
  String get authorDeviceId => event.authorDeviceId;
  @override
  GroupEventKind get kind => event.kind;
  @override
  int get sequence => event.sequence;

  @override
  Future<bool> verify({
    required String expectedGroupId,
    required String expectedAccountId,
    required String expectedDeviceId,
    required String expectedSigningKeyBase64,
  }) {
    checks++;
    return event.verify(
      expectedGroupId: expectedGroupId,
      expectedAccountId: expectedAccountId,
      expectedDeviceId: expectedDeviceId,
      expectedSigningKeyBase64: expectedSigningKeyBase64,
    );
  }
}

// Let a real, signed list arrive between the two independent checks.
class _History extends GroupMembershipHistory {
  _History({
    required super.groupId,
    required super.trustedOwner,
    required super.lists,
    required super.view,
  });

  void Function()? afterCarrier;
  @override
  Future<bool> canReceive(
    GroupHistoryEvent event, {
    required String recipientDeviceId,
  }) async {
    final allowed = await super.canReceive(
      event,
      recipientDeviceId: recipientDeviceId,
    );
    if (allowed) {
      final callback = afterCarrier;
      afterCarrier = null;
      callback?.call();
    }
    return allowed;
  }
}

class _View extends DeviceListView {
  _View({required super.groupId});
  void Function()? onCheck;
  @override
  AccountFacts factsFor(GroupAccountMember entry) {
    onCheck?.call();
    return super.factsFor(entry);
  }
}

void main() {
  late GroupFixture fx;
  late TestDevice alice, carol;
  late _View view;
  late GroupMembershipRecord root, joined;
  late void Function() revoke;
  setUp(() async {
    fx = GroupFixture();
    alice = await TestDevice.create('alice', 'acc-alice');
    carol = await TestDevice.create('carol', 'acc-carol');
    final bob = await TestDevice.create('bob', 'acc-bob');
    final phone = await TestDevice.create('phone', 'acc-bob');
    final account = await TestAccount.create('acc-bob');
    final first = await account.list(1, [bob, phone]);
    final second = await account.list(2, [phone], revoked: ['bob']);
    final key = account.keys.publicKeyBase64;
    view = _View(groupId: fx.groupId)..offerVerified(first, accountKey: key);
    revoke = () => expect(view.offerVerified(second, accountKey: key), isTrue);
    root = await fx.record(owner: alice, author: alice, deviceOnly: [carol]);
    joined = await fx.record(
      owner: alice,
      author: alice,
      parents: [root],
      deviceOnly: [carol],
      accounts: [
        AccountSpec(account, first, [bob]),
      ],
    );
  });

  for (final role in ['carrier', 'recipient']) {
    test('a revoked $role stops forwarding between checks', () async {
      final history = _History(
        groupId: fx.groupId,
        trustedOwner: alice.profile(),
        lists: fx.lists,
        view: view,
      );
      await history.import(root);
      await history.import(joined);
      final event = await fx.message(joined, carol);
      Future<bool> forward() => history.canForward(
        event,
        carrierDeviceId: role == 'carrier' ? 'bob' : 'alice',
        recipientDeviceId: role == 'carrier' ? 'alice' : 'bob',
      );
      expect(await forward(), isTrue);
      history.afterCarrier = revoke;
      expect(await forward(), isFalse);
      expect(history.afterCarrier, isNull);
      expect(await forward(), isFalse);
      expect(
        await history.canReceive(event, recipientDeviceId: 'alice'),
        isTrue,
      );
    });
  }

  group('pending file handoff', () {
    late GroupHistoryCoordinator coordinator;
    late GroupRecord groupRecord;
    late IdentityRecord me;
    late DeviceListView liveView;
    late GroupHistoryEvent attachment;

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp(
        'group-file-authority-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final vault = VaultStore(
        vaultFileProvider: () async => File('${dir.path}/vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${dir.path}/key'),
        ),
      );
      me = IdentityRecord(
        accountId: alice.accountId,
        deviceId: alice.id,
        displayName: alice.id,
        bio: '',
        pairingNonce: '',
        pairingEpochMs: 0,
        publicKeyBase64: alice.encryptionPublicKey,
        privateKeyBase64: '',
        signingPublicKeyBase64: alice.signingPublicKey,
        signingPrivateKeyBase64: alice.signingPrivateKey,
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
      groupRecord = joined.group;
      liveView = view;
      final journal = await vault.openGroupHistory(fx.groupId);
      await journal.append(root.proof);
      await journal.append(joined.proof);
      attachment = await fx.sign(
        author: carol,
        membershipId: joined.id,
        kind: GroupEventKind.attachment,
        payload: GroupFileManifest(
          fileName: 'photo.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 1,
          fileHash: 'a' * 64,
          pieceHashes: ['a' * 64],
        ).toPayload(),
      );
      await journal.append(attachment);
      coordinator = GroupHistoryCoordinator(
        vault: vault,
        identity: () => me,
        group: (_) => groupRecord,
        lists: fx.lists,
        viewFor: (_) => liveView,
        send: (_, _, _) async => fail('Unexpected network'),
        onMessage: (_, _) => fail('Unexpected projection'),
        retainedMessages: (_) => const [],
      );
      addTearDown(coordinator.close);
    });

    test(
      'file publication expires before signing or reusing a scheduled event',
      () async {
        final journal = _FileJournal(
          await coordinator.vault.openGroupHistory(fx.groupId),
        );
        final guarded = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, _) => fail('Unexpected projection'),
          retainedMessages: (_) => const [],
        );
        addTearDown(guarded.close);
        var active = true;
        Future<GroupHistoryEvent> publish() => guarded.publishFile(
          groupRecord,
          GroupFileManifest.fromEvent(attachment),
          scheduledOperationId: 'scheduled',
          current: () => active,
        );

        journal.afterPage = (limit) {
          if (limit == 1) active = false;
        };
        await expectLater(publish(), throwsStateError);
        expect(active, isFalse);
        expect(journal.attempts, isEmpty);
        active = true;
        journal.afterPage = null;
        final sent = await publish();
        expect(journal.attempts, [sent.eventId]);

        journal.afterPage = (limit) {
          if (limit == 128) active = false;
        };
        await expectLater(publish(), throwsStateError);
        expect(active, isFalse);
        active = true;
        journal.afterPage = null;
        expect((await publish()).eventId, sent.eventId);
        expect(journal.attempts, [sent.eventId]);
      },
    );

    ChatMessage outgoing() => ChatMessage(
      id: 'queued-message',
      conversationId: fx.groupId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: fx.groupId,
      body: 'one signed copy',
      outbound: true,
      state: DeliveryState.pending,
      createdAt: fixtureEpoch,
    );

    test('text publication cannot cross a queued membership change', () async {
      final next = groupRecord.copyWith(
        membershipVersion: groupRecord.membershipVersion + 1,
        title: 'Updated',
      );
      final message = outgoing();
      final stale = coordinator.recordOutgoing(groupRecord, message);
      final checked = expectLater(stale, throwsStateError);
      final head = await coordinator.prepareMembership(next);
      await checked;
      final journal = await coordinator.vault.openGroupHistory(fx.groupId);
      expect(await journal.sourceMessage(me.deviceId, message.id), isNull);
      groupRecord = next;
      final retry = await coordinator.recordOutgoing(groupRecord, message);
      expect(retry!.membershipId, head!.eventId);
      final again = await coordinator.recordOutgoing(groupRecord, message);
      expect(again!.eventId, retry.eventId);
      expect((await journal.authorHead(me.deviceId))!.eventId, retry.eventId);
    });

    test(
      'text publication checks the live device view before signing',
      () async {
        final journal = _FileJournal(
          await coordinator.vault.openGroupHistory(fx.groupId),
        );
        final guarded = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, _) => fail('Unexpected projection'),
          retainedMessages: (_) => const [],
        );
        addTearDown(guarded.close);
        journal.afterPage = (limit) {
          if (limit == 1) liveView = _View(groupId: fx.groupId);
        };
        final message = outgoing();
        await expectLater(
          guarded.recordOutgoing(groupRecord, message),
          throwsStateError,
        );
        expect(liveView, isNot(same(view)));
        expect(journal.attempts, isEmpty);
        expect(await journal.sourceMessage(me.deviceId, message.id), isNull);
      },
    );

    for (final change in ['edit', 'delete', 'reaction']) {
      test('a queued $change expires if the member view changes', () async {
        final message = outgoing();
        final event = await coordinator.recordOutgoing(groupRecord, message);
        final journal = _FileJournal(
          await coordinator.vault.openGroupHistory(fx.groupId),
        );
        final guarded = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, _) => fail('Unexpected projection'),
          retainedMessages: (_) => const [],
        );
        addTearDown(guarded.close);
        journal.afterPage = (limit) {
          if (limit == 1) liveView = _View(groupId: fx.groupId);
        };
        final attempt = change == 'reaction'
            ? guarded.toggleReaction(groupRecord, message, emoji: '👍')
            : guarded.mutateMessage(
                groupRecord,
                message,
                delete: change == 'delete',
                body: 'updated',
              );
        await expectLater(attempt, throwsStateError);
        expect(liveView, isNot(same(view)));
        expect(journal.attempts, isEmpty);
        expect(
          (await journal.authorHead(me.deviceId))!.eventId,
          event!.eventId,
        );
      });
    }

    test(
      'a stale message cannot receive a reaction after signed deletion',
      () async {
        final message = outgoing();
        await coordinator.recordOutgoing(groupRecord, message);
        final writer = GroupHistoryCoordinator(
          vault: coordinator.vault,
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, _) {},
          retainedMessages: (_) => const [],
        );
        addTearDown(writer.close);
        await writer.mutateMessage(groupRecord, message, delete: true);
        final journal = await writer.vault.openGroupHistory(fx.groupId);
        final deletion = await journal.authorHead(me.deviceId);
        expect(deletion!.kind, GroupEventKind.deletion);
        await expectLater(
          writer.toggleReaction(groupRecord, message, emoji: '👍'),
          throwsStateError,
        );
        expect(
          (await journal.authorHead(me.deviceId))!.eventId,
          deletion.eventId,
        );
      },
    );

    test('file publication cannot cross a queued membership change', () async {
      final manifest = GroupFileManifest.fromEvent(attachment);
      final next = groupRecord.copyWith(
        membershipVersion: groupRecord.membershipVersion + 1,
        title: 'Updated',
      );
      final stale = coordinator.publishFile(
        groupRecord,
        manifest,
        current: () => true,
      );
      final checked = expectLater(stale, throwsStateError);
      // The proof advances between preparing and signing the file. The
      // local projection still sees the group the sender originally chose.
      final head = await coordinator.prepareMembership(next);
      await checked;
      final journal = await coordinator.vault.openGroupHistory(fx.groupId);
      expect((await journal.authorHead(me.deviceId))!.eventId, head!.eventId);
      groupRecord = next;
      final retry = await coordinator.publishFile(groupRecord, manifest);
      expect(retry.membershipId, head.eventId);
    });

    test(
      'file publication rechecks after asynchronous replica admission',
      () async {
        final journal = await coordinator.vault.openGroupHistory(fx.groupId);
        final imported = <String>[];
        final replica = await GroupHistoryReplica.restore(
          journal: journal,
          groupId: fx.groupId,
          localDeviceId: me.deviceId,
          trustedOwner: alice.profile(),
          lists: fx.lists,
          view: view,
          onImported: (event) => imported.add(event.eventId),
        );
        final event = await fx.message(joined, carol);
        final counted = _CountedEvent(event);
        await expectLater(
          replica.importEvent(
            counted,
            carrierDeviceId: carol.id,
            validatePublication: () {
              expect(counted.checks, greaterThan(0));
              throw StateError('The sender retired during verification.');
            },
          ),
          throwsStateError,
        );
        expect(imported, isEmpty);
        expect(await journal.readEvents([event.eventId]), isEmpty);
        expect(
          await replica.importEvent(event, carrierDeviceId: carol.id),
          isTrue,
        );
        expect(imported, [event.eventId]);
      },
    );

    test('each forward verifies the signed attachment exactly once', () async {
      final history = GroupMembershipHistory(
        groupId: fx.groupId,
        trustedOwner: alice.profile(),
        lists: fx.lists,
        view: view,
      );
      await history.import(root);
      await history.import(joined);
      Future<bool> forward(GroupHistoryEvent event) => history.canForward(
        event,
        carrierDeviceId: 'alice',
        recipientDeviceId: 'bob',
      );

      final counted = _CountedEvent(attachment);
      expect(await forward(counted), isTrue);
      expect(counted.checks, 1);
      expect(await forward(counted), isTrue);
      expect(counted.checks, 2);

      final other = await fx.message(joined, carol);
      final wrong = GroupHistoryEvent.decode(
        jsonEncode({
          ...attachment.toJson(),
          'signatureBase64': other.signatureBase64,
        }),
      );
      expect(wrong.eventId, attachment.eventId);
      expect(await forward(wrong), isFalse);
    });

    Future<bool Function()> admit() async {
      final access = await coordinator.authorizeFile(
        fx.groupId,
        attachment.eventId,
        'bob',
      );
      expect(access!.event.eventId, attachment.eventId);
      expect(access.manifest.fileName, 'photo.bin');
      expect(access.current(), isTrue);
      return access.current;
    }

    test('a signed revocation expires the wait without a new head', () async {
      final current = await admit();
      revoke();
      expect(current(), isFalse);
      expect(
        await coordinator.fileEventForPeer(
          fx.groupId,
          attachment.eventId,
          'bob',
        ),
        isNull,
      );
      expect(
        await coordinator.fileForPeer(fx.groupId, attachment.eventId, 'carol'),
        isNotNull,
      );
    });

    test('a signed head change precedes local group projection', () async {
      final current = await admit();
      final next = groupRecord.copyWith(
        membershipVersion: groupRecord.membershipVersion + 1,
        title: 'Updated',
      );
      await coordinator.prepareMembership(next);
      expect(current(), isFalse);
      groupRecord = next;
      await admit();
    });

    test(
      'a new account view cannot reuse a replica from the old view',
      () async {
        final current = await admit();
        liveView = DeviceListView(groupId: fx.groupId);
        expect(current(), isFalse);
        expect(
          await coordinator.fileForPeer(fx.groupId, attachment.eventId, 'bob'),
          isNull,
        );
      },
    );

    test('local removal or coordinator close stops a handoff', () async {
      final current = await admit();
      groupRecord = groupRecord.copyWith(localRemovedAt: fixtureEpoch);
      expect(current(), isFalse);
      groupRecord = joined.group;
      final fresh = await admit();
      await coordinator.close();
      expect(fresh(), isFalse);
    });
  });

  for (final inventory in [false, true]) {
    test(
      'revocation after the first row retires a history ${inventory ? "inventory" : "data"} page',
      () async {
        final dir = await Directory.systemTemp.createTemp('group-authority-');
        addTearDown(() => dir.delete(recursive: true));
        final journal = await GroupHistoryJournal.open(
          file: File('${dir.path}/test.journal'),
          key: List.generate(32, (i) => i),
          groupId: fx.groupId,
        );
        addTearDown(journal.close);
        final replica = await GroupHistoryReplica.restore(
          journal: journal,
          groupId: fx.groupId,
          localDeviceId: 'alice',
          trustedOwner: alice.profile(),
          lists: fx.lists,
          view: view,
        );
        await replica.importMembership(root.proof);
        await replica.importMembership(joined.proof);
        expect(replica.membership.view, same(view));
        final ids = <String>[];
        Future<void> append() async {
          final message = await fx.message(joined, carol);
          await replica.importEvent(message, carrierDeviceId: 'carol');
          ids.add(message.eventId);
        }

        Future<List<String>> page([String requester = 'bob']) async {
          if (inventory) {
            final result = await replica.inventory(
              requester,
              cursor: const GroupSyncCursor(
                authorDeviceId: 'carol',
                afterSequence: 0,
              ),
            );
            return result.entries.map((e) => e.eventId).toList();
          }
          return (await replica.events(
            requester,
            ids,
          )).map((e) => e.eventId).toList();
        }

        // Count the requester's checks for one row, then withdraw its
        // certificate during the next row of a two-row request.
        await append();
        var checks = 0;
        view.onCheck = () => checks++;
        expect(await page(), ids);
        view.onCheck = null;
        expect(checks, greaterThan(0));
        await append();
        expect(await page(), ids);
        var revoked = false;
        view.onCheck = () {
          if (checks-- == 0) {
            view.onCheck = null;
            revoke();
            revoked = true;
          }
        };
        await expectLater(page(), throwsStateError);
        expect(revoked, isTrue);
        await expectLater(page(), throwsStateError);
        expect(await page('carol'), ids);
      },
    );
  }
}

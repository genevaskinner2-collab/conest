import 'dart:convert';
import 'dart:io';

import 'package:conest/src/group_account_member.dart';
import 'package:conest/src/group_accounts.dart';
import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_file_service.dart';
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
  int eventReads = 0;
  String? returnEventId;
  int? readLimit;
  final eventPageSizes = <int>[];

  @override
  Future<bool> hasMutations() => source.hasMutations();

  @override
  Future<List<String>> mutatedSourceIds(List<(String, String)> sources) =>
      source.mutatedSourceIds(sources);

  void Function()? afterEvents;

  @override
  Future<List<String>> searchIds(String query, {int limit = 50}) =>
      source.searchIds(query, limit: limit);

  @override
  Future<List<GroupHistoryEvent>> readEvents(List<String> ids) async {
    eventReads++;
    eventPageSizes.add(ids.length);
    final events = await source.readEvents(
      returnEventId == null
          ? ids.take(readLimit ?? ids.length).toList()
          : [returnEventId!],
    );
    afterEvents?.call();
    return events;
  }

  void Function()? afterScheduledLookup;
  @override
  Future<GroupHistoryEvent?> scheduledAttachment(
    String author,
    String operationId,
  ) async {
    final result = await source.scheduledAttachment(author, operationId);
    afterScheduledLookup?.call();
    return result;
  }

  void Function(int)? afterPage;
  final conversations = <String?>[];
  int? conversationLimit;

  @override
  Future<({List<GroupHistoryEvent> events, String? next})>
  readConversationPage({String? beforeEventId, int limit = 50}) async {
    conversations.add(beforeEventId);
    final page = await source.readConversationPage(
      beforeEventId: beforeEventId,
      limit: conversationLimit ?? limit,
    );
    afterPage?.call(limit);
    return page;
  }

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

  int? mutationLimit;
  void Function()? afterMutationPage;

  @override
  Future<({List<GroupHistoryEvent> events, String? next})> readMutationPage(
    String target, {
    GroupHistoryEvent? author,
    String? afterEventId,
    int limit = 32,
  }) async {
    final page = await source.readMutationPage(
      target,
      author: author,
      afterEventId: afterEventId,
      limit: mutationLimit ?? limit,
    );
    afterMutationPage?.call();
    return page;
  }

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

        journal.afterScheduledLookup = () => active = false;
        await expectLater(publish(), throwsStateError);
        expect(active, isFalse);
        active = true;
        journal.afterScheduledLookup = null;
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

    Future<ChatMessage> queuedText() async {
      final original = outgoing();
      final event = (await coordinator.recordOutgoing(groupRecord, original))!;
      return original.copyWith(
        groupHistoryAuthorDeviceId: event.authorDeviceId,
        groupHistoryEventId: event.eventId,
        groupHistorySequence: event.sequence,
        groupHistoryLamport: event.lamport,
      );
    }

    Future<bool Function()?> delivery(ChatMessage row, [String peer = 'bob']) =>
        coordinator.authorizeTextDelivery(groupRecord, row, peer);

    test(
      'M29 signed text and files bind the actual peer through journal reads',
      () async {
        final queued = await queuedText();
        final profile = groupRecord.memberProfileFor('bob')!;
        final original = ContactRecord(
          accountId: profile.accountId,
          deviceId: profile.deviceId,
          alias: profile.displayName,
          displayName: profile.displayName,
          bio: '',
          relayCapable: false,
          publicKeyBase64: profile.publicKeyBase64,
          signingPublicKeyBase64: profile.signingPublicKeyBase64,
          irohEndpointId: profile.irohEndpointId,
          routeHints: const [],
          safetyNumber: 'test',
          trustedAt: fixtureEpoch,
        );
        ContactRecord? peer = original;
        final journal = _FileJournal(
          await coordinator.vault.openGroupHistory(fx.groupId),
        );
        final guarded = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          contactFor: (_, id) => id == 'bob' ? peer : null,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, _) => fail('Unexpected projection'),
          retainedMessages: (_) => const [],
        );
        addTearDown(guarded.close);
        Future<bool Function()?> text() =>
            guarded.authorizeTextDelivery(groupRecord, queued, 'bob');
        Future<bool Function()?> file() async => (await guarded.authorizeFile(
          fx.groupId,
          attachment.eventId,
          'bob',
          requireLocal: true,
        ))?.current;

        final textCurrent = (await text())!;
        final fileCurrent = (await file())!;
        peer = original.copyWith(displayName: 'Renamed');
        expect(textCurrent(), isTrue);
        expect(fileCurrent(), isTrue);
        final other = original.copyWith(
          publicKeyBase64: carol.encryptionPublicKey,
        );
        final changed = original.copyWith(
          signingPublicKeyBase64: carol.signingPublicKey,
        );
        final differentEndpoint = original.copyWith(irohEndpointId: carol.iroh);
        for (final replacement in [other, changed, differentEndpoint, null]) {
          peer = replacement;
          expect(textCurrent(), isFalse);
          expect(fileCurrent(), isFalse);
          final reads = journal.eventReads;
          expect(await text(), isNull);
          expect(await file(), isNull);
          expect(journal.eventReads, reads);
        }

        for (final check in [text, file]) {
          peer = original;
          journal.afterEvents = () => peer = other;
          expect(await check(), isNull);
          expect(peer, same(other));
          journal.afterEvents = null;
          peer = original;
          expect((await check())!(), isTrue);
        }
        revoke();
        expect(await text(), isNull);
        expect(await file(), isNull);
      },
    );

    test(
      'M29 text retries require the original signed delivery grant',
      () async {
        final queued = await queuedText();
        final before = (await delivery(queued))!;
        expect(before(), isTrue);
        final updated = groupRecord.copyWith(
          title: 'Updated',
          membershipVersion: groupRecord.membershipVersion + 1,
        );
        await coordinator.prepareMembership(updated);
        expect(before(), isFalse);
        expect(await delivery(queued), isNull);
        groupRecord = updated;
        final renewed = (await delivery(queued))!;
        expect(renewed(), isTrue);

        final removed = root.group.copyWith(
          membershipVersion: groupRecord.membershipVersion + 1,
        );
        await coordinator.prepareMembership(removed);
        groupRecord = removed;
        expect(renewed(), isFalse);
        expect(await delivery(queued), isNull);
        final restored = joined.group.copyWith(
          membershipVersion: groupRecord.membershipVersion + 1,
        );
        await coordinator.prepareMembership(
          restored,
          visibility: GroupHistoryVisibility.allRetained,
        );
        groupRecord = restored;
        expect(await delivery(queued), isNull);
        expect((await delivery(queued, carol.id))!(), isTrue);
      },
    );

    test('M29 a missing signed text cannot become an unsigned retry', () async {
      final queued = await queuedText();
      final signed = (await delivery(queued))!;
      final legacy = (await delivery(outgoing()))!;
      expect(signed(), isTrue);
      expect(legacy(), isTrue);
      for (final row in [
        queued.copyWith(groupHistoryEventId: '0' * 64),
        queued.copyWith(groupHistoryEventId: attachment.eventId),
        queued.copyWith(groupHistoryClaimed: true),
        queued.copyWith(groupHistorySequence: 900),
        outgoing().copyWith(groupHistoryLamport: 900),
      ]) {
        expect(await delivery(row), isNull);
      }
      revoke();
      expect(signed(), isFalse);
      expect(legacy(), isFalse);
      expect(await delivery(queued), isNull);
      expect(await delivery(outgoing()), isNull);
      expect((await delivery(queued, carol.id))!(), isTrue);
    });

    test(
      'M29 concurrent text retries share only the in-flight proof',
      () async {
        final queued = await queuedText();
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
        Future<bool Function()?> check(String peer, ChatMessage row) =>
            guarded.authorizeTextDelivery(groupRecord, row, peer);

        // Warm only the restored membership. No unsigned copy reads an event.
        expect((await check('bob', outgoing()))!(), isTrue);
        expect(journal.eventReads, 0);
        final batch = await Future.wait([
          check('bob', queued),
          check(carol.id, queued),
          check(carol.id, queued.copyWith(groupHistorySequence: 900)),
        ]);
        expect(batch[0]!(), isTrue);
        expect(batch[1]!(), isTrue);
        expect(batch[2], isNull);
        expect(journal.eventReads, 1);

        journal.afterEvents = revoke;
        expect(
          await Future.wait([check('bob', queued), check(carol.id, queued)]),
          [null, null],
        );
        expect(journal.eventReads, 2);
        expect(batch[0]!(), isFalse);
        expect(batch[1]!(), isFalse);
        journal.afterEvents = null;
        expect(await check('bob', queued), isNull);
        expect((await check(carol.id, queued))!(), isTrue);
        expect(journal.eventReads, 3);
      },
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
      'M29 mutation pages keep later deletion and stop on a changed view',
      () async {
        final message = outgoing();
        await coordinator.recordOutgoing(groupRecord, message);
        final journal = _FileJournal(
          await coordinator.vault.openGroupHistory(fx.groupId),
        )..mutationLimit = 1;
        final shown = <String>[];
        final restored = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, row) => shown.add(row.deleted ? 'deleted' : row.body),
          retainedMessages: (_) => const [],
        );
        addTearDown(restored.close);
        await restored.mutateMessage(
          groupRecord,
          message,
          delete: false,
          body: 'revised',
        );
        await restored.mutateMessage(groupRecord, message, delete: true);
        shown.clear();
        var reads = 0;
        journal.afterMutationPage = () => reads++;
        await restored.searchAndProject(fx.groupId, 'revised');
        expect(reads, 2);
        expect(shown, ['deleted']);
        await expectLater(
          restored.toggleReaction(groupRecord, message, emoji: '👍'),
          throwsStateError,
        );
        expect(reads, 4);
        expect(journal.attempts, hasLength(2));
        shown.clear();
        journal.afterMutationPage = () {
          reads++;
          liveView = _View(groupId: fx.groupId);
        };
        await restored.searchAndProject(fx.groupId, 'revised');
        expect(reads, 5);
        expect(shown, isEmpty);
      },
    );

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

    test(
      'M53 concurrent file reads share one proof but keep separate grants',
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
        Future<bool Function()?> check(String peer, {String? id}) async {
          final access = await guarded.authorizeFile(
            fx.groupId,
            id ?? attachment.eventId,
            peer,
            requireLocal: true,
          );
          return access?.current;
        }

        expect((await check(me.deviceId))!(), isTrue);
        expect(journal.eventReads, 1);
        final active = await Future.wait([check('bob'), check(carol.id)]);
        expect(active[0]!(), isTrue);
        expect(active[1]!(), isTrue);
        expect(journal.eventReads, 2);

        // Even a valid, signed attachment cannot grant another request.
        journal.returnEventId = attachment.eventId;
        expect(await check(carol.id, id: '0' * 64), isNull);
        journal.returnEventId = null;
        journal.afterEvents = revoke;
        expect(await Future.wait([check('bob'), check(carol.id)]), [
          null,
          null,
        ]);
        expect(journal.eventReads, 4);
        expect(active[0]!(), isFalse);
        expect(active[1]!(), isFalse);

        journal.afterEvents = null;
        final fresh = await Future.wait([check('bob'), check(carol.id)]);
        expect(fresh[0], isNull);
        expect(fresh[1]!(), isTrue);
        expect(journal.eventReads, 5);

        final root = await Directory.systemTemp.createTemp('group-read-');
        addTearDown(() => root.delete(recursive: true));
        final issued = <String?>[];
        final service = GroupFileService(
          root: root,
          authorizeEvent: (_) async =>
              (await check(me.deviceId))?.call() == true,
          authorizePeer: (_, peer) async => (await check(peer))?.call() == true,
          authorizeRecipient: (_, peer) {
            issued.add(peer);
            return check(peer ?? me.deviceId);
          },
          receiveAllowed: (_, _, _) => false,
          loadPreferences: (event) async => GroupFilePreference(
            groupId: event.groupId,
            eventId: event.eventId,
          ),
          savePreferences: (_, _) async => fail('Unexpected settings'),
          sendEncrypted: (_, _, _, _) async => fail('Unexpected network'),
          cancelAndDrain: (_, _, _) async {},
        );
        addTearDown(service.close);
        final session = await service.register(attachment);
        expect(journal.eventReads, 6);
        await session.provider.availability('bob');
        expect(issued, isEmpty);
        expect(journal.eventReads, 7);
        await session.provider.availability(carol.id);
        expect(issued, [carol.id]);
        expect(journal.eventReads, 9);
      },
    );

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

    test(
      'M29 loading older rows starts behind the restored conversation page',
      () async {
        final journal = _FileJournal(
          await coordinator.vault.openGroupHistory(fx.groupId),
        )..conversationLimit = 1;
        final latest = await fx.sign(
          author: carol,
          membershipId: joined.id,
          kind: GroupEventKind.message,
          payload: {
            'messageId': 'after-file',
            'body': 'catch up',
            'createdAt': fixtureEpoch.toIso8601String(),
          },
        );
        await journal.source.append(latest);
        final shown = <String>[];
        final restored = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, projection) => shown.add(projection.original.eventId),
          onAttachment: (_, event, _) => shown.add(event.eventId),
          retainedMessages: (_) => const [],
        );
        addTearDown(restored.close);
        await restored.restoreCurrentProjection(fx.groupId);
        expect(shown, [latest.eventId]);
        expect(await restored.projectOlderPage(fx.groupId), isNull);
        expect(shown, [latest.eventId, attachment.eventId]);
        expect(journal.conversations, [null, latest.eventId]);
      },
    );

    test(
      'M29 local restore repairs retained edits beyond a short head exactly once',
      () async {
        final journal =
            _FileJournal(await coordinator.vault.openGroupHistory(fx.groupId))
              ..readLimit = 2
              ..conversationLimit = 1;
        final retained = <ChatMessage>[];
        for (var i = 0; i < 4; i++) {
          final row = await fx.sign(
            author: carol,
            membershipId: joined.id,
            kind: GroupEventKind.message,
            payload: {
              'messageId': 'original-$i',
              'body': 'old',
              'createdAt': fixtureEpoch.toIso8601String(),
            },
          );
          await journal.source.append(row);
          retained.add(
            ChatMessage(
              id: 'original-$i',
              conversationId: fx.groupId,
              senderDeviceId: carol.id,
              recipientDeviceId: fx.groupId,
              body: 'old',
              outbound: false,
              state: DeliveryState.delivered,
              createdAt: fixtureEpoch,
            ),
          );
          await journal.source.append(
            await fx.sign(
              author: carol,
              membershipId: joined.id,
              kind: i == 2 ? GroupEventKind.deletion : GroupEventKind.edit,
              payload: {
                if (i != 2) 'body': 'edited-$i',
                'changedAt': fixtureEpoch.toUtc().toIso8601String(),
                'targetEventId': row.eventId,
              },
            ),
          );
        }
        final shown = <String>[];
        final restored = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, row) => shown.add(row.deleted ? 'deleted' : row.body),
          retainedMessages: (_) => retained,
        );
        addTearDown(restored.close);
        await restored.restoreCurrentProjection(fx.groupId);
        expect(shown, ['edited-3', 'edited-0', 'edited-1', 'deleted']);
        expect(journal.eventPageSizes, [3, 1]);
        shown.clear();
        journal.afterEvents = () => liveView = _View(groupId: fx.groupId);
        await restored.restoreCurrentProjection(fx.groupId);
        expect(shown, ['edited-3']);
        expect(journal.eventPageSizes, [3, 1, 3]);
      },
    );

    test(
      'M29 reconnect retires a pull before its first network request',
      () async {
        final connection = coordinator.connectionRevision;
        final old = coordinator.synchronize(fx.groupId, carol.id);
        coordinator.onConnectivityChanged();
        expect(coordinator.connectionRevision, isNot(same(connection)));
        await expectLater(old, throwsStateError);
        expect(coordinator.activePull(fx.groupId, carol.id), isNull);
        final journal = await coordinator.vault.openGroupHistory(fx.groupId);
        expect(await journal.syncProgress(carol.id), isEmpty);
      },
    );

    test(
      'M29 interruption displays the durable page and resumes at its successor',
      () async {
        final row = await fx.sign(
          author: carol,
          membershipId: joined.id,
          kind: GroupEventKind.message,
          payload: {
            'messageId': 'before-link-loss',
            'body': 'retained',
            'createdAt': fixtureEpoch.toIso8601String(),
          },
        );
        final shown = <String>[];
        final operations = <String>[];
        final cursors = <Object?>[];
        final lost = StateError('Link dropped');
        final position = {
          'authorDeviceId': carol.id,
          'afterSequence': row.sequence,
        };
        late final GroupHistoryCoordinator restored;
        restored = GroupHistoryCoordinator(
          vault: coordinator.vault,
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (id, peer, request) async {
            final operation = request['operation'] as String;
            operations.add(operation);
            final Map<String, Object?> response;
            if (operation == 'memberships') {
              response = {'events': []};
            } else if (operation == 'inventory') {
              final args = request['payload'] as Map<String, Object?>;
              cursors.add(args['cursor']);
              if (cursors.length == 2) throw lost;
              response = cursors.length == 1
                  ? {
                      'entries': [
                        {
                          'eventId': row.eventId,
                          'authorDeviceId': carol.id,
                          'sequence': row.sequence,
                        },
                      ],
                      'next': position,
                    }
                  : {'entries': [], 'next': null};
            } else if (operation == 'events') {
              response = {
                'events': [row.toJson()],
              };
            } else {
              fail('Unexpected operation $operation');
            }
            await restored.handle(id, peer, {
              ...request,
              'type': 'response',
              'payload': response,
            });
          },
          onMessage: (_, projection) => shown.add(projection.original.eventId),
          retainedMessages: (_) => const [],
        );
        addTearDown(restored.close);
        await expectLater(
          restored.synchronize(fx.groupId, carol.id),
          throwsA(same(lost)),
        );
        expect(shown, [row.eventId]);
        expect(cursors, [null, position]);
        final revision = restored.pageRevision(fx.groupId);
        expect(revision, isNotNull);
        restored.onConnectivityChanged();
        expect(await restored.synchronize(fx.groupId, carol.id), 0);
        expect(cursors, [null, position, position]);
        expect(operations.where((name) => name == 'events'), hasLength(1));
        expect(restored.pageRevision(fx.groupId), same(revision));
      },
    );

    test(
      'M29 a group notice repairs an interior gap below a retained head',
      () async {
        final journal = await coordinator.vault.openGroupHistory(fx.groupId);
        final middle = await fx.message(joined, carol);
        final newest = await fx.message(joined, carol);
        await journal.append(newest);
        final heads = await coordinator.authorHeads(fx.groupId, [
          carol.id,
          'unknown',
        ]);
        expect(heads, {carol.id: newest.sequence});
        expect(await coordinator.hasNewerThanHeld(fx.groupId, heads), isTrue);
        await journal.append(middle);
        expect(await coordinator.hasNewerThanHeld(fx.groupId, heads), isFalse);
        expect(
          await coordinator.hasNewerThanHeld(fx.groupId, {
            carol.id: newest.sequence + 1,
          }),
          isTrue,
        );
        expect(
          await coordinator.hasNewerThanHeld(fx.groupId, {carol.id: 0}),
          isTrue,
        );
      },
    );

    test(
      'M29 group search resumes short reads and retires a superseded query',
      () async {
        final journal = _FileJournal(
          await coordinator.vault.openGroupHistory(fx.groupId),
        )..readLimit = 1;
        final rows = <GroupHistoryEvent>[];
        for (var i = 1; i <= 3; i++) {
          final message = await fx.sign(
            author: carol,
            membershipId: joined.id,
            kind: GroupEventKind.message,
            payload: {
              'body': 'meeting place $i',
              'messageId': 'meeting-$i',
              'createdAt': fixtureEpoch.toIso8601String(),
            },
          );
          await journal.source.append(message);
          rows.add(message);
        }
        final shown = <String>[];
        final restored = GroupHistoryCoordinator(
          vault: _FileVault(journal),
          identity: () => me,
          group: (_) => groupRecord,
          lists: fx.lists,
          viewFor: (_) => liveView,
          send: (_, _, _) async => fail('Unexpected network'),
          onMessage: (_, projection) => shown.add(projection.original.eventId),
          onAttachment: (_, event, _) => shown.add(event.eventId),
          retainedMessages: (_) => const [],
        );
        addTearDown(restored.close);
        await restored.searchAndProject(fx.groupId, 'meeting');
        expect(shown, rows.reversed.map((row) => row.eventId));
        expect(journal.eventReads, 3);
        shown.clear();
        Future<void>? next;
        journal.afterEvents = () {
          journal.afterEvents = null;
          next = restored.searchAndProject(fx.groupId, 'photo');
        };
        await restored.searchAndProject(fx.groupId, 'meeting');
        await next;
        expect(shown, [attachment.eventId]);
      },
    );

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

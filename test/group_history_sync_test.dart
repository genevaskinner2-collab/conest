import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/group_history_event.dart';
import 'package:conest/src/group_history_journal.dart';
import 'package:conest/src/group_history_sync.dart';
import 'package:conest/src/group_history_wire.dart';
import 'package:conest/src/group_membership_history.dart';
import 'package:conest/src/models.dart';

void main() {
  late Directory directory;
  final keys = <String, SimpleKeyPair>{};
  final profiles = <String, GroupMemberProfile>{};
  final replicas = <String, GroupHistoryReplica>{};
  final previous = <String, GroupHistoryEvent>{};
  late GroupHistoryEvent root;
  var lamport = 0;
  final vaultKey = List<int>.generate(32, (index) => index);

  Future<GroupHistoryReplica> restore(String device) async {
    final journal = await GroupHistoryJournal.open(
      file: File('${directory.path}/$device.journal'),
      key: vaultKey,
      groupId: 'group',
    );
    final replica = await GroupHistoryReplica.restore(
      journal: journal,
      groupId: 'group',
      localDeviceId: device,
      trustedOwner: profiles['a']!,
    );
    replicas[device] = replica;
    return replica;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('conest-history-sync-');
    previous.clear();
    replicas.clear();
    lamport = 1;
    for (final device in ['a', 'b', 'c', 'd']) {
      final key = await Ed25519().newKeyPair();
      keys[device] = key;
      final public = (await key.extractPublicKey()).bytes;
      profiles[device] = GroupMemberProfile(
        accountId: 'account-$device',
        deviceId: device,
        displayName: device,
        bio: '',
        relayCapable: false,
        publicKeyBase64: base64Encode(
          List<int>.filled(32, device.codeUnitAt(0)),
        ),
        signingPublicKeyBase64: base64Encode(public),
        irohEndpointId: public
            .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
            .join(),
        routeHints: [],
      );
    }
    final snapshot = GroupRecord(
      groupId: 'group',
      title: 'Group',
      ownerDeviceId: 'a',
      adminDeviceIds: [],
      memberDeviceIds: ['a', 'b', 'c', 'd'],
      removedDeviceIds: [],
      memberProfiles: profiles.values.toList(),
      membershipVersion: 1,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    root = await GroupHistoryEvent.sign(
      groupId: 'group',
      authorAccountId: 'account-a',
      authorDeviceId: 'a',
      keyPair: keys['a']!,
      sequence: 1,
      previousEventId: null,
      lamport: 1,
      membershipId: GroupMembershipRecord.rootReference(
        'group',
        profiles['a']!.signingPublicKeyBase64!,
      ),
      kind: GroupEventKind.membership,
      payload: GroupMembershipRecord.payload(
        group: snapshot,
        parents: [],
        historyVisibility: GroupHistoryVisibility.allRetained,
        admissions: {'a': null, 'b': null, 'c': null, 'd': null},
      ),
    );
    previous['a'] = root;
    for (final device in ['a', 'b', 'c', 'd']) {
      final replica = await restore(device);
      await replica.importMembership(root);
    }
  });
  tearDown(() async {
    for (final replica in replicas.values) {
      await replica.journal.close();
    }
    await directory.delete(recursive: true);
  });

  Future<GroupHistoryEvent> send(
    String device, {
    GroupFileManifest? file,
    String? text,
  }) async {
    final last = previous[device];
    final event = await GroupHistoryEvent.sign(
      groupId: 'group',
      authorAccountId: 'account-$device',
      authorDeviceId: device,
      keyPair: keys[device]!,
      sequence: (last?.sequence ?? 0) + 1,
      previousEventId: last?.eventId,
      lamport: ++lamport,
      membershipId: root.eventId,
      kind: file == null ? GroupEventKind.message : GroupEventKind.attachment,
      payload:
          file?.toPayload() ??
          {'text': text ?? 'Message from $device at $lamport'},
    );
    await replicas[device]!.importEvent(event, carrierDeviceId: device);
    previous[device] = event;
    return event;
  }

  Future<Set<String>> messages(String device) async {
    final result = <String>{};
    String? cursor;
    while (true) {
      final page = await replicas[device]!.journal.readPage(
        beforeEventId: cursor,
      );
      if (page.isEmpty) break;
      result.addAll(
        page
            .where((event) => event.kind == GroupEventKind.message)
            .map((event) => event.eventId),
      );
      cursor = page.last.eventId;
    }
    return result;
  }

  test(
    'A/B history reaches C, then C carries it to D without either author',
    () async {
      final a = await send('a');
      await replicas['b']!.pullFrom(replicas['a']!, carrierDeviceId: 'a');
      final b = await send('b');
      await replicas['a']!.pullFrom(replicas['b']!, carrierDeviceId: 'b');
      expect(
        await replicas['c']!.pullFrom(replicas['b']!, carrierDeviceId: 'b'),
        2,
      );
      expect(
        await replicas['d']!.pullFrom(replicas['c']!, carrierDeviceId: 'c'),
        2,
      );
      expect(await messages('d'), {a.eventId, b.eventId});
      expect(
        await replicas['d']!.pullFrom(replicas['c']!, carrierDeviceId: 'c'),
        0,
      );
    },
  );

  test(
    'independent partitions converge and remain deduplicated after restart',
    () async {
      await send('a');
      await send('b');
      await send('c');
      await send('d');
      await replicas['b']!.pullFrom(replicas['a']!, carrierDeviceId: 'a');
      await replicas['d']!.pullFrom(replicas['c']!, carrierDeviceId: 'c');
      await replicas['b']!.pullFrom(replicas['d']!, carrierDeviceId: 'd');
      for (final device in ['a', 'c', 'd']) {
        await replicas[device]!.pullFrom(replicas['b']!, carrierDeviceId: 'b');
      }
      await replicas['c']!.journal.close();
      await restore('c');
      expect(
        await replicas['c']!.pullFrom(replicas['d']!, carrierDeviceId: 'd'),
        0,
      );
      for (final device in ['a', 'b', 'c', 'd']) {
        expect(await messages(device), await messages('a'));
      }
      expect((await messages('a')).length, 4);
    },
  );

  test(
    'M29 a stale continuation cannot advance a durable group page',
    () async {
      final first = await send('a');
      final second = await send('a');
      final peer = _InterruptedPeer(replicas['a']!, staleCursor: true);
      final receiver = replicas['b']!;
      await expectLater(
        receiver.pullFrom(peer, carrierDeviceId: 'a'),
        throwsFormatException,
      );
      expect(peer.requests, 0);
      expect(receiver.incomingRows, 0);
      expect((await receiver.journal.syncProgress('a'))['author'], isNull);
      final healthy = _InterruptedPeer(replicas['a']!);
      expect(await receiver.pullFrom(healthy, carrierDeviceId: 'a'), 2);
      expect(healthy.requested, {first.eventId, second.eventId});
      expect(receiver.incomingRows, 2);
      expect(await receiver.pullFrom(healthy, carrierDeviceId: 'a'), 0);
      expect(receiver.incomingRows, 2);
      expect(healthy.requests, 1);
    },
  );

  test('M29 a response after reconnect cannot consume a new page', () async {
    final message = await send('a');
    var connected = true;
    final peer = _InterruptedPeer(replicas['a']!)
      ..beforeResponse = () => connected = false;
    final receiver = replicas['b']!;
    await expectLater(
      receiver.pullFrom(
        peer,
        carrierDeviceId: 'a',
        checkConnection: () {
          if (!connected) throw StateError('Connection changed');
        },
      ),
      throwsStateError,
    );
    expect(peer.requests, 1);
    expect(await messages('b'), isEmpty);
    expect(receiver.incomingRows, 0);
    expect((await receiver.journal.syncProgress('a'))['sequence'], isNull);
    final fresh = _InterruptedPeer(replicas['a']!);
    expect(await receiver.pullFrom(fresh, carrierDeviceId: 'a'), 1);
    expect(fresh.requested, {message.eventId});
  });

  test(
    'interrupted catch-up resumes after restart without requesting durable events again',
    () async {
      for (var index = 0; index < 70; index++) {
        await send('a');
      }
      final flaky = _InterruptedPeer(replicas['a']!, failRequest: 2);
      await expectLater(
        replicas['b']!.pullFrom(flaky, carrierDeviceId: 'a'),
        throwsStateError,
      );
      final retained = await messages('b');
      expect(retained, isNotEmpty);
      expect(retained.length, lessThan(70));
      expect(replicas['b']!.incomingRows, retained.length);
      await replicas['b']!.journal.close();
      await restore('b');
      final resumed = _InterruptedPeer(replicas['a']!);
      await replicas['b']!.pullFrom(resumed, carrierDeviceId: 'a');
      expect(resumed.requested.intersection(retained), isEmpty);
      expect(await messages('b'), await messages('a'));
    },
  );

  test(
    'M29 an empty inventory does not schedule another automatic pull',
    () async {
      final receiver = replicas['b']!;
      await receiver.journal.saveSyncProgress('a', {
        'phase': 'inventory',
        'head': root.eventId,
      });
      final empty = _InterruptedPeer(replicas['a']!, emptyWindow: true);
      await expectLater(
        receiver.pullFrom(empty, carrierDeviceId: 'a', maxPages: 1),
        throwsA(
          isA<GroupHistoryWorkBudget>().having(
            (error) => error.canResume,
            'canResume',
            isFalse,
          ),
        ),
      );
      expect(empty.inventories, 1);
      expect(empty.requests, 0);
      expect((await receiver.journal.syncProgress('a'))['sequence'], 1);
      await send('a');
      expect(
        await receiver.pullFrom(
          replicas['a']!,
          carrierDeviceId: 'a',
          maxPages: 1,
        ),
        1,
      );
    },
  );

  test(
    'one-page work budgets continue across restarts using encrypted cursors',
    () async {
      for (var index = 0; index < 40; index++) {
        await send('a');
      }
      var completed = false;
      var imported = 0;
      for (var attempt = 0; attempt < 12; attempt++) {
        try {
          imported += await replicas['b']!.pullFrom(
            replicas['a']!,
            carrierDeviceId: 'a',
            maxPages: 1,
          );
          completed = true;
          break;
        } on GroupHistoryWorkBudget catch (error) {
          expect(error.message, contains('work budget'));
          expect(error.canResume, isTrue);
          imported += error.imported;
        }
        final progress = await replicas['b']!.journal.syncProgress('a');
        expect(progress, isNotEmpty);
        final bytes = await File(
          '${directory.path}/b.journal.sync',
        ).readAsBytes();
        expect(
          utf8.decode(bytes, allowMalformed: true),
          isNot(contains(root.eventId)),
        );
        await replicas['b']!.journal.close();
        await restore('b');
        expect(await replicas['b']!.journal.syncProgress('a'), progress);
      }
      expect(completed, isTrue);
      expect(imported, 40);
      expect(await messages('b'), await messages('a'));
      expect(await replicas['b']!.journal.syncProgress('a'), isEmpty);
    },
  );

  test('file catch-up fills bounded inventory pages across authors', () async {
    for (final author in ['a', 'b', 'c']) {
      for (var index = 0; index < 20; index++) {
        final event = await send(author);
        if (author != 'a') {
          await replicas['a']!.importEvent(event, carrierDeviceId: author);
        }
      }
    }
    final file = await send(
      'c',
      file: GroupFileManifest(
        fileName: 'one.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 1024 * 1024,
        fileHash: 'a' * 64,
        pieceHashes: ['a' * 64],
      ),
    );
    await replicas['a']!.importEvent(file, carrierDeviceId: 'c');
    await replicas['a']!.journal.close();
    await restore('a');
    final peer = _InterruptedPeer(replicas['a']!);
    final receiver = replicas['d']!;
    expect(await receiver.pullFrom(peer, carrierDeviceId: 'a'), 61);
    expect(await messages('d'), await messages('a'));
    expect(
      (await receiver.journal.readEvents([file.eventId])).single.payload,
      file.payload,
    );
    expect(peer.inventories, 2);
    expect(peer.requests, 2);
    expect(await receiver.pullFrom(peer, carrierDeviceId: 'a'), 0);
    expect(peer.inventories, 4);
    expect(peer.requests, 2);

    // Older peers may resume at the end of the previous author.
    final page = await peer.inventory(
      'd',
      cursor: GroupSyncCursor(
        authorDeviceId: 'a',
        afterSequence: previous['a']!.sequence,
      ),
    );
    expect(page.entries, hasLength(groupSyncPageSize));
    expect(page.entries.first.authorDeviceId, 'b');
    expect(page.entries.first.sequence, 1);
    expect(page.next?.authorDeviceId, 'c');
    expect(page.next?.afterSequence, 12);
    final tail = await peer.inventory('d', cursor: page.next);
    expect(tail.entries, hasLength(9));
    expect(tail.entries.first.sequence, 13);
    expect(tail.entries.last.eventId, file.eventId);
    expect(tail.next, isNull);
  });

  test(
    'a small multi-author history needs one inventory and one fetch',
    () async {
      final sender = replicas['a']!;
      for (final author in ['b', 'c']) {
        await sender.importEvent(await send(author), carrierDeviceId: author);
      }
      final peer = _InterruptedPeer(sender);
      expect(await replicas['d']!.pullFrom(peer, carrierDeviceId: 'a'), 2);
      expect(peer.inventories, 1);
      expect(peer.requests, 1);
      expect(await messages('d'), await messages('a'));
      final skip = await peer.inventory(
        'd',
        cursor: const GroupSyncCursor(
          authorDeviceId: 'between',
          afterSequence: 4,
        ),
      );
      expect(skip.entries.single.authorDeviceId, 'c');
      expect(skip.next, isNull);
    },
  );

  test('inventory continues after a short byte-limited page', () async {
    for (var index = 0; index < 12; index++) {
      await send('a', text: 'z' * (100 * 1024));
    }
    final peer = _InterruptedPeer(replicas['a']!);
    expect(await replicas['b']!.pullFrom(peer, carrierDeviceId: 'a'), 12);
    expect(await messages('b'), await messages('a'));
    expect(peer.inventories, 2);
  });

  test(
    'bounded partial responses complete without treating the provider as missing',
    () async {
      for (var index = 0; index < 5; index++) {
        await send('a');
      }
      final peer = _InterruptedPeer(replicas['a']!, takeAtMost: 1);
      expect(await replicas['b']!.pullFrom(peer, carrierDeviceId: 'a'), 5);
      expect(peer.requests, 5);
      expect(await messages('b'), await messages('a'));
    },
  );

  test(
    'catch-up exchanges serialized requests and responses between group-only carriers',
    () async {
      final wires = <String, GroupHistoryWire>{};
      var requests = 0;
      for (final device in ['a', 'b', 'c', 'd']) {
        wires[device] = GroupHistoryWire(
          groupId: 'group',
          localExchange: () async => replicas[device]!,
          send: (peer, message) async {
            if (message['type'] == 'request') requests++;
            await wires[peer]!.handle(
              device,
              Map<String, Object?>.from(jsonDecode(jsonEncode(message)) as Map),
            );
          },
        );
      }
      addTearDown(() {
        for (final wire in wires.values) {
          wire.close();
        }
      });
      await send('a');
      await send('b');
      await replicas['c']!.pullFrom(
        wires['c']!.remote('a'),
        carrierDeviceId: 'a',
      );
      await replicas['c']!.pullFrom(
        wires['c']!.remote('b'),
        carrierDeviceId: 'b',
      );
      await replicas['d']!.pullFrom(
        wires['d']!.remote('c'),
        carrierDeviceId: 'c',
      );
      expect((await messages('d')).length, 2);
      expect(requests, greaterThan(0));
    },
  );

  test(
    'failed membership persistence cannot publish the candidate authority',
    () async {
      final group = GroupMembershipRecord.fromEvent(
        root,
      ).group.copyWith(title: 'Changed', membershipVersion: 2);
      final proof = await GroupHistoryEvent.sign(
        groupId: 'group',
        authorAccountId: 'account-a',
        authorDeviceId: 'a',
        keyPair: keys['a']!,
        sequence: 2,
        previousEventId: root.eventId,
        lamport: 2,
        membershipId: root.eventId,
        kind: GroupEventKind.membership,
        payload: GroupMembershipRecord.payload(
          group: group,
          parents: [root.eventId],
          historyVisibility: GroupHistoryVisibility.allRetained,
          admissions: {
            for (final device in ['a', 'b', 'c', 'd']) device: root.eventId,
          },
        ),
      );
      await replicas['b']!.journal.close();
      await expectLater(
        replicas['b']!.importMembership(proof),
        throwsStateError,
      );
      expect(replicas['b']!.membership.current!.id, root.eventId);
    },
  );
}

class _InterruptedPeer implements GroupHistoryExchange {
  _InterruptedPeer(
    this.delegate, {
    this.failRequest,
    this.takeAtMost,
    this.staleCursor = false,
    this.emptyWindow = false,
  });
  final bool staleCursor;
  final bool emptyWindow;
  void Function()? beforeResponse;
  final GroupHistoryExchange delegate;
  final int? failRequest;
  final int? takeAtMost;
  var requests = 0;
  var inventories = 0;
  final requested = <String>{};

  @override
  Future<List<GroupHistoryEvent>> membershipPage(
    String requesterDeviceId, {
    String? afterEventId,
  }) => delegate.membershipPage(requesterDeviceId, afterEventId: afterEventId);
  @override
  Future<GroupSyncInventory> inventory(
    String requesterDeviceId, {
    GroupSyncCursor? cursor,
  }) async {
    inventories++;
    if (emptyWindow) {
      return GroupSyncInventory(
        entries: const [],
        next: const GroupSyncCursor(authorDeviceId: 'a', afterSequence: 1),
      );
    }
    final page = await delegate.inventory(requesterDeviceId, cursor: cursor);
    if (!staleCursor) return page;
    final first = page.entries.first;
    return GroupSyncInventory(
      entries: page.entries,
      next: GroupSyncCursor(
        authorDeviceId: first.authorDeviceId,
        afterSequence: first.sequence,
      ),
    );
  }

  @override
  Future<List<GroupHistoryEvent>> events(
    String requesterDeviceId,
    List<String> ids,
  ) async {
    if (++requests == failRequest) throw StateError('Simulated link loss.');
    requested.addAll(ids);
    final result = await delegate.events(requesterDeviceId, ids);
    beforeResponse?.call();
    return takeAtMost == null ? result : result.take(takeAtMost!).toList();
  }
}

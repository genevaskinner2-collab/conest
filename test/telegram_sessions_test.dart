import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_draft_resume.dart';
import 'package:conest/src/telegram/telegram_notices.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _SessionEngine extends FakeTdEngine {
  _SessionEngine(int actor) : super(loggedIn: true, selfId: actor) {
    addChat(
      10,
      'Room $actor',
      type: 'group',
      unread: 1,
      messages: [
        FakeTdEngine.message(id: 5, chatId: 10, text: 'History $actor'),
      ],
    );
  }

  bool refuseClose = false;
  bool ambiguousSend = false;
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (ambiguousSend && request['@type'] == 'sendMessage') {
      requests.add(request);
      throw TimeoutException('No confirmation');
    }
    return super.send(request, timeout: timeout);
  }

  final entered = Completer<void>();
  Completer<void>? release;

  @override
  Future<void> close() async {
    if (!entered.isCompleted) entered.complete();
    await release?.future;
    if (refuseClose) throw StateError('Private error');
    await super.close();
  }

  void incoming(int id) => emit({
    '@type': 'updateNewMessage',
    'message': FakeTdEngine.message(id: id, chatId: 10, text: 'Live $selfId'),
  });

  void alert(
    int id, {
    bool silent = false,
    String text = 'private text',
    bool outgoing = false,
    int chat = 10,
    bool scheduled = false,
  }) => emit({
    '@type': 'updateNotificationGroup',
    'notification_group_id': 7,
    'chat_id': 10,
    'total_count': 1,
    'removed_notification_ids': [],
    'added_notifications': [
      {
        '@type': 'notification',
        'id': id,
        'is_silent': silent,
        'type': {
          '@type': 'notificationTypeNewMessage',
          'message': {
            ...FakeTdEngine.message(
              id: id,
              chatId: chat,
              text: text,
              outgoing: outgoing,
            ),
            if (scheduled)
              'scheduling_state': {'@type': 'messageSchedulingStateSendAtDate'},
          },
        },
      },
    ],
  });
}

void main() {
  late Directory root;
  late Object profile;
  late int actor;
  late Map<String, Object?>? account;
  late Map<String, Object?> mods;
  late Map<String, Object?> relay;
  late List<Map<String, Object?>> outbound;
  late List<_SessionEngine> engines;
  late int withdrawals;
  late bool offline;
  late bool mayNotify;
  late List<(String, bool, bool)> shown;
  late List<String> dismissed;
  Completer<void>? pending;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tg-local-sessions-');
    addTearDown(() => root.delete(recursive: true));
    profile = Object();
    actor = 1;
    account = {'enabled': true, 'dbKey': 'primary-key'};
    mods = {
      'hidden': ['primary-only'],
    };
    relay = {
      'chats': [10],
    };
    outbound = [];
    engines = [];
    withdrawals = 0;
    offline = false;
    mayNotify = true;
    shown = [];
    dismissed = [];
    pending = null;
  });

  TelegramService make({
    void Function(_SessionEngine)? configure,
    TelegramNotificationCommit? commitNotifications,
  }) => TelegramService(
    keys: const TelegramApiKeys(1, 'fixture'),
    engineFactory: () {
      expect(engines.every((engine) => engine.closed), isTrue);
      engines.add(_SessionEngine(actor));
      configure?.call(engines.last);
      return engines.last;
    },
    probe: () => true,
    canConnect: () => !offline,
    notificationsAllowed: () => mayNotify,
    showNotification: (id, silent, group) async {
      shown.add((id, silent, group));
      await pending?.future;
    },
    dismissNotification: (id) async => dismissed.add(id),
    directory: () async => root,
    bridgeOwner: () => profile,
    readAccount: () => account,
    writeAccount: (next) async => account = next,
    readMods: () => mods,
    writeMods: (next) => mods = next,
    commitNotificationSetting: commitNotifications,
    readBridge: () => relay,
    writeBridge: (next) => relay = next,
    bridgeOut: outbound.add,
    onRetireBridge: () => withdrawals++,
  );

  Future<TelegramClient> ready(TelegramService service) async {
    await service.start();
    final loaded = Completer<void>();
    void changed() {
      if (!loaded.isCompleted && service.client?.chats[10] != null) {
        loaded.complete();
      }
    }

    service.addListener(changed);
    try {
      changed();
      await loaded.future.timeout(const Duration(seconds: 5));
    } finally {
      service.removeListener(changed);
    }
    final client = service.client!;
    expect(await client.openChat(10), isTrue);
    expect(client.messagesOf(10).single.content.text, 'History $actor');
    return client;
  }

  Future<void> reloadVault() async {
    VaultStore open() => VaultStore(
      vaultFileProvider: () async => File('${root.path}/vault'),
      keyProvider: FileVaultKeyProvider(
        fileProvider: () async => File('${root.path}/key'),
      ),
    );
    await open().save(
      VaultSnapshot.empty().copyWith(
        appMode: AppMode.telegramOnly,
        carrierAccounts: {'telegramClient': account!},
        networkChats: {'telegramMods': mods, 'telegramBridgeSettings': relay},
      ),
    );
    final restored = await open().load();
    account = restored.carrierAccounts['telegramClient'];
    mods = restored.networkChats['telegramMods'] as Map<String, Object?>;
    relay =
        restored.networkChats['telegramBridgeSettings'] as Map<String, Object?>;
  }

  group('M30 notification permission', () {
    test(
      'waits for publication and rebases over edits to local filters',
      () async {
        final gate = Completer<void>();
        final service = make(
          commitNotifications: (update, current) async {
            await gate.future;
            if (current()) mods = update(mods);
          },
        );
        addTearDown(service.dispose);
        final client = await ready(service);
        final save = service.setNotificationsEnabled(client.bridgeLogin!, true);
        final engine = engines.single;
        expect(service.notificationsEnabled, isFalse);
        engine.alert(101);
        client.mods.hiddenWords = ['August'];
        await service.saveMods();
        await Future<void>.delayed(Duration.zero);
        expect(shown, isEmpty);
        expect(mods['notificationActor'], isNull);
        gate.complete();
        await save;
        expect(mods['hidden'], ['August']);
        expect(mods['notificationActor'], actor);
        expect(service.notificationsEnabled, isTrue);
        engine.alert(102);
        await Future<void>.delayed(Duration.zero);
        expect(shown, hasLength(1));
      },
    );

    test(
      'a concurrent actor choice retires an older settings snapshot',
      () async {
        final gate = Completer<void>();
        final service = make(
          commitNotifications: (update, current) async {
            final candidate = update(mods);
            await gate.future;
            expect(current(), isFalse);
            if (current()) mods = candidate;
          },
        );
        addTearDown(service.dispose);
        final client = await ready(service);
        final save = service.setNotificationsEnabled(client.bridgeLogin!, true);
        mods = {...mods, 'notificationActor': 2};
        gate.complete();
        await expectLater(save, throwsStateError);
        expect(mods['notificationActor'], 2);
        expect(service.notificationsEnabled, isFalse);
      },
    );

    test('a failed disable withdraws alerts and remains retryable', () async {
      var fail = false;
      final service = make(
        commitNotifications: (update, current) async {
          if (fail) throw const FileSystemException('fixture');
          if (current()) mods = update(mods);
        },
      );
      addTearDown(service.dispose);
      final client = await ready(service);
      final login = client.bridgeLogin!;
      await service.setNotificationsEnabled(login, true);
      final engine = engines.single;
      engine.alert(201);
      await Future<void>.delayed(Duration.zero);
      final token = shown.single.$1;
      fail = true;
      await expectLater(
        service.setNotificationsEnabled(login, false),
        throwsA(isA<FileSystemException>()),
      );
      expect(service.takeNotification(token), isNull);
      expect(service.notificationsEnabled, isTrue);
      expect(mods['notificationActor'], actor);
      engine.alert(202);
      await Future<void>.delayed(Duration.zero);
      expect(dismissed, contains(token));
      expect(shown, hasLength(1));
      fail = false;
      await service.setNotificationsEnabled(login, false);
      expect(service.notificationsEnabled, isFalse);
      expect(mods['notificationActor'], isNull);
    });

    for (final change in ['switch', 'newer choice']) {
      test('a held permission cannot outlive a $change', () async {
        final gate = Completer<void>();
        var attempts = 0;
        var commits = 0;
        final service = make(
          commitNotifications: (update, current) async {
            if (attempts++ == 0) await gate.future;
            if (!current()) return;
            mods = update(mods);
            commits++;
          },
        );
        addTearDown(service.dispose);
        final client = await ready(service);
        final login = client.bridgeLogin!;
        final saving = service.setNotificationsEnabled(login, true);
        if (change == 'switch') {
          actor = 2;
          await service.addAccount();
          await ready(service);
        } else {
          await service.setNotificationsEnabled(login, false);
        }
        gate.complete();
        await saving;
        expect(commits, change == 'switch' ? 0 : 1);
        expect(service.notificationsEnabled, isFalse);
        expect(mods['notificationActor'], isNull);
        expect(mods['hidden'], ['primary-only']);
      });
    }

    test('secondary consent changes touch only the selected account', () async {
      final service = make(
        commitNotifications: (update, current) async {
          if (current()) mods = update(mods);
        },
      );
      addTearDown(service.dispose);
      final primary = await ready(service);
      await service.setNotificationsEnabled(primary.bridgeLogin!, true);
      actor = 2;
      await service.addAccount();
      final other = await ready(service);
      other.mods.hiddenWords = ['second-only'];
      await service.saveMods();
      await service.setNotificationsEnabled(other.bridgeLogin!, true);
      expect(mods['notificationActor'], 1);
      expect(mods['hidden'], ['primary-only']);
      Map local() => (mods['localMods'] as Map).values.single as Map;
      expect(local()['notificationActor'], 2);
      expect(local()['hidden'], ['second-only']);
      await service.setNotificationsEnabled(other.bridgeLogin!, false);
      expect(local()['notificationActor'], isNull);
      expect(local()['hidden'], ['second-only']);
      expect(mods['notificationActor'], 1);
    });
  });

  test('M30 oversized removals retire only the affected alert', () async {
    final service = make();
    addTearDown(service.dispose);
    final client = await ready(service);
    await service.setNotificationsEnabled(client.bridgeLogin!, true);
    final engine = engines.single;
    engine.alert(300);
    await Future<void>.delayed(Duration.zero);
    final token = shown.single.$1;
    final ids = List.generate(256, (i) => i + 1);
    Future<void> removed(int group, List<int> values) async {
      engine.emit({
        '@type': 'updateNotificationGroup',
        'notification_group_id': group,
        'chat_id': 10,
        'total_count': 1,
        'removed_notification_ids': values,
      });
      await Future<void>.delayed(Duration.zero);
    }

    await removed(7, ids);
    await removed(8, [...ids, 300]);
    await removed(7, [...ids, 257]);
    expect(dismissed, isNot(contains(token)));
    await removed(7, [...ids, 300]);
    expect(dismissed, contains(token));
    expect(service.takeNotification(token), isNull);
  });

  for (final scenario in ['removed', 'duplicate', 'newest', 'unsupported']) {
    test('M30 notification selection includes the $scenario tail', () async {
      final service = make();
      addTearDown(service.dispose);
      final client = await ready(service);
      await service.setNotificationsEnabled(client.bridgeLogin!, true);
      final engine = engines.single;
      Map<String, Object?> notice(int id, {bool silent = false}) => {
        '@type': 'notification',
        'id': id,
        'is_silent': silent,
        'type': {
          '@type': 'notificationTypeNewMessage',
          'message': FakeTdEngine.message(id: id, chatId: 10),
        },
      };
      final prefix = List.generate(TelegramNotices.capacity, (i) => i + 1);
      engine.emit({
        '@type': 'updateNotificationGroup',
        'notification_group_id': 7,
        'chat_id': 10,
        'total_count': 1,
        'removed_notification_ids': [
          if (scenario == 'removed') ...[...prefix, 500],
        ],
        'added_notifications': [
          if (scenario != 'removed')
            for (final id in prefix)
              notice(id == 1 && scenario == 'duplicate' ? 500 : id),
          if (scenario == 'unsupported')
            {
              ...notice(500),
              'type': {'@type': 'notificationTypeNewCall'},
            }
          else
            notice(500, silent: true),
        ],
      });
      await Future<void>.delayed(Duration.zero);
      if (scenario == 'newest') {
        expect(shown.single.$2, isTrue);
        final token = shown.single.$1;
        engine.emit({
          '@type': 'updateNotification',
          'notification_group_id': 7,
          'notification': {'@type': 'notification', 'id': 500},
        });
        await Future<void>.delayed(Duration.zero);
        expect(dismissed, contains(token));
        expect(service.takeNotification(token), isNull);
      } else {
        expect(shown, isEmpty);
      }
      final visible = shown.length;
      engine.alert(500);
      await Future<void>.delayed(Duration.zero);
      expect(shown, hasLength(visible));
      engine.alert(501);
      await Future<void>.delayed(Duration.zero);
      expect(shown, hasLength(visible + 1));
    });
  }

  test(
    'M30 only a current incoming TDLib alert can open a local chat',
    () async {
      final service = make();
      addTearDown(service.dispose);
      final client = await ready(service);
      final engine = engines.single;
      engine.alert(10);
      await Future<void>.delayed(Duration.zero);
      expect(shown, isEmpty);
      await service.setNotificationsEnabled(client.bridgeLogin!, true);
      engine
        ..alert(10)
        ..alert(11, outgoing: true)
        ..alert(12, chat: 11)
        ..alert(13, text: 'Primary-only words')
        ..alert(14, scheduled: true)
        ..incoming(15)
        ..emit({'@type': 'updateActiveNotifications', 'groups': []});
      await Future<void>.delayed(Duration.zero);
      expect(shown, isEmpty);
      mayNotify = false;
      engine.alert(16);
      await Future<void>.delayed(Duration.zero);
      mayNotify = true;
      engine
        ..alert(16)
        ..alert(17, silent: true)
        ..alert(17);
      await Future<void>.delayed(Duration.zero);
      final (id, silent, group) = shown.single;
      expect(silent, isTrue);
      expect(group, isTrue);
      expect(id, matches(RegExp(r'^tg-notice-[a-zA-Z0-9_-]{24}$')));
      expect(service.takeNotification('wrong'), isNull);
      final selected = service.takeNotification(id)!;
      expect(selected.client, same(client));
      expect(selected.chatId, 10);
      expect(selected.login, same(client.bridgeLogin));
      expect(service.takeNotification(id), isNull);
      expect(dismissed, contains(id));
    },
  );

  test(
    'M30 replay index isolates batches, withdrawals and account lifetimes',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramNotices.native, mode == '1');
      final replay = TelegramNotices();
      expect(replay.observe(6, 5, [6, 7], [7, 5]), (retire: true, index: null));
      expect(replay.observe(6, 0, [7], []).index, isNull);
      expect(replay.observe(6, 0, [8, 10, 9], []).index, 1);
      expect(replay.observe(7, 0, [10], []).index, 0);
      expect(replay.observe(6, 0, [11, 11], []).index, isNull);
      expect(replay.observe(6, 0, [11], []).index, isNull);
      expect(replay.observe(6, 0, [1 << 42, 12], []).index, 1);
      replay.withdraw(-17, 42);
      expect(replay.allowed(-17, 42), isFalse);
      expect(replay.allowed(17, 42), isTrue);
      final fresh = TelegramNotices();
      expect(fresh.allowed(-17, 42), isTrue);
      expect(fresh.observe(6, 0, [10], []).index, 0);
      for (var i = 1; i <= TelegramNotices.capacity; i++) {
        replay.withdraw(-18, i);
      }
      expect(replay.allowed(-17, 42), isTrue);
      expect(replay.allowed(-18, 1), isFalse);
    },
  );

  test(
    'M30 removed or changed notifications cannot return on delayed delivery',
    () async {
      final service = make();
      addTearDown(service.dispose);
      final client = await ready(service);
      await service.setNotificationsEnabled(client.bridgeLogin!, true);
      final engine = engines.single;
      engine
        ..emit({
          '@type': 'updateNotificationGroup',
          'notification_group_id': 7,
          'chat_id': 10,
          'total_count': 0,
          'removed_notification_ids': [10],
        })
        ..alert(10)
        ..emit({
          '@type': 'updateNotification',
          'notification_group_id': 7,
          'notification': {'@type': 'notification', 'id': 11},
        })
        ..alert(11);
      await Future<void>.delayed(Duration.zero);
      expect(shown, isEmpty);
      pending = Completer<void>();
      engine.alert(12);
      await Future<void>.delayed(Duration.zero);
      final token = shown.single.$1;
      mayNotify = false;
      pending!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(dismissed, contains(token));
      mayNotify = true;
      expect(service.takeNotification(token), isNull);
      engine.alert(13);
      await Future<void>.delayed(Duration.zero);
      expect(shown, hasLength(2));
      mayNotify = false;
      expect(service.takeNotification(shown.last.$1), isNull);
    },
  );

  test('M30 muted, withdrawn, deleted and read notifications retire', () async {
    final service = make();
    addTearDown(service.dispose);
    final client = await ready(service);
    await service.setNotificationsEnabled(client.bridgeLogin!, true);
    final engine = engines.single;
    Future<void> remove(int id, Map<String, dynamic> change) async {
      final before = shown.length;
      engine.alert(id);
      await Future<void>.delayed(Duration.zero);
      expect(shown, hasLength(before + 1));
      final token = shown.last.$1;
      engine.emit(change);
      await Future<void>.delayed(Duration.zero);
      expect(dismissed, contains(token));
      expect(service.takeNotification(token), isNull);
    }

    await remove(10, {
      '@type': 'updateNotificationGroup',
      'notification_group_id': 7,
      'chat_id': 10,
      'total_count': 1,
      'removed_notification_ids': [10],
    });
    await remove(11, {
      '@type': 'updateDeleteMessages',
      'chat_id': 10,
      'message_ids': [11],
      'is_permanent': true,
      'from_cache': false,
    });
    await remove(12, {
      '@type': 'updateChatReadInbox',
      'chat_id': 10,
      'unread_count': 0,
      'last_read_inbox_message_id': 12,
    });
    await remove(13, {
      '@type': 'updateChatNotificationSettings',
      'chat_id': 10,
      'notification_settings': {'mute_for': 60},
    });
    engine.alert(14);
    await Future<void>.delayed(Duration.zero);
    expect(shown, hasLength(4));
  });

  test('M30 returning to a saved login never reactivates old alerts', () async {
    final service = make();
    final first = await ready(service);
    final firstLogin = first.bridgeLogin!;
    await service.setNotificationsEnabled(firstLogin, true);
    pending = Completer<void>();
    engines.last.alert(50);
    await Future<void>.delayed(Duration.zero);
    final token = shown.single.$1;
    // The test intentionally uses the same Telegram actor, chat and message
    // numbers in two independent databases.
    await service.addAccount();
    await ready(service);
    expect(service.notificationsEnabled, isFalse);
    await service.setNotificationsEnabled(firstLogin, true);
    expect(service.notificationsEnabled, isFalse);
    expect(service.takeNotification(token), isNull);
    expect(dismissed, contains(token));
    pending!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(dismissed.where((id) => id == token), hasLength(2));
    engines.last.alert(50);
    await Future<void>.delayed(Duration.zero);
    expect(shown, hasLength(1));
    await service.selectAccount(service.accounts.first);
    await ready(service);
    expect(service.notificationsEnabled, isTrue);
    expect(service.takeNotification(token), isNull);
    engines.last.alert(51);
    await Future<void>.delayed(Duration.zero);
    final next = shown.last.$1;
    expect(next, isNot(token));
    await service.stop();
    service.dispose();
    expect(dismissed, contains(next));

    await reloadVault();
    final restored = make();
    addTearDown(restored.dispose);
    await ready(restored);
    expect(restored.notificationsEnabled, isTrue);
    expect(restored.takeNotification(next), isNull);
    engines.last.alert(52);
    await Future<void>.delayed(Duration.zero);
    final last = shown.last.$1;
    expect(last, isNot(next));
    await restored.client!.logOut();
    expect(restored.takeNotification(last), isNull);
    expect(dismissed, contains(last));
    await restored.stop();
    actor = 3;
    await ready(restored);
    expect(restored.notificationsEnabled, isFalse);
  });

  test(
    'M30 only an untouched composer can cross a matching temporary pause',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramDraftResume.native, mode == '1');
      const original = (actor: 1, chat: 10, kind: 3, peer: 10);
      bool allows(
        TelegramDraftScope next, {
        int units = 100,
        bool same = true,
        bool writable = true,
        bool reply = false,
        bool attempted = false,
      }) => TelegramDraftResume.accept(
        original,
        next,
        units,
        sameSession: same,
        writable: writable,
        reply: reply,
        attempted: attempted,
      );
      expect(allows(original, units: 20000), isTrue);
      expect(allows(original, units: 20001), isFalse);
      expect(allows(original, units: 0), isFalse);
      expect(allows(original, same: false), isFalse);
      expect(allows(original, writable: false), isFalse);
      expect(allows(original, reply: true), isFalse);
      expect(allows(original, attempted: true), isFalse);
      for (final next in [
        (actor: 2, chat: 10, kind: 3, peer: 10),
        (actor: 1, chat: 11, kind: 3, peer: 10),
        (actor: 1, chat: 10, kind: 1, peer: 10),
        (actor: 1, chat: 10, kind: 3, peer: 11),
      ]) {
        expect(allows(next), isFalse);
      }
    },
  );

  test(
    'M30 offline reconnect restores text in memory without sending or storing it',
    () async {
      final service = make();
      addTearDown(service.dispose);
      final old = await ready(service);
      const text = 'private unsent 🕊';
      final draft = old.saveDraft(old.bridgeLogin!, 10, text)!;
      offline = true;
      await Future.wait([service.stop(), service.stop()]);
      expect(old.draftOf(10), isNull);
      expect(service.client, isNull);
      expect(
        jsonEncode([account, mods, relay, outbound]),
        isNot(contains(text)),
      );
      offline = false;
      final next = await ready(service);
      expect(next.draftOf(10)?.text, text);
      expect(next.draftOf(10), isNot(same(draft)));
      expect(next.draftReply(10), isNull);
      expect(jsonEncode(engines.last.requests), isNot(contains(text)));
      expect(
        engines.last.requests.where((r) => r['@type'] == 'sendMessage'),
        isEmpty,
      );
      next.saveDraft(next.bridgeLogin!, 10, '');
      await service.stop();
      expect((await ready(service)).draftOf(10), isNull);
    },
  );

  for (final change in [
    'actor',
    'profile',
    'key',
    'chat',
    'peer',
    'access',
    'challenge',
    'slot',
    'reply',
    'pending',
    'timeout',
    'failed',
    'close',
  ]) {
    test('M30 paused drafts fail closed after $change', () async {
      final service = make(
        configure: (engine) {
          if (engines.length == 1) return;
          final chat = engine.chats[10]!;
          switch (change) {
            case 'chat':
              chat['type'] = {'@type': 'chatTypePrivate', 'user_id': 10};
            case 'peer':
              chat['type'] = {
                '@type': 'chatTypeBasicGroup',
                'basic_group_id': 12,
              };
            case 'access':
              chat['permissions'] = {'can_send_basic_messages': false};
            case 'challenge':
              engine.loggedIn = false;
          }
        },
      );
      addTearDown(service.dispose);
      final current = await ready(service);
      final engine = engines.last;
      final draft = current.saveDraft(
        current.bridgeLogin!,
        10,
        'never replay',
        reply: change == 'reply' ? current.visibleMessage(10, 5) : null,
      )!;
      if (change == 'reply') expect(current.draftReply(10), isNotNull);
      if (change == 'pending' || change == 'failed') {
        engine.failSends = true;
        expect(await current.sendText(10, draft.text, draft: draft), isTrue);
        if (change == 'failed') {
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
          expect(current.draftOf(10), same(draft));
        } else {
          expect(current.draftOf(10), isNull);
        }
      }
      if (change == 'timeout') {
        engine.ambiguousSend = true;
        await expectLater(
          current.sendText(10, draft.text, draft: draft),
          throwsA(isA<TimeoutException>()),
        );
        expect(current.draftOf(10), same(draft));
      }
      if (change == 'close') engine.refuseClose = true;
      await service.stop();
      engine.refuseClose = false;
      switch (change) {
        case 'actor':
          actor = 2;
        case 'profile':
          profile = Object();
        case 'key':
          account = {'enabled': true, 'dbKey': 'new-key'};
        case 'slot':
          await service.addAccount();
        case 'challenge':
          await service.start();
          await Future<void>.delayed(Duration.zero);
          final next = service.client!;
          expect(next.auth, TgAuth.waitPhone);
          await next.submitPhone(engines.last.phone);
          await Future<void>.delayed(Duration.zero);
          await next.submitCode(engines.last.code);
      }
      final resumed = await ready(service);
      expect(resumed.draftOf(10), isNull);
      expect(
        jsonEncode(engines.last.requests),
        isNot(contains('never replay')),
      );
    });
  }

  test('M30 restored sessions anchor only their own unread history', () async {
    // Both local databases happen to use the same chat and message IDs.
    // The returned inbox markers and message contents belong to each login.
    final markers = {1: 20, 3: 21};
    TelegramService open() => make(
      configure: (engine) {
        final marker = markers[engine.selfId]!;
        engine.addChat(
          14,
          'Inbox',
          unread: 22 - marker,
          messages: [
            for (var id = 20; id <= 22; id++)
              FakeTdEngine.message(
                id: id,
                chatId: 14,
                text: 'Account ${engine.selfId} row $id',
              ),
          ],
        )['last_read_inbox_message_id'] = marker;
      },
    );
    Future<TelegramClient> check(TelegramService service, int? anchor) async {
      final client = await ready(service);
      expect(await client.openChat(14, captureUnread: true), isTrue);
      expect(client.firstUnreadAnchor(14), anchor);
      expect(client.chats[14]!.unread, 22 - markers[actor]!);
      final expected = [
        for (var id = 20; id <= 22; id++) 'Account $actor row $id',
      ];
      expect(client.messagesOf(14).map((row) => row.content.text), expected);
      return client;
    }

    final service = open();
    final original = await check(service, 21);
    final firstPage = original.searchHistory(original.chats[14]!)!;
    actor = 3;
    await service.addAccount();
    final selected = await check(service, 22);
    expect(firstPage.current, isFalse);
    expect(firstPage.visibleRows, isEmpty);
    expect(original.firstUnreadAnchor(14), isNull);
    await service.stop();
    service.dispose();
    expect(selected.firstUnreadAnchor(14), isNull);
    await reloadVault();
    final restored = open();
    addTearDown(restored.dispose);
    await check(restored, 22);
    actor = 1;
    markers[actor] = 22;
    await restored.selectAccount(restored.accounts.first);
    await check(restored, null);
    expect(outbound, isEmpty);
    for (final engine in engines) {
      expect(
        engine.requests.map((r) => r['@type']),
        isNot(contains('viewMessages')),
      );
    }
  });

  test(
    'M30 an old media completion cannot change the active account',
    () async {
      final service = make();
      addTearDown(service.dispose);
      final first = await ready(service);
      final retired = engines.single..downloadsFinish = Completer<void>();
      Future<void> offer(_SessionEngine engine) async {
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(
            id: 8,
            chatId: 10,
            content: {
              '@type': 'messageDocument',
              'document': {
                'file_name': 'account-${engine.selfId}.bin',
                'document': {'id': 42, 'size': 100, 'local': {}},
              },
            },
          ),
        });
        await Future<void>.delayed(Duration.zero);
      }

      await offer(retired);
      final oldFile = first.visibleMessage(10, 8)!.content.file!;
      await first.download(oldFile);
      await Future<void>.delayed(Duration.zero);
      expect(first.activeDownloads.single.downloadedBytes, 40);
      actor = 3;
      await service.addAccount();
      final next = await ready(service);
      final active = engines.last;
      await offer(active);
      retired.downloadsFinish.complete();
      await Future<void>.delayed(Duration.zero);
      expect(first.activeDownloads, isEmpty);
      expect(first.files, isEmpty);
      expect(next.files, isEmpty);
      final selected = next.visibleMessage(10, 8)!.content.file!;
      expect(selected.id, oldFile.id);
      expect(selected.name, 'account-3.bin');
      expect(selected.downloaded, isFalse);
      await expectLater(first.cancelDownload(oldFile), throwsStateError);
      expect(
        active.requests.map((r) => r['@type']),
        isNot(contains('cancelDownloadFile')),
      );
      await next.download(selected);
      await Future<void>.delayed(Duration.zero);
      expect(next.visibleMessage(10, 8)!.content.file!.downloaded, isTrue);
      expect(next.activeDownloads, isEmpty);
    },
  );

  test(
    'M30 saved sessions isolate histories, files, mods and bridge consent',
    () async {
      final service = make();
      final original = await ready(service);
      final primary = File('${original.databaseDirectory}/retained');
      await primary.create(recursive: true);
      expect(original.databaseDirectory, '${root.path}/telegram/db');
      expect(service.mods.hiddenWords, ['primary-only']);
      expect(service.bridge.chats, {10});
      final stale = service.accounts.single;
      engines.single.incoming(6);
      await Future<void>.delayed(Duration.zero);
      actor = 3;
      await service.addAccount();
      final second = await ready(service);
      expect(original.messagesOf(10), isEmpty);
      expect(original.chats, isEmpty);
      expect(engines.first.closed, isTrue);
      expect(
        engines.first.requests.map((r) => r['@type']),
        isNot(contains('logOut')),
      );
      expect(second.filesDirectory, isNot(original.filesDirectory));
      expect(second.databaseDirectory, isNot(original.databaseDirectory));
      expect(second.databaseKey, isNot(original.databaseKey));
      expect(second.databaseDirectory, isNot(contains(second.databaseKey)));
      final encoded = jsonEncode(account);
      for (final client in [original, second]) {
        expect(client.databaseKey.allMatches(encoded), hasLength(1));
      }
      expect(service.accounts.map((a) => a.number), [1, 2]);
      expect(service.accounts.last.selected, isTrue);
      expect(service.mods.hiddenWords, isEmpty);
      service.mods.hiddenWords = ['second-only'];
      await service.saveMods();
      expect(service.bridgeAvailable, isFalse);
      expect(service.bridge.any, isFalse);
      service.bridge.setChat(11, true);
      service.saveBridge();
      engines.last.incoming(6);
      await Future<void>.delayed(Duration.zero);
      await expectLater(service.removeAccount(stale), throwsStateError);
      await expectLater(service.selectAccount(stale), throwsStateError);
      expect(service.client, same(second));
      expect(withdrawals, greaterThan(0));
      final secondary = File('${second.filesDirectory}/cache');
      await secondary.create(recursive: true);
      await service.stop();
      service.dispose();
      expect(outbound, isEmpty);

      await reloadVault();
      final restored = make();
      addTearDown(restored.dispose);
      final resumed = await ready(restored);
      expect(resumed.databaseDirectory, second.databaseDirectory);
      expect(resumed.databaseKey, second.databaseKey);
      expect(restored.mods.hiddenWords, ['second-only']);
      expect(restored.bridgeAvailable, isFalse);
      actor = 1;
      await restored.selectAccount(restored.accounts.first);
      final first = await ready(restored);
      expect(first.databaseKey, original.databaseKey);
      expect(first.filesDirectory, original.filesDirectory);
      expect(restored.mods.hiddenWords, ['primary-only']);
      expect(restored.bridgeAvailable, isTrue);
      expect(restored.bridge.chats, {10});
      expect(await primary.exists(), isTrue);
      expect(await secondary.exists(), isTrue);

      actor = 3;
      await restored.selectAccount(restored.accounts.last);
      await ready(restored);
      final deleting = engines.last;
      actor = 1;
      await restored.removeAccount(restored.accounts.last);
      await ready(restored);
      expect(deleting.requests.map((r) => r['@type']), contains('logOut'));
      expect(await primary.exists(), isTrue);
      expect(await secondary.exists(), isFalse);
      expect(account, {'enabled': true, 'dbKey': 'primary-key'});
      expect(jsonEncode(mods), isNot(contains('second-only')));
      expect(restored.mods.hiddenWords, ['primary-only']);
    },
  );

  test('M30 primary logout keeps independently saved sessions', () async {
    final service = make();
    addTearDown(service.dispose);
    final first = await ready(service);
    final legacy = await File(
      '${first.filesDirectory}/first',
    ).create(recursive: true);
    actor = 3;
    await service.addAccount();
    final second = await ready(service);
    final sibling = await File(
      '${second.filesDirectory}/second',
    ).create(recursive: true);
    actor = 4;
    await service.addAccount();
    await ready(service);
    expect(service.accounts, hasLength(TelegramService.maxAccounts));
    await expectLater(service.addAccount(), throwsStateError);
    actor = 1;
    await service.selectAccount(service.accounts.first);
    await ready(service);
    actor = 3;
    await service.removeAccount(service.accounts.first);
    final active = await ready(service);
    expect(active.databaseKey, second.databaseKey);
    expect(await sibling.exists(), isTrue);
    expect(await legacy.exists(), isFalse);
    expect(jsonEncode(account), isNot(contains('primary-key')));
    expect(service.bridgeAvailable, isFalse);
    expect(service.accounts.map((a) => a.number), [2, 3]);
  });

  test(
    'M30 an interrupted switch retains the only open database key',
    () async {
      final service = make();
      addTearDown(service.dispose);
      await ready(service);
      final old = engines.single..refuseClose = true;
      final before = account;
      await expectLater(service.addAccount(), throwsStateError);
      expect(service.client, isNull);
      expect(account, same(before));
      expect(engines, hasLength(1));
      old.refuseClose = false;
      await ready(service);
      expect(engines, hasLength(2));
      expect(old.closed, isTrue);
    },
  );

  for (final action in ['switch', 'pause', 'remove']) {
    test('M30 retained controls retire immediately on $action', () async {
      final service = make();
      addTearDown(service.dispose);
      final first = await ready(service);
      final original = engines.single..release = Completer<void>();
      final login = first.bridgeLogin!;
      final changing = switch (action) {
        'switch' => service.addAccount(),
        'pause' => service.stop(),
        _ => service.removeAccount(service.accounts.single),
      };
      // Retained UI callbacks can run before the queued close even starts.
      expect(service.changingAccount, action != 'pause');
      expect(service.ownsClient(first), isFalse);
      expect(first.bridgeLogin, isNull);
      expect(first.chats, isEmpty);
      await expectLater(first.sendText(10, 'retired'), throwsStateError);
      await service.setNotificationsEnabled(login, true);
      await original.entered.future;
      expect(engines, hasLength(1));
      expect(
        original.requests.map((r) => r['@type']),
        isNot(contains('sendMessage')),
      );
      original.release!.complete();
      await changing;
      expect(service.changingAccount, isFalse);
      expect(original.closed, isTrue);
      expect(service.notificationsEnabled, isFalse);
      if (action == 'remove') {
        expect(account, isNull);
      } else {
        final next = await ready(service);
        expect(next, isNot(same(first)));
        expect(next.bridgeLogin, isNot(same(login)));
        await service.setNotificationsEnabled(login, true);
        expect(service.notificationsEnabled, isFalse);
        await service.setNotificationsEnabled(next.bridgeLogin!, true);
        expect(service.notificationsEnabled, isTrue);
        await expectLater(first.sendText(10, 'retired'), throwsStateError);
      }
    });
  }

  test(
    'M30 a profile change during close cancels the queued selection',
    () async {
      final service = make();
      addTearDown(service.dispose);
      await ready(service);
      final old = engines.single..release = Completer<void>();
      final switching = service.addAccount();
      await old.entered.future;
      expect(service.bridgeAvailable, isFalse);
      await expectLater(service.addAccount(), throwsStateError);
      profile = Object();
      final replacement = account = {'enabled': true, 'dbKey': 'new-vault'};
      old.release!.complete();
      await switching;
      expect(service.client, isNull);
      expect(account, same(replacement));
      expect(engines, hasLength(1));
      expect(await ready(service), isNotNull);
      expect(service.client!.databaseKey, 'new-vault');
    },
  );

  test(
    'M30 stale account controls cannot remove a replaced database',
    () async {
      final service = make();
      addTearDown(service.dispose);
      final old = service.accounts.single;
      final replacement = account = {'enabled': true, 'dbKey': 'replacement'};
      await expectLater(service.removeAccount(old), throwsStateError);
      await expectLater(service.selectAccount(old), throwsStateError);
      expect(account, same(replacement));
      expect(engines, isEmpty);
    },
  );

  test(
    'M30 offline selection waits for reconnect before opening TDLib',
    () async {
      final service = make();
      addTearDown(service.dispose);
      await ready(service);
      await service.addAccount();
      await ready(service);
      offline = true;
      await service.stop();
      await service.selectAccount(service.accounts.first);
      expect(service.client, isNull);
      expect(engines, hasLength(2));
      offline = false;
      expect((await ready(service)).databaseKey, 'primary-key');
    },
  );

  test(
    'M30 corrupt slots never choose a path, remove data or replace a key',
    () async {
      final service = make();
      addTearDown(service.dispose);
      final file = await File(
        '${root.path}/telegram/db/still-here',
      ).create(recursive: true);
      final id = 'a' * 32;
      for (final row in [
        {'number': 2, 'id': '../telegram', 'dbKey': 'other'},
        {'number': 2, 'id': id, 'dbKey': 'primary-key'},
        {'number': 1, 'id': id, 'dbKey': 'other'},
        {'number': 4, 'id': id, 'dbKey': 'other'},
      ]) {
        final current = account = {
          'enabled': true,
          'dbKey': 'primary-key',
          'selectedSession': 'primary',
          'localSessions': [row],
        };
        await expectLater(service.start(), throwsStateError);
        await expectLater(service.enable(), throwsStateError);
        await expectLater(service.disable(), throwsStateError);
        expect(account, same(current));
        expect(await file.exists(), isTrue);
        expect(service.bridgeAvailable, isFalse);
        expect(engines, isEmpty);
      }
    },
  );
}

import 'dart:async';
import 'dart:io';

import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/relay_client.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _OfflineRelay extends Fake implements RelayClient {}

class _PendingWrite {
  final entered = Completer<VaultSnapshot>();
  final release = Completer<void>();
}

class _Vault extends VaultStore {
  _Vault(Directory root)
    : super(
        vaultFileProvider: () async => File('${root.path}/vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${root.path}/key'),
        ),
      );

  _PendingWrite? hold;
  bool failNextDecision = false;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    final pending = hold;
    if (pending != null) {
      hold = null;
      pending.entered.complete(snapshot);
      await pending.release.future;
    }
    if (failNextDecision) {
      failNextDecision = false;
      throw const FileSystemException('simulated storage failure');
    }
    await super.saveContactDecision(snapshot, current);
  }
}

void main() {
  late Directory root;
  late MessengerController owner;
  late _Vault vault;
  late List<FakeTdEngine> engines;

  Future<MessengerController> open() async {
    final controller = MessengerController(
      vaultStore: vault,
      relayClient: _OfflineRelay(),
      dataRoot: () async => root,
      enableLongPoll: false,
      enablePairingBeacon: false,
      loadNativeMatrixClient: false,
      telegramApiKeys: const TelegramApiKeys(1, 'fixture'),
      tdEngineFactory: () {
        final engine = FakeTdEngine(loggedIn: true)
          ..addChat(10, 'Current group', type: 'group')
          ..addChat(11, 'Another group', type: 'group');
        engines.add(engine);
        return engine;
      },
    );
    await controller.initialize(requireUnlock: true);
    return controller;
  }

  Future<TelegramClient> ready({bool withChat = false}) async {
    final service = owner.telegram;
    final loaded = Completer<void>();
    void changed() {
      if (!loaded.isCompleted &&
          service.client?.bridgeLogin != null &&
          (!withChat || service.client?.chats[10] != null)) {
        loaded.complete();
      }
    }

    service.addListener(changed);
    try {
      changed();
      await loaded.future.timeout(const Duration(seconds: 3));
      return service.client!;
    } finally {
      service.removeListener(changed);
    }
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tg-commit-');
    vault = _Vault(root);
    engines = [];
    addTearDown(() async {
      await vault.closeGroupHistory();
      if (await root.exists()) await root.delete(recursive: true);
    });
    await vault.save(
      VaultSnapshot.empty().copyWith(
        appMode: AppMode.telegramOnly,
        carrierAccounts: {
          'telegram': {'enabled': false, 'label': 'keep'},
        },
        networkChats: {
          'telegramMods': {
            'hidden': ['primary'],
          },
          'telegramBridgeSettings': {
            'relayActor': 1,
            'chats': [10],
          },
          'other': {'label': 'keep'},
        },
      ),
    );
    owner = await open();
    addTearDown(() => owner.dispose());
  });

  Future<void> openLegacy() async {
    final service = owner.telegram;
    service.writeBridge!({
      'saved': true,
      'chats': [10, 11, 12],
    });
    await owner.flushPendingChanges();
    expect(service.bridgeSendAllowed, isFalse);
    await service.enable();
    await ready();
    await Future<void>.delayed(Duration.zero);
    expect(service.relayReviewPending, isTrue);
    expect(service.bridge.any, isFalse);
    expect(service.bridgeSendAllowed, isFalse);
  }

  for (final change in ['failure', 'cancel', 'switch']) {
    test(
      'M30 relay review preserves unbound choices through $change and restart',
      () async {
        await openLegacy();
        final service = owner.telegram;
        final prior =
            (await vault.load()).networkChats['telegramBridgeSettings'];
        final review = service.reviewRelay()!;
        expect(review.chats.map((chat) => chat.id), [10, 11]);
        final selected = {review.chats.first};
        final pending = vault.hold = _PendingWrite();
        vault.failNextDecision = change == 'failure';
        final saving = review.save(saved: false, selected: selected);
        final proposed = await pending.entered.future.timeout(
          const Duration(seconds: 3),
        );
        expect(proposed.networkChats['telegramBridgeSettings'], {
          'relayActor': 1,
          'saved': false,
          'chats': [10],
        });
        expect(service.bridgeSendAllowed, isFalse);
        expect(service.bridge.any, isFalse);
        expect(service.readBridge!(), prior);
        expect(await review.save(saved: true, selected: selected), isFalse);
        Future<void>? switching;
        if (change == 'cancel') review.cancel();
        if (change == 'switch') switching = service.addAccount();
        pending.release.complete();
        expect(await saving, isFalse);
        if (switching != null) {
          await switching;
          await ready();
          expect(service.bridgeAvailable, isFalse);
          expect(service.bridgeSendAllowed, isFalse);
          await service.selectAccount(service.accounts.first);
          await ready();
        }
        await owner.flushPendingChanges();
        expect(
          (await vault.load()).networkChats['telegramBridgeSettings'],
          prior,
        );
        await service.stop();
        owner.dispose();
        owner = await open();
        final again = owner.telegram;
        await again.start();
        final client = await ready();
        await Future<void>.delayed(Duration.zero);
        expect(again.relayReviewPending, isTrue);
        expect(again.bridgeSendAllowed, isFalse);
        expect(await client.sendText(10, 'ordinary message'), isTrue);
        final retry = again.reviewRelay()!;
        expect(
          await retry.save(saved: false, selected: {retry.chats.last}),
          isTrue,
        );
        expect(again.bridgeSendAllowed, isTrue);
        expect((await vault.load()).networkChats['telegramBridgeSettings'], {
          'relayActor': 1,
          'saved': false,
          'chats': [11],
        });
        await again.stop();
        await again.start();
        await ready();
        expect(again.relayReviewPending, isFalse);
        expect(again.bridge.chats, {11});
        expect(again.bridge.savedMessages, isFalse);
      },
    );
  }

  test(
    'M30 notification permission does not escape a failed vault write',
    () async {
      final service = owner.telegram;
      await service.enable();
      final client = await ready(withChat: true);
      expect(client.chats[10]!.canPost, isTrue);
      final login = client.bridgeLogin!;
      expect(service.notificationsEnabled, isFalse);
      vault.failNextDecision = true;
      await expectLater(
        service.setNotificationsEnabled(login, true),
        throwsA(isA<FileSystemException>()),
      );
      expect(service.notificationsEnabled, isFalse);
      expect(client.mods.notificationActor, isNull);
      expect(await client.sendText(10, 'Ordinary message'), isTrue);
      await owner.flushPendingChanges();
      final stored = (await vault.load()).networkChats['telegramMods'] as Map;
      expect(stored['notificationActor'], isNull);
      expect(stored['hidden'], ['primary']);
      await service.stop();
      owner.dispose();
      owner = await open();
      await owner.telegram.start();
      await ready();
      expect(owner.telegram.notificationsEnabled, isFalse);
    },
  );

  for (final change in ['filter', 'switch']) {
    test('M30 notification permission held across a $change', () async {
      final service = owner.telegram;
      await service.enable();
      final client = await ready();
      final pending = vault.hold = _PendingWrite();
      final saving = service.setNotificationsEnabled(client.bridgeLogin!, true);
      final proposed = await pending.entered.future.timeout(
        const Duration(seconds: 3),
      );
      final proposedMods = proposed.networkChats['telegramMods'] as Map;
      expect(proposedMods['notificationActor'], client.selfUserId);
      expect((service.readMods() as Map)['notificationActor'], isNull);
      expect(service.notificationsEnabled, isFalse);
      Future<void>? switching;
      if (change == 'switch') {
        switching = service.addAccount();
      } else {
        client.mods.hiddenWords = ['edited'];
        await service.saveMods();
      }
      pending.release.complete();
      await saving;
      if (switching != null) {
        await switching;
        await ready();
        expect(service.notificationsEnabled, isFalse);
        await service.selectAccount(service.accounts.first);
        await ready();
      }
      await owner.flushPendingChanges();
      final stored = (await vault.load()).networkChats['telegramMods'] as Map;
      expect(service.notificationsEnabled, change == 'filter');
      expect(stored['notificationActor'], change == 'filter' ? 1 : null);
      expect(stored['hidden'], [change == 'filter' ? 'edited' : 'primary']);
    });
  }

  test(
    'M30 notification permission survives a restart and an explicit disable',
    () async {
      final service = owner.telegram;
      await service.enable();
      final primary = await ready();
      await service.setNotificationsEnabled(primary.bridgeLogin!, true);
      expect(service.notificationsEnabled, isTrue);
      await service.addAccount();
      final secondary = await ready();
      expect(service.notificationsEnabled, isFalse);
      await service.setNotificationsEnabled(secondary.bridgeLogin!, true);
      await service.stop();
      owner.dispose();
      owner = await open();
      await owner.telegram.start();
      final restored = await ready();
      expect(owner.telegram.notificationsEnabled, isTrue);
      await owner.telegram.setNotificationsEnabled(
        restored.bridgeLogin!,
        false,
      );
      expect(owner.telegram.notificationsEnabled, isFalse);
      final settings = (await vault.load()).networkChats['telegramMods'] as Map;
      final other = (settings['localMods'] as Map).values.single as Map;
      expect(other['notificationActor'], isNull);
      expect(settings['notificationActor'], 1);
      expect(settings['hidden'], ['primary']);
      await owner.telegram.selectAccount(owner.telegram.accounts.first);
      await ready();
      expect(owner.telegram.notificationsEnabled, isTrue);
    },
  );

  test('M30 failed enable cannot activate or leak into a later save', () async {
    final pending = vault.hold = _PendingWrite();
    vault.failNextDecision = true;
    final enabling = owner.telegram.enable();
    final proposed = await pending.entered.future;
    final rejected = proposed.carrierAccounts['telegramClient']!['dbKey'];
    expect(rejected, isNotEmpty);
    expect(owner.telegram.enabled, isFalse);
    expect(owner.telegram.client, isNull);
    final background = owner.setAppMode(AppMode.telegramOnly);
    pending.release.complete();
    await expectLater(enabling, throwsA(isA<FileSystemException>()));
    await background;
    await owner.telegram.start();
    expect(engines.every((engine) => engine.requests.isEmpty), isTrue);
    expect(owner.telegram.accounts, isEmpty);
    expect((await vault.load()).carrierAccounts['telegramClient'], isNull);

    await owner.telegram.enable();
    final client = await ready();
    expect(client.databaseKey, isNot(rejected));
    final saved = await vault.load();
    expect(
      saved.carrierAccounts['telegramClient']!['dbKey'],
      client.databaseKey,
    );
    expect(saved.carrierAccounts['telegram']!['label'], 'keep');
  });

  test('M30 account commit rebases a concurrent app mode change', () async {
    final pending = vault.hold = _PendingWrite();
    final enabling = owner.telegram.enable();
    final proposed = await pending.entered.future;
    final changing = owner.setAppMode(AppMode.conest);
    pending.release.complete();
    await Future.wait([enabling, changing]);
    final saved = await vault.load();
    expect(owner.appMode, AppMode.conest);
    expect(saved.appMode, AppMode.conest);
    expect(saved.carrierAccounts, proposed.carrierAccounts);
  });

  test('M30 reopening the profile cancels an uncommitted account', () async {
    final pending = vault.hold = _PendingWrite();
    final enabling = owner.telegram.enable();
    await pending.entered.future;
    final reopening = owner.initialize(requireUnlock: true);
    pending.release.complete();
    await expectLater(enabling, throwsStateError);
    await reopening;
    expect(owner.telegram.enabled, isFalse);
    expect(engines.every((engine) => engine.setParameters == null), isTrue);
    expect((await vault.load()).carrierAccounts['telegramClient'], isNull);
    await owner.telegram.enable();
    expect((await ready()).bridgeLogin, isNotNull);
  });

  test(
    'M30 failed selection reopens the prior database before retry',
    () async {
      final service = owner.telegram;
      await service.enable();
      final first = await ready();
      await service.addAccount();
      final second = await ready();
      final pending = vault.hold = _PendingWrite();
      vault.failNextDecision = true;
      final selecting = service.selectAccount(service.accounts.first);
      await pending.entered.future;
      expect(service.accounts.last.selected, isTrue);
      expect(service.client, isNull);
      expect(second.bridgeLogin, isNull);
      pending.release.complete();
      await expectLater(selecting, throwsA(isA<FileSystemException>()));
      final restored = await ready();
      expect(restored, isNot(same(second)));
      expect(restored.databaseKey, second.databaseKey);
      expect(service.accounts.last.selected, isTrue);
      expect(engines, hasLength(3));
      expect(
        engines.last.setParameters!['database_encryption_key'],
        second.databaseKey,
      );

      await service.selectAccount(service.accounts.first);
      expect((await ready()).databaseKey, first.databaseKey);
      await service.stop();
      owner.dispose();
      owner = await open();
      expect((await ready()).databaseKey, first.databaseKey);
      expect(owner.telegram.accounts.first.selected, isTrue);
    },
  );

  for (final primary in [false, true]) {
    test(
      'M30 removal commits settings with the selected slot, primary=$primary',
      () async {
        final service = owner.telegram;
        await service.enable();
        final first = await ready();
        await service.addAccount();
        final second = await ready();
        service.mods.hiddenWords = ['secondary'];
        await service.saveMods();
        await owner.flushPendingChanges();
        if (primary) {
          await service.selectAccount(service.accounts.first);
          await ready();
        }
        final before = await vault.load();
        final selected = service.accounts.singleWhere((a) => a.selected);
        vault.failNextDecision = true;
        await expectLater(
          service.removeAccount(selected),
          throwsA(isA<FileSystemException>()),
        );
        expect(service.client, isNull);
        expect(service.accounts, hasLength(2));
        expect(
          service.accounts.singleWhere((a) => a.selected).number,
          selected.number,
        );
        expect(service.readMods(), before.networkChats['telegramMods']);
        expect(
          service.readBridge!(),
          before.networkChats['telegramBridgeSettings'],
        );
        await owner.flushPendingChanges();
        final unchanged = await vault.load();
        expect(unchanged.carrierAccounts, before.carrierAccounts);
        expect(unchanged.networkChats, before.networkChats);

        await service.removeAccount(
          service.accounts.singleWhere((a) => a.selected),
        );
        final remaining = await ready();
        expect(
          remaining.databaseKey,
          primary ? second.databaseKey : first.databaseKey,
        );
        expect(service.mods.hiddenWords, [primary ? 'secondary' : 'primary']);
        expect(service.accounts, hasLength(1));
        final after = await vault.load();
        expect(after.networkChats['other']!['label'], 'keep');
        expect(after.carrierAccounts['telegram']!['label'], 'keep');
        final preferences = after.networkChats['telegramMods']!;
        if (primary) {
          expect(preferences.containsKey('hidden'), isFalse);
          expect(
            after.networkChats['telegramBridgeSettings']!['chats'],
            isNot(contains(10)),
          );
        } else {
          expect(preferences.containsKey('localMods'), isFalse);
          expect(service.bridge.chats, {10});
        }
      },
    );
  }
}

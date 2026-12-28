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
        final engine = FakeTdEngine(loggedIn: true);
        engines.add(engine);
        return engine;
      },
    );
    await controller.initialize(requireUnlock: true);
    return controller;
  }

  Future<TelegramClient> ready() async {
    final service = owner.telegram;
    final loaded = Completer<void>();
    void changed() {
      if (!loaded.isCompleted && service.client?.bridgeLogin != null) {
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
            'chats': [10],
          },
          'other': {'label': 'keep'},
        },
      ),
    );
    owner = await open();
    addTearDown(() => owner.dispose());
  });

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

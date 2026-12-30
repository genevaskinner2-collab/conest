part of 'messenger_controller_test.dart';

class _RestoredTorApi implements TorApi {
  final delegate = FakeTorNetwork().device();
  Completer<String>? holdStart;
  Completer<void>? startEntered;
  Completer<void>? holdStop;
  Completer<void>? stopEntered;
  int get starts => delegate.starts;
  @override
  Stream<Map<String, dynamic>> get events => delegate.events;
  @override
  Future<String> start({
    required String stateDirectory,
    required String cacheDirectory,
    required List<String> bridges,
    String? transportPath,
  }) async {
    final held = holdStart;
    holdStart = null;
    final address = await delegate.start(
      stateDirectory: stateDirectory,
      cacheDirectory: cacheDirectory,
      bridges: bridges,
      transportPath: transportPath,
    );
    final entered = startEntered;
    startEntered = null;
    if (entered != null && !entered.isCompleted) entered.complete();
    return held == null ? address : held.future;
  }

  @override
  Future<void> stop() async {
    final held = holdStop;
    holdStop = null;
    await delegate.stop();
    final entered = stopEntered;
    stopEntered = null;
    if (entered != null && !entered.isCompleted) entered.complete();
    if (held != null) await held.future;
  }

  @override
  Future<void> send(String onion, Uint8List frame) =>
      delegate.send(onion, frame);
  @override
  Future<int> openWebProxy(String user, String password) =>
      delegate.openWebProxy(user, password);
}

class _LocalCarrierRestore {
  final vault = _MemoryVaultStore();
  final tor = _RestoredTorApi();
  final bluetooth = <FakeDesktopBleNative>[];
  late MessengerController controller;

  Future<void> start({
    bool torEnabled = false,
    bool bluetoothEnabled = false,
    TelegramNetwork? telegramNetwork,
    DiscordNetwork? discordNetwork,
  }) async {
    controller = await _createController(
      relayClient: _FakeRelayClient(),
      vaultStore: vault,
      displayName: 'Local',
      telegramNetwork: telegramNetwork,
      discordNetwork: discordNetwork,
      torApi: tor,
      bitchatConnector: () async {
        final native = FakeDesktopBleNative();
        bluetooth.add(native);
        return DesktopBitchatLinks.start(native: native);
      },
    );
    addTearDown(controller.dispose);
    if (torEnabled) {
      await controller.enableTorCarrier();
      await _waitForIroh(
        () => controller.torChannel?.state == TorCarrierState.connected,
      );
    }
    if (bluetoothEnabled) {
      await controller.enableBitchatCarrier();
      await controller.setBitchatReachable(true);
      await _waitForIroh(
        () =>
            controller.bitchatChannel?.state == BitchatCarrierState.running &&
            controller.bitchatPeerId != null,
      );
    }
    await controller.flushPendingChanges();
  }

  void stage(TransportKind kind, Map<String, Object?>? patch) {
    final accounts = {...vault._snapshot.carrierAccounts};
    if (patch == null) {
      accounts.remove(kind.name);
    } else {
      accounts[kind.name] = {...accounts[kind.name]!, ...patch};
    }
    // A real vault decode also replaces every list and map instance.
    vault._snapshot = VaultSnapshot.fromJson(
      jsonDecode(
            jsonEncode(
              vault._snapshot.copyWith(carrierAccounts: accounts).toJson(),
            ),
          )
          as Map<String, dynamic>,
    );
  }

  Future<void> reload(TransportKind kind, Map<String, Object?>? patch) async {
    await controller.flushPendingChanges();
    stage(kind, patch);
    await controller.initialize();
  }
}

void registerM45LocalSessionCases() {
  const firstBridge = '192.0.2.1:443 4352E58420E68F5E40BF7C74FADDCCD9D1349413';
  const secondBridge = '192.0.2.2:443 4352E58420E68F5E40BF7C74FADDCCD9D1349413';

  group('M45 local carrier restoration', () {
    test('a Telegram bot switch keeps waits with the original bot', () async {
      final telegram = FakeTelegramBots();
      final first = telegram.addBot('first_conest_bot');
      final second = telegram.addBot('second_conest_bot');
      final discord = FakeDiscord();
      final bot = discord.addBot('discord-bot');
      final room = discord.addChannel(members: [bot]);
      final f = _LocalCarrierRestore();
      await f.start(
        telegramNetwork: telegram.network,
        discordNetwork: discord.network,
      );
      final local = f.controller;
      await local.enableTelegramCarrier(first.token);
      await local.enableDiscordCarrier(bot.token, room);
      await _waitForIroh(
        () =>
            local.telegramChannel?.state == TelegramCarrierState.connected &&
            local.discordChannel?.state == DiscordCarrierState.connected,
      );
      const kind = TransportKind.telegram;
      final original = local.telegramBotConfig!.toJson();
      final old = local.telegramChannel!;
      final other = local.discordChannel!;
      final adapter = local.carrierTransport(kind)!;
      final wait = local.limiterForTesting(kind)!;
      local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
      await f.reload(kind, {});
      expect(local.telegramChannel, same(old));
      expect(local.carrierTransport(kind), same(adapter));
      await f.reload(kind, {
        'botId': second.id,
        'username': second.username,
        'token': second.token,
      });
      await _waitForIroh(
        () => local.telegramChannel?.state == TelegramCarrierState.connected,
      );
      expect(old.state, TelegramCarrierState.stopped);
      expect(adapter.channel, isNull);
      expect(local.telegramChannel!.config.botId, second.id);
      expect(local.discordChannel, same(other));
      expect(local.limiterForTesting(kind), isNot(same(wait)));
      expect(local.limiterForTesting(kind)!.isResting, isFalse);
      await f.reload(kind, original);
      expect(local.limiterForTesting(kind), same(wait));
      expect(wait.isResting, isTrue);
      expect(local.telegramChannel!.config.botId, first.id);
      await f.reload(kind, null);
      expect(local.telegramChannel, isNull);
      expect(local.carrierTransport(kind), isNull);
      expect(local.discordChannel, same(other));
    });

    test(
      'a rejected replacement bot token cannot retain a live login',
      () async {
        final hub = FakeTelegramBots();
        final bot = hub.addBot('first_conest_bot');
        final f = _LocalCarrierRestore();
        await f.start(telegramNetwork: hub.network);
        final local = f.controller;
        await local.enableTelegramCarrier(bot.token);
        await _waitForIroh(
          () => local.telegramChannel?.state == TelegramCarrierState.connected,
        );
        const kind = TransportKind.telegram;
        final old = local.telegramChannel!;
        final wait = local.limiterForTesting(kind)!;
        local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
        // Well formed, but refused by the provider. Only the login changed.
        await f.reload(kind, {'token': '${bot.token}_new'});
        expect(old.state, TelegramCarrierState.stopped);
        await _waitForIroh(
          () => local.telegramChannel?.state == TelegramCarrierState.failed,
        );
        expect(local.limiterForTesting(kind), same(wait));
        expect(wait.isResting, isTrue);
        await f.reload(kind, {'username': 'bad name'});
        expect(local.telegramChannel, isNull);
        expect(local.carrierTransport(kind), isNull);
      },
    );

    test('a Discord bot moves to a new channel with the same wait', () async {
      final hub = FakeDiscord();
      final bot = hub.addBot('discord-bot');
      final replacement = hub.addBot('replacement-bot');
      final first = hub.addChannel(members: [bot]);
      final second = hub.addChannel(members: [bot, replacement]);
      final f = _LocalCarrierRestore();
      await f.start(discordNetwork: hub.network);
      final local = f.controller;
      await local.enableDiscordCarrier(bot.token, first);
      await _waitForIroh(
        () => local.discordChannel?.state == DiscordCarrierState.connected,
      );
      const kind = TransportKind.discord;
      final old = local.discordChannel!;
      final adapter = local.carrierTransport(kind)!;
      final wait = local.limiterForTesting(kind)!;
      local.noteServerSlowDownForTesting(kind, const Duration(minutes: 2));
      await f.reload(kind, {});
      expect(local.discordChannel, same(old));
      expect(local.carrierTransport(kind), same(adapter));
      await f.reload(kind, {'channelId': second});
      await _waitForIroh(
        () => local.discordChannel?.state == DiscordCarrierState.connected,
      );
      expect(old.state, DiscordCarrierState.stopped);
      expect(adapter.channel, isNull);
      expect(local.discordChannel!.config.channelId, second);
      expect(local.limiterForTesting(kind), same(wait));
      expect(wait.isResting, isTrue);
      await f.reload(kind, {
        'botId': replacement.id,
        'token': replacement.token,
        'username': replacement.name,
      });
      expect(local.discordChannel!.config.botId, replacement.id);
      expect(local.limiterForTesting(kind), isNot(same(wait)));
      expect(local.limiterForTesting(kind)!.isResting, isFalse);
      final active = local.discordChannel!;
      await f.reload(kind, {'token': ''});
      expect(active.state, DiscordCarrierState.stopped);
      expect(local.discordChannel, isNull);
      expect(local.carrierTransport(kind), isNull);
    });

    test('default Tor fields do not reconnect an unchanged route', () async {
      final f = _LocalCarrierRestore();
      await f.start(torEnabled: true);
      final previous = f.controller.torChannel!;
      await f.reload(TransportKind.tor, {
        'bridges': null,
        'pluggableTransports': false,
      });
      expect(f.controller.torChannel, same(previous));
      expect(f.tor.starts, 1);
    });

    test(
      'default Bluetooth fields do not replace an unchanged identity',
      () async {
        final f = _LocalCarrierRestore();
        await f.start(bluetoothEnabled: true);
        final channel = f.controller.bitchatChannel!;
        final peer = f.controller.bitchatPeerId;
        await f.reload(TransportKind.bitchat, {
          'gateway': false,
          'nickname': '',
        });
        expect(f.controller.bitchatChannel, same(channel));
        expect(f.controller.bitchatPeerId, peer);
        expect(f.bluetooth, hasLength(1));
        expect(f.bluetooth.single.closes, 0);
      },
    );

    test(
      'an unchanged decoded Tor record keeps its connection and wait',
      () async {
        final f = _LocalCarrierRestore();
        await f.start(torEnabled: true);
        final local = f.controller;
        final channel = local.torChannel!;
        final adapter = local.carrierTransport(TransportKind.tor)!;
        final budget = local.limiterForTesting(TransportKind.tor)!;
        local.noteServerSlowDownForTesting(
          TransportKind.tor,
          const Duration(minutes: 2),
        );
        await f.reload(TransportKind.tor, {});
        expect(local.torChannel, same(channel));
        expect(local.carrierTransport(TransportKind.tor), same(adapter));
        expect(local.limiterForTesting(TransportKind.tor), same(budget));
        expect(budget.isResting, isTrue);
        expect(f.tor.starts, 1);
      },
    );

    test('a restored Tor bridge retires only that connection', () async {
      final f = _LocalCarrierRestore();
      await f.start(torEnabled: true, bluetoothEnabled: true);
      final local = f.controller;
      final previous = local.torChannel!;
      final adapter = local.carrierTransport(TransportKind.tor)!;
      final bluetooth = local.bitchatChannel;
      final budget = local.limiterForTesting(TransportKind.tor)!;
      local.noteServerSlowDownForTesting(
        TransportKind.tor,
        const Duration(minutes: 2),
      );
      const bridge = '192.0.2.1:443 4352E58420E68F5E40BF7C74FADDCCD9D1349413';
      await f.reload(TransportKind.tor, {
        'bridges': [bridge],
      });
      await _waitForIroh(
        () => local.torChannel?.state == TorCarrierState.connected,
      );
      expect(local.torChannel, isNot(same(previous)));
      expect(previous.state, TorCarrierState.stopped);
      expect(adapter.channel, isNull);
      expect(local.torChannel!.config.bridges, [bridge]);
      expect(f.tor.starts, 2);
      expect(local.bitchatChannel, same(bluetooth));
      expect(f.bluetooth.single.closes, 0);
      expect(local.limiterForTesting(TransportKind.tor), same(budget));
      expect(budget.isResting, isTrue);
    });

    test('a removed Tor record cannot reopen its previous service', () async {
      final f = _LocalCarrierRestore();
      await f.start(torEnabled: true);
      final old = f.controller.torChannel!;
      await f.reload(TransportKind.tor, null);
      expect(f.controller.torCarrierConfig, isNull);
      expect(f.controller.torChannel, isNull);
      expect(f.controller.carrierTransport(TransportKind.tor), isNull);
      expect(old.state, TorCarrierState.stopped);
      expect(f.tor.starts, 1);
    });

    test('overlapping Tor restores wait for the captured shutdown', () async {
      final f = _LocalCarrierRestore();
      await f.start(torEnabled: true);
      final local = f.controller;
      final gate = f.tor.holdStop = Completer<void>();
      final entered = f.tor.stopEntered = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      f.stage(TransportKind.tor, {
        'bridges': [firstBridge],
      });
      final first = local.initialize();
      await entered.future.timeout(const Duration(seconds: 5));
      f.stage(TransportKind.tor, {
        'bridges': [secondBridge],
      });
      final last = local.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(local.torChannel, isNull);
      expect(f.tor.starts, 1);
      gate.complete();
      await Future.wait([first, last]);
      await _waitForIroh(
        () => local.torChannel?.state == TorCarrierState.connected,
      );
      expect(f.tor.starts, 2);
      expect(local.torChannel!.config.bridges, [secondBridge]);
    });

    test('a late Tor bootstrap cannot overwrite the restored route', () async {
      final f = _LocalCarrierRestore();
      await f.start(torEnabled: true);
      final local = f.controller;
      final gate = f.tor.holdStart = Completer<String>();
      final entered = f.tor.startEntered = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete('${'z' * 56}.onion');
      });
      await f.reload(TransportKind.tor, {
        'bridges': [firstBridge],
      });
      await entered.future.timeout(const Duration(seconds: 5));
      final previous = local.torChannel!;
      await f.reload(TransportKind.tor, {
        'bridges': [secondBridge],
      });
      await _waitForIroh(
        () => local.torChannel?.state == TorCarrierState.connected,
      );
      final current = local.torChannel!;
      final address = current.localAddress;
      gate.complete('${'z' * 56}.onion');
      await Future<void>.delayed(Duration.zero);
      expect(local.torChannel, same(current));
      expect(previous.state, TorCarrierState.stopped);
      expect(local.torCarrierConfig!.address, address);
      expect(local.torChannel!.config.bridges, [secondBridge]);
    });

    test(
      'an unchanged decoded Bluetooth record keeps its public identity',
      () async {
        final f = _LocalCarrierRestore();
        await f.start(bluetoothEnabled: true);
        final local = f.controller;
        final channel = local.bitchatChannel!;
        final id = local.bitchatPeerId;
        await f.reload(TransportKind.bitchat, {});
        expect(local.bitchatChannel, same(channel));
        expect(local.bitchatPeerId, id);
        expect(channel.visible, isTrue);
        expect(f.bluetooth, hasLength(1));
        expect(f.bluetooth.single.closes, 0);
      },
    );

    test(
      'a restored hidden Bluetooth profile retires the advertising identity',
      () async {
        final f = _LocalCarrierRestore();
        await f.start(torEnabled: true, bluetoothEnabled: true);
        final local = f.controller;
        final old = local.bitchatChannel!;
        final adapter = local.carrierTransport(TransportKind.bitchat)!;
        final tor = local.torChannel;
        await f.reload(TransportKind.bitchat, {
          'visible': false,
          'gateway': false,
        });
        await _waitForIroh(
          () => local.bitchatChannel?.state == BitchatCarrierState.running,
        );
        expect(local.bitchatChannel, isNot(same(old)));
        expect(adapter.channel, isNull);
        expect(old.state, BitchatCarrierState.stopped);
        expect(old.visible, isFalse);
        expect(local.bitchatChannel!.visible, isFalse);
        expect(local.bitchatPeerId, isNull);
        expect(f.bluetooth, hasLength(2));
        expect(f.bluetooth.first.closes, 1);
        expect(local.torChannel, same(tor));
        expect(f.tor.starts, 1);
      },
    );

    test(
      'a removed Bluetooth record releases the old identity and adapter',
      () async {
        final f = _LocalCarrierRestore();
        await f.start(bluetoothEnabled: true);
        final old = f.controller.bitchatChannel!;
        await f.reload(TransportKind.bitchat, null);
        expect(f.controller.bitchatCarrierConfig, isNull);
        expect(f.controller.bitchatChannel, isNull);
        expect(f.controller.bitchatPeerId, isNull);
        expect(old.visible, isFalse);
        expect(old.state, BitchatCarrierState.stopped);
        expect(f.bluetooth.single.closes, 1);
      },
    );
  });
}

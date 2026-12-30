part of 'messenger_controller_test.dart';

class _TelegramSystemAlerts extends _AndroidBridge {
  final taps = StreamController<String>.broadcast();

  @override
  Stream<String> get notificationOpens => taps.stream;

  void incoming(FakeTdEngine engine, int id) => engine.emit({
    '@type': 'updateNotificationGroup',
    'notification_group_id': 9,
    'chat_id': 10,
    'total_count': 1,
    'added_notifications': [
      {
        '@type': 'notification',
        'id': id,
        'is_silent': false,
        'type': {
          '@type': 'notificationTypeNewMessage',
          'message': FakeTdEngine.message(
            id: id,
            chatId: 10,
            text: 'private message $id',
          ),
        },
      },
    ],
  });
}

class _NestedHistoryScroll extends UserScrollNotification {
  _NestedHistoryScroll(ScrollPosition position, BuildContext context)
    : super(
        metrics: position,
        context: context,
        direction: ScrollDirection.forward,
      );
  @override
  int get depth => 1;
}

class _HeldChatEngine extends FakeTdEngine {
  _HeldChatEngine() : super(loggedIn: true);

  String? hold;
  int? holdHistoryAfter;
  bool malformedHistory = false;
  String? refuseOpen;
  String? refuseList;
  bool refuseReads = false;
  bool refuseStop = false;
  bool refuseAttachments = false;
  final entered = Completer<void>();
  final released = Completer<void>();
  int count(String type) => requests.where((r) => r['@type'] == type).length;

  // Both operations are viewMessages in the pinned TDLib API. A sponsored
  // report must use the exact placement and must never force a chat read.
  bool _sponsoredView(Map<String, Object?> request) => switch (request) {
    {
      '@type': 'viewMessages',
      'chat_id': 10,
      'message_ids': [9],
      'force_read': false,
      'source': {'@type': 'messageSourceChatHistory'},
    } => true,
    _ => false,
  };
  int get sponsorViews => requests.where(_sponsoredView).length;
  int get historyReads => count('viewMessages') - sponsorViews;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (refuseList != null &&
        request['@type'] == 'loadChats' &&
        (request['chat_list'] as Map)['@type'] == refuseList) {
      requests.add(request);
      throw const TdError(503, 'offline detail');
    }
    if (refuseAttachments && request['@type'] == 'sendMessage') {
      requests.add(request);
      throw StateError('attachment refused');
    }
    if (hold == 'logOut' && request['@type'] == hold && !entered.isCompleted) {
      entered.complete();
      await released.future;
    }
    final answer = await super.send(request, timeout: timeout);
    if (request['@type'] == hold &&
        !_sponsoredView(request) &&
        (holdHistoryAfter == null ||
            request['from_message_id'] == holdHistoryAfter) &&
        !entered.isCompleted) {
      entered.complete();
      await released.future;
    }
    if (request['@type'] == refuseOpen) {
      throw StateError('offline detail');
    }
    if (refuseStop && request['@type'] == 'cancelDownloadFile') {
      throw StateError('download stop refused');
    }
    if (refuseReads && request['@type'] == 'viewMessages' && !_sponsoredView(request)) {
      throw StateError('read refused');
    }
    if (malformedHistory && request['@type'] == 'getChatHistory') {
      return {
        ...answer,
        'messages': [
          FakeTdEngine.message(id: 152, chatId: 11, text: 'foreign row'),
          ...answer['messages'] as List,
        ],
      };
    }
    return answer;
  }
}

class _PendingTelegramCheck implements TelegramBotApi {
  final started = Completer<void>();
  final reply = Completer<Object?>();
  int closes = 0;

  @override
  Future<Object?> call(
    String method, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) {
    expect(method, 'getMe');
    started.complete();
    return reply.future;
  }

  @override
  void close() => closes++;
}

/// The Telegram bot carrier (M30) inside the controller.
void _telegramControllerTests() {
  group('Telegram bot carrier', () {
    Future<void> settle(List<MessengerController> controllers) async {
      for (var round = 0; round < 6; round++) {
        for (final controller in controllers) {
          await controller.retryUnacknowledgedMessagesNow();
          await controller.pollNow();
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<MessengerController> person(
      FakeTelegramBots hub,
      _FakeRelayClient relay,
      String name,
    ) async {
      final controller = await _createController(
        relayClient: relay,
        displayName: name,
        telegramNetwork: hub.network,
      );
      addTearDown(controller.dispose);
      return controller;
    }

    Future<void> connected(MessengerController controller) async {
      for (
        var i = 0;
        i < 200 &&
            controller.telegramChannel?.state != TelegramCarrierState.connected;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(controller.telegramChannel?.state, TelegramCarrierState.connected);
    }

    for (final change in ['remove', 'replace', 'offline', 'mode', 'reload']) {
      test('M30 a delayed bot check cannot undo $change', () async {
        final hub = FakeTelegramBots();
        final first = hub.addBot('first_conest_bot');
        final other = hub.addBot('other_conest_bot');
        final pending = _PendingTelegramCheck();
        final vault = _MemoryVaultStore();
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Owner',
          vaultStore: vault,
          telegramNetwork: TelegramNetwork(
            botApi: (token) =>
                token == first.token && !pending.started.isCompleted
                ? pending
                : hub.network.botApi(token),
          ),
        );
        addTearDown(controller.dispose);
        final result = expectLater(
          controller.enableTelegramCarrier(first.token),
          throwsStateError,
        );
        await pending.started.future.timeout(const Duration(seconds: 5));
        try {
          switch (change) {
            case 'remove':
              await controller.disableTelegramCarrier();
            case 'replace':
              await controller.enableTelegramCarrier(other.token);
              await connected(controller);
            case 'offline':
              final policy = controller.identity!.connectivity;
              await controller.updateGlobalConnectivity(
                policy.copyWith(onlineEnabled: false),
              );
              await controller.updateGlobalConnectivity(policy);
            case 'mode':
              await controller.setAppMode(AppMode.telegramOnly);
              await controller.setAppMode(AppMode.conest);
            case 'reload':
              await controller.initialize();
          }
        } finally {
          pending.reply.complete({
            'id': first.id,
            'username': first.username,
            'is_bot': true,
          });
        }
        await result;
        await controller.flushPendingChanges();
        final saved = (await vault.load()).carrierAccounts['telegram'];
        final expected = change == 'replace' ? other.id : null;
        expect(controller.telegramBotConfig?.botId, expected);
        expect(controller.telegramChannel?.config.botId, expected);
        expect(saved?['botId'], expected);
        expect(pending.closes, 1);
        expect(first.pollers, 0);
      });
    }

    test(
      'M30 failed replacement keeps the saved bot and its live channel',
      () async {
        final vault = _MemoryVaultStore();
        final hub = FakeTelegramBots();
        final first = hub.addBot('first_conest_bot');
        final other = hub.addBot('other_conest_bot');
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Owner',
          vaultStore: vault,
          telegramNetwork: hub.network,
        );
        addTearDown(controller.dispose);
        await controller.enableTelegramCarrier(first.token);
        await connected(controller);
        final channel = controller.telegramChannel;
        vault.failSaves = true;
        try {
          await expectLater(
            controller.enableTelegramCarrier(other.token),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          vault.failSaves = false;
        }
        expect(controller.telegramChannel, same(channel));
        expect(channel?.state, TelegramCarrierState.connected);
        expect(controller.telegramBotConfig?.botId, first.id);
        expect(
          (await vault.load()).carrierAccounts['telegram']?['botId'],
          first.id,
        );
        expect(other.pollers, 0);
      },
    );

    test(
      'M30 removing a bot cancels a staged setup before publication',
      () async {
        final vault = _DelayedVaultStore();
        final hub = FakeTelegramBots();
        final bot = hub.addBot('first_conest_bot');
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Owner',
          vaultStore: vault,
          telegramNetwork: hub.network,
        );
        addTearDown(controller.dispose);
        await controller.flushPendingChanges();
        final started = vault.writeStarted = Completer<void>();
        final release = vault.releaseWrite = Completer<void>();
        final result = expectLater(
          controller.enableTelegramCarrier(bot.token),
          throwsStateError,
        );
        await started.future.timeout(const Duration(seconds: 5));
        final removing = controller.disableTelegramCarrier();
        release.complete();
        await Future.wait([result, removing]);
        await controller.flushPendingChanges();
        expect(controller.telegramChannel, isNull);
        expect(controller.telegramBotConfig, isNull);
        expect((await vault.load()).carrierAccounts['telegram'], isNull);
        expect(bot.pollers, 0);
      },
    );

    test(
      'M30 online restart opens one fresh API and retires old rate waits',
      () async {
        final hub = FakeTelegramBots();
        final first = hub.addBot('first_conest_bot');
        final other = hub.addBot('other_conest_bot');
        var opens = 0;
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Owner',
          telegramNetwork: TelegramNetwork(
            botApi: (token) {
              opens++;
              return hub.network.botApi(token);
            },
          ),
        );
        addTearDown(controller.dispose);
        await controller.enableTelegramCarrier(first.token);
        await connected(controller);
        expect(opens, 2);
        final prior = controller.telegramChannel!;
        final policy = controller.identity!.connectivity;
        await controller.updateGlobalConnectivity(
          policy.copyWith(onlineEnabled: false),
        );
        expect(prior.state, TelegramCarrierState.stopped);
        expect(opens, 2);
        await controller.updateGlobalConnectivity(policy);
        await connected(controller);
        expect(opens, 3);
        expect(first.pollers, 1);
        await controller.enableTelegramCarrier(other.token);
        await connected(controller);
        final budget = controller.limiterForTesting(TransportKind.telegram)!;
        expect(first.pollers, 0);
        expect(other.pollers, 1);
        prior.onRateLimited!(const Duration(seconds: 60));
        expect(budget.isResting, isFalse);
        controller.telegramChannel!.onRateLimited!(const Duration(seconds: 60));
        expect(budget.isResting, isTrue);
      },
    );

    test('two contacts talk through their Telegram bots', () async {
      final hub = FakeTelegramBots();
      final aliceBot = hub.addBot('alice_conest_bot');
      final bobBot = hub.addBot('bob_conest_bot');
      final relay = _FakeRelayClient();
      final alice = await person(hub, relay, 'Alice');
      final bob = await person(hub, relay, 'Bob');
      await _pairControllers(alice, bob);
      expect(
        await alice.enableTelegramCarrier(aliceBot.token),
        'alice_conest_bot',
      );
      await bob.enableTelegramCarrier(bobBot.token);
      await connected(alice);
      await connected(bob);
      for (
        var round = 0;
        round < 20 &&
            bob.contacts.single.carrierAddress(TransportKind.telegram) == null;
        round++
      ) {
        await settle([alice, bob]);
      }
      expect(
        bob.contacts.single.carrierAddress(TransportKind.telegram),
        'alice_conest_bot',
      );

      relay.shouldFailStore = (_, _, _, _, _) => true;
      await bob.sendMessage(contact: bob.contacts.single, body: 'by telegram');
      final bobId = bob.identity!.deviceId;
      for (
        var round = 0;
        round < 80 &&
            !alice.messagesFor(bobId).any((m) => m.body == 'by telegram');
        round++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final received = alice
          .messagesFor(bobId)
          .singleWhere((m) => m.body == 'by telegram');
      expect(received.route, MessageRoute.telegramCarrier);
      // What went over Telegram is sealed: the text is not in it.
      expect(bobBot.sent.map((e) => e.$2).join(), isNot(contains('telegram')));

      relay.shouldFailStore = null;
      await alice.disableTelegramCarrier();
      expect(alice.telegramBotConfig, isNull);
      for (
        var round = 0;
        round < 10 &&
            bob.contacts.single.carrierAddress(TransportKind.telegram) != null;
        round++
      ) {
        await settle([alice, bob]);
      }
      expect(
        bob.contacts.single.carrierAddress(TransportKind.telegram),
        isNull,
      );
    });

    test('the bot account has one limiter that a flood wait rests', () async {
      final hub = FakeTelegramBots();
      final aliceBot = hub.addBot('alice_conest_bot');
      final relay = _FakeRelayClient();
      final alice = await person(hub, relay, 'Alice');
      expect(alice.limiterForTesting(TransportKind.telegram), isNull);
      await alice.enableTelegramCarrier(aliceBot.token);
      await connected(alice);
      final limiter = alice.limiterForTesting(TransportKind.telegram)!;
      expect(limiter.isResting, isFalse);
      // The channel is told of the wait Telegram names.
      alice.noteServerSlowDownForTesting(
        TransportKind.telegram,
        const Duration(seconds: 30),
      );
      expect(limiter.restRemaining.inSeconds, inInclusiveRange(29, 30));
      expect(limiter.nearLimit, isTrue);
      // The same limiter every time, also across re-enabling (a rest the
      // server asked for is not forgotten by switching the carrier off/on).
      expect(alice.limiterForTesting(TransportKind.telegram), same(limiter));
      await alice.disableTelegramCarrier();
      await alice.enableTelegramCarrier(aliceBot.token);
      expect(alice.limiterForTesting(TransportKind.telegram), same(limiter));
      expect(limiter.isResting, isTrue);
    });

    test('a mutual add works over Telegram alone', () async {
      final hub = FakeTelegramBots();
      final aliceBot = hub.addBot('alice_conest_bot');
      final bobBot = hub.addBot('bob_conest_bot');
      final relay = _FakeRelayClient();
      final alice = await person(hub, relay, 'Alice');
      final bob = await person(hub, relay, 'Bob');
      await alice.enableTelegramCarrier(aliceBot.token);
      await bob.enableTelegramCarrier(bobBot.token);
      await connected(alice);
      await connected(bob);
      relay.shouldFailStore = (_, _, _, _, _) => true;
      final aliceInvite = await alice.buildInvite();
      final bobInvite = await bob.buildInvite();
      expect(
        aliceInvite.carrierHints[TransportKind.telegram],
        'alice_conest_bot',
      );
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: bobInvite.encodePayload(),
        codephrase: '',
      );
      await bob.addContactFromInvite(
        alias: 'Alice',
        payload: aliceInvite.encodePayload(),
        codephrase: '',
      );
      for (
        var round = 0;
        round < 15 &&
            (alice.contacts.single.pairingState !=
                    ContactPairingState.accepted ||
                bob.contacts.single.pairingState !=
                    ContactPairingState.accepted);
        round++
      ) {
        await settle([alice, bob]);
        await alice.retryContactPairingNow(bob.identity!.deviceId);
        await bob.retryContactPairingNow(alice.identity!.deviceId);
      }
      expect(alice.contacts.single.pairingState, ContactPairingState.accepted);
      expect(bob.contacts.single.pairingState, ContactPairingState.accepted);
      expect(aliceBot.sent, isNotEmpty);
    });

    test('with Online off Telegram is not contacted', () async {
      final hub = FakeTelegramBots();
      final aliceBot = hub.addBot('alice_conest_bot');
      final alice = await person(hub, _FakeRelayClient(), 'Alice');
      await alice.enableTelegramCarrier(aliceBot.token);
      await connected(alice);
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(onlineEnabled: false),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final before = hub.calls.length;
      await expectLater(
        alice.enableTelegramCarrier(aliceBot.token),
        throwsStateError,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(hub.calls.length, before);
    });

    test('a wrong or revoked bot token is refused at setup', () async {
      final hub = FakeTelegramBots();
      final aliceBot = hub.addBot('alice_conest_bot');
      final alice = await person(hub, _FakeRelayClient(), 'Alice');
      await expectLater(
        alice.enableTelegramCarrier('not a token'),
        throwsArgumentError,
      );
      aliceBot.revoked = true;
      await expectLater(
        alice.enableTelegramCarrier(aliceBot.token),
        throwsStateError,
      );
      expect(alice.telegramBotConfig, isNull);
    });
  });

  group('Telegram client', () {
    final keys = TelegramApiKeys.parse(
      '424242',
      'abcdef0123456789abcdef0123456789',
    );

    Future<Directory> tempDirectory() async {
      final dir = await Directory.systemTemp.createTemp('conest-tg-');
      addTearDown(() => dir.delete(recursive: true));
      return dir;
    }

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 300 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue);
    }

    test('is hidden without keys or without TDLib', () async {
      final noKeys = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'A',
        tdEngineFactory: () => FakeTdEngine(),
      );
      addTearDown(noKeys.dispose);
      expect(noKeys.telegram.supported, isFalse);
      await expectLater(noKeys.telegram.enable(), throwsStateError);
      final noEngine = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'B',
        telegramApiKeys: keys,
      );
      addTearDown(noEngine.dispose);
      expect(noEngine.telegram.supported, isFalse);
      expect(noEngine.telegram.enabled, isFalse);
    });

    test(
      'Telegram-only starts without a Conest identity and closes on a disabled profile',
      () async {
        final root = await tempDirectory();
        final vault = _MemoryVaultStore();
        final engine = FakeTdEngine(loggedIn: true)..addChat(10, 'Standalone');
        final owner = await _createController(
          relayClient: _FakeRelayClient(),
          createIdentity: false,
          displayName: 'Standalone',
          vaultStore: vault,
          telegramApiKeys: keys,
          telegramDirectory: () async => root,
          tdEngineFactory: () => engine,
        );
        addTearDown(owner.dispose);
        expect(owner.identity, isNull);
        await owner.setAppMode(AppMode.telegramOnly);
        expect(owner.conestActive, isFalse);
        await owner.telegram.enable();
        await until(() => owner.telegram.client?.chats.containsKey(10) == true);
        final client = owner.telegram.client!;
        expect(client.auth, TgAuth.ready);
        expect(client.bridgeLogin, isNotNull);
        expect(owner.identity, isNull);
        expect(await client.sendText(10, 'standalone message'), isTrue);
        await until(
          () => client.messagesOf(10).any(
            (m) => m.content.text == 'standalone message' &&
                m.sendState.name == 'sent',
          ),
        );
        await owner.flushPendingChanges();
        final disabled = VaultSnapshot.empty().copyWith(
          appMode: AppMode.telegramOnly,
        );
        await vault.save(disabled);
        await owner.initialize();
        await until(() => owner.telegram.client == null && engine.closed);
        expect(owner.identity, isNull);
        expect(owner.telegram.enabled, isFalse);
        expect(client.messagesOf(10), isEmpty);
        expect((await vault.load()).carrierAccounts['telegramClient'], isNull);
      },
    );

    test('signs in, survives a restart, follows Online, logs out', () async {
      final dir = await tempDirectory();
      final vault = _MemoryVaultStore();
      final engines = <FakeTdEngine>[];
      Future<MessengerController> launch({bool loggedIn = false}) async {
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          vaultStore: vault,
          displayName: 'Alice',
          telegramApiKeys: keys,
          telegramDirectory: () async => dir,
          tdEngineFactory: () {
            final engine = FakeTdEngine(loggedIn: loggedIn)..addChat(10, 'Bob');
            engines.add(engine);
            return engine;
          },
        );
        return controller;
      }

      final alice = await launch();
      await alice.telegram.enable();
      final client = alice.telegram.client!;
      await until(() => client.auth == TgAuth.waitPhone);
      final key = engines.last.setParameters!['database_encryption_key'];
      expect((key as String).length, greaterThan(40));
      expect(
        engines.last.setParameters!['database_directory'],
        startsWith(dir.path),
      );
      await client.submitPhone('+15550001');
      await client.submitCode('12345');
      await until(() => client.auth == TgAuth.ready);
      await until(() => client.chats.containsKey(10));
      alice.dispose();

      // The next launch starts it again with the same database key.
      final again = await launch(loggedIn: true);
      addTearDown(again.dispose);
      expect(again.telegram.enabled, isTrue);
      await until(() => again.telegram.client?.auth == TgAuth.ready);
      expect(engines.last.setParameters!['database_encryption_key'], key);

      // Online off stops it; on starts it.
      await again.updateGlobalConnectivity(
        again.identity!.connectivity.copyWith(onlineEnabled: false),
      );
      await until(() => again.telegram.client == null);
      expect(again.telegram.enabled, isTrue);
      await again.updateGlobalConnectivity(
        again.identity!.connectivity.copyWith(onlineEnabled: true),
      );
      await until(() => again.telegram.client?.auth == TgAuth.ready);

      // Removing it logs out, deletes TDLib's files and forgets the key.
      final files = Directory('${dir.path}/telegram/db')
        ..createSync(recursive: true);
      File('${files.path}/td.binlog').writeAsStringSync('x');
      final engine = engines.last;
      await again.telegram.disable();
      expect(engine.requests.map((r) => r['@type']), contains('logOut'));
      expect(Directory('${dir.path}/telegram').existsSync(), isFalse);
      expect(again.telegram.enabled, isFalse);
      expect(again.telegram.client, isNull);
    });

    test('going offline cancels Telegram startup before TDLib opens', () async {
      final root = Completer<Directory>();
      final requested = Completer<void>();
      final engine = FakeTdEngine(loggedIn: true);
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        telegramApiKeys: keys,
        telegramDirectory: () {
          if (!requested.isCompleted) requested.complete();
          return root.future;
        },
        tdEngineFactory: () => engine,
      );
      addTearDown(alice.dispose);
      final enabling = alice.telegram.enable();
      await requested.future;
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(onlineEnabled: false),
      );
      root.complete(await tempDirectory());
      await enabling;
      expect(engine.requests, isEmpty);
      expect(alice.telegram.client, isNull);
      expect(alice.telegram.enabled, isTrue);
      await alice.updateGlobalConnectivity(
        alice.identity!.connectivity.copyWith(onlineEnabled: true),
      );
      await until(() => alice.telegram.client?.auth == TgAuth.ready);
    });

    test('turning it on again keeps the database key', () async {
      final dir = await tempDirectory();
      final engines = <FakeTdEngine>[];
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        telegramApiKeys: keys,
        telegramDirectory: () async => dir,
        tdEngineFactory: () {
          final engine = FakeTdEngine();
          engines.add(engine);
          return engine;
        },
      );
      addTearDown(alice.dispose);
      await alice.telegram.enable();
      await until(
        () => engines.isNotEmpty && engines.last.setParameters != null,
      );
      final key = engines.last.setParameters!['database_encryption_key'];
      await alice.telegram.stop();
      await alice.telegram.enable();
      await until(() => engines.last.setParameters != null);
      expect(engines.last.setParameters!['database_encryption_key'], key);
    });

    test(
      'Telegram-only mode keeps Conest dormant and the client running',
      () async {
        final dir = await tempDirectory();
        final alice = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          telegramApiKeys: keys,
          telegramDirectory: () async => dir,
          tdEngineFactory: () => FakeTdEngine(loggedIn: true),
        );
        addTearDown(alice.dispose);
        await alice.telegram.enable();
        await until(() => alice.telegram.client?.auth == TgAuth.ready);
        await alice.setAppMode(AppMode.telegramOnly);
        expect(alice.conestActive, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // Still running: this mode is the client.
        expect(alice.telegram.client?.auth, TgAuth.ready);
        // Another client-only mode stops it; Conest mode with Online off too.
        await alice.setAppMode(AppMode.xmppOnly);
        await until(() => alice.telegram.client == null);
        await alice.setAppMode(AppMode.telegramOnly);
        await until(() => alice.telegram.client?.auth == TgAuth.ready);
        await alice.setAppMode(AppMode.conest);
        await until(() => alice.telegram.client?.auth == TgAuth.ready);
      },
    );

    test('mods are saved in the vault', () async {
      final vault = _MemoryVaultStore();
      Future<MessengerController> launch() => _createController(
        relayClient: _FakeRelayClient(),
        vaultStore: vault,
        displayName: 'Alice',
        telegramApiKeys: keys,
        tdEngineFactory: () => FakeTdEngine(),
      );
      final alice = await launch();
      alice.telegram.mods.hiddenWords = ['spam'];
      alice.telegram.mods.install('{"id":"p","name":"P"}');
      await alice.telegram.saveMods();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      alice.dispose();
      final again = await launch();
      addTearDown(again.dispose);
      expect(again.telegram.mods.hiddenWords, ['spam']);
      expect(again.telegram.mods.plugins.single.id, 'p');
    });
  });

  group('Telegram client screens', () {
    final keys = TelegramApiKeys.parse(
      '424242',
      'abcdef0123456789abcdef0123456789',
    );

    Future<(MessengerController, FakeTdEngine)> start(
      WidgetTester tester, {
      bool loggedIn = false,
      bool createIdentity = true,
      PlatformBridge? platformBridge,
      void Function(FakeTdEngine engine)? seed,
    }) async {
      late MessengerController controller;
      final engine = FakeTdEngine(loggedIn: loggedIn);
      seed?.call(engine);
      await tester.runAsync(() async {
        final dir = await Directory.systemTemp.createTemp('conest-tg-ui-');
        addTearDown(() => dir.delete(recursive: true));
        controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          createIdentity: createIdentity,
          platformBridge: platformBridge,
          telegramApiKeys: keys,
          telegramDirectory: () async => dir,
          tdEngineFactory: () => engine,
        );
      });
      addTearDown(controller.dispose);
      return (controller, engine);
    }

    Widget host(Widget child) => MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: SingleChildScrollView(child: child)),
    );

    Future<void> settleUi(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
    }

    test('M30 Telegram alerts respect quiet hours and master suppression', () async {
      final root = _tempDirRemovedAfterTest('tg-local-notice-');
      final bridge = _TelegramSystemAlerts();
      addTearDown(bridge.taps.close);
      final engine = FakeTdEngine(loggedIn: true)..addChat(10, 'Private chat');
      final owner = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        nowProvider: () => DateTime(2026, 12, 27, 23),
        telegramApiKeys: keys,
        telegramDirectory: () async => root,
        tdEngineFactory: () => engine,
        platformBridge: bridge,
      );
      addTearDown(owner.dispose);
      await owner.updateQuietHours(const QuietHours(enabled: true));
      await owner.telegram.enable();
      await _waitForIroh(() => owner.telegram.client?.chats[10] != null);
      final login = owner.telegram.client!.bridgeLogin!;
      await owner.telegram.setNotificationsEnabled(login, true);
      bridge.incoming(engine, 101);
      await _waitForIroh(() => bridge.shown.isNotEmpty);
      final shown = bridge.shown.single;
      expect(shown.title, 'Telegram');
      expect(shown.body, isNot(contains('private message')));
      expect(shown.senderName, isNull);
      expect(shown.selfName, isNull);
      expect(shown.recentMessages, isEmpty);
      expect(shown.throughMessageId, isNull);
      expect(shown.replyLabel, isNull);
      expect(shown.markReadLabel, isNull);
      expect(shown.silent, isTrue);
      await owner.updateNotificationsEnabled(false);
      expect(bridge.dismissed, contains(shown.conversationId));
      expect(owner.telegram.takeNotification(shown.conversationId), isNull);
      bridge.incoming(engine, 102);
      await Future<void>.delayed(Duration.zero);
      expect(bridge.shown, hasLength(1));
    });

    testWidgets('M30 a standalone Telegram alert opens the live chat once', (
      tester,
    ) async {
      final bridge = _TelegramSystemAlerts();
      addTearDown(bridge.taps.close);
      final (owner, engine) = await start(
        tester,
        loggedIn: true,
        createIdentity: false,
        platformBridge: bridge,
        seed: (engine) => engine.addChat(10, 'Private room'),
      );
      await tester.runAsync(() async {
        await owner.setAppMode(AppMode.telegramOnly);
        await owner.telegram.enable();
        await _waitForIroh(() => owner.telegram.client?.chats[10] != null);
      });
      await tester.pumpWidget(host(TelegramClientPanel(controller: owner)));
      final alerts = find.byKey(const ValueKey('telegram-notifications'));
      expect(tester.widget<SwitchListTile>(alerts).value, isFalse);
      await tester.ensureVisible(alerts);
      await tester.tap(alerts);
      await settleUi(tester);
      expect(owner.telegram.notificationsEnabled, isTrue);
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TelegramHomeScreen(
          controller: owner,
          palette: app.ConestPalette(),
        ),
      ));
      await tester.runAsync(() async {
        bridge.incoming(engine, 100);
        await _waitForIroh(() => bridge.shown.isNotEmpty);
      });
      expect(owner.identity, isNull);
      final token = bridge.shown.single.conversationId;
      bridge.taps.add(token);
      await tester.pumpAndSettle();
      expect(find.byType(TelegramChatScreen), findsOneWidget);
      expect(bridge.dismissed, contains(token));
      await tester.pageBack();
      await tester.pumpAndSettle();
      bridge.taps.add(token);
      await tester.pumpAndSettle();
      expect(find.byType(TelegramChatScreen), findsNothing);
      expect(engine.requests.where((r) => r['@type'] == 'openChat'), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('M30 restarting a closed Telegram engine retires its login form', (
      tester,
    ) async {
      final owner = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('tg-local-retry-');
        addTearDown(() => root.delete(recursive: true));
        final controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Standalone',
          createIdentity: false,
          telegramApiKeys: keys,
          telegramDirectory: () async => root,
          tdEngineFactory: () => FakeTdEngine(),
        );
        await controller.setAppMode(AppMode.telegramOnly);
        await controller.telegram.enable();
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.waitPhone);
        return controller;
      }))!;
      addTearDown(owner.dispose);
      await tester.pumpWidget(host(TelegramClientPanel(controller: owner)));
      await settleUi(tester);
      final first = owner.telegram.client!;
      final engine = first.engine as FakeTdEngine;
      final phone = find.byKey(const ValueKey('telegram-phone-field'));
      await tester.enterText(phone, '+15550001');
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateClosed'},
      });
      await settleUi(tester);
      expect(phone, findsNothing);
      expect(owner.telegram.client, same(first));
      await expectLater(first.submitPhone('+15550001'), throwsStateError);
      await tester.tap(find.byKey(const ValueKey('telegram-restart-sign-in')));
      await settleUi(tester);
      expect(engine.closed, isTrue);
      final next = owner.telegram.client!;
      expect(next, isNot(same(first)));
      expect(next.databaseKey, first.databaseKey);
      expect(next.databaseDirectory, first.databaseDirectory);
      expect(next.auth, TgAuth.waitPhone);
      expect(tester.widget<TextField>(phone).controller!.text, isEmpty);
      for (final instance in [engine, next.engine as FakeTdEngine]) {
        expect(instance.requests.map((r) => r['@type']),
            isNot(contains('setAuthenticationPhoneNumber')));
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('M30 local account picker detaches old Telegram controls', (
      tester,
    ) async {
      final controller = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('tg-local-picker-');
        addTearDown(() => root.delete(recursive: true));
        final owner = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Standalone',
          createIdentity: false,
          telegramApiKeys: keys,
          telegramDirectory: () async => root,
          tdEngineFactory: () =>
              FakeTdEngine(loggedIn: true)..addChat(10, 'Standalone'),
        );
        await owner.setAppMode(AppMode.telegramOnly);
        await owner.telegram.enable();
        await _waitForIroh(() => owner.telegram.client?.bridgeLogin != null);
        return owner;
      }))!;
      addTearDown(controller.dispose);
      await tester.pumpWidget(host(TelegramClientPanel(controller: controller)));
      await settleUi(tester);
      final service = controller.telegram;
      final initial = service.client!;
      final relay = find.byKey(const ValueKey('telegram-relay-saved'));
      final stale = tester.widget<SwitchListTile>(relay).onChanged!;
      final first = find.byKey(const ValueKey('telegram-account-1'));
      final second = find.byKey(const ValueKey('telegram-account-2'));
      expect(tester.widget<ChoiceChip>(first).selected, isTrue);
      await tester.tap(find.byKey(const ValueKey('telegram-account-add')));
      await settleUi(tester);
      expect(tester.widget<ChoiceChip>(second).selected, isTrue);
      expect(relay, findsNothing);
      expect(service.client!.databaseKey, isNot(initial.databaseKey));
      stale(true);
      await tester.tap(first);
      await settleUi(tester);
      expect(tester.widget<ChoiceChip>(first).selected, isTrue);
      expect(service.client!.databaseKey, initial.databaseKey);
      stale(true);
      expect(tester.widget<SwitchListTile>(relay).value, isFalse);
      expect(service.bridge.savedMessages, isFalse);
      expect(controller.identity, isNull);

      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TelegramHomeScreen(
          controller: controller,
          palette: app.ConestPalette(),
        ),
      ));
      await settleUi(tester);
      final origin = service.client!;
      final login = origin.bridgeLogin!;
      final draft = origin.saveDraft(login, 10, 'Private draft')!;
      Future<void> switchFromHome() async {
        await tester.tap(find.byKey(const ValueKey('telegram-home-accounts')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('telegram-home-account-2')));
        await tester.pumpAndSettle();
        expect(find.text('Private draft'), findsNothing);
      }

      await switchFromHome();
      await tester.tap(find.byKey(const ValueKey('telegram-account-cancel')));
      await tester.pumpAndSettle();
      expect(service.client, same(origin));
      expect(origin.bridgeLogin, same(login));
      expect(origin.draftOf(10), same(draft));
      await switchFromHome();
      await tester.tap(find.byKey(const ValueKey('telegram-discard-before-switch')));
      await tester.pumpAndSettle();
      await settleUi(tester);
      expect(service.accounts.last.selected, isTrue);
      expect(service.client!.databaseKey, isNot(initial.databaseKey));
      expect(service.client!.bridgeLogin, isNotNull);
      expect(service.client!.draftOf(10), isNull);
      expect(origin.bridgeLogin, isNull);
      expect(origin.saveDraft(login, 10, 'Retired'), isNull);
      expect(controller.identity, isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    for (final failure in ['getMe', 'chatListMain', 'chatListArchive']) {
      testWidgets('Telegram manually retries only failed startup $failure', (
        tester,
      ) async {
        final engine = _HeldChatEngine()..addChat(10, 'Current');
        if (failure == 'getMe') {
          engine.refuseOpen = failure;
        } else {
          engine.refuseList = failure;
        }
        final client = TelegramClient(
          engine: engine,
          keys: keys!,
          databaseDirectory: '/tmp/fake/db',
          filesDirectory: '/tmp/fake/files',
          databaseKey: base64Encode(List<int>.filled(32, 1)),
        );
        addTearDown(client.dispose);
        await client.start();
        await tester.pumpWidget(MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: TelegramChatList(client: client, open: (_) {})),
        ));
        await tester.pumpAndSettle();
        if (failure == 'chatListArchive') {
          expect(find.text('Current'), findsOneWidget);
        }
        final retry = find.byKey(const ValueKey('telegram-retry-list'));
        expect(retry, findsOneWidget);
        expect(find.textContaining('offline detail'), findsNothing);
        client.refresh();
        await tester.pumpAndSettle();
        expect(engine.count('getMe'), 1);
        expect(engine.count('loadChats'), failure == 'getMe' ? 0 : 2);
        engine.refuseList = engine.refuseOpen = null;
        final resume = tester.widget<TextButton>(retry).onPressed!;
        resume();
        resume();
        await tester.pumpAndSettle();
        expect(find.text('Current'), findsOneWidget);
        expect(retry, findsNothing);
        resume();
        await tester.pumpAndSettle();
        expect(engine.count('getMe'), failure == 'getMe' ? 2 : 1);
        for (final list in ['chatListMain', 'chatListArchive']) {
          expect(engine.requests.where((r) => r['@type'] == 'loadChats' &&
              (r['chat_list'] as Map)['@type'] == list),
              hasLength(list == failure ? 2 : 1));
        }
        // A later failure belongs to a different startup, even when the
        // engine returns the same actor. Its retry cannot be consumed here.
        engine.refuseOpen = 'getMe';
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'},
        });
        await tester.pumpAndSettle();
        expect(retry, findsOneWidget);
        final before = engine.count('getMe');
        resume();
        await tester.pumpAndSettle();
        expect(engine.count('getMe'), before);
        expect(retry, findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('settings imports only a confirmed current Telegram name', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final (owner, engine) = await start(tester, loggedIn: true);
      await tester.runAsync(() async {
        await owner.telegram.enable();
        await _waitForIroh(() => owner.telegram.client?.ownNameRevision != null);
      });
      UpdateService updates(UpdateChannel channel) => UpdateService(
        buildInfo: ConestBuildInfo(appName: 'Conest', packageName: 'test', version: '1',
          buildNumber: '1', channel: channel, isDebugBuild: true),
        targetPlatform: UpdateTargetPlatform.unsupported,
        applicationSupportDirectoryProvider: () async => Directory.systemTemp,
        tempDirectoryProvider: () async => Directory.systemTemp,
        exitCallback: (_) {},
      );
      final stable = updates(UpdateChannel.stable);
      final canary = updates(UpdateChannel.canary);
      final theme = app.ConestThemeController.memory();
      addTearDown(stable.dispose);
      addTearDown(canary.dispose);
      addTearDown(theme.dispose);
      Widget settings(UpdateService updates) => MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: app.SettingsDialog(
          key: ValueKey(updates), controller: owner, updateService: updates,
          themeController: theme, palette: app.ConestPalette(),
        )),
      );
      await tester.pumpWidget(settings(stable));
      await tester.pump();
      final button = find.byKey(const ValueKey('import-telegram-name'));
      expect(button, findsNothing);
      await tester.pumpWidget(settings(canary));
      await tester.pump();
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(owner.identity!.displayName, 'Alice');
      expect(find.text('Me Self'), findsOneWidget);
      engine.emit({'@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateLoggingOut'}});
      await settleUi(tester);
      expect(find.text('Me Self'), findsNothing);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(owner.identity!.displayName, 'Alice');
      engine.emit({'@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'}});
      await tester.runAsync(() => _waitForIroh(() => owner.telegram.client?.ownNameRevision != null));
      await settleUi(tester);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.runAsync(() => owner.updateDisplayName('Other'));
      await settleUi(tester);
      expect(find.text('Me Self'), findsNothing);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(owner.identity!.displayName, 'Other');
      await tester.runAsync(() => owner.updateDisplayName('Alice'));
      await settleUi(tester);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save').last);
      await settleUi(tester);
      expect(owner.identity!.displayName, 'Me Self');
      final field = find.byKey(const ValueKey('settings-profile-name'));
      await tester.ensureVisible(field);
      await tester.enterText(field, 'Unsaved');
      await tester.pump();
      expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
      expect(owner.identity!.displayName, 'Me Self');
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets(
      'a plugin is installed only after the user sees its permissions',
      (tester) async {
        final (controller, _) = await start(tester, loggedIn: true);
        await tester.runAsync(controller.telegram.enable);
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramModsScreen(controller: controller),
          ),
        );
        await tester.enterText(
          find.byKey(const ValueKey('telegram-plugin-source')),
          '{"id":"tidy","name":"Tidy","permissions":["editOutgoing"],'
          '"rules":[{"do":"replace","from":"a","to":"b"}]}',
        );
        await tester.ensureVisible(
          find.byKey(const ValueKey('telegram-plugin-install')),
        );
        await tester.tap(find.byKey(const ValueKey('telegram-plugin-install')));
        await tester.pumpAndSettle();
        expect(find.text('Install Tidy?'), findsOneWidget);
        expect(find.textContaining('change what you send'), findsOneWidget);
        expect(controller.telegram.mods.plugins, isEmpty);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(controller.telegram.mods.plugins, isEmpty);
        await tester.tap(find.byKey(const ValueKey('telegram-plugin-install')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('telegram-plugin-confirm')));
        await tester.pumpAndSettle();
        expect(controller.telegram.mods.plugins.single.id, 'tidy');
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets('the panel follows its replacement account and forgets the old form', (tester) async {
      final (first, _) = await start(tester);
      final (second, _) = await start(tester);
      await tester.runAsync(first.telegram.enable);
      await tester.runAsync(second.telegram.enable);
      await tester.pumpWidget(host(TelegramClientPanel(controller: first)));
      await settleUi(tester);
      final phone = find.byKey(const ValueKey('telegram-phone-field'));
      await tester.enterText(phone, '+15550001');
      await tester.pumpWidget(host(TelegramClientPanel(controller: second)));
      expect(tester.widget<TextField>(phone).controller!.text, isEmpty);
      await tester.runAsync(() => second.telegram.client!.submitPhone('+15550002'));
      await settleUi(tester);
      expect(find.byKey(const ValueKey('telegram-code-field')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('the panel returns from QR without submitting a blank phone', (tester) async {
      final (controller, engine) = await start(tester);
      await tester.runAsync(controller.telegram.enable);
      await tester.pumpWidget(host(TelegramClientPanel(controller: controller)));
      await settleUi(tester);
      await tester.tap(find.byKey(const ValueKey('telegram-qr-login')));
      await settleUi(tester);
      expect(find.byKey(const ValueKey('telegram-qr')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('telegram-back-to-phone')));
      await settleUi(tester);
      expect(engine.requests.map((r) => r['@type']), isNot(contains('setAuthenticationPhoneNumber')));
      await tester.enterText(find.byKey(const ValueKey('telegram-phone-field')), '+15550001');
      await tester.tap(find.byKey(const ValueKey('telegram-phone-continue')));
      await settleUi(tester);
      expect(find.byKey(const ValueKey('telegram-code-field')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('the panel signs in step by step', (tester) async {
      final (controller, _) = await start(tester);
      await tester.pumpWidget(
        host(TelegramClientPanel(controller: controller)),
      );
      await tester.tap(find.byKey(const ValueKey('telegram-client-switch')));
      await settleUi(tester);
      expect(
        find.byKey(const ValueKey('telegram-phone-field')),
        findsOneWidget,
      );
      expect(find.textContaining('unofficial'), findsWidgets);
      await tester.enterText(
        find.byKey(const ValueKey('telegram-phone-field')),
        '+15550001',
      );
      await tester.tap(find.byKey(const ValueKey('telegram-phone-continue')));
      await settleUi(tester);
      expect(find.byKey(const ValueKey('telegram-code-field')), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('telegram-code-field')),
        '00000',
      );
      await tester.tap(find.byKey(const ValueKey('telegram-code-continue')));
      await settleUi(tester);
      expect(find.byKey(const ValueKey('telegram-auth-error')), findsOneWidget);
      expect(find.text('PHONE_CODE_INVALID'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('telegram-code-field')),
        '12345',
      );
      await tester.tap(find.byKey(const ValueKey('telegram-code-continue')));
      await settleUi(tester);
      expect(find.byKey(const ValueKey('telegram-signed-in')), findsOneWidget);
      expect(find.textContaining('Me Self'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('the panel is absent without keys', (tester) async {
      late MessengerController controller;
      await tester.runAsync(() async {
        controller = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Alice',
          tdEngineFactory: () => FakeTdEngine(),
        );
      });
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        host(TelegramClientPanel(controller: controller)),
      );
      expect(
        find.byKey(const ValueKey('telegram-client-switch')),
        findsNothing,
      );
    });

    Future<(MessengerController, _HeldChatEngine)> openFixture(
      WidgetTester tester, {
      String? hold,
      int? holdHistoryAfter,
      String sponsorText = 'Sponsored text',
      bool writable = false,
      bool groupChat = false,
      bool canary = false,
      bool nested = false,
      int? inboxMarker,
      List<Map<String, dynamic>>? rows,
      _HeldChatEngine? replacement,
      PlatformBridge? platformBridge,
      Directory? telegramRoot,
    }) async {
      final engine = _HeldChatEngine()
        ..hold = hold
        ..holdHistoryAfter = holdHistoryAfter;
      var created = false;
      engine.addChat(
        11,
        'Second',
        messages: [
          FakeTdEngine.message(id: 200, chatId: 11, text: 'another chat'),
        ],
      );
      final selected = engine.addChat(
        10,
        'Channel',
        type: groupChat ? 'group' : writable ? 'private' : 'channel',
        unread: 1,
        messages:
            rows ??
            [
              FakeTdEngine.message(id: 100, chatId: 10, text: 'first'),
              if (writable)
                FakeTdEngine.message(
                  id: 101,
                  chatId: 10,
                  text: 'mine',
                  outgoing: true,
                  sender: 1,
                ),
            ],
      );
      if (inboxMarker != null) {
        selected['last_read_inbox_message_id'] = inboxMarker;
      }
      engine.sponsored.add({
        '@type': 'sponsoredMessage',
        'message_id': 9,
        'title': 'Brand',
        'content': {
          '@type': 'messageText',
          'text': {'text': sponsorText},
        },
      });
      final controller = (await tester.runAsync(() async {
        final dir = telegramRoot ??
            await Directory.systemTemp.createTemp('tg-held-open-');
        if (telegramRoot == null) addTearDown(() => dir.delete(recursive: true));
        final c = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'Owner',
          platformBridge: platformBridge,
          telegramApiKeys: keys,
          telegramDirectory: () async => dir,
          tdEngineFactory: () {
            if (created) return replacement;
            created = true;
            return engine;
          },
        );
        addTearDown(c.dispose);
        await c.telegram.enable();
        await _waitForIroh(
          () => c.telegram.client?.chats.containsKey(10) == true,
        );
        return c;
      }))!;
      final screen = TelegramChatScreen(
        controller: controller,
        chatId: 10,
        canaryFeatures: canary,
      );
      Widget wrapNavigator(Widget child) => Navigator(
        onGenerateRoute: (_) => MaterialPageRoute<void>(builder: (_) => child),
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: nested ? wrapNavigator(wrapNavigator(screen)) : screen,
        ),
      );
      await tester.pumpAndSettle();
      return (controller, engine);
    }

    testWidgets('Courier keeps provider chats in the desktop conversation pane', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1250, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final (owner, engine) = await start(
        tester,
        loggedIn: true,
        seed: (engine) {
          for (final id in [10, 11]) {
            engine.addChat(
              id,
              'Room $id',
              type: 'private',
              messages: [
                FakeTdEngine.message(id: id, chatId: id, text: 'Hello $id'),
              ],
            );
          }
        },
      );
      await tester.runAsync(() async {
        await owner.telegram.enable();
        await _waitForIroh(
          () => owner.telegram.client?.selfUserId == 1 &&
              owner.telegram.client?.chats.length == 2,
        );
      });
      final theme = app.ConestThemeController.memory();
      final updates = _createUpdateService();
      addTearDown(theme.dispose);
      addTearDown(updates.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: app.HomeScreen(
            controller: owner,
            updateService: updates,
            buildInfo: _createBuildInfo(),
            themeController: theme,
            palette: app.ConestPalette(),
          ),
        ),
      );
      final sidebar = find.byKey(const ValueKey('courier-chat-list'));
      final draft = find.byKey(const ValueKey('telegram-composer'));
      await tester.tap(find.text('Room 10'));
      await tester.pumpAndSettle();
      expect(sidebar, findsOneWidget);
      expect(
        tester.getRect(draft).left,
        greaterThan(tester.getRect(sidebar).right),
      );
      await tester.enterText(draft, 'private draft');
      tester.view.physicalSize = const Size(700, 800);
      await tester.pumpAndSettle();
      expect(sidebar, findsNothing);
      expect(find.text('private draft'), findsOneWidget);
      tester.view.physicalSize = const Size(1250, 800);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Room 11'));
      await tester.pumpAndSettle();
      expect(find.text('private draft'), findsNothing);
      expect(find.byKey(const ValueKey('telegram-message-11')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(draft, findsNothing);
      expect(sidebar, findsOneWidget);
      await tester.tap(find.text('Room 10'));
      await tester.pumpAndSettle();
      await tester.enterText(draft, 'Keep only in this login');
      await tester.tap(find.descendant(of: sidebar, matching: find.text('Room 10')));
      await tester.pumpAndSettle();
      expect(find.text('Keep only in this login'), findsOneWidget);
      final client = owner.telegram.client!;
      final previous = client.bridgeLogin;
      expect(previous, isNotNull);
      await tester.runAsync(() async {
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateWaitPhoneNumber'},
        });
        await _waitForIroh(() => client.auth == TgAuth.waitPhone);
      });
      await tester.pumpAndSettle();
      expect(find.text('Keep only in this login'), findsNothing);
      await tester.runAsync(() async {
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'},
        });
        await _waitForIroh(
          () => client.bridgeLogin != null &&
              !identical(client.bridgeLogin, previous) &&
              client.chats.containsKey(10),
        );
      });
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: sidebar, matching: find.text('Room 10')));
      await tester.pumpAndSettle();
      expect(draft, findsOneWidget);
      expect(find.text('Keep only in this login'), findsNothing);
      await tester.tap(find.text('LAN lobby'));
      await tester.pumpAndSettle();
      expect(draft, findsNothing);
      expect(find.byTooltip('Broadcast'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('M30 standalone history search keeps drafts and unread state', (
      tester,
    ) async {
      final (owner, engine) = await start(
        tester,
        loggedIn: true,
        createIdentity: false,
        seed: (fake) => fake.addChat(
          10,
          'Group',
          type: 'group',
          unread: 2,
          messages: [
            FakeTdEngine.message(
              id: 1,
              chatId: 10,
              text: 'Needle in older page',
            ),
            for (var id = 2; id <= 50; id++)
              FakeTdEngine.message(id: id, chatId: 10, text: 'Message $id'),
            FakeTdEngine.message(id: 51, chatId: 10, text: 'Needle hidden'),
            FakeTdEngine.message(id: 52, chatId: 10, text: 'Recent needle'),
          ],
        ),
      );
      await tester.runAsync(() async {
        await owner.setAppMode(AppMode.telegramOnly);
        await owner.telegram.enable();
        await _waitForIroh(() => owner.telegram.client?.chats[10] != null);
      });
      final client = owner.telegram.client!;
      client.mods.hiddenWords = ['hidden'];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(
            controller: owner,
            chatId: 10,
            canaryFeatures: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(owner.identity, isNull);
      final composer = find.byKey(const ValueKey('telegram-composer'));
      await tester.enterText(composer, 'unsent');
      final before = engine.requests.length;
      final marker = client.chats[10]!.unread;
      await tester.tap(find.byKey(const ValueKey('telegram-chat-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-search-history')));
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('telegram-history-query'));
      await tester.enterText(field, '  NEEDLE ');
      await tester.pumpAndSettle();
      expect(find.text('Recent needle'), findsOneWidget);
      expect(find.text('Needle hidden'), findsNothing);
      expect(find.text('Needle in older page'), findsNothing);
      expect(engine.requests, hasLength(before));
      await tester.tap(find.byKey(const ValueKey('telegram-earlier-next')));
      await tester.pumpAndSettle();
      expect(find.text('Recent needle'), findsNothing);
      expect(find.text('Needle in older page'), findsOneWidget);
      expect(find.text('Message 2'), findsNothing);
      expect(client.visibleMessage(10, 1), isNull);
      await tester.tap(find.byKey(const ValueKey('telegram-history-clear')));
      await tester.pumpAndSettle();
      expect(find.text('Message 2'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('unsent'), findsOneWidget);
      expect(client.chats[10]!.unread, marker);
      final request = engine.requests.skip(before).single;
      expect(request['@type'], 'getChatHistory');
      expect(request['from_message_id'], 3);
      expect(request.containsKey('query'), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('M30 Telegram search drops edits and retired pages', (
      tester,
    ) async {
      final (_, engine) = await openFixture(
        tester,
        canary: true,
        writable: true,
      );
      await tester.tap(find.byKey(const ValueKey('telegram-chat-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-search-history')));
      await tester.pumpAndSettle();
      final query = find.byKey(const ValueKey('telegram-history-query'));
      await tester.enterText(query, 'firs');
      await tester.pumpAndSettle();
      expect(find.text('first'), findsOneWidget);
      engine.hold = 'getChatHistory';
      await tester.tap(find.byKey(const ValueKey('telegram-earlier-next')));
      await tester.pump();
      expect(engine.entered.isCompleted, isTrue);
      engine.emit({
        '@type': 'updateMessageEdited',
        'chat_id': 10,
        'message_id': 100,
        'edit_date': 1790000001,
      });
      await tester.pumpAndSettle();
      expect(query, findsNothing);
      expect(find.text('first'), findsNothing);
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(query, findsNothing);
      expect(find.text('first'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Telegram canary stops ineffective older-page requests at the raw cap',
      (tester) async {
        final (owner, engine) = await openFixture(
          tester,
          canary: true,
          rows: [
            for (var i = 1; i <= 450; i++)
              FakeTdEngine.message(
                id: i,
                chatId: 10,
                text: i == 450 ? 'visible' : 'filtered',
              ),
          ],
        );
        final client = owner.telegram.client!;
        client.mods.hiddenWords = ['filtered'];
        client.mods.deletedNotice = false;
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'unread_count': 0,
        });
        await tester.pumpAndSettle();
        final older = find.byKey(const ValueKey('telegram-load-older'));
        final stale = tester.widget<TextButton>(older).onPressed!;
        for (var i = 0; i < 7; i++) {
          await tester.tap(older);
          await tester.pumpAndSettle();
        }
        expect(engine.count('getChatHistory'), 8);
        expect(client.messagesOf(10).single.id, 450);
        expect(client.historyComplete(10), isFalse);
        stale();
        await tester.pumpAndSettle();
        expect(engine.count('getChatHistory'), 8);
        expect(older, findsNothing);
        expect(
          find.text('This chat has reached its limit of 400 loaded messages.'),
          findsOneWidget,
        );
        engine.emit({
          '@type': 'updateDeleteMessages',
          'chat_id': 10,
          'message_ids': [449],
          'is_permanent': true,
        });
        await tester.pumpAndSettle();
        expect(older, findsOneWidget);
        await tester.tap(older);
        await tester.pumpAndSettle();
        expect(engine.count('getChatHistory'), 9);
        expect(older, findsNothing);
        expect(client.historyComplete(10), isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('Telegram ordinary reaction keeps its count and menu', (
      tester,
    ) async {
      final (_, engine) = await openFixture(tester);
      engine.emit({
        '@type': 'updateMessageInteractionInfo',
        'chat_id': 10,
        'message_id': 100,
        'interaction_info': {
          'reactions': [
            {
              'type': {'@type': 'reactionTypeEmoji', 'emoji': '👍'},
              'total_count': 2,
            },
          ],
        },
      });
      await tester.pumpAndSettle();
      final reaction = find.text('👍 2');
      expect(reaction, findsOneWidget);
      await tester.longPress(reaction);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('telegram-react-👍')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final rtl in [false, true]) {
      testWidgets('Telegram canary narrow reactions rtl=$rtl', (tester) async {
        tester.view.physicalSize = const Size(320, 844);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 1.4;
        tester.platformDispatcher.localesTestValue = [
          Locale(rtl ? 'ar' : 'en'),
        ];
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(tester.platformDispatcher.clearLocalesTestValue);
        const icons = [
          '👍',
          '❤',
          '😂',
          '😮',
          '😢',
          '🎉',
          '🔥',
          '👏',
          '🏆',
          '👋',
          '❤️‍🔥',
          '😊',
          '🥳',
          '💯',
          '🚀',
          '🥰',
        ];
        final (_, engine) = await openFixture(
          tester,
          canary: true,
          rows: [
            {
              ...FakeTdEngine.message(id: 100, chatId: 10, text: 'example'),
              'edit_date': 1790000050,
              'interaction_info': {
                'reactions': [
                  for (final icon in icons)
                    {
                      'type': {'@type': 'reactionTypeEmoji', 'emoji': icon},
                      'total_count': 1234,
                    },
                ],
              },
            },
          ],
        );
        final bubble = find.byKey(const ValueKey('telegram-message-100'));
        expect(
          Directionality.of(tester.element(bubble)),
          rtl ? TextDirection.rtl : TextDirection.ltr,
        );
        expect(tester.takeException(), isNull);
        final data = tester
            .widgetList<Text>(
              find.descendant(of: bubble, matching: find.byType(Text)),
            )
            .map((text) => text.data)
            .join(' ')
            .replaceAll('\u00a0', ' ');
        for (final icon in icons) {
          expect(data, contains('$icon 1234'));
        }
        final l10n = AppLocalizations.of(tester.element(bubble));
        expect(data, contains(l10n.xmppEdited));
        expect(tester.getRect(bubble).width, lessThanOrEqualTo(320));
        expect(engine.count('getChatHistory'), 1);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final scenario in [
      'live',
      'account',
      'chat',
      'delete',
      'dismiss',
      'overlay',
      'inactive',
      'displayed edit',
      'displayed logout',
    ]) {
      testWidgets('Telegram earlier viewer $scenario', (tester) async {
        final (owner, engine) = await openFixture(
          tester,
          writable: true,
          canary: true,
          nested: true,
          rows: [
            for (var i = 1; i <= 500; i++)
              FakeTdEngine.message(
                id: i,
                chatId: 10,
                text: i > 100 && i < 500 ? 'filtered' : 'm$i',
              ),
          ],
        );
        final client = owner.telegram.client!;
        client.mods.hiddenWords = ['filtered'];
        for (var i = 0; i < 7; i++) {
          await client.loadOlder(10);
        }
        await tester.pumpAndSettle();
        final composer = find.byKey(const ValueKey('telegram-composer'));
        await tester.enterText(composer, 'draft in progress');
        final reads = engine.historyReads;
        final earlier = find.byKey(const ValueKey('telegram-earlier-open'));
        expect(earlier, findsOneWidget);
        engine.hold = 'getChatHistory';
        await tester.tap(earlier);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(engine.entered.isCompleted, isTrue);
        final context = tester.element(find.text('Earlier messages'));
        final nav = Navigator.of(context);
        switch (scenario) {
          case 'inactive':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
          case 'live':
            engine.emit({
              '@type': 'updateNewMessage',
              'message': FakeTdEngine.message(
                id: 501,
                chatId: 10,
                text: 'latest',
              ),
            });
          case 'account':
            engine.emit({
              '@type': 'updateAuthorizationState',
              'authorization_state': {'@type': 'authorizationStateClosed'},
            });
          case 'chat':
            engine.emit({
              '@type': 'updateNewChat',
              'chat': engine.addChat(10, 'replacement'),
            });
          case 'delete':
            engine.emit({
              '@type': 'updateDeleteMessages',
              'chat_id': 10,
              'message_ids': [99],
              'is_permanent': true,
            });
          case 'dismiss':
            nav.pop();
          case 'overlay':
            unawaited(
              showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(title: Text('Dialog')),
              ),
            );
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        engine.released.complete();
        await tester.pumpAndSettle();
        expect(engine.historyReads, reads);
        expect(engine.count('openChat'), 1);
        expect(engine.count('closeChat'), 0);
        if (scenario == 'inactive') {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pumpAndSettle();
        }
        if (scenario.startsWith('displayed')) {
          expect(find.text('m100'), findsOneWidget);
          engine.emit(
            scenario == 'displayed edit'
                ? {
                    '@type': 'updateMessageContent',
                    'chat_id': 10,
                    'message_id': 100,
                    'new_content': {'@type': 'messageText'},
                  }
                : {
                    '@type': 'updateAuthorizationState',
                    'authorization_state': {
                      '@type': 'authorizationStateClosed',
                    },
                  },
          );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('telegram-earlier-next')),
            findsNothing,
          );
        }
        if (scenario == 'live') {
          expect(find.text('m100'), findsOneWidget);
          expect(client.messagesOf(10).last.id, 501);
          expect(client.visibleMessage(10, 100), isNull);
          await tester.tap(find.byKey(const ValueKey('telegram-earlier-next')));
          await tester.pumpAndSettle();
          expect(find.text('m50'), findsOneWidget);
          expect(find.text('m100'), findsNothing);
          nav.pop();
          await tester.pumpAndSettle();
          expect(find.text('latest'), findsOneWidget);
          expect(
            tester.widget<TextField>(composer).controller!.text,
            'draft in progress',
          );
          expect(engine.historyReads, reads);
        } else {
          if (scenario == 'overlay') {
            Navigator.of(context, rootNavigator: true).pop();
            await tester.pumpAndSettle();
          }
          expect(find.text('m100'), findsNothing);
          expect(engine.historyReads, reads);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final centered in [false, true]) {
      testWidgets(
        'Telegram explicit latest preserves unread until a real scroll centered=$centered',
        (tester) async {
          final (owner, engine) = await openFixture(
            tester,
            writable: true,
            canary: true,
            nested: true,
            inboxMarker: centered ? 485 : null,
            rows: [
              for (var i = 1; i <= 500; i++)
                FakeTdEngine.message(
                  id: i,
                  chatId: 10,
                  text: i > 100 && i < 470 ? 'filtered' : 'm$i',
                ),
            ],
          );
          final client = owner.telegram.client!;
          client.mods.hiddenWords = ['filtered'];
          for (var i = 0; i < 7; i++) {
            await client.loadOlder(10);
          }
          await tester.pumpAndSettle();
          final composer = find.byKey(const ValueKey('telegram-composer'));
          await tester.enterText(composer, 'my draft');
          final list = find.byType(ListView).last;
          final earlier = find.byKey(const ValueKey('telegram-earlier-open'));
          final scroll = centered
              ? tester
                    .widget<CustomScrollView>(
                      find.byType(CustomScrollView).last,
                    )
                    .controller!
              : tester.widget<ListView>(list).controller!;
          for (var i = 0; i < 3 && earlier.evaluate().isEmpty; i++) {
            scroll.jumpTo(scroll.position.maxScrollExtent);
            await tester.pumpAndSettle();
          }
          await tester.ensureVisible(earlier);
          await tester.pumpAndSettle();
          expect(scroll.offset, greaterThan(0));
          final before = engine.historyReads;
          await tester.tap(earlier);
          await tester.pumpAndSettle();
          engine.emit({
            '@type': 'updateNewMessage',
            'message': FakeTdEngine.message(
              id: 501,
              chatId: 10,
              text: 'latest',
            ),
          });
          await tester.pumpAndSettle();
          expect(engine.historyReads, before);
          final latest = find.byKey(const ValueKey('telegram-earlier-latest'));
          final stale = tester.widget<IconButton>(latest).onPressed!;
          final context = tester.element(latest);
          unawaited(
            showDialog<void>(
              context: context,
              builder: (_) => const AlertDialog(title: Text('Dialog')),
            ),
          );
          await tester.pumpAndSettle();
          stale();
          await tester.pumpAndSettle();
          expect(find.text('Dialog'), findsOneWidget);
          Navigator.of(context, rootNavigator: true).pop();
          await tester.pumpAndSettle();
          expect(latest, findsOneWidget);
          expect(scroll.offset, greaterThan(0));
          expect(engine.historyReads, before);
          await tester.tap(latest);
          await tester.pumpAndSettle();
          expect(scroll.offset, 0);
          expect(find.text('latest'), findsOneWidget);
          expect(
            tester.widget<TextField>(composer).controller!.text,
            'my draft',
          );
          expect(engine.historyReads, before);
          await tester.drag(list, const Offset(0, 350));
          await tester.pumpAndSettle();
          expect(engine.historyReads, before);
          await tester.drag(list, const Offset(0, -1000));
          await tester.pumpAndSettle();
          expect(engine.historyReads, before + 1);
          expect(
            engine.requests.lastWhere(
              (r) => r['@type'] == 'viewMessages' && r['force_read'] == true,
            )['message_ids'],
            [501],
          );
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    Future<_HeldChatEngine> openDownload(
      WidgetTester tester, {
      required bool canary,
    }) async {
      final (_, engine) = await openFixture(
        tester,
        canary: canary,
        rows: [
          for (final id in [101, 102])
            FakeTdEngine.message(
              id: id,
              chatId: 10,
              text: '',
              content: {
                '@type': 'messageDocument',
                'document': {
                  'file_name': 'example.pdf',
                  'document': {'id': 77, 'size': 100, 'local': {}},
                },
              },
            ),
        ],
      );
      engine.downloadsFinish = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('telegram-download-102')));
      await tester.pumpAndSettle();
      expect(engine.count('downloadFile'), 1);
      expect(engine.count('cancelDownloadFile'), 0);
      return engine;
    }

    for (final downloaded in [false, true]) {
      for (final scenario in [
        'refresh',
        'replace',
        'covered',
        'logout',
        'revoked',
      ]) {
        testWidgets(
          'Telegram attachment action follows $scenario, downloaded=$downloaded',
          (tester) async {
            Directory? root;
            var originalPath = '';
            var replacementPath = '';
            if (downloaded) {
              await tester.runAsync(() async {
                final dir = await Directory.systemTemp.createTemp('tg-document-');
                addTearDown(() => dir.delete(recursive: true));
                root = dir;
                final files = await Directory('${dir.path}/telegram/files')
                    .create(recursive: true);
                Future<String> create(String name) async {
                  final file = await File('${files.path}/$name.pdf')
                      .writeAsBytes(List<int>.filled(100, 7));
                  return file.resolveSymbolicLinks();
                }
                originalPath = await create('original');
                replacementPath = await create('replacement');
              });
            }
            final platform = _RecordingPlatformBridge();
            Map<String, dynamic> content(
              int id, {
              String? path,
            }) => {
              '@type': 'messageDocument',
              'document': {
                'file_name': 'example.pdf',
                'document': {
                  'id': id,
                  'size': 100,
                  'local': {
                    'path': path ?? originalPath,
                    'is_downloading_completed': downloaded,
                  },
                },
              },
            };
            final (owner, engine) = await openFixture(
              tester,
              canary: true,
              nested: scenario == 'covered',
              platformBridge: platform,
              telegramRoot: root,
              rows: [
                FakeTdEngine.message(id: 101, chatId: 10, content: content(77)),
              ],
            );
            if (!downloaded) engine.downloadsFinish = Completer<void>();
            final button = find.byKey(
              ValueKey('telegram-${downloaded ? 'open' : 'download'}-101'),
            );
            final captured = downloaded
                ? tester.widget<IconButton>(button).onPressed!
                : tester.widget<TextButton>(button).onPressed!;
            final context = tester.element(button);
            final navigator = Navigator.of(context, rootNavigator: true);
            var fileId = 77;
            var path = originalPath;
            Future<void>? logout;
            switch (scenario) {
              case 'replace':
                if (downloaded) {
                  path = replacementPath;
                } else {
                  fileId = 88;
                }
                continue refresh;
              refresh:
              case 'refresh':
                engine.emit({
                  '@type': 'updateMessageContent',
                  'chat_id': 10,
                  'message_id': 101,
                  'new_content': content(fileId, path: path),
                });
              case 'covered':
                unawaited(
                  showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(title: Text('Dialog')),
                  ),
                );
              case 'logout':
                engine.hold = 'logOut';
                logout = owner.telegram.client!.logOut();
                await engine.entered.future;
                expect(owner.telegram.client!.auth, TgAuth.ready);
              case 'revoked':
                engine.emit({
                  '@type': 'updateAuthorizationState',
                  'authorization_state': {'@type': 'authorizationStateClosed'},
                });
            }
            await tester.pumpAndSettle();
            captured();
            await tester.pumpAndSettle();
            if (downloaded) await settleUi(tester);
            if (logout != null) {
              engine.released.complete();
              await logout;
              await tester.pumpAndSettle();
            }

            if (scenario != 'refresh') {
              expect(platform.opened, isEmpty);
              expect(engine.count('downloadFile'), 0);
              if (scenario == 'logout' || scenario == 'revoked') {
                await tester.pumpWidget(const SizedBox.shrink());
                return;
              }
              if (scenario == 'covered') {
                navigator.pop();
                await tester.pumpAndSettle();
              }
              await tester.tap(button);
              await tester.pumpAndSettle();
              if (downloaded) await settleUi(tester);
            }
            if (downloaded) {
              expect(platform.opened, [Uri.file(path)]);
            } else {
              expect(engine.count('downloadFile'), 1);
              expect(
                engine.requests.singleWhere(
                  (r) => r['@type'] == 'downloadFile',
                )['file_id'],
                fileId,
              );
              expect(
                find.byKey(const ValueKey('telegram-stop-101')),
                findsOneWidget,
              );
              captured();
              await tester.pumpAndSettle();
              expect(engine.count('downloadFile'), 1);
              engine.downloadsFinish.complete();
              await tester.pumpAndSettle();
              expect(
                find.byKey(const ValueKey('telegram-open-101')),
                findsOneWidget,
              );
            }
            await tester.pumpWidget(const SizedBox.shrink());
          },
        );
      }
    }

    testWidgets('Telegram stable offers no canary download stop action', (
      tester,
    ) async {
      final engine = await openDownload(tester, canary: false);
      expect(find.byKey(const ValueKey('telegram-stop-102')), findsNothing);
      engine.downloadsFinish.complete();
      await tester.pumpAndSettle();
      expect(engine.count('cancelDownloadFile'), 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Telegram canary stops one shared download and waits for TDLib',
      (tester) async {
        final engine = await openDownload(tester, canary: true);
        final stop = find.byKey(const ValueKey('telegram-stop-102'));
        final duplicate = find.byKey(const ValueKey('telegram-stop-101'));
        expect(stop, findsOneWidget);
        expect(duplicate, findsOneWidget);
        expect(find.text('Stop this download in all chats'), findsNWidgets(2));
        engine.hold = 'cancelDownloadFile';
        final prior = tester.widget<TextButton>(duplicate).onPressed!;
        await tester.tap(stop);
        await tester.pump();
        expect(tester.widget<TextButton>(stop).onPressed, isNull);
        expect(tester.widget<TextButton>(duplicate).onPressed, isNull);
        prior();
        await tester.pump();
        final request = engine.requests.singleWhere(
          (r) => r['@type'] == 'cancelDownloadFile',
        );
        expect(request['file_id'], 77);
        expect(request['only_if_pending'], isFalse);
        engine.released.complete();
        await tester.pumpAndSettle();
        expect(stop, findsOneWidget);
        expect(
          find.byKey(const ValueKey('telegram-download-102')),
          findsNothing,
        );
        engine.emit({
          '@type': 'updateFile',
          'file': {
            'id': 77,
            'size': 100,
            'local': {'is_downloading_active': false},
          },
        });
        await tester.pumpAndSettle();
        expect(stop, findsNothing);
        expect(duplicate, findsNothing);
        expect(
          find.byKey(const ValueKey('telegram-download-102')),
          findsOneWidget,
        );
        expect(engine.count('cancelDownloadFile'), 1);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Telegram canary ignores stale download stop after completion',
      (tester) async {
        final engine = await openDownload(tester, canary: true);
        final stop = find.byKey(const ValueKey('telegram-stop-102'));
        final stale = tester.widget<TextButton>(stop).onPressed!;
        engine.downloadsFinish.complete();
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('telegram-open-102')), findsOneWidget);
        stale();
        await tester.pump();
        expect(engine.count('cancelDownloadFile'), 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final scenario in [
      'closed',
      'covered',
      'chat',
      'deleted',
      'disposed',
    ]) {
      testWidgets('Telegram canary rejects stale download stop ($scenario)', (
        tester,
      ) async {
        final engine = await openDownload(tester, canary: true);
        final stop = find.byKey(const ValueKey('telegram-stop-102'));
        final stale = tester.widget<TextButton>(stop).onPressed!;
        switch (scenario) {
          case 'closed':
            engine.emit({
              '@type': 'updateAuthorizationState',
              'authorization_state': {'@type': 'authorizationStateClosed'},
            });
          case 'covered':
            unawaited(
              showDialog<void>(
                context: tester.element(stop),
                builder: (_) => const AlertDialog(title: Text('Dialog')),
              ),
            );
          case 'chat':
            engine.emit({
              '@type': 'updateNewChat',
              'chat': engine.addChat(10, 'Replacement'),
            });
          case 'deleted':
            engine.emit({
              '@type': 'updateDeleteMessages',
              'chat_id': 10,
              'message_ids': [102],
              'is_permanent': true,
              'from_cache': false,
            });
          case 'disposed':
            await tester.pumpWidget(const SizedBox.shrink());
        }
        await tester.pumpAndSettle();
        stale();
        await tester.pump();
        expect(engine.count('cancelDownloadFile'), 0);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets(
      'Telegram canary keeps the download active after cancellation fails',
      (tester) async {
        final engine = await openDownload(tester, canary: true);
        final stop = find.byKey(const ValueKey('telegram-stop-102'));
        engine.refuseStop = true;
        await tester.tap(stop);
        await tester.pumpAndSettle();
        expect(engine.count('cancelDownloadFile'), 1);
        expect(stop, findsOneWidget);
        expect(find.byType(SnackBar), findsOneWidget);
        engine.refuseStop = false;
        await tester.tap(stop);
        await tester.pumpAndSettle();
        expect(engine.count('cancelDownloadFile'), 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final held in [
      'openChat',
      'getChatHistory',
      'getChatSponsoredMessages',
    ]) {
      testWidgets('Telegram dismissed chat drops a delayed $held result', (
        tester,
      ) async {
        final (_, engine) = await openFixture(tester, hold: held);
        expect(engine.entered.isCompleted, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
        final reads = engine.historyReads;
        engine.released.complete();
        await tester.pump();
        expect(engine.count('closeChat'), 1);
        expect(engine.sponsorViews, 0);
        expect(engine.historyReads, reads);
        if (held == 'getChatHistory') {
          expect(engine.count('getChatSponsoredMessages'), 0);
        }
        if (held == 'openChat') {
          expect(engine.count('getChatHistory'), 0);
          expect(engine.count('getChatSponsoredMessages'), 0);
        }
      });
    }

    testWidgets('Telegram ordinary mixed page displays without a read', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester, hold: 'getChatHistory');
      engine.malformedHistory = true;
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('telegram-message-100')), findsOneWidget);
      expect(find.byKey(const ValueKey('telegram-message-152')), findsNothing);
      owner.telegram.client!.refresh();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram retired ordinary page cannot grant a read', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester, hold: 'getChatHistory');
      expect(engine.entered.isCompleted, isTrue);
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 701, chatId: 10, text: 'live'),
      });
      await tester.pump();
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(owner.telegram.client!.messagesOf(10).single.id, 701);
      expect(engine.historyReads, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram never reports clipped sponsored text as fully read', (
      tester,
    ) async {
      final (_, engine) = await openFixture(tester, sponsorText: 'Body ' * 500);
      expect(find.byKey(const ValueKey('telegram-sponsored-9')), findsOneWidget);
      expect(engine.historyReads, 1);
      expect(engine.sponsorViews, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram reads the visible newest row once across refreshes', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester);
      final client = owner.telegram.client!;
      expect(engine.historyReads, 1);
      expect(engine.sponsorViews, 1);
      for (var i = 0; i < 6; i++) {
        client.refresh();
        await tester.pump();
      }
      expect(engine.historyReads, 1);
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 101, chatId: 10, text: 'next'),
      });
      await tester.pumpAndSettle();
      expect(find.text('next'), findsOneWidget);
      expect(engine.historyReads, 2);
      expect(
        engine.requests.lastWhere(
          (r) => r['@type'] == 'viewMessages' && r['force_read'] == true,
        )['message_ids'],
        [101],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Telegram replacing the session never opens or closes the old chat there',
      (tester) async {
        final next = _HeldChatEngine();
        next.addChat(10, 'Replacement');
        final (owner, engine) = await openFixture(
          tester,
          hold: 'openChat',
          replacement: next,
        );
        await tester.runAsync(() async {
          await owner.telegram.stop();
          await owner.telegram.start();
          await _waitForIroh(
            () => owner.telegram.client?.chats.containsKey(10) == true,
          );
        });
        await tester.pump();
        engine.released.complete();
        await tester.pumpAndSettle();
        expect(find.text('Replacement'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        for (final type in [
          'openChat',
          'getChatHistory',
          'viewMessages',
          'closeChat',
        ]) {
          expect(next.count(type), 0, reason: type);
        }
        expect(engine.count('getChatHistory'), 0);
      },
    );

    testWidgets('Telegram changing chats retires a delayed open', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester, hold: 'openChat');
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(controller: owner, chatId: 11),
        ),
      );
      await tester.pumpAndSettle();
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(find.text('another chat'), findsOneWidget);
      expect(
        engine.requests
            .where((r) => r['@type'] == 'closeChat')
            .map((r) => r['chat_id']),
        [10],
      );
      expect(
        engine.requests
            .where((r) => r['@type'] == 'viewMessages' && r['force_read'] == true)
            .map((r) => r['chat_id']),
        [11],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram root dialog blocks nested reads until dismissed', (
      tester,
    ) async {
      final (_, engine) = await openFixture(
        tester,
        hold: 'openChat',
        nested: true,
        canary: true,
      );
      final context = tester.element(find.byType(TelegramChatScreen));
      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(title: Text('Dialog')),
        ),
      );
      await tester.pumpAndSettle();
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 0);
      expect(engine.sponsorViews, 0);
      Navigator.of(context, rootNavigator: true).pop();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 1);
      expect(engine.sponsorViews, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram nested live messages wait for the root dialog', (
      tester,
    ) async {
      final (_, engine) = await openFixture(tester, nested: true, canary: true);
      expect(engine.historyReads, 1);
      final context = tester.element(find.byType(TelegramChatScreen));
      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(title: Text('Dialog')),
        ),
      );
      await tester.pumpAndSettle();
      for (final id in [101, 102]) {
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: id, chatId: 10),
        });
        await tester.pumpAndSettle();
        expect(engine.historyReads, 1);
      }
      Navigator.of(context, rootNavigator: true).pop();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 2);
      final last = engine.requests.lastWhere((r) => r['@type'] == 'viewMessages' && r['force_read'] == true);
      expect(last['message_ids'], [102]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram a covered route waits to read until visible', (
      tester,
    ) async {
      final (_, engine) = await openFixture(tester, hold: 'openChat');
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(builder: (_) => const Scaffold()),
        ),
      );
      await tester.pumpAndSettle();
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 0);
      expect(engine.sponsorViews, 0);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 1);
      expect(engine.sponsorViews, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram marker-only updates do not repeat a visible read', (tester) async {
      final (_, engine) = await openFixture(tester);
      final before = engine.historyReads;
      for (final marker in [100, 101]) {
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'last_read_inbox_message_id': marker,
          'unread_count': 0,
        });
        await tester.pumpAndSettle();
      }
      expect(engine.historyReads, before);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Telegram canary opens at a proved unread row without a premature read',
      (tester) async {
        final rows = [
          for (var id = 100; id <= 130; id++)
            FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
        ];
        final (_, engine) = await openFixture(
          tester,
          hold: 'getChatHistory',
          canary: true,
          inboxMarker: 100,
          rows: rows,
        );
        expect(engine.historyReads, 0);
        engine.released.complete();
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('telegram-message-101')),
          findsOneWidget,
        );
        final viewport = tester.getRect(find.byType(CustomScrollView).last);
        final anchor = tester.getRect(
          find.byKey(const ValueKey('telegram-message-101')),
        );
        expect(anchor.top, greaterThanOrEqualTo(viewport.top));
        expect(anchor.bottom, lessThanOrEqualTo(viewport.bottom));
        expect(
          find.byKey(const ValueKey('telegram-message-130')),
          findsNothing,
        );
        expect(engine.historyReads, 0);
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(
            id: 131,
            chatId: 10,
            text: 'message 131',
          ),
        });
        await tester.pumpAndSettle();
        expect(engine.historyReads, 0);
        for (var i = 0; i < 5 && engine.historyReads == 0; i++) {
          await tester.drag(
            find.byType(CustomScrollView).last,
            const Offset(0, -900),
          );
          await tester.pumpAndSettle();
        }
        expect(
          find.byKey(const ValueKey('telegram-message-131')),
          findsOneWidget,
        );
        expect(engine.historyReads, 1);
        expect(
          engine.requests.lastWhere(
            (r) => r['@type'] == 'viewMessages' && r['force_read'] == true,
          )['message_ids'],
          [131],
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Telegram shows latest while looking for an unread row in older history',
      (tester) async {
        final (_, engine) = await openFixture(
          tester,
          hold: 'getChatHistory',
          holdHistoryAfter: 101,
          canary: true,
          groupChat: true,
          inboxMarker: 100,
          rows: [
            for (var id = 100; id <= 150; id++)
              FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
          ],
        );
        expect(engine.entered.isCompleted, isTrue);
        final newest = find.byKey(const ValueKey('telegram-message-150'));
        final unread = find.byKey(const ValueKey('telegram-message-101'));
        expect(newest, findsOneWidget);
        expect(unread, findsNothing);
        expect(engine.historyReads, 0);

        engine.released.complete();
        await tester.pumpAndSettle();
        expect(newest, findsNothing);
        expect(unread, findsOneWidget);
        final viewport = tester.getRect(find.byType(CustomScrollView).last);
        expect(
          tester.getRect(unread).bottom,
          lessThanOrEqualTo(viewport.bottom),
        );
        expect(engine.historyReads, 0);
        expect(engine.count('getChatHistory'), 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final withinLookback in [true, false]) {
      testWidgets(
        'Telegram waits for latest navigation after ${withinLookback ? 'a scroll during lookback' : 'an unproved unread anchor'}',
        (tester) async {
          final latest = withinLookback ? 150 : 200;
          final (_, engine) = await openFixture(
            tester,
            hold: 'getChatHistory',
            holdHistoryAfter: latest - 49,
            canary: true,
            groupChat: true,
            inboxMarker: 100,
            rows: [
              for (var id = 100; id <= latest; id++)
                FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
            ],
          );
          expect(engine.entered.isCompleted, isTrue);
          final newest = find.byKey(ValueKey('telegram-message-$latest'));
          expect(newest, findsOneWidget);
          final history = find.byType(ListView).last;
          final position = tester
              .widget<ListView>(history)
              .controller!
              .position;
          if (withinLookback) {
            await tester.drag(history, const Offset(0, 460));
            await tester.pumpAndSettle();
            expect(position.pixels, greaterThan(0));
          }
          final before = position.pixels;

          engine.released.complete();
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('telegram-unread-center')),
            findsNothing,
          );
          expect(position.pixels, before);
          expect(engine.historyReads, 0);

          if (!withinLookback) {
            await tester.drag(history, const Offset(0, 460));
            await tester.pumpAndSettle();
          }
          await tester.drag(history, const Offset(0, -900));
          await tester.pumpAndSettle();
          expect(newest, findsOneWidget);
          expect(engine.historyReads, 1);
          expect(
            engine.requests.lastWhere(
              (r) => r['@type'] == 'viewMessages' && r['force_read'] == true,
            )['message_ids'],
            [latest],
          );
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    for (final covered in [true, false]) {
      testWidgets(
        'Telegram preserves unread when lookback finishes ${covered ? 'under a dialog' : 'while inactive'}',
        (tester) async {
          final (_, engine) = await openFixture(
            tester,
            hold: 'getChatHistory',
            holdHistoryAfter: 101,
            canary: true,
            inboxMarker: 100,
            rows: [
              for (var id = 100; id <= 150; id++)
                FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
            ],
          );
          expect(engine.entered.isCompleted, isTrue);
          final newest = find.byKey(const ValueKey('telegram-message-150'));
          expect(newest, findsOneWidget);
          final context = tester.element(newest);
          final navigator = Navigator.of(context, rootNavigator: true);
          if (covered) {
            unawaited(
              showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(title: Text('Dialog')),
              ),
            );
            await tester.pumpAndSettle();
          } else {
            addTearDown(
              () => tester.binding.handleAppLifecycleStateChanged(
                AppLifecycleState.resumed,
              ),
            );
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
          }

          engine.released.complete();
          await tester.pumpAndSettle();
          expect(engine.historyReads, 0);

          if (covered) {
            navigator.pop();
          } else {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
          }
          await tester.pumpAndSettle();
          expect(newest, findsOneWidget);
          expect(
            find.byKey(const ValueKey('telegram-unread-center')),
            findsNothing,
          );
          expect(engine.historyReads, 0);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    for (final nested in [true, false]) {
      testWidgets(
        'Telegram anchor loss after ${nested ? 'nested scroll' : 'partial drag'} preserves unread',
        (tester) async {
          final rows = [
            for (var id = 100; id <= 130; id++)
              FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
          ];
          final (_, engine) = await openFixture(
            tester,
            canary: true,
            inboxMarker: 100,
            rows: rows,
          );
          final scroll = find.byType(CustomScrollView).last;
          if (nested) {
            final position = tester
                .widget<CustomScrollView>(scroll)
                .controller!
                .position;
            final context = tester.element(scroll);
            _NestedHistoryScroll(position, context).dispatch(context);
          } else {
            await tester.drag(scroll, const Offset(0, -180));
            await tester.pumpAndSettle();
          }
          expect(engine.historyReads, 0);
          engine.emit({
            '@type': 'updateDeleteMessages',
            'chat_id': 10,
            'message_ids': [101],
            'is_permanent': true,
            'from_cache': false,
          });
          await tester.pumpAndSettle();
          // A layout correction may expose the newest row without a user gesture.
          final history = find.byWidgetPredicate(
            (w) => w is ScrollView && w.controller != null && w.reverse,
          );
          final position = tester
              .widget<ScrollView>(history.last)
              .controller!
              .position;
          position.jumpTo(position.minScrollExtent);
          await tester.pumpAndSettle();
          expect(engine.historyReads, 0);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets(
      'Telegram canary shows valid history without reading a malformed page',
      (tester) async {
        final (_, engine) = await openFixture(
          tester,
          hold: 'getChatHistory',
          canary: true,
          inboxMarker: 100,
          rows: [
            FakeTdEngine.message(id: 100, chatId: 10, text: 'read'),
            FakeTdEngine.message(id: 101, chatId: 10, text: 'unread'),
          ],
        );
        engine.malformedHistory = true;
        engine.released.complete();
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('telegram-message-101')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('telegram-message-152')),
          findsNothing,
        );
        expect(engine.count('getChatHistory'), 1);
        expect(engine.historyReads, 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Telegram stable keeps ordinary latest history behavior with a marker',
      (tester) async {
        final (_, engine) = await openFixture(
          tester,
          inboxMarker: 100,
          rows: [
            for (var id = 100; id <= 130; id++)
              FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
          ],
        );
        expect(
          find.byKey(const ValueKey('telegram-message-130')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('telegram-unread-center')),
          findsNothing,
        );
        expect(engine.historyReads, 1);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'removing the Telegram anchor cannot mark an unseen newest row',
      (tester) async {
        final rows = [
          for (var id = 100; id <= 130; id++)
            FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
        ];
        final (_, engine) = await openFixture(
          tester,
          canary: true,
          inboxMarker: 100,
          rows: rows,
        );
        expect(
          find.byKey(const ValueKey('telegram-message-101')),
          findsOneWidget,
        );
        expect(engine.historyReads, 0);
        engine.emit({
          '@type': 'updateDeleteMessages',
          'chat_id': 10,
          'message_ids': [101],
          'is_permanent': true,
          'from_cache': false,
        });
        await tester.pumpAndSettle();
        expect(engine.historyReads, 0);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Telegram canary reads newest if it is fully visible at the anchor',
      (tester) async {
        final (_, engine) = await openFixture(
          tester,
          canary: true,
          inboxMarker: 100,
          rows: [
            FakeTdEngine.message(id: 100, chatId: 10, text: 'read'),
            FakeTdEngine.message(id: 101, chatId: 10, text: 'unread'),
          ],
        );
        expect(
          find.byKey(const ValueKey('telegram-message-101')),
          findsOneWidget,
        );
        expect(engine.historyReads, 1);
        expect(
          engine.requests.lastWhere(
            (r) => r['@type'] == 'viewMessages' && r['force_read'] == true,
          )['message_ids'],
          [101],
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('Telegram network source carries the canary unread option', (
      tester,
    ) async {
      final rows = [
        for (var id = 100; id <= 130; id++)
          FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
      ];
      final (owner, engine) = await openFixture(
        tester,
        inboxMarker: 100,
        rows: rows,
      );
      final source = TelegramChatSource(owner, canaryFeatures: true);
      final entry = source.chats().firstWhere((chat) => chat.id == '10');
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => entry.open(context),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final before = engine.historyReads;
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('telegram-message-101')),
        findsOneWidget,
      );
      expect(engine.historyReads, before);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram defers background reads and avoids a retry loop', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester, hold: 'openChat');
      final binding = tester.binding;
      addTearDown(
        () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
      );
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 0);
      expect(engine.sponsorViews, 0);
      engine.refuseReads = true;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      expect(engine.historyReads, 1);
      engine.refuseReads = false;
      owner.telegram.client!.refresh();
      await tester.pumpAndSettle();
      expect(engine.historyReads, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Telegram defers the next visible row until outstanding read completes',
      (tester) async {
        final (owner, engine) = await openFixture(tester, hold: 'viewMessages');
        expect(engine.entered.isCompleted, isTrue);
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: 101, chatId: 10, text: 'next'),
        });
        await tester.pumpAndSettle();
        expect(engine.historyReads, 1);
        engine.released.complete();
        await tester.pumpAndSettle();
        expect(engine.historyReads, 2);
        owner.telegram.mods.hiddenWords = ['hide'];
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: 102, chatId: 10, text: 'hide'),
        });
        await tester.pumpAndSettle();
        expect(find.text('hide'), findsNothing);
        expect(engine.historyReads, 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Telegram actor change retires the open even if the ID returns',
      (tester) async {
        final (owner, engine) = await openFixture(tester, hold: 'openChat');
        final client = owner.telegram.client!;
        final actor = client.selfUserId;
        client.selfUserId = actor + 1;
        client.refresh();
        client.selfUserId = actor;
        client.refresh();
        engine.released.complete();
        await tester.pumpAndSettle();
        expect(engine.count('getChatHistory'), 0);
        expect(engine.historyReads, 0);
        expect(find.text('Channel'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(engine.count('closeChat'), 0);
      },
    );

    testWidgets('Telegram waits while the chat is scrolled away from newest', (
      tester,
    ) async {
      final (_, engine) = await openFixture(tester);
      for (var i = 101; i <= 125; i++) {
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: i, chatId: 10, text: 'row $i'),
        });
      }
      await tester.pumpAndSettle();
      final list = tester.widget<ListView>(find.byType(ListView));
      final scroll = list.controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
      final before = engine.historyReads;
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 126, chatId: 10, text: 'latest'),
      });
      await tester.pumpAndSettle();
      expect(engine.historyReads, before);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(engine.historyReads, before + 1);
      expect(
        engine.requests.lastWhere(
          (r) => r['@type'] == 'viewMessages' && r['force_read'] == true,
        )['message_ids'],
        [126],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram rejects a stale list row before push and before build', (tester) async {
      final (owner, engine) = await openFixture(tester);
      final client = owner.telegram.client!;
      final actor = client.selfUserId;
      final row = TelegramChatSource(owner).chats().firstWhere((c) => c.id == '11');
      final context = tester.element(find.byType(TelegramChatScreen));
      final navigator = Navigator.of(context);
      client.selfUserId = actor + 1;
      row.open(context);
      expect(navigator.canPop(), isFalse);
      client.selfUserId = actor;
      row.open(context);
      expect(navigator.canPop(), isTrue);
      client.selfUserId = actor + 1;
      await tester.pumpAndSettle();
      expect(engine.count('openChat'), 1);
      expect(engine.historyReads, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'Telegram long list builds visible rows and follows archive changes',
      (tester) async {
        final (owner, engine) = await start(
          tester,
          loggedIn: true,
          seed: (fake) {
            for (var i = 1; i <= 3000; i++) {
              fake.addChat(i, 'Thread $i', order: i);
            }
          },
        );
        await tester.runAsync(() async {
          await owner.telegram.enable();
          await _waitForIroh(() => owner.telegram.client?.chats.length == 3000);
        });
        final client = owner.telegram.client!;
        final opened = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: TelegramChatList(client: client, open: opened.add),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final list = find.byType(ListView);
        final delegate = tester.widget<ListView>(list).childrenDelegate;
        final children = delegate is SliverChildListDelegate
            ? delegate.children.length
            : find.byType(ListTile).evaluate().length;
        expect(
          children,
          lessThan(40),
          reason: 'materializing all chat tiles stalls large account updates',
        );
        expect(find.text('Thread 3000'), findsOneWidget);
        await tester.tap(find.text('Thread 3000'));
        expect(opened, [3000]);
        final archive = find.byKey(const ValueKey('telegram-tab-archive'));
        expect(archive, findsNothing);
        void move(String type, int order) => engine.emit({
          '@type': 'updateChatPosition',
          'chat_id': 1,
          'position': {
            'list': {'@type': type},
            'order': '$order',
          },
        });
        move('chatListMain', 4000);
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(find.text('Thread 1')).dy,
          lessThan(tester.getTopLeft(find.text('Thread 3000')).dy),
        );
        move('chatListArchive', 42);
        await tester.pumpAndSettle();
        expect(archive, findsOneWidget);
        final old = tester
            .widget<ListTile>(find.byKey(const ValueKey('telegram-chat-3000')))
            .onTap!;
        await tester.tap(archive);
        await tester.pumpAndSettle();
        old();
        expect(opened, [3000]);
        expect(find.text('Thread 1'), findsOneWidget);
        expect(find.text('Thread 3000'), findsNothing);
        move('chatListArchive', 0);
        await tester.pumpAndSettle();
        expect(archive, findsNothing);
        expect(find.text('Thread 3000'), findsOneWidget);
        await tester.tap(find.text('Thread 1'));
        expect(opened, [3000, 1]);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final courier in [false, true]) {
      testWidgets(
        'Telegram preview filtering is lazy and current courier=$courier',
        (tester) async {
          final (owner, engine) = await start(
            tester,
            loggedIn: true,
            seed: (fake) {
              for (var i = 1; i <= 300; i++) {
                fake.addChat(i, 'Thread $i', unread: 2, order: i, messages: [
                  FakeTdEngine.message(
                    id: i,
                    chatId: i,
                    text: 'Spoiler $i',
                    outgoing: i == 299,
                    date: 1790000000 + i,
                  ),
                ]);
              }
            },
          );
          await tester.runAsync(() async {
            await owner.telegram.enable();
            await _waitForIroh(() => owner.telegram.client?.selfUserId == 1 &&
                owner.telegram.client?.chats.length == 300);
          });
          final client = owner.telegram.client!;
          final requests = engine.requests.length;
          final words = _ReadCountList<String>(['spOILER']);
          client.mods.hiddenWords = words;
          final source = TelegramChatSource(owner);
          final snapshot = source.chats();
          expect(words.reads, 0);
          final row = snapshot.firstWhere((row) => row.id == '300');
          final theme = app.ConestThemeController.memory();
          final updates = _createUpdateService();
          addTearDown(theme.dispose);
          addTearDown(updates.dispose);
          await tester.pumpWidget(MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: courier
                ? app.HomeScreen(
                    controller: owner,
                    updateService: updates,
                    buildInfo: _createBuildInfo(),
                    themeController: theme,
                    palette: app.ConestPalette(),
                  )
                : Scaffold(body: TelegramChatList(
                    client: client,
                    open: (_) => fail('Preview should not open chat'),
                  )),
          ));
          expect(find.text('Thread 300'), findsOneWidget);
          expect(find.text('Spoiler 300'), findsNothing);
          expect(find.text('Spoiler 299'), findsOneWidget);
          expect(words.reads, lessThan(40), reason: 'Limit work to built rows');
          expect(row.preview, isEmpty);
          expect(row.unread, 2);
          client.mods.hiddenWords = [];
          client.refresh();
          await tester.pump();
          expect(find.text('Spoiler 300'), findsOneWidget);
          expect(row.preview, 'Spoiler 300');
          expect(client.mods.install(
            '{"id":"calm","name":"Calm","permissions":["readMessages"],'
            '"rules":[{"do":"hide","contains":"Spoiler"}]}',
          ), isTrue);
          client.refresh();
          await tester.pump();
          expect(find.text('Spoiler 300'), findsNothing);
          expect(find.text('Spoiler 299'), findsOneWidget);
          expect(row.preview, isEmpty);
          expect(engine.requests, hasLength(requests));
          client.mods.plugins = [];
          expect(row.preview, 'Spoiler 300');
          engine.emit({
            '@type': 'updateMessageContent',
            'chat_id': 300,
            'message_id': 300,
            'new_content': FakeTdEngine.message(
              id: 300, chatId: 300, text: 'Updated preview',
            )['content'],
          });
          await tester.pumpAndSettle();
          expect(row.preview, isEmpty);
          expect(find.text('Updated preview'), findsOneWidget);
          final next = source.chats().firstWhere((row) => row.id == '300');
          expect(next.preview, 'Updated preview');
          client.selfUserId++;
          expect(next.preview, isEmpty);
          client.selfUserId--;
          final login = client.bridgeLogin;
          await tester.runAsync(() async {
            engine.emit({
              '@type': 'updateAuthorizationState',
              'authorization_state': {'@type': 'authorizationStateWaitPhoneNumber'},
            });
            await _waitForIroh(() => client.auth == TgAuth.waitPhone);
            engine.emit({
              '@type': 'updateAuthorizationState',
              'authorization_state': {'@type': 'authorizationStateReady'},
            });
            await _waitForIroh(() => client.bridgeLogin != null);
          });
          expect(client.selfUserId, 1);
          expect(client.bridgeLogin, isNot(same(login)));
          expect(next.preview, isEmpty);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('Telegram list refreshes an unopened edited and deleted preview', (tester) async {
      final (owner, engine) = await start(
        tester,
        loggedIn: true,
        seed: (fake) => fake.addChat(
          10,
          'Alice',
          unread: 2,
          messages: [FakeTdEngine.message(id: 5, chatId: 10, text: 'Old preview')],
        ),
      );
      await tester.runAsync(() async {
        await owner.telegram.enable();
        await _waitForIroh(() => owner.telegram.client?.selfUserId == 1 &&
            owner.telegram.client?.chats[10] != null);
      });
      final client = owner.telegram.client!;
      final requests = engine.requests.length;
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: TelegramChatList(
          client: client,
          open: (_) => fail('The preview should not open a chat'),
        )),
      ));
      expect(find.text('Old preview'), findsOneWidget);
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 5,
        'new_content': FakeTdEngine.message(
          id: 5, chatId: 10, text: 'New preview',
        )['content'],
      });
      await tester.pumpAndSettle();
      expect(find.text('New preview'), findsOneWidget);
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [5],
        'is_permanent': true,
      });
      await tester.pumpAndSettle();
      expect(find.text('Old preview'), findsNothing);
      expect(find.text('New preview'), findsNothing);
      expect(client.chats[10]!.unread, 2);
      expect(client.messagesOf(10), isEmpty);
      expect(engine.requests, hasLength(requests));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final rtl in [false, true]) {
      testWidgets(
        'Telegram canary search filters only the selected folder rtl=$rtl',
        (tester) async {
          tester.view.physicalSize = const Size(320, 700);
          tester.view.devicePixelRatio = 1;
          tester.view.viewInsets = const FakeViewPadding(bottom: 300);
          tester.platformDispatcher.textScaleFactorTestValue = 1.3;
          tester.platformDispatcher.localesTestValue = [
            Locale(rtl ? 'ar' : 'en'),
          ];
          addTearDown(tester.view.reset);
          addTearDown(tester.platformDispatcher.clearLocalesTestValue);
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final (owner, engine) = await start(
            tester,
            loggedIn: true,
            seed: (fake) {
              for (var i = 1; i <= 3000; i++) {
                fake.addChat(
                  i,
                  i == 1
                      ? 'Kite red'
                      : i == 2
                      ? 'Kite blue'
                      : 'Thread $i',
                  order: i,
                );
              }
            },
          );
          await tester.runAsync(() async {
            await owner.telegram.enable();
            await _waitForIroh(
              () => owner.telegram.client?.chats.length == 3000,
            );
          });
          final client = owner.telegram.client!;
          final opened = <int>[];
          Future<void> show(bool canary) => tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: TelegramChatList(
                  canaryFeatures: canary,
                  client: client,
                  open: opened.add,
                ),
              ),
            ),
          );
          final search = find.byKey(const ValueKey('telegram-search'));
          await show(false);
          expect(search, findsNothing);
          await show(true);
          await tester.pumpAndSettle();
          expect(
            Directionality.of(tester.element(search)),
            rtl ? TextDirection.rtl : TextDirection.ltr,
          );
          final before = engine.requests.length;
          final stale = tester
              .widget<ListTile>(
                find.byKey(const ValueKey('telegram-chat-3000')),
              )
              .onTap!;
          await tester.enterText(search, ' kiTe ');
          await tester.pumpAndSettle();
          stale();
          expect(opened, isEmpty);
          expect(
            tester.getTopLeft(find.text('Kite blue')).dy,
            lessThan(tester.getTopLeft(find.text('Kite red')).dy),
          );
          await tester.tap(find.text('Kite red'));
          expect(opened, [1]);
          final old = tester
              .widget<ListTile>(find.byKey(const ValueKey('telegram-chat-1')))
              .onTap!;
          await tester.enterText(search, 'blue');
          await tester.pumpAndSettle();
          old();
          expect(opened, [1]);
          expect(find.text('Kite red'), findsNothing);
          expect(find.text('Kite blue'), findsOneWidget);
          engine.emit({
            '@type': 'updateChatTitle',
            'chat_id': 2,
            'title': 'Changed',
          });
          await tester.pumpAndSettle();
          expect(find.byType(ListTile), findsNothing);
          await tester.tap(find.byKey(const ValueKey('telegram-clear-search')));
          await tester.pumpAndSettle();
          expect(tester.widget<TextField>(search).controller!.text, isEmpty);
          engine.emit({
            '@type': 'updateChatPosition',
            'chat_id': 1,
            'position': {
              'list': {'@type': 'chatListFolder', 'chat_folder_id': 7},
              'order': '10',
            },
          });
          await tester.enterText(search, 'thread');
          await tester.pumpAndSettle();
          final work = find.byKey(const ValueKey('telegram-tab-folder:7'));
          await tester.ensureVisible(work);
          await tester.pumpAndSettle();
          await tester.tap(work);
          await tester.pumpAndSettle();
          expect(tester.widget<TextField>(search).controller!.text, isEmpty);
          expect(find.text('Kite red'), findsOneWidget);
          await tester.enterText(search, 'Thread 3000');
          await tester.pumpAndSettle();
          expect(find.byType(ListTile), findsNothing);
          expect(engine.requests.length, before);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets(
      'Telegram canary search resets on actor and client replacement',
      (tester) async {
        Future<TelegramClient> ready(String title) async {
          final (owner, _) = await start(
            tester,
            loggedIn: true,
            seed: (fake) => fake.addChat(10, title),
          );
          await tester.runAsync(() async {
            await owner.telegram.enable();
            await _waitForIroh(
              () => owner.telegram.client?.chats.containsKey(10) == true,
            );
          });
          return owner.telegram.client!;
        }

        final first = await ready('Original');
        final next = await ready('Replacement');
        final opened = <int>[];
        Future<void> show(TelegramClient client) => tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: TelegramChatList(
                canaryFeatures: true,
                client: client,
                open: opened.add,
              ),
            ),
          ),
        );
        final search = find.byKey(const ValueKey('telegram-search'));
        await show(first);
        await tester.enterText(search, 'original');
        await tester.pumpAndSettle();
        final stale = tester.widget<ListTile>(find.byType(ListTile)).onTap!;
        first.selfUserId++;
        first.refresh();
        stale();
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(search).controller!.text, isEmpty);
        // A changed actor cannot see or open the prior account's rows.
        // Confirm the actor again before capturing a second, valid tap.
        expect(opened, isEmpty);
        expect(find.byType(ListTile), findsNothing);
        (first.engine as FakeTdEngine).emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'},
        });
        await tester.pump();
        await tester.runAsync(() => _waitForIroh(
          () => first.bridgeLogin != null && first.chatList().isNotEmpty,
        ));
        await tester.pumpAndSettle();
        expect(find.text('Original'), findsOneWidget);
        await tester.enterText(search, 'original');
        await tester.pumpAndSettle();
        final old = tester.widget<ListTile>(find.byType(ListTile)).onTap!;
        await show(next);
        await tester.pumpAndSettle();
        old();
        expect(opened, isEmpty);
        expect(tester.widget<TextField>(search).controller!.text, isEmpty);
        expect(find.text('Replacement'), findsOneWidget);
        await tester.enterText(search, 'new session');
        await tester.pumpAndSettle();
        final engine = next.engine as FakeTdEngine;
        final previous = next.bridgeLogin;
        for (final state in [
          'authorizationStateLoggingOut',
          'authorizationStateReady',
        ]) {
          engine.emit({
            '@type': 'updateAuthorizationState',
            'authorization_state': {'@type': state},
          });
        }
        await tester.pump();
        await tester.runAsync(() => _waitForIroh(
          () => next.bridgeLogin != null &&
              !identical(next.bridgeLogin, previous),
        ));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(search).controller!.text, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Telegram standalone home opens only the selected local title',
      (tester) async {
        final (owner, engine) = await start(
          tester,
          loggedIn: true,
          seed: (fake) {
            fake.addChat(10, 'One');
            fake.addChat(
              11,
              'Another',
              messages: [
                FakeTdEngine.message(id: 101, chatId: 11, text: 'not a title'),
              ],
            );
          },
        );
        await tester.runAsync(() async {
          await owner.telegram.enable();
          await _waitForIroh(() => owner.telegram.client?.chats.length == 2);
        });
        Future<void> show(bool canary) => tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: TelegramHomeScreen(
              controller: owner,
              palette: app.ConestPalette(),
              canaryFeatures: canary,
            ),
          ),
        );
        final search = find.byKey(const ValueKey('telegram-search'));
        await show(false);
        expect(search, findsNothing);
        await show(true);
        await tester.pumpAndSettle();
        final before = engine.requests.length;
        await tester.enterText(search, 'not a title');
        await tester.pumpAndSettle();
        expect(find.byType(ListTile), findsNothing);
        await tester.enterText(search, 'aNOth');
        await tester.pumpAndSettle();
        expect(find.text('One'), findsNothing);
        expect(engine.requests.length, before);
        await tester.tap(find.text('Another'));
        await tester.pumpAndSettle();
        expect(
          engine.requests.singleWhere(
            (r) => r['@type'] == 'openChat',
          )['chat_id'],
          11,
        );
        expect(find.text('not a title'), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(search).controller!.text, 'aNOth');
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('Telegram list listens to the replacement client only', (
      tester,
    ) async {
      Future<TelegramClient> ready(String title) async {
        final (owner, _) = await start(
          tester,
          loggedIn: true,
          seed: (engine) => engine.addChat(10, title),
        );
        await tester.runAsync(() async {
          await owner.telegram.enable();
          await _waitForIroh(() =>
              owner.telegram.client?.chats.containsKey(10) == true);
        });
        return owner.telegram.client!;
      }

      final first = await ready('Original');
      final next = await ready('Replacement');
      Future<void> show(TelegramClient client) => tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: TelegramChatList(client: client, open: (_) {})),
        ),
      );
      await show(first);
      expect(find.text('Original'), findsOneWidget);
      await show(next);
      expect(find.text('Replacement'), findsOneWidget);
      next.chats[10]!.title = 'Current';
      first.refresh();
      await tester.pump();
      expect(find.text('Replacement'), findsOneWidget);
      next.refresh();
      await tester.pump();
      expect(find.text('Current'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram inbox badge ignores an older read update', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TelegramChatList(client: owner.telegram.client!, open: (_) {}),
          ),
        ),
      );
      void read(int marker, int unread) {
        engine.emit({
          '@type': 'updateChatReadInbox',
          'chat_id': 10,
          'last_read_inbox_message_id': marker,
          'unread_count': unread,
        });
      }

      await tester.pumpAndSettle();
      final before = engine.historyReads;
      read(100, 3);
      read(99, 7);
      await tester.pumpAndSettle();
      expect(find.text('3'), findsOneWidget);
      expect(find.text('7'), findsNothing);
      read(100, 0);
      await tester.pumpAndSettle();
      expect(find.text('3'), findsNothing);
      expect(engine.historyReads, before);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram quotes stay in the source chat and follow filters', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester, writable: true);
      void quote(int id, Object chatId) {
        engine.emit({
          '@type': 'updateNewMessage',
          'message': {
            ...FakeTdEngine.message(id: id, chatId: 10, text: 'reply $id'),
            'reply_to': {
              '@type': 'messageReplyToMessage',
              'chat_id': chatId,
              'message_id': 100,
            },
          },
        });
      }

      Finder preview(int id, String text) => find.descendant(
        of: find.byKey(ValueKey('telegram-message-$id')),
        matching: find.text(text),
      );
      quote(102, 11);
      quote(103, '10');
      quote(104, 'oops');
      quote(106, '0x0');
      await tester.pumpAndSettle();
      expect(preview(103, 'first'), findsOneWidget);
      expect(preview(102, 'first'), findsNothing);
      expect(preview(104, 'first'), findsNothing);
      expect(preview(106, 'first'), findsNothing);
      owner.telegram.client!.mods.hiddenWords = ['first'];
      quote(105, 0);
      await tester.pumpAndSettle();
      expect(preview(103, 'first'), findsNothing);
      expect(preview(105, 'first'), findsNothing);
      owner.telegram.client!.mods.hiddenWords = [];
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 100,
        'new_content': {
          '@type': 'messageText',
          'text': {'text': 'updated'},
        },
      });
      await tester.pumpAndSettle();
      expect(preview(103, 'updated'), findsOneWidget);
      expect(preview(105, 'updated'), findsOneWidget);
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [100],
        'is_permanent': true,
      });
      await tester.pumpAndSettle();
      expect(preview(103, 'updated'), findsNothing);
      expect(preview(105, 'updated'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    final draftField = find.byKey(const ValueKey('telegram-composer'));
    final sendButton = find.byKey(const ValueKey('telegram-send'));
    String draft(WidgetTester tester) =>
        tester.widget<TextField>(draftField).controller!.text;

    for (final evicted in [false, true]) {
      testWidgets('Telegram draft after chat refresh, evicted=$evicted', (
        tester,
      ) async {
        final (owner, engine) = await openFixture(tester, writable: true);
        final client = owner.telegram.client!;
        await tester.enterText(draftField, 'unsent');
        final send = tester.widget<IconButton>(sendButton).onPressed!;
        if (evicted) {
          client.chats.remove(10);
          client.refresh();
        }
        engine.emit({
          '@type': 'updateNewChat',
          'chat': engine.addChat(10, 'Updated'),
        });
        await tester.pumpAndSettle();
        expect(draftField, evicted ? findsNothing : findsOneWidget);
        send();
        await tester.pumpAndSettle();
        expect(engine.count('sendMessage'), evicted ? 0 : 1);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(engine.count('closeChat'), 1);
      });
    }

    for (final failed in ['openChat', 'getChatHistory']) {
      testWidgets('Telegram retries a failed $failed once in place', (
        tester,
      ) async {
        final (owner, engine) = await openFixture(
          tester,
          hold: failed,
          writable: true,
          groupChat: failed == 'getChatHistory',
          canary: true,
        );
        engine.refuseOpen = failed;
        engine.released.complete();
        await tester.pumpAndSettle();
        await tester.enterText(draftField, 'still typing');
        final retry = find.byKey(const ValueKey('telegram-retry-open'));
        expect(retry, findsOneWidget);
        expect(find.textContaining('offline detail'), findsNothing);
        final next = FakeTdEngine.message(id: 102, chatId: 10, text: 'live');
        engine.history[10]!.add(next);
        engine.emit({'@type': 'updateNewMessage', 'message': next});
        await tester.pumpAndSettle();
        expect(find.text('live'), findsOneWidget);
        expect(engine.count(failed), 1);
        expect(engine.historyReads, 0);
        engine.refuseOpen = null;
        final resume = tester.widget<TextButton>(retry).onPressed!;
        resume();
        resume();
        await tester.pumpAndSettle();
        expect(find.text('first'), findsOneWidget);
        expect(find.text('live'), findsOneWidget);
        expect(draft(tester), 'still typing');
        expect(retry, findsNothing);
        expect(engine.count('openChat'), failed == 'openChat' ? 2 : 1);
        expect(engine.count('getChatHistory'), failed == 'openChat' ? 1 : 2);
        expect(engine.historyReads, 1);
        owner.telegram.client!.selfUserId++;
        owner.telegram.client!.refresh();
        resume();
        await tester.pumpAndSettle();
        expect(engine.count(failed), 2);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('Telegram blocked draft stays editable without a send', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester, writable: true);
      owner.telegram.mods.install(
        '{"id":"test","name":"Block","permissions":["editOutgoing"],'
        '"rules":[{"do":"block","contains":"blocked"}]}',
      );
      await tester.enterText(draftField, 'blocked');
      await tester.tap(sendButton);
      await tester.pumpAndSettle();
      expect(engine.count('sendMessage'), 0);
      expect(draft(tester), 'blocked');
      expect(find.text('A message filter blocked this draft.'), findsOneWidget);
      ScaffoldMessenger.of(tester.element(draftField)).removeCurrentSnackBar();
      await tester.pumpAndSettle();
      await tester.enterText(draftField, 'allowed');
      await tester.tap(sendButton);
      await tester.pumpAndSettle();
      expect(engine.count('sendMessage'), 1);
      expect(draft(tester), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Telegram delayed send preserves the next draft', (
      tester,
    ) async {
      final (_, engine) = await openFixture(
        tester,
        writable: true,
        hold: 'sendMessage',
      );
      await tester.enterText(draftField, 'one');
      await tester.tap(sendButton);
      await tester.pump();
      expect(engine.entered.isCompleted, isTrue);
      await tester.enterText(draftField, 'two');
      engine.released.complete();
      await tester.pumpAndSettle();
      expect(engine.count('sendMessage'), 1);
      expect(draft(tester), 'two');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final edit in [false, true]) {
      testWidgets('Telegram composer rechecks a changed target edit=$edit', (
        tester,
      ) async {
        final (_, engine) = await openFixture(tester, writable: true);
        final id = edit ? 101 : 100;
        final bubble = find.byKey(ValueKey('telegram-message-$id'));
        await tester.longPressAt(
          tester.getTopLeft(bubble) + const Offset(20, 10),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(ValueKey(edit ? 'telegram-edit' : 'telegram-reply')),
        );
        await tester.pumpAndSettle();
        await tester.enterText(draftField, 'keep my changes');
        engine.emit(
          edit
              ? {
                  '@type': 'updateMessageContent',
                  'chat_id': 10,
                  'message_id': id,
                  'new_content': {
                    '@type': 'messageText',
                    'text': {'text': 'changed elsewhere'},
                  },
                }
              : {
                  '@type': 'updateDeleteMessages',
                  'chat_id': 10,
                  'message_ids': [id],
                  'is_permanent': true,
                  'from_cache': false,
                },
        );
        await tester.pumpAndSettle();
        await tester.tap(sendButton);
        await tester.pumpAndSettle();
        expect(engine.count('sendMessage'), 0);
        expect(engine.count('editMessageText'), 0);
        expect(draft(tester), 'keep my changes');
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final edit in [false, true]) {
      testWidgets(
        'Telegram composer sends to the selected current target edit=$edit',
        (tester) async {
          final (_, engine) = await openFixture(tester, writable: true);
          final id = edit ? 101 : 100;
          final bubble = find.byKey(ValueKey('telegram-message-$id'));
          await tester.longPressAt(
            tester.getTopLeft(bubble) + const Offset(20, 10),
          );
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(ValueKey(edit ? 'telegram-edit' : 'telegram-reply')),
          );
          await tester.pumpAndSettle();
          await tester.enterText(draftField, 'confirmed');
          await tester.tap(sendButton);
          await tester.pumpAndSettle();
          final request = engine.requests.singleWhere(
            (r) => r['@type'] == (edit ? 'editMessageText' : 'sendMessage'),
          );
          expect(
            edit
                ? request['message_id']
                : (request['reply_to'] as Map)['message_id'],
            id,
          );
          expect(draft(tester), isEmpty);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    Future<void> openActions(WidgetTester tester, [int id = 100]) async {
      final bubble = find.byKey(ValueKey('telegram-message-$id'));
      await tester.longPressAt(
        tester.getTopLeft(bubble) + const Offset(20, 10),
      );
      await tester.pumpAndSettle();
    }

    void replaceFirst(_HeldChatEngine engine) {
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 100,
        'new_content': {
          '@type': 'messageText',
          'text': {'text': 'replacement'},
        },
      });
    }

    final sendOptions = find.byKey(const ValueKey('telegram-send-options'));

    testWidgets('Telegram send options cannot apply an immediate edit', (
      tester,
    ) async {
      final (_, engine) = await openFixture(
        tester,
        writable: true,
        canary: true,
      );
      await openActions(tester, 101);
      await tester.tap(find.byKey(const ValueKey('telegram-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(draftField, 'edited');
      await tester.tap(sendOptions);
      await tester.pumpAndSettle();
      if (find.text('Send silently').evaluate().isNotEmpty) {
        await tester.tap(find.text('Send silently'));
        await tester.pumpAndSettle();
      }
      expect(engine.count('editMessageText'), 0);
      expect(find.text('Send later…'), findsNothing);
      expect(draft(tester), 'edited');
      await tester.tap(sendButton);
      await tester.pumpAndSettle();
      expect(engine.count('editMessageText'), 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final scenario in [
      'silent',
      'changed menu',
      'date draft',
      'time draft',
      'actor',
      'closed',
      'permission',
      'chat',
      'past',
      'reply',
      'schedule',
    ]) {
      testWidgets('Telegram send options $scenario', (tester) async {
        final (owner, engine) = await openFixture(
          tester,
          writable: true,
          canary: true,
        );
        if (scenario == 'reply') {
          await openActions(tester);
          await tester.tap(find.byKey(const ValueKey('telegram-reply')));
          await tester.pumpAndSettle();
        }
        await tester.enterText(draftField, 'initial');
        final composer = tester.widget<TextField>(draftField).controller!;
        await tester.tap(sendOptions);
        await tester.pumpAndSettle();
        final silent = scenario == 'silent' || scenario == 'changed menu';
        if (scenario == 'changed menu') composer.text = 'new draft';
        await tester.tap(find.text(silent ? 'Send silently' : 'Send later…'));
        await tester.pumpAndSettle();
        final tomorrow = DateTime.now().add(const Duration(days: 1));
        final later = DateTime(
          tomorrow.year,
          tomorrow.month,
          tomorrow.day,
          15,
          20,
        );
        if (!silent) {
          expect(find.byType(DatePickerDialog), findsOneWidget);
          if (scenario == 'date draft') composer.text = 'new draft';
          Navigator.of(
            tester.element(find.byType(DatePickerDialog)),
          ).pop(scenario == 'past' ? DateTime.now() : later);
          await tester.pumpAndSettle();
          if (scenario == 'date draft') {
            expect(find.byType(TimePickerDialog), findsNothing);
          } else {
            expect(find.byType(TimePickerDialog), findsOneWidget);
            if (scenario == 'time draft') composer.text = 'new draft';
            if (scenario == 'actor') owner.telegram.client!.selfUserId++;
            if (scenario == 'closed') {
              engine.emit({
                '@type': 'updateAuthorizationState',
                'authorization_state': {'@type': 'authorizationStateClosed'},
              });
            }
            if (scenario == 'permission') {
              engine.emit({
                '@type': 'updateChatPermissions',
                'chat_id': 10,
                'permissions': {'can_send_basic_messages': false},
              });
            }
            if (scenario == 'reply') replaceFirst(engine);
            if (scenario == 'chat') {
              engine.emit({
                '@type': 'updateNewChat',
                'chat': {...engine.chats[10]!},
              });
            }
            await tester.pumpAndSettle();
            Navigator.of(tester.element(find.byType(TimePickerDialog))).pop(
              scenario == 'past'
                  ? const TimeOfDay(hour: 0, minute: 0)
                  : const TimeOfDay(hour: 15, minute: 20),
            );
            await tester.pumpAndSettle();
          }
        }
        final expected = scenario == 'schedule' || scenario == 'silent';
        expect(engine.count('sendMessage'), expected ? 1 : 0);
        if (expected) {
          final sent = engine.requests.singleWhere(
            (r) => r['@type'] == 'sendMessage',
          );
          final options = sent['options'] as Map;
          expect(options['disable_notification'], silent);
          if (!silent) {
            expect(
              (options['scheduling_state'] as Map)['send_date'],
              later.millisecondsSinceEpoch ~/ 1000,
            );
          }
          expect(draft(tester), isEmpty);
        } else if (!['actor', 'closed', 'permission'].contains(scenario)) {
          if (scenario == 'past') {
            expect(
              find.text('Choose a valid time in the future.'),
              findsOneWidget,
            );
          }
          expect(
            draft(tester),
            scenario.contains('draft') || scenario == 'changed menu'
                ? 'new draft'
                : 'initial',
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('Telegram checks a reaction target after the sheet closes', (
      tester,
    ) async {
      final (_, engine) = await openFixture(tester, writable: true);
      await openActions(tester);
      replaceFirst(engine);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('telegram-react-👍')));
      await tester.pumpAndSettle();
      expect(engine.count('addMessageReaction'), 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final held in [false, true]) {
      testWidgets('Telegram drops obsolete translations held=$held', (
        tester,
      ) async {
        final (owner, engine) = await openFixture(
          tester,
          hold: held ? 'translateText' : null,
          writable: true,
        );
        owner.telegram.client!.mods.translateTo = 'es';
        await openActions(tester);
        final translate = find.byKey(const ValueKey('telegram-translate'));
        await tester.tap(translate);
        await tester.pumpAndSettle();
        if (held) {
          expect(engine.entered.isCompleted, isTrue);
        } else {
          expect(find.text('[es] first'), findsOneWidget);
        }
        replaceFirst(engine);
        await tester.pumpAndSettle();
        if (held) {
          engine.released.complete();
          await tester.pumpAndSettle();
        }
        expect(find.text('[es] first'), findsNothing);
        await openActions(tester);
        await tester.tap(translate);
        await tester.pumpAndSettle();
        expect(find.text('[es] replacement'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final scenario in [
      'actor',
      'dismissed',
      'covered',
      'cancelled',
      'restored caption',
      'chat',
      'permission',
      'reply',
      'editing',
      'caption',
      'failure',
      'late draft',
      'success',
    ]) {
      testWidgets('Telegram attachment picker isolates $scenario', (
        tester,
      ) async {
        final (owner, engine) = await openFixture(
          tester,
          hold: scenario == 'late draft' ? 'sendMessage' : null,
          writable: true,
        );
        final client = owner.telegram.client!;
        final picked = Completer<void>();
        var launches = 0;
        const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            launches++;
            await picked.future;
            if (scenario == 'cancelled') return null;
            return [
              {'path': '/synthetic/demo.txt', 'name': 'demo.txt', 'size': 1},
            ];
          },
        );
        if (scenario == 'reply' ||
            scenario == 'success' ||
            scenario == 'editing') {
          final edit = scenario == 'editing';
          await openActions(tester, edit ? 101 : 100);
          await tester.tap(
            find.byKey(ValueKey(edit ? 'telegram-edit' : 'telegram-reply')),
          );
          await tester.pumpAndSettle();
        }
        await tester.enterText(draftField, 'caption');
        await tester.tap(find.byIcon(Icons.attach_file));
        await tester.pump();
        switch (scenario) {
          case 'dismissed':
            await tester.pumpWidget(const SizedBox.shrink());
          case 'covered':
            unawaited(
              showDialog<void>(
                context: tester.element(draftField),
                builder: (_) => const AlertDialog(title: Text('Dialog')),
              ),
            );
            await tester.pumpAndSettle();
          case 'restored caption':
            await tester.enterText(draftField, 'intermediate');
            await tester.enterText(draftField, 'caption');
          case 'actor':
            client.selfUserId++;
            client.refresh();
          case 'chat':
            engine.emit({
              '@type': 'updateNewChat',
              'chat': engine.addChat(10, 'Replacement'),
            });
          case 'permission':
            engine.emit({
              '@type': 'updateChatPermissions',
              'chat_id': 10,
              'permissions': {'can_send_basic_messages': false},
            });
          case 'reply':
            replaceFirst(engine);
          case 'caption':
            await tester.enterText(draftField, 'replacement');
          case 'failure':
            engine.refuseAttachments = true;
        }
        await tester.pump();
        picked.complete();
        await tester.pumpAndSettle();
        if (scenario == 'late draft') {
          expect(engine.entered.isCompleted, isTrue);
          await tester.enterText(draftField, 'replacement');
          engine.released.complete();
          await tester.pumpAndSettle();
        }
        final dispatched = const [
          'success',
          'late draft',
          'failure',
        ].contains(scenario);
        expect(engine.count('sendMessage'), dispatched ? 1 : 0);
        expect(launches, scenario == 'editing' ? 0 : 1);
        if (scenario == 'success') {
          final request = engine.requests.singleWhere(
            (r) => r['@type'] == 'sendMessage',
          );
          expect((request['reply_to'] as Map)['message_id'], 100);
          final input = request['input_message_content'] as Map;
          expect((input['caption'] as Map)['text'], 'caption');
          expect(draft(tester), isEmpty);
        } else if (scenario == 'caption' || scenario == 'late draft') {
          expect(draft(tester), 'replacement');
        } else if (!const [
          'actor',
          'permission',
          'dismissed',
        ].contains(scenario)) {
          expect(draft(tester), 'caption');
        }
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final scenario in [
      'actor',
      'replacement',
      'choice',
      'choice ABA',
      'inactive',
      'enable',
      'disable',
      'export',
      'export replacement',
    ]) {
      testWidgets('Telegram chat menu isolates $scenario', (tester) async {
        final (owner, engine) = await openFixture(tester, writable: true);
        final client = owner.telegram.client!;
        final bridge = owner.telegram.bridge;
        if (scenario == 'disable') bridge.setChat(10, true);
        var launches = 0;
        Object? pickerArguments;
        const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            launches++;
            pickerArguments = call.arguments;
            return scenario == 'export' ? '/document/exported' : null;
          },
        );
        await tester.tap(find.byKey(const ValueKey('telegram-chat-menu')));
        await tester.pumpAndSettle();
        switch (scenario) {
          case 'actor':
            client.selfUserId++;
            client.refresh();
          case 'replacement' || 'export replacement':
            engine.emit({
              '@type': 'updateNewChat',
              'chat': engine.addChat(10, 'Replacement'),
            });
          case 'choice' || 'choice ABA':
            bridge.setChat(10, true);
            if (scenario == 'choice ABA') bridge.setChat(10, false);
            client.refresh();
          case 'inactive':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
        }
        await tester.pumpAndSettle();
        await tester.tap(
          scenario.startsWith('export')
              ? find.text('Export loaded messages')
              : find.byKey(const ValueKey('telegram-relay-chat')),
        );
        await tester.pumpAndSettle();
        if (scenario == 'inactive') {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pumpAndSettle();
        }
        expect(launches, scenario == 'export' ? 1 : 0);
        if (scenario == 'export') {
          final args = pickerArguments! as Map;
          expect(args['fileName'], 'telegram-chat-10.json');
          expect(utf8.decode((args['bytes'] as List).cast<int>()),
              contains('Conest (unofficial Telegram client)'));
        }
        expect(
          bridge.chats.contains(10),
          scenario == 'enable' || scenario == 'choice',
        );
        // Flush the existing debounced settings save in the two positive cases.
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final scenario in ['current', 'replacement', 'inactive']) {
      testWidgets(
        'Telegram export reports picker errors only to its owner $scenario',
        (tester) async {
          final (owner, engine) = await openFixture(tester, writable: true);
          final result = Completer<Object?>();
          const channel = MethodChannel(
            'miguelruivo.flutter.plugins.filepicker',
          );
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            (_) => result.future,
          );
          await tester.tap(find.byKey(const ValueKey('telegram-chat-menu')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Export loaded messages'));
          await tester.pump();
          if (scenario == 'replacement') {
            engine.emit({
              '@type': 'updateNewChat',
              'chat': engine.addChat(10, 'Replacement'),
            });
            await tester.pump();
          }
          if (scenario == 'inactive') {
            tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          }
          result.completeError(
            PlatformException(code: 'export-failed', message: 'picker failed'),
          );
          await tester.pumpAndSettle();
          expect(
            find.textContaining('picker failed'),
            scenario == 'current' ? findsOneWidget : findsNothing,
          );
          if (scenario == 'inactive') {
            tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          }
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('Telegram retires an open reply sheet on login change', (
      tester,
    ) async {
      final (owner, engine) = await openFixture(tester, writable: true);
      final bubble = find.byKey(const ValueKey('telegram-message-100'));
      await tester.longPressAt(
        tester.getTopLeft(bubble) + const Offset(20, 10),
      );
      await tester.pumpAndSettle();
      final client = owner.telegram.client!;
      client.selfUserId++;
      client.refresh();
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('telegram-reply')));
      await tester.pumpAndSettle();
      expect(draftField, findsNothing);
      expect(engine.count('sendMessage'), 0);
      expect(engine.count('editMessageText'), 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a chat sends, shows deletions and sponsored messages', (
      tester,
    ) async {
      final (controller, engine) = await start(
        tester,
        loggedIn: true,
        seed: (engine) {
          engine.addChat(
            10,
            'Bob',
            order: 300,
            messages: [
              FakeTdEngine.message(id: 100, chatId: 10, text: 'hello Alice'),
            ],
          );
          engine.addChat(11, 'News', type: 'channel', order: 200);
          engine.sponsored.add({
            '@type': 'sponsoredMessage',
            'message_id': 9,
            'title': 'Brand',
            'content': {
              '@type': 'messageText',
              'text': {'text': 'Buy now'},
            },
          });
        },
      );
      await tester.runAsync(controller.telegram.enable);
      await tester.runAsync(() async {
        for (var i = 0; i < 100; i++) {
          if (controller.telegram.client?.chats.length == 2) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TelegramChatList(
              client: controller.telegram.client!,
              open: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Bob'), findsOneWidget);
      expect(find.text('hello Alice'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(controller: controller, chatId: 10),
        ),
      );
      await settleUi(tester);
      expect(find.text('hello Alice'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('telegram-composer')),
        'hi Bob',
      );
      await tester.tap(find.byKey(const ValueKey('telegram-send')));
      await settleUi(tester);
      expect(find.text('hi Bob'), findsOneWidget);
      expect(
        engine.requests.where((r) => r['@type'] == 'sendMessage'),
        hasLength(1),
      );

      // Bob deletes his message: only a notice is left.
      engine.emit({
        '@type': 'updateDeleteMessages',
        'chat_id': 10,
        'message_ids': [100],
        'is_permanent': true,
        'from_cache': false,
      });
      await settleUi(tester);
      expect(find.text('hello Alice'), findsNothing);
      expect(find.text('Deleted by sender'), findsOneWidget);

      // A channel is read only and shows what advertisers paid for.
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(
            key: const ValueKey('chat-11'),
            controller: controller,
            chatId: 11,
          ),
        ),
      );
      await settleUi(tester);
      expect(find.byKey(const ValueKey('telegram-composer')), findsNothing);
      expect(find.text('Only admins can post here'), findsOneWidget);
      expect(find.textContaining('Sponsored'), findsOneWidget);
      expect(find.text('Buy now'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });
  });

  group('Telegram bridge between own devices', () {
    testWidgets('bridge chat opens and clears its projected unread count', (tester) async {
      final engine = FakeTdEngine(loggedIn: true, selfId: 99);
      final root = Directory.systemTemp.createTempSync('tg-bridge-ui-');
      addTearDown(() => root.delete(recursive: true));
      final controller = (await tester.runAsync(() async {
        final controller = await _createController(
          relayClient: _FakeRelayClient(), displayName: 'Phone',
          telegramApiKeys: TelegramApiKeys.parse('424242', 'abcdef0123456789abcdef0123456789'),
          tdEngineFactory: () => engine, telegramDirectory: () async => root,
        );
        await controller.telegram.enable();
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.ready);
        engine.emit({'@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateWaitPhoneNumber'}});
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.waitPhone);
        return controller;
      }))!;
      addTearDown(controller.dispose);
      expect(controller.telegramBridgeInbox.accept({
        'chat': '10', 'id': '1', 'title': 'Bridge chat', 'from': 'Bob',
        'text': 'A message', 'out': false,
        'at': DateTime.now().toUtc().toIso8601String(),
      }), isTrue);
      final source = TelegramBridgeChatSource(controller);
      expect(source.chats().single.unread, 1);
      final stale = source.chats().single;
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(builder: (context) => Scaffold(body: TextButton(
          onPressed: () => source.chats(context).single.open(context),
          child: const Text('Open bridge'),
        ))),
      ));
      await tester.tap(find.text('Open bridge'));
      await tester.pumpAndSettle();
      expect(find.byType(TelegramBridgedChatScreen), findsOneWidget);
      expect(find.text('A message'), findsOneWidget);
      expect(source.chats().single.unread, 0);
      await tester.runAsync(() async {
        engine.emit({'@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'}});
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.ready);
      });
      await tester.pump();
      expect(find.text('A message'), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      stale.open(tester.element(find.text('Open bridge')));
      await tester.pumpAndSettle();
      expect(find.byType(TelegramBridgedChatScreen), findsNothing);
      await tester.runAsync(() async {
        engine.emit({'@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateWaitPhoneNumber'}});
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.waitPhone);
      });
      await tester.pump();
      stale.open(tester.element(find.text('Open bridge')));
      await tester.pumpAndSettle();
      expect(find.text('A message'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      controller.telegramBridgeInbox.chats.remove('10');
      expect(controller.telegramBridgeInbox.accept({
        'chat': '10', 'id': '2', 'title': 'New bridge', 'text': 'New copy',
        'at': DateTime.now().toUtc().toIso8601String(),
      }), isTrue);
      stale.open(tester.element(find.text('Open bridge')));
      await tester.pumpAndSettle();
      expect(find.byType(TelegramBridgedChatScreen), findsNothing);
      source.chats().single.open(tester.element(find.text('Open bridge')));
      await tester.pumpAndSettle();
      expect(find.text('New copy'), findsOneWidget);
      final screenContext = tester.element(find.byType(TelegramBridgedChatScreen));
      unawaited(Navigator.of(screenContext).push<void>(MaterialPageRoute(
        builder: (_) => const Scaffold(body: Text('Overlay')),
      )));
      await tester.pumpAndSettle();
      expect(controller.telegramBridgeInbox.accept({
        'chat': '10', 'id': '3', 'title': 'New bridge', 'text': 'While hidden',
        'at': DateTime.now().toUtc().toIso8601String(),
      }), isTrue);
      await tester.runAsync(() async {
        engine.emit({'@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'}});
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.ready);
        engine.emit({'@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateWaitPhoneNumber'}});
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.waitPhone);
      });
      await tester.pump();
      expect(controller.telegramBridgeInbox.chats['10']!.unread, 1);
      Navigator.of(tester.element(find.text('Overlay'))).pop();
      await tester.pumpAndSettle();
      expect(controller.telegramBridgeInbox.chats['10']!.unread, 0);
      controller.telegramBridgeInbox.chats.remove('10');
      expect(controller.telegramBridgeInbox.accept({
        'chat': '10', 'id': '4', 'title': 'Replacement', 'text': 'Wrong copy',
        'at': DateTime.now().toUtc().toIso8601String(),
      }), isTrue);
      await tester.runAsync(() async {
        engine.emit({'@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateReady'}});
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.ready);
        engine.emit({'@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateWaitPhoneNumber'}});
        await _waitForIroh(() => controller.telegram.client?.auth == TgAuth.waitPhone);
      });
      await tester.pump();
      expect(find.text('Wrong copy'), findsNothing);
      expect(controller.telegramBridgeInbox.chats['10']!.unread, 1);
      expect(find.text('Unavailable'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      final beforeBuild = source.chats().single;
      beforeBuild.open(tester.element(find.text('Open bridge')));
      controller.telegramBridgeInbox.chats.remove('10');
      expect(controller.telegramBridgeInbox.accept({
        'chat': '10', 'id': '5', 'title': 'New account', 'text': 'Newer copy',
        'at': DateTime.now().toUtc().toIso8601String(),
      }), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('Newer copy'), findsNothing);
      expect(find.text('Unavailable'), findsOneWidget);
      expect(controller.telegramBridgeInbox.chats['10']!.unread, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });

    test('old Telegram relays cannot leave before or after a new review', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final dir = Directory.systemTemp.createTempSync('conest-tg-review-');
      addTearDown(() => dir.delete(recursive: true));
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        transportRegistryFactory: network.registry,
      );
      addTearDown(owner.dispose);
      final source = await _createController(
        relayClient: relay,
        displayName: 'Source',
        transportRegistryFactory: network.registry,
        telegramApiKeys: TelegramApiKeys.parse(
          '424242',
          'abcdef0123456789abcdef0123456789',
        ),
        telegramDirectory: () async => dir,
        tdEngineFactory: () => FakeTdEngine(loggedIn: true)
          ..addChat(10, 'Bob')
          ..addChat(11, 'Alice')
          ..addChat(1, 'Saved', userId: 1),
      );
      addTearDown(source.dispose);
      await source.setOwnDeviceSyncSpeed(SyncSpeed.paused);
      final qr = await source.startLinkAsNewDevice();
      await owner.startLinkFromQrCode(qr);
      await _waitForIroh(() => source.linkCode != null && owner.linkCode != null);
      await source.confirmLinkCode();
      await owner.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(owner.pollNow());
        return source.linkState == LinkState.linked && source.ownDevices.isNotEmpty;
      });
      final target = owner.identity!.deviceId;
      final service = source.telegram;
      await service.enable();
      await _waitForIroh(
        () => service.client?.chats[10] != null && service.client?.bridgeLogin != null,
      );
      service.bridge.setChat(10, true);
      service.saveBridge();
      Map<String, Object?> row(int id, int chat) => {
        'chat': '$chat',
        'id': '$id',
        'text': 'message $id',
        'at': DateTime.now().toUtc().toIso8601String(),
        if (chat == 1) 'saved': true,
      };
      void enqueue(int id, {int chat = 10}) => source.queueOwnSyncForTesting(target, {
        'type': 'tgx',
        'items': [row(id, chat)],
      });
      enqueue(1);
      expect(source.queuedSyncForTesting('tgx', target), 1);
      await service.stop();
      // Simulate an upgrade with a queued control and no historical actor ID.
      service.writeBridge!({'chats': [10]});
      expect(service.bridgeSendAllowed, isFalse);
      enqueue(2);
      expect(source.queuedSyncForTesting('tgx', target), 1);
      await service.start();
      await _waitForIroh(
        () => service.relayReviewPending && service.client?.chats[10] != null,
      );
      expect(source.queuedSyncForTesting('tgx', target), 0);
      enqueue(3);
      expect(source.queuedSyncForTesting('tgx', target), 0);
      final review = service.reviewRelay()!;
      expect(
        await review.save(saved: false, selected: {review.chats.single}),
        isTrue,
      );
      expect(source.queuedSyncForTesting('tgx', target), 0);
      enqueue(4);
      final batch = source.queuedSyncEventsForTesting('tgx', target).single;
      expect((batch['items'] as List).single['text'], 'message 4');

      List<String> queued() => [
        for (final event in source.queuedSyncEventsForTesting('tgx', target))
          for (final item in event['items'] as List) item['id'] as String,
      ];
      // Another active grant cannot authorize a disabled destination.
      service.bridge.setChat(11, true);
      service.bridge.savedMessages = true;
      service.saveBridge();
      enqueue(5, chat: 11);
      enqueue(6, chat: 1);
      expect(queued(), ['4', '5', '6']);
      service.bridge.setChat(10, false);
      service.saveBridge();
      enqueue(7);
      source.queueOwnSyncForTesting(target, {
        'type': 'tgx',
        'items': [row(8, 11), row(9, 10)],
      });
      expect(queued(), ['5', '6']);
      service.bridge.setChat(10, true);
      service.bridge.savedMessages = false;
      service.saveBridge();
      enqueue(10, chat: 1);
      enqueue(11);
      expect(queued(), ['5', '11']);
      service.bridge.savedMessages = true;
      service.saveBridge();
      expect(queued(), ['5', '11']);
    });

    test('Telegram bridge batches stay on the original account across a link', () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final engine = FakeTdEngine(loggedIn: true)..addChat(10, 'Bob', order: 300);
      final dir = Directory.systemTemp.createTempSync('conest-tg-link-');
      addTearDown(() => dir.delete(recursive: true));
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        transportRegistryFactory: network.registry,
      );
      addTearDown(owner.dispose);
      final source = await _createController(
        relayClient: relay,
        displayName: 'Source',
        transportRegistryFactory: network.registry,
        telegramApiKeys: TelegramApiKeys.parse('424242', 'abcdef0123456789abcdef0123456789'),
        telegramDirectory: () async => dir,
        tdEngineFactory: () => engine.closed ? FakeTdEngine() : engine,
      );
      addTearDown(source.dispose);
      await source.setOwnDeviceSyncSpeed(SyncSpeed.paused);
      await source.telegram.enable();
      final client = source.telegram.client!;
      await _waitForIroh(() => client.chats[10] != null && client.bridgeLogin != null);
      for (final id in [1, 2]) {
        engine.emit({
          '@type': 'updateNewMessage',
          'message': FakeTdEngine.message(id: id, chatId: 10, text: 'message $id'),
        });
      }
      await _waitForIroh(() => client.visibleMessage(10, 2) != null);
      source.telegram.bridge.setChat(10, true);
      source.telegram.saveBridge();
      void Function() pending(int id) {
        late void Function() flush;
        runZoned(
          () => client.onLiveMessage!(client.visibleMessage(10, id)!, client.chats[10]!),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, delay, callback) {
              expect(delay, const Duration(seconds: 4));
              flush = callback;
              return parent.createTimer(zone, delay, callback)..cancel();
            },
          ),
        );
        return flush;
      }

      final old = source.identity!.accountId;
      final stale = pending(1);
      final qr = await source.startLinkAsNewDevice();
      await owner.startLinkFromQrCode(qr);
      await _waitForIroh(() => source.linkCode != null && owner.linkCode != null);
      await source.confirmLinkCode();
      await owner.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(owner.pollNow());
        return source.linkState == LinkState.linked && source.ownDevices.isNotEmpty;
      });
      expect(source.identity!.accountId, isNot(old));
      expect(source.telegram.client, same(client));
      final target = owner.identity!.deviceId;
      stale();
      expect(source.queuedSyncForTesting('tgx', target), 0);
      final fresh = pending(2);
      stale();
      expect(source.queuedSyncForTesting('tgx', target), 0);
      // Starting and cancelling another link keeps the current owner. So
      // does an ordinary temporary stop before the batch is due.
      final current = source.identity!.accountId;
      await source.startLinkAsNewDevice(leaveCurrentAccount: true);
      source.cancelLink();
      await source.telegram.stop();
      expect(source.identity!.accountId, current);
      fresh();
      final batch = source.queuedSyncEventsForTesting('tgx', target).single;
      expect((batch['items'] as List).single['text'], 'message 2');

      expect(source.telegramBridgeInbox.accept({
        'chat': '10', 'id': '4', 'title': 'First account', 'text': 'Original',
        'at': DateTime.now().toUtc().toIso8601String(),
      }), isTrue);
      final inbox = source.telegramBridgeInbox;
      await source.telegram.addAccount();
      expect(source.queuedSyncForTesting('tgx', target), 0);
      expect(source.telegramBridgeInbox.chats, isEmpty);
      expect(source.telegram.bridgeAvailable, isFalse);
      fresh();
      expect(source.queuedSyncForTesting('tgx', target), 0);
      await source.telegram.selectAccount(source.telegram.accounts.first);
      expect(source.telegramBridgeInbox, same(inbox));
      expect(source.telegramBridgeInbox.chats['10']!.unread, 1);
      expect(source.queuedSyncForTesting('tgx', target), 0);
    });

    test('relays chosen chats as text to a device without Telegram', () async {
      final keys = TelegramApiKeys.parse(
        '424242',
        'abcdef0123456789abcdef0123456789',
      );
      final resetGate = _HeldResetBridge();
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final engine = FakeTdEngine(loggedIn: true)
        ..addChat(10, 'Bob', order: 300)
        ..addChat(11, 'Secret group', order: 200)
        ..addChat(1, '', userId: 1, order: 100);
      final phoneEngine = FakeTdEngine(loggedIn: true, selfId: 99)
        ..addChat(10, 'Bob', order: 300);
      final dir = await Directory.systemTemp.createTemp('conest-tg-br-');
      addTearDown(() => dir.delete(recursive: true));
      Future<MessengerController> make(
        String name, {
        bool telegram = false,
      }) async {
        final controller = await _createController(
          relayClient: relay,
          platformBridge: name == 'Laptop' ? resetGate : null,
          displayName: name,
          transportRegistryFactory: network.registry,
          telegramApiKeys: telegram ? keys : null,
          telegramDirectory: () async => dir,
          tdEngineFactory: telegram ? () => name == 'Phone' ? phoneEngine : engine : null,
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final laptop = await make('Laptop', telegram: true);
      final phone = await make('Phone', telegram: true);
      final qr = await phone.startLinkAsNewDevice();
      await laptop.startLinkFromQrCode(qr);
      await _waitForIroh(
        () =>
            phone.linkState == LinkState.compareCode &&
            laptop.linkState == LinkState.compareCode,
      );
      await phone.confirmLinkCode();
      await laptop.confirmLinkCode();
      await _waitForIroh(() {
        unawaited(laptop.pollNow());
        return phone.linkState == LinkState.linked &&
            laptop.ownDevices.isNotEmpty;
      });

      await laptop.telegram.enable();
      await _waitForIroh(
        () => laptop.telegram.client?.chats.length == 3,
        reason: 'chats did not load',
      );
      // Nothing is relayed until the user chooses.
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 1, chatId: 10, text: 'before'),
      });
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await phone.pollNow();
      expect(phone.telegramBridgeInbox.chats, isEmpty);

      laptop.telegram.bridge.savedMessages = true;
      laptop.telegram.bridge.setChat(10, true);
      laptop.telegram.saveBridge();
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 2, chatId: 10, text: 'relayed hi'),
      });
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: 3, chatId: 11, text: 'not chosen'),
      });
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(
          id: 4,
          chatId: 1,
          text: 'note to self',
          outgoing: true,
          sender: 1,
        ),
      });
      await _waitForIroh(() {
        unawaited(phone.pollNow());
        return phone.telegramBridgeInbox.chats['10']?.messages.length == 1 &&
            phone.telegramBridgeInbox.chats['1']?.messages.length == 1;
      }, reason: 'the messages did not reach the phone');
      final inbox = phone.telegramBridgeInbox;
      expect(inbox.chats['10']!.messages.single.text, 'relayed hi');
      expect(inbox.chats['1']!.saved, isTrue);
      expect(inbox.chats.containsKey('11'), isFalse);
      expect(inbox.chats['10']!.unread, 1);
      final bridge = TelegramBridgeChatSource(phone);
      expect(bridge.chats().singleWhere((chat) => chat.id == '10').unread, 1);
      phone.markBridgedTelegramRead('10');
      expect(phone.telegramBridgeInbox.chats['10']!.unread, 0);
      expect(bridge.chats().singleWhere((chat) => chat.id == '10').unread, 0);
      // The phone holds no session and no key.
      expect(phone.telegram.enabled, isFalse);
      expect(phone.telegram.client, isNull);
      expect(bridge.active, isTrue);
      expect(bridge.chats().map((chat) => chat.id), contains('10'));
      await phone.telegram.enable();
      await _waitForIroh(() => phone.telegram.client?.auth == TgAuth.ready &&
          phone.telegram.client?.selfUserId == 99);
      expect(phone.telegram.client!.selfUserId, 99);
      expect(bridge.active, isFalse);
      expect(bridge.chats(), isEmpty);
      expect(phone.telegramBridgeInbox.chats['10']!.messages.single.text, 'relayed hi');
      phoneEngine.emit({'@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateWaitPhoneNumber'}});
      await _waitForIroh(() => phone.telegram.client?.auth == TgAuth.waitPhone);
      expect(bridge.active, isTrue);
      expect(bridge.chats().singleWhere((chat) => chat.id == '10').unread, 0);
      await phone.telegram.stop();
      expect(bridge.active, isTrue);
      expect(bridge.chats().map((chat) => chat.id), contains('10'));
      // Capture the real batch timer, without waiting four seconds inside
      // the controller's shorter reset deadline. A paused queue makes a
      // handoff observable without depending on transport completion.
      final target = phone.identity!.deviceId;
      await laptop.setOwnDeviceSyncSpeed(SyncSpeed.paused);
      final source = laptop.telegram.client!;
      void Function() pendingFlush() {
        late void Function() flush;
        runZoned(
          () => source.onLiveMessage!(
            source.visibleMessage(10, 2)!,
            source.chats[10]!,
          ),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, delay, callback) {
              expect(delay, const Duration(seconds: 4));
              flush = callback;
              return parent.createTimer(zone, delay, callback);
            },
          ),
        );
        return flush;
      }
      final before = laptop.queuedSyncForTesting('tgx', target);
      pendingFlush()();
      expect(laptop.queuedSyncForTesting('tgx', target), before + 1);
      final stale = pendingFlush();
      final entered = resetGate.started = Completer<void>();
      final release = resetGate.release = Completer<void>();
      final resetting = laptop.resetIdentity();
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        expect(laptop.identity, isNotNull);
        expect(laptop.ownDevices.single.deviceId, target);
        stale();
        expect(laptop.queuedSyncForTesting('tgx', target), before + 1);
      } finally {
        release.complete();
        await resetting;
      }

      await phone.resetIdentity();
      expect(bridge.active, isFalse);
      expect(bridge.chats(), isEmpty);
    });
  });
}

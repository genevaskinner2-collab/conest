part of 'messenger_controller_test.dart';

void registerMessengerControllerShard01() {
  _registerBeamNoteControls();
  deltaContentControllerTests();
  _localizationControllerTests();
  _xmppControllerTests();
  _telegramControllerTests();
  _discordControllerTests();
  _groupAccountsControllerTests();
  test(
    'Android bootstrap requires balanced power to observe a running Iroh adapter',
    () async {
      for (final (power, expectedStarted) in [
        (null, false),
        (EnergyBudgetSetting.balanced, true),
      ]) {
        final root = Directory.systemTemp.createTempSync(
          'conest_bootstrap_power_',
        );
        addTearDown(() => root.deleteSync(recursive: true));
        final network = _InProcessIrohNetwork();
        final phone = await _createController(
          relayClient: _FakeRelayClient(),
          displayName: 'unused',
          createIdentity: false,
          transportRegistryFactory: network.registry,
          energyPolicy: EnergyPolicy(
            source: _MutablePower(
              const PowerState(hasBattery: true, charging: false),
            ),
            isPhone: true,
          ),
        );
        addTearDown(phone.dispose);
        final path = await runDebugRequest(
          phone,
          DebugRunRequest(
            what: 'none',
            name: 'bootstrap',
            power: power,
            wait: Duration.zero,
            idle: Duration.zero,
            linger: Duration.zero,
          ),
          defaultReportPath: () async => '${root.path}/report.json',
        );
        final report = jsonDecode(File(path).readAsStringSync()) as Map;
        expect(File('$path.invite').readAsStringSync(), isNotEmpty);
        expect(report['nativeIrohStarted'], expectedStarted, reason: '$power');
        expect(phone.coldModeActive, !expectedStarted, reason: '$power');
      }
    },
  );

  test('a desktop notifies only while Conest is not in front', () async {
    final relay = _FakeRelayClient();
    final recorder = _RecordingPlatformBridge();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: recorder,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    Future<void> bobWrites(String body) async {
      await bob.sendMessage(contact: bob.contacts.single, body: body);
      for (var i = 0; i < 5; i++) {
        await alice.pollNow();
        if (alice
            .messagesFor(bob.identity!.deviceId)
            .any((m) => m.body == body)) {
          break;
        }
      }
    }

    alice.setAppForegroundState(true);
    await bobWrites('while looking');
    expect(
      recorder.shown.map((call) => call.body),
      isNot(contains('while looking')),
    );
    alice.setAppForegroundState(false);
    await bobWrites('while away');
    expect(recorder.shown.map((call) => call.body), contains('while away'));
    // Open, but behind other windows (desktops call that inactive, which
    // counts as in front for the rest): notified all the same.
    alice.setAppForegroundState(true);
    alice.setWindowFocused(false);
    await bobWrites('while behind');
    expect(recorder.shown.map((call) => call.body), contains('while behind'));
  });

  test(
    'voice settings reach the audio engine at start and on change',
    () async {
      final recorder = _RecordingPlatformBridge();
      final alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        platformBridge: recorder,
      );
      addTearDown(alice.dispose);
      expect(recorder.appliedVoice, isNotEmpty);
      final next = alice.voiceSettings.copyWith(
        inputMode: VoiceInputMode.voiceActivity,
        outputVolume: 0.5,
      );
      await alice.updateVoiceSettings(next);
      expect(
        recorder.appliedVoice.last.inputMode,
        VoiceInputMode.voiceActivity,
      );
      expect(recorder.appliedVoice.last.outputVolume, 0.5);
      expect(alice.identity!.voiceSettings.outputVolume, 0.5);
      await alice.setCallParticipantVolume('someone', 1.5);
      expect(alice.voiceSettings.volumeFor('someone'), 1.5);
      // Nothing in a call: push-to-talk keys mean nothing.
      expect(alice.callUsesMicrophone, isFalse);
    },
  );

  test(
    'quiet hours, a mute for a while and mentions-only decide notifications',
    () async {
      final relay = _FakeRelayClient();
      final recorder = _RecordingPlatformBridge();
      // The real clock while pairing (it checks clock skew), then set
      // hours of the same day and the next.
      DateTime? clock;
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        platformBridge: recorder,
        nowProvider: () => clock ?? DateTime.now(),
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      alice.setAppForegroundState(false);
      final group = await bob.createGroup(title: 'G', members: bob.contacts);
      Future<void> settle() async {
        for (var i = 0; i < 5; i++) {
          await alice.pollNow();
        }
      }

      _ShowCall? shownFor(String text) =>
          recorder.shown.where((c) => c.body.endsWith(text)).firstOrNull;

      final today = DateTime.now();
      clock = DateTime(today.year, today.month, today.day, 23, 30);
      // Quiet hours (22:00 to 07:00): shown, without sound.
      await alice.updateQuietHours(const QuietHours(enabled: true));
      await bob.sendMessage(contact: bob.contacts.single, body: 'at night');
      await settle();
      expect(shownFor('at night')?.silent, isTrue);
      clock = DateTime(today.year, today.month, today.day + 1, 12);
      await bob.sendMessage(contact: bob.contacts.single, body: 'at noon');
      await settle();
      expect(shownFor('at noon')?.silent, isFalse);

      // Muted for an hour: nothing until it is over.
      final bobId = bob.identity!.deviceId;
      await alice.updateConversationPreferences(
        ConversationKind.direct,
        bobId,
        muted: true,
        mutedFor: const Duration(hours: 1),
      );
      await bob.sendMessage(contact: bob.contacts.single, body: 'while muted');
      await settle();
      expect(shownFor('while muted'), isNull);
      clock = clock.add(const Duration(hours: 2));
      await bob.sendMessage(contact: bob.contacts.single, body: 'mute over');
      await settle();
      expect(shownFor('mute over'), isNotNull);

      // A group set to mentions only.
      await settle();
      await alice.updateConversationPreferences(
        ConversationKind.group,
        group.groupId,
        mentionsOnly: true,
      );
      await bob.sendGroupMessage(groupId: group.groupId, body: 'hello all');
      await settle();
      expect(shownFor('hello all'), isNull);
      await bob.sendGroupMessage(
        groupId: group.groupId,
        body: 'over to @alice',
      );
      await settle();
      expect(shownFor('over to @alice')?.group, isTrue);
    },
  );

  test('a notification names a chat that a tap can open', () async {
    final relay = _FakeRelayClient();
    final recorder = _RecordingPlatformBridge();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: recorder,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    alice.setAppForegroundState(false);
    final group = await bob.createGroup(title: 'Tapped', members: bob.contacts);
    await bob.sendMessage(contact: bob.contacts.single, body: 'direct');
    for (var i = 0; i < 5; i++) {
      await alice.pollNow();
    }
    await bob.sendGroupMessage(groupId: group.groupId, body: 'in the group');
    for (var i = 0; i < 5; i++) {
      await alice.pollNow();
    }
    final direct = recorder.shown.firstWhere((call) => call.body == 'direct');
    expect(
      alice.chatForNotification(direct.conversationId)?.contact?.deviceId,
      bob.identity!.deviceId,
    );
    final inGroup = recorder.shown.firstWhere(
      (call) => call.body.endsWith('in the group'),
    );
    expect(
      alice.chatForNotification(inGroup.conversationId)?.group?.groupId,
      group.groupId,
    );
    expect(alice.chatForNotification('nothing-like-it'), isNull);
  });

  test('notifications show only what the privacy setting allows', () async {
    final relay = _FakeRelayClient();
    final recorder = _RecordingPlatformBridge();
    final vault = _MemoryVaultStore();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: recorder,
      vaultStore: vault,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    alice.setAppForegroundState(false);
    final group = await bob.createGroup(title: 'Plans', members: bob.contacts);
    Future<_ShowCall> notified(Future<void> Function() send) async {
      final before = recorder.shown.length;
      await send();
      for (var i = 0; i < 8 && recorder.shown.length == before; i++) {
        await alice.pollNow();
      }
      return recorder.shown.last;
    }

    expect(alice.identity!.notificationPreview, NotificationPreview.full);
    await alice.updateNotificationPreview(NotificationPreview.senderOnly);
    final direct = await notified(
      () => bob.sendMessage(contact: bob.contacts.single, body: 'secret plan'),
    );
    expect(direct.title, 'Bob');
    expect(direct.body, 'New message');
    expect(direct.recentMessages, isEmpty);
    final inGroup = await notified(
      () => bob.sendGroupMessage(groupId: group.groupId, body: 'meet at 6'),
    );
    expect(inGroup.title, 'Plans');
    expect(inGroup.body, 'New message from Bob');
    expect(inGroup.recentMessages, isEmpty);

    await alice.updateNotificationPreview(NotificationPreview.hidden);
    final hidden = await notified(
      () => bob.sendGroupMessage(groupId: group.groupId, body: 'bring cash'),
    );
    expect(hidden.title, 'Conest');
    expect(hidden.body, 'New message');
    expect(hidden.senderName, 'Conest');
    for (final call in recorder.shown) {
      expect(
        '${call.title} ${call.body} ${call.recentMessages}',
        isNot(anyOf(contains('secret'), contains('meet'), contains('cash'))),
      );
    }
    // Kept as chosen.
    expect(
      IdentityRecord.fromJson(alice.identity!.toJson()).notificationPreview,
      NotificationPreview.hidden,
    );
  });

  test('a reply from a notification is sent and reads the chat', () async {
    final relay = _FakeRelayClient();
    final recorder = _RecordingPlatformBridge();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: recorder,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    alice.setAppForegroundState(false);
    final bobId = bob.identity!.deviceId;
    await bob.sendMessage(contact: bob.contacts.single, body: 'are you up?');
    for (var i = 0; i < 5 && alice.unreadCountFor(bobId) == 0; i++) {
      await alice.pollNow();
    }
    final shown = recorder.shown.firstWhere((c) => c.body == 'are you up?');
    // The actions are labelled in the app's language.
    expect(shown.replyLabel, 'Reply');
    expect(shown.markReadLabel, 'Mark as read');
    expect(
      shown.throughMessageId,
      alice.messagesFor(bobId).singleWhere((m) => !m.outbound).id,
    );
    expect(alice.unreadCountFor(bobId), 1);

    final missingDone = recorder.actionsDone;
    recorder.actions.add((
      conversationId: shown.conversationId,
      action: PlatformBridge.notificationMarkRead,
      text: null,
      throughMessageId: null,
    ));
    await _waitForIroh(() => recorder.actionsDone > missingDone);
    expect(alice.unreadCountFor(bobId), 1);
    for (final boundary in ['', 'not-a-message']) {
      final before = recorder.actionsDone;
      recorder.actions.add((
        conversationId: shown.conversationId,
        action: PlatformBridge.notificationMarkRead,
        text: null,
        throughMessageId: boundary,
      ));
      await _waitForIroh(() => recorder.actionsDone > before);
      expect(alice.unreadCountFor(bobId), 1);
    }
    final replyDone = recorder.actionsDone;
    recorder.actions.add((
      conversationId: shown.conversationId,
      action: PlatformBridge.notificationReply,
      text: 'no boundary reply',
      throughMessageId: null,
    ));
    await _waitForIroh(() => recorder.actionsDone > replyDone);
    expect(alice.messagesFor(bobId).any((m) => m.outbound && m.body == 'no boundary reply'), isTrue);
    expect(alice.unreadCountFor(bobId), 1);

    final doneBefore = recorder.actionsDone;
    recorder.actions.add((
      conversationId: shown.conversationId,
      action: PlatformBridge.notificationReply,
      text: '  yes  ',
      throughMessageId: shown.throughMessageId,
    ));
    for (var i = 0; i < 50; i++) {
      if (alice.messagesFor(bobId).any((m) => m.outbound && m.body == 'yes')) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(
      alice.messagesFor(bobId).where((m) => m.outbound).map((m) => m.body),
      ['no boundary reply', 'yes'],
    );
    for (var i = 0; i < 50 && alice.unreadCountFor(bobId) > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(alice.unreadCountFor(bobId), 0);
    // Android may let Conest leave the foreground again.
    for (var i = 0; i < 250 && recorder.actionsDone == doneBefore; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(recorder.actionsDone, greaterThan(doneBefore));
    final aliceId = alice.identity!.deviceId;
    for (var i = 0; i < 5; i++) {
      await bob.pollNow();
    }
    expect(
      bob.messagesFor(aliceId).where((m) => !m.outbound).map((m) => m.body),
      contains('yes'),
    );
    // An empty reply sends nothing.
    recorder.actions.add((
      conversationId: shown.conversationId,
      action: PlatformBridge.notificationReply,
      text: '   ',
      throughMessageId: shown.throughMessageId,
    ));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(alice.messagesFor(bobId).where((m) => m.outbound), hasLength(2));
    // A reply that cannot be sent comes back, with its text.
    recorder.actions.add((
      conversationId: 'a-chat-since-removed',
      action: PlatformBridge.notificationReply,
      text: 'lost words',
      throughMessageId: null,
    ));
    for (var i = 0; i < 50; i++) {
      if (recorder.shown.any((c) => c.body.contains('lost words'))) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final notSent = recorder.shown.singleWhere(
      (c) => c.body.contains('lost words'),
    );
    expect(notSent.body, 'Not sent: lost words');
    expect(notSent.conversationId, 'a-chat-since-removed');
  });

  test('an old notification action preserves a newer notice and private text',
      () async {
    final relay = _FakeRelayClient();
    final recorder = _RecordingPlatformBridge();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: recorder,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    alice.setAppForegroundState(false);
    final peer = bob.identity!.deviceId;
    for (final body in ['first', 'second']) {
      await bob.sendMessage(contact: bob.contacts.single, body: body);
      for (var i = 0; i < 8 && !recorder.shown.any((n) => n.body == body); i++) {
        await alice.pollNow();
      }
    }
    final first = recorder.shown.firstWhere((n) => n.body == 'first');
    final last = recorder.shown.firstWhere((n) => n.body == 'second');
    expect(first.throughMessageId, isNot(last.throughMessageId));
    recorder.dismissed.clear();
    var done = recorder.actionsDone;
    recorder.actions.add((
      conversationId: first.conversationId,
      action: PlatformBridge.notificationMarkRead,
      text: null,
      throughMessageId: first.throughMessageId,
    ));
    await _waitForIroh(() => recorder.actionsDone > done);
    expect(alice.unreadCountFor(peer), 1);
    expect(recorder.dismissed, isNot(contains(first.conversationId)));
    await alice.updateNotificationPreview(NotificationPreview.senderOnly);
    done = recorder.actionsDone;
    recorder.actions.add((
      conversationId: first.conversationId,
      action: PlatformBridge.notificationReply,
      text: 'private words',
      throughMessageId: 'stale',
    ));
    await _waitForIroh(() => recorder.actionsDone > done);
    expect(recorder.shown.last.title, 'Bob');
    expect(recorder.shown.last.body, 'A reply was not sent');
    expect(alice.messagesFor(peer).where((m) => m.outbound), isEmpty);
    expect(alice.unreadCountFor(peer), 1);
  });

  test('a message kept only as a deletion marker is not "new"', () async {
    final relay = _FakeRelayClient();
    final aliceVault = _MemoryVaultStore();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: aliceVault,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    final bobId = bob.identity!.deviceId;
    await bob.sendMessage(contact: bob.contacts.single, body: 'oops');
    await alice.pollNow();
    expect(alice.unreadCountFor(bobId), 1);
    await alice.flushPendingChanges();
    alice.dispose();
    // The sender deleted it: what is kept is a marker, which the chat does
    // not show (group history keeps deletions this way).
    aliceVault._snapshot = aliceVault._snapshot.copyWith(
      conversations: [
        for (final conversation in aliceVault._snapshot.conversations)
          conversation.copyWith(
            messages: [
              for (final message in conversation.messages)
                message.copyWith(deleted: true, body: ''),
            ],
          ),
      ],
    );
    final restarted = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: aliceVault,
      createIdentity: false,
    );
    addTearDown(restarted.dispose);
    // The chat shows nothing, so nothing in it is new.
    expect(restarted.messagesFor(bobId), isEmpty);
    expect(restarted.unreadCountFor(bobId), 0);
  });

  test(
    'a file still arriving is a bubble in the chat, and is new there',
    () async {
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      // Offered, not taken yet: it waits for the user.
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(
          autoDownloadPreset: AutoDownloadPreset.custom,
        ),
      );
      bob.setAppForegroundState(false);
      final aliceId = alice.identity!.deviceId;
      await alice.sendAttachment(
        contact: alice.contacts.single,
        bytes: Uint8List.fromList(List<int>.filled(64 * 1024, 7)),
        fileName: 'arriving.bin',
      );
      await bob.pollNow();
      final shown = bob.messagesFor(aliceId).where((m) => m.attachment != null);
      expect(shown, hasLength(1));
      expect(bob.unreadCountFor(aliceId), 1);
      expect(bob.isUnreadMessage(aliceId, shown.single), isTrue);
      // Every unread message is one the chat shows.
      expect(
        bob.messagesFor(aliceId).where((m) => bob.isUnreadMessage(aliceId, m)),
        hasLength(bob.unreadCountFor(aliceId)),
      );
    },
  );

  test('a file is not asked for while no allowed route carries it, and resumes '
      'when one appears', () async {
    // Nostr only in the lab: every file block request failed at once, was
    // tried again every 5 s, and a bubble showed nothing (500 asks a run).
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      keepErrorHistory: true,
    );
    final bob = await _createController(
      relayClient: relay,
      displayName: 'Bob',
      keepErrorHistory: true,
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    final aliceId = alice.identity!.deviceId;
    // Bob's settings leave no route for files (as with Nostr alone).
    const noFiles = ContentRefusals({
      TransportKind.lan: {ContentClass.fileSmall},
      TransportKind.iroh: {ContentClass.fileSmall},
      TransportKind.conestRelay: {ContentClass.fileSmall},
    });
    await bob.updateGlobalConnectivity(
      bob.identity!.connectivity.copyWith(contentRefusals: noFiles),
    );
    await alice.sendAttachment(
      contact: alice.contacts.single,
      bytes: Uint8List.fromList(List<int>.filled(64 * 1024, 7)),
      fileName: 'waiting.bin',
    );
    await bob.pollNow();
    final attachmentId = bob
        .messagesFor(aliceId)
        .firstWhere((m) => m.attachment != null)
        .attachment!
        .id;
    String history() => bob.exportErrorHistory();
    int asks() => 'chunk_req tx'.allMatches(history()).length;
    final firstAsks = asks();
    expect(firstAsks, lessThanOrEqualTo(8));
    final snapshot = bob.transferSnapshotFor(attachmentId)!;
    expect(snapshot.phase, TransferPhase.waitingForPeer);
    expect(snapshot.error, contains('cannot arrive over the routes'));
    // Waiting out the old 5 s retry asks nothing more.
    await Future<void>.delayed(const Duration(seconds: 6));
    expect(asks(), firstAsks);
    // A route appears: the file continues and arrives.
    await bob.updateGlobalConnectivity(
      bob.identity!.connectivity.copyWith(
        contentRefusals: ContentRefusals.none,
      ),
    );
    // Alice learns what Bob takes again, then the next ask goes through.
    for (var i = 0; i < 6; i++) {
      await alice.pollNow();
      await bob.pollNow();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    bob.onConnectivityChanged(interfaceLabel: 'wifi');
    for (var i = 0; i < 100; i++) {
      await alice.pollNow();
      await bob.pollNow();
      if (bob.attachmentAvailableLocally(attachmentId)) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(bob.attachmentAvailableLocally(attachmentId), isTrue);
  });

  test('on a group notification, "Mark as read" reads it and a reply posts '
      'in it', () async {
    final relay = _FakeRelayClient();
    final recorder = _RecordingPlatformBridge();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      platformBridge: recorder,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    alice.setAppForegroundState(false);
    final group = await bob.createGroup(title: 'Night', members: bob.contacts);
    await bob.sendGroupMessage(groupId: group.groupId, body: 'one');
    await bob.sendGroupMessage(groupId: group.groupId, body: 'two');
    for (
      var i = 0;
      i < 8 && alice.unreadGroupCountFor(group.groupId) < 2;
      i++
    ) {
      await alice.pollNow();
    }
    expect(alice.unreadGroupCountFor(group.groupId), 2);
    final shown = recorder.shown.lastWhere((c) => c.body.endsWith('two'));
    // One more comes in, seen nowhere yet (Conest in front: no notice).
    alice.setAppForegroundState(true);
    await bob.sendGroupMessage(groupId: group.groupId, body: 'three');
    for (
      var i = 0;
      i < 8 && alice.unreadGroupCountFor(group.groupId) < 3;
      i++
    ) {
      await alice.pollNow();
    }
    expect(alice.unreadGroupCountFor(group.groupId), 3);
    recorder.dismissed.clear();
    final missingDone = recorder.actionsDone;
    recorder.actions.add((
      conversationId: shown.conversationId,
      action: PlatformBridge.notificationMarkRead,
      text: null,
      throughMessageId: null,
    ));
    await _waitForIroh(() => recorder.actionsDone > missingDone);
    expect(alice.unreadGroupCountFor(group.groupId), 3);
    recorder.actions.add((
      conversationId: shown.conversationId,
      action: PlatformBridge.notificationMarkRead,
      text: null,
      throughMessageId: shown.throughMessageId,
    ));
    // Reading waits for its save (a couple of seconds) before it goes on.
    for (var i = 0; i < 250; i++) {
      if (recorder.dismissed.contains(group.groupId)) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // What the notification showed is read; the newer one is not.
    expect(alice.unreadGroupCountFor(group.groupId), 1);
    expect(recorder.dismissed, contains(group.groupId));
    // Reading sends nothing into the group.
    expect(
      alice.messagesForGroup(group.groupId).where((m) => m.outbound),
      isEmpty,
    );
    // A reply goes into the group.
    recorder.actions.add((
      conversationId: shown.conversationId,
      action: PlatformBridge.notificationReply,
      text: 'night',
      throughMessageId: shown.throughMessageId,
    ));
    for (var i = 0; i < 50; i++) {
      if (alice.messagesForGroup(group.groupId).any((m) => m.outbound)) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    for (var i = 0; i < 5; i++) {
      await bob.pollNow();
    }
    expect(
      bob
          .messagesForGroup(group.groupId)
          .where((m) => !m.outbound)
          .map((m) => m.body),
      ['night'],
    );
  });

  test('a reply chosen before Conest ran is sent once it starts', () async {
    final relay = _FakeRelayClient();
    final vault = _MemoryVaultStore();
    final firstRun = _RecordingPlatformBridge();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: vault,
      platformBridge: firstRun,
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(bob.dispose);
    await _pairControllers(alice, bob);
    final bobId = bob.identity!.deviceId;
    alice.setAppForegroundState(false);
    await bob.sendMessage(contact: bob.contacts.single, body: 'call me');
    for (var i = 0; i < 5 && alice.unreadCountFor(bobId) == 0; i++) {
      await alice.pollNow();
    }
    final shown = firstRun.shown.firstWhere((c) => c.body == 'call me');
    alice.dispose();

    // Android kept the reply while it started Conest without a screen.
    final recorder = _RecordingPlatformBridge()
      ..pendingActions = [
        (
          conversationId: shown.conversationId,
          action: PlatformBridge.notificationReply,
          text: 'on my way',
          throughMessageId: shown.throughMessageId,
        ),
      ];
    final again = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: vault,
      createIdentity: false,
      platformBridge: recorder,
    );
    addTearDown(again.dispose);
    // Done after the reply and the read (which waits for its save).
    for (var i = 0; i < 250; i++) {
      if (recorder.actionsDone > 0) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(
      again.messagesFor(bobId).where((m) => m.outbound).map((m) => m.body),
      ['on my way'],
    );
    expect(again.unreadCountFor(bobId), 0);
    expect(recorder.pendingActions, isEmpty);
    expect(recorder.actionsDone, greaterThanOrEqualTo(1));
  });

  test('starting at login is off by default, and on stays on', () async {
    final vault = _MemoryVaultStore();
    final first = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Laptop',
      vaultStore: vault,
    );
    expect(first.identity!.desktopStartAtLogin, isFalse);
    await first.updateDesktopStartAtLogin(true);
    first.dispose();
    final again = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Laptop',
      vaultStore: vault,
      createIdentity: false,
    );
    addTearDown(again.dispose);
    expect(again.identity!.desktopStartAtLogin, isTrue);
    final stored = again.identity!.toJson();
    expect(IdentityRecord.fromJson(stored).desktopStartAtLogin, isTrue);
    expect(
      IdentityRecord.fromJson(
        stored..remove('desktopStartAtLogin'),
      ).desktopStartAtLogin,
      isFalse,
    );
  });

  test('closing to the tray is on by default, and off stays off', () async {
    final vault = _MemoryVaultStore();
    final first = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Laptop',
      vaultStore: vault,
    );
    expect(first.identity!.desktopCloseToTray, isTrue);
    await first.updateDesktopCloseToTray(false);
    first.dispose();
    final again = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Laptop',
      vaultStore: vault,
      createIdentity: false,
    );
    addTearDown(again.dispose);
    expect(again.identity!.desktopCloseToTray, isFalse);
    // As stored: kept off, and on for a record from before the setting.
    final stored = again.identity!.toJson();
    expect(IdentityRecord.fromJson(stored).desktopCloseToTray, isFalse);
    expect(
      IdentityRecord.fromJson(
        stored..remove('desktopCloseToTray'),
      ).desktopCloseToTray,
      isTrue,
    );
  });

  group('receiving in the background on Android', () {
    test('is on for a new identity on Android, and only there', () async {
      final android = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        platformBridge: _AndroidBridge(),
      );
      addTearDown(android.dispose);
      expect(android.identity!.androidBackgroundRuntimeEnabled, isTrue);
      final desktop = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Laptop',
      );
      addTearDown(desktop.dispose);
      expect(desktop.identity!.androidBackgroundRuntimeEnabled, isFalse);
    });

    test('is turned on once for an older install, and off stays off', () async {
      final vault = _MemoryVaultStore();
      final first = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        vaultStore: vault,
      );
      first.dispose();
      // As saved by a version without the default (and off: it had none).
      final saved = await vault.load();
      final older = saved.identity!.toJson()
        ..remove('androidBackgroundDefaultApplied')
        ..['androidBackgroundRuntimeEnabled'] = false;
      await vault.save(
        saved.copyWith(identity: IdentityRecord.fromJson(older)),
      );
      final bridge = _AndroidBridge();
      final upgraded = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        vaultStore: vault,
        createIdentity: false,
        platformBridge: bridge,
      );
      expect(upgraded.identity!.androidBackgroundRuntimeEnabled, isTrue);
      await upgraded.updateAndroidBackgroundRuntimeEnabled(false);
      upgraded.dispose();
      final again = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        vaultStore: vault,
        createIdentity: false,
        platformBridge: _AndroidBridge(),
      );
      addTearDown(again.dispose);
      expect(again.identity!.androidBackgroundRuntimeEnabled, isFalse);
      // Stored as applied, so it is not turned on again.
      expect(
        IdentityRecord.fromJson(
          again.identity!.toJson(),
        ).androidBackgroundDefaultApplied,
        isTrue,
      );
    });

    test('asks once to leave battery optimisation, then not again', () async {
      final bridge = _AndroidBridge();
      final phone = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Phone',
        platformBridge: bridge,
      );
      addTearDown(phone.dispose);
      expect(await phone.shouldAskBatteryExemption(), isTrue);
      // Left out already: nothing to ask.
      bridge.exempt = true;
      expect(await phone.shouldAskBatteryExemption(), isFalse);
      bridge.exempt = false;
      await phone.declineBatteryExemption();
      expect(await phone.shouldAskBatteryExemption(), isFalse);
      expect(bridge.exemptionRequests, 0);
      // Settings can still ask.
      expect(await phone.requestBatteryExemption(), isTrue);
      expect(bridge.exemptionRequests, 1);
    });
  });

  test('chat folders move later and persist their final order', () async {
    final vault = _MemoryVaultStore();
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Folders',
      vaultStore: vault,
      createIdentity: false,
    );
    addTearDown(controller.dispose);

    await controller.createChatFolder('First');
    await controller.createChatFolder('Second');
    await controller.createChatFolder('Third');
    await controller.reorderChatFolders(0, 1);

    final expected = <String>['Second', 'First', 'Third'];
    expect(controller.chatFolders.map((folder) => folder.name), expected);
    expect(
      (await vault.load()).chatFolders.map((folder) => folder.name),
      expected,
    );
  });

  test(
    'chat folders create rename membership delete persist across vault reload',
    () async {
      final vault = _MemoryVaultStore();
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Folders',
        vaultStore: vault,
      );
      var controllerDisposed = false;
      addTearDown(() {
        if (!controllerDisposed) controller.dispose();
      });
      await controller.updateConversationPreferences(
        ConversationKind.direct,
        'peer',
        pinned: true,
      );

      final folder = await controller.createChatFolder(
        '  Research  ',
        conversationIds: const ['peer'],
      );
      await controller.updateChatFolder(
        folder.id,
        name: '  Work  ',
        conversationIds: const ['peer', 'group'],
      );
      await controller.flushPendingChanges();
      controller.dispose();
      controllerDisposed = true;

      final restored = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Folders',
        vaultStore: vault,
        createIdentity: false,
      );
      addTearDown(restored.dispose);
      expect(restored.chatFolders.single.name, 'Work');
      expect(restored.conversationIdsForFolder(folder.id), ['peer', 'group']);

      await restored.deleteChatFolder(folder.id);
      expect(restored.chatFolders, isEmpty);
      expect(
        restored
            .conversationPreferences(ConversationKind.direct, 'peer')
            .pinned,
        isTrue,
        reason:
            'deleting a folder must preserve the conversation and its local settings',
      );
    },
  );

  test(
    'scheduled messages recover across handoff and recheck send authorization',
    () async {
      final vault = _MemoryVaultStore();
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Scheduler',
        vaultStore: vault,
        createIdentity: false,
      );
      var controllerDisposed = false;
      addTearDown(() {
        if (!controllerDisposed) controller.dispose();
      });
      final due = DateTime.now().toUtc().add(const Duration(hours: 1));
      final beforeHandoff = await controller.scheduleTextMessage(
        kind: ConversationKind.direct,
        conversationId: 'peer',
        body: 'retry after restart',
        scheduledAt: due,
      );
      final afterHandoff = await controller.scheduleTextMessage(
        kind: ConversationKind.direct,
        conversationId: 'peer',
        body: 'already in the outbox',
        scheduledAt: due,
      );
      await controller.flushPendingChanges();
      controller.dispose();
      controllerDisposed = true;

      final interrupted = await vault.load();
      final handoffTime = DateTime.now().toUtc();
      final queuedMessage = ChatMessage(
        id: afterHandoff.id,
        conversationId: 'peer',
        senderDeviceId: 'local-device',
        recipientDeviceId: 'peer',
        body: afterHandoff.body,
        outbound: true,
        state: DeliveryState.pending,
        createdAt: handoffTime,
      );
      await vault.save(
        interrupted.copyWith(
          scheduledMessages: [
            beforeHandoff.copyWith(state: ScheduledMessageState.sending),
            afterHandoff.copyWith(state: ScheduledMessageState.sending),
          ],
          conversations: [
            ConversationRecord(
              id: 'peer',
              kind: ConversationKind.direct,
              peerDeviceId: 'peer',
              messages: [queuedMessage],
            ),
          ],
        ),
      );

      final restored = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Scheduler',
        vaultStore: vault,
        createIdentity: false,
      );
      addTearDown(restored.dispose);
      expect(
        restored.scheduledMessages
            .singleWhere((entry) => entry.id == beforeHandoff.id)
            .state,
        ScheduledMessageState.waiting,
      );
      expect(
        restored.scheduledMessages
            .singleWhere((entry) => entry.id == afterHandoff.id)
            .state,
        ScheduledMessageState.sent,
      );
      await restored.sendScheduledMessageNow(beforeHandoff.id);
      final unauthorized = restored.scheduledMessages.singleWhere(
        (entry) => entry.id == beforeHandoff.id,
      );
      expect(unauthorized.state, ScheduledMessageState.blocked);
      expect(
        unauthorized.failureReason,
        contains('Contact is no longer available.'),
      );
      expect(
        restored
            .messagesFor('peer')
            .where((message) => message.id == afterHandoff.id),
        hasLength(1),
      );
    },
  );

  test('scheduled messages recheck rescheduling during a due batch', () async {
    final vault = _DelayedVaultStore();
    var now = DateTime.now().toUtc();
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Scheduler',
      vaultStore: vault,
      nowProvider: () => now,
    );
    addTearDown(controller.dispose);
    final due = now.add(const Duration(hours: 1));
    final first = await controller.scheduleTextMessage(
      kind: ConversationKind.direct,
      conversationId: 'removed-peer',
      body: 'first due message',
      scheduledAt: due,
    );
    final second = await controller.scheduleTextMessage(
      kind: ConversationKind.direct,
      conversationId: 'removed-peer',
      body: 'reschedule while first dispatch waits',
      scheduledAt: due,
    );
    controller.setAppForegroundState(false);
    await controller.flushPendingChanges();
    now = due.add(const Duration(minutes: 1));
    final release = Completer<void>();
    vault.releaseWrite = release;
    vault.writeStarted = Completer<void>();
    controller.setAppForegroundState(true);
    await vault.writeStarted!.future.timeout(const Duration(seconds: 5));
    final rescheduling = controller.rescheduleMessage(
      second.id,
      now.add(const Duration(hours: 1)),
    );
    release.complete();
    await rescheduling;
    await _waitForIroh(
      () =>
          controller.scheduledMessages
              .singleWhere((entry) => entry.id == first.id)
              .state ==
          ScheduledMessageState.blocked,
    );
    await controller.flushPendingChanges();
    expect(
      controller.scheduledMessages
          .singleWhere((entry) => entry.id == second.id)
          .state,
      ScheduledMessageState.waiting,
    );
  });

  test(
    'scheduled sends stay blocked after revocation and cancel removes staged copies',
    () async {
      final relay = _FakeRelayClient();
      final bobRoot = Directory.systemTemp.createTempSync(
        'conest_scheduled_revocation_',
      );
      addTearDown(() => bobRoot.deleteSync(recursive: true));
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        attachmentRootProvider: () async => bobRoot,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final group = await alice.createGroup(
        title: 'Revocation',
        members: alice.contacts,
      );
      await bob.pollNow();
      expect(
        bob.visibleGroups.single.hasActiveMember(bob.identity!.deviceId),
        isTrue,
      );

      final aliceId = alice.identity!.deviceId;
      final bobId = bob.identity!.deviceId;
      final source = File(p.join(bobRoot.path, 'source.txt'))
        ..writeAsBytesSync(<int>[1, 2, 3]);
      StagedAttachment sourceAttachment(String id) => StagedAttachment(
        id: id,
        fileName: 'source.txt',
        mimeType: 'text/plain',
        sizeBytes: 3,
        filePath: source.path,
      );
      final due = DateTime.now().toUtc().add(const Duration(hours: 1));
      final scheduled = [
        await bob.scheduleTextMessage(
          kind: ConversationKind.direct,
          conversationId: aliceId,
          body: 'direct text after revocation',
          scheduledAt: due,
        ),
        await bob.scheduleAttachment(
          contact: bob.contacts.single,
          source: sourceAttachment('direct-source'),
          scheduledAt: due,
          caption: 'direct file after revocation',
        ),
        await bob.scheduleTextMessage(
          kind: ConversationKind.group,
          conversationId: group.groupId,
          body: 'group text after removal',
          scheduledAt: due,
        ),
        await bob.scheduleGroupAttachment(
          groupId: group.groupId,
          source: sourceAttachment('group-source'),
          scheduledAt: due,
        ),
      ];
      final stagedCopies = [
        for (final entry in scheduled)
          if (entry.attachmentPath != null)
            File(p.join(bobRoot.path, entry.attachmentPath!)),
      ];
      expect(stagedCopies, hasLength(2));
      for (final copy in stagedCopies) {
        expect(copy.existsSync(), isTrue);
        expect(copy.path, isNot(source.path));
      }

      // Alice revokes both authorizations after Bob approved the schedule.
      await alice.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: bobId,
      );
      await alice.removeContact(bobId);
      for (var attempt = 0; attempt < 50; attempt++) {
        await bob.pollNow();
        if (bob.contacts.single.isArchived &&
            !bob.visibleGroups.single.hasActiveMember(bobId)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(bob.contacts.single.isArchived, isTrue);
      expect(bob.visibleGroups.single.hasActiveMember(bobId), isFalse);

      relay.storedEnvelopes.clear();
      for (final entry in scheduled) {
        await bob.sendScheduledMessageNow(entry.id);
        final result = bob.scheduledMessages.singleWhere(
          (value) => value.id == entry.id,
        );
        expect(
          result.state,
          ScheduledMessageState.blocked,
          reason: '${entry.body} must not be delivered after revocation',
        );
        expect(result.failureReason, isNotEmpty);
      }
      const deliveryKinds = <String>{
        'direct_message',
        'group_message',
        'group_history',
        'attachment_offer',
        'attachment_chunk',
      };
      expect(
        relay.storedEnvelopes.where(
          (envelope) =>
              envelope.senderDeviceId == bobId &&
              deliveryKinds.contains(envelope.kind),
        ),
        isEmpty,
      );
      // Blocked items keep their staged copy so the user can still retry.
      for (final copy in stagedCopies) {
        expect(copy.existsSync(), isTrue);
      }

      for (final entry in scheduled) {
        await bob.cancelScheduledMessage(entry.id);
      }
      expect(
        bob.scheduledMessages
            .where((value) => scheduled.any((entry) => entry.id == value.id))
            .map((value) => value.state),
        everyElement(ScheduledMessageState.canceled),
      );
      for (final copy in stagedCopies) {
        expect(copy.existsSync(), isFalse);
        expect(File('${copy.path}.tmp').existsSync(), isFalse);
      }
      expect(
        source.readAsBytesSync(),
        <int>[1, 2, 3],
        reason: 'cancelling must never touch the original picked file',
      );
    },
  );

  test(
    'group poll converges after reordered duplicate delivery and restart',
    () async {
      final relay = _FakeRelayClient();
      final carolVault = _MemoryVaultStore();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      var carol = await _createController(
        relayClient: relay,
        displayName: 'Carol',
        vaultStore: carolVault,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      addTearDown(() => carol.dispose());
      await _pairControllers(alice, bob);
      await _pairControllers(alice, carol);
      await _pairControllers(bob, carol);
      final group = await alice.createGroup(
        title: 'Reordered poll',
        members: alice.contacts,
      );
      final carolId = carol.identity!.deviceId;

      Future<void> pump(
        bool Function() ready,
        String reason, {
        bool includeCarol = true,
      }) async {
        for (var attempt = 0; attempt < 100 && !ready(); attempt++) {
          await alice.pollNow();
          await bob.pollNow();
          if (includeCarol) await carol.pollNow();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(ready(), isTrue, reason: reason);
      }

      await pump(
        () => carol.visibleGroups.any(
          (candidate) => candidate.groupId == group.groupId,
        ),
        'Carol joins before the poll',
      );

      // Carol stops polling while the poll is created, voted on, revoted and
      // closed, so its whole history reaches her later out of order.
      final carolInboxStart = relay.storedEnvelopes.length;
      await alice.createGroupPoll(
        groupId: group.groupId,
        question: 'Lunch?',
        options: const ['Soup', 'Salad', 'Pasta'],
      );
      String? pollId;
      await pump(
        () {
          pollId = bob
              .messagesForGroup(group.groupId)
              .map((message) => message.poll?.id)
              .whereType<String>()
              .firstOrNull;
          return pollId != null;
        },
        'Bob sees the poll',
        includeCarol: false,
      );
      await bob.voteInGroupPoll(
        groupId: group.groupId,
        pollId: pollId!,
        optionIndexes: const [0],
      );
      await bob.voteInGroupPoll(
        groupId: group.groupId,
        pollId: pollId!,
        optionIndexes: const [1],
      );
      await alice.voteInGroupPoll(
        groupId: group.groupId,
        pollId: pollId!,
        optionIndexes: const [2],
      );
      await pump(
        () =>
            alice
                .groupPollProjection(group.groupId, pollId!)
                ?.votes[bob.identity!.deviceId]
                ?.optionIndexes
                .join(',') ==
            '1',
        'Alice sees Bob change his vote',
        includeCarol: false,
      );
      await alice.closeGroupPoll(groupId: group.groupId, pollId: pollId!);
      final expected = alice.groupPollProjection(group.groupId, pollId!)!;
      expect(expected.definition.isClosed, isTrue);
      expect(expected.counts(), <int>[0, 1, 1]);

      final forCarol = relay.storedEnvelopes
          .skip(carolInboxStart)
          .where((envelope) => envelope.recipientDeviceId == carolId)
          .toList();
      expect(forCarol, isNotEmpty);
      await carol.processEnvelopesForTesting(forCarol.reversed.toList());
      await carol.processEnvelopesForTesting(forCarol);
      await carol.processEnvelopesForTesting(forCarol.reversed.toList());

      bool matchesExpected(MessengerController peer) {
        final projection = peer.groupPollProjection(group.groupId, pollId!);
        return projection != null &&
            projection.definition.isClosed &&
            projection.closedCheckpointEventId ==
                expected.closedCheckpointEventId &&
            projection.counts().join(',') == expected.counts().join(',') &&
            projection.unconfirmedVotes.isEmpty;
      }

      await pump(
        () => matchesExpected(carol),
        'Carol converges after reordered and duplicated delivery',
      );
      final pollMessages = carol
          .messagesForGroup(group.groupId)
          .where((message) => message.poll?.id == pollId)
          .toList();
      expect(pollMessages, hasLength(1), reason: 'duplicates must collapse');

      await carol.flushPendingChanges();
      carol.dispose();
      carol = await _createController(
        relayClient: relay,
        displayName: 'Carol',
        vaultStore: carolVault,
        createIdentity: false,
      );
      // The projection is rebuilt from the local history journal after
      // startup; wait for it without any network traffic.
      await _waitForIroh(
        () => matchesExpected(carol),
        reason: 'the closed projection must survive a restart',
      );
      // Redelivering the full history after restart changes nothing.
      await carol.processEnvelopesForTesting(forCarol);
      await carol.pollNow();
      expect(matchesExpected(carol), isTrue);
      expect(
        carol
            .messagesForGroup(group.groupId)
            .where((message) => message.poll?.id == pollId),
        hasLength(1),
      );
    },
  );

  test(
    'draft updates during a delayed vault write schedule a new snapshot',
    () async {
      final vault = _DelayedVaultStore();
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vault,
      );
      addTearDown(controller.dispose);
      final release = Completer<void>();
      vault.releaseWrite = release;
      vault.writeStarted = Completer<void>();
      final first = controller.setConversationDraft(
        ConversationKind.direct,
        'peer',
        'first',
      );
      await vault.writeStarted!.future.timeout(const Duration(seconds: 5));
      final second = controller.setConversationDraft(
        ConversationKind.direct,
        'peer',
        'later keystrokes',
      );
      release.complete();
      await first;
      await controller.flushPendingChanges();
      await second;
      expect(
        (await vault.load()).conversations.single.draft,
        'later keystrokes',
      );
    },
  );

  test('lifecycle flush retries a failed debounced draft', () async {
    final vault = _MemoryVaultStore();
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      vaultStore: vault,
    );
    addTearDown(controller.dispose);
    await controller.flushPendingChanges();
    vault.failSaves = true;
    final draft = controller.setConversationDraft(
      ConversationKind.direct, 'peer', 'retry at suspension',
    );
    await expectLater(
      draft.timeout(const Duration(seconds: 5)),
      throwsA(isA<FileSystemException>()),
    );
    expect((await vault.load()).conversations.map((c) => c.draft),
        isNot(contains('retry at suspension')));
    vault.failSaves = false;
    await controller.flushPendingChanges();
    expect((await vault.load()).conversations.map((c) => c.draft),
        contains('retry at suspension'));
  });

  test('a pending draft retires when another identity is restored', () async {
    final vault = _MemoryVaultStore();
    final replacement = _MemoryVaultStore();
    final controller = await _createController(
      relayClient: _FakeRelayClient(), displayName: 'Alice', vaultStore: vault,
    );
    final other = await _createController(
      relayClient: _FakeRelayClient(), displayName: 'Bob', vaultStore: replacement,
    );
    addTearDown(controller.dispose);
    addTearDown(other.dispose);
    await controller.flushPendingChanges();
    await other.flushPendingChanges();
    final settled = expectLater(
      controller.setConversationDraft(
        ConversationKind.direct, 'old-peer', 'old profile draft',
      ).timeout(const Duration(seconds: 3)),
      throwsStateError,
    );
    await vault.save(await replacement.load());
    await controller.initialize(requireUnlock: true);
    await settled;
    expect(controller.identity!.deviceId, other.identity!.deviceId);
    await controller.flushPendingChanges();
    final stored = await vault.load();
    expect(stored.identity!.deviceId, other.identity!.deviceId);
    expect(stored.conversations.map((c) => c.draft),
        isNot(contains('old profile draft')));
  });

  test('reset settles every caller awaiting a discarded draft', () async {
    final vault = _MemoryVaultStore();
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      vaultStore: vault,
    );
    addTearDown(controller.dispose);
    await controller.flushPendingChanges();
    final draft = controller.setConversationDraft(
      ConversationKind.direct, 'peer', 'discard with the old identity',
    );
    final settled = expectLater(
      draft.timeout(const Duration(seconds: 3)),
      throwsStateError,
    );
    await controller.resetIdentity();
    await settled;
    expect((await vault.load()).identity, isNull);
    expect((await vault.load()).conversations, isEmpty);
  });

  test('an update retries a failed draft write even after its timer is gone', () async {
    final vault = _MemoryVaultStore();
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      vaultStore: vault,
    );
    addTearDown(controller.dispose);
    await controller.flushPendingChanges();
    vault.failSaves = true;
    final draft = controller.setConversationDraft(
      ConversationKind.direct,
      'peer',
      'save on retry',
    );
    final failed = expectLater(draft, throwsA(isA<FileSystemException>()));
    await expectLater(controller.saveForUpdate(), throwsA(isA<FileSystemException>()));
    await failed;
    vault.failSaves = false;
    await controller.saveForUpdate();
    expect((await vault.load()).conversations.single.draft, 'save on retry');
  });

  test('an update drains a draft entered while the first write is stalled', () async {
    final vault = _DelayedVaultStore();
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Alice',
      vaultStore: vault,
    );
    addTearDown(controller.dispose);
    await controller.flushPendingChanges();
    final release = Completer<void>();
    vault.releaseWrite = release;
    vault.writeStarted = Completer<void>();
    final update = controller.saveForUpdate();
    await vault.writeStarted!.future.timeout(const Duration(seconds: 5));
    final draft = controller.setConversationDraft(
      ConversationKind.direct,
      'peer',
      'during upgrade',
    );
    release.complete();
    await update;
    expect((await vault.load()).conversations.single.draft, 'during upgrade');
    await draft;
  });

  test(
    'background and disposal flush drafts before the debounce expires',
    () async {
      final vault = _MemoryVaultStore();
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vault,
      );
      final background = controller.setConversationDraft(
        ConversationKind.direct,
        'peer',
        'background draft',
      );
      controller.setAppForegroundState(false);
      await background.timeout(const Duration(seconds: 1));
      expect(
        (await vault.load()).conversations.single.draft,
        'background draft',
      );
      final closing = controller.setConversationDraft(
        ConversationKind.direct,
        'peer',
        'closing draft',
      );
      controller.dispose();
      await closing.timeout(const Duration(seconds: 1));
      expect((await vault.load()).conversations.single.draft, 'closing draft');
    },
  );

  test(
    'profile lock drains the closing draft before a fresh store can load',
    () async {
      final root = _tempDirRemovedAfterTest('conest_draft_lock_');
      final writing = Completer<void>();
      final resume = Completer<void>();
      var hold = false;
      VaultStore open() => VaultStore(
        vaultFileProvider: () async {
          if (hold) {
            hold = false;
            writing.complete();
            await resume.future;
          }
          return File(p.join(root.path, 'vault'));
        },
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File(p.join(root.path, 'key')),
        ),
      );
      final vault = open();
      final lock = AppInstanceLock(directory: root, vaultStore: vault);
      expect(await lock.acquire(), isTrue);
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vault,
      );
      await controller.flushPendingChanges();
      hold = true;
      final closing = controller.setConversationDraft(
        ConversationKind.direct,
        'peer',
        'final edit',
      );
      controller.dispose();
      final releasing = lock.release();
      try {
        await writing.future.timeout(const Duration(seconds: 5));
        expect(lock.release(), same(releasing));
        await expectLater(vault.save(VaultSnapshot.empty()), throwsStateError);
        await expectLater(vault.load(), throwsStateError);
        await expectLater(vault.clear(), throwsStateError);
        expect(await File(p.join(root.path, 'conest.lock')).exists(), isTrue);
      } finally {
        resume.complete();
        await releasing;
        await closing;
      }
      // A new instance and the updater must contend on the same inode.
      expect(await File(p.join(root.path, 'conest.lock')).exists(), isTrue);
      final fresh = open();
      final next = AppInstanceLock(directory: root, vaultStore: fresh);
      expect(await next.acquire(), isTrue);
      try {
        await expectLater(vault.save(VaultSnapshot.empty()), throwsStateError);
        expect((await fresh.load()).conversations.single.draft, 'final edit');
      } finally {
        await next.release();
      }
    },
  );

  test(
    'conversation drafts isolate destinations and survive controller restart',
    () async {
      final vault = _MemoryVaultStore();
      final relay = _FakeRelayClient();
      final first = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
      );
      final writes = <Future<void>>[];
      writes.add(
        first.setConversationDraft(
          ConversationKind.direct,
          'same-id',
          'unfinished private',
        ),
      );
      writes.add(
        first.setConversationDraft(
          ConversationKind.group,
          'same-id',
          'unfinished group',
        ),
      );
      writes.add(
        first.setConversationDraft(
          ConversationKind.lanLobby,
          'lobby',
          'unfinished lobby',
        ),
      );
      writes.add(
        first.setConversationDraft(
          ConversationKind.direct,
          'same-id',
          'latest private',
        ),
      );
      await Future.wait(writes);
      first.dispose();
      final restored = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        createIdentity: false,
      );
      addTearDown(restored.dispose);
      expect(
        restored.conversationDraft(ConversationKind.direct, 'same-id'),
        'latest private',
      );
      expect(
        restored.conversationDraft(ConversationKind.group, 'same-id'),
        'unfinished group',
      );
      expect(
        restored.conversationDraft(ConversationKind.lanLobby, 'lobby'),
        'unfinished lobby',
      );
      await restored.setConversationDraft(
        ConversationKind.direct,
        'same-id',
        '',
      );
      expect(
        restored.conversationDraft(ConversationKind.direct, 'same-id'),
        isEmpty,
      );
      expect(
        restored.conversationDraft(ConversationKind.group, 'same-id'),
        'unfinished group',
      );
      expect(
        relay.storedEnvelopes.where(
          (e) => e.kind == 'direct_message' || e.kind == 'group_message',
        ),
        isEmpty,
      );
    },
  );

  test(
    'discarded message duplicates never manufacture delivery receipts',
    () async {
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      await bob.updateGlobalConnectivity(
        bob.identity!.connectivity.copyWith(onlineEnabled: false),
      );
      await alice.sendMessage(
        contact: alice.contacts.single,
        body: 'blocked ingress',
      );
      final envelope = relay.storedEnvelopes.lastWhere(
        (e) => e.kind == 'direct_message',
      );
      relay.storedEnvelopes.clear();
      await bob.processEnvelopesForTesting([envelope]);
      await bob.processEnvelopesForTesting([envelope]);
      expect(bob.messagesFor(alice.identity!.deviceId), isEmpty);
      expect(relay.storedEnvelopes.where((e) => e.kind == 'ack'), isEmpty);
    },
  );

  test(
    'Beam pairing receives Iroh heartbeat replies without legacy routes',
    () async {
      final network = _InProcessIrohNetwork();
      final relay = _FakeRelayClient();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        transportRegistryFactory: network.registry,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        transportRegistryFactory: network.registry,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      await bob.updateGlobalConnectivity(_irohOnlyConnectivity);
      final beam = await bob.prepareInviteBeam();
      final imported = await alice.inspectBeamPackage(beam.package);
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: imported.invite!.encodePayload(),
        codephrase: '',
      );
      await _waitForIroh(() => bob.pendingContactRequests.isNotEmpty);
      await bob.approvePendingContactRequest(
        bob.pendingContactRequests.single.id,
      );
      await _waitForIroh(
        () =>
            alice.contacts
                .where((contact) => contact.deviceId == bob.identity!.deviceId)
                .firstOrNull
                ?.canSendOutbound ==
            true,
        reason: 'Iroh approval response did not unlock the contact',
      );
      network.envelopes.clear();
      expect(await alice.runHeartbeatPassNow(), 1);
      await _waitForIroh(
        () =>
            network.envelopes.where((e) => e.kind == 'route_update').length >=
            2,
      );
      await _waitForIroh(
        () =>
            alice.reachabilityStateFor(bob.identity!.deviceId) ==
            ContactReachabilityState.online,
      );
    },
  );

  test('rejected contact messages remain unconfirmed after retries', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: (await bob.buildInvite()).encodePayload(),
      codephrase: '',
    );
    await bob.pollNow();
    await bob.rejectPendingContactRequest(bob.pendingContactRequests.single.id);
    await alice.sendMessage(contact: alice.contacts.single, body: 'unaccepted');
    expect(alice.statusMessage, isNot(contains('Delivered')));
    for (var i = 0; i < 2; i++) {
      await bob.pollNow();
      await alice.pollNow();
      await alice.retryUnacknowledgedMessagesNow();
    }
    expect(bob.messagesFor(alice.identity!.deviceId), isEmpty);
    expect(
      alice.messagesFor(bob.identity!.deviceId).single.state.awaitsRecipientAck,
      isTrue,
    );
  });

  test('Contact approval releases locally queued messages', () async {
    final relay = _FakeRelayClient();
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
    );
    final bob = await _createController(relayClient: relay, displayName: 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await alice.addContactFromInvite(
      alias: 'Bob',
      payload: (await bob.buildInvite()).encodePayload(),
      codephrase: '',
    );
    await alice.sendMessage(contact: alice.contacts.single, body: 'queued');
    expect(
      alice.messagesFor(bob.identity!.deviceId).single.state,
      DeliveryState.pending,
    );
    expect(alice.statusMessage, contains('accepts'));

    await bob.pollNow();
    await bob.approvePendingContactRequest(
      bob.pendingContactRequests.single.id,
    );
    for (var attempt = 0; attempt < 50; attempt++) {
      await alice.pollNow();
      if (alice.contacts
              .where((contact) => contact.deviceId == bob.identity!.deviceId)
              .firstOrNull
              ?.canSendOutbound ==
          true) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      alice.contacts
          .where((contact) => contact.deviceId == bob.identity!.deviceId)
          .firstOrNull
          ?.canSendOutbound,
      isTrue,
      reason: 'approval response did not arrive',
    );
    await bob.pollNow();
    await alice.pollNow();

    expect(bob.messagesFor(alice.identity!.deviceId).single.body, 'queued');
    expect(
      alice.messagesFor(bob.identity!.deviceId).single.state,
      DeliveryState.delivered,
    );
  });

  test('saved messages stay on this device and survive a restart', () async {
    final relay = _FakeRelayClient();
    final vault = _MemoryVaultStore();
    final root = Directory.systemTemp.createTempSync('conest_saved_');
    addTearDown(() => root.deleteSync(recursive: true));
    final alice = await _createController(
      relayClient: relay,
      displayName: 'Alice',
      vaultStore: vault,
      attachmentRootProvider: () async => root,
    );
    final saved = alice.savedMessagesContact!;
    final me = alice.identity!.deviceId;
    expect(alice.isSavedMessages(saved.deviceId), isTrue);
    expect(alice.contacts, isEmpty);

    await alice.sendMessage(contact: saved, body: 'note to self');
    await alice.sendAttachment(
      contact: saved,
      bytes: Uint8List.fromList(List<int>.generate(5000, (i) => i % 251)),
      fileName: 'ticket.pdf',
      mimeType: 'application/pdf',
      caption: 'boarding pass',
    );
    final file = alice
        .messagesFor(me)
        .singleWhere((m) => m.hasAttachment)
        .attachment!;
    expect(alice.messagesFor(me).map((m) => m.state).toSet(), {
      DeliveryState.delivered,
    });
    expect(alice.attachmentAvailableLocally(file.id), isTrue);
    final text = alice
        .messagesFor(me)
        .singleWhere((m) => m.body == 'note to self');
    await alice.editMessage(contact: saved, messageId: text.id, body: 'edited');
    await alice.toggleMessageReaction(
      contact: saved,
      messageId: text.id,
      emoji: '⭐',
    );
    // Nothing leaves the device.
    expect(relay.storeAttempts, isEmpty);
    expect(alice.transferSnapshots, isEmpty);

    alice.dispose();
    final restarted = await _createController(
      relayClient: relay,
      displayName: 'unused',
      createIdentity: false,
      vaultStore: vault,
      attachmentRootProvider: () async => root,
    );
    addTearDown(restarted.dispose);
    final kept = restarted.messagesFor(me);
    expect(kept.map((m) => m.body), containsAll(['edited', 'boarding pass']));
    expect(kept.singleWhere((m) => m.body == 'edited').reactions.keys, ['⭐']);
    expect(restarted.attachmentAvailableLocally(file.id), isTrue);
    // Loaded from disk on first use.
    restarted.attachmentBytesFor(file.id);
    for (
      var i = 0;
      i < 50 && restarted.attachmentBytesFor(file.id) == null;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(
      restarted.attachmentBytesFor(file.id),
      List<int>.generate(5000, (i) => i % 251),
    );
    await restarted.deleteMessage(
      contact: restarted.savedMessagesContact!,
      messageId: text.id,
    );
    expect(restarted.messagesFor(me).map((m) => m.body), ['boarding pass']);
    expect(relay.storeAttempts, isEmpty);
  });

  testWidgets('Saved messages is pinned and opens as a chat with yourself', (
    tester,
  ) async {
    late MessengerController alice;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      await alice.sendMessage(
        contact: alice.savedMessagesContact!,
        body: 'buy oat milk',
      );
    });
    addTearDown(alice.dispose);
    final updates = _createUpdateService();
    final theme = app.ConestThemeController.memory();
    addTearDown(updates.dispose);
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: alice,
          builder: (context, _) => app.HomeScreen(
            controller: alice,
            updateService: updates,
            buildInfo: _createBuildInfo(),
            themeController: theme,
            palette: app.ConestPalette(),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('saved-messages-row')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('saved-messages-row')));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('buy oat milk'), findsWidgets);
    // A chat with yourself: no routes, reachability or route inspector.
    expect(
      find.textContaining(RegExp('only on this device', caseSensitive: false)),
      findsOneWidget,
    );
    expect(find.byTooltip('Route inspector'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the Voice page saves the input mode and processing', (
    tester,
  ) async {
    late MessengerController alice;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
    });
    addTearDown(alice.dispose);
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: alice,
              builder: (context, _) => VoiceSettingsPanel(controller: alice),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey('voice-sensitivity-automatic')),
      findsNothing,
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('When I speak'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(alice.voiceSettings.inputMode, VoiceInputMode.voiceActivity);
    expect(
      find.byKey(const ValueKey('voice-sensitivity-automatic')),
      findsOneWidget,
    );
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('voice-echo-cancellation')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(alice.voiceSettings.echoCancellation, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the push-to-talk key always lets go, in a call or not', (
    tester,
  ) async {
    late MessengerController alice;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
      );
      await alice.updateVoiceSettings(
        alice.voiceSettings.copyWith(
          inputMode: VoiceInputMode.pushToTalk,
          pushToTalkKey: LogicalKeyboardKey.keyT.keyId,
        ),
      );
    });
    // Keep Flutter's hardware-key state valid while checking release from a
    // held state before the controller receives the key-down callback.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyT);
    await tester.runAsync(() async {
      await alice.setPushToTalkHeld(true);
    });
    addTearDown(alice.dispose);
    final keys = PushToTalkKeyHandler(alice)..attach();
    addTearDown(keys.detach);
    expect(alice.callUsesMicrophone, isFalse);
    expect(alice.pushToTalkHeld, isTrue);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyT);
    await tester.pump();
    expect(alice.pushToTalkHeld, isFalse);
  });
}

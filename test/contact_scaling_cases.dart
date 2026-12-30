part of 'messenger_controller_test.dart';

class _ComparisonCountingMessage extends ChatMessage {
  _ComparisonCountingMessage(int index, DateTime now)
    : super(
        id: 'm$index',
        conversationId: 'chat',
        senderDeviceId: 'peer',
        recipientDeviceId: 'owner',
        body: 'note',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: now.add(Duration(seconds: index)),
      );

  int comparisons = 0;

  @override
  bool operator ==(Object other) {
    comparisons++;
    return identical(this, other);
  }

  @override
  int get hashCode => identityHashCode(this);
}

class _CountPreviewReads extends ChatMessage {
  _CountPreviewReads(
    String id,
    String chat,
    String sender,
    String recipient,
    DateTime at,
  ) : super(
        id: id,
        conversationId: chat,
        senderDeviceId: sender,
        recipientDeviceId: recipient,
        body: 'Preview\n$id',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: at,
      );

  int previews = 0;
  int bodyReads = 0;

  @override
  String get bodyPreview {
    previews++;
    return super.bodyPreview;
  }

  @override
  String get body {
    bodyReads++;
    return super.body;
  }
}

class _HistoryPageMessage extends ChatMessage {
  _HistoryPageMessage(String owner, String id, DateTime at, this.sent)
    : super(
        id: id,
        conversationId: 'notes',
        senderDeviceId: owner,
        recipientDeviceId: owner,
        body: 'Note',
        outbound: true,
        state: DeliveryState.delivered,
        createdAt: at,
      );

  final List<ChatMessage> sent;

  @override
  Map<String, dynamic> toJson({bool forSync = false}) {
    if (forSync) sent.add(this);
    return super.toJson(forSync: forSync);
  }
}

class _ReadCountList<T> extends ListBase<T> {
  _ReadCountList(this.items);
  final List<T> items;
  int reads = 0;
  @override
  int get length => items.length;
  @override
  set length(int value) => items.length = value;
  @override
  T operator [](int index) {
    reads++;
    return items[index];
  }

  @override
  void operator []=(int index, T value) => items[index] = value;
}

class _CountAttachmentReads extends ChatMessage {
  _CountAttachmentReads(String id, String sender, String recipient)
    : super(
        id: id,
        conversationId: 'chat',
        senderDeviceId: sender,
        recipientDeviceId: recipient,
        body: 'old text',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2025),
      );

  int reads = 0;
  @override
  AttachmentDescriptor? get attachment {
    reads++;
    return super.attachment;
  }
}

class _ListTheme extends ConestThemeController {
  _ListTheme(this.shell) : super.memory();

  @override
  final ConestShell shell;
}

class _ForwardPickerController extends Fake implements MessengerController {
  _ForwardPickerController(this.entries, {this.rooms = const [], this.saved});
  final List<ContactRecord> entries;
  final List<GroupRecord> rooms;
  final ContactRecord? saved;
  @override
  List<ContactRecord> get contacts => entries;
  @override
  List<GroupRecord> get visibleGroups => rooms;
  @override
  ContactRecord? get savedMessagesContact => saved;
  @override
  bool isActiveInGroup(GroupRecord group) => true;
}

class _ForwardConsentController extends _ForwardPickerController {
  _ForwardConsentController(GroupRecord group) : super([], rooms: [group]);

  @override
  final Object nostrSettingsOwner = Object();
  final attempts = <String>[];

  @override
  String groupFilePathFor(String messageId) => messageId;

  @override
  Future<String> publishGroupFile({
    required String groupId,
    required String path,
    required String fileName,
    required String mimeType,
    String caption = '',
    String? scheduledOperationId,
    VoiceMessageMetadata? voiceMetadata,
    bool keepMetadata = false,
    bool acceptPartialMetadata = false,
    bool randomizeFileName = true,
  }) async {
    attempts.add(path);
    if (path == 'second' && !keepMetadata) {
      throw FileMetadataException(fileName);
    }
    return path;
  }
}

class _AutomaticDownloadsController extends Fake implements MessengerController {
  _AutomaticDownloadsController(this.current);
  IdentityRecord current;
  bool failUpdates = false;
  @override
  IdentityRecord get identity => current;
  @override
  Object nostrSettingsOwner = Object();
  @override
  AutomaticDownloads get defaultAutomaticDownloads => AutomaticDownloads.desktop;
  @override
  Future<void> updateAutomaticDownloads(AutomaticDownloads value) async {
    if (failUpdates) throw StateError('sensitive backend details');
    current = current.copyWith(connectivity: current.connectivity.copyWith(automaticDownloads: value));
  }
}

Finder _selectionActionsFor(Finder content) => find.ancestor(
  of: content,
  matching: find.byWidgetPredicate(
    (widget) => widget is Semantics &&
        widget.properties.onLongPress != null &&
        widget.properties.selected != null,
  ),
);

Future<void> _toggleThroughSemantics(
  WidgetTester tester,
  Finder target, {
  required bool selected,
}) async {
  final id = tester.getSemantics(target).id;
  tester.semantics.longPress(find.semantics.byPredicate((node) => node.id == id));
  await tester.pump();
  expect(
    tester.getSemantics(target),
    isSemantics(hasLongPressAction: true, isSelected: selected),
  );
}

void _registerContactScaling() {
  test('reading a backlog avoids repeated timeline searches', () async {
    final now = DateTime.utc(2026, 1, 1);
    final rows = [
      for (var i = 511; i >= 0; i--) _ComparisonCountingMessage(i, now),
    ];
    final vault = _MemoryVaultStore();
    final owner = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Owner',
      vaultStore: vault,
    );
    await owner.flushPendingChanges();
    owner.dispose();
    vault._snapshot = vault._snapshot.copyWith(
      conversations: [
        ConversationRecord(
          id: 'chat',
          kind: ConversationKind.direct,
          peerDeviceId: 'peer',
          messages: rows,
        ),
      ],
    );
    final controller = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Owner',
      vaultStore: vault,
      createIdentity: false,
      nowProvider: () => now.add(const Duration(hours: 1)),
    );
    addTearDown(controller.dispose);
    expect(controller.unreadCountFor('peer'), rows.length);
    await controller.markConversationReadThroughMessage('peer', rows[1]);
    expect(controller.unreadCountFor('peer'), 1);
    final comparisons = rows.fold<int>(0, (n, row) => n + row.comparisons);
    expect(comparisons, lessThanOrEqualTo(rows.length * 2));
  });

  testWidgets('Courier formats only mounted chat previews after a refresh', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = _ListTheme(ConestShell.courier);
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    final now = DateTime.utc(2026, 1, 1);
    final relay = _FakeRelayClient();
    late _MemoryVaultStore vault;
    await tester.runAsync(() async {
      vault = _MemoryVaultStore();
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        nowProvider: () => now,
      );
      await owner.flushPendingChanges();
      owner.dispose();
    });
    final self = vault._snapshot.identity!.deviceId;
    final contacts = List.generate(
      64,
      (i) => ContactRecord(
        accountId: 'a$i',
        deviceId: 'd$i',
        alias: 'Peer $i',
        displayName: 'Peer $i',
        bio: '',
        relayCapable: false,
        publicKeyBase64: _bobInvite().publicKeyBase64,
        routeHints: const [],
        safetyNumber: '',
        trustedAt: now,
      ),
    );
    final groups = List.generate(
      16,
      (i) => GroupRecord(
        groupId: 'g$i',
        title: 'Team $i',
        ownerDeviceId: self,
        adminDeviceIds: const [],
        memberDeviceIds: const ['d0'],
        removedDeviceIds: const [],
        membershipVersion: 1,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final histories = <String, List<_CountPreviewReads>>{};
    ConversationRecord chat(String id, int age, {bool group = false}) {
      final rows = histories[id] = [
        for (var j = 0; j < 32; j++)
          _CountPreviewReads(
            '$id-$j',
            id,
            group ? 'd0' : id,
            group ? id : self,
            now.subtract(Duration(seconds: age + (31 - j) * 100)),
          ),
      ];
      return ConversationRecord(
        id: id,
        peerDeviceId: id,
        kind: group ? ConversationKind.group : ConversationKind.direct,
        messages: rows,
      );
    }

    final presence = [
      for (final peer in contacts)
        ContactReachabilityRecord(
          deviceId: peer.deviceId,
          lastAnySignalAt: now,
          lastHeartbeatAttemptAt: now,
        ),
    ];
    vault._snapshot = vault._snapshot.copyWith(
      contacts: contacts,
      groups: groups,
      reachabilityRecords: presence,
      conversations: [
        for (var i = 0; i < contacts.length; i++) chat('d$i', 2 * i),
        for (var i = 0; i < groups.length; i++)
          chat('g$i', 2 * i + 1, group: true),
      ],
    );
    late MessengerController controller;
    await tester.runAsync(() async {
      controller = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        createIdentity: false,
        nowProvider: () => now,
      );
      await controller.pollNow();
    });
    final rows = histories.values.expand((messages) => messages);
    void reset() {
      for (final row in rows) {
        row.previews = row.bodyReads = 0;
      }
    }

    void check(String phase) {
      final previews = rows.fold<int>(0, (n, row) => n + row.previews);
      final bodies = rows.fold<int>(0, (n, row) => n + row.bodyReads);
      debugPrint(
        'Courier $phase rows=${rows.length} bodies=$bodies previews=$previews',
      );
      expect(previews, inInclusiveRange(2, 24));
      expect(bodies, lessThanOrEqualTo(rows.length + previews));
      expect(histories['d40']!.last.previews, 0);
      expect(histories['g15']!.last.previews, 0);
    }

    reset();
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: controller,
          updateService: updates,
          buildInfo: _createBuildInfo(),
          themeController: theme,
          palette: app.ConestPalette(),
        ),
      ),
    );
    expect(find.text('Preview d0-31'), findsOneWidget);
    expect(find.text('Preview g0-31'), findsOneWidget);
    check('launch');
    await tester.pumpAndSettle();
    reset();
    // A later arrival can still be older than every mounted conversation.
    histories['d40']!.add(
      _CountPreviewReads(
        'updated',
        'd40',
        'd40',
        self,
        now.subtract(const Duration(seconds: 79)),
      ),
    );
    expect(
      controller.reachabilityStateFor('d40'),
      ContactReachabilityState.seenRecently,
    );
    presence[40] = ContactReachabilityRecord(
      deviceId: 'd40',
      lastTwoWaySuccessAt: now,
    );
    expect(
      controller.reachabilityStateFor('d40'),
      ContactReachabilityState.online,
    );
    controller.conversationRevision.value++;
    await tester.pump();
    check('refresh');
    unawaited(
      controller.setConversationDraft(
        ConversationKind.direct,
        'd40',
        'Hidden draft',
      ),
    );
    await tester.pump();
    final list = find.byKey(const ValueKey('courier-chat-list'));
    final labels = l10nOf(tester.element(list));
    final peer = find.byKey(const ValueKey('courier-chat-d40'));
    await tester.scrollUntilVisible(
      peer,
      500,
      scrollable: find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first,
    );
    expect(
      find.descendant(
        of: peer,
        matching: find.text(labels.chatDraftPreview('Hidden draft')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: peer, matching: find.text(labels.reachabilityOnline)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: peer,
        matching: find.byKey(const Key('unread-badge-33')),
      ),
      findsOneWidget,
    );
    expect(histories['d40']!.last.previews, 0);
    unawaited(
      controller.setConversationDraft(ConversationKind.direct, 'd40', ''),
    );
    await tester.pump();
    expect(find.text('Preview updated'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('courier-search')),
      'g15-17',
    );
    await tester.pump();
    expect(find.text('Preview g15-17'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      controller.dispose();
      await vault.closeGroupHistory();
    });
    await tester.pump(const Duration(milliseconds: 100));
  });

  test(
    'uninterrupted chronological chats need no separate call order',
    () async {
      final at = DateTime.utc(2026, 1, 1);
      ChatMessage row(int i, int second) => ChatMessage(
        id: 'm$i',
        conversationId: 'group',
        senderDeviceId: 'sender',
        recipientDeviceId: 'group',
        body: 'row $i',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: at.add(Duration(seconds: second)),
        groupHistoryLamport: i,
        groupHistoryAuthorDeviceId: 'sender',
        groupHistorySequence: i,
        groupHistoryEventId: 'e$i',
      );
      final rows = [for (var i = 0; i < 512; i++) row(i, i)];
      final calls = <GroupCallSummary>[];
      final vault = _MemoryVaultStore();
      final chats = <ConversationRecord>[];
      vault._snapshot = vault._snapshot.copyWith(conversations: chats);
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        createIdentity: false,
        vaultStore: vault,
        nowProvider: () => at.add(const Duration(hours: 1)),
      );
      addTearDown(controller.dispose);
      final wasEnabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = wasEnabled);
      int scans() =>
          ActivityCounters.instance.snapshot().rebuilds['groupChatTimeOrder'] ??
          0;
      void install({bool mutable = false}) {
        final chat = ConversationRecord(
          id: 'group',
          kind: ConversationKind.group,
          peerDeviceId: 'group',
          messages: rows,
        );
        chats
          ..clear()
          ..add(mutable ? chat : ConversationRecord.fromJson(chat.toJson()));
        ChatListIndex(controller).summary('group', group: true);
      }

      List<GroupCallChatEntry>? order() => groupCallChatOrder(
        ChatTimeline(controller, 'group', group: true),
        calls,
      );
      final before = scans();
      install();
      expect(scans(), before);
      for (var i = 0; i < 5; i++) {
        expect(order(), isNull);
      }
      expect(scans() - before, 1);
      void checkOrder() {
        final expected = groupCallChatTimeline(rows, calls);
        final actual = order()!;
        expect(
          actual.map((entry) => (entry.messageIndex, entry.summary, entry.at)),
          orderedEquals(
            expected.map(
              (entry) => (entry.messageIndex, entry.summary, entry.at),
            ),
          ),
        );
      }

      calls.add(
        GroupCallSummary(
          groupId: 'group',
          callId: 'late',
          startedBy: 'sender',
          startedAt: at,
          endedAt: at.add(const Duration(seconds: 90)),
          participants: const ['sender'],
        ),
      );
      checkOrder();
      calls.clear();
      rows.last = row(511, 510);
      install();
      checkOrder();
      rows.last = row(511, -1);
      install();
      checkOrder();
      expect(order()!.first.messageIndex, 511);
      expect(scans() - before, 3);
      install(mutable: true);
      checkOrder();
      rows.last = row(511, 511);
      expect(order(), isNull);
    },
  );

  testWidgets('Courier preserves group rows when a call summary arrives', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = _ListTheme(ConestShell.courier);
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    final now = DateTime(2026, 1, 4, 12).toUtc();
    final calls = <GroupCallSummary>[];
    final relay = _FakeRelayClient();
    late _MemoryVaultStore vault;
    late MessengerController controller;
    await tester.runAsync(() async {
      vault = _WidgetHistoryVault();
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        nowProvider: () => now,
      );
      await owner.flushPendingChanges();
      owner.dispose();
      final self = vault._snapshot.identity!.deviceId;
      ChatMessage row(String id, DateTime at) => ChatMessage(
        id: id,
        conversationId: 'group',
        senderDeviceId: 'peer',
        recipientDeviceId: 'group',
        body: id,
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: at,
      );
      final first = now.subtract(const Duration(days: 2));
      final chat = ConversationRecord(
        id: 'group',
        peerDeviceId: 'group',
        kind: ConversationKind.group,
        lastReadAt: first,
        messages: [
          row('earlier', first),
          row('middle', now.subtract(const Duration(minutes: 5))),
          row('latest', now),
        ],
      );
      vault._snapshot = vault._snapshot.copyWith(
        groupCallSummaries: calls,
        groups: [
          GroupRecord(
            groupId: 'group',
            title: 'Team',
            ownerDeviceId: self,
            adminDeviceIds: const [],
            memberDeviceIds: [self, 'peer'],
            removedDeviceIds: const [],
            membershipVersion: 1,
            createdAt: first,
            updatedAt: first,
          ),
        ],
        conversations: [ConversationRecord.fromJson(chat.toJson())],
      );
      controller = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        createIdentity: false,
        nowProvider: () => now,
      );
      await controller.pollNow();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: controller,
          updateService: updates,
          buildInfo: _createBuildInfo(),
          themeController: theme,
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('courier-chat-group')));
    await tester.pump();
    Finder bubble(String id) => find.byKey(ValueKey('reply-swipe-$id'));
    double y(Finder finder) => tester.getCenter(finder).dy;
    void check() {
      expect(find.byType(ChatDaySeparator), findsNWidgets(2));
      final divider = find.text('2 new messages');
      expect(y(bubble('earlier')), lessThan(y(divider)));
      expect(y(divider), lessThan(y(bubble('middle'))));
      expect(y(bubble('middle')), lessThan(y(bubble('latest'))));
      expect(
        ChatListIndex(
          controller,
        ).summary('group', group: true, query: 'earlier').match?.id,
        'earlier',
      );
    }

    check();
    final tile = find.byType(GroupCallSummaryTile);
    expect(tile, findsNothing);
    calls.add(
      GroupCallSummary(
        groupId: 'group',
        callId: 'call',
        startedBy: 'peer',
        startedAt: now.subtract(const Duration(minutes: 3)),
        endedAt: now.subtract(const Duration(minutes: 2)),
        participants: const ['peer'],
      ),
    );
    controller.conversationRevision.value++;
    await tester.pump();
    check();
    expect(y(bubble('middle')), lessThan(y(tile)));
    expect(y(tile), lessThan(y(bubble('latest'))));
    await tester.drag(bubble('middle'), const Offset(-100, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('composer-reply-source')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not locate'), findsNothing);
    expect(find.textContaining('Replying to'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      controller.dispose();
      await vault.closeGroupHistory();
    });
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('Courier search jumps back through history and returns to latest', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = _ListTheme(ConestShell.courier);
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    final now = DateTime(2026, 1, 4, 12).toUtc();
    final relay = _FakeRelayClient();
    late _MemoryVaultStore vault;
    late MessengerController controller;
    await tester.runAsync(() async {
      vault = _WidgetHistoryVault();
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        nowProvider: () => now,
      );
      await owner.flushPendingChanges();
      owner.dispose();
      final self = vault._snapshot.identity!.deviceId;
      ChatMessage row(String id, DateTime at) => ChatMessage(
        id: id,
        conversationId: 'group',
        senderDeviceId: 'peer',
        recipientDeviceId: 'group',
        body: id,
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: at,
      );
      final first = now.subtract(const Duration(days: 2));
      final chat = ConversationRecord(
        id: 'group',
        peerDeviceId: 'group',
        kind: ConversationKind.group,
        lastReadAt: now,
        messages: [
          row('search-target', first),
          for (int i = 1; i < 80; i++)
            row('row-$i', first.add(Duration(minutes: i))),
          row('latest', now),
        ],
      );
      vault._snapshot = vault._snapshot.copyWith(
        groups: [
          GroupRecord(
            groupId: 'group',
            title: 'Team',
            ownerDeviceId: self,
            adminDeviceIds: const [],
            memberDeviceIds: [self, 'peer'],
            removedDeviceIds: const [],
            membershipVersion: 1,
            createdAt: first,
            updatedAt: first,
          ),
        ],
        conversations: [ConversationRecord.fromJson(chat.toJson())],
      );
      controller = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
        createIdentity: false,
        nowProvider: () => now,
      );
      await controller.pollNow();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: controller,
          updateService: updates,
          buildInfo: _createBuildInfo(),
          themeController: theme,
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('courier-chat-group')));
    await tester.pump();
    await tester.pumpAndSettle();
    final latest = find.byKey(const ValueKey('reply-swipe-latest'));
    final jump = find.byTooltip('Go to latest messages');
    expect(latest.hitTestable(), findsOneWidget);
    expect(jump, findsNothing);
    await tester.tap(find.byType(TextField).last);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'search-target');
    await tester.pump(const Duration(milliseconds: 220));
    // Local hits are actionable while the retained history search is active.
    await tester.pump();
    await tester.tap(find.text('search-target', findRichText: true).last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reply-swipe-search-target')).hitTestable(), findsOneWidget);
    expect(jump.hitTestable(), findsOneWidget);
    await tester.tap(jump);
    await tester.pumpAndSettle();
    expect(latest.hitTestable(), findsOneWidget);
    expect(jump, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      controller.dispose();
      await vault.closeGroupHistory();
    });
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('Courier draft updates stay with the active profile', (
    tester,
  ) async {
    final theme = _ListTheme(ConestShell.courier);
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    final relay = _FakeRelayClient();
    late MessengerController alice, bob, carol;
    await tester.runAsync(() async {
      alice = await _createController(relayClient: relay, displayName: 'Alice');
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      carol = await _createController(relayClient: relay, displayName: 'Carol');
      await _pairControllers(alice, bob);
      await _pairControllers(carol, bob);
    });
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    addTearDown(carol.dispose);
    Widget home(MessengerController controller) => MaterialApp(
      home: app.HomeScreen(
        controller: controller,
        updateService: updates,
        buildInfo: _createBuildInfo(),
        themeController: theme,
        palette: app.ConestPalette(),
      ),
    );
    void draft(MessengerController owner, String text) {
      unawaited(owner.setConversationDraft(
        ConversationKind.direct, bob.identity!.deviceId, text,
      ));
    }

    await tester.pumpWidget(home(alice));
    await tester.pumpAndSettle();
    draft(alice, 'Alice draft');
    await tester.pump();
    expect(find.textContaining('Alice draft'), findsOneWidget);
    await tester.pumpWidget(home(carol));
    await tester.pumpAndSettle();
    expect(find.textContaining('Alice draft'), findsNothing);
    draft(carol, 'Carol draft');
    draft(alice, 'Other profile');
    await tester.pump();
    expect(find.textContaining('Carol draft'), findsOneWidget);
    expect(find.textContaining('Other profile'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await alice.flushPendingChanges();
      await carol.flushPendingChanges();
    });
  });

  testWidgets('Courier opens cached Saved matches from localized search', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = _ListTheme(ConestShell.courier);
    final updates = _createUpdateService();
    late MessengerController owner;
    await tester.runAsync(() async {
      owner = await _createController(relayClient: _FakeRelayClient(), displayName: 'Owner');
      final saved = owner.savedMessagesContact!;
      await owner.sendMessage(contact: saved, body: 'Cached checklist');
      await owner.sendMessage(contact: saved, body: 'Later note');
    });
    addTearDown(owner.dispose);
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: app.HomeScreen(controller: owner, updateService: updates,
        buildInfo: _createBuildInfo(), themeController: theme, palette: app.ConestPalette()),
    ));
    await tester.pumpAndSettle();
    final list = find.byKey(const ValueKey('courier-chat-list'));
    final labels = l10nOf(tester.element(list));
    expect(tester.widget<ListView>(list).childrenDelegate, isA<SliverChildBuilderDelegate>());
    final search = find.byKey(const ValueKey('courier-search'));
    final open = find.byKey(const ValueKey('courier-open-search'));
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.enterText(search, labels.uiSavedMessagesC0FA7E);
    await tester.pumpAndSettle();
    expect(find.text('Later note'), findsOneWidget);
    expect(find.text(labels.uiNoChatsFoundC6BD82), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.enterText(search, 'checklist');
    await tester.pumpAndSettle();
    expect(find.text('Cached checklist'), findsOneWidget);
    expect(find.text('Later note'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(list, findsNothing);
    expect(find.text('Later note'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets('a captioned file retry keeps the next draft at $width', (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController alice, bob;
      await tester.runAsync(() async {
        alice = await _createController(relayClient: relay, displayName: 'Alice');
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
      });
      addTearDown(theme.dispose);
      addTearDown(updates.dispose);
      final contact = alice.contacts.first;
      // Refused before any file I/O. The first caption returns with the file.
      alice.stageAttachments(contact: contact, items: [
        StagedAttachment(
          id: 'large',
          fileName: 'large.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: alice.effectiveMaxAttachmentSizeFor(contact) + 1,
          filePath: 'large.bin',
        ),
      ]);
      await tester.pumpWidget(MaterialApp(home: app.HomeScreen(
        controller: alice, updateService: updates, buildInfo: _createBuildInfo(),
        themeController: theme, palette: app.ConestPalette(),
      )));
      await tester.pump();
      await tester.tap(find.text('Bob').first);
      await tester.pumpAndSettle();
      final field = find.byType(TextField).last;
      final composer = tester.widget<TextField>(field).controller!;
      expect(find.byTooltip('Send'), findsOneWidget);
      Future<void> submit(String text) async {
        await tester.enterText(field, text);
        await tester.pump();
        if (width < 920) {
          await tester.tap(find.byTooltip('Send'));
        } else {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        }
        await tester.pump();
        expect(alice.stagedAttachmentsFor(contact.deviceId).single.caption, 'Original');
      }
      await submit('Original');
      expect(composer.text, isEmpty);
      await submit('Next draft');
      expect(composer.text, 'Next draft');
      expect(alice.conversationDraft(ConversationKind.direct, contact.deviceId), 'Next draft');
      expect(alice.messagesFor(contact.deviceId).where((m) => m.body == 'Next draft'), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        alice.dispose();
        bob.dispose();
      });
    });
  }

  for (final (switchChat, repeatEnter) in [(false, false), (true, false), (true, true)]) {
    final keys = repeatEnter ? ' repeated Enter' : '';
    testWidgets('a late send failure stays with its draft switch=$switchChat$keys', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late _DelayedVaultStore vault;
      late MessengerController alice, bob;
      await tester.runAsync(() async {
        vault = _DelayedVaultStore();
        alice = await _createController(relayClient: relay, displayName: 'Alice', vaultStore: vault);
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
        await alice.flushPendingChanges();
      });
      await tester.pumpWidget(MaterialApp(home: app.HomeScreen(
        controller: alice, updateService: updates, buildInfo: _createBuildInfo(),
        themeController: theme, palette: app.ConestPalette(),
      )));
      await tester.pump();
      await tester.tap(find.text('Bob').first);
      await tester.pumpAndSettle();
      TextEditingController field() =>
          tester.widget<TextField>(find.byType(TextField).last).controller!;
      final original = field();
      if (repeatEnter) {
        await tester.enterText(find.byType(TextField).last, 'For Bob');
      } else {
        original.text = 'For Bob';
      }
      await tester.pump();
      final held = Completer<void>();
      vault.releaseWrite = held;
      vault.writeStarted = Completer<void>();
      if (repeatEnter) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        final focus = tester.widget<TextField>(find.byType(TextField).last).focusNode!;
        expect(focus.hasFocus, isTrue);
      } else {
        await tester.tap(find.byTooltip('Send'));
      }
      await tester.pump();
      expect(vault.writeStarted!.isCompleted, isTrue);
      expect(original.text, isEmpty);
      if (switchChat) {
        await tester.tap(find.text('Saved messages').first);
        await tester.pump();
        expect(field(), isNot(same(original)));
      } else {
        original.text = 'Another draft';
        original.clear();
      }
      held.completeError(const FileSystemException('delayed failure'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(field().text, isEmpty);
      expect(original.text, switchChat ? 'For Bob' : '');
      expect(alice.conversationDraft(ConversationKind.direct, alice.contacts.first.deviceId), original.text);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async { alice.dispose(); bob.dispose(); theme.dispose(); updates.dispose(); });
    });
  }
  for (final config in [(390.0, Brightness.light), (1200.0, Brightness.dark)]) {
    testWidgets('Courier default colors and header avatar ${config.$2}', (tester) async {
      tester.view.physicalSize = Size(config.$1, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final palette = theme.resolve(platformBrightness: config.$2);
      final updates = _createUpdateService();
      late MessengerController alice, bob;
      await tester.runAsync(() async {
        alice = await _createController(relayClient: relay, displayName: 'Alice');
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
        await alice.sendMessage(contact: alice.contacts.first, body: 'Hello from Courier');
      });
      await tester.pumpWidget(MaterialApp(theme: palette.themeData(courier: true),
        home: app.HomeScreen(controller: alice, updateService: updates, buildInfo: _createBuildInfo(),
          themeController: theme, palette: palette)));
      await tester.pump();
      expect(find.text('unknown'), findsNothing);
      expect(find.textContaining('untrusted'), findsOneWidget);
      final compose = find.byWidgetPredicate(
        (w) => w is FloatingActionButton && w.tooltip == 'New message' ||
            w is IconButton && w.tooltip == 'New message',
      );
      if (config.$1 > 920) {
        expect(tester.widget<IconButton>(compose).color, palette.primaryInk);
        expect(find.byType(FloatingActionButton), findsNothing);
      } else {
        final fab = tester.widget<FloatingActionButton>(compose);
        expect(fab.backgroundColor, palette.primary);
        expect(fab.elevation, 0);
        expect((fab.shape! as CircleBorder).side.color, palette.panel);
      }
      await tester.tap(find.text('Bob').first);
      await tester.pump();
      expect(find.text('unknown'), findsNothing);
      expect(find.text('Hello from Courier'), findsWidgets);
      final seals = find.byWidgetPredicate(
        (w) => w is SealAvatar && w.seed == alice.contacts.first.deviceId,
      );
      expect(seals, config.$1 > 920 ? findsNWidgets(2) : findsOneWidget);
      for (final seal in tester.widgetList<SealAvatar>(seals)) {
        expect(seal.style, SealAvatarStyle.seal);
        expect(seal.animate, isFalse);
        expect(seal.label, 'Bob');
      }
      expect(
        find.ancestor(
          of: find.byTooltip('Search messages').first,
          matching: find.byWidgetPredicate(
            (w) =>
                w is Material &&
                w.color == (config.$1 > 920 ? palette.panel : palette.panelStrong),
          ),
        ),
        findsWidgets,
      );
      expect(find.byIcon(Icons.mic_none_outlined), findsOneWidget);
      expect(find.byTooltip('Send'), findsNothing);
      await tester.enterText(find.byType(TextField).last, 'Draft');
      await tester.pump();
      expect(find.byIcon(Icons.mic_none_outlined), findsNothing);
      final send = tester.widget<IconButton>(find.byWidgetPredicate((w) => w is IconButton && w.tooltip == 'Send'));
      expect(send.style!.foregroundColor!.resolve({}), palette.onPrimary);
      expect(send.onPressed, isNotNull);
      double contrast(Color first, Color second) {
        final a = first.computeLuminance();
        final b = second.computeLuminance();
        return (max(a, b) + 0.05) / (min(a, b) + 0.05);
      }
      expect(contrast(palette.outboundMeta, palette.outboundBubble), greaterThanOrEqualTo(4.5));
      expect(contrast(palette.onPrimary, palette.primary), greaterThanOrEqualTo(4.5));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async { alice.dispose(); bob.dispose(); theme.dispose(); updates.dispose(); });
    });
  }
  for (final config in [(320.0, const Locale('en')), (360.0, const Locale('ar'))]) {
    testWidgets('automatic download dialog fits large type ${config.$1} ${config.$2}', (tester) async {
      tester.view.physicalSize = Size(config.$1, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final controller = _AutomaticDownloadsController(IdentityRecord(
        accountId: 'account', deviceId: 'device', displayName: 'Owner', bio: '',
        pairingNonce: 'nonce', pairingEpochMs: 1, publicKeyBase64: '', privateKeyBase64: '',
        configuredRelays: const [], localRelayPort: 0, relayModeEnabled: false,
        autoUseContactRelays: false, notificationsEnabled: false,
        androidBackgroundRuntimeEnabled: false, suppressReadReceipts: false,
        connectivity: const GlobalConnectivityPreferences(automaticDownloads: AutomaticDownloads.desktop),
        lanAddresses: const [], safetyNumber: '', createdAt: DateTime.utc(2026),
      ));
      await tester.pumpWidget(MaterialApp(
        locale: config.$2,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MediaQuery(data: MediaQueryData(size: Size(config.$1, 720), textScaler: const TextScaler.linear(1.6)),
          child: Scaffold(body: AutomaticDownloadSettings(controller: controller))),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final directBefore = controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: false);
      final group = find.byKey(const ValueKey('auto-media-group-photo'));
      await tester.ensureVisible(group);
      await tester.pumpAndSettle();
      await tester.tap(group);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '3 MiB'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: true), 3 * 1024 * 1024);
      expect(controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: false), directBefore);
      controller.failUpdates = true;
      await tester.tap(group);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '5 MiB'));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('sensitive backend details'), findsNothing);
      expect(controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: true), 3 * 1024 * 1024);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('automatic download limits preserve legacy until chosen', (tester) async {
    final controller = _AutomaticDownloadsController(IdentityRecord(
      accountId: 'account', deviceId: 'device', displayName: 'Owner', bio: '',
      pairingNonce: 'nonce', pairingEpochMs: 1, publicKeyBase64: '', privateKeyBase64: '',
      configuredRelays: const [], localRelayPort: 0, relayModeEnabled: false,
      autoUseContactRelays: false, notificationsEnabled: false,
      androidBackgroundRuntimeEnabled: false, suppressReadReceipts: false,
      connectivity: const GlobalConnectivityPreferences(autoDownloadPreset: AutoDownloadPreset.custom),
      lanAddresses: const [], safetyNumber: '', createdAt: DateTime.utc(2026),
    ));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: AutomaticDownloadSettings(controller: controller),
    ));
    await tester.pump();
    expect(controller.identity.connectivity.automaticDownloads, isNull);
    expect(find.byKey(const ValueKey('auto-media-use-defaults')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('auto-media-use-defaults')));
    await tester.pumpAndSettle();
    expect(controller.identity.connectivity.automaticDownloads, isNotNull);
    expect(controller.identity.connectivity.autoDownloadPreset, AutoDownloadPreset.custom);
    final enabled = find.byKey(const ValueKey('auto-media-enabled'));
    await tester.tap(enabled);
    await tester.pumpAndSettle();
    expect(controller.identity.connectivity.automaticDownloads!.enabled, isFalse);
    await tester.tap(enabled);
    await tester.pumpAndSettle();
    expect(controller.identity.connectivity.automaticDownloads!.enabled, isTrue);
    expect(controller.identity.connectivity.autoDownloadPreset, AutoDownloadPreset.custom);
    final beforeGroup = controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: true);
    await tester.tap(find.byKey(const ValueKey('auto-media-direct-photo')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '1 MiB'));
    await tester.pumpAndSettle();
    expect(controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: false), 1024 * 1024);
    expect(controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: true), beforeGroup);
    await tester.ensureVisible(find.byKey(const ValueKey('auto-media-reset')));
    await tester.tap(find.byKey(const ValueKey('auto-media-reset')));
    await tester.pumpAndSettle();
    expect(controller.identity.connectivity.automaticDownloads!.limit(DownloadCategory.photo, group: false), beforeGroup);
    final direct = find.byKey(const ValueKey('auto-media-direct-photo'));
    await tester.ensureVisible(direct);
    await tester.tap(direct);
    await tester.pumpAndSettle();
    final live = controller.identity.connectivity.automaticDownloads!;
    await controller.updateAutomaticDownloads(live.withEnabled(false));
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '1 MiB'));
    await tester.pumpAndSettle();
    final disabled = controller.identity.connectivity.automaticDownloads!;
    expect(disabled.enabled, isFalse);
    expect(disabled.limit(DownloadCategory.photo, group: false), beforeGroup);
    await controller.updateAutomaticDownloads(live);
    controller.nostrSettingsOwner = Object();
    await tester.ensureVisible(enabled);
    await tester.tap(enabled);
    await tester.pump();
    expect(controller.identity.connectivity.automaticDownloads!.enabled, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

  });
  for (final group in [false, true]) {
    testWidgets('Courier holds and sweeps message bodies group=$group', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController alice, bob;
      await tester.runAsync(() async {
        alice = await _createController(relayClient: relay, displayName: 'Alice');
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
        final chat = group
            ? await alice.createGroup(title: 'Team test', members: alice.contacts)
            : null;
        for (final body in ['First', 'Middle', 'Last']) {
          if (chat != null) {
            await alice.sendGroupMessage(groupId: chat.groupId, body: body);
          } else {
            await alice.sendMessage(contact: alice.contacts.first, body: body);
          }
        }
      });
      await tester.pumpWidget(MaterialApp(home: app.HomeScreen(
        controller: alice, updateService: updates, buildInfo: _createBuildInfo(),
        themeController: theme, palette: app.ConestPalette(),
      )));
      await tester.pump();
      await tester.tap(find.text(group ? 'Team test' : 'Bob').first);
      await tester.pumpAndSettle();
      final middle = _selectionActionsFor(find.text('Middle').last);
      expect(middle, findsOneWidget);
      await _toggleThroughSemantics(tester, middle, selected: true);
      expect(find.text('1 selected'), findsOneWidget);
      await _toggleThroughSemantics(tester, middle, selected: false);
      expect(find.byKey(const ValueKey('selection-forward')), findsNothing);
      Offset at(String text) => tester.getCenter(find.text(text).last);
      final hold = await tester.startGesture(at('Last'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('1 selected'), findsOneWidget);
      await hold.moveTo(at('First'));
      await tester.pump();
      expect(find.text('3 selected'), findsOneWidget);
      await hold.moveTo(at('Middle'));
      await tester.pump();
      expect(find.text('2 selected'), findsOneWidget);
      await hold.moveTo(at('Last'));
      await tester.pump();
      expect(find.text('1 selected'), findsOneWidget);
      await hold.up();
      await tester.pumpAndSettle();
      await tester.tapAt(at('Last'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('selection-forward')), findsNothing);
      final reverse = await tester.startGesture(at('First'));
      await tester.pump(const Duration(milliseconds: 600));
      await reverse.moveTo(at('Last'));
      await tester.pump();
      expect(find.text('3 selected'), findsOneWidget);
      await reverse.up();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async { alice.dispose(); bob.dispose(); theme.dispose(); updates.dispose(); });
      debugDefaultTargetPlatformOverride = null;
    });
    testWidgets('Courier selects ranges and toggles message content group=$group', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController alice, bob;
      await tester.runAsync(() async {
        alice = await _createController(relayClient: relay, displayName: 'Alice');
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
        final chat = group
            ? await alice.createGroup(title: 'Team test', members: alice.contacts)
            : null;
        for (final body in ['First', 'Middle', 'Last']) {
          if (chat != null) {
            await alice.sendGroupMessage(groupId: chat.groupId, body: body);
          } else {
            await alice.sendMessage(contact: alice.contacts.first, body: body);
          }
        }
      });
      await tester.pumpWidget(MaterialApp(home: app.HomeScreen(
        controller: alice, updateService: updates, buildInfo: _createBuildInfo(),
        themeController: theme, palette: app.ConestPalette(),
      )));
      await tester.pump();
      await tester.tap(find.text(group ? 'Team test' : 'Bob').first);
      await tester.pumpAndSettle();
      final title = group ? 'Team test' : 'Bob';
      expect(
        find.byWidgetPredicate(
          (w) => w is SealAvatar && w.label == title && !w.animate,
        ),
        findsNWidgets(2),
      );
      Future<void> click(String text, LogicalKeyboardKey modifier) async {
        await tester.sendKeyDownEvent(modifier);
        final rect = tester.getRect(find.text(text).last);
        await tester.tapAt(Offset(rect.left - 60, rect.center.dy));
        await tester.pump(const Duration(milliseconds: 400));
        await tester.sendKeyUpEvent(modifier);
        await tester.pumpAndSettle();
      }

      await click('Last', LogicalKeyboardKey.controlLeft);
      expect(find.text('1 selected'), findsOneWidget);
      await click('First', LogicalKeyboardKey.shiftLeft);
      expect(find.text('3 selected'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle), findsNWidgets(3));
      await tester.tapAt(tester.getCenter(find.text('Middle').last));
      await tester.pumpAndSettle();
      expect(find.text('2 selected'), findsOneWidget);
      expect(find.byIcon(Icons.radio_button_unchecked), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('selection-forward')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async { alice.dispose(); bob.dispose(); theme.dispose(); updates.dispose(); });
      debugDefaultTargetPlatformOverride = null;
    });
    testWidgets('Courier Escape clears reply and selection group=$group', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController alice, bob;
      await tester.runAsync(() async {
        alice = await _createController(relayClient: relay, displayName: 'Alice');
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
        if (group) {
          final chat = await alice.createGroup(title: 'Team test', members: alice.contacts);
          await alice.sendGroupMessage(groupId: chat.groupId, body: 'Reply target');
        } else {
          await alice.sendMessage(contact: alice.contacts.first, body: 'Reply target');
        }
      });
      await tester.pumpWidget(MaterialApp(home: app.HomeScreen(controller: alice,
        updateService: updates, buildInfo: _createBuildInfo(), themeController: theme,
        palette: app.ConestPalette())));
      await tester.pump();
      await tester.tap(find.text(group ? 'Team test' : 'Bob').first);
      await tester.pump();
      final swipe = find.byWidgetPredicate((widget) => widget.key.toString().contains('reply-swipe-'));
      expect(swipe, findsOneWidget);
      await tester.drag(swipe, const Offset(-100, 0));
      await tester.pumpAndSettle();
      expect(find.textContaining('Replying to'), findsOneWidget);
      final composer = tester.widget<TextField>(find.byType(TextField).last);
      expect(composer.focusNode!.hasFocus, isTrue);
      final wasEnabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = wasEnabled);
      int builds() => ActivityCounters.instance.snapshot().rebuilds['chatList'] ?? 0;
      final beforeTyping = builds();
      final list = find.byKey(const ValueKey('courier-chat-list'));
      for (final text in ['U', 'Un', 'Uns', '', 'Unsent reply']) {
        composer.controller!.text = text;
        await tester.pump();
        final preview = text.isEmpty
            ? 'Reply target'
            : l10nOf(tester.element(list)).chatDraftPreview(text);
        expect(find.descendant(of: list, matching: find.text(preview)), findsOneWidget);
      }
      expect(builds() - beforeTyping, 0);
      await tester.tap(find.byKey(const ValueKey('composer-reply-source')));
      await tester.pumpAndSettle();
      expect(composer.controller!.text, 'Unsent reply');
      expect(find.textContaining('Replying to'), findsOneWidget);
      expect(find.textContaining('Could not locate this message'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('courier-search')));
      await tester.pump();
      final replyRect = tester.getRect(find.descendant(
        of: swipe, matching: find.text('Reply target'),
      ).last);
      await tester.longPressAt(Offset(replyRect.left - 100, replyRect.center.dy));
      await tester.pump();
      expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('selection-forward')), findsNothing);
      expect(find.textContaining('Replying to'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.textContaining('Replying to'), findsNothing);
      await tester.drag(swipe, const Offset(-100, 0));
      await tester.pumpAndSettle();
      expect(find.textContaining('Replying to'), findsOneWidget);
      await tester.tap(find.byType(TextField).last);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.textContaining('Replying to'), findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(swipe));
      await tester.pump();
      final bubble = tester.getRect(find.ancestor(
        of: find.text('Reply target').last,
        matching: find.byType(AnimatedContainer),
      ).first);
      final replyAction = tester.getRect(find.byKey(const ValueKey('message-quick-reply')));
      final menuAction = tester.getRect(find.byKey(const ValueKey('message-quick-menu')));
      final actions = replyAction.expandToInclude(menuAction);
      expect(actions.overlaps(bubble), isFalse);
      final gap = actions.right <= bubble.left ? bubble.left - actions.right : actions.left - bubble.right;
      expect(gap, inInclusiveRange(0, 8));
      await tester.tap(find.byKey(const ValueKey('message-quick-menu')));
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsOneWidget);
      expect(find.text('Select'), findsOneWidget);
      await tester.tap(find.text(group ? 'Edit' : 'Edit message'));
      await tester.pumpAndSettle();
      final edit = find.byKey(const ValueKey('edit-message-field'));
      expect(tester.widget<TextField>(edit).controller!.text, 'Reply target');
      await tester.enterText(edit, 'Cancel this edit');
      await tester.pump();
      expect(find.byTooltip('Save'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(edit, findsNothing);
      expect(composer.controller!.text, 'Unsent reply');
      await mouse.moveTo(Offset.zero);
      await mouse.moveTo(tester.getCenter(swipe));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('message-quick-menu')));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('message-quick-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select'));
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await mouse.moveTo(Offset.zero);
      await mouse.moveTo(tester.getCenter(swipe));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('message-quick-reply')));
      await tester.pump();
      expect(find.textContaining('Replying to'), findsOneWidget);
      expect(composer.focusNode!.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await mouse.removePointer();
      await tester.pump();
      // Selecting a message after using the sidebar must give the chat
      // keyboard control without requiring a second tap on the composer.
      await tester.tap(find.byKey(const ValueKey('courier-search')));
      await tester.pump();
      final rect = tester.getRect(find.text('Reply target').last);
      await tester.longPressAt(Offset(rect.left - 100, rect.center.dy));
      await tester.pump();
      expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
      await tester.drag(swipe, const Offset(-100, 0));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
      expect(find.textContaining('Replying to'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('selection-forward')), findsNothing);
      await tester.longPressAt(Offset(rect.left - 100, rect.center.dy));
      await tester.pump();
      expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
      await tester.tap(find.byType(TextField).last);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('selection-forward')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async { alice.dispose(); bob.dispose(); theme.dispose(); updates.dispose(); });
      debugDefaultTargetPlatformOverride = null;
    });
  }
  for (final config in [(320.0, const Locale('en'), Brightness.light), (360.0, const Locale('ar'), Brightness.dark)]) {
    for (final group in [false, true]) {
    testWidgets('selection actions fit large type ${config.$2} group=$group', (tester) async {
      tester.view.physicalSize = Size(config.$1, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController alice, bob;
      await tester.runAsync(() async {
        alice = await _createController(relayClient: relay, displayName: 'Alice');
        bob = await _createController(relayClient: relay, displayName: 'Bob');
        await _pairControllers(alice, bob);
        if (group) {
          final chat = await alice.createGroup(title: 'Team test', members: alice.contacts);
          await alice.sendGroupMessage(groupId: chat.groupId, body: 'Selection target');
        } else {
          await alice.sendMessage(contact: alice.contacts.first, body: 'Selection target');
        }
      });
      await tester.pumpWidget(MaterialApp(
        locale: config.$2,
        theme: ThemeData(brightness: config.$3),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MediaQuery(data: MediaQueryData(size: Size(config.$1, 800), textScaler: const TextScaler.linear(1.8)),
          child: app.HomeScreen(controller: alice, updateService: updates,
            buildInfo: _createBuildInfo(), themeController: theme, palette: theme.resolve(platformBrightness: config.$3))),
      ));
      await tester.pump();
      await tester.tap(find.text(group ? 'Team test' : 'Bob').first);
      await tester.pump();
      if (group && config.$2.languageCode == 'en') {
        await tester.tap(find.byTooltip('Share or schedule a group file'));
        await tester.pumpAndSettle();
        expect(find.text('Create poll').hitTestable(), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      }
      expect(find.text(config.$2.languageCode == 'ar' ? 'اليوم' : 'Today'), findsOneWidget);
      final sender = config.$2.languageCode == 'ar' ? 'أنت' : 'You';
      final status = find.byWidgetPredicate(
        (w) => w is Icon && (w.semanticLabel?.startsWith('$sender, ') ?? false),
      );
      expect(status, findsOneWidget);
      final state = (group
          ? alice.messagesForGroup(alice.visibleGroups.first.groupId)
          : alice.messagesFor(alice.contacts.first.deviceId)).last.state;
      final delivery = deliveryStateLabel(tester.element(status), state);
      expect(tester.getSemantics(status).label, contains('$sender, $delivery'));
      if (group) {
        expect(find.text(sender), findsNothing);
        expect(find.text('Load older messages'), findsNothing);
      }
      await tester.tap(find.byTooltip(config.$2.languageCode == 'ar' ? 'خيارات المحادثة' : 'Chat options'));
      await tester.pumpAndSettle();
      if (group && config.$2.languageCode == 'en') {
        expect(find.text('Load older messages'), findsOneWidget);
      }
      expect(find.text(config.$2.languageCode == 'ar' ? 'جدولة الرسالة' : 'Schedule message'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final swipe = find.byWidgetPredicate((widget) => widget.key.toString().contains('reply-swipe-'));
      final rtl = config.$2.languageCode == 'ar';
      final area = tester.getRect(swipe);
      await tester.dragFrom(
        rtl ? area.centerLeft + const Offset(4, 0) : area.centerRight - const Offset(4, 0),
        Offset(rtl ? 110 : -110, 0),
      );
      await tester.pumpAndSettle();
      final preview = find.byKey(const ValueKey('composer-reply-source'));
      expect(preview.hitTestable(), findsOneWidget);
      final composer = tester.widget<TextField>(find.byType(TextField).last);
      expect(composer.focusNode!.hasFocus, isTrue);
      expect(composer.decoration!.focusedBorder, InputBorder.none);
      expect(composer.decoration!.enabledBorder, InputBorder.none);
      composer.controller!.text = 'Draft';
      await tester.pump();
      final bounds = tester.getRect(swipe);
      await tester.longPressAt(Offset(bounds.left + 5, bounds.center.dy));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byTooltip(config.$2.languageCode == 'ar' ? 'خيارات المحادثة' : 'Chat options'), findsNothing);
      expect(find.byKey(const ValueKey('selection-forward')).hitTestable(), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('selection-forward')), findsNothing);
      expect(preview, findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(preview, findsNothing);
      expect(composer.controller!.text, 'Draft');
      final restored = tester.getRect(swipe);
      await tester.longPressAt(Offset(restored.left + 5, restored.center.dy));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('selection-forward')));
      await tester.pumpAndSettle();
      final search = find.byKey(const ValueKey('forward-search'));
      expect(search.hitTestable(), findsOneWidget);
      await tester.enterText(search, 'Bob');
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, 'Bob').hitTestable(), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(search, findsNothing);
      expect(composer.controller!.text, 'Draft');
      expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async { alice.dispose(); bob.dispose(); theme.dispose(); updates.dispose(); });
    });
    }
  }
  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('Courier conversation remains usable in $brightness', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController controller;
      await tester.runAsync(() async {
        controller = await _createController(relayClient: _FakeRelayClient(), displayName: 'Owner');
      });
      addTearDown(controller.dispose);
      addTearDown(theme.dispose);
      addTearDown(updates.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: app.HomeScreen(controller: controller, updateService: updates,
          buildInfo: _createBuildInfo(), themeController: theme,
          palette: app.ConestPalette(brightness: brightness)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Saved messages').first);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Back'), findsWidgets);
      expect(find.byTooltip('Attach a file or image'), findsOneWidget);
      expect(find.byIcon(Icons.mic_none_outlined), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, 'Saved draft');
      await tester.pump();
      expect(find.byTooltip('Send'), findsOneWidget);
      expect(find.byType(TextField), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('Courier wide folder sidebar selects and edits folders', (tester) async {
    tester.view.physicalSize = const Size(1200, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = _ListTheme(ConestShell.courier);
    final updates = _createUpdateService();
    late MessengerController controller;
    late ChatFolder folder;
    await tester.runAsync(() async {
      controller = await _createController(relayClient: _FakeRelayClient(), displayName: 'Owner');
      folder = await controller.createChatFolder('Work');
    });
    addTearDown(controller.dispose);
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    await tester.pumpWidget(MaterialApp(home: app.HomeScreen(
      controller: controller, updateService: updates, buildInfo: _createBuildInfo(),
      themeController: theme, palette: app.ConestPalette(),
    )));
    await tester.pumpAndSettle();
    expect(find.text('Select a chat'), findsOneWidget);
    expect(find.byKey(const ValueKey('courier-folder-sidebar')), findsOneWidget);
    expect(find.widgetWithText(InputChip, 'Work'), findsNothing);
    final tab = find.byKey(ValueKey('courier-folder-${folder.id}'));
    await tester.tap(tab);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('courier-chat-list')), findsOneWidget);
    await tester.longPress(tab);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final rtl in [false, true]) {
    testWidgets('Courier swipes folders and respects search rtl=$rtl', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController controller;
      await tester.runAsync(() async {
        controller = await _createController(relayClient: _FakeRelayClient(), displayName: 'Owner');
        await controller.createChatFolder('Work');
      });
      addTearDown(controller.dispose);
      addTearDown(theme.dispose);
      addTearDown(updates.dispose);
      await tester.pumpWidget(MaterialApp(home: Directionality(
        textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
        child: app.HomeScreen(controller: controller, updateService: updates,
          buildInfo: _createBuildInfo(), themeController: theme, palette: app.ConestPalette()),
      )));
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('courier-chat-list'));
      expect(list, findsOneWidget);
      bool selected() => tester.widgetList<Semantics>(find.ancestor(of: find.text('Work'), matching: find.byType(Semantics))).any((widget) => widget.properties.selected == true);
      expect(selected(), isFalse);
      await tester.fling(list, Offset(rtl ? 250 : -250, 0), 1000);
      await tester.pumpAndSettle();
      expect(selected(), isTrue);
      await tester.fling(list, Offset(rtl ? -250 : 250, 0), 1000);
      await tester.pumpAndSettle();
      expect(selected(), isFalse);
      await tester.tap(find.byKey(const ValueKey('courier-open-search')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('courier-search')), 'work');
      await tester.pumpAndSettle();
      await tester.fling(list, Offset(rtl ? 250 : -250, 0), 1000);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('courier-search')), '');
      await tester.pumpAndSettle();
      expect(selected(), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  for (final action in ['Cancel', 'switch chat', 'Send anyway']) {
    testWidgets('forwarding group files respects metadata decision $action', (tester) async {
      final now = DateTime.utc(2026, 1, 1);
      final controller = _ForwardConsentController(GroupRecord(
        groupId: 'target', title: 'Target', ownerDeviceId: 'self',
        adminDeviceIds: const [], memberDeviceIds: const ['self', 'peer'],
        removedDeviceIds: const [], membershipVersion: 1, createdAt: now, updatedAt: now,
      ));
      final items = [
        for (final id in ['first', 'second', 'third'])
          ChatMessage(
            id: id, conversationId: 'source', senderDeviceId: 'sender',
            recipientDeviceId: 'group', body: '', outbound: false,
            state: DeliveryState.delivered,
            createdAt: id == 'first' ? now.add(const Duration(seconds: 1)) : now,
            groupFile: GroupFileManifest(
              fileName: '$id.pdf', mimeType: 'application/pdf', sizeBytes: 2,
              fileHash: '0' * 64, pieceHashes: ['0' * 64],
            ),
          ),
      ];
      var current = true;
      Set<String>? sent;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(
        builder: (context) => TextButton(
          onPressed: () => app.forwardSelectedMessages(
            context, controller, app.ConestPalette(), items,
            onComplete: (ids) => sent = ids,
            stillCurrent: () => current,
          ),
          child: const Text('Open picker'),
        ),
      ))));
      await tester.tap(find.text('Open picker'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Target'));
      await tester.pumpAndSettle();
      current = action != 'switch chat';
      await tester.tap(find.text(action == 'Cancel' ? 'Cancel' : 'Send anyway'));
      await tester.pumpAndSettle();
      final accepted = action == 'Send anyway';
      expect(controller.attempts, ['first', 'second', if (accepted) ...['second', 'third']]);
      expect(sent, {'first', if (accepted) ...{'second', 'third'}});
    });
  }

  testWidgets('forward picker uses phone space and clears search above a keyboard', (tester) async {
    tester.view.physicalSize = const Size(320, 570);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = _ForwardPickerController([]);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(
        builder: (context) => TextButton(
          onPressed: () => app.pickForwardDestinationForTesting(
            context, controller, app.ConestPalette(),
          ),
          child: const Text('Open picker'),
        ),
      )),
    ));
    await tester.tap(find.text('Open picker'));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.text('Preview'), findsOneWidget);
    final field = find.byKey(const ValueKey('forward-search'));
    await tester.enterText(field, 'Missing');
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Preview'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('forward-clear')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(field, findsNothing);
  });
  testWidgets('forward picker preserves Saved contact and group order', (tester) async {
    final now = DateTime.utc(2026, 1, 1);
    ContactRecord contact(String id, String alias) => ContactRecord(
      accountId: id, deviceId: id, alias: alias, displayName: alias, bio: '',
      relayCapable: false, publicKeyBase64: _bobInvite().publicKeyBase64,
      routeHints: const [], safetyNumber: '', trustedAt: now,
      pairingState: ContactPairingState.accepted);
    final saved = contact('self', 'Saved');
    final peer = contact('peer', 'Peer');
    final group = GroupRecord(groupId: 'group', title: 'Group', ownerDeviceId: 'self',
      adminDeviceIds: const [], memberDeviceIds: const ['self', 'peer'],
      removedDeviceIds: const [], membershipVersion: 1, createdAt: now, updatedAt: now);
    final controller = _ForwardPickerController([peer], rooms: [group], saved: saved);
    Object? selected;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) =>
      TextButton(onPressed: () async { selected = await app.pickForwardDestinationForTesting(context, controller, app.ConestPalette()); }, child: const Text('Open picker'))))));
    await tester.tap(find.text('Open picker'));
    await tester.pump(const Duration(seconds: 1));
    final savedY = tester.getTopLeft(find.byKey(const ValueKey('forward-to-saved'))).dy;
    final peerY = tester.getTopLeft(find.widgetWithText(ListTile, 'Peer')).dy;
    final groupY = tester.getTopLeft(find.widgetWithText(ListTile, 'Group')).dy;
    expect(savedY, lessThan(peerY));
    expect(peerY, lessThan(groupY));
    await tester.tap(find.widgetWithText(ListTile, 'Group'));
    await tester.pump(const Duration(seconds: 1));
    expect(selected, same(group));
    await tester.tap(find.text('Open picker'));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('forward-to-saved')));
    await tester.pump(const Duration(seconds: 1));
    expect(selected, same(saved));
  });
  testWidgets('forward picker keeps large contact lists lazy and searchable', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final now = DateTime.utc(2026, 1, 1);
    const n = 300;
    final contacts = [for (var i = 0; i < n; i++) ContactRecord(
      accountId: 'a$i', deviceId: 'd$i', alias: 'Peer ${i.toString().padLeft(3, '0')}',
      displayName: 'Peer $i', bio: '', relayCapable: false,
      publicKeyBase64: _bobInvite().publicKeyBase64, routeHints: const [],
      safetyNumber: '', trustedAt: now, pairingState: ContactPairingState.accepted,
    )];
    final controller = _ForwardPickerController(contacts);
    Object? selected;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) =>
      TextButton(onPressed: () async { selected = await app.pickForwardDestinationForTesting(context, controller, app.ConestPalette()); }, child: const Text('Open picker'))))));
    await tester.tap(find.text('Open picker'));
    await tester.pump(const Duration(seconds: 1));
    final dialog = find.byType(AlertDialog).last;
    final list = tester.widget<ListView>(find.descendant(of: dialog, matching: find.byType(ListView)));
    final delegate = list.childrenDelegate;
    expect(delegate, isA<SliverChildBuilderDelegate>());
    expect(find.descendant(of: dialog, matching: find.text('Peer 000')), findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.text('Peer 299')), findsNothing);
    final search = find.descendant(of: dialog, matching: find.byType(TextField));
    await tester.enterText(search, 'Peer 299');
    await tester.pump(const Duration(seconds: 1));
    final target = find.descendant(of: dialog, matching: find.widgetWithText(ListTile, 'Peer 299'));
    expect(target, findsOneWidget);
    await tester.tap(target);
    await tester.pump(const Duration(seconds: 1));
    expect((selected as ContactRecord).deviceId, 'd299');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
  });
  test('History digest selects newest rows before deduplicating IDs', () async {
    final vault = _MemoryVaultStore();
    final relay = _FakeRelayClient();
    var now = DateTime.utc(2026, 12, 1);
    final owner = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      nowProvider: () => now,
    );
    await owner.flushPendingChanges();
    owner.dispose();
    final me = vault._snapshot.identity!.deviceId;
    final rows = <ChatMessage>[];
    vault._snapshot = vault._snapshot.copyWith(
      conversations: [
        ConversationRecord(
          id: 'notes',
          peerDeviceId: me,
          kind: ConversationKind.direct,
          messages: rows,
        ),
      ],
    );
    final controller = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      createIdentity: false,
      nowProvider: () => now,
    );
    addTearDown(controller.dispose);
    ChatMessage row(String id, {DateTime? at, GroupFileManifest? file}) =>
        ChatMessage(
          id: id,
          conversationId: 'notes',
          senderDeviceId: me,
          recipientDeviceId: me,
          body: id,
          outbound: true,
          state: DeliveryState.delivered,
          createdAt: at ?? now,
          groupFile: file,
        );
    for (final n in [199, 200, 201]) {
      now = now.add(const Duration(seconds: 21));
      final ids = [for (var i = 1; i < n; i++) i.toString().padLeft(3, '0')];
      rows
        ..clear()
        ..addAll(ids.map(row))
        ..add(row(ids.last))
        ..add(row('z-deleted').copyWith(deleted: true))
        ..add(row('z-old', at: now.subtract(const Duration(days: 7))))
        ..add(
          row('z-poll').copyWith(
            poll: PollDefinition(
              id: 'poll',
              question: 'Choose',
              options: const ['A', 'B'],
              mode: PollChoiceMode.single,
              creatorDeviceId: me,
              createdAt: now,
            ),
          ),
        )
        ..add(
          row(
            'z-file',
            file: GroupFileManifest(
              fileName: 'a.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: 1,
              fileHash: 'a' * 64,
              pieceHashes: ['a' * 64],
            ),
          ),
        );
      // At 201 the duplicate newest row uses a slot before deduplication.
      expect(controller.chatDigestsForTesting(), {
        'saved': ChatDigest.of(ids.skip(n == 201 ? 1 : 0)),
      });
    }
  });

  test('History fallback keeps the first visible row for each key', () async {
    final now = DateTime.utc(2026, 12, 1);
    final vault = _MemoryVaultStore();
    final relay = _FakeRelayClient();
    final owner = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      nowProvider: () => now,
    );
    await owner.flushPendingChanges();
    owner.dispose();
    final me = vault._snapshot.identity!.deviceId;
    // Keep a mutable list, forcing the fallback even with a native library.
    final rows = <ChatMessage>[];
    vault._snapshot = vault._snapshot.copyWith(
      conversations: [
        ConversationRecord(
          id: 'notes',
          peerDeviceId: me,
          kind: ConversationKind.direct,
          messages: rows,
        ),
      ],
    );
    final controller = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      createIdentity: false,
      nowProvider: () => now,
    );
    addTearDown(controller.dispose);
    final sent = <ChatMessage>[];
    final limit = MessengerController.historyPageMessages;
    const ids = ['a', 'Z', '😀', '\ue000', 'Я', 'é', 'b', 'c'];
    final ordered = List.generate(1024, (i) => i);
    for (final sequence in [
      for (final n in [0, limit - 1, limit, limit + 1, limit + 2])
        ordered.take(n),
      ordered,
      ordered.reversed,
      [...ordered]..shuffle(Random(3361)),
    ]) {
      sent.clear();
      rows.clear();
      final first = <(DateTime, String), ChatMessage>{};
      for (final i in sequence) {
        final at = now.subtract(Duration(seconds: i ~/ ids.length));
        final id = ids[i % ids.length];
        final row = _HistoryPageMessage(me, id, at, sent);
        first[(at, id)] = row;
        rows.add(row);
        if (i % 3 == 0) rows.add(_HistoryPageMessage(me, id, at, sent));
      }
      final expected = first.values.toList()
        ..sort((a, b) {
          final time = b.createdAt.compareTo(a.createdAt);
          return time == 0 ? b.id.compareTo(a.id) : time;
        });
      expect(
        controller.historyPageSizeForTesting('saved', now),
        min(limit, expected.length),
      );
      expect(sent, expected.take(limit));
    }
  });

  test('History digest expires and widens on clock rewind', () async {
    final vault = _MemoryVaultStore();
    final relay = _FakeRelayClient();
    final start = DateTime.utc(2026, 12, 1);
    var now = start;
    final owner = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      nowProvider: () => now,
    );
    await owner.flushPendingChanges();
    owner.dispose();
    final me = vault._snapshot.identity!.deviceId;
    ChatMessage row(String id, DateTime at, {String? peer}) => ChatMessage(
      id: id,
      conversationId: peer ?? 'notes',
      senderDeviceId: me,
      recipientDeviceId: peer ?? me,
      body: id,
      outbound: true,
      state: DeliveryState.delivered,
      createdAt: at,
    );
    const window = Duration(days: 7);
    final floor = start.subtract(window);
    final edge = floor.add(const Duration(seconds: 20));
    final ids = [
      for (var i = 0; i < 200; i++) 'edge-${i.toString().padLeft(3, '0')}',
    ];
    final chat = ConversationRecord(
      id: 'notes',
      peerDeviceId: me,
      kind: ConversationKind.direct,
      messages: [
        for (var i = 0; i < 512; i++) row('old-$i', floor),
        for (final id in ids) row(id, edge),
        row('fresh', start),
      ],
    );
    final decoded = ConversationRecord.fromJson(chat.toJson());
    expect(decoded.hasDecodedDirectHistory, isTrue);
    const peer = 'd0';
    final expired = floor.subtract(const Duration(days: 1));
    final direct = ConversationRecord(
      id: peer,
      peerDeviceId: peer,
      kind: ConversationKind.direct,
      messages: [
        for (var i = 0; i < 510; i++) row('expired-$i', expired, peer: peer),
        row('restored', floor, peer: peer),
        row('current', start, peer: peer),
      ],
    );
    vault._snapshot = vault._snapshot.copyWith(
      contacts: [
        ContactRecord(
          accountId: 'account-$peer',
          deviceId: peer,
          alias: peer,
          displayName: peer,
          bio: '',
          relayCapable: false,
          publicKeyBase64: _bobInvite().publicKeyBase64,
          routeHints: const [],
          safetyNumber: '',
          trustedAt: start,
        ),
      ],
      conversations: [decoded, ConversationRecord.fromJson(direct.toJson())],
    );
    final controller = await _createController(
      relayClient: relay,
      displayName: 'Owner',
      vaultStore: vault,
      createIdentity: false,
      nowProvider: () => now,
    );
    addTearDown(controller.dispose);

    // Prime the real direct history page at exactly the first digest's
    // lower boundary. A one-row digest alone would never build an index.
    final scope = controller.identity!.connectivity.ownDeviceSync.legacyScope;
    final pageAt = floor.add(scope.windowFor(SyncCategory.messages)!);
    expect(controller.historyPageSizeForTesting(peer, pageAt), 1);
    // The freshest row and the highest 199 tied IDs fit the digest.
    final expected = {
      'saved': ChatDigest.of(['fresh', ...ids.skip(1)]),
      peer: ChatDigest.of(['current']),
    };
    final first = controller.chatDigestsForTesting();
    expect(first, expected);
    now = start.add(const Duration(seconds: 19));
    expect(controller.chatDigestsForTesting(), same(first));
    // The outer summary expires exactly as the tied rows reach the floor.
    now = start.add(const Duration(seconds: 20));
    expect(controller.chatDigestsForTesting(), {
      'saved': ChatDigest.of(['fresh']),
      peer: ChatDigest.of(['current']),
    });
    now = start.add(window);
    expect(controller.chatDigestsForTesting(), isEmpty);
    // The direct page omitted 'restored'. Reusing that narrower order on
    // rewind would now lose a row, even though Saved still fills its cap.
    now = start.subtract(const Duration(seconds: 21));
    final wider = controller.chatDigestsForTesting();
    expect(wider, {
      ...expected,
      peer: ChatDigest.of(['current', 'restored']),
    });
    expect(controller.chatDigestsForTesting(), same(wider));
  });

  for (final n in [12, 1000]) {
    test(
      'History digest uses bounded first-record lookups for $n chats',
      () async {
        final vault = _MemoryVaultStore();
        final relay = _FakeRelayClient();
        var now = DateTime.utc(2026, 1, 1);
        final owner = await _createController(
          relayClient: relay,
          displayName: 'Owner',
          vaultStore: vault,
          nowProvider: () => now,
        );
        await owner.flushPendingChanges();
        owner.dispose();
        final me = vault._snapshot.identity!.deviceId;
        final key = _bobInvite().publicKeyBase64;
        ContactRecord contact(String id) => ContactRecord(
          accountId: 'account-$id',
          deviceId: id,
          alias: id,
          displayName: id,
          bio: '',
          relayCapable: false,
          publicKeyBase64: key,
          routeHints: const [],
          safetyNumber: '',
          trustedAt: now,
        );
        final contacts = _ReadCountList([
          contact('denied').copyWith(pendingVerification: true),
          contact('denied'),
          contact('group:team'),
          contact('saved'),
          contact(me),
          contact('d0'),
          for (var i = 0; i < n; i++) contact('d$i'),
        ]);
        ConversationRecord chat(String id, String text, {bool group = false}) {
          ChatMessage row(String name, DateTime at, {bool deleted = false}) =>
              ChatMessage(
                id: name,
                conversationId: id,
                senderDeviceId: id,
                recipientDeviceId: me,
                body: name,
                outbound: false,
                state: DeliveryState.delivered,
                createdAt: at,
                deleted: deleted,
              );
          return ConversationRecord(
            id: id,
            peerDeviceId: id,
            kind: group ? ConversationKind.group : ConversationKind.direct,
            messages: [
              row('old', now.subtract(const Duration(days: 7))),
              row('deleted', now, deleted: true),
              row(text, now),
            ],
          );
        }

        final shuffled = [
          for (var i = 0; i < n; i++) chat('d$i', 'first$i'),
          chat('denied', 'denied'),
          chat('saved', 'fake-saved'),
          chat('group:team', 'fake-group'),
          chat('team', 'direct-team'),
          chat('team', 'group-row', group: true),
          chat(me, 'note'),
        ]..shuffle(Random(n));
        final conversations = _ReadCountList([
          ...shuffled,
          chat('team', 'other-group', group: true),
          for (var i = 0; i < 10; i++) chat('d$i', 'other$i'),
        ]);
        vault._snapshot = vault._snapshot.copyWith(
          contacts: contacts,
          conversations: conversations,
          groups: [
            GroupRecord(
              groupId: 'team',
              title: 'Team',
              ownerDeviceId: me,
              adminDeviceIds: const [],
              memberDeviceIds: const ['d0'],
              removedDeviceIds: const [],
              membershipVersion: 1,
              createdAt: now,
              updatedAt: now,
            ),
          ],
        );
        final controller = await _createController(
          relayClient: relay,
          displayName: 'Owner',
          vaultStore: vault,
          createIdentity: false,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);
        contacts.reads = conversations.reads = 0;
        final actual = controller.chatDigestsForTesting();
        final expected = {
          'saved': ChatDigest.of(['note']),
          'group:team': ChatDigest.of(['group-row']),
          me: ChatDigest.of(['note']),
          for (var i = 0; i < min(n, 250); i++)
            'd$i': ChatDigest.of(['first$i']),
        };
        expect(actual.keys, orderedEquals(expected.keys));
        expect(actual, expected);
        debugPrint(
          'digest $n contacts=${contacts.reads} conversations=${conversations.reads}',
        );
        expect(contacts.reads, lessThanOrEqualTo(2 * contacts.length));
        expect(conversations.reads, lessThanOrEqualTo(conversations.length));
        contacts.reads = conversations.reads = 0;
        expect(controller.chatDigestsForTesting(), same(actual));
        expect(contacts.reads + conversations.reads, 0);

        // A malformed direct record can collide with either Saved name.
        // Leave both slots empty after the original 256-entry selection.
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            ownDeviceSync: OwnDeviceSyncPrefs.legacy.withCategory(
              SyncCategory.saved,
              SyncAmount.off,
            ),
          ),
        );
        final withoutSaved = {
          'group:team': ChatDigest.of(['group-row']),
          for (var i = 0; i < min(n, 251); i++)
            'd$i': ChatDigest.of(['first$i']),
        };
        final filtered = controller.chatDigestsForTesting();
        expect(filtered, isNot(contains('saved')));
        expect(filtered, isNot(contains(me)));
        expect(filtered.keys, orderedEquals(withoutSaved.keys));
        expect(filtered, withoutSaved);
        now = now.add(const Duration(seconds: 21));
        final renewed = controller.chatDigestsForTesting();
        expect(renewed, isNot(same(filtered)));
        expect(renewed, withoutSaved);
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            ownDeviceSync: OwnDeviceSyncPrefs.legacy,
          ),
        );
        expect(controller.chatDigestsForTesting(), expected);
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            ownDeviceSync: OwnDeviceSyncPrefs.legacy.withCategory(
              SyncCategory.messages,
              SyncAmount.off,
            ),
          ),
        );
        // The messages preference covers both direct and group history.
        // Neither the group nor the colliding direct record may leak a
        // digest. Saved remains an independent choice.
        final savedOnly = controller.chatDigestsForTesting();
        expect(savedOnly, {'saved': ChatDigest.of(['note'])});
        expect(savedOnly, isNot(contains('group:team')));
        now = now.add(const Duration(seconds: 21));
        expect(controller.chatDigestsForTesting(), savedOnly);
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            ownDeviceSync: OwnDeviceSyncPrefs.legacy
                .withCategory(SyncCategory.messages, SyncAmount.off)
                .withCategory(SyncCategory.saved, SyncAmount.off),
          ),
        );
        expect(controller.chatDigestsForTesting(), isEmpty);
        await controller.updateGlobalConnectivity(
          controller.identity!.connectivity.copyWith(
            ownDeviceSync: OwnDeviceSyncPrefs.legacy,
          ),
        );
        expect(controller.chatDigestsForTesting(), expected);
        expect(
          controller.chatDigestsForTesting()['group:team'],
          ChatDigest.of(['group-row']),
        );
      },
    );
  }

  test('quiet route selection reads conversations once on a large list', () async {
    final vault = _MemoryVaultStore();
    final now = DateTime.utc(2026, 1, 1);
    final owner = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', vaultStore: vault, nowProvider: () => now);
    await owner.flushPendingChanges();
    owner.dispose();
    const n = 300;
    final contacts = [for (var i = 0; i < n; i++) ContactRecord(
      accountId: 'a$i', deviceId: 'd$i', alias: 'Peer $i',
      displayName: 'Peer $i', bio: '', relayCapable: false,
      publicKeyBase64: _bobInvite().publicKeyBase64, routeHints: const [],
      safetyNumber: '', trustedAt: now, pairingState: ContactPairingState.accepted,
    )];
    final conversations = _ReadCountList<ConversationRecord>([
      for (var i = 0; i < n; i++) ConversationRecord(
        id: 'c$i', kind: ConversationKind.direct, peerDeviceId: 'd$i',
        messages: [ChatMessage(id: 'm$i', conversationId: 'c$i',
          senderDeviceId: 'd$i', recipientDeviceId: vault._snapshot.identity!.deviceId,
          body: 'hello', outbound: false, state: DeliveryState.delivered,
          createdAt: now.subtract(Duration(minutes: i)))],
      ),
    ]);
    vault._snapshot = vault._snapshot.copyWith(contacts: contacts, conversations: conversations);
    final controller = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', createIdentity: false, vaultStore: vault,
        nowProvider: () => now, energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained));
    addTearDown(controller.dispose);
    conversations.reads = 0;
    expect(controller.quietRecheckCandidatesForTesting(), ['d0', 'd1', 'd2', 'd3', 'd4']);
    expect(conversations.reads, lessThan(n * 10));
  });
  test('quiet route selection preserves first conversations and group activity', () async {
    final vault = _MemoryVaultStore();
    final now = DateTime.utc(2026, 1, 1);
    final owner = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', vaultStore: vault, nowProvider: () => now);
    await owner.flushPendingChanges();
    owner.dispose();
    final self = vault._snapshot.identity!.deviceId;
    final contacts = [for (var i = 0; i < 10; i++) ContactRecord(
      accountId: 'a$i', deviceId: 'd$i', alias: 'Peer $i',
      displayName: 'Peer $i', bio: '', relayCapable: false,
      publicKeyBase64: _bobInvite().publicKeyBase64, routeHints: const [],
      safetyNumber: '', trustedAt: now,
      pairingState: i == 9 ? ContactPairingState.declined : ContactPairingState.accepted,
    )];
    ChatMessage message(String id, String peer, DateTime at, {String body = 'hi'}) =>
        ChatMessage(id: id, conversationId: peer, senderDeviceId: peer,
          recipientDeviceId: self, body: body, outbound: false,
          state: DeliveryState.delivered, createdAt: at);
    final conversations = [
      for (var i = 0; i < 10; i++) ConversationRecord(id: 'c$i',
        kind: ConversationKind.direct, peerDeviceId: 'd$i', messages: [
          message('m$i', 'd$i', now.subtract(Duration(minutes: i))),
          if (i == 5) message('blank', 'd5', now.add(const Duration(hours: 1)), body: ''),
        ]),
      ConversationRecord(id: 'duplicate', kind: ConversationKind.direct,
        peerDeviceId: 'd4', messages: [message('later', 'd4', now.add(const Duration(hours: 2)))]),
      ConversationRecord(id: 'g', kind: ConversationKind.group, peerDeviceId: 'g',
        messages: [message('group', 'd8', now.add(const Duration(minutes: 1)), body: '')]),
    ];
    final group = GroupRecord(groupId: 'g', title: 'Group', ownerDeviceId: self,
      adminDeviceIds: const [], memberDeviceIds: [self, 'd8'],
      removedDeviceIds: const [], membershipVersion: 1, createdAt: now, updatedAt: now);
    vault._snapshot = vault._snapshot.copyWith(contacts: contacts, conversations: conversations, groups: [group]);
    final controller = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', createIdentity: false, vaultStore: vault, nowProvider: () => now);
    addTearDown(controller.dispose);
    expect(controller.quietRecheckCandidatesForTesting(), ['d8', 'd0', 'd1', 'd2', 'd3']);
    final smallVault = _MemoryVaultStore();
    smallVault._snapshot = vault._snapshot.copyWith(contacts: contacts.take(5).toList());
    final small = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', createIdentity: false, vaultStore: smallVault, nowProvider: () => now);
    addTearDown(small.dispose);
    expect(small.quietRecheckCandidatesForTesting(), ['d0', 'd1', 'd2', 'd3', 'd4']);
  });
  test('connection map indexes only first visible reachability records', () async {
    final vault = _MemoryVaultStore();
    var now = DateTime.utc(2026, 1, 1);
    final owner = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', vaultStore: vault, nowProvider: () => now);
    await owner.flushPendingChanges();
    owner.dispose();
    const n = 300;
    final contacts = [for (var i = 0; i < n; i++) ContactRecord(
      accountId: 'a$i', deviceId: 'd$i', alias: 'Peer $i',
      displayName: 'Peer $i', bio: '', relayCapable: false,
      publicKeyBase64: _bobInvite().publicKeyBase64, routeHints: const [],
      safetyNumber: '', trustedAt: now,
    )];
    final records = _ReadCountList<ContactReachabilityRecord>([
      for (var i = 0; i < n; i++) ContactReachabilityRecord(
        deviceId: 'd$i',
        lastAnySignalAt: i == 2 ? null : now.subtract(Duration(minutes: i % 45)),
        lastTwoWaySuccessAt: i == 1 ? now : null,
        lastFailureAt: i == 2 || i == 3 ? now : null),
      const ContactReachabilityRecord(deviceId: 'd0'),
    ]);
    vault._snapshot = vault._snapshot.copyWith(contacts: contacts, reachabilityRecords: records);
    final controller = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', createIdentity: false, vaultStore: vault,
        nowProvider: () => now);
    addTearDown(controller.dispose);
    final expected = {for (final contact in contacts) contact.deviceId: controller.linkStatusFor(contact.deviceId)};
    records.reads = 0;
    final actual = controller.connectionMap.mine;
    expect(actual, expected);
    expect(actual['d0'], LinkStatus.inboundOnly);
    expect(actual['d1'], LinkStatus.twoWay);
    expect(actual['d2'], LinkStatus.failing);
    expect(actual['d3'], LinkStatus.inboundOnly);
    expect(records.reads, lessThanOrEqualTo(n + 1));
    now = now.add(const Duration(minutes: 31));
    expect(controller.connectionMap.mine['d0'], LinkStatus.unknown);
    final smallVault = _MemoryVaultStore();
    smallVault._snapshot = vault._snapshot.copyWith(
      contacts: contacts.take(5).toList(), reachabilityRecords: records);
    final small = await _createController(relayClient: _FakeRelayClient(),
        displayName: 'Owner', createIdentity: false, vaultStore: smallVault,
        nowProvider: () => now);
    addTearDown(small.dispose);
    final smallExpected = {for (final contact in contacts.take(5))
      contact.deviceId: small.linkStatusFor(contact.deviceId)};
    records.reads = 0;
    expect(small.connectionMap.mine, smallExpected);
    expect(records.reads, lessThanOrEqualTo(15));
  });
  test(
    'Chat list follows messages, read marks, filters and reachability',
    () async {
      final relay = _FakeRelayClient();
      var now = DateTime.now().toUtc();
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        nowProvider: () => now,
      );
      final bob = await _createController(
        relayClient: relay,
        displayName: 'Bob',
        nowProvider: () => now,
      );
      addTearDown(alice.dispose);
      addTearDown(bob.dispose);
      await _pairControllers(alice, bob);
      final id = bob.identity!.deviceId;
      expect(ChatListIndex(alice).summary(id).last, isNull);
      now = now.add(const Duration(seconds: 1));
      await bob.sendMessage(contact: bob.contacts.single, body: 'First note');
      await alice.pollNow();
      final first = ChatListIndex(alice);
      expect(first.summary(id).unread, 1);
      expect(first.summary(id).last?.body, 'First note');
      expect(first.summary(id, group: true).last, isNull);
      expect(first.reachability(id), alice.reachabilityStateFor(id));
      expect(first.reachability(id), isNot(ContactReachabilityState.unknown));
      await alice.markConversationRead(id);
      expect(ChatListIndex(alice).summary(id).unread, 0);
      now = now.add(const Duration(seconds: 1));
      await bob.sendMessage(contact: bob.contacts.single, body: 'Second note');
      await alice.pollNow();
      await alice.updateConversationPreferences(
        ConversationKind.direct,
        id,
        pinned: true,
        archived: true,
        muted: true,
      );
      final next = ChatListIndex(alice).summary(id, query: 'first');
      expect(next.last?.body, 'Second note');
      expect(next.match?.body, 'First note');
      expect(next.unread, alice.unreadCountFor(id));
      expect(next.archived, isTrue);
      expect(next.pinned, isTrue);
      expect(next.muted, isTrue);
      now = now.add(const Duration(days: 2));
      expect(
        ChatListIndex(alice).reachability(id),
        ContactReachabilityState.unknown,
      );
    },
  );

  test(
    'Chat list separates matching group and direct IDs and uses first records',
    () async {
      final vault = _MemoryVaultStore();
      final now = DateTime.utc(2026, 1, 1);
      ConversationRecord chat(ConversationKind kind, String draft) =>
          ConversationRecord(
            id: 'same',
            peerDeviceId: 'same',
            kind: kind,
            messages: const [],
            draft: draft,
          );
      vault._snapshot = vault._snapshot.copyWith(
        conversations: [
          chat(ConversationKind.group, 'group'),
          chat(ConversationKind.direct, 'direct'),
          chat(ConversationKind.group, 'ignored'),
          chat(ConversationKind.direct, 'ignored'),
        ],
        reachabilityRecords: [
          ContactReachabilityRecord(deviceId: 'same', lastAnySignalAt: now),
          const ContactReachabilityRecord(deviceId: 'same'),
        ],
      );
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        createIdentity: false,
        vaultStore: vault,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);
      final index = ChatListIndex(controller);
      expect(index.summary('same').draft, 'direct');
      expect(index.summary('same', group: true).draft, 'group');
      expect(index.reachability('same'), ContactReachabilityState.seenRecently);
    },
  );

  test(
    'Chat list reads direct history once and preserves legacy ties',
    () async {
      final vault = _MemoryVaultStore();
      final now = DateTime.utc(2026, 1, 1);
      ChatMessage row(
        int i,
        int offset, {
        bool deleted = false,
        String? body,
        bool outbound = false,
      }) => ChatMessage(
        id: 'm$i',
        conversationId: 'conversation',
        senderDeviceId: outbound ? 'me' : 'peer',
        recipientDeviceId: outbound ? 'peer' : 'me',
        body: body ?? 'note $i',
        outbound: outbound,
        state: DeliveryState.delivered,
        createdAt: now.add(Duration(seconds: offset)),
        deleted: deleted,
      );
      final rows = _ReadCountList([
        row(1, 2),
        row(2, 7, outbound: true),
        row(3, 3),
        row(6, -1),
      ]);
      final conversations = <ConversationRecord>[];
      vault._snapshot = vault._snapshot.copyWith(conversations: conversations);
      final controller = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Owner',
        createIdentity: false,
        vaultStore: vault,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);
      conversations.add(
        ConversationRecord(
          id: 'conversation',
          kind: ConversationKind.direct,
          peerDeviceId: 'peer',
          messages: rows,
          lastReadAt: now,
        ),
      );
      rows.items.addAll([row(4, 8, deleted: true), row(5, 9, body: '  ')]);
      final index = ChatListIndex(controller);
      rows.reads = 0;
      final initial = index.summary('peer');
      expect(initial.last?.id, 'm2');
      expect(initial.unread, 2);
      expect(rows.reads, lessThanOrEqualTo(rows.length));
      final panel = ChatTimeline(controller, 'peer');
      expect(panel.messages, controller.messagesFor('peer'));
      expect(panel.messages.where(panel.isUnread).map((m) => m.id), ['m1', 'm3']);
      expect(index.unreadLanLobbyCount, 0);
      conversations.add(ConversationRecord(
        id: 'lobby',
        kind: ConversationKind.lanLobby,
        peerDeviceId: 'lobby',
        messages: [row(12, 12)],
      ));
      expect(ChatListIndex(controller).unreadLanLobbyCount, 1);
      rows.reads = 0;
      expect(index.summary('peer', query: 'note 3').match?.id, 'm3');
      expect(rows.reads, lessThanOrEqualTo(rows.length));
      // Sorting equal latest timestamps is not stable. Match the actual
      // timeline including large tied runs in mixed arrival order.
      rows.items.addAll([
        for (var i = 7; i < 95; i++) row(i, i.isEven ? 7 : 4),
      ]);
      final expected = controller.lastMessageFor('peer');
      expect(index.summary('peer').last, same(expected));
      expect(index.lastDirectMessage('peer'), same(expected));
      expect(index.summary('peer').unread, controller.unreadCountFor('peer'));
      final timeline = controller.messagesFor('peer');
      final expectedMatch = timeline.reversed.where((m) => m.bodyPreview.contains('note')).first;
      final search = index.summary('peer', query: 'note');
      expect(search.last, same(timeline.last));
      expect(search.match, same(expectedMatch));
      expect(search.unread, controller.unreadCountFor('peer'));
      rows.items.add(row(95, 10));
      rows.reads = 0;
      expect(index.summary('peer').last?.id, 'm95');
      expect(rows.reads, lessThanOrEqualTo(rows.length));
      rows.items.removeWhere((m) => !m.deleted && m.body.trim().isNotEmpty);
      expect(index.summary('peer').last, isNull);
      expect(index.summary('peer').unread, 0);
    },
  );

  test('Chat timelines reuse only verified visible immutable order', () async {
    final vault = _MemoryVaultStore();
    final now = DateTime.utc(2026, 1, 1);
    final conversations = <ConversationRecord>[];
    vault._snapshot = vault._snapshot.copyWith(conversations: conversations);
    final owner = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Owner',
      createIdentity: false,
      vaultStore: vault,
      nowProvider: () => now,
    );
    addTearDown(owner.dispose);
    ChatMessage row(int i, {bool journal = false}) => ChatMessage(
      id: 'm$i',
      conversationId: 'chat',
      senderDeviceId: 'peer',
      recipientDeviceId: 'owner',
      body: 'note $i',
      outbound: false,
      state: DeliveryState.delivered,
      createdAt: now.subtract(Duration(seconds: 512 - i)),
      groupHistoryLamport: journal ? i : null,
      groupHistoryAuthorDeviceId: journal ? 'peer' : null,
      groupHistorySequence: journal ? i : null,
      groupHistoryEventId: journal ? 'e$i' : null,
    );
    for (final group in [false, true]) {
      ConversationRecord chat(List<ChatMessage> messages) => ConversationRecord(
        id: 'chat',
        peerDeviceId: 'chat',
        kind: group ? ConversationKind.group : ConversationKind.direct,
        lastReadAt: now.subtract(const Duration(seconds: 2)),
        messages: messages,
      );
      ChatTimeline panel() => ChatTimeline(owner, 'chat', group: group);
      void check(ConversationRecord record, {bool reuse = false}) {
        conversations
          ..clear()
          ..add(record);
        final expected = group
            ? owner.messagesForGroup('chat')
            : owner.messagesFor('chat');
        final unprimed = panel();
        expect(unprimed.messages, orderedEquals(expected));
        final summary = ChatListIndex(owner).summary('chat', group: group);
        final timeline = panel();
        expect(timeline.messages, orderedEquals(expected));
        final unread = expected.where(timeline.isUnread);
        expect(summary.unread, unread.length);
        expect(timeline.unreadCount, unread.length);
        expect(timeline.firstUnreadId, unread.firstOrNull?.id);
        expect(unprimed.firstUnreadId, timeline.firstUnreadId);
        expect(unprimed.unreadCount, timeline.unreadCount);
        expect(
          identical(timeline.messages, record.messages),
          reuse,
          reason: 'group=$group',
        );
        if (reuse) {
          expect(() => timeline.messages[0] = row(0), throwsUnsupportedError);
        }
      }

      ConversationRecord decoded(List<ChatMessage> messages) =>
          ConversationRecord.fromJson(chat(messages).toJson());
      final sorted = decoded([for (var i = 1; i <= 512; i++) row(i)]);
      check(sorted, reuse: true);
      expect(panel().unreadCount, 2);
      expect(panel().firstUnreadId, 'm511');
      check(sorted.copyWith(lastReadAt: now), reuse: true);
      expect(panel().unreadCount, 0);
      expect(panel().firstUnreadId, isNull);
      check(decoded([row(512), row(511), row(3)]));
      expect(panel().firstUnreadId, 'm511');
      final copy = group
          ? owner.messagesForGroup('chat')
          : owner.messagesFor('chat');
      expect(copy.map((message) => message.id), ['m3', 'm511', 'm512']);
      copy[0] = row(10);
      expect(panel().messages.first.id, 'm3');
      expect(() => panel().messages[0] = row(10), throwsUnsupportedError);
      check(decoded([row(1), row(511).copyWith(deleted: true), row(512)]));
      expect(panel().firstUnreadId, 'm512');
      check(decoded([row(1), row(2).copyWith(body: '   '), row(3)]));
      check(decoded([row(1), row(1).copyWith(body: 'duplicate'), row(3)]));
      if (group) {
        check(
          decoded([row(1, journal: true), row(2, journal: true)]),
          reuse: true,
        );
        check(decoded([row(1, journal: true), row(2)]));
      }
      final mutable = [row(1), row(2)];
      final external = chat(UnmodifiableListView(mutable));
      check(external);
      int badge() => group
          ? owner.unreadGroupCountFor('chat')
          : owner.unreadCountFor('chat');
      expect(badge(), 0);
      mutable[0] = row(512);
      expect(badge(), 1);
      mutable[0] = row(3);
      expect(badge(), 0);
      check(external);
      expect(panel().messages.last.id, 'm3');
    }
  });

  test('group previews follow order, mutations and profile replacement', () async {
    final now = DateTime.utc(2026, 1, 1);
    final relay = _FakeRelayClient();
    final vault = _MemoryVaultStore();
    final owner = await _createController(relayClient: relay, displayName: 'Owner', vaultStore: vault);
    await owner.flushPendingChanges();
    owner.dispose();
    final self = vault._snapshot.identity!.deviceId;
    ChatMessage row(int id, {bool ordered = false, bool deleted = false}) => ChatMessage(
      id: 'm$id', conversationId: 'group', senderDeviceId: 'peer', recipientDeviceId: 'group',
      body: 'message $id', outbound: false, state: DeliveryState.delivered,
      createdAt: now.add(Duration(seconds: id % 7)), deleted: deleted,
      groupHistoryLamport: ordered ? id : null,
      groupHistoryAuthorDeviceId: ordered ? 'peer' : null,
      groupHistorySequence: ordered ? id : null,
      groupHistoryEventId: ordered ? 'event$id' : null,
    );
    final rows = _ReadCountList<ChatMessage>([for (var i = 0; i < 80; i++) row(i)]);
    final group = GroupRecord(groupId: 'group', title: 'Group', ownerDeviceId: self,
      adminDeviceIds: const [], memberDeviceIds: const ['peer'], removedDeviceIds: const [],
      membershipVersion: 1, createdAt: now, updatedAt: now);
    final conversation = ConversationRecord(id: 'group', kind: ConversationKind.group,
      peerDeviceId: 'group', messages: rows);
    vault._snapshot = vault._snapshot.copyWith(groups: [group], conversations: [conversation]);
    final controller = await _createController(relayClient: relay, displayName: 'Owner', vaultStore: vault, createIdentity: false);
    addTearDown(controller.dispose);
    final activeSearch = ChatListSearch();
    void check({bool linear = false}) {
      final expected = controller.messagesForGroup('group').lastOrNull;
      final unread = controller.unreadGroupCountFor('group');
      rows.reads = 0;
      final actual = ChatListIndex(controller).summary('group', group: true);
      expect(actual.last, same(expected));
      expect(actual.unread, unread);
      if (linear) expect(rows.reads, lessThanOrEqualTo(rows.length));
      final timeline = controller.messagesForGroup('group');
      final panel = ChatTimeline(controller, 'group', group: true);
      expect(panel.messages, timeline);
      expect(panel.messages.where(panel.isUnread).length, unread);
      final matching = timeline.reversed.where((m) => m.bodyPreview.contains('message 1')).firstOrNull;
      final search = ChatListIndex(controller, search: activeSearch)
          .summary('group', group: true, query: 'message 1');
      expect(search.last, same(timeline.lastOrNull));
      expect(search.match, same(matching));
      expect(search.unread, unread);
    }
    check(linear: true);
    rows.items.shuffle(Random(7));
    check(linear: true);
    rows.items.add(row(100));
    rows.items.add(row(101, deleted: true)); // Tombstone is never unread.
    rows.items.add(row(102).copyWith(body: '   ')); // Hidden empty message.
    rows.items.add(row(103).copyWith(body: 'edited', editedAt: now));
    rows.items.add(row(104).copyWith(body: '', replyToMessageId: 'earlier'));
    check(linear: true);
    expect(ChatListIndex(controller).summary('group', group: true).unread, 83);
    final edit = rows.items.indexWhere((message) => message.id == 'm103');
    rows.items[edit] = rows.items[edit].copyWith(body: '');
    check(linear: true);
    expect(ChatListIndex(controller).summary('group', group: true).unread, 82);
    rows.items.setAll(0, [for (var i = 0; i < rows.length; i++) row(i, ordered: true)]);
    check(linear: true);
    rows.items.shuffle(Random(11));
    check(linear: true);
    rows.items[0] = row(200); // Mixed legacy/journal comparator keeps the full sort.
    check();
    rows.items
      ..clear()
      ..addAll([row(41), row(41).copyWith(body: 'equal-key copy'), row(1)]);
    check(); // Equal sort keys retain the actual timeline's tie behavior.
    await controller.markGroupReadThroughMessage('group', rows.items.first);
    check();
    final secondVault = _MemoryVaultStore();
    final secondOwner = await _createController(relayClient: _FakeRelayClient(), displayName: 'Other', vaultStore: secondVault);
    await secondOwner.flushPendingChanges();
    final secondId = secondOwner.identity!.deviceId;
    secondOwner.dispose();
    expect(secondId, isNot(self));
    final restored = ConversationRecord(
      id: 'group',
      kind: ConversationKind.group,
      peerDeviceId: 'group',
      lastReadAt: now.subtract(const Duration(seconds: 1)),
      messages: [row(999)],
    );
    secondVault._snapshot = secondVault._snapshot.copyWith(
      groups: [group.copyWith(ownerDeviceId: secondId)],
      conversations: [ConversationRecord.fromJson(restored.toJson())],
    );
    final other = await _createController(relayClient: _FakeRelayClient(), displayName: 'Other',
      vaultStore: secondVault, createIdentity: false);
    addTearDown(other.dispose);
    final wasEnabled = ActivityCounters.enabled;
    ActivityCounters.enabled = true;
    addTearDown(() => ActivityCounters.enabled = wasEnabled);
    int scans() =>
        ActivityCounters.instance.snapshot().rebuilds['groupChatSummary'] ?? 0;
    final before = scans();
    final initial = ChatListIndex(other).summary('group', group: true);
    expect(initial.last?.id, 'm999');
    expect(initial.unread, 1);
    expect(ChatListIndex(other).summary('group', group: true), initial);
    expect(scans() - before, 1);
    await other.markGroupReadThroughMessage('group', initial.last!);
    expect(ChatListIndex(other).summary('group', group: true).unread, 0);
    expect(scans() - before, 2);
    expect(ChatListIndex(controller).summary('group', group: true).last?.id, isNot('m999'));
    await controller.resetIdentity();
    expect(ChatListIndex(controller).summary('group', group: true).last, isNull);
    vault._snapshot = secondVault._snapshot;
    await controller.initialize();
    expect(ChatListIndex(controller).summary('group', group: true).last?.id, 'm999');
  });

  test('active search reuses unchanged results and respects edits and deletes', () async {
    final wasEnabled = ActivityCounters.enabled;
    ActivityCounters.enabled = true;
    addTearDown(() => ActivityCounters.enabled = wasEnabled);
    final owner = await _createController(
      relayClient: _FakeRelayClient(), displayName: 'Owner',
    );
    addTearDown(owner.dispose);
    final saved = owner.savedMessagesContact!;
    final id = saved.deviceId;
    await owner.sendMessage(contact: saved, body: 'river bank');
    await owner.sendMessage(contact: saved, body: 'river trail');
    final latest = ChatListIndex(owner).summary(id).last!;
    final active = ChatListSearch();
    ChatMessage? find(String query) =>
        ChatListIndex(owner, search: active).summary(id, query: query).match;
    int scans() =>
        ActivityCounters.instance.snapshot().rebuilds['chatSearchScan'] ?? 0;
    final start = scans();
    expect(find('riv'), same(latest));
    expect(find('river'), same(latest));
    expect(find('riv'), same(latest));
    expect(scans() - start, 1);
    expect(find('river b')?.body, 'river bank');
    expect(find('river ba')?.body, 'river bank');
    expect(find('missing'), isNull);
    expect(find('missing word'), isNull);
    expect(scans() - start, 3);
    await owner.editMessage(
      contact: saved, messageId: latest.id, body: 'missing word',
    );
    expect(find('missing word')?.id, latest.id);
    await owner.deleteMessage(contact: saved, messageId: latest.id);
    expect(find('missing word'), isNull);
    expect(find('river')?.body, 'river bank');
    await owner.resetIdentity();
    expect(find('river'), isNull);
  });

  test('immutable appends carry unread badges and unique chat maxima', () async {
    final wasEnabled = ActivityCounters.enabled;
    ActivityCounters.enabled = true;
    addTearDown(() => ActivityCounters.enabled = wasEnabled);
    int scans(String name) => ActivityCounters.instance.snapshot().rebuilds[name] ?? 0;
    var now = DateTime.utc(2026, 1, 1);
    final owner = await _createController(
      relayClient: _FakeRelayClient(),
      displayName: 'Owner',
      nowProvider: () => now,
    );
    addTearDown(owner.dispose);
    final saved = owner.savedMessagesContact!;
    final id = saved.deviceId;
    Future<void> post(String body, int second) async {
      now = DateTime.utc(2026, 1, 1, 0, 0, second);
      await owner.sendMessage(contact: saved, body: body);
    }

    await post('original', 1);
    final badges = scans('unreadBadgeScan');
    expect(owner.unreadCountFor(id), 0);
    await post('second', 2);
    expect(owner.unreadCountFor(id), 0);
    expect(scans('unreadBadgeScan') - badges, 1);
    final old = ChatListIndex(owner);
    expect(old.summary(id).last?.body, 'second');
    final before = scans('directChatSummary');
    await post('third', 3);
    expect(ChatListIndex(owner).summary(id).last?.body, 'third');
    expect(ChatTimeline(owner, id).firstUnreadId, isNull);
    await post('late', 0);
    expect(owner.lastMessageFor(id)?.body, 'third');
    expect(ChatTimeline(owner, id).messages.first.body, 'late');
    expect(scans('directChatSummary'), before);
    expect(old.summary(id).last?.body, 'second');
    await post('tied', 3);
    expect(owner.lastMessageFor(id), same(owner.messagesFor(id).last));
    expect(scans('directChatSummary'), before + 1);
    await owner.resetIdentity();
    final reset = ChatListIndex(owner).summary(id);
    expect(reset.unread, 0);
    expect(reset.last, isNull);
    expect(old.summary(id).last?.body, 'second');
  });

  test('correcting only a future read mark preserves decoded history reuse', () async {
    final wasEnabled = ActivityCounters.enabled;
    ActivityCounters.enabled = true;
    addTearDown(() => ActivityCounters.enabled = wasEnabled);
    final now = DateTime.utc(2026, 1, 1);
    final vault = _MemoryVaultStore();
    final source = ConversationRecord(
      id: 'chat',
      kind: ConversationKind.direct,
      peerDeviceId: 'peer',
      lastReadAt: now.add(const Duration(hours: 1)),
      messages: [
        ChatMessage(
          id: 'note', conversationId: 'chat', senderDeviceId: 'peer',
          recipientDeviceId: 'owner', body: 'still read', outbound: false,
          state: DeliveryState.delivered, createdAt: now,
        ),
      ],
    );
    vault._snapshot = vault._snapshot.copyWith(
      conversations: [ConversationRecord.fromJson(source.toJson())],
    );
    final owner = await _createController(
      relayClient: _FakeRelayClient(), displayName: 'Owner', createIdentity: false,
      vaultStore: vault, nowProvider: () => now,
    );
    addTearDown(owner.dispose);
    int scans() => ActivityCounters.instance.snapshot().rebuilds['directChatSummary'] ?? 0;
    final before = scans();
    expect(ChatListIndex(owner).summary('peer').unread, 0);
    expect(ChatListIndex(owner).summary('peer').last!.id, 'note');
    expect(scans() - before, 1);
  });

  test(
    'Decoded direct previews reuse only the exact restored conversation',
    () async {
      final wasEnabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = wasEnabled);
      int scans() =>
          ActivityCounters.instance.snapshot().rebuilds['directChatSummary'] ??
          0;
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final now = DateTime.utc(2026, 1, 1);
      var clock = now;
      final alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        nowProvider: () => clock,
      );
      await alice.sendMessage(
        contact: alice.savedMessagesContact!,
        body: 'original',
      );
      await alice.flushPendingChanges();
      final me = alice.identity!.deviceId;
      alice.dispose();
      final messages = List.generate(
        48,
        (i) => ChatMessage(
          id: 'note$i',
          conversationId: 'chat',
          senderDeviceId: 'peer',
          recipientDeviceId: me,
          body: 'note $i',
          outbound: false,
          state: DeliveryState.delivered,
          createdAt: now.subtract(Duration(seconds: i % 2)),
        ),
      );
      final source = ConversationRecord(
        id: 'chat',
        kind: ConversationKind.direct,
        peerDeviceId: 'peer',
        messages: messages,
        mutedUntil: now.add(const Duration(seconds: 5)),
        lastReadAt: now.subtract(const Duration(seconds: 3)),
      );
      final saved = vault._snapshot.copyWith(
        conversations: [source, ...vault._snapshot.conversations],
      );
      final decoded = VaultSnapshot.fromJson(saved.toJson());
      vault._snapshot = decoded;
      final controller = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        createIdentity: false,
        vaultStore: vault,
        nowProvider: () => clock,
      );
      addTearDown(controller.dispose);
      await controller.pollNow();
      final before = scans();
      final first = ChatListIndex(controller);
      final expected = controller.lastMessageFor('peer');
      expect(first.summary('peer').last, same(expected));
      expect(first.summary('peer').unread, 48);
      expect(first.summary('peer').muted, isTrue);
      clock = clock.add(const Duration(seconds: 10));
      final next = ChatListIndex(controller);
      expect(next.summary('peer').last, same(expected));
      expect(next.summary('peer').muted, isFalse);
      expect(next.summary('peer', query: 'note 3').match, isNotNull);
      expect(scans() - before, 1);
      final restored = decoded.conversations.first;
      expect(
        () => restored.messages[0] = messages.last,
        throwsUnsupportedError,
      );
      expect(() => restored.messages.clear(), throwsUnsupportedError);
      await controller.markConversationRead('peer');
      expect(ChatListIndex(controller).summary('peer').unread, 0);
      expect(first.summary('peer').unread, 48);
      expect(scans() - before, 2);
      final savedTarget = controller.savedMessagesContact!;
      final previous = first.summary(me).last!;
      final original = ChatTimeline(controller, me).messages;
      expect(original.single, same(previous));
      await controller.editMessage(
        contact: savedTarget,
        messageId: previous.id,
        body: 'edited',
      );
      expect(ChatListIndex(controller).summary(me).last?.body, 'edited');
      final edited = ChatTimeline(controller, me).messages;
      expect(edited.single.body, 'edited');
      expect(original.single.body, 'original');
      expect(() => edited[0] = previous, throwsUnsupportedError);
      await controller.deleteMessage(
        contact: savedTarget,
        messageId: previous.id,
      );
      expect(ChatListIndex(controller).summary(me).last, isNull);
      expect(ChatTimeline(controller, me).messages, isEmpty);
      await controller.sendMessage(contact: savedTarget, body: 'replacement');
      final afterSend = scans();
      expect(ChatListIndex(controller).lastDirectMessage(me)?.body, 'replacement');
      expect(ChatListIndex(controller).summary(me).last?.body, 'replacement');
      expect(ChatListIndex(controller).summary(me).unread, 0);
      expect(scans() - afterSend, 1);
      expect(first.summary(me).last?.body, 'original');
      expect(ChatTimeline(controller, me).messages.single.body, 'replacement');
      await controller.resetIdentity();
      expect(ChatListIndex(controller).summary('peer').last, isNull);
      expect(ChatListIndex(controller).summary(me).last, isNull);
      vault._snapshot = decoded;
      await controller.initialize();
      final restoredAgain = scans();
      expect(ChatListIndex(controller).summary('peer').last, same(expected));
      expect(scans() - restoredAgain, 1);
      expect(ChatListIndex(controller).summary(me).last?.body, 'original');
      expect(ChatTimeline(controller, me).messages.single.body, 'original');
    },
  );

  test(
    'Transfer badge follows first sessions, messages, Saved and dismissal',
    () async {
      final vault = _MemoryVaultStore();
      final now = DateTime.utc(2026, 1, 1);
      final relay = _FakeRelayClient();
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
      );
      await owner.flushPendingChanges();
      final me = owner.identity!.deviceId;
      owner.dispose();
      final sessions = _ReadCountList(<TransferSession>[]);
      final conversations = <ConversationRecord>[];
      vault._snapshot = vault._snapshot.copyWith(
        transferSessions: sessions,
        conversations: conversations,
      );
      final controller = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        createIdentity: false,
        vaultStore: vault,
      );
      addTearDown(controller.dispose);
      await controller.pollNow();

      AttachmentDescriptor attachment(String id) => AttachmentDescriptor(
        id: id,
        fileName: '$id.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 2,
        chunkSize: 2,
        chunkHashes: const [],
        encryptionKeyBase64: '',
        createdAt: now,
      );
      TransferSession session(String id, TransferState state) =>
          TransferSession(
            id: id,
            attachment: attachment(id),
            peerDeviceIds: const ['peer'],
            state: state,
            completedChunks: const [],
            createdAt: now,
            updatedAt: now,
          );
      ChatMessage row(String id, {bool delivered = false}) => ChatMessage(
        id: 'msg-$id',
        conversationId: 'chat',
        senderDeviceId: me,
        recipientDeviceId: 'peer',
        body: '',
        outbound: true,
        state: delivered ? DeliveryState.delivered : DeliveryState.pending,
        createdAt: now,
        attachment: attachment(id),
      );
      final saved = [row('saved'), row('collision', delivered: true)];
      final direct = _ReadCountList([
        for (final state in TransferState.values) row(state.name),
        row('collision'),
        row('duplicate'),
        row('duplicate', delivered: true),
        row('finished', delivered: true),
      ]);
      conversations.addAll([
        ConversationRecord(
          id: 'saved',
          kind: ConversationKind.direct,
          peerDeviceId: me,
          messages: UnmodifiableListView(saved),
        ),
        ConversationRecord(
          id: 'chat',
          kind: ConversationKind.direct,
          peerDeviceId: 'peer',
          messages: direct,
        ),
      ]);
      void compare() {
        final expected = controller.transferSnapshots
            .where((s) => s.phase.isActive || s.phase == TransferPhase.paused)
            .length;
        direct.reads = 0;
        expect(controller.transferBadgeCount, expected);
        expect(direct.reads, lessThanOrEqualTo(direct.length));
      }

      compare();
      expect(direct.reads, 0);
      sessions.items.addAll([
        for (final state in TransferState.values) session(state.name, state),
        for (final id in [
          'missing',
          'saved',
          'collision',
          'duplicate',
          'finished',
        ])
          session(id, TransferState.paused),
        session('duplicate', TransferState.completed),
        session('completed', TransferState.queued),
      ]);
      compare();
      expect(controller.transferBadgeCount, greaterThan(0));
      final initial = controller.transferBadgeCount;
      final visible = controller.transferSnapshots;
      expect(visible.any((s) => s.id == 'saved'), isFalse);
      expect(
        visible.singleWhere((s) => s.id == 'collision').phase,
        TransferPhase.completed,
      );
      expect(
        visible.singleWhere((s) => s.id == 'duplicate').phase,
        TransferPhase.paused,
      );
      final firstSaved = saved.last;
      saved[1] = row('collision');
      expect(controller.messageForAttachment('collision'), same(saved[1]));
      expect(
        controller.transferSnapshots
            .singleWhere((s) => s.id == 'collision')
            .phase,
        TransferPhase.paused,
      );
      saved[1] = firstSaved;
      direct[direct.length - 3] = row('duplicate', delivered: true);
      compare();
      expect(controller.transferBadgeCount, initial - 1);
      controller.clearCompletedTransfers();
      direct[direct.length - 3] = row('duplicate');
      compare();
      expect(controller.transferBadgeCount, initial - 1);
      sessions.clear();
      direct.items.clear();
      for (var i = 0; i < 2048; ++i) {
        direct.items.add(_CountAttachmentReads('text$i', 'peer', me));
      }
      for (var i = 0; i < 128; ++i) {
        direct.items.add(row('file$i'));
        sessions.items.add(session('file$i', TransferState.paused));
      }
      direct.items.addAll([row('collision'), row('file0', delivered: true)]);
      sessions.items.add(session('file0', TransferState.completed));
      sessions.reads = direct.reads = 0;
      final rows = controller.transferSnapshots;
      expect(rows.map((s) => s.id), [
        'file0',
        for (var i = 127; i > 0; --i) 'file$i',
      ]);
      expect(rows.first.phase, TransferPhase.paused);
      expect([direct.reads, sessions.reads], [direct.length, sessions.length]);
      direct[2048] = row('changed');
      expect(controller.messageForAttachment('file0'), same(direct.items.last));
      expect(controller.transferSnapshots.first.phase, TransferPhase.completed);
      expect(controller.transferSnapshots.last.id, 'changed');
      direct.items.removeLast();
      expect(controller.messageForAttachment('file0'), isNull);
      expect(controller.transferSnapshotFor('file0'), isNull);
      sessions.clear();
      compare();
      expect(direct.reads, 0);
    },
  );

  test(
    'Incoming offers reuse a long chat across appends and retries',
    () async {
      final relay = _FakeRelayClient();
      final vault = _MemoryVaultStore();
      final sender = await _createController(
        relayClient: relay,
        displayName: 'Sender',
      );
      addTearDown(sender.dispose);
      final owner = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        vaultStore: vault,
      );
      await _pairControllers(sender, owner);
      final me = owner.identity!.deviceId;
      final peer = sender.identity!;
      await owner.flushPendingChanges();
      owner.dispose();
      final history = List.generate(
        1024,
        (i) => _CountAttachmentReads('old$i', peer.deviceId, me),
      );
      vault._snapshot = vault._snapshot.copyWith(
        conversations: [
          ConversationRecord(
            id: 'chat',
            kind: ConversationKind.direct,
            peerDeviceId: peer.deviceId,
            messages: history,
          ),
        ],
      );
      final receiver = await _createController(
        relayClient: relay,
        displayName: 'Owner',
        createIdentity: false,
        vaultStore: vault,
      );
      addTearDown(receiver.dispose);
      await receiver.pollNow();
      final crypto = CryptoService(identityProvider: () => peer);
      final descriptor = AttachmentDescriptor(
        id: 'offer',
        fileName: 'test.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 3,
        chunkSize: 128 * 1024,
        chunkCount: 1,
        chunkHashes: const [],
        fileHashBase64: base64Encode(List<int>.filled(32, 7)),
        encryptionKeyBase64: base64Encode(List<int>.filled(32, 8)),
        noncePrefixBase64: base64Encode(List<int>.filled(16, 9)),
        createdAt: DateTime.now().toUtc(),
      );
      Future<void> offer(int i) async {
        final envelope = await crypto.encryptPayloadEnvelope(
          kind: 'attachment_offer',
          messageId: 'send$i',
          conversationId: crypto.conversationIdFor(me),
          senderAccountId: peer.accountId,
          senderDeviceId: peer.deviceId,
          recipientDeviceId: me,
          contact: sender.contacts.single,
          plaintext: jsonEncode({
            'descriptor': {...descriptor.toJson(), 'id': 'offer${i % 8}'},
            'parentMessageId': 'msg$i',
          }),
        );
        expect(await receiver.processEnvelopesForTesting([envelope]), 1);
      }

      await offer(0);
      expect(receiver.messageForAttachment('offer0')?.id, 'msg0');
      for (final row in history) {
        row.reads = 0;
      }
      for (var i = 1; i < 16; ++i) {
        await offer(i);
      }
      expect(receiver.messagesFor(peer.deviceId).length, history.length + 8);
      expect(receiver.transferSnapshots.map((s) => s.id), [
        for (var i = 7; i >= 0; --i) 'offer$i',
      ]);
      expect(
        receiver.transferBadgeCount,
        receiver.transferSnapshots
            .where((s) => s.phase.isActive || s.phase == TransferPhase.paused)
            .length,
      );
      expect(history.fold<int>(0, (n, row) => n + row.reads), 0);
      await receiver.deleteMessage(
        contact: receiver.contacts.single,
        messageId: 'msg0',
      );
      expect(receiver.messageForAttachment('offer0'), isNull);
      expect(receiver.messageForAttachment('offer1')?.id, 'msg1');
      await receiver.removeContact(peer.deviceId, notifyPeer: false);
      expect(receiver.messageForAttachment('offer1'), isNull);
      expect(receiver.transferSnapshots, isEmpty);
    },
  );

  test(
    'Transfer badge follows a live transfer through pause and clearing',
    () async {
      final relay = _FakeRelayClient();
      final sender = await _createController(
        relayClient: relay,
        displayName: 'Sender',
      );
      final receiver = await _createController(
        relayClient: relay,
        displayName: 'Receiver',
      );
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);
      await _pairControllers(sender, receiver);
      await sender.sendAttachment(
        contact: sender.contacts.single,
        bytes: Uint8List(1024),
        fileName: 'pause.bin',
      );
      final original = sender.transferSnapshots.single;
      expect(original.phase.isActive, isTrue);
      expect(sender.transferBadgeCount, 1);
      await sender.pauseAttachment(original.id);
      expect(sender.transferSnapshots.single.phase, TransferPhase.paused);
      expect(sender.transferBadgeCount, 1);
      await sender.cancelAndClearAllTransfers();
      expect(sender.transferSnapshots, isEmpty);
      expect(sender.transferBadgeCount, 0);
    },
  );

  const heartbeats = bool.fromEnvironment('CONTACT_HEARTBEATS');
  const profile = bool.fromEnvironment('CONTACT_SCALING');
  const detail = bool.fromEnvironment('CONTACT_DETAIL');
  const restore = bool.fromEnvironment('CONTACT_RESTORE');
  void registerFrame(int n, {required bool garrison}) {
    final shell = garrison ? 'Garrison' : 'Courier';
    testWidgets('$shell first frame limits contact scans n=$n', (tester) async {
      tester.view.physicalSize = Size(garrison ? 540 : 390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final theme = garrison
          ? _ListTheme(ConestShell.garrison)
          : app.ConestThemeController.memory();
      final updates = _createUpdateService();
      addTearDown(theme.dispose);
      addTearDown(updates.dispose);
      final now = DateTime.utc(2026, 1, 1);
      final relay = _FakeRelayClient();
      late _MemoryVaultStore vault;
      await tester.runAsync(() async {
        vault = _MemoryVaultStore();
        final owner = await _createController(
          relayClient: relay,
          displayName: 'Owner',
          vaultStore: vault,
          nowProvider: () => now,
        );
        await owner.flushPendingChanges();
        owner.dispose();
      });
      final contacts = _ReadCountList(
        List.generate(
          n,
          (i) => ContactRecord(
            accountId: 'a$i',
            deviceId: 'd$i',
            alias: 'Peer $i',
            displayName: 'Peer $i',
            bio: '',
            relayCapable: false,
            publicKeyBase64: _bobInvite().publicKeyBase64,
            routeHints: const [],
            safetyNumber: '',
            trustedAt: now,
          ),
        ),
      );
      final histories = List.generate(
        n,
        (i) => _ReadCountList(
          List.generate(
            detail ? 40 : 1,
            (j) => ChatMessage(
              id: j == 0 ? 'm$i' : 'm$i-$j',
              conversationId: 'c$i',
              senderDeviceId: 'd$i',
              recipientDeviceId: vault._snapshot.identity!.deviceId,
              body: j == 0 ? 'Preview $i' : 'Earlier $i-$j',
              outbound: false,
              state: DeliveryState.delivered,
              createdAt: now.subtract(Duration(seconds: i + j)),
            ),
          ),
        ),
      );
      final conversations = _ReadCountList(
        List.generate(
          n,
          (i) => ConversationRecord(
            id: 'c$i',
            kind: ConversationKind.direct,
            peerDeviceId: 'd$i',
            messages: histories[i],
          ),
        ),
      );
      int touched() => histories.where((log) => log.reads > 0).length;
      int messageReads() => histories.fold(0, (sum, log) => sum + log.reads);
      int builds() =>
          ActivityCounters.instance.snapshot().rebuilds['chatList'] ?? 0;
      int summaries() =>
          ActivityCounters.instance.snapshot().rebuilds['directChatSummary'] ??
          0;
      final wasEnabled = ActivityCounters.enabled;
      ActivityCounters.enabled = true;
      addTearDown(() => ActivityCounters.enabled = wasEnabled);
      void resetHistoryReads() {
        for (final log in histories) {
          log.reads = 0;
        }
      }

      final records = _ReadCountList([
        ...List.generate(
          n,
          (i) => ContactReachabilityRecord(
            deviceId: 'd$i',
            lastAnySignalAt: now,
            lastHeartbeatAttemptAt: heartbeats
                ? null
                : now.subtract(const Duration(seconds: 1)),
          ),
        ),
        if (!profile) ContactReachabilityRecord(deviceId: 'd${n - 1}'),
      ]);
      final groups = List.generate(
        garrison ? 24 : 0,
        (i) => GroupRecord(
          groupId: 'g$i',
          title: 'Team $i',
          ownerDeviceId: vault._snapshot.identity!.deviceId,
          adminDeviceIds: const [],
          memberDeviceIds: const ['d0'],
          removedDeviceIds: const [],
          membershipVersion: 1,
          createdAt: now,
          updatedAt: now,
        ),
      );
      for (final group in groups) {
        conversations.items.add(
          ConversationRecord(
            id: group.groupId,
            kind: ConversationKind.group,
            peerDeviceId: group.groupId,
            messages: [
              ChatMessage(
                id: 'msg-${group.groupId}',
                conversationId: group.groupId,
                senderDeviceId: 'd0',
                recipientDeviceId: group.groupId,
                body: 'Team message',
                outbound: false,
                state: DeliveryState.delivered,
                createdAt: now,
              ),
            ],
          ),
        );
      }
      final base = vault._snapshot.copyWith(
        groups: groups,
        contacts: profile ? contacts.items : contacts,
        conversations: conversations,
        reachabilityRecords: records,
      );
      final persisted = profile && restore ? base.toJson() : null;
      for (
        var trial = 0;
        trial < (profile ? (heartbeats ? 4 : 12) : 1);
        trial++
      ) {
        late MessengerController controller;
        final clock = Stopwatch()..start();
        vault._snapshot = persisted == null
            ? base
            : VaultSnapshot.fromJson(persisted);
        final decoding = clock.elapsedMicroseconds;
        clock.reset();
        await tester.runAsync(() async {
          controller = await _createController(
            relayClient: relay,
            displayName: 'Owner',
            vaultStore: vault,
            createIdentity: false,
            nowProvider: () => now,
          );
        });
        final init = clock.elapsedMicroseconds;
        expect(
          controller.statusMessage,
          isNot(startsWith('Vault unlock failed')),
        );
        // Count only the first HomeScreen build. A change to how the list
        // is stored may legitimately reduce these reads further.
        conversations.reads = records.reads = 0;
        resetHistoryReads();
        final before = builds();
        final initialSummaries = summaries();
        clock.reset();
        await tester.pumpWidget(
          MaterialApp(
            home: app.HomeScreen(
              controller: controller,
              updateService: updates,
              buildInfo: _createBuildInfo(),
              themeController: theme,
              palette: app.ConestPalette(),
            ),
          ),
        );
        final frame = clock.elapsedMicroseconds;
        final reads = conversations.reads;
        final statusReads = records.reads;
        final firstTouched = touched();
        final firstBuilds = builds() - before;
        final firstReads = messageReads();
        final firstSummaries = summaries() - initialSummaries;
        clock.reset();
        // Join the automatic startup poll so its deferred work cannot
        // inflate the next trial's controller initialization.
        await tester.runAsync(controller.pollNow);
        final poll = clock.elapsedMicroseconds;
        if (!profile) {
          records.reads = 0;
          await tester.runAsync(controller.pollNow);
          debugPrint('no-due poll reachability reads n=$n: ${records.reads}');
          expect(records.reads, greaterThanOrEqualTo(n));
          expect(records.reads, lessThanOrEqualTo(20 * n));
          expect(
            controller
                .reachabilityRecordFor('d${n - 1}')
                ?.lastHeartbeatAttemptAt,
            now.subtract(const Duration(seconds: 1)),
          );
        }
        if (profile) {
          debugPrint('sample $n $trial $init $frame $reads $statusReads $poll');
        }
        expect(find.text('Peer 0'), findsOneWidget);
        expect(find.text('Preview 0'), findsOneWidget);
        if ((detail && profile) || (!profile && garrison)) {
          await tester.runAsync(
            () => controller.deleteMessage(
              contact: contacts.first,
              messageId: 'm0',
            ),
          );
          resetHistoryReads();
          final prior = builds();
          final priorSummaries = summaries();
          clock.reset();
          await tester.pump();
          final update = clock.elapsedMicroseconds;
          final changed = touched();
          final later = builds() - prior;
          if (persisted != null) {
            debugPrint(
              'restored $shell $n $trial $decoding $init $frame $firstSummaries $update ${summaries() - priorSummaries}',
            );
          }
          debugPrint(
            'lists $shell $n $trial $init $frame $firstBuilds $firstTouched $firstReads $update $later $changed ${messageReads()}',
          );
          expect(find.text('Preview 0'), findsNothing);
          if (persisted != null) {
            for (var turn = 0; turn < 4; turn++) {
              controller.setStatus(null);
              final prior = summaries();
              clock.reset();
              await tester.pump();
              final elapsed = clock.elapsedMicroseconds;
              debugPrint(
                'notify $shell $n $trial $turn $elapsed ${summaries() - prior}',
              );
            }
          }
          if (!profile && garrison) {
            expect(firstTouched, lessThan(n ~/ 2));
            expect(changed, lessThan(n ~/ 2));
          }
        }
        if (!profile && garrison) {
          expect(controller.unreadGroupCountFor('g0'), 1);
          expect(ChatListIndex(controller).unreadGroupCount('g0'), 1);
          expect(statusReads, 0);
          // Keep the original frame benchmark above. Exercise the header
          // at a phone width with the larger text used in simple mode.
          tester.view.physicalSize = const Size(360, 740);
          tester.platformDispatcher.textScaleFactorTestValue = 1.15;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tester.pump();
          expect(find.text('Direct messages'), findsOneWidget);
          for (final icon in [
            Icons.center_focus_strong,
            Icons.qr_code_2,
            Icons.settings_outlined,
          ]) {
            expect(find.byIcon(icon).hitTestable(), findsOneWidget);
          }
          await tester.tap(find.byTooltip('Team 0'));
          await tester.pump();
          expect(find.text('Team 0'), findsOneWidget);
          expect(find.text('Preview 0'), findsNothing);
          await tester.tap(find.byTooltip('Direct messages'));
          await tester.pump();
          expect(find.text('Peer 0'), findsOneWidget);
          await tester.scrollUntilVisible(
            find.text('Peer ${n - 1}'),
            500,
            scrollable: find.byType(Scrollable).last,
          );
          expect(find.text('Preview ${n - 1}'), findsOneWidget);
        }
        if (!profile && !garrison) {
          await tester.pumpAndSettle();
          final list = find.byKey(const ValueKey('courier-chat-list'));
          final labels = l10nOf(tester.element(list));
          final beforeTyping = builds();
          final beforeSummaries = summaries();
          expect(find.text('Peer 40'), findsNothing);
          for (final (id, text) in [
            ('d40', 'Hidden draft'),
            (controller.identity!.deviceId, 'Saved draft'),
            ('d0', 'Visible draft'),
          ]) {
            unawaited(controller.setConversationDraft(
              ConversationKind.direct, id, text,
            ));
            await tester.pump();
          }
          expect(find.text(labels.chatDraftPreview('Saved draft')), findsOneWidget);
          expect(find.text(labels.chatDraftPreview('Visible draft')), findsOneWidget);
          expect(find.text('Preview 0'), findsNothing);
          expect(builds(), beforeTyping);
          expect(summaries(), beforeSummaries);
          await tester.scrollUntilVisible(
            find.text('Peer 40'),
            500,
            scrollable: find.descendant(of: list, matching: find.byType(Scrollable)).first,
          );
          expect(find.text(labels.chatDraftPreview('Hidden draft')), findsOneWidget);
          expect(find.text('Preview 40'), findsNothing);
          for (final id in ['d0', 'd40', controller.identity!.deviceId]) {
            unawaited(controller.setConversationDraft(ConversationKind.direct, id, ''));
          }
          await tester.pump();
          expect(find.text('Preview 40'), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        if (!profile && !garrison) {
          final signature = _ListTheme(ConestShell.signature);
          addTearDown(signature.dispose);
          contacts.reads = 0;
          await tester.pumpWidget(
            MaterialApp(
              home: app.HomeScreen(
                controller: controller,
                updateService: updates,
                buildInfo: _createBuildInfo(),
                themeController: signature,
                palette: app.ConestPalette(),
              ),
            ),
          );
          expect(contacts.reads, lessThanOrEqualTo(12 * n));
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('d0')),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          expect(find.text('Peer 0'), findsOneWidget);
          expect(find.text('Preview 0'), findsOneWidget);
          await tester.runAsync(
            () => controller.deleteMessage(
              contact: contacts.first,
              messageId: 'm0',
            ),
          );
          await tester.pump();
          expect(find.text('Peer 0'), findsOneWidget);
          expect(find.text('Preview 0'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
        }
        await tester.runAsync(() async {
          controller.dispose();
          await vault.closeGroupHistory();
        });
        await tester.pump(const Duration(milliseconds: 100));
        if (!profile) {
          expect(reads, lessThanOrEqualTo(12 * n));
          expect(statusReads, lessThanOrEqualTo(4 * n));
        }
      }
    });
  }

  for (final n
      in profile
          ? [
              10,
              100,
              500,
              if (!heartbeats) ...[1000, 2000],
            ]
          : [100]) {
    registerFrame(n, garrison: false);
    registerFrame(n, garrison: true);
  }
}

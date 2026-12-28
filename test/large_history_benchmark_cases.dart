part of 'messenger_controller_test.dart';

// Group selection can open a journal from a widget callback. Its file I/O
// and worker replies need the same real async zone as vault teardown.
class _WidgetHistoryVault extends _MemoryVaultStore {
  final _io = Zone.current;

  @override
  Future<GroupHistoryJournal> openGroupHistory(String groupId) =>
      _io.run(() => super.openGroupHistory(groupId));
}

// Synthetic in-memory records only. M61_STARTUP adds an unprimed launch
// and first navigation. M61_CACHE_FILES creates sparse synthetic files in
// the temporary test folder, including one truncated entry for counts > 1.
// Run with --dart-define=M61_ENABLE=true --name "M61 synthetic history" and optionally
// --dart-define=M61_CONTACTS=1000 --dart-define=M61_MESSAGES=100000.
// The 10000 / 1000000 scenario is opt-in and may require substantial RAM.
void _registerLargeHistoryBenchmark() {
  const contactsCount = int.fromEnvironment('M61_CONTACTS', defaultValue: 100);
  const startup = bool.fromEnvironment('M61_STARTUP');
  const files = int.fromEnvironment('M61_CACHE_FILES');
  const attachmentBytes = 1 << 20;
  const decoded = bool.fromEnvironment('M61_DECODED', defaultValue: true);
  const messagesCount = int.fromEnvironment(
    'M61_MESSAGES',
    defaultValue: 10000,
  );
  testWidgets(
    'M61 synthetic history repeated list work',
    (tester) async {
      assert(contactsCount > 0 && messagesCount >= contactsCount);
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final now = DateTime.utc(2026, 1, 1);
      final cacheRoot = Directory.systemTemp.createTempSync('m61_benchmark_');
      addTearDown(() {
        if (cacheRoot.existsSync()) cacheRoot.deleteSync(recursive: true);
      });
      final relay = _FakeRelayClient();
      final theme = _ListTheme(ConestShell.courier);
      final updates = _createUpdateService();
      late MessengerController controller;
      late _ReadCountList<ConversationRecord> chats;
      late _ReadCountList<ContactRecord> peers;
      final setup = Stopwatch()..start();
      final launch = Stopwatch();
      final adapter = startup ? _LateStartupAdapter() : null;
      await tester.runAsync(() async {
        // The vault's journal close future must share the real async zone
        // with its teardown, including when restoring large histories.
        final vault = _WidgetHistoryVault();
        final owner = await _createController(
          relayClient: relay,
          displayName: 'Benchmark',
          vaultStore: vault,
          attachmentRootProvider: () async => cacheRoot,
        );
        await owner.flushPendingChanges();
        owner.dispose();
        final self = vault._snapshot.identity!.deviceId;
        final contacts = List.generate(
          contactsCount,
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
            pairingState: ContactPairingState.accepted,
          ),
        );
        final groupCount = (contactsCount ~/ 10).clamp(1, 1000);
        final groups = List.generate(
          groupCount,
          (i) => GroupRecord(
            groupId: 'g$i',
            title: 'Group $i',
            ownerDeviceId: self,
            adminDeviceIds: const [],
            memberDeviceIds: ['d${i % contactsCount}'],
            removedDeviceIds: const [],
            membershipVersion: 1,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final histories = List.generate(
          contactsCount + groupCount,
          (_) => <ChatMessage>[],
        );
        final cache = <AttachmentCacheReference>[];
        for (var i = 0; i < messagesCount; i++) {
          final slot = i % histories.length;
          final isGroup = slot >= contactsCount;
          final id = isGroup ? 'g${slot - contactsCount}' : 'd$slot';
          final file = i % 20 == 0
              ? AttachmentDescriptor(
                  id: 'file$i',
                  fileName: 'file$i.bin',
                  fileHashBase64: startup ? 'synthetic-$i' : '',
                  mimeType: 'application/octet-stream',
                  sizeBytes: attachmentBytes,
                  chunkSize: 65536,
                  chunkHashes: const [],
                  encryptionKeyBase64: '',
                  createdAt: now,
                )
              : null;
          if (file != null) {
            cache.add(
              AttachmentCacheReference(
                attachmentId: file.id,
                fileHashBase64: 'synthetic-$i',
                lastAccessedAt: now,
                keepOffline: startup,
              ),
            );
          }
          histories[slot].add(
            ChatMessage(
              id: 'm$i',
              conversationId: id,
              senderDeviceId: isGroup
                  ? 'd${(slot - contactsCount) % contactsCount}'
                  : id,
              recipientDeviceId: isGroup ? id : self,
              body: 'Synthetic message $i',
              outbound: false,
              state: DeliveryState.delivered,
              createdAt: now.add(Duration(seconds: i)),
              attachment: file,
            ),
          );
        }
        final conversations = <ConversationRecord>[];
        for (var i = 0; i < histories.length; i++) {
          final direct = i < contactsCount;
          final id = direct ? 'd$i' : 'g${i - contactsCount}';
          final conversation = ConversationRecord(
            id: id,
            kind: direct ? ConversationKind.direct : ConversationKind.group,
            peerDeviceId: id,
            messages: histories[i],
          );
          conversations.add(
            decoded
                ? ConversationRecord.fromJson(conversation.toJson())
                : conversation,
          );
          if (decoded) histories[i] = <ChatMessage>[];
        }
        if (decoded) {
          expect(conversations.first.hasDecodedDirectHistory, isTrue);
        }
        vault._snapshot = vault._snapshot.copyWith(
          contacts: peers = _ReadCountList(contacts),
          groups: groups,
          conversations: chats = _ReadCountList(conversations),
          attachmentCacheReferences: cache,
        );
        if (startup) {
          expect(files, inInclusiveRange(0, cache.length));
          final folder = await Directory(p.join(cacheRoot.path, 'cache')).create(recursive: true);
          for (final record in cache.reversed.take(files)) {
            final key = attachmentStorageKey('sha256:${record.fileHashBase64}');
            final file = await File(p.join(folder.path, key)).open(mode: FileMode.write);
            try {
              final truncated = files > 1 && identical(record, cache[cache.length - files]);
              await file.truncate(truncated ? attachmentBytes - 1 : attachmentBytes);
            } finally {
              await file.close();
            }
          }
        }
        launch.start();
        controller = await _createController(
          interactiveStartup: startup,
          transportRegistryFactory: adapter == null
              ? null
              : (_) async => TransportRegistry([adapter]),
          relayClient: relay,
          displayName: 'Benchmark',
          vaultStore: vault,
          createIdentity: false,
          attachmentRootProvider: () async => cacheRoot,
        );
        launch.stop();
      });
      setup.stop();

      expect(controller.contacts, hasLength(contactsCount));
      expect(
        controller.visibleGroups,
        hasLength((contactsCount ~/ 10).clamp(1, 1000)),
      );
      if (startup) {
        final previous = ActivityCounters.enabled;
        ActivityCounters.enabled = true;
        addTearDown(() => ActivityCounters.enabled = previous);
        int summaries() =>
            ActivityCounters.instance.snapshot().rebuilds['directChatSummary'] ?? 0;
        var scanned = summaries();
        void checkpoint(String phase) {
          debugPrint('M61 $phase conversation_reads=${chats.reads} contact_reads=${peers.reads} previews=${summaries() - scanned}');
          chats.reads = peers.reads = 0;
          scanned = summaries();
        }

        chats.reads = peers.reads = 0;
        final draw = Stopwatch()..start();
        await tester.pumpWidget(MaterialApp(
          home: app.HomeScreen(
            controller: controller, updateService: updates, buildInfo: _createBuildInfo(),
            themeController: theme, palette: app.ConestPalette(),
          ),
        ));
        draw.stop();
        expect(chats.reads, lessThanOrEqualTo(chats.length));
        checkpoint('draw');
        final groups = (contactsCount ~/ 10).clamp(1, 1000);
        final latest = (messagesCount - 1) % (contactsCount + groups);
        final id = latest < contactsCount ? 'd$latest' : 'g${latest - contactsCount}';
        final row = find.byKey(ValueKey('courier-chat-$id'));
        expect(row, findsOneWidget);
        final open = Stopwatch()..start();
        await tester.tap(row);
        await tester.pump();
        open.stop();
        // Navigation must not resolve the chat again for each unread row.
        expect(chats.reads, lessThanOrEqualTo(12 * chats.length));
        if (decoded) expect(summaries(), scanned);
        checkpoint('open');
        expect(find.byKey(ValueKey('reply-swipe-m${messagesCount - 1}')), findsOneWidget);
        for (var i = 0; i < files; i++) {
          final id = 'file${((messagesCount - 1) ~/ 20 - i) * 20}';
          expect(
            controller.attachmentAvailableLocally(id),
            files == 1 || i != files - 1,
            reason: 'cache availability for $id',
          );
        }
        debugPrint('M61 fresh contacts=$contactsCount groups=$groups messages=$messagesCount cache_files=$files restored_us=${launch.elapsedMicroseconds} list_us=${draw.elapsedMicroseconds} navigation_us=${open.elapsedMicroseconds}');
        await tester.pump();
        checkpoint('update');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          controller.dispose();
          adapter!.resume.complete();
          theme.dispose();
          updates.dispose();
        });
        await tester.pump(const Duration(seconds: 2));
        return;
      }
      final check = ChatListIndex(controller);
      expect(check.summary('d0').last?.senderDeviceId, 'd0');
      expect(check.summary('g0', group: true).last?.senderDeviceId, 'd0');
      final dataTimes = <int>[];
      final groupTimes = <int>[];
      for (var pass = 0; pass < 3; pass++) {
        final timer = Stopwatch()..start();
        final index = ChatListIndex(controller);
        for (var i = 0; i < contactsCount; i++) {
          index.summary('d$i');
        }
        final groupTimer = Stopwatch()..start();
        for (var i = 0; i < (contactsCount ~/ 10).clamp(1, 1000); i++) {
          index.summary('g$i', group: true);
        }
        groupTimer.stop();
        groupTimes.add(groupTimer.elapsedMicroseconds);
        timer.stop();
        dataTimes.add(timer.elapsedMicroseconds);
      }
      final frameTimes = <int>[];
      for (var pass = 0; pass < 3; pass++) {
        final timer = Stopwatch()..start();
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
        timer.stop();
        frameTimes.add(timer.elapsedMicroseconds);
      }
      debugPrint(
        'M61 decoded=$decoded contacts=$contactsCount groups=${(contactsCount ~/ 10).clamp(1, 1000)} messages=$messagesCount cache_metadata=${(messagesCount + 19) ~/ 20} file_bytes=0 setup_us=${setup.elapsedMicroseconds} summary_pass_us=$dataTimes group_summary_us=$groupTimes pump_pass_us=$frameTimes',
      );
      expect(find.byKey(const ValueKey('courier-chat-list')), findsOneWidget);
      final search = find.byKey(const ValueKey('courier-search'));
      final searchTimer = Stopwatch()..start();
      await tester.enterText(search, 'Group 0');
      await tester.pump();
      expect(find.byKey(const ValueKey('courier-chat-g0')), findsOneWidget);
      final groupSearchUs = searchTimer.elapsedMicroseconds;
      searchTimer.reset();
      await tester.enterText(search, 'Peer 0');
      await tester.pump();
      expect(find.byKey(const ValueKey('courier-chat-d0')), findsOneWidget);
      final peerSearchUs = searchTimer.elapsedMicroseconds;
      final cleanup = Stopwatch()..start();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        controller.dispose();
        theme.dispose();
        updates.dispose();
      });
      cleanup.stop();
      debugPrint('M61 search_group_us=$groupSearchUs search_peer_us=$peerSearchUs cleanup_us=${cleanup.elapsedMicroseconds}');
    },
    skip: !const bool.fromEnvironment('M61_ENABLE'),
  );
}

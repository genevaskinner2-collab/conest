part of 'messenger_controller_test.dart';

void _registerCourierFolders() {
  const desktop = TargetPlatformVariant({
    TargetPlatform.linux,
    TargetPlatform.windows,
  });
  final list = find.byKey(const ValueKey('courier-chat-list'));
  final search = find.byKey(const ValueKey('courier-search'));
  final rail = find.byKey(const ValueKey('courier-folder-sidebar'));

  Future<MessengerController> showHome(
    WidgetTester tester, {
    bool wide = false,
    bool rtl = false,
    UpdateChannel channel = UpdateChannel.canary,
    bool sources = false,
    int count = 2,
  }) async {
    tester.view.physicalSize = wide
        ? const Size(1200, 620)
        : const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final relay = _FakeRelayClient();
    final theme = _ListTheme(ConestShell.courier);
    final updates = _createUpdateService();
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    late MessengerController alice, bob;
    await tester.runAsync(() async {
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        matrixCarrierEnabled: sources,
        matrixNativeApi: sources
            ? (FakeMatrixNative(FakeMatrixHub())
                ..rooms = [
                  {'roomId': '!club:x', 'name': 'Book club', 'unread': 2},
                ])
            : null,
      );
      bob = await _createController(relayClient: relay, displayName: 'Bob');
      await _pairControllers(alice, bob);
      await alice.sendMessage(contact: alice.contacts.first, body: 'Hello Bob');
      if (sources) {
        await alice.matrixClient!.signInWithPassword(
          homeserver: 'https://x',
          user: 'alice',
          password: 'p',
        );
      }
      for (var i = 1; i <= count; i++) {
        await alice.createChatFolder(
          'Team $i',
          conversationIds: i.isEven ? [alice.contacts.first.deviceId] : [],
        );
      }
    });
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Directionality(
          textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
          child: app.HomeScreen(
            controller: alice,
            updateService: updates,
            buildInfo: ConestBuildInfo(
              appName: 'Conest',
              packageName: 'test',
              version: '1',
              buildNumber: '1',
              channel: channel,
              isDebugBuild: false,
            ),
            themeController: theme,
            palette: app.ConestPalette(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return alice;
  }

  Finder tab(String name, {bool wide = false}) => find.descendant(
    of: wide ? rail : find.byKey(const ValueKey('courier-source-tabs')),
    matching: find.text(name),
  );

  void expectActive(WidgetTester tester, String name, {bool wide = false}) {
    final label = tab(name, wide: wide);
    expect(label.hitTestable(), findsOneWidget);
    final wrappers = find.ancestor(of: label, matching: find.byType(Semantics));
    expect(
      tester
          .widgetList<Semantics>(wrappers)
          .any((widget) => widget.properties.selected == true),
      isTrue,
      reason: name,
    );
  }

  Future<void> cycle(WidgetTester tester, {bool reverse = false}) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (reverse) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    if (reverse) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  for (final wide in [false, true]) {
    testWidgets(
      'Courier drawer uses one page frame and back action wide=$wide',
      (tester) async {
        final controller = await showHome(tester, wide: wide);
        final destination = find.byKey(const ValueKey('courier-destination'));
        for (final icon in [
          Icons.contacts_outlined,
          Icons.settings_outlined,
          Icons.group_add_outlined,
        ]) {
          await tester.tap(find.byIcon(Icons.menu).first);
          await tester.pumpAndSettle();
          final row = find.descendant(
            of: find.byType(Drawer),
            matching: find.byIcon(icon),
          );
          await tester.scrollUntilVisible(
            row,
            140,
            scrollable: find
                .descendant(
                  of: find.byType(Drawer),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          await tester.pumpAndSettle();
          await tester.tap(row);
          await tester.pumpAndSettle();
          expect(destination, findsOneWidget);
          final page = find.descendant(
            of: destination,
            matching: find.byType(Scaffold),
          );
          expect(page, findsOneWidget);
          final bounds = tester.getRect(page);
          expect(
            bounds.width,
            wide ? (icon == Icons.settings_outlined ? 944 : 576) : 390,
          );
          expect(bounds.center.dx, wide ? 600 : 195);
          expect(
            find.descendant(of: page, matching: find.byType(AppBar)),
            findsOneWidget,
          );
          expect(find.byType(AlertDialog), findsNothing);
          if (icon == Icons.group_add_outlined) {
            final id = controller.contacts.first.deviceId;
            final member = find.byKey(ValueKey('group-member-$id'));
            final search = find.byKey(const ValueKey('group-member-search'));
            final title = find
                .descendant(of: page, matching: find.byType(TextField))
                .first;
            final editor = find.descendant(
              of: title,
              matching: find.byType(EditableText),
            );
            expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
            await tester.enterText(title, 'Lunch');
            await tester.tap(member);
            await tester.pumpAndSettle();
            expect(find.text('1 / 15'), findsOneWidget);
            await tester.tap(find.byKey(ValueKey('group-role-$id')));
            await tester.pumpAndSettle();
            final l = l10nOf(tester.element(page));
            await tester.tap(
              find.widgetWithText(
                CheckedPopupMenuItem<GroupMemberRole>,
                l.roleModerator,
              ),
            );
            await tester.pumpAndSettle();
            await tester.enterText(search, 'no match');
            await tester.pumpAndSettle();
            expect(member, findsNothing);
            await tester.enterText(search, 'BOB');
            await tester.pumpAndSettle();
            expect(member, findsOneWidget);
            expect(find.byTooltip(l.roleModerator), findsOneWidget);
            if (wide) {
              tester.view.physicalSize = const Size(390, 844);
              await tester.pumpAndSettle();
              expect(tester.getSize(page).width, 390);
              expect(find.text('Lunch'), findsOneWidget);
              expect(find.byTooltip(l.roleModerator), findsOneWidget);
            }
          }
          await tester.tap(
            find.descendant(of: page, matching: find.byType(BackButton)),
          );
          await tester.pumpAndSettle();
          expect(destination, findsNothing);
          expect(list, findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Courier folder drawer opens a lazy searchable contact list', (
    tester,
  ) async {
    await showHome(tester);
    final l = l10nOf(tester.element(list));
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.byTooltip(l.uiMyInviteF80A7A), findsOneWidget);
    await tester.tap(find.text(l.uiContactsB0DD61));
    await tester.pumpAndSettle();
    final contacts = find.byKey(const ValueKey('courier-contact-list'));
    expect(
      tester.widget<ListView>(contacts).childrenDelegate,
      isA<SliverChildBuilderDelegate>(),
    );
    await tester.enterText(find.byType(TextField), 'absent');
    await tester.pumpAndSettle();
    expect(find.text(l.uiNoContactsFound816015), findsOneWidget);
    await tester.tap(find.byTooltip(l.uiClearSearch67300D));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bob'));
    await tester.pumpAndSettle();
    expect(find.text('Hello Bob'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Courier folder system back leaves phone search first', (
    tester,
  ) async {
    await showHome(tester);
    await tester.tap(find.byKey(const ValueKey('courier-open-search')));
    await tester.pumpAndSettle();
    await tester.enterText(search, 'no match');
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(find.text('Bob'), findsOneWidget);
    expectActive(tester, 'All chats');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Courier folder phone tools fit with large text', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await showHome(tester, sources: true);
    tester.view.physicalSize = const Size(320, 740);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const ValueKey('courier-open-search')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Courier folder phone search replaces the title in place', (
    tester,
  ) async {
    await showHome(tester);
    final top = tester.getTopLeft(list).dy;
    expect(find.byType(FloatingActionButton), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('courier-open-search')));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(list).dy, top);
    expect(find.byIcon(Icons.menu), findsNothing);
    expect(find.text('Conest'), findsNothing);
    await tester.tap(find.byIcon(Icons.arrow_back).first);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(find.byIcon(Icons.menu), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Courier folder desktop actions share one toolbar', (
    tester,
  ) async {
    await showHome(tester, wide: true);
    expect(find.byType(FloatingActionButton), findsNothing);
    final compose = find.byTooltip(l10nOf(tester.element(list)).uiNewMessage1ED2E7);
    final y = tester.getCenter(search).dy;
    expect(tester.getCenter(find.byIcon(Icons.menu)).dy, closeTo(y, 1));
    expect(tester.getCenter(compose).dy, closeTo(y, 1));
    await tester.tap(compose);
    await tester.pumpAndSettle();
    expect(find.text('New group'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: desktop);

  for (final rtl in [false, true]) {
    testWidgets(
      'Courier folder swipes follow visible tabs in both directions rtl=$rtl',
      (tester) async {
        await showHome(tester, rtl: rtl, sources: true);
        final step = Offset(rtl ? 134 : -134, 0);
        Future<void> drag(Offset delta) async {
          await tester.timedDrag(
            list,
            delta,
            const Duration(milliseconds: 1000),
          );
          await tester.pumpAndSettle();
        }

        expectActive(tester, 'All chats');
        await drag(step);
        expectActive(tester, 'Conest');
        expect(find.text('Book club'), findsNothing);
        await drag(step);
        expectActive(tester, 'Matrix');
        expect(find.text('Book club'), findsOneWidget);
        await drag(step);
        expectActive(tester, 'Team 1');
        expect(find.text('Bob'), findsNothing);
        await drag(step);
        expectActive(tester, 'Team 2');
        expect(find.text('Bob'), findsOneWidget);
        await drag(step);
        expectActive(tester, 'Team 2');
        await tester.fling(list, -step, 1000);
        await tester.pumpAndSettle();
        expectActive(tester, 'Team 1');
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Courier folder gesture leaves row actions and search alone', (
    tester,
  ) async {
    final controller = await showHome(tester);
    final row = find.byKey(
      ValueKey('courier-chat-${controller.contacts.first.deviceId}'),
    );
    final wasEnabled = ActivityCounters.enabled;
    ActivityCounters.enabled = true;
    addTearDown(() => ActivityCounters.enabled = wasEnabled);
    int builds() =>
        ActivityCounters.instance.snapshot().rebuilds['chatList'] ?? 0;
    final before = builds();
    await tester.drag(row, const Offset(-26, 0));
    await tester.drag(row, const Offset(-10, -70));
    final gesture = await tester.startGesture(tester.getCenter(row));
    await gesture.moveBy(const Offset(-130, 0));
    await tester.pump();
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(builds(), before);
    expectActive(tester, 'All chats');
    await tester.drag(row, const Offset(-130, 0));
    await tester.pumpAndSettle();
    expect(builds() - before, 1);
    expectActive(tester, 'Team 1');
    await tester.tap(tab('All chats'));
    await tester.pumpAndSettle();
    await tester.longPress(row);
    await tester.pumpAndSettle();
    expect(find.text('Add to folder'), findsOneWidget);
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expectActive(tester, 'All chats');
    await tester.tap(find.byKey(const ValueKey('courier-open-search')));
    await tester.pumpAndSettle();
    await tester.fling(list, const Offset(-180, 0), 1000);
    await tester.pumpAndSettle();
    expectActive(tester, 'All chats');
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Courier folder shortcuts reveal the rail and preserve composer and search',
    (tester) async {
      final controller = await showHome(tester, wide: true, count: 15);
      await cycle(tester, reverse: true);
      expectActive(tester, 'Team 15', wide: true);
      await cycle(tester);
      expectActive(tester, 'All chats', wide: true);
      await tester.tap(find.text('Bob').first);
      await tester.pumpAndSettle();
      final field = find.byType(TextField).last;
      await tester.enterText(field, 'My draft');
      final composer = tester.widget<TextField>(field);
      composer.controller!.selection = const TextSelection(
        baseOffset: 1,
        extentOffset: 4,
      );
      final value = composer.controller!.value;
      await tester.pump();
      await cycle(tester);
      expectActive(tester, 'Team 1', wide: true);
      expect(
        find.descendant(of: list, matching: find.text('Bob')),
        findsNothing,
      );
      expect(composer.focusNode!.hasFocus, isTrue);
      expect(composer.controller!.value, value);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(composer.controller!.selection.isCollapsed, isTrue);
      expect(composer.focusNode!.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(composer.focusNode!.hasFocus, isFalse);
      expectActive(tester, 'Team 1', wide: true);
      await tester.enterText(search, 'Bob');
      final sidebar = tester.widget<TextField>(search);
      sidebar.controller!.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 2,
      );
      final query = sidebar.controller!.value;
      await cycle(tester);
      expectActive(tester, 'Team 1', wide: true);
      expect(sidebar.focusNode!.hasFocus, isTrue);
      expect(sidebar.controller!.value, query);
      await tester.runAsync(controller.flushPendingChanges);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: desktop,
  );

  testWidgets(
    'Courier folder shortcuts respect dialogs, menus and message selection',
    (tester) async {
      await showHome(tester, wide: true);
      await tester.longPress(tab('Team 1', wide: true));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await cycle(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expectActive(tester, 'All chats', wide: true);
      await tester.tap(find.text('Bob'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('Add to folder'), findsOneWidget);
      await cycle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expectActive(tester, 'All chats', wide: true);
      await tester.tap(find.text('Bob'));
      await tester.pumpAndSettle();
      final rect = tester.getRect(find.text('Hello Bob').last);
      await tester.longPressAt(Offset(rect.left - 100, rect.center.dy));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
      await cycle(tester);
      expectActive(tester, 'All chats', wide: true);
      expect(find.byKey(const ValueKey('selection-forward')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await cycle(tester);
      expectActive(tester, 'Team 1', wide: true);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: desktop,
  );

  testWidgets(
    'Courier folder removal and minimal mode restore the full chat list',
    (tester) async {
      final controller = await showHome(tester);
      await tester.tap(tab('Team 1'));
      await tester.pumpAndSettle();
      expect(find.text('Bob'), findsNothing);
      await tester.runAsync(
        () => controller.deleteChatFolder(controller.chatFolders.first.id),
      );
      await tester.pumpAndSettle();
      expectActive(tester, 'All chats');
      expect(find.text('Bob'), findsOneWidget);
      await tester.tap(tab('Team 2'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => controller.setUserMode(UserMode.minimal));
      await tester.pumpAndSettle();
      expect(tab('Team 2'), findsNothing);
      expect(find.text('Bob'), findsOneWidget);
      await tester.runAsync(() => controller.setUserMode(UserMode.advanced));
      await tester.pumpAndSettle();
      expectActive(tester, 'All chats');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final channel in [UpdateChannel.stable, UpdateChannel.nightly]) {
    testWidgets('Courier folder keyboard navigation on ${channel.name}', (
      tester,
    ) async {
      await showHome(tester, wide: true, channel: channel);
      await tester.tap(find.text('Bob'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(TextField).last);
      await cycle(tester);
      expectActive(
        tester,
        channel == UpdateChannel.nightly ? 'Team 1' : 'All chats',
        wide: true,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: desktop);
  }

  testWidgets('Courier folder shortcuts stay out of archive and drawer', (
    tester,
  ) async {
    final controller = await showHome(tester, wide: true);
    await tester.runAsync(
      () => controller.updateConversationPreferences(
        ConversationKind.direct,
        controller.contacts.first.deviceId,
        archived: true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Archived chats'));
    await tester.pumpAndSettle();
    await cycle(tester);
    expectActive(tester, 'All chats', wide: true);
    expect(find.text('Bob'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.menu).first);
    await tester.pumpAndSettle();
    expect(find.byType(Drawer), findsOneWidget);
    await cycle(tester);
    await tester.tapAt(Offset(tester.getRect(list).right - 10, 230));
    await tester.pumpAndSettle();
    expectActive(tester, 'All chats', wide: true);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: desktop);

  testWidgets('Courier folder short flings still work on stable', (
    tester,
  ) async {
    await showHome(tester, channel: UpdateChannel.stable);
    await tester.timedDrag(
      list,
      const Offset(-130, 0),
      const Duration(seconds: 1),
    );
    await tester.pumpAndSettle();
    expectActive(tester, 'All chats');
    await tester.timedDrag(
      list,
      const Offset(-32, 0),
      const Duration(milliseconds: 60),
    );
    await tester.pumpAndSettle();
    expectActive(tester, 'Team 1');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Courier folder drag cannot cross a profile switch', (
    tester,
  ) async {
    await showHome(tester);
    final gesture = await tester.startGesture(tester.getCenter(list));
    await gesture.moveBy(const Offset(-130, 0));
    await tester.pump();
    await showHome(tester);
    await gesture.up();
    await tester.pumpAndSettle();
    expectActive(tester, 'All chats');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> startFolder(WidgetTester tester, String title) async {
    await tester.longPress(find.text(title));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add to folder'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
  }

  for (final group in [false, true]) {
    testWidgets(
      'Courier first folder includes the selected chat group=$group',
      (tester) async {
        final owner = await showHome(tester, count: 0);
        final team = await tester.runAsync(
          () => owner.createGroup(title: 'Book group', members: owner.contacts),
        );
        final id = group ? team!.groupId : owner.contacts.first.deviceId;
        final kind = group ? ConversationKind.group : ConversationKind.direct;
        final title = group ? 'Book group' : 'Bob';
        unawaited(owner.setConversationDraft(kind, id, 'Unsent text'));
        await tester.runAsync(owner.flushPendingChanges);
        await tester.pumpAndSettle();
        await startFolder(tester, title);
        await tester.enterText(find.byType(TextField), 'Cancelled');
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(owner.chatFolders, isEmpty);
        await startFolder(tester, title);
        await tester.enterText(find.byType(TextField), '  Weekend  ');
        if (group) {
          await tester.testTextInput.receiveAction(TextInputAction.done);
        } else {
          await tester.tap(find.text('Create'));
        }
        await tester.pumpAndSettle();
        expect(owner.chatFolders.single.name, 'Weekend');
        expect(owner.chatFolders.single.conversationIds, [id]);
        expect(owner.conversationDraft(kind, id), 'Unsent text');
        expectActive(tester, 'Weekend');
        expect(find.text(title), findsOneWidget);
        expect(find.text(group ? 'Bob' : 'Book group'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final stage in ['menu', 'name']) {
    testWidgets('Courier first folder ignores an old profile at $stage', (
      tester,
    ) async {
      final owner = await showHome(tester, count: 0);
      if (stage == 'menu') {
        await tester.longPress(find.text('Bob'));
        await tester.pumpAndSettle();
      } else {
        await startFolder(tester, 'Bob');
        await tester.enterText(find.byType(TextField), 'Weekend');
      }
      final replacement = await showHome(tester, count: 0);
      await tester.tap(find.text(stage == 'menu' ? 'Add to folder' : 'Create'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(owner.chatFolders, isEmpty);
      expect(replacement.chatFolders, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Courier first folder ignores a removed chat', (tester) async {
    final owner = await showHome(tester, count: 0);
    await startFolder(tester, 'Bob');
    await tester.enterText(find.byType(TextField), 'Weekend');
    await tester.runAsync(
      () =>
          owner.removeContact(owner.contacts.first.deviceId, notifyPeer: false),
    );
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(owner.chatFolders, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Courier folder picker preserves intervening edits and skips unchanged folders',
    (tester) async {
      final owner = await showHome(tester);
      final group = await tester.runAsync(
        () => owner.createGroup(title: 'Book group', members: owner.contacts),
      );
      await tester.pumpAndSettle();
      final work = owner.chatFolders.first;
      final untouched = owner.chatFolders.last;
      await startFolder(tester, 'Bob');
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Team 1'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () =>
            owner.updateChatFolder(work.id, conversationIds: [group!.groupId]),
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(owner.chatFolders.first.conversationIds, [
        group!.groupId,
        owner.contacts.first.deviceId,
      ]);
      expect(owner.chatFolders.last, same(untouched));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

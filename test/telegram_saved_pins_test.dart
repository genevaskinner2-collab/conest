import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine({Object? pinned = false, int chat = 1, int user = 1})
    : super(loggedIn: true) {
    addChat(
      chat,
      'Notes',
      userId: user,
      messages: [
        {
          ...FakeTdEngine.message(
            id: 71,
            chatId: chat,
            sender: 1,
            text: 'My note',
            outgoing: true,
          ),
          'is_pinned': ?pinned,
        },
      ],
    );
  }

  bool allow = true;
  bool fail = false;
  Completer<void>? gate;
  final changes = <Map<String, Object?>>[];

  void update(bool pinned) {
    history[1]!.single['is_pinned'] = pinned;
    emit({
      '@type': 'updateMessageIsPinned',
      'chat_id': 1,
      'message_id': 71,
      'is_pinned': pinned,
    });
  }

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final type = request['@type'];
    if (type == 'getMessage' || type == 'getMessageProperties') {
      requests.add(request);
      await gate?.future;
      if (type == 'getMessage') return {...history[1]!.single};
      return {'@type': 'messageProperties', 'can_be_pinned': allow};
    }
    if (type != 'pinChatMessage' && type != 'unpinChatMessage') {
      return super.send(request, timeout: timeout);
    }
    requests.add(request);
    changes.add(request);
    if (fail) return {'@type': 'error'};
    update(type == 'pinChatMessage');
    return {'@type': 'ok'};
  }
}

class _Service extends Fake implements TelegramService {
  _Service(this.client);
  @override
  final TelegramClient client;
  @override
  final bridge = TelegramBridgeSettings();
  @override
  bool get bridgeAvailable => false;
  @override
  bool ownsClient(TelegramClient value) =>
      identical(client, value) && client.bridgeLogin != null;
  @override
  void addListener(VoidCallback listener) => client.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => client.removeListener(listener);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client) : telegram = _Service(client);
  @override
  final _Service telegram;
  @override
  Null get identity => null;
}

void main() {
  group('M30 saved pins', () {
    late _Engine engine;
    late TelegramClient client;
    final toggle = find.byKey(const ValueKey('telegram-pin-saved'));
    final badge = find.byKey(const ValueKey('telegram-pinned-71'));
    final message = find.byKey(const ValueKey('telegram-message-71'));

    Future<void> start(_Engine td) async {
      engine = td;
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseKey: 'fixture',
        databaseDirectory: 'unused',
        filesDirectory: 'unused',
      );
      addTearDown(client.dispose);
      await client.start();
    }

    Future<void> show(
      WidgetTester tester,
      _Engine td, {
      bool canary = true,
    }) async {
      await start(td);
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(
            controller: _Owner(client),
            chatId: engine.chats.keys.single,
            canaryFeatures: canary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(message, findsOneWidget);
    }

    Future<void> menu(WidgetTester tester) async {
      // Repeated presses on the letters select text after the first menu.
      await tester.longPressAt(tester.getTopLeft(message) + const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
    }

    for (final pinned in [false, true]) {
      testWidgets('a restored note switches pinned=$pinned privately', (
        tester,
      ) async {
        await show(tester, _Engine(pinned: pinned));
        expect(badge, pinned ? findsOneWidget : findsNothing);
        final before = engine.requests.length;
        await menu(tester);
        expect(tester.widget<SwitchListTile>(toggle).value, pinned);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(badge, pinned ? findsNothing : findsOneWidget);
        expect(engine.requests.skip(before), [
          {
            '@type': pinned ? 'getMessage' : 'getMessageProperties',
            'chat_id': 1,
            'message_id': 71,
          },
          {
            '@type': pinned ? 'unpinChatMessage' : 'pinChatMessage',
            'chat_id': 1,
            'message_id': 71,
            if (!pinned) 'only_for_self': true,
            if (!pinned) 'disable_notification': true,
          },
        ]);
        await menu(tester);
        expect(tester.widget<SwitchListTile>(toggle).value, !pinned);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(engine.changes, hasLength(1));
      });
    }

    testWidgets('a cancelled or outdated switch never changes the new pin', (
      tester,
    ) async {
      await show(tester, _Engine());
      await menu(tester);
      final before = engine.requests.length;
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await menu(tester);
      engine.update(true);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(badge, findsOneWidget);
      expect(engine.requests.skip(before), isEmpty);
      expect(engine.changes, isEmpty);
    });

    for (final pinned in [false, true]) {
      for (final change in [
        'denied',
        'peer update',
        'logout',
        'edit',
        'covered',
      ]) {
        test('pinned=$pinned stops during $change', () async {
          await start(_Engine(pinned: pinned));
          await Future<void>.delayed(Duration.zero);
          await client.openChat(1);
          final row = client.visibleMessage(1, 71)!;
          final gate = engine.gate = Completer<void>();
          var visible = true;
          final pending = client.changeSavedPin(
            row,
            stillCurrent: () => visible,
          );
          try {
            expect(
              engine.requests.last['@type'],
              pinned ? 'getMessage' : 'getMessageProperties',
            );
            await expectLater(
              client.delete(1, 71, forEveryone: false),
              throwsStateError,
            );
            switch (change) {
              case 'denied':
                engine.allow = false;
                engine.history[1]![0] = {
                  ...engine.history[1]!.single,
                  'chat_id': 2,
                };
              case 'peer update':
                engine.update(!pinned);
              case 'logout':
                engine.emit({
                  '@type': 'updateAuthorizationState',
                  'authorization_state': {
                    '@type': 'authorizationStateWaitPhoneNumber',
                  },
                });
              case 'edit':
                engine.emit({
                  '@type': 'updateMessageEdited',
                  'chat_id': 1,
                  'message_id': 71,
                  'edit_date': 1790000055,
                });
              case 'covered':
                visible = false;
            }
            await Future<void>.delayed(Duration.zero);
          } finally {
            gate.complete();
          }
          await expectLater(pending, throwsStateError);
          expect(engine.changes, isEmpty);
        });
      }

      test(
        'pinned=$pinned requires an update and supports explicit retry',
        () async {
          await start(_Engine(pinned: pinned)..fail = true);
          await Future<void>.delayed(Duration.zero);
          await client.openChat(1);
          final row = client.visibleMessage(1, 71)!;
          Future<void> run() =>
              client.changeSavedPin(row, stillCurrent: () => true);
          await expectLater(run(), throwsStateError);
          expect(client.visibleMessage(1, 71)!.isPinned, pinned);
          expect(engine.changes, hasLength(1));
          engine.fail = false;
          await run();
          await Future<void>.delayed(Duration.zero);
          expect(client.visibleMessage(1, 71)!.isPinned, !pinned);
          await expectLater(run(), throwsStateError);
          expect(engine.changes, hasLength(2));
        },
      );
    }

    for (final mode in ['peer', 'wrong id', 'missing', 'malformed', 'stable']) {
      testWidgets('no saved action for $mode', (tester) async {
        final td = switch (mode) {
          'peer' => _Engine(chat: 2, user: 2),
          'wrong id' => _Engine(chat: 10),
          'missing' => _Engine(pinned: null),
          'malformed' => _Engine(pinned: 'true'),
          _ => _Engine(pinned: true),
        };
        await show(tester, td, canary: mode != 'stable');
        await menu(tester);
        expect(toggle, findsNothing);
        expect(badge, findsNothing);
        expect(engine.changes, isEmpty);
      });
    }
  });
}

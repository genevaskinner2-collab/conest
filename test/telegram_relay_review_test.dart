import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_client_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Owner extends Fake implements MessengerController {
  _Owner(this.telegram);
  @override
  final TelegramService telegram;
  @override
  IdentityRecord? get identity => null;
  @override
  void addListener(VoidCallback listener) => telegram.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      telegram.removeListener(listener);
}

void main() {
  late TelegramService service;
  late FakeTdEngine engine;
  late Map<String, Object?> saved;
  late List<Map<String, Object?>> outbound;
  late int writes;
  late int retirements;
  late int revocations;
  late int actor;
  late Object profile;
  late bool failCommit;

  TelegramService make() => TelegramService(
    reviewLegacyBridge: true,
    keys: const TelegramApiKeys(1, 'fixture'),
    probe: () => true,
    bridgeOwner: () => profile,
    engineFactory: () {
      engine = FakeTdEngine(loggedIn: true, selfId: actor)
        ..addChat(10, 'Current group', type: 'group')
        ..addChat(12, 'Other group', type: 'group')
        ..addChat(13, 'Not selected')
        ..addChat(actor, 'Saved', userId: actor);
      engine.addChat(14, 'Protected')['has_protected_content'] = true;
      return engine;
    },
    directory: () async => Directory.systemTemp,
    readAccount: () => {'enabled': true, 'dbKey': 'same-db'},
    writeAccount: (_) async {},
    readMods: () => {'notificationActor': actor},
    writeMods: (_) {},
    readBridge: () => saved,
    writeBridge: (value) {
      saved = value;
      writes++;
    },
    commitBridgeReview: (value, current) async {
      if (failCommit) throw const FileSystemException('simulated failure');
      if (!current()) throw StateError('stale selection');
      saved = value;
      writes++;
    },
    bridgeOut: outbound.add,
    onRetireBridge: () => retirements++,
    onRevokeBridgeChoice: () => revocations++,
  );

  setUp(() {
    actor = 1;
    profile = Object();
    writes = 0;
    failCommit = false;
    retirements = 0;
    revocations = 0;
    outbound = [];
    saved = {
      'saved': true,
      'chats': [10, 11, 12, 14],
    };
    service = make();
  });
  tearDown(() => service.dispose());

  Future<void> start() async {
    await service.start();
    await Future<void>.delayed(Duration.zero);
    expect(service.client!.bridgeLogin, isNotNull);
    expect(service.client!.chats[10], isNotNull);
  }

  Future<void> burst(int chatId) async {
    for (var id = 1; id <= 20; id++) {
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(id: id, chatId: chatId),
      });
    }
    await Future<void>.delayed(Duration.zero);
  }

  test(
    'M30 no relay grant follows a notification opt-in or an upgrade',
    () async {
      final old = saved;
      expect(service.bridgeSendAllowed, isFalse);
      await start();
      expect(service.relayReviewPending, isTrue);
      expect(service.bridgeSendAllowed, isFalse);
      expect(retirements, 1);
      expect(service.bridge.any, isFalse);
      service.bridge.setChat(10, true);
      service.saveBridge();
      await burst(10);
      await burst(actor);
      expect(outbound, isEmpty);
      await service.stop();
      service.dispose();
      actor = 3;
      service = make();
      await start();
      expect(service.relayReviewPending, isTrue);
      expect(saved, same(old));
      expect(writes, 0);
      final review = service.reviewRelay()!;
      expect(review.chats.map((chat) => chat.id), [10, 12]);
      expect(review.savedMessages, isTrue);
      final approved = review.chats.first;
      expect(
        await review.save(saved: false, selected: {service.client!.chats[13]!}),
        isFalse,
      );
      expect(await review.save(saved: false, selected: {approved}), isTrue);
      expect(await review.save(saved: true, selected: {approved}), isFalse);
      expect(service.bridgeSendAllowed, isTrue);
      expect(writes, 1);
      expect(saved, {
        'relayActor': 3,
        'saved': false,
        'chats': [10],
      });
      expect(service.relayReviewPending, isFalse);
      await burst(12);
      await burst(actor);
      expect(outbound, isEmpty);
      await burst(10);
      expect(outbound.single['items'], hasLength(20));
      await service.stop();
      expect(service.bridgeSendAllowed, isTrue);
      service.dispose();
      service = make();
      expect(service.bridgeSendAllowed, isFalse);
      await start();
      expect(service.bridgeSendAllowed, isTrue);
      expect(service.relayReviewPending, isFalse);
      expect(service.bridge.chats, {10});
      expect(service.bridge.savedMessages, isFalse);
    },
  );

  test(
    'M30 only the affected pending relay grants expire on opt-out',
    () async {
      saved['relayActor'] = actor;
      await start();
      const first = {'type': 'tgx', 'chat': '10'};
      const second = {'type': 'tgx', 'chat': '12'};
      const mine = {'type': 'tgx', 'chat': '1', 'saved': true};
      const both = {
        'type': 'tgx',
        'items': [first, second, first],
      };
      final validFirst = service.guardBridgeEvent(first);
      final validSecond = service.guardBridgeEvent(second);
      final validMine = service.guardBridgeEvent(mine);
      final validBoth = service.guardBridgeEvent(both);
      expect(validFirst(), isTrue);
      expect(validSecond(), isTrue);
      expect(validMine(), isTrue);
      expect(validBoth(), isTrue);
      await service.stop();
      expect(validBoth(), isTrue);
      await start();
      expect(validBoth(), isTrue);
      service.bridge.setChat(10, false);
      service.saveBridge();
      expect(revocations, 1);
      expect(service.bridgeEventAllowed(first), isFalse);
      expect(service.bridgeEventAllowed(both), isFalse);
      service.bridge.setChat(10, true);
      service.saveBridge();
      expect(revocations, 1);
      expect(validFirst(), isFalse);
      expect(validBoth(), isFalse);
      expect(validMine(), isTrue);
      expect(validSecond(), isTrue);
      expect(service.bridgeEventAllowed(both), isTrue);
      service.bridge.savedMessages = false;
      service.saveBridge();
      expect(revocations, 2);
      service.bridge.savedMessages = true;
      service.saveBridge();
      expect(validMine(), isFalse);
      expect(validSecond(), isTrue);
      expect(retirements, 0);
      saved['chats'] = [10];
      expect(service.bridgeEventAllowed(second), isFalse);
      expect(validSecond(), isFalse);
    },
  );

  test(
    'M30 a pending relay cannot cross a fresh sign-in to the same user',
    () async {
      saved['relayActor'] = actor;
      await start();
      const first = {'type': 'tgx', 'chat': '10'};
      final current = service.guardBridgeEvent(first);
      expect(current(), isTrue);
      for (final state in ['WaitCode', 'Ready']) {
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationState$state'},
        });
        await Future<void>.delayed(Duration.zero);
        expect(current(), isFalse);
      }
      expect(service.bridgeEventAllowed(first), isTrue);
    },
  );

  test(
    'M30 queued relay validation covers every wrapped destination',
    () async {
      saved['relayActor'] = actor;
      await start();
      const valid = {'chat': '10'};
      for (final invalid in [
        null,
        'text',
        const [],
        [valid, null],
        [
          valid,
          {'chat': '010'},
        ],
        [
          valid,
          {'chat': '13'},
        ],
        [
          valid,
          {'chat': '14'},
        ],
        [
          valid,
          {'chat': '13', 'saved': true},
        ],
        [
          valid,
          {'chat': '0', 'saved': true},
        ],
        [
          valid,
          {'chat': '10', 'saved': 1},
        ],
        [
          valid,
          {'chat': '10', 'type': 'settings'},
        ],
        [
          valid,
          {
            'chat': '10',
            'items': [valid],
          },
        ],
        List.filled(51, valid),
      ]) {
        final event = {'type': 'tgx', 'items': invalid};
        expect(service.bridgeEventAllowed(event), isFalse);
        expect(service.guardBridgeEvent(event)(), isFalse);
      }
      final full = {'type': 'tgx', 'items': List.filled(50, valid)};
      expect(service.bridgeEventAllowed(full), isTrue);
      expect(service.guardBridgeEvent(full)(), isTrue);
    },
  );

  for (final change in [
    'profile',
    'login',
    'title',
    'vault',
    'protection',
    'cancel',
  ]) {
    test('M30 relay review cannot outlive a change of $change', () async {
      await start();
      final review = service.reviewRelay()!;
      final chosen = review.chats.first;
      switch (change) {
        case 'profile':
          profile = Object();
        case 'login':
          await service.stop();
          await start();
        case 'title':
          chosen.title = 'Replacement';
        case 'vault':
          saved = {
            'chats': [12],
          };
        case 'protection':
          chosen.hasProtectedContent = true;
        case 'cancel':
          review.cancel();
      }
      expect(await review.save(saved: true, selected: {chosen}), isFalse);
      expect(writes, 0);
      expect(outbound, isEmpty);
    });
  }

  for (final grant in [1, 2, null, '1']) {
    test(
      'M30 an existing actor field cannot enter legacy review (${grant.runtimeType} $grant)',
      () async {
        saved['relayActor'] = grant;
        await start();
        expect(service.reviewRelay(), isNull);
        expect(service.bridge.any, grant == 1);
        expect(service.bridgeSendAllowed, grant == 1);
        expect(writes, 0);
      },
    );
  }

  Finder control(String id) => find.byKey(ValueKey('telegram-$id'));
  Future<void> show(WidgetTester tester) async {
    await tester.runAsync(start);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: TelegramClientPanel(controller: _Owner(service)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String id) async {
    await tester.ensureVisible(control(id));
    await tester.pumpAndSettle();
    await tester.tap(control(id));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'M30 failed relay consent stays paused and can be retried',
    (tester) async {
      final old = saved;
      await show(tester);
      final l10n = AppLocalizations.of(tester.element(control('relay-paused')));
      await tap(tester, 'review-relay');
      await tap(tester, 'review-chat-10');
      failCommit = true;
      await tap(tester, 'review-save');
      expect(find.text(l10n.settingsActionFailed), findsOneWidget);
      expect(
        tester.widget<CheckboxListTile>(control('review-chat-10')).value,
        isTrue,
      );
      expect(saved, same(old));
      expect(writes, 0);
      expect(service.relayReviewPending, isTrue);
      expect(service.bridgeSendAllowed, isFalse);
      failCommit = false;
      await tap(tester, 'review-save');
      expect(service.bridgeSendAllowed, isTrue);
      expect(service.bridge.chats, {10});
      expect(writes, 1);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  testWidgets(
    'M30 paused choices require an explicit review and save',
    (tester) async {
      final old = saved;
      await show(tester);
      expect(control('relay-paused'), findsOneWidget);
      final l10n = AppLocalizations.of(tester.element(control('relay-paused')));
      expect(find.text(l10n.telegramRelayPaused), findsOneWidget);
      expect(control('relay-saved'), findsNothing);
      await tap(tester, 'review-relay');
      expect(find.text(l10n.telegramRelayReview), findsOneWidget);
      expect(find.text('Current group'), findsOneWidget);
      expect(find.text('Not selected'), findsNothing);
      expect(find.text('Protected'), findsNothing);
      for (final id in ['saved', 'chat-10', 'chat-12']) {
        expect(
          tester.widget<CheckboxListTile>(control('review-$id')).value,
          isFalse,
        );
      }
      await tap(tester, 'review-saved');
      await tap(tester, 'review-cancel');
      expect(saved, same(old));
      expect(writes, 0);
      await tap(tester, 'review-relay');
      await tap(tester, 'review-chat-10');
      await tap(tester, 'review-save');
      expect(saved, {
        'saved': false,
        'chats': [10],
        'relayActor': 1,
      });
      expect(control('relay-saved'), findsOneWidget);
      expect(control('relay-paused'), findsNothing);
      expect(writes, 1);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  testWidgets(
    'M30 a protected chat revokes an open relay review',
    (tester) async {
      await show(tester);
      await tap(tester, 'review-relay');
      await tap(tester, 'review-chat-10');
      final submit = tester
          .widget<FilledButton>(control('review-save'))
          .onPressed!;
      for (final protected in [true, false]) {
        engine.emit({
          '@type': 'updateChatHasProtectedContent',
          'chat_id': 10,
          'has_protected_content': protected,
        });
      }
      await tester.pumpAndSettle();
      expect(control('review-save'), findsNothing);
      submit();
      await tester.pumpAndSettle();
      expect(writes, 0);
      expect(service.bridge.any, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );
}

import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_search.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/telegram/telegram_spoilers.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _raw = 'Hi 🪶secret!';
const _mask = 'Hi •••!';
Map<String, dynamic> _span(int offset, int length) => {
  '@type': 'textEntity',
  'offset': offset,
  'length': length,
  'type': {'@type': 'textEntityTypeSpoiler'},
};
Map<String, dynamic> _formatted() => {
  '@type': 'formattedText',
  'text': _raw,
  'entities': [_span(7, 4), _span(3, 2), _span(5, 3)],
};
Map<String, dynamic> _row({bool outgoing = true, bool photo = false}) =>
    FakeTdEngine.message(
      id: photo ? 41 : 42,
      chatId: 10,
      outgoing: outgoing,
      sender: outgoing ? 1 : 2,
      content: photo
          ? {
              '@type': 'messagePhoto',
              'caption': _formatted(),
              'show_caption_above_media': true,
            }
          : {'@type': 'messageText', 'text': _formatted()},
    );

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(10, 'History', messages: [_row(photo: true), _row()]);
  }

  bool dropRanges = false;
  bool deny = false;
  Iterable<Map<String, Object?>> get edits => requests.where(
    (r) =>
        r['@type'] == 'editMessageCaption' || r['@type'] == 'editMessageText',
  );

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (deny && request['@type'] == 'getMessageProperties') {
      return {'@type': 'messageProperties', 'can_be_edited': false};
    }
    if (request['@type'] == 'editMessageCaption') {
      requests.add(request);
      final caption = request['caption'] as Map;
      final result = _row(photo: true);
      result['content']['caption'] = dropRanges
          ? {'@type': 'formattedText', 'text': caption['text']}
          : caption;
      return result;
    }
    return super.send(request, timeout: timeout);
  }
}

class _Service extends Fake implements TelegramService {
  _Service(this.client);
  @override
  final TelegramClient client;
  @override
  bool ownsClient(TelegramClient value) =>
      identical(value, client) && client.bridgeLogin != null;
  @override
  void addListener(VoidCallback listener) => client.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => client.removeListener(listener);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client) : telegram = _Service(client);
  @override
  final _Service telegram;
}

void main() {
  test('M30 coalesces unordered, overlapping, adjacent UTF-16 ranges', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramSpoilers.native, mode == '1');
    final content = TgMessage.parse(_row())!.content;
    expect(content.text, _mask);
    expect(content.originalText, _raw);
    final spoiler = content.spoilers!;
    expect(spoiler.sections(), ['Hi ', '🪶secret', '!']);
    final edit = spoiler.edit(['🙌🏽 ', '🌊🎉', '...'])!;
    expect(edit.updated!.masked, '🙌🏽 •••...');
    expect(edit.formatted['entities'], [_span(5, 4)]);
    expect(spoiler.edit(['a', '', 'b'])!.formatted['entities'], isEmpty);
    expect(spoiler.edit(['a', 'b']), isNull);
    expect(spoiler.edit(['a', 'b', 'c' * 4095]), isNull);
    expect(spoiler.same(TgMessage.parse(_row())!.content.spoilers), isTrue);
    expect(content.withFile(null).spoilers, same(spoiler));
  });

  test('M30 malformed or oversized ranges conceal the whole body', () {
    for (final entities in [
      [_span(-1, 1)],
      [_span(3, 1)],
      [_span(4, 4)],
      [_span(3, 10)],
      [_span(3, 0)],
      List.filled(257, _span(3, 2)),
      [{}],
      'invalid',
    ]) {
      expect(TelegramSpoilers.parse(_raw, entities)!.masked, '•••');
    }
    expect(TelegramSpoilers.parse(_raw, []), isNull);
    expect(
      TelegramSpoilers.parse(_raw, [
        {
          'type': {'@type': 'textEntityTypeBold'},
        },
      ]),
      isNull,
    );
  });

  test(
    'M30 all supported captions keep the concealed text during a refresh',
    () {
      for (final kind in ['Photo', 'VoiceNote', 'Video', 'Document', 'Audio']) {
        final content = TgContent.parse({
          '@type': 'message$kind',
          'caption': _formatted(),
        });
        expect(content.text, _mask, reason: kind);
        expect(content.withFile(null).text, _mask);
        expect(content.spoilers!.original, _raw);
      }
    },
  );

  group('M30 hidden text', () {
    late _Engine engine;
    late TelegramClient client;
    TgMessage message([int id = 42]) => client.visibleMessage(10, id)!;
    setUp(() async {
      engine = _Engine();
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseKey: 'fixture',
        databaseDirectory: 'unused',
        filesDirectory: 'unused',
      );
      addTearDown(client.dispose);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      await client.loadOlder(10);
    });

    test(
      'search, exports and relays see the mask while local filters still work',
      () {
        final incoming = TgMessage.parse(_row(outgoing: false))!;
        final output = <TgMessage>[];
        TelegramSearch.append(
          output,
          [incoming],
          'secret',
          TelegramSearchFilter.all,
        );
        expect(output, isEmpty);
        TelegramSearch.append(
          output,
          [incoming],
          'hi',
          TelegramSearchFilter.all,
        );
        expect(output.single.content.text, _mask);
        final chat = client.chats[10]!;
        final event = bridgeEventFor(
          message: incoming,
          chat: chat,
          chatTitle: chat.title,
          from: 'Friend',
          settings: TelegramBridgeSettings(chats: {10}),
        );
        expect(event!['text'], _mask);
        expect(
          client.exportChat(10),
          allOf(contains(_mask), isNot(contains('secret'))),
        );
        client.mods.hiddenWords = ['secret'];
        expect(client.mods.hidden(incoming), isTrue);
      },
    );

    test(
      'plain edits, changed visibility and a mismatched source are refused',
      () async {
        final original = message().content.spoilers!;
        final draft = original.edit(['new ', 'secret', '!'])!;
        await expectLater(client.edit(10, 42, 'plain'), throwsStateError);
        await expectLater(
          client.edit(10, 41, draft.text, spoilerEdit: draft),
          throwsStateError,
        );
        await expectLater(
          client.edit(10, 42, 'different', spoilerEdit: draft),
          throwsStateError,
        );
        await expectLater(
          client.edit(
            10,
            42,
            draft.text,
            spoilerEdit: draft,
            stillCurrent: () => false,
          ),
          throwsStateError,
        );
        engine.deny = true;
        await expectLater(
          client.edit(10, 42, draft.text, spoilerEdit: draft),
          throwsStateError,
        );
        expect(engine.edits, isEmpty);
      },
    );

    test(
      'caption edit preserves presentation and checks the returned ranges',
      () async {
        final draft = message(
          41,
        ).content.spoilers!.edit(['new ', 'secret', '!'])!;
        await client.edit(10, 41, draft.text, spoilerEdit: draft);
        final sent = engine.edits.single;
        expect(sent['show_caption_above_media'], isTrue);
        expect(sent['caption'], draft.formatted);
        engine.dropRanges = true;
        await expectLater(
          client.edit(10, 41, draft.text, spoilerEdit: draft),
          throwsStateError,
        );
      },
    );

    Future<void> start(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(controller: _Owner(client), chatId: 10),
        ),
      );
      await tester.pumpAndSettle();
    }

    Finder control(String key) => find.byKey(ValueKey('telegram-$key'));

    testWidgets('explicit reveal retires immediately on app background', (
      tester,
    ) async {
      await start(tester);
      expect(find.text(_raw), findsNothing);
      expect(find.text(_mask), findsWidgets);
      await tester.tap(control('reveal-42'));
      await tester.pumpAndSettle();
      expect(find.text(_raw), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text(_raw), findsNothing);
      expect(engine.edits, isEmpty);
    });

    testWidgets(
      'segmented editor shifts ranges and preserves an unsent composer',
      (tester) async {
        client.saveDraft(client.bridgeLogin!, 10, 'Unsent');
        await start(tester);
        final bubble = control('message-42');
        await tester.longPressAt(
          tester.getTopLeft(bubble) + const Offset(20, 10),
        );
        await tester.pumpAndSettle();
        await tester.tap(control('edit'));
        await tester.pumpAndSettle();
        await tester.enterText(control('spoiler-part-0'), '🌙 ');
        await tester.enterText(control('spoiler-part-1'), '🤫');
        await tester.tap(control('spoiler-save'));
        await tester.pumpAndSettle();
        final input = engine.edits.single['input_message_content'] as Map;
        expect(input['text'], {
          '@type': 'formattedText',
          'text': '🌙 🤫!',
          'entities': [_span(3, 2)],
        });
        expect(client.draftOf(10)!.text, 'Unsent');
        expect(find.text('Unsent'), findsOneWidget);
        expect(find.text('🌙 •••!'), findsOneWidget);
        expect(find.text('🌙 🤫!'), findsNothing);
      },
    );
  });
}

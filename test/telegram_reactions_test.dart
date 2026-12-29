import 'dart:async';
import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_reactions.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

Map<String, Object?> _emoji(String value, {bool premium = false}) => {
  '@type': 'availableReaction',
  'needs_premium': premium,
  'type': {'@type': 'reactionTypeEmoji', 'emoji': value},
};

Map<String, Object?> _choices() => {
  '@type': 'availableReactions',
  'are_tags': false,
  'top_reactions': [
    _emoji('👍'),
    _emoji('❤'),
    _emoji('🤔'),
    _emoji('🎉', premium: true),
  ],
  'recent_reactions': [_emoji('👍'), _emoji('🔥'), _emoji('🤔', premium: true)],
  'popular_reactions': [
    {
      '@type': 'availableReaction',
      'type': {'@type': 'reactionTypePaid'},
      'needs_premium': false,
    },
    {
      '@type': 'availableReaction',
      'type': {'@type': 'reactionTypeCustomEmoji', 'custom_emoji_id': '123'},
      'needs_premium': false,
    },
    _emoji('😮'),
    _emoji('🔥'),
    _emoji('a' * 17),
    _emoji('\u202e'),
  ],
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      2,
      'Peer',
      messages: [FakeTdEngine.message(id: 42, chatId: 2, text: 'Item')],
    );
  }
  Completer<void>? gate;
  Iterable<Map<String, Object?>> get changes => requests.where(
    (r) => ['addMessageReaction', 'removeMessageReaction'].contains(r['@type']),
  );
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (request['@type'] == 'getMessageAvailableReactions') {
      requests.add(request);
      await gate?.future;
      return _choices();
    }
    return super.send(request, timeout: timeout);
  }
}

void main() {
  test(
    'M30 only distinct supported standard reactions survive provider and subscription restrictions',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramReactions.native, mode == '1');
      const mine = {'🎉'};
      expect(TelegramReactions.project(mine, _choices()), [
        '🎉',
        '👍',
        '❤',
        '🔥',
        '😮',
      ]);
      for (final invalid in [
        {'are_tags': true},
        {'unavailability_reason': {}},
        {'popular_reactions': null},
        {'top_reactions': List.filled(257, _emoji('👍'))},
      ]) {
        expect(TelegramReactions.project(mine, {..._choices(), ...invalid}), [
          '🎉',
        ]);
      }
    },
  );

  late TelegramClient client;
  late _Engine engine;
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
    await client.openChat(2);
  });
  test(
    'M30 selection sends the exact standard emoji once and supports removal',
    () async {
      final target = client.messagesOf(2).single;
      final menu = await client.reactionsFor(target, stillCurrent: () => true);
      expect(menu.options, ['👍', '❤', '🔥', '😮']);
      await client.react(2, 42, '🔥', expected: target, menu: menu);
      await Future<void>.delayed(Duration.zero);
      expect(engine.changes.single, {
        '@type': 'addMessageReaction',
        'chat_id': 2,
        'message_id': 42,
        'reaction_type': {'@type': 'reactionTypeEmoji', 'emoji': '🔥'},
        'is_big': false,
        'update_recent_reactions': false,
      });
      expect(menu.current, isFalse);
      await expectLater(
        client.react(2, 42, '🔥', expected: target, menu: menu),
        throwsStateError,
      );
      await client.react(2, 42, '🔥');
      expect(engine.changes.last['@type'], 'removeMessageReaction');
      expect(
        engine.requests.singleWhere(
          (r) => r['@type'] == 'getMessageAvailableReactions',
        ),
        {
          '@type': 'getMessageAvailableReactions',
          'chat_id': 2,
          'message_id': 42,
          'row_size': 6,
        },
      );
    },
  );
  test('M30 quick reactions must still be available', () async {
    for (final item in ['🎉', '🤔', '🦄']) {
      await expectLater(client.react(2, 42, item), throwsStateError);
    }
    expect(engine.changes, isEmpty);
  });
  for (final change in ['logout', 'chat', 'active', 'interaction', 'route']) {
    test('M30 $change cancels a stale reaction choice', () async {
      var current = true;
      engine.gate = Completer();
      final pending = client.react(2, 42, '👍', stillCurrent: () => current);
      switch (change) {
        case 'logout':
          client.retireSession();
        case 'active':
          engine.emit({'@type': 'updateActiveEmojiReactions', 'emojis': []});
        case 'chat':
          engine.emit({'@type': 'updateChatAvailableReactions', 'chat_id': 2});
        case 'interaction':
          engine.emit({
            '@type': 'updateMessageInteractionInfo',
            'chat_id': 2,
            'message_id': 42,
            'interaction_info': {},
          });
        case 'route':
          current = false;
      }
      await Future<void>.delayed(Duration.zero);
      engine.gate!.complete();
      await expectLater(pending, throwsStateError);
      expect(engine.changes, isEmpty);
    });
  }
}

import 'dart:async';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Peer');
  }
  final flags = <String, Object?>{
    '@type': 'messageSendingStateFailed',
    'can_retry': true,
    'need_another_sender': false,
    'need_another_reply_quote': false,
    'need_drop_reply': false,
    'required_paid_message_star_count': 0,
    'retry_after': 0.0,
  };
  final retries = <Map<String, Object?>>[];
  Completer<void>? paused;
  bool wrongResult = false;
  bool edited = false;
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getMessage':
        await paused?.future;
        return {
          ...FakeTdEngine.message(
            id: request['message_id'] as int,
            chatId: 2,
            text: edited ? 'changed' : 'My draft',
            sender: 1,
            outgoing: true,
          ),
          'sending_state': flags,
        };
      case 'resendMessages':
        retries.add(request);
        return {
          '@type': 'messages',
          'messages': [
            FakeTdEngine.message(
              id: 42,
              chatId: wrongResult ? 4 : 2,
              outgoing: true,
            ),
          ],
        };
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late TgMessage failed;
  late TelegramDraft saved;
  bool current() => true;
  Future<bool> retry() => client.retryFailed(failed, stillCurrent: current);
  setUp(() async {
    engine = _Engine()..failSends = true;
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseKey: 'fake',
      databaseDirectory: 'unused',
      filesDirectory: 'unused',
    );
    addTearDown(client.dispose);
    await client.start();
    await Future<void>.delayed(Duration.zero);
    saved = client.saveDraft(client.bridgeLogin!, 2, 'My draft')!;
    await client.sendText(2, 'My draft', draft: saved);
    await Future<void>.delayed(Duration.zero);
    failed = client.messagesOf(2).single;
    expect(failed.sendState, TgSendState.failed);
    expect(client.draftOf(2), same(saved));
  });

  test(
    'M30 retry reuses exact failed ID and clears matching recovered draft',
    () async {
      expect(await retry(), isTrue);
      expect(engine.retries.single, {
        '@type': 'resendMessages',
        'chat_id': 2,
        'message_ids': [failed.id],
        'paid_message_star_count': 0,
      });
      expect(client.draftOf(2), isNull);
    },
  );
  test('M30 retry leaves a newer same-text draft alone', () async {
    final next = client.saveDraft(client.bridgeLogin!, 2, 'My draft');
    expect(await retry(), isTrue);
    expect(client.draftOf(2), same(next));
  });
  test('M30 retry rejects mismatched replies and preserves draft', () async {
    engine.wrongResult = true;
    await expectLater(retry(), throwsStateError);
    expect(client.draftOf(2), same(saved));
  });
  test(
    'M30 retry keeps every TDLib condition and rejects changed messages',
    () async {
      for (final entry in {
        'can_retry': false,
        'need_another_sender': true,
        'need_another_reply_quote': true,
        'need_drop_reply': true,
        'required_paid_message_star_count': 1,
        'retry_after': 0.2,
      }.entries) {
        final old = engine.flags[entry.key];
        engine.flags[entry.key] = entry.value;
        expect(await retry(), isFalse, reason: entry.key);
        engine.flags[entry.key] = old;
      }
      engine.edited = true;
      expect(await retry(), isFalse);
      expect(engine.retries, isEmpty);
      expect(client.draftOf(2), same(saved));
    },
  );
  test(
    'M30 concurrent retry and login retirement cancel pending request',
    () async {
      engine.paused = Completer();
      final pending = retry();
      expect(await retry(), isFalse);
      client.retireSession();
      engine.paused!.complete();
      expect(await pending, isFalse);
      expect(engine.retries, isEmpty);
    },
  );
}

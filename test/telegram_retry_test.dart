import 'dart:async';
import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_retry_policy.dart';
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
  final fresh = <String, Object?>{};
  Completer<void>? paused;
  Object? deletionPermission = true;
  bool refuseDeletion = false;
  bool wrongResult = false;
  bool edited = false;
  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getMessageProperties':
        requests.add(request);
        return {
          '@type': 'messageProperties',
          'can_be_deleted_only_for_self': deletionPermission,
          'can_be_deleted_for_all_users': true,
        };
      case 'deleteMessages':
        if (refuseDeletion) {
          requests.add(request);
          return {'@type': 'error'};
        }
        return super.send(request, timeout: timeout);
      case 'getMessage':
        requests.add(request);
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
          ...fresh,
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
    final mode =
        Platform.environment['CONEST_TELEGRAM_RETRY_NATIVE'] ??
        Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramRetryPolicy.native, mode == '1');
    final identity =
        Platform.environment['CONEST_TELEGRAM_FAILED_ROW_NATIVE'] ??
        Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (identity != null) {
      expect(TelegramRetryPolicy.nativeIdentity, identity == '1');
    }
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

  group('M30 failed discard', () {
    Future<void> discard() =>
        client.discardFailed(failed, stillCurrent: current);
    Iterable<Map<String, Object?>> deletions() =>
        engine.requests.where((r) => r['@type'] == 'deleteMessages');

    test('only private, saved and ordinary groups support local removal', () {
      for (final (kind, basic, supergroup, allowed) in [
        (TgChatKind.private, 0, 0, true),
        (TgChatKind.saved, 0, 0, true),
        (TgChatKind.group, 2, 0, true),
        (TgChatKind.group, 0, 2, false),
        (TgChatKind.channel, 0, 2, false),
        (TgChatKind.secret, 0, 0, false),
      ]) {
        final chat = TgChat(
          id: 2,
          title: 'Review',
          kind: kind,
          userId: 2,
          basicGroupId: basic,
          supergroupId: supergroup,
        );
        expect(chat.supportsDiscard(failed), allowed);
        expect(
          chat.supportsDiscard(failed.copyWith(sendState: TgSendState.sending)),
          isFalse,
        );
        expect(
          chat.supportsDiscard(failed.copyWith(sendState: TgSendState.sent)),
          isFalse,
        );
        expect(chat.supportsDeletion(failed, forEveryone: true), isFalse);
        expect(chat.supportsDeletion(failed, forEveryone: false), isFalse);
      }
    });

    for (final newer in [false, true]) {
      test(
        'unretryable sends retain the ${newer ? 'new' : 'matching'} draft',
        () async {
          engine.flags['can_retry'] = false;
          engine.flags['required_paid_message_star_count'] = 5;
          final draft = newer
              ? client.saveDraft(client.bridgeLogin!, 2, 'newer')
              : saved;
          expect(await retry(), isFalse);
          await expectLater(
            client.delete(2, failed.id, forEveryone: true),
            throwsStateError,
          );
          await discard();
          await Future<void>.delayed(Duration.zero);
          expect(client.draftOf(2), same(draft));
          expect(deletions().single, {
            '@type': 'deleteMessages',
            'chat_id': 2,
            'message_ids': [failed.id],
            'revoke': false,
          });
          expect(engine.retries, isEmpty);
          expect(await retry(), isFalse);
        },
      );
    }

    test('a server refusal never widens scope or consumes the draft', () async {
      for (final denied in [false, null, 'true', 1]) {
        engine.deletionPermission = denied;
        await expectLater(discard(), throwsStateError);
      }
      expect(engine.requests.where((r) => r['@type'] == 'getMessage'), isEmpty);
      expect(deletions(), isEmpty);
      engine.deletionPermission = true;
      engine.refuseDeletion = true;
      await expectLater(discard(), throwsStateError);
      expect(deletions().single['revoke'], false);
      expect(client.draftOf(2), same(saved));
      engine.refuseDeletion = false;
      await discard();
      expect(deletions(), hasLength(2));
    });

    test(
      'a changed, scheduled, pending or delivered server row is retained',
      () async {
        for (final value in <Map<String, Object?>>[
          {'id': failed.id + 1},
          {'chat_id': 3},
          {
            'sender_id': {'@type': 'messageSenderChat', 'chat_id': 1},
          },
          {
            'scheduling_state': {
              '@type': 'messageSchedulingStateSendWhenOnline',
            },
          },
          {
            'sending_state': {'@type': 'messageSendingStatePending'},
          },
          {'sending_state': null},
          {'is_outgoing': false},
          {
            'content': FakeTdEngine.message(
              id: failed.id,
              chatId: 2,
              text: 'edited',
            )['content'],
          },
        ]) {
          engine.fresh
            ..clear()
            ..addAll(value);
          await expectLater(discard(), throwsStateError);
        }
        expect(deletions(), isEmpty);
        expect(client.draftOf(2), same(saved));
      },
    );

    for (final change in ['logout', 'covered', 'rename', 'delivery']) {
      test(
        'retirement during $change blocks both discard and competing retry',
        () async {
          final gate = engine.paused = Completer<void>();
          var visible = true;
          final pending = client.discardFailed(
            failed,
            stillCurrent: () => visible,
          );
          try {
            await Future<void>.delayed(Duration.zero);
            expect(engine.requests.last['@type'], 'getMessage');
            await expectLater(discard(), throwsStateError);
            expect(await retry(), isFalse);
            switch (change) {
              case 'logout':
                client.retireSession();
              case 'covered':
                visible = false;
              case 'rename':
                client.chats[2]!.title = 'Replaced';
              case 'delivery':
                engine.emit({
                  '@type': 'updateMessageSendSucceeded',
                  'old_message_id': failed.id,
                  'message': FakeTdEngine.message(
                    id: 43,
                    chatId: 2,
                    sender: 1,
                    outgoing: true,
                    text: 'My draft',
                  ),
                });
                await Future<void>.delayed(Duration.zero);
            }
          } finally {
            gate.complete();
          }
          await expectLater(pending, throwsStateError);
          expect(deletions(), isEmpty);
          expect(engine.retries, isEmpty);
        },
      );
    }

    test('an in-progress retry owns the row through the send', () async {
      final gate = engine.paused = Completer<void>();
      final pending = retry();
      try {
        await expectLater(discard(), throwsStateError);
        expect(deletions(), isEmpty);
      } finally {
        gate.complete();
      }
      expect(await pending, isTrue);
    });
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

  for (final (label, override) in [
    (
      'foreign reply',
      {
        'reply_to': {
          '@type': 'messageReplyToMessage',
          'chat_id': 3,
          'message_id': 17,
        },
      },
    ),
    (
      'aliased sender',
      {
        'sender_id': {'@type': 'messageSenderUser', 'user_id': '0x1'},
      },
    ),
    (
      'changed sender type',
      {
        'sender_id': {'@type': 'messageSenderChat', 'chat_id': 1},
      },
    ),
    ('new expiration', {'self_destruct_in': 2.0}),
    ('protected copy', {'can_be_saved': false}),
    ('malformed scheduling state', {'scheduling_state': false}),
  ]) {
    test('M30 retry does not resubmit after detecting $label', () async {
      engine.fresh.addAll(override);
      expect(await retry(), isFalse);
      expect(engine.retries, isEmpty);
      expect(client.draftOf(2), same(saved));
    });
  }

  Map<String, dynamic> document({
    String name = 'notes.pdf',
    int size = 100,
    bool spoiler = false,
    int downloaded = 0,
  }) => {
    '@type': 'messageDocument',
    'has_spoiler': spoiler,
    'caption': {'@type': 'formattedText', 'text': 'My draft'},
    'document': {
      'file_name': name,
      'document': {
        'id': 99,
        'size': size,
        'local': {'downloaded_size': downloaded},
      },
    },
  };

  Future<TgMessage> failedDocument() async {
    engine.emit({
      '@type': 'updateNewMessage',
      'message': {
        ...FakeTdEngine.message(
          id: 42,
          chatId: 2,
          sender: 1,
          outgoing: true,
          content: document(),
        ),
        'sending_state': engine.flags,
      },
    });
    await Future<void>.delayed(Duration.zero);
    final row = client.visibleMessage(2, 42)!;
    expect(row.sendState, TgSendState.failed);
    expect(row.content.file!.name, 'notes.pdf');
    return row;
  }

  for (final (label, replacement) in [
    ('renamed document', document(name: 'other.pdf')),
    ('resized document', document(size: 101)),
    ('hidden document', document(spoiler: true)),
  ]) {
    test('M30 retry does not resubmit a $label', () async {
      final row = await failedDocument();
      engine.fresh['content'] = replacement;
      expect(await client.retryFailed(row, stillCurrent: current), isFalse);
      expect(engine.retries, isEmpty);
      expect(client.draftOf(2), same(saved));
    });
  }

  test('M30 retry accepts ordinary progress on the same document', () async {
    final row = await failedDocument();
    engine.fresh['content'] = document(downloaded: 50);
    expect(await client.retryFailed(row, stillCurrent: current), isTrue);
    expect(engine.retries.single['message_ids'], [42]);
    expect(client.draftOf(2), same(saved));
  });

  test('M30 retry preserves a confirmed chat sender and local reply', () async {
    final outgoing = {
      ...FakeTdEngine.message(
        id: 45,
        chatId: 2,
        text: 'My draft',
        outgoing: true,
        replyTo: {
          '@type': 'messageReplyToMessage',
          'chat_id': 2,
          'message_id': 7,
        },
      ),
      'sending_state': engine.flags,
      'sender_id': {'@type': 'messageSenderChat', 'chat_id': -12},
    };
    engine.emit({'@type': 'updateNewMessage', 'message': outgoing});
    await Future<void>.delayed(Duration.zero);
    final row = client.visibleMessage(2, 45)!;
    expect(row.copyWith().senderIsChat, isTrue);
    engine.fresh.addAll(outgoing);
    expect(await client.retryFailed(row, stillCurrent: current), isTrue);
    expect(engine.retries.single['message_ids'], [45]);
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

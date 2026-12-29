import 'dart:async';
import 'dart:io';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_voice_playback.dart';
import 'package:conest/src/voice_message_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Player extends Fake implements VoiceMessageService {
  final progress = StreamController<Duration>.broadcast(sync: true);
  final started = Completer<void>();
  final released = Completer<void>();
  @override
  Stream<Duration> get playbackPositionStream => progress.stream;
  @override
  bool get isRecording => false;
  @override
  String? playingItemId;
  @override
  bool isPlaying = false;
  @override
  double playbackVolume = 1;
  @override
  String? get playbackError => null;
  @override
  Future<void> togglePlayback(String path, {String? itemId}) async {
    if (isPlaying) {
      isPlaying = false;
      released.complete();
      return;
    }
    isPlaying = true;
    playingItemId = itemId;
    started.complete();
    await released.future;
  }

  @override
  Future<void> stopPlayback() async {
    isPlaying = false;
    playingItemId = null;
    if (!released.isCompleted) released.complete();
  }
}

void main() {
  group('M30 listened voice notes', () {
    late Directory root;
    late File clip;
    late _Player player;
    late TelegramVoicePlayback playback;
    late FakeTdEngine engine;
    late TelegramClient client;
    late bool visible;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('tg-listened-');
      addTearDown(() => root.delete(recursive: true));
      clip = await File('${root.path}/voice.ogg').writeAsBytes([1, 2, 3]);
      visible = true;
      player = _Player();
      addTearDown(player.progress.close);
      playback = TelegramVoicePlayback(() {});
      addTearDown(playback.stop);
      engine = FakeTdEngine(loggedIn: true);
      engine.addChat(
        2,
        'Peer',
        messages: [
          FakeTdEngine.message(
            id: 3,
            chatId: 2,
            content: {
              '@type': 'messageVoiceNote',
              'is_listened': false,
              'voice_note': {
                'voice': {
                  'id': 17,
                  'size': 3,
                  'local': {
                    'is_downloading_completed': true,
                    'path': clip.path,
                  },
                },
              },
            },
          ),
        ],
      );
      client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fake'),
        databaseKey: 'fake',
        databaseDirectory: 'unused',
        filesDirectory: root.path,
      );
      addTearDown(client.dispose);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      await client.loadOlder(2);
    });

    Iterable<Map<String, Object?>> opened() =>
        engine.requests.where((r) => r['@type'] == 'openMessageContent');

    Future<void> toggle({String? directory}) {
      final target = client.messagesOf(2).single;
      return playback.toggle(
        root: directory ?? root.path,
        path: target.content.file!.path!,
        service: () => player,
        current: () => visible && client.hasCurrentTarget(target),
        opened: () => client.voiceListened(target),
      );
    }

    test(
      'progress enables pause while play is pending and acknowledges once',
      () async {
        final original = client.messagesOf(2).single;
        final playing = toggle();
        await player.started.future;
        player.progress.add(Duration.zero);
        expect(opened(), isEmpty);
        player.playbackVolume = 0;
        player.progress.add(const Duration(milliseconds: 25));
        expect(playback.busy, isFalse);
        expect(opened(), isEmpty);
        player.playbackVolume = 1;
        player.progress.add(const Duration(milliseconds: 50));
        player.progress.add(const Duration(milliseconds: 75));
        await toggle();
        await playing;
        expect(player.isPlaying, isFalse);
        expect(opened().single, {
          '@type': 'openMessageContent',
          'chat_id': 2,
          'message_id': 3,
        });
        expect(original.content.listened, isFalse);
        engine.emit({
          '@type': 'updateMessageContentOpened',
          'chat_id': 2,
          'message_id': 3,
        });
        await Future<void>.delayed(Duration.zero);
        expect(client.messagesOf(2).single.content.listened, isTrue);
        expect(client.hasCurrentTarget(original), isTrue);
        await client.voiceListened(original);
        expect(opened(), hasLength(1));
      },
    );

    test(
      'files outside this login are refused before the player starts',
      () async {
        await expectLater(
          toggle(directory: '${root.path}/different'),
          throwsStateError,
        );
        expect(player.started.isCompleted, isFalse);
        expect(opened(), isEmpty);
      },
    );

    for (final event in ['covered', 'different item', 'logout']) {
      test('no receipt when playback has become stale after $event', () async {
        final pending = toggle();
        await player.started.future;
        switch (event) {
          case 'covered':
            visible = false;
          case 'different item':
            player.playingItemId = 'other';
          case 'logout':
            client.retireSession();
        }
        player.progress.add(const Duration(milliseconds: 100));
        if (event == 'different item') {
          playback.stop();
          expect(player.isPlaying, isTrue);
          player.released.complete();
        }
        await pending;
        expect(opened(), isEmpty);
      });
    }
  });
}

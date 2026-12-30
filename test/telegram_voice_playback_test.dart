import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_audio.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/telegram/telegram_voice_playback.dart';
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:conest/src/voice_message_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Player extends Fake implements VoiceMessageService {
  final progress = StreamController<Duration>.broadcast(sync: true);
  final started = Completer<void>();
  final released = Completer<void>();
  final seeks = <Duration>[];
  Completer<void>? seekGate;
  @override
  Future<void> seekPlayback(Duration position) async {
    seeks.add(position);
    await seekGate?.future;
    progress.add(position);
  }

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

class _Service extends Fake implements TelegramService {
  _Service(this.client);
  @override
  final TelegramClient client;
  @override
  bool ownsClient(TelegramClient value) =>
      identical(value, client) && client.bridgeLogin != null;
  @override
  void addListener(VoidCallback cb) => client.addListener(cb);
  @override
  void removeListener(VoidCallback cb) => client.removeListener(cb);
}

class _Owner extends Fake implements MessengerController {
  _Owner(TelegramClient client, this.voiceMessageService)
    : telegram = _Service(client);
  @override
  final _Service telegram;
  @override
  final _Player voiceMessageService;
}

Uint8List ogg() => Uint8List(47)
  ..setRange(0, 4, 'OggS'.codeUnits)
  ..[5] = 2
  ..[26] = 1
  ..[27] = 19
  ..setRange(28, 36, 'OpusHead'.codeUnits)
  ..[36] = 1
  ..[37] = 2;

void main() {
  test(
    'M30 playback position keeps message-specific time across file updates',
    () {
      TgMessage audio(Object? seconds) => TgMessage.parse(
        FakeTdEngine.message(
          id: 33,
          chatId: 2,
          content: {
            '@type': 'messageAudio',
            'audio': {
              'duration': seconds,
              'file_name': 'track.mp3',
              'audio': {'id': 42, 'size': 100},
            },
          },
        ),
      )!;
      for (final duration in [null, 0, '01', -1, 0x80000000]) {
        expect(audio(duration).content.file!.durationSeconds, 0);
      }
      final row = audio(91);
      final other = audio(52).content.file!.withProgress({
        'local': {'is_downloading_active': true, 'downloaded_size': 50},
      });
      final updated = row.withFileProgress(other);
      expect(updated.content.file!.downloadedBytes, 50);
      expect(updated.content.file!.durationSeconds, 91);
      expect(other.durationSeconds, 52);
      expect(updated.content.revision, same(row.content.revision));
      expect(updated.withFileProgress(other), same(updated));
    },
  );

  test('M30 local audio accepts only bounded recognizable stream headers', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramAudio.native, mode == '1');
    final header = ogg();
    for (var i = 0; i < header.length; i++) {
      expect(TelegramAudio.inspect(Uint8List.sublistView(header, 0, i), 47), 0);
    }
    expect(TelegramAudio.inspect(header, 47), 1);
    expect(TelegramAudio.inspect(header..[26] = 255, 47), 0);
    final flac = Uint8List(42)
      ..setRange(0, 10, [102, 76, 97, 67, 128, 0, 0, 34, 0, 16])
      ..[19] = 1;
    expect(TelegramAudio.inspect(flac, 42), 3);
    final wave = Uint8List(44)
      ..setRange(0, 4, 'RIFF'.codeUnits)
      ..setRange(8, 16, 'WAVEfmt '.codeUnits);
    ByteData.sublistView(wave)
      ..setUint32(4, 36, Endian.little)
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little)
      ..setUint16(22, 2, Endian.little)
      ..setUint32(24, 48000, Endian.little)
      ..setUint16(34, 16, Endian.little);
    expect(TelegramAudio.inspect(wave, 44), 2);
    expect(TelegramAudio.inspect(wave, 100), 0);
    expect(TelegramAudio.inspect(Uint8List(4097), 5000), 0);
  });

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
                'duration': 70,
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

    final control = find.byKey(const ValueKey('telegram-play-3'));
    final position = find.descendant(
      of: control,
      matching: find.byType(Slider),
    );

    Future<void> mount(WidgetTester tester, {required bool canary}) async {
      await tester.binding.setSurfaceSize(const Size(320, 680));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: TelegramChatScreen(
            controller: _Owner(client, player),
            chatId: 2,
            canaryFeatures: canary,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(control, findsOneWidget);
    }

    testWidgets('M30 playback position stays out of the regular player', (
      tester,
    ) async {
      await mount(tester, canary: false);
      expect(position, findsNothing);
      expect(opened(), isEmpty);
      expect(player.seeks, isEmpty);
    });

    testWidgets('M30 playback position seeks only after audible progress', (
      tester,
    ) async {
      await mount(tester, canary: true);
      expect(position, findsOneWidget);
      expect(find.text('0:00 / 1:10'), findsOneWidget);
      Slider slider() => tester.widget<Slider>(position);
      expect(slider().onChanged, isNull);
      await tester.tap(
        find.descendant(
          of: control,
          matching: find.byIcon(Icons.play_circle_outline),
        ),
      );
      for (var i = 0; i < 80 && !player.started.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(player.started.isCompleted, isTrue);
      player.playbackVolume = 0;
      player.progress.add(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('0:01 / 1:10'), findsOneWidget);
      expect(slider().onChanged, isNull);
      expect(opened(), isEmpty);
      player.playbackVolume = 1;
      player.progress.add(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
      expect(slider().onChanged, isNotNull);
      expect(opened(), hasLength(1));
      final retained = slider().onChangeEnd!;
      await tester.tapAt(tester.getCenter(position));
      await tester.pumpAndSettle();
      expect(player.seeks.single.inSeconds, closeTo(35, 1));
      expect(slider().value, closeTo(35, 1));
      expect(opened(), hasLength(1));
      player.playingItemId = 'another-player';
      retained(10);
      await tester.pumpAndSettle();
      expect(player.seeks, hasLength(1));
      expect(opened(), hasLength(1));
      player.released.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    });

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
      'M30 playback position holds one seek on the active owned item',
      () async {
        var frames = 0;
        final timed = TelegramVoicePlayback(() => frames++);
        addTearDown(timed.stop);
        final original = client.messagesOf(2).single;
        final playing = timed.toggle(
          root: root.path,
          path: clip.path,
          durationSeconds: original.content.file!.durationSeconds,
          service: () => player,
          current: () => visible,
          opened: () => client.voiceListened(original),
        );
        await player.started.future;
        expect(timed.seekToken, isNull);
        player.progress.add(const Duration(seconds: 1));
        final token = timed.seekToken!;
        final previous = frames;
        for (int i = 1; i < 100; i++) {
          player.progress.add(Duration(milliseconds: 1000 + i));
        }
        expect(frames, previous);
        expect(timed.elapsedSeconds, 1);
        player.progress.add(const Duration(seconds: 99));
        expect(timed.elapsedSeconds, 70);
        player.progress.add(const Duration(seconds: -1));
        expect(timed.elapsedSeconds, 0);
        await timed.seek(token, 10, current: () => false);
        await timed.seek(token, -1, current: () => true);
        await timed.seek(token, 71, current: () => true);
        player.playbackVolume = 0;
        await timed.seek(token, 10, current: () => true);
        expect(player.seeks, isEmpty);
        player.playbackVolume = 1;
        player.seekGate = Completer<void>();
        final pending = timed.seek(token, 20, current: () => visible);
        await timed.seek(token, 30, current: () => visible);
        expect(timed.seekToken, isNull);
        player.playingItemId = 'replacement';
        player.seekGate!.complete();
        await pending;
        await timed.seek(token, 40, current: () => visible);
        expect(player.seeks, [const Duration(seconds: 20)]);
        expect(timed.elapsedSeconds, 0);
        expect(timed.seekToken, isNull);
        expect(opened(), hasLength(1));
        player.released.complete();
        await playing;
        timed.stop();
        expect(player.playingItemId, 'replacement');
      },
    );

    test(
      'local audio checks real MP3 frames and skips bounded ID3 metadata',
      () async {
        final audio = File('${root.path}/clip.mp3');
        final frames = Uint8List(834)..setRange(0, 4, [255, 251, 144, 0]);
        expect(TelegramAudio.inspect(frames, 834), 0);
        frames.setRange(417, 421, [255, 251, 144, 0]);
        expect(TelegramAudio.inspect(frames, 834), 4);
        final tags = [73, 68, 51, 4, 0, 0, 0, 0, 0, 3, 1, 2, 3];
        await audio.writeAsBytes([...tags, ...frames]);
        expect(
          await TelegramAudio.localPath(root.path, audio.path),
          await audio.resolveSymbolicLinks(),
        );
        tags[6] = 255;
        await audio.writeAsBytes([...tags, ...frames]);
        expect(await TelegramAudio.localPath(root.path, audio.path), isNull);
        await audio.writeAsBytes(ogg());
        expect(await TelegramAudio.localPath(root.path, audio.path), isNull);
        await audio.writeAsString('#EXTM3U\nnot audio');
        expect(await TelegramAudio.localPath(root.path, audio.path), isNull);
      },
    );

    test(
      'protected music reports only this login and audible progress',
      () async {
        await clip.writeAsBytes(ogg());
        engine.emit({
          '@type': 'updateMessageContent',
          'chat_id': 2,
          'message_id': 3,
          'new_content': {
            '@type': 'messageAudio',
            'audio': {
              'file_name': 'clip.ogg',
              'audio': {
                'id': 19,
                'size': 47,
                'local': {'is_downloading_completed': true, 'path': clip.path},
              },
            },
          },
        });
        await Future<void>.delayed(Duration.zero);
        final chat = client.chats[2]!..hasProtectedContent = true;
        final target = client.messagesOf(2).single;
        expect(chat.access(target).fetch, isFalse);
        final access = chat.access(target, audioViewer: true);
        expect(access.fetch, isTrue);
        expect(access.external, isFalse);
        expect(access.forward, isFalse);
        final playing = playback.toggle(
          root: root.path,
          path: clip.path,
          music: true,
          service: () => player,
          current: () => client.hasCurrentTarget(target),
          opened: () => client.audioListened(target),
        );
        await player.started.future;
        player.playbackVolume = 0;
        player.progress.add(const Duration(milliseconds: 20));
        expect(opened(), isEmpty);
        player.playbackVolume = 1;
        player.progress.add(const Duration(milliseconds: 50));
        player.progress.add(const Duration(milliseconds: 100));
        expect(opened(), hasLength(1));
        client.retireSession();
        player.progress.add(const Duration(milliseconds: 200));
        await playing;
        expect(opened(), hasLength(1));
        expect(player.playingItemId, isNull);
      },
    );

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

    for (final replaced in [false, true]) {
      test('pause after eviction preserves replacement=$replaced', () async {
        final playing = toggle();
        await player.started.future;
        player.playbackVolume = 0;
        player.progress.add(const Duration(milliseconds: 25));
        expect(playback.playing, isTrue);
        await clip.delete();
        if (replaced) player.playingItemId = 'other';

        await toggle();
        expect(playback.busy, isFalse);
        expect(playback.playing, isFalse);
        expect(player.isPlaying, replaced);
        expect(player.playingItemId, replaced ? 'other' : null);
        expect(opened(), isEmpty);
        if (replaced) player.released.complete();
        await playing;
        await expectLater(toggle(), throwsStateError);
      });
    }

    test('hidden pause drops listeners without stopping a new item', () async {
      final playing = toggle();
      await player.started.future;
      player.playbackVolume = 0;
      player.progress.add(const Duration(milliseconds: 25));
      expect(playback.playing, isTrue);
      expect(player.progress.hasListener, isTrue);

      final pausing = toggle();
      expect(playback.busy, isTrue);
      visible = false;
      player.playingItemId = 'other';
      await pausing;
      expect(player.progress.hasListener, isFalse);
      expect(playback.busy, isFalse);
      expect(playback.playing, isFalse);
      player.playbackVolume = 1;
      player.progress.add(const Duration(seconds: 1));
      player.released.complete();
      await playing;
      expect(player.isPlaying, isTrue);
      expect(player.playingItemId, 'other');
      expect(opened(), isEmpty);
    });

    for (final event in ['invalid header', 'hidden']) {
      test('music pause retires owned audio after $event', () async {
        await clip.writeAsBytes(ogg());
        Future<void> music() => playback.toggle(
          root: root.path,
          path: clip.path,
          music: true,
          service: () => player,
          current: () => visible,
          opened: () async => fail('Muted playback must not send a receipt'),
        );

        final playing = music();
        await player.started.future;
        player.playbackVolume = 0;
        player.progress.add(const Duration(milliseconds: 25));
        expect(playback.playing, isTrue);
        if (event == 'invalid header') await clip.writeAsBytes([1, 2, 3]);
        final pausing = music();
        if (event == 'hidden') visible = false;
        await pausing;
        expect(player.isPlaying, isFalse);
        expect(player.playingItemId, isNull);
        expect(playback.busy, isFalse);
        expect(playback.playing, isFalse);
        await playing;
      });
    }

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

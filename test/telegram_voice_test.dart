import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/feature_models.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_delivery.dart';
import 'package:conest/src/telegram/telegram_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(2, 'Peer');
  }
  final entered = Completer<void>();
  Completer<void>? release;
  bool rejectPart = false;
  final parts = <int>[];
  final offsets = <int>[];
  final finishes = <Map<String, Object?>>[];
  late Map<String, Object?> envelope;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'sendMessage':
        envelope = request;
        final content = request['input_message_content'] as Map;
        final note = content['voice_note'] as Map;
        final source = note['voice_note'] as Map;
        emit({
          '@type': 'updateFileGenerationStart',
          'generation_id': '153',
          'original_path': '/must/not/read/this',
          'destination_path': '/must/not/write/this',
          'conversion': source['conversion'],
        });
        return {
          ...FakeTdEngine.message(id: 17, chatId: 2, outgoing: true),
          'sending_state': {'@type': 'messageSendingStatePending'},
        };
      case 'writeGeneratedFilePart':
        offsets.add(request['offset'] as int);
        parts.addAll(base64Decode(request['data'] as String));
        if (!entered.isCompleted) entered.complete();
        await release?.future;
        return {'@type': rejectPart ? 'error' : 'ok'};
      case 'finishFileGeneration':
        finishes.add(request);
        return {'@type': 'ok'};
      default:
        return super.send(request, timeout: timeout);
    }
  }
}

void main() {
  test('M30 native and fallback waveform packing preserve final peak', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramWaveform.native, mode == '1');
    expect(TelegramWaveform.encode([]), '');
    expect(base64Decode(TelegramWaveform.encode([8, 16, 24, 32])), [65, 12, 2]);
    final levels = List.filled(256, 0);
    levels[1] = levels[255] = 255;
    final result = base64Decode(TelegramWaveform.encode(levels));
    expect(result.length, 63);
    expect(result.first, 31);
    expect(result.skip(61), [128, 15]);
    expect(() => TelegramWaveform.encode([...levels, 0]), throwsArgumentError);
  });

  group('M30 generated Telegram voice', () {
    late _Engine engine;
    late TelegramClient client;
    late File file;
    late List<int> bytes;
    late VoiceRecordingResult recording;
    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('tg-voice-');
      addTearDown(() => dir.delete(recursive: true));
      bytes = [
        ...ascii.encode('OggS'),
        ...List.generate(65541, (i) => i & 255),
      ];
      file = await File('${dir.path}/preview.ogg').writeAsBytes(bytes);
      recording = VoiceRecordingResult(
        path: file.path,
        sizeBytes: bytes.length,
        metadata: const VoiceMessageMetadata(
          durationMs: 2200,
          waveform: [8, 16, 24, 32],
        ),
      );
      engine = _Engine();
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
    });

    Future<TelegramDelivery> send() =>
        client.sendVoice(client.chats[2]!, recording, stillCurrent: () => true);

    test(
      'only preview bytes enter ordered bounded writes; draft stays',
      () async {
        final draft = client.saveDraft(
          client.bridgeLogin!,
          2,
          'unrelated typed text',
        );
        expect(await send(), TelegramDelivery.pending);
        final content = engine.envelope['input_message_content'] as Map;
        expect(content['@type'], 'inputMessageVoiceNote');
        expect((content['caption'] as Map)['text'], '');
        final note = content['voice_note'] as Map;
        expect(note['@type'], 'inputVoiceNote');
        expect(note['duration'], 2);
        final source = note['voice_note'] as Map;
        expect(source['@type'], 'inputFileGenerated');
        expect(source['original_path'], '');
        expect(source['expected_size'], bytes.length);
        expect(engine.envelope.toString(), isNot(contains(file.path)));
        expect(engine.offsets, [0, 32768, 65536]);
        expect(engine.parts, bytes);
        expect(engine.finishes.single['generation_id'], '153');
        expect(engine.finishes.single.containsKey('error'), isFalse);
        expect(client.draftOf(2), same(draft));
      },
    );

    test('rejects stale conversion and partial file generation', () async {
      engine.emit({
        '@type': 'updateFileGenerationStart',
        'generation_id': '1',
        'conversion': 'conest-voice-expired',
      });
      await Future<void>.delayed(Duration.zero);
      expect(engine.finishes.single['error'], isNotNull);
      engine.rejectPart = true;
      await expectLater(send(), throwsStateError);
      expect(engine.offsets, [0]);
      expect(engine.finishes.last['generation_id'], '153');
      expect(engine.finishes.last['error'], isNotNull);
      expect(await file.exists(), isTrue);
    });

    for (final event in ['stop', 'logout']) {
      test('stops transfer after $event with one pending write', () async {
        engine.release = Completer();
        final pending = expectLater(send(), throwsStateError);
        await engine.entered.future;
        if (event == 'stop') {
          engine.emit({
            '@type': 'updateFileGenerationStop',
            'generation_id': '153',
          });
        } else {
          client.retireSession();
        }
        await pending;
        engine.release!.complete();
        await Future<void>.delayed(Duration.zero);
        expect(engine.offsets, [0]);
        expect(engine.finishes, isEmpty);
        expect(await file.exists(), isTrue);
      });
    }
  });
}

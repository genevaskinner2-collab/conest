import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/feature_models.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/telegram_attachment.dart';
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
        final key = content.containsKey('document') ? 'document' : 'voice_note';
        final source = (content[key] as Map)[key] as Map;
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

class _Policy extends Fake implements MessengerController {
  String? cleaned;
  bool? consent;
  String? rename;
  final attempts = <bool>[];
  @override
  String outgoingFileName(String name) => rename ?? name;
  @override
  Future<String?> withoutFileMetadata(
    String path,
    String name, {
    bool acceptPartial = false,
  }) async {
    attempts.add(acceptPartial);
    if (!acceptPartial && consent != null) {
      throw FileMetadataException(name, partial: consent!);
    }
    return cleaned;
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

    Future<void> attach(
      _Policy policy, {
      bool Function()? current,
      Future<bool> Function(bool)? confirm,
    }) => sendTelegramAttachment(
      controller: policy,
      path: file.path,
      name: 'preview.ogg',
      current: current ?? () => true,
      confirm: confirm ?? (_) => fail('Unexpected consent'),
      send: (source, name) => client.sendFile(
        2,
        source,
        generatedName: name,
        stillCurrent: current,
        caption: 'Reviewed',
      ),
    );

    test(
      'holds only the cleaned copy through the last acknowledged write',
      () async {
        final clean = await File('${file.path}.tmp').writeAsBytes([1, 2, 3]);
        final policy = _Policy()
          ..cleaned = clean.path
          ..rename = 'alias.ogg'
          ..consent = true;
        engine.release = Completer();
        final pending = attach(policy, confirm: (partial) async => partial);
        await engine.entered.future;
        expect(policy.attempts, [false, true]);
        expect(await clean.exists(), isTrue);
        final envelope = engine.envelope;
        final content = envelope['input_message_content'] as Map;
        final source = (content['document'] as Map)['document'] as Map;
        expect(source['@type'], 'inputFileGenerated');
        expect(source['original_path'], 'alias.ogg');
        expect(source['expected_size'], 3);
        expect(envelope.toString(), isNot(contains('preview.ogg')));
        expect(engine.parts, [1, 2, 3]);
        expect(engine.finishes, isEmpty);
        engine.release!.complete();
        await pending;
        expect(engine.finishes.single['error'], isNull);
        expect(await clean.exists(), isFalse);
        expect(await file.readAsBytes(), bytes);
      },
    );

    test('renaming an original never deletes it or exposes its path', () async {
      final policy = _Policy()
        ..rename = 'alias.ogg'
        ..consent = false;
      await attach(policy, confirm: (partial) async => !partial);
      expect(policy.attempts, [false]);
      expect(engine.envelope.toString(), isNot(contains('preview.ogg')));
      expect(engine.parts, bytes);
      expect(await file.readAsBytes(), bytes);
    });

    test(
      'declined, expired and incomplete consent do not send the original',
      () async {
        final policy = _Policy()..consent = true;
        await attach(policy, confirm: (_) async => false);
        expect(policy.attempts, [false]);
        var active = true;
        await attach(
          policy,
          current: () => active,
          confirm: (_) async {
            active = false;
            return true;
          },
        );
        expect(policy.attempts, [false, false]);
        await expectLater(
          attach(policy, confirm: (_) async => true),
          throwsStateError,
        );
        expect(policy.attempts, [false, false, false, true]);
        policy
          ..consent = null
          ..cleaned = file.path;
        await expectLater(attach(policy), throwsStateError);
        expect(await file.readAsBytes(), bytes);
        expect(engine.entered.isCompleted, isFalse);
      },
    );

    for (final reason in [
      'logout',
      'failed part',
      'media revoked',
      'stale draft',
      'unsafe name',
    ]) {
      test(
        'generated document cleanup after $reason preserves selected source',
        () async {
          final clean = await File('${file.path}.tmp').writeAsBytes([1, 2, 3]);
          final policy = _Policy()..cleaned = clean.path;
          if (reason == 'logout' || reason == 'media revoked') {
            engine.release = Completer();
          }
          if (reason == 'failed part') engine.rejectPart = true;
          if (reason == 'unsafe name') policy.rename = '../alias.ogg';
          var calls = 0;
          final pending = expectLater(
            attach(
              policy,
              current: () => reason != 'stale draft' || ++calls < 3,
            ),
            reason == 'unsafe name' ? throwsArgumentError : throwsStateError,
          );
          if (reason == 'logout') {
            await engine.entered.future;
            client.retireSession();
          } else if (reason == 'media revoked') {
            await engine.entered.future;
            engine.emit({
              '@type': 'updateChatPermissions',
              'chat_id': 2,
              'permissions': {'can_send_documents': false},
            });
          }
          await pending;
          engine.release?.complete();
          if (reason == 'media revoked') {
            await Future<void>.delayed(Duration.zero);
            expect(engine.finishes.single['error'], isNotNull);
            expect(client.chats[2]?.canPost, isTrue);
          }
          expect(await clean.exists(), isFalse);
          expect(await file.readAsBytes(), bytes);
          if (reason == 'stale draft' || reason == 'unsafe name') {
            expect(engine.entered.isCompleted, isFalse);
          }
        },
      );
    }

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

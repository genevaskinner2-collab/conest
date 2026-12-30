import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

void main() {
  late TelegramService service;
  late FakeTdEngine engine;
  late Map<String, Object?> saved;
  late List<Map<String, Object?>> outbound;
  late int retired;
  late int written;
  late int actor;

  TelegramService make({bool readOnly = false}) => TelegramService(
    keys: const TelegramApiKeys(1, 'fixture'),
    engineFactory: () => engine = FakeTdEngine(loggedIn: true, selfId: actor)
      ..addChat(10, 'Same group', type: 'group')
      ..addChat(actor, 'Saved', userId: actor),
    directory: () async => Directory.systemTemp,
    readAccount: () => {'enabled': true, 'dbKey': 'same-db'},
    writeAccount: (_) async {},
    readMods: () => null,
    writeMods: (_) {},
    readBridge: () => saved,
    writeBridge: readOnly
        ? null
        : (value) {
            saved = value;
            written++;
          },
    bridgeOut: outbound.add,
    onRetireBridge: () => retired++,
  );

  Future<void> drain() => Future<void>.delayed(Duration.zero);
  Future<void> ready() async {
    await service.start();
    await drain();
    expect(service.client!.bridgeLogin, isNotNull);
    expect(service.client!.selfUserId, actor);
    expect(service.client!.chats, contains(10));
  }

  Future<void> burst() async {
    for (var id = 1; id <= 20; id++) {
      engine.emit({
        '@type': 'updateNewMessage',
        'message': FakeTdEngine.message(
          id: id,
          chatId: id.isEven ? 10 : actor,
          text: 'message $id',
        ),
      });
    }
    await drain();
  }

  setUp(() {
    actor = 1;
    retired = 0;
    written = 0;
    outbound = [];
    saved = {
      'relayActor': 1,
      'saved': true,
      'chats': [10],
    };
    service = make();
  });
  tearDown(() => service.dispose());

  for (final restart in [false, true]) {
    test(
      'M30 relay choices belong to the verified user, restart=$restart',
      () async {
        await ready();
        expect(service.bridge.savedMessages, isTrue);
        expect(service.bridge.chats, {10});
        await service.stop();
        if (restart) {
          service.dispose();
          service = make();
        }
        actor = 3;
        await ready();
        await burst();
        expect(outbound, isEmpty);
        expect(service.bridge.any, isFalse);
        expect(retired, greaterThan(0));
        expect(written, 0);
        expect(saved['relayActor'], 1);
        await service.stop();
        actor = 1;
        await ready();
        await burst();
        expect(outbound.single['items'], hasLength(20));
        expect(outbound.single, isNot(contains('relayActor')));
        expect(written, 0);
      },
    );
  }

  test('M30 changing users cannot transfer a live legacy grant', () async {
    saved.remove('relayActor');
    final old = saved;
    await ready();
    expect(saved, same(old));
    expect(written, 0);
    await service.stop();
    actor = 3;
    await ready();
    expect(service.bridge.any, isFalse);
    await burst();
    expect(outbound, isEmpty);
    expect(saved, same(old));
    service.bridge.setChat(10, true);
    service.saveBridge();
    expect(written, 1);
    expect(saved['relayActor'], 3);
    expect(saved['chats'], [10]);
    expect(saved['saved'], isFalse);
  });

  test('M30 a read-only host supplies a fresh policy at login', () async {
    service.dispose();
    service = make(readOnly: true);
    saved.remove('relayActor');
    await ready();
    await burst();
    expect(outbound.single['items'], hasLength(20));
    await service.stop();
    saved = {};
    actor = 3;
    await ready();
    await burst();
    expect(outbound, hasLength(1));
    expect(service.bridge.any, isFalse);
  });

  test('M30 fresh relay consent replaces only the active user grant', () async {
    saved = {};
    await ready();
    service.bridge.setChat(10, true);
    service.saveBridge();
    await service.stop();
    actor = 3;
    await ready();
    expect(service.bridge.any, isFalse);
    service.bridge.savedMessages = true;
    service.saveBridge();
    expect(saved['relayActor'], 3);
    expect(saved['chats'], isEmpty);
    await service.stop();
    actor = 1;
    await ready();
    await burst();
    expect(outbound, isEmpty);
    expect(service.bridge.any, isFalse);
  });

  for (final malformed in [null, 0, '1', 1 << 53]) {
    test(
      'M30 malformed relay ownership is not a legacy grant ($malformed)',
      () async {
        saved['relayActor'] = malformed;
        await ready();
        await burst();
        expect(outbound, isEmpty);
        expect(service.bridge.any, isFalse);
        expect(written, 0);
      },
    );
  }
}

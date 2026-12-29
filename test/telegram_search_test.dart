import 'dart:io';

import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

void main() {
  test(
    'M30 local search preserves order across bit 31 and independent text fields',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramSearch.native, mode == '1');
      const kinds = [
        TgContentKind.photo,
        TgContentKind.video,
        TgContentKind.document,
        TgContentKind.voice,
        TgContentKind.audio,
      ];
      final rows = [
        for (var i = 0; i < 32; i++)
          TgMessage(
            id: i + 1,
            chatId: 10,
            date: DateTime.utc(2025),
            outgoing: i.isEven,
            content: TgContent(
              kinds[i % kinds.length],
              file: const TgFile(id: 1, name: 'DRAFT.PDF'),
              text: i == 31 ? 'Пример 🪶!' : 'Example',
            ),
          ),
      ];
      List<int> select(TelegramSearchFilter filter, String text) {
        final found = <TgMessage>[];
        TelegramSearch.append(found, rows, text, filter);
        return found.map((r) => r.id).toList();
      }

      expect(select(TelegramSearchFilter.all, 'eD'.toLowerCase()), isEmpty);
      expect(select(TelegramSearchFilter.mine, '.pdf'), [
        for (var i = 1; i <= 31; i += 2) i,
      ]);
      expect(select(TelegramSearchFilter.videos, 'пример 🪶'), [32]);
      expect(select(TelegramSearchFilter.mine, 'пример'), isEmpty);
      expect(select(TelegramSearchFilter.photos, ''), [
        1,
        6,
        11,
        16,
        21,
        26,
        31,
      ]);
      expect(select(TelegramSearchFilter.files, 'draft'), [
        3,
        8,
        13,
        18,
        23,
        28,
      ]);
      expect(select(TelegramSearchFilter.voice, 'example'), [
        4,
        9,
        14,
        19,
        24,
        29,
      ]);
      expect(select(TelegramSearchFilter.music, 'draft'), [
        5,
        10,
        15,
        20,
        25,
        30,
      ]);
    },
  );

  test(
    'M30 history search combines sender or media with hidden rows and local text',
    () async {
      final engine = FakeTdEngine(loggedIn: true);
      engine.addChat(
        10,
        'History',
        messages: [
          for (var i = 1; i <= 40; i++)
            FakeTdEngine.message(
              id: i,
              chatId: 10,
              outgoing: i == 1,
              content: {
                '@type': 'messageDocument',
                'caption': {'text': i == 2 ? 'hidden' : 'βeta'},
                'document': {
                  'file_name': '$i.txt',
                  'document': {'id': i, 'size': 42},
                },
              },
            ),
        ],
      );
      final client = TelegramClient(
        engine: engine,
        keys: const TelegramApiKeys(1, 'fixture'),
        databaseKey: 'fixture',
        databaseDirectory: 'unused',
        filesDirectory: 'unused',
      );
      addTearDown(client.dispose);
      await client.start();
      await Future<void>.delayed(Duration.zero);
      client.mods.hiddenWords = ['hidden'];
      expect(await client.openChat(10), isTrue);
      final page = client.searchHistory(client.chats[10]!)!;
      final requests = engine.requests.length;
      final mine = await page.search(
        ' ΒETA ',
        filter: TelegramSearchFilter.mine,
        stillCurrent: () => true,
      );
      expect(mine!.rows.single.id, 1);
      expect(mine.total, 39);
      final files = await page.search(
        '2.TXT',
        filter: TelegramSearchFilter.files,
        stillCurrent: () => true,
      );
      expect(files!.rows.map((r) => r.id), [32, 22, 12]);
      final pending = page.search(
        '',
        filter: TelegramSearchFilter.files,
        stillCurrent: () => true,
      );
      page.close();
      expect(await pending, isNull);
      expect(engine.requests.length, requests);
    },
  );
}

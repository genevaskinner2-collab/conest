import 'dart:io';

import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_photo.dart';
import 'package:conest/src/ui/telegram_photo.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'support/fake_td_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('M30 photo variants favor resolution within local decode budgets', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramPhoto.native, mode == '1');
    final content = TgContent.parse({
      '@type': 'messagePhoto',
      'photo': {
        'sizes': [
          {
            'width': 64,
            'height': 64,
            'photo': {'id': 7, 'size': 2000},
          },
          {
            'width': 300,
            'height': 200,
            'photo': {'id': 2, 'size': 1200},
          },
          {
            'width': 400,
            'height': 500,
            'photo': {'id': 0, 'size': 4000},
          },
          {
            'width': 10000,
            'height': 10000,
            'photo': {'id': 8, 'size': 10000},
          },
          {
            'width': 500,
            'height': 400,
            'photo': {'id': 9, 'size': TelegramPhoto.bytes + 1},
          },
          {
            'photo': {'id': '0x10', 'size': 9999},
          },
        ],
      },
    });
    expect(content.file?.id, 2);
    expect(TelegramPhoto.select([(11, 200, 0, 0), (12, 201, 0, 0)]), 1);
    expect(TelegramPhoto.select([(11, 200, 0, 400)]), isNull);
    expect(TelegramPhoto.select(List.filled(17, (1, 1, 1, 1))), isNull);
    expect(TelegramPhoto.dimensions(200, 100), isTrue);
    expect(TelegramPhoto.dimensions(10000, 5000), isFalse);
  });

  test(
    'M30 restricted photos cannot open through general attachment actions',
    () {
      final ordinary = {
        '@type': 'messagePhoto',
        'photo': {
          'sizes': [
            {
              'photo': {
                'id': 2,
                'size': 200,
                'local': {
                  'path': 'private/photo.jpg',
                  'is_downloading_completed': true,
                },
              },
            },
          ],
        },
      };
      final candidate = TgContent.parse(ordinary);
      expect(candidate.file?.downloaded, isTrue);
      expect(TgContent.parse({...ordinary, 'is_secret': true}).file, isNull);
      final target = TgMessage.parse({
        ...FakeTdEngine.message(id: 42, chatId: 10, content: ordinary),
        'self_destruct_type': {'@type': 'messageSelfDestructTypeImmediately'},
      })!;
      expect(target.content.file, isNull);
      expect(target.copyWith(content: candidate).content.file, isNull);
      for (final path in ['p' * 4097, 'a\u0000b']) {
        expect(
          candidate.file!.withProgress({
            'local': {'path': path, 'is_downloading_completed': true},
          }).path,
          isNull,
        );
      }
    },
  );

  test(
    'M30 decode only a bounded frame in this account and cancel stale work',
    () async {
      final area = await Directory.systemTemp.createTemp('tg-photo-');
      addTearDown(() => area.delete(recursive: true));
      final root = await Directory(p.join(area.path, 'files')).create();
      final data = img.encodeJpg(img.Image(width: 4096, height: 8));
      final photo = await File(
        p.join(root.path, 'photo.jpg'),
      ).writeAsBytes(data);
      final foreign = await File(
        p.join(area.path, 'other.jpg'),
      ).writeAsBytes(data);
      expect(await TelegramPhoto.localPath(root.path, foreign.path), isNull);
      if (!Platform.isWindows) {
        final link = await Link(p.join(root.path, 'link')).create(foreign.path);
        expect(await TelegramPhoto.localPath(root.path, link.path), isNull);
      }
      final image = await decodeTelegramPhoto(
        root.path,
        photo.path,
        () => true,
      );
      expect(image, isNotNull);
      addTearDown(image!.dispose);
      expect((image.width, image.height), (2048, 4));
      var calls = 0;
      expect(
        await decodeTelegramPhoto(root.path, photo.path, () => ++calls < 3),
        isNull,
      );
      expect(calls, 3);
    },
  );
}

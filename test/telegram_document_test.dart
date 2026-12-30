import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/telegram/telegram_document.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'M30 temporary Android viewing copies fit the same limits in both backends',
    () {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramDocument.native, mode == '1');
      const cap = 512 << 20;
      const reserve = 128 << 20;
      final allow = TelegramDocument.allow;
      for (final suffix in [
        'apk',
        'exe',
        'pdf.',
        '../',
        '7Z',
        'url',
        'html',
        'jar',
        '\u0170df',
        'pdf\u0000',
      ]) {
        expect(allow(suffix, 1, 0, 0, cap), isFalse, reason: suffix);
      }
      expect(allow('pdf', cap, 0, 0, cap + reserve), isTrue);
      expect(allow('7z', 1, cap - 1, 7, reserve + 1), isTrue);
      expect(allow('7z', 1, cap - 1, 8, reserve + 1), isFalse);
      expect(allow('docx', 1, cap, 0, reserve + 1), isFalse);
      expect(allow('txt', 1, 0, 0, reserve), isFalse);
      expect(allow('txt', 1, -1, 0, reserve + 1), isFalse);
      expect(allow('mp4', 0x7fffffffffffffff, 0, 0, cap), isFalse);
      expect(allow('mp3', 0, 0, 0, cap), isFalse);
    },
  );

  late Directory root, cache, copies;
  late File original;
  late Uint8List payload;
  late List<(String, int)> grants;
  late bool active;

  group('M30 Android Telegram viewing copies', () {
    setUp(() async {
      final area = await Directory.systemTemp.createTemp('tg-open-');
      addTearDown(() => area.delete(recursive: true));
      root = await Directory(p.join(area.path, 'files')).create();
      cache = await Directory(p.join(area.path, 'cache')).create();
      copies = await Directory(p.join(cache.path, 'telegram-open')).create();
      payload = Uint8List(174231)
        ..[0] = 77
        ..[174230] = 83;
      original = await File(p.join(root.path, '77.bin')).writeAsBytes(payload);
      active = true;
      grants = [];
    });

    Future<bool> open({
      String? path,
      String name = '../../sender.PDF',
      int? size,
      bool Function()? current,
      Future<int> Function(String)? free,
      Future<void> Function(String, int)? grant,
    }) => TelegramDocument.open(
      root: root.path,
      path: path ?? original.path,
      name: name,
      expectedSize: size ?? payload.length,
      current: current ?? () => active,
      cache: () async => cache,
      freeBytes: free ?? (_) async => 1 << 30,
      grant: grant ?? (token, bytes) async => grants.add((token, bytes)),
    );

    test(
      'desktop viewers require a local file with its own supported suffix',
      () async {
        final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
        if (mode != null) expect(TelegramDocument.nativeSuffix, mode == '1');
        final local = await original.copy(p.join(root.path, 'report 2.PDF'));
        final foreign = await original.copy(p.join(cache.path, 'other.pdf'));
        for (final (name, accepted) in [
          ('Report.pdf', true),
          ('Report.xls', false),
          ('Report.exe', false),
        ]) {
          final opened = await TelegramDocument.desktopUri(
            root.path,
            local.path,
            payload.length,
            expectedName: name,
          );
          expect(opened != null, accepted);
        }
        final uri = await TelegramDocument.desktopUri(
          root.path,
          local.path,
          payload.length,
        );
        expect(uri, Uri.file(await local.resolveSymbolicLinks()));
        for (final suffix in [
          'lnk',
          'desktop',
          'exe',
          'apk',
          'bat',
          'jar',
          'url',
          'hta',
        ]) {
          final wrong = await original.copy(
            p.join(root.path, 'report.pdf.$suffix'),
          );
          expect(
            await TelegramDocument.desktopUri(
              root.path,
              wrong.path,
              payload.length,
            ),
            isNull,
            reason: suffix,
          );
        }
        expect(
          await TelegramDocument.desktopUri(
            root.path,
            foreign.path,
            payload.length,
          ),
          isNull,
        );
        expect(
          await TelegramDocument.desktopUri(root.path, local.path, 7),
          isNull,
        );
        if (!Platform.isWindows) {
          final link = await Link(
            p.join(root.path, 'copy.pdf'),
          ).create(foreign.path);
          expect(
            await TelegramDocument.desktopUri(
              root.path,
              link.path,
              payload.length,
            ),
            isNull,
          );
        }
      },
    );

    test('only a new opaque token and verified length reach Android', () async {
      expect(await open(), isTrue);
      final (token, size) = grants.single;
      expect(token, matches(RegExp(r'^[0-9a-f]{32}\.pdf$')));
      expect(size, payload.length);
      expect(await File(p.join(copies.path, token)).readAsBytes(), payload);
      expect(await original.readAsBytes(), payload);
      expect(await open(), isTrue);
      expect(grants.last.$1, isNot(token));
      expect(await copies.list().length, 2);
    });

    test(
      'permission changes while copying remove only the temporary copy',
      () async {
        final prior = await File(
          p.join(copies.path, 'prior'),
        ).writeAsString('keep');
        var seenCopy = false;
        expect(
          await open(
            current: () {
              seenCopy = copies.listSync().length > 1;
              return !seenCopy;
            },
          ),
          isFalse,
        );
        expect(seenCopy, isTrue);
        expect(grants, isEmpty);
        expect(await copies.list().length, 1);
        expect(await prior.readAsString(), 'keep');
        expect(await original.readAsBytes(), payload);
      },
    );

    test(
      'failed or concurrent requests retire without a second grant',
      () async {
        final entered = Completer<void>();
        final released = Completer<void>();
        final first = open(
          grant: (token, bytes) async {
            entered.complete();
            await released.future;
            throw StateError('no viewer');
          },
        );
        await entered.future;
        expect(await open(), isFalse);
        expect(grants, isEmpty);
        released.complete();
        expect(await first, isFalse);
        expect(await copies.list().isEmpty, isTrue);
        expect(await original.readAsBytes(), payload);
        expect(await open(), isTrue);
      },
    );

    test(
      'unknown disk budget, wrong size and executable types are refused',
      () async {
        expect(await open(free: (_) async => 0), isFalse);
        expect(await open(size: 1), isFalse);
        expect(await open(name: 'note.txt.APK'), isFalse);
        expect(await open(name: 'missing'), isFalse);
        expect(
          await open(
            free: (_) async {
              active = false;
              return 1 << 30;
            },
          ),
          isFalse,
        );
        expect(await copies.list().isEmpty, isTrue);
        expect(grants, isEmpty);
      },
    );

    test(
      'foreign accounts and redirected cache roots cannot be used',
      () async {
        final other = await File(
          p.join(cache.path, 'foreign'),
        ).writeAsBytes(payload);
        expect(await open(path: other.path), isFalse);
        if (!Platform.isWindows) {
          final link = await Link(p.join(root.path, 'link')).create(other.path);
          expect(await open(path: link.path), isFalse);
          await copies.delete();
          await Link(copies.path).create(root.path);
          expect(await open(), isFalse);
        }
        expect(
          await root.list(followLinks: false).length,
          Platform.isWindows ? 1 : 2,
        );
        expect(grants, isEmpty);
      },
    );
  });
}

import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('group text and filename stay separate across search pages', () {
    final rows = [
      ('early', 'январь 2', null),
      ('split', 'ЯНВАРЬ', '2.pdf'),
      ('file', 'other', '2-Январь.pdf'),
      ('matching', 'январь 2', '2 январь'),
      for (var i = 0; i < 62; i++) ('filler', 'unrelated', null),
    ];
    Iterable<String> ids(int limit) => searchTimeline(
      rows,
      '  ЯНВАРЬ  2 ',
      limit: limit,
      body: (row) => row.$2,
      fileName: (row) => row.$3,
    ).map((row) => row.$1);
    expect(ids(64), ['matching', 'file', 'early']);
    expect(ids(2), ['matching', 'file']);
    expect(ids(0), isEmpty);
  });

  test(
    'the native search mask preserves all row positions and forced hits',
    () {
      final scanner = ConversationSearch(['file', 'я']);
      try {
        final expected =
            Platform.environment['CONEST_CONVERSATION_SEARCH_NATIVE'];
        if (expected != null) expect(scanner.isNative, expected == '1');
        scanner.add('Я · FILE');
        scanner.add('filename');
        scanner.add('я');
        scanner.add(null);
        scanner.add('');
        scanner.add('file Я');
        expect(scanner.take(), 41);
        for (var i = 0; i < 63; i++) {
          scanner.add(i == 62 ? 'яя : File' : 'different');
        }
        expect(scanner.full, isTrue);
        expect(scanner.take(), 1 << 62);
        expect(scanner.full, isFalse);
        scanner.add('FILE');
        expect(scanner.take(), 0);
      } finally {
        scanner.dispose();
      }
    },
  );

  test('native and portable windows agree with the original dialog', () {
    final random = Random(20261229);
    const tokens = [
      'Я',
      'z',
      '😀',
      '🙂',
      '\ud800',
      '\udc00',
      'A',
      'a',
      'İ',
      'Σ',
      'Ж',
    ];
    String sample(int length) => List.generate(
      length,
      (_) => tokens[random.nextInt(tokens.length)],
    ).join();
    for (var round = 0; round < 40; round++) {
      final terms = [
        sample(1).toLowerCase(),
        sample(1 + round % 3).toLowerCase(),
      ];
      final scanner = ConversationSearch(terms);
      try {
        for (var batch = 0; batch < 5; batch++) {
          final count = random.nextInt(63) + 1;
          var expected = 0;
          for (var i = 0; i < count; i++) {
            final row = i == 2 ? null : sample(random.nextInt(128));
            scanner.add(row);
            if (row == null || terms.every(row.toLowerCase().contains)) {
              expected |= 1 << i;
            }
          }
          expect(scanner.take(), expected);
        }
      } finally {
        scanner.dispose();
      }
    }
  });

  test('long queries and bodies retain their complete text semantics', () {
    for (final terms in [
      ['x', 'abc'],
      ['x' * 2049],
      List.filled(33, 'abc'),
      [''],
    ]) {
      final scanner = ConversationSearch(terms);
      try {
        for (final row in [
          '',
          'x' * 16384,
          'Abc ${'x' * 17000}',
          'xAbC',
          'ß',
        ]) {
          scanner.add(row);
          expect(
            scanner.take(),
            terms.every(row.toLowerCase().contains) ? 1 : 0,
          );
        }
      } finally {
        scanner.dispose();
      }
    }
  });
}

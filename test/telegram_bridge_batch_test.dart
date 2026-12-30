import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

class _Wake implements Timer {
  _Wake(this.run);
  final void Function() run;
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

Map<String, Object?> _row(int id, [String text = 'message']) => {
  'type': 'tgx',
  'chat': '10',
  'id': '$id',
  'text': text,
};

int _size(Object batch) => utf8.encode(jsonEncode(batch)).length;

void main() {
  setUpAll(() {
    final mode =
        Platform.environment['CONEST_TELEGRAM_BRIDGE_BATCH_NATIVE'] ??
        Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramBridgePolicy.nativeBatches, mode == '1');
  });

  late List<Map<String, Object?>> sent;
  late List<_Wake> timers;
  late TelegramBridgeBatcher queue;
  void start({int bytes = 1024, int count = 20, void Function()? afterSend}) {
    queue = TelegramBridgeBatcher(
      maxChars: bytes,
      maxItems: count,
      timer: (_, callback) {
        final wake = _Wake(callback);
        timers.add(wake);
        return wake;
      },
      send: (batch) {
        sent.add(batch);
        afterSend?.call();
      },
    );
    addTearDown(queue.dispose);
  }

  List<String> ids() => [
    for (final batch in sent)
      for (final row in batch['items'] as List) row['id'] as String,
  ];

  setUp(() {
    sent = [];
    timers = [];
  });

  for (final sample in ['\u0001' * 120, 'Ж' * 300, '🪶' * 150]) {
    test(
      'M30 bridge includes encoded bytes for character ${sample.runes.first}',
      () {
        start();
        for (var i = 1; i <= 5; i++) {
          queue.add(_row(i, sample));
        }
        queue.flush();
        expect(ids(), ['1', '2', '3', '4', '5']);
        expect(sent.map(_size), everyElement(lessThanOrEqualTo(1024)));
        expect(sent, hasLength(5));
      },
    );
  }

  test('M30 exact envelope boundary includes separators and wrapper once', () {
    final budget = _size({
      'type': 'tgx',
      'items': [_row(1), _row(2)],
    });
    start(bytes: budget);
    queue.add(_row(1));
    expect(sent, isEmpty);
    queue.add(_row(2));
    expect(sent, hasLength(1));
    expect(_size(sent.single), budget);
    expect(ids(), ['1', '2']);
    expect(queue.pending, 0);
  });

  test('M30 bridge wire lengths agree with the sync JSON encoder', () {
    final random = Random(774);
    final alphabet = [
      for (var i = 0; i <= 128; i++) i,
      0x7ff,
      0x800,
      0x2028,
      0x2029,
      0xd7ff,
      0xd800,
      0xdbff,
      0xdc00,
      0xdfff,
      0xe000,
      0xffff,
      0x1fab6,
    ];
    String text() => String.fromCharCodes([
      for (var i = 0; i < 80; i++) alphabet[random.nextInt(alphabet.length)],
    ]);
    for (var sample = 0; sample < 100; sample++) {
      final items = [
        for (var i = 0; i < 3; i++)
          {
            ..._row(i, text()),
            'title': text(),
            'from': text(),
            'saved': sample.isEven,
            'out': i.isOdd,
          },
      ];
      final bytes = _size({'type': 'tgx', 'items': items});
      for (final delta in [-1, 0, 1]) {
        final batches = <Map<String, Object?>>[];
        final batcher = TelegramBridgeBatcher(
          send: batches.add,
          timer: (_, callback) => _Wake(callback),
          maxChars: bytes + delta,
        );
        for (final item in items) {
          batcher.add(item);
        }
        expect(
          batches,
          hasLength(1 - delta),
          reason: 'sample $sample, delta $delta',
        );
        batcher.flush();
        expect(
          batches.map(_size),
          everyElement(lessThanOrEqualTo(bytes + delta)),
        );
        expect(batches.expand((b) => b['items'] as List), items);
        batcher.dispose();
      }
    }
  });

  test('M30 a grant callback can withdraw work before any handoff', () {
    start();
    var review = true;
    queue.add(
      _row(1),
      ownerCurrent: () {
        if (review) {
          review = false;
          queue.withdraw(10, 2);
        }
        return true;
      },
    );
    queue.add(_row(2));
    queue.flush();
    expect(sent, isEmpty);
    expect(queue.pending, 1);
    timers.last.run();
    expect(ids(), ['1']);
  });

  test('M30 outbound batches respect the receiving item cap', () {
    start(bytes: 32768, count: 100);
    for (var i = 0; i < 104; i++) {
      queue.add(_row(i));
    }
    queue.flush();
    expect(sent.map((b) => (b['items'] as List).length), [50, 50, 4]);
    expect(ids(), [for (var i = 0; i < 104; i++) '$i']);
    expect(
      () => TelegramBridgeBatcher(send: sent.add, maxItems: 0),
      throwsRangeError,
    );
    expect(
      () => TelegramBridgeBatcher(send: sent.add, maxChars: 0),
      throwsRangeError,
    );
  });

  test('M30 a retired bridge timer cannot flush a later burst', () {
    start();
    queue.add(_row(1));
    final retired = timers.single;
    queue.flush();
    queue.add(_row(2));
    retired.run();
    expect(ids(), ['1']);
    expect(queue.pending, 1);
    timers.last.run();
    expect(ids(), ['1', '2']);
  });

  test(
    'M30 a reentrant handoff leaves subsequent events on their own timer',
    () {
      start(
        count: 2,
        afterSend: () {
          if (sent.length == 1) queue.add(_row(3));
        },
      );
      queue.add(_row(1));
      queue.add(_row(2));
      expect(ids(), ['1', '2']);
      expect(queue.pending, 1);
      timers.last.run();
      expect(ids(), ['1', '2', '3']);
    },
  );

  test(
    'M30 withdrawal at handoff suppresses an already measured second piece',
    () {
      start(afterSend: () => queue.withdraw(10, 2));
      queue.add(_row(1, 'Ж' * 300));
      queue.add(_row(2, 'Ж' * 300));
      queue.flush();
      expect(ids(), ['1']);
      expect(queue.pending, 0);
    },
  );
}

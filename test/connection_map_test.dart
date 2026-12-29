import 'package:conest/src/connection_map.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 12);
  final earlier = now.subtract(const Duration(minutes: 1));

  test('a delayed copy cannot overwrite newer reports or create writes', () {
    final book = ReportedLinkBook();
    bool apply(DateTime sent, String status) => book.apply(
      'a',
      {'b': status, 'unknown': 'twoWay'},
      known: {'b'},
      sentAt: sent,
      now: now,
    );
    expect(apply(now, 'twoWay'), isTrue);
    expect(apply(earlier, 'failing'), isFalse);
    expect(apply(now, 'twoWay'), isFalse);
    expect(book.current(now)['a']!.keys, ['b']);
    expect(book.current(now)['a']!['b']!.status, LinkStatus.twoWay);
    expect(apply(now, 'failing'), isTrue);
    expect(book.current(now)['a']!['b']!.status, LinkStatus.failing);
    expect(book.current(now, knownTo: (_) => {}), isEmpty);
    expect(book.forget('b'), isTrue);
    expect(book.forget('b'), isFalse);
    expect(book.toJson(now), isEmpty);
  });

  test('seven-day boundary holds through restore and clock changes', () {
    final book = ReportedLinkBook();
    final expired = now.subtract(const Duration(days: 7));
    expect(
      book.apply('a', {'b': 'twoWay'}, known: {'b'}, sentAt: expired, now: now),
      isFalse,
    );
    expect(
      book.apply(
        'a',
        {'b': 'twoWay'},
        known: {'b'},
        sentAt: now.add(const Duration(days: 1)),
        now: now,
      ),
      isTrue,
    );
    expect(book.current(now)['a']!['b']!.at, now);
    final saved = book.toJson(now);
    final restored = ReportedLinkBook()..load(saved, now);
    expect(restored.toJson(now), saved);
    final later = now.add(const Duration(days: 7));
    expect(restored.current(later), isEmpty);
    expect(restored.toJson(later), isEmpty);
    restored.load(saved, later);
    expect(restored.current(now), isEmpty);
    restored.load(saved, earlier);
    expect(restored.current(now), isEmpty);
  });

  test('leaving a shared group retires a link on the next report', () {
    final book = ReportedLinkBook();
    bool apply(Set<String> known, DateTime sentAt) => book.apply(
      'a',
      {'b': 'twoWay', 'self': 'inboundOnly'},
      known: known,
      sentAt: sentAt,
      now: now,
    );
    expect(apply({'self', 'b'}, now), isTrue);
    expect(apply({'self'}, earlier), isTrue);
    final restored = ReportedLinkBook()..load(book.toJson(now), now);
    expect(restored.current(now)['a']!.keys, ['self']);
    expect(apply({'self'}, now), isFalse);
  });

  test('reports stay bounded and unknown statuses leave no rows', () {
    final book = ReportedLinkBook();
    final payload = {for (var i = 0; i < 32; i++) 'b$i': 'twoWay'};
    final known = payload.keys.toSet();
    expect(
      book.apply(
        'a',
        {...payload, 'b32': 'twoWay'},
        known: known,
        sentAt: now,
        now: now,
      ),
      isFalse,
    );
    expect(
      book.apply(
        'a',
        {'b0': 'unknown-status'},
        known: known,
        sentAt: now,
        now: now,
      ),
      isFalse,
    );
    for (var i = 0; i < 65; i++) {
      book.apply('a$i', payload, known: known, sentAt: now, now: now);
    }
    final visible = book.current(now);
    expect(visible.length, 64);
    expect(visible.containsKey('a0'), isFalse);
    expect(visible.values.every((rows) => rows.length == 32), isTrue);
  });
}

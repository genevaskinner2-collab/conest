import 'package:conest/src/group_history_text_burst.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime.utc(2026, 12, 27);
  DateTime at(int milliseconds) =>
      start.add(Duration(milliseconds: milliseconds));
  late GroupHistoryTextBurst burst;

  setUp(() => burst = GroupHistoryTextBurst('first', start));

  test('a repeated ID never extends the idle deadline', () {
    for (var i = 0; i < 10; i++) {
      expect(burst.join(at(90 * i), 'first'), isNull);
    }
    expect(burst.join(at(1000), 'second'), isNull);
  });

  test('one extension in a sustained burst, bounded from the first text', () {
    final second = at(999);
    final delay = burst.join(second, 'second');
    expect(delay, const Duration(seconds: 2));
    expect(
      second.add(delay!).difference(start),
      lessThan(const Duration(seconds: 3)),
    );
    for (var i = 0; i < 100; i++) {
      expect(burst.join(at(999 + i * 10), 'next-$i'), isNull);
    }
  });

  test('a prior ordinary reason prevents a later extension', () {
    expect(burst.join(at(250), null), isNull);
    expect(burst.join(at(500), 'second'), isNull);
  });

  for (final (joined, remaining) in [(700, 300), (1000, 0), (1500, 0)]) {
    test(
      'an ordinary reason at ${joined}ms restores the original deadline',
      () {
        expect(burst.join(at(500), 'second'), const Duration(seconds: 2));
        expect(burst.join(at(joined), null), Duration(milliseconds: remaining));
        expect(burst.join(at(joined), 'third'), isNull);
      },
    );
  }

  test('clock rollback cannot extend a pending scan', () {
    expect(burst.join(at(-1), 'second'), isNull);
  });
}

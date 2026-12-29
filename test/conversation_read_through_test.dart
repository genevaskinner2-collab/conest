import 'package:conest/src/conversation_read_through.dart';
import 'package:flutter_test/flutter_test.dart';

DateTime _at(int value) =>
    DateTime.fromMicrosecondsSinceEpoch(value, isUtc: true);

void main() {
  test('crossed reads cannot cover a delivery between the two receipts', () {
    for (final points in [
      [(100, 8), (80, 10)],
      [(80, 10), (100, 8)],
    ]) {
      final reads = ReadThrough();
      for (final (created, signed) in points) {
        reads.note('chat', 'A', _at(created), _at(signed));
      }
      bool covered(int created, int arrived) =>
          reads.covers('chat', 'A', _at(created), _at(arrived));
      expect(covered(100, 8), isTrue);
      expect(covered(70, 10), isTrue);
      expect(covered(90, 9), isFalse);
      reads.note('chat', 'A', _at(70), _at(7));
      expect(covered(90, 9), isFalse);
      reads.note('chat', 'A', _at(100), _at(10));
      expect(covered(90, 9), isTrue);
      expect(covered(101, 9), isFalse);
      expect(covered(90, 11), isFalse);
    }
  });

  test('reader clocks, group keys and profile resets remain separate', () {
    final reads = ReadThrough();
    final at = _at(1);
    reads.note('chat', 'A', at, at);
    reads.note('chat|A', 'B', at, at, group: true);
    expect(reads.covers('chat', 'B', at, at), isFalse);
    expect(reads.covers('chat', 'A', at, at, group: true), isFalse);
    expect(reads.covers('chat', 'A|B', at, at, group: true), isFalse);
    expect(reads.covers('chat|A', 'B', at, at, group: true), isTrue);
    reads.clear();
    expect(reads.covers('chat', 'A', at, at), isFalse);
    expect(reads.covers('chat|A', 'B', at, at, group: true), isFalse);
  });

  test('excess unordered reads or excess senders only evict observations', () {
    final reads = ReadThrough();
    for (var i = 0; i < 50; i++) {
      reads.note('chat', 'A', _at(i), _at(-i));
    }
    expect(reads.covers('chat', 'A', _at(42), _at(-42)), isTrue);
    expect(reads.covers('chat', 'A', _at(41), _at(-41)), isFalse);
    expect(reads.covers('chat', 'A', _at(49), _at(-42)), isFalse);
    for (var i = 0; i < 1024; i++) {
      reads.note('group', '$i', _at(i), _at(i), group: true);
    }
    expect(reads.covers('chat', 'A', _at(42), _at(-42)), isFalse);
    expect(reads.covers('group', '0', _at(0), _at(0), group: true), isTrue);
  });
}

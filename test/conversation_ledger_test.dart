import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_mutation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'seen snapshots keep their exact FIFO order across wraps and restore',
    () {
      final native = Platform.environment['CONEST_LEDGER_NATIVE'];
      if (native != null) expect(SeenLedger.native, native == '1');
      final ledger = SeenLedger();
      var rows = <String>[];
      final expected = <String>[];
      final frozen = <(List<String>, String)>[];
      for (var i = 0; i < 2200; i++) {
        final id = 'msg-$i';
        rows = ledger.observe(rows, id, 517);
        expected.add(id);
        if (expected.length > 517) {
          expected.removeRange(0, expected.length - 466);
        }
        if (i % 127 == 0) frozen.add((rows, jsonEncode(expected)));
        if (i % 211 == 0) ledger.restore(rows);
        expect(identical(ledger.observe(rows, id, 517), rows), isTrue);
        expect(ledger.contains(expected.first), isTrue);
        if (i >= expected.length) {
          expect(ledger.contains('msg-${i - expected.length}'), isFalse);
        }
      }
      expect(rows, expected);
      for (final (snapshot, encoded) in frozen) {
        expect(jsonEncode(snapshot), encoded);
      }
      final legacy = ['x', 'a', 'x', 'b'];
      ledger.restore(legacy);
      final split = ledger.observe(legacy, 'c', 4);
      expect(split, ['a', 'x', 'b', 'c']);
      expect(ledger.contains('x'), isTrue);
      expect(ledger.observe(split, 'd', 0), isEmpty);
      expect(ledger.contains('x'), isFalse);
    },
  );

  test(
    'digest refresh and FIFO expiry preserve JSON order across compactions',
    () {
      final random = Random(31129);
      final expected = {for (var i = 0; i < 270; i++) 'key-$i': 'old'};
      var actual = Map<String, String>.of(expected);
      final snapshots = <(Map<String, String>, String)>[];
      for (var i = 0; i < 1600; i++) {
        final cap = i == 1199
            ? 0
            : i < 900
            ? 194
            : 48;
        final key = 'key-${random.nextInt(300)}';
        final value = 'digest-$i';
        expected.remove(key);
        expected[key] = value;
        while (expected.length > cap) {
          expected.remove(expected.keys.first);
        }
        actual = SeenLedger.recordDigest(actual, key, value, cap);
        expect(actual.length, expected.length);
        expect(actual[key], expected[key]);
        if (i % 61 == 0) snapshots.add((actual, jsonEncode(expected)));
        if (i % 128 == 0) expect(actual.keys, expected.keys);
      }
      for (final (page, text) in snapshots) {
        expect(jsonEncode(page), text);
      }
    },
  );

  test('only owned histories can be encoded twice by the vault worker', () {
    final ids = ['old'];
    final digests = {'old': 'first'};
    final source = UnmodifiableListView(ids);
    final view = MapView(digests);
    expect(SeenLedger.owns(source), isFalse);
    expect(SeenLedger.owns(view), isFalse);
    final ledger = SeenLedger();
    final list = ledger.observe(source, 'next', 100);
    final map = SeenLedger.recordDigest(view, 'next', 'last', 100);
    ids[0] = 'external';
    digests['old'] = 'external';
    expect(SeenLedger.owns(list), isTrue);
    expect(SeenLedger.owns(map), isTrue);
    expect(list, ['old', 'next']);
    expect(map, {'old': 'first', 'next': 'last'});
    expect(jsonEncode(list), '["old","next"]');
    expect(jsonEncode(map), '{"old":"first","next":"last"}');
  });
}

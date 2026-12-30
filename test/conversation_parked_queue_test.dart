import 'dart:io';
import 'dart:math';

import 'package:conest/src/conversation_parked_plan.dart';
import 'package:flutter_test/flutter_test.dart';

ParkedFact _fact(
  String sender,
  int bytes, {
  int micros = 0,
  int replays = 0,
  bool duplicate = false,
}) => (
  sender: sender,
  bytes: bytes,
  age: Duration(microseconds: micros),
  replays: replays,
  duplicate: duplicate,
);

List<ParkedFact>? _project(List<ParkedFact> rows, [ParkedFact? incoming]) =>
    retainParked(rows, incoming: incoming, facts: (row) => row);

// An independent reference for the deployed duplicate-before-eviction
// semantics. Keep the exact original order, including repeated senders.
List<ParkedFact>? _reference(List<ParkedFact> rows, ParkedFact? incoming) {
  bool valid(ParkedFact row) =>
      row.bytes > 0 &&
      row.bytes <= 65536 &&
      row.replays >= 0 &&
      row.replays < 3 &&
      row.age < const Duration(hours: 24);
  if (incoming == null) return rows.where(valid).toList();
  if (!valid(incoming)) return null;
  if (rows.any((row) => row.duplicate && valid(row))) return rows;
  final kept = [incoming];
  final totals = {incoming.sender: incoming.bytes};
  var total = incoming.bytes;
  for (final row in rows.reversed) {
    if (!valid(row)) continue;
    final sum = (totals[row.sender] ?? 0) + row.bytes;
    totals[row.sender] = sum;
    if (sum > 262144) continue;
    total += row.bytes;
    if (total > 2097152) break;
    kept.add(row);
  }
  return kept.reversed.toList();
}

void main() {
  test('parked retention uses the requested library', () {
    final mode = Platform.environment['CONEST_CONVERSATION_PARKED_NATIVE'];
    if (mode != null) expect(nativeParkedQueueAvailable, mode == '1');
  });

  test(
    'an old repeated lease survives later overflows and chunk boundaries',
    () {
      final incoming = _fact('p', 60000);
      final rows = [
        _fact('p', 60000, micros: 123, replays: 2, duplicate: true),
        for (var i = 0; i < 1025; i++) _fact('s$i', 60000),
      ];
      expect(_project(rows, incoming), same(rows));
      rows.first = _fact('p', 60000, replays: 3, duplicate: true);
      final projected = _project(rows, incoming)!;
      expect(projected, _reference(rows, incoming));
      expect(projected.last, incoming);
      expect(projected, hasLength(34));
      expect(_project(rows, _fact('p', 65537)), isNull);
    },
  );

  test('loading retires invalid leases without changing the quota order', () {
    final rows = [
      _fact('p', 500, micros: -1),
      _fact('p', 500, micros: 86400000000),
      _fact('p', 500, replays: 3),
      for (var i = 0; i < 600; i++) _fact('p', 65536, replays: 2),
    ];
    expect(_project(rows), _reference(rows, null));
    final kept = _project(rows)!;
    expect(_project(kept), same(kept));
    expect(_project(kept, _fact('p', 65536)), hasLength(4));
  });

  test('seeded mixed queues keep the same sender and global cutoffs', () {
    final random = Random(123022);
    for (var i = 0; i < 250; i++) {
      final incoming = _fact('s0', random.nextInt(65536) + 1);
      final rows = List<ParkedFact>.generate(random.nextInt(1600), (n) {
        final sender = 's${random.nextInt(18)}';
        final duplicate = i % 9 == 0 && n == 1;
        return _fact(
          duplicate ? 's0' : sender,
          duplicate ? incoming.bytes : random.nextInt(i.isEven ? 128 : 66000),
          micros: [0, -1, 86399999999, 86400000000][random.nextInt(4)],
          replays: random.nextInt(5) - 1,
          duplicate: duplicate,
        );
      });
      final immutable = List<ParkedFact>.unmodifiable(rows);
      for (final next in [null, incoming]) {
        final expected = _reference(immutable, next);
        final actual = _project(immutable, next);
        expect(actual, expected, reason: 'sample $i admission=${next != null}');
        if (identical(expected, immutable)) expect(actual, same(immutable));
      }
    }
  });
}

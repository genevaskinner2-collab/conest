import 'dart:io';
import 'dart:math';

import 'package:conest/src/group_departure.dart';
import 'package:flutter_test/flutter_test.dart';

GroupDepartureFacts _facts({
  int parents = 16,
  int eligible = 0x8001,
  int pinned = 0x8000,
  int projected = 0x8000,
  int automatic = 1,
  int left = 0,
  bool direct = false,
  bool repaired = false,
  bool revoked = true,
}) => (
  parents: parents,
  eligible: eligible,
  pinned: pinned,
  projected: projected,
  automatic: automatic,
  left: left,
  direct: direct,
  repaired: repaired,
  revoked: revoked,
);

// Keep this independent of both mask implementations. Enumerate applicable
// parents as the journal did before batching the grant.
GroupDeparturePlan _expected(
  List<GroupDepartureFacts> rows,
  bool sibling,
  bool suspended,
) {
  final required = <int>[];
  for (final (index, row) in rows.indexed) {
    final parents = [
      for (var i = 0; i < row.parents; i++)
        if (row.eligible & (1 << i) != 0) 1 << i,
    ];
    final departed = parents.where((bit) => row.pinned & bit != 0);
    final changed = parents.where((bit) => row.automatic & bit != 0);
    if (departed.isEmpty && changed.isEmpty) continue;
    final left = changed.any((bit) => row.left & bit != 0);
    if (row.direct || (departed.isNotEmpty && !left && row.repaired)) {
      required.add(index);
      continue;
    }
    if (sibling &&
        suspended &&
        !left &&
        departed.every((bit) => row.projected & bit == 0) &&
        (departed.isNotEmpty || row.revoked)) {
      continue;
    }
    return (verdict: GroupDepartureVerdict.deny, selected: <int>[]);
  }
  return (
    verdict: suspended && required.isEmpty
        ? GroupDepartureVerdict.checkProvisional
        : GroupDepartureVerdict.checkSelected,
    selected: required,
  );
}

void main() {
  test('M29 loads the requested signed departure backend', () {
    final expected = Platform.environment['CONEST_DEPARTURE_NATIVE'];
    if (expected != null) {
      expect(GroupDepartureCore.nativeAvailable, expected == '1');
    }
  });

  test('M29 every transition on the same grant must be fenced', () {
    final repaired = _facts(repaired: true);
    final direct = _facts(direct: true, left: 1);
    final earlier = _facts(eligible: 0, direct: true);
    GroupDeparturePlan plan(List<GroupDepartureFacts> rows) =>
        GroupDepartureCore.plan(rows, sibling: true, suspended: true);
    expect(plan([earlier, repaired, direct]).selected, [1, 2]);
    expect(plan([earlier]).verdict, GroupDepartureVerdict.checkProvisional);
    final live = _facts(eligible: 1);
    expect(plan([live]).verdict, GroupDepartureVerdict.checkProvisional);
    expect(plan([live, direct]).selected, [1]);
    for (final unsafe in [
      _facts(),
      _facts(left: 1, repaired: true),
      _facts(eligible: 1, revoked: false),
      _facts(eligible: 1, left: 1),
    ]) {
      expect(plan([direct, unsafe]).verdict, GroupDepartureVerdict.deny);
      expect(plan([unsafe, repaired]).verdict, GroupDepartureVerdict.deny);
    }
  });

  test('M29 malformed parent facts cannot truncate or grant access', () {
    for (final row in [
      _facts(parents: 0),
      _facts(parents: 17),
      _facts(parents: 15),
      _facts(eligible: 0x10000),
      _facts(eligible: -1),
      _facts(projected: 1),
      _facts(left: 2),
      _facts(direct: true, repaired: true),
    ]) {
      for (final plan in [
        GroupDepartureCore.plan,
        GroupDepartureCore.compatibility,
      ]) {
        expect(
          plan([row], sibling: true, suspended: true).verdict,
          GroupDepartureVerdict.deny,
        );
      }
    }
  });

  test('M29 limits never discard a late denial or split a grant', () {
    for (final length in [1024, 1025, 2048, 4097]) {
      final rows = List.filled(length, _facts(direct: true));
      GroupDeparturePlan run() =>
          GroupDepartureCore.plan(rows, sibling: true, suspended: true);
      expect(run().selected, orderedEquals(List.generate(length, (i) => i)));
      rows.last = _facts();
      expect(run().verdict, GroupDepartureVerdict.deny);
    }
  });

  test('M29 one provisional decision covers a long suspended grant', () {
    final provisional = _facts(eligible: 1);
    final rows = List.filled(3073, provisional);
    GroupDeparturePlan run() =>
        GroupDepartureCore.plan(rows, sibling: true, suspended: true);
    expect(run().verdict, GroupDepartureVerdict.checkProvisional);
    // Both the first and the final batches remain provisional.
    rows[1024] = _facts(repaired: true);
    rows[2047] = _facts(direct: true, left: 1);
    expect(run().selected, [1024, 2047]);
    rows[1023] = _facts(direct: true);
    rows[2048] = _facts(repaired: true);
    rows.last = _facts(direct: true);
    final expected = _expected(rows, true, true);
    expect(run().selected, expected.selected);
    expect(run().verdict, expected.verdict);
    for (final index in [0, 1023, 1024, 2048, 3072]) {
      final saved = rows[index];
      for (final invalid in [_facts(), _facts(eligible: 0x10000)]) {
        rows[index] = invalid;
        final result = run();
        expect(result.verdict, GroupDepartureVerdict.deny);
        expect(result.selected, isEmpty);
      }
      rows[index] = saved;
    }
  });

  test('M29 inactive transitions cannot split ordinary grants', () {
    final inactive = _facts(eligible: 0, automatic: 0, revoked: false);
    final rows = List.filled(2049, inactive);
    GroupDeparturePlan run() =>
        GroupDepartureCore.plan(rows, sibling: false, suspended: false);
    expect(run().verdict, GroupDepartureVerdict.checkSelected);
    expect(run().selected, isEmpty);
    rows[0] = _facts(direct: true, automatic: 0, revoked: false);
    rows.last = _facts(repaired: true, automatic: 0, revoked: false);
    expect(run().selected, [0, 2048]);
    rows[1024] = _facts(automatic: 0, revoked: false);
    expect(run().verdict, GroupDepartureVerdict.deny);
  });

  test('M29 1500 grants agree with direct parent enumeration', () {
    final random = Random(122739);
    for (var sample = 0; sample < 1500; sample++) {
      final sibling = random.nextBool();
      final suspended = random.nextBool();
      final rows = List.generate(random.nextInt(14), (_) {
        final count = 1 + random.nextInt(16);
        int mask() => random.nextInt(1 << count);
        final pinned = mask();
        final automatic = sibling ? mask() : 0;
        final direct = random.nextBool();
        return _facts(
          parents: count,
          eligible: mask(),
          pinned: pinned,
          projected: mask() & pinned,
          automatic: automatic,
          left: mask() & automatic,
          direct: direct,
          repaired: !direct && random.nextBool(),
          revoked: sibling && random.nextBool(),
        );
      });
      final expected = _expected(rows, sibling, suspended);
      for (final plan in [
        GroupDepartureCore.plan,
        GroupDepartureCore.compatibility,
      ]) {
        final actual = plan(rows, sibling: sibling, suspended: suspended);
        expect(actual.verdict, expected.verdict, reason: 'sample $sample');
        expect(actual.selected, expected.selected, reason: 'sample $sample');
      }
    }
  });

  test('M29 measure whole departure decisions in one call per grant', () {
    final rows = List.generate(
      16,
      (i) => _facts(eligible: i.isOdd ? 1 : 0x8001, direct: i.isEven),
    );
    int measure(int count) {
      var selected = 0;
      for (var i = 0; i < count; i++) {
        selected += GroupDepartureCore.plan(
          rows,
          sibling: true,
          suspended: true,
        ).selected.length;
      }
      return selected;
    }

    expect(measure(1000), 8000);
    const samples = 10000;
    final watch = Stopwatch()..start();
    final selected = measure(samples);
    watch.stop();
    expect(selected, 8 * samples);
    // ignore: avoid_print
    print(
      'M29_DEPARTURE native=${GroupDepartureCore.nativeAvailable} '
      'grants=$samples transitions=${rows.length} us=${watch.elapsedMicroseconds}',
    );
  });
}

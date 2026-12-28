import 'dart:io';
import 'dart:math';

import 'package:conest/src/group_account_member.dart';
import 'package:conest/src/group_authority_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 27);
  const day = Duration(hours: 24);
  const tick = Duration(microseconds: 1);
  final threshold = now.subtract(day);

  GroupOwnerProjection? decide({
    int size = 4,
    Set<String> projected = const {'phone', 'laptop'},
    List<String> effective = const ['laptop', 'tablet', 'mobile'],
    GroupAccountRole role = GroupAccountRole.member,
    bool newer = false,
    bool revoked = false,
    Map<String, DateTime> seen = const {},
  }) => GroupAuthorityCore.ownerProjection(
    groupSize: size,
    ownerId: 'owner',
    projected: projected,
    effective: effective,
    role: role,
    newerList: newer,
    newRevocations: revoked,
    now: now,
    firstSeen: (id) => seen[id],
  );

  test('M29 owner projection uses the selected library generation', () {
    final mode = Platform.environment['CONEST_OWNER_PROJECTION_NATIVE'];
    if (mode != null) {
      expect(GroupAuthorityCore.isOwnerNative, mode == '1');
    }
    if (GroupAuthorityCore.isOwnerNative) {
      expect(GroupAuthorityCore.isNative, isTrue);
    }
    expect(decide()!.added, ['tablet', 'mobile']);
  });

  test('M29 removals make room before ordered sibling projection', () {
    final full = decide(size: 16)!;
    expect(full.removed, {'phone'});
    expect(full.added, ['tablet']);
    expect(full.pin, isTrue);
    expect(full.wakeAt, isNull);
    // The tablet took the only free slot. Newer evidence can still be
    // pinned even though this record cannot add the remaining sibling.
    for (final newer in [false, true]) {
      for (final revoked in [false, true]) {
        final next = decide(
          size: 16,
          projected: {'laptop', 'tablet'},
          newer: newer,
          revoked: revoked,
        )!;
        expect(next.removed, isEmpty);
        expect(next.added, isEmpty);
        expect(next.pin, newer || revoked);
      }
    }
    final allGone = decide(effective: [])!;
    expect(allGone.removed, {'phone', 'laptop'});
    expect(allGone.pin, isTrue);
    expect(
      decide(projected: {'owner', 'phone'}, role: GroupAccountRole.owner),
      isNull,
    );
  });

  for (final role in [
    GroupAccountRole.owner,
    GroupAccountRole.admin,
    GroupAccountRole.moderator,
  ]) {
    test('M29 $role promotes at the exact 24 hour boundary', () {
      final retained = role == GroupAccountRole.owner ? 'owner' : 'laptop';
      final plan = decide(
        role: role,
        projected: {retained},
        effective: [retained, 'later', 'unseen', 'due', 'next', 'invalid'],
        seen: {
          'later': now.add(day),
          'due': threshold,
          'next': threshold.add(tick),
          'invalid': DateTime.fromMillisecondsSinceEpoch(
            8640000000000000,
            isUtc: true,
          ),
        },
      )!;
      expect(plan.added, ['due']);
      expect(plan.removed, isEmpty);
      expect(plan.wakeAt, now.add(tick));
      expect(plan.pin, isTrue);
      final waiting = decide(
        role: role,
        projected: {retained},
        effective: [retained, 'unseen', 'next'],
        seen: {'next': threshold.add(tick)},
        newer: true,
      )!;
      expect(waiting.added, isEmpty);
      expect(waiting.wakeAt, now.add(tick));
      expect(waiting.pin, isFalse);
    });
  }

  test('M29 old and new mask positions both preserve the high bit', () {
    final members = ['owner', for (var i = 1; i < 16; i++) 'd$i'];
    final updated = [...members.take(15), 'next'];
    final selected = decide(
      size: 16,
      projected: members.toSet(),
      effective: updated,
      role: GroupAccountRole.owner,
      seen: {'next': threshold},
    )!;
    expect(selected.added, ['next']);
    expect(selected.removed, {'d15'});
    final paused = decide(
      size: 16,
      projected: members.toSet(),
      effective: updated,
      role: GroupAccountRole.owner,
      seen: {'next': threshold.add(tick)},
    )!;
    expect(paused.added, isEmpty);
    expect(paused.wakeAt, now.add(tick));
    expect(paused.removed, {'d15'});
    expect(paused.pin, isTrue);
  });

  test('M29 malformed projection sizes never yield a partial record', () {
    expect(() => decide(size: 17), throwsStateError);
    expect(() => decide(size: 1), throwsStateError);
    expect(() => decide(size: 2), throwsStateError);
    expect(
      () => decide(effective: [for (var i = 0; i < 17; i++) 'slot$i']),
      throwsStateError,
    );
  });

  test('M29 bounded owner decisions match ordered certificate selection', () {
    final random = Random(290033);
    for (var sample = 0; sample < 1500; sample++) {
      final size = 1 + random.nextInt(16);
      final role = GroupAccountRole.values[random.nextInt(4)];
      final owner = role == GroupAccountRole.owner;
      final count = random.nextInt(size);
      final projected = {
        if (owner) 'owner',
        for (var i = 0; i < count; i++) 'd$i',
      };
      final candidates = [
        if (owner) 'owner',
        for (var i = 0; i < 23; i++) 'd$i',
      ]..shuffle(random);
      final effective = candidates.take(random.nextInt(17)).toList();
      final seen = {
        for (final id in effective)
          if (random.nextBool())
            id: threshold.add(Duration(microseconds: random.nextInt(31) - 15)),
      };
      final newer = random.nextBool();
      final revoked = random.nextBool();
      final result = decide(
        size: size,
        projected: projected,
        effective: effective,
        role: role,
        seen: seen,
        newer: newer,
        revoked: revoked,
      );
      final removed = projected.where((id) => !effective.contains(id)).toSet();
      if (removed.contains('owner')) {
        expect(result, isNull);
        continue;
      }
      final waiting = <DateTime>[];
      final ready = <String>[];
      for (final id in effective.where((id) => !projected.contains(id))) {
        if (role == GroupAccountRole.member) {
          ready.add(id);
        } else if (seen[id] case final first?) {
          if (now.difference(first) < day) {
            waiting.add(first.add(day));
          } else {
            ready.add(id);
          }
        }
      }
      waiting.sort();
      final capacity = 16 - size + removed.length;
      final pin =
          revoked ||
          removed.isNotEmpty ||
          (ready.isNotEmpty && (newer || capacity > 0));
      expect(result!.removed, removed);
      expect(result.added, ready.take(capacity));
      expect(result.pin, pin);
      expect(result.wakeAt, waiting.firstOrNull);
    }
  });
}

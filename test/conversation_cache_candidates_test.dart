import 'dart:io';

import 'package:conest/src/conversation_cache_plan.dart';
import 'package:flutter_test/flutter_test.dart';

DateTime _at(int us) => DateTime.fromMicrosecondsSinceEpoch(us, isUtc: true);

CacheClaim _claim(
  String name,
  String content,
  int time, {
  bool pinned = false,
}) => (alias: name, content: content, accessed: _at(time), pinned: pinned);

void main() {
  test('cache candidate ABI matches the selected image', () {
    final native = Platform.environment['CONEST_CACHE_CANDIDATES_NATIVE'];
    if (native != null) expect(nativeCacheCandidatesAvailable, native == '1');
  });

  test(
    'one protected name retains every copy even when the name is missing',
    () async {
      for (final held in ['old', 'new', 'shared', 'pin']) {
        final result = await cacheCandidates(
          [
            _claim('old', 'shared', 100),
            _claim('new', 'shared', 500, pinned: held == 'pin'),
            _claim('other', 'separate', 300),
          ],
          const [
            CacheObservation.file('old', 6),
            CacheObservation.file('shared', 6),
            CacheObservation.file('separate', 7),
            CacheObservation.file('unknown', 9),
          ],
          reserved: {held},
          unclaimed: 10,
        );
        expect(result?.used, 38);
        expect(result?.oldest, [(index: 2, accessedUs: 300)], reason: held);
      }
    },
  );

  test(
    'latest access orders aliases, whole groups and legacy IDs together',
    () async {
      final result = await cacheCandidates(
        [
          _claim('old', 'same', -5),
          _claim('last', 'same', 8),
          _claim('legacy', 'legacy', -3),
        ],
        [
          const CacheObservation.file('same', 11),
          CacheObservation.group(_at(7), 12),
          const CacheObservation.file('old', 11),
          const CacheObservation.file('legacy', 3),
          CacheObservation.group(_at(-4), 0),
        ],
        reserved: const {},
        unclaimed: 2,
      );
      expect(result?.used, 39);
      expect(result?.oldest, [
        (index: 3, accessedUs: -3),
        (index: 1, accessedUs: 7),
        (index: 0, accessedUs: 8),
        (index: 2, accessedUs: 8),
      ]);
    },
  );

  test(
    'ambiguous legacy names preserve both targets in either order',
    () async {
      for (final conflict in [
        [_claim('a', 'b', 1), _claim('a', 'c', 2)],
        [_claim('a', 'b', 1), _claim('b', 'c', 2)],
        [_claim('a', 'b', 1), _claim('b', 'a', 2)],
      ]) {
        for (final claims in [conflict, conflict.reversed.toList()]) {
          final plan = await cacheCandidates(
            [...claims, _claim('legacy', 'b', 10)],
            const [
              CacheObservation.file('a', 1),
              CacheObservation.file('b', 1),
              CacheObservation.file('c', 1),
              CacheObservation.file('legacy', 1),
            ],
            reserved: const {},
            unclaimed: 0,
          );
          expect(plan?.oldest, isEmpty);
          expect(plan?.used, 4);
        }
      }
    },
  );

  test('large sweep retains all pins across the worker boundary', () async {
    const n = 8192;
    final input = [
      for (var i = 0; i < n; i++)
        _claim('alias$i', 'same', i, pinned: i == n - 1),
    ];
    final files = [
      for (var i = 0; i < n; i++) CacheObservation.file('alias$i', 2),
      CacheObservation.group(_at(0), 30),
    ];
    final held = cacheCandidates(
      List.of(input),
      files,
      reserved: const {},
      unclaimed: 0,
    );
    input.last = _claim('alias-last', 'same', n);
    final free = await cacheCandidates(
      input,
      files,
      reserved: const {},
      unclaimed: 0,
    );
    expect((await held)?.oldest, [(index: n, accessedUs: 0)]);
    expect(free?.used, n * 2 + 30);
    expect(free?.oldest, hasLength(n));
    expect(free?.oldest.first, (index: n, accessedUs: 0));
    expect(free?.oldest.last, (index: n - 2, accessedUs: n));
  });

  test('a retired owner cannot apply a pending inventory', () async {
    var live = true;
    final pending = cacheCandidates(
      [_claim('file', 'content', 8)],
      List.filled(4096, CacheObservation.group(_at(7), 3)),
      reserved: const {},
      unclaimed: 0,
      current: () => live,
    );
    live = false;
    expect(await pending, isNull);
  });

  test(
    'empty, negative and overflowing sizes never authorize deletion',
    () async {
      final empty = await cacheCandidates(
        const [],
        const [],
        reserved: const {},
        unclaimed: 5,
      );
      expect(empty?.used, 5);
      expect(empty?.oldest, isEmpty);
      for (final bytes in [-1, 0x7fffffffffffffff]) {
        final plan = await cacheCandidates(
          [_claim('a', 'key', 0)],
          [CacheObservation.file('key', bytes)],
          reserved: const {},
          unclaimed: 1,
        );
        expect(plan, isNull);
      }
    },
  );
}

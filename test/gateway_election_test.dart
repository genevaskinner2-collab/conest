import 'dart:io';
import 'dart:math';

import 'package:conest/src/transfer/gateway_election.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const near = RouteScore(heardAgo: Duration(minutes: 1), direct: true);
  const far = RouteScore(heardAgo: Duration(minutes: 5));
  const gone = RouteScore();

  test('M45 gateway observations reject future and expired reports', () {
    final mode = Platform.environment['CONEST_MESH_GATEWAY_NATIVE'];
    if (mode != null) expect(gatewayRankingNative, mode == '1');
    final now = DateTime.utc(2026, 12, 29);
    const tick = Duration(microseconds: 1);
    final future = now.add(tick);
    final stale = RouteScore.local(now, future, future);
    expect(stale.inReach, isFalse);
    expect(stale.direct, isFalse);
    final invalid = RouteScore(heardAgo: -tick);
    expect(invalid.inReach, isFalse);
    expect(RouteScore.fromJson(invalid.toJson()).inReach, isFalse);
    final heard = now.subtract(RouteScore.reachWindow);
    final direct = now.subtract(const Duration(minutes: 2));
    expect(RouteScore.local(now, heard, direct).inReach, isTrue);
    expect(
      RouteScore.local(now, heard.subtract(tick), direct).inReach,
      isFalse,
    );
    expect(RouteScore.local(now, heard, direct).direct, isFalse);
    expect(RouteScore.local(now, future, direct.add(tick)).direct, isTrue);
    expect(
      electGateway('clock', {'old': stale, 'current': far}, current: 'old'),
      'current',
    );
  });

  test('M45 one gateway turn per device even with duplicate local rows', () {
    final a = String.fromCharCodes([65, 66]);
    final b = String.fromCharCodes([65, 66]);
    expect(identical(a, b), isFalse);
    final scores = Map<String, RouteScore>.identity()
      ..[a] = near
      ..['c'] = far
      ..[b] = gone;
    expect(rankGateways('t', scores), ['c', 'AB']);
    expect(electGateway('t', scores, current: a), 'c');
    expect(passOnDelay('c', [a, b, 'c']), const Duration(seconds: 2));
    expect(passOnDelay('absent', [a, b]), const Duration(seconds: 2));
  });

  test('M45 gateway order and incumbent match previous clients', () {
    final random = Random(453);
    for (var sample = 0; sample < 256; sample++) {
      final target = 'target-$sample';
      final n = 1 + sample % 18;
      final ids = List.generate(n, (i) => 'device-$i')..shuffle(random);
      final scores = {
        for (final id in ids)
          id: sample % 5 == 0
              ? far
              : RouteScore(
                  heardAgo: random.nextBool() ? Duration.zero : null,
                  direct: random.nextBool(),
                  rttMs: [null, 0.0, -0.0, 0.25, 0.5, 1e9][random.nextInt(6)],
                  mains: random.nextBool(),
                  desktop: random.nextBool(),
                  metered: random.nextBool(),
                ),
      };
      int tie(String id) => sha256
          .convert('$target|$id'.codeUnits)
          .bytes
          .take(4)
          .fold(0, (a, b) => a << 8 | b);
      final expected = ids.toList()
        ..sort((a, b) {
          final x = scores[a]!, y = scores[b]!;
          for (final diff in [
            (y.inReach ? 1 : 0).compareTo(x.inReach ? 1 : 0),
            (y.direct ? 1 : 0).compareTo(x.direct ? 1 : 0),
            (x.rttMs ?? 1e9).compareTo(y.rttMs ?? 1e9),
            (y.mains ? 1 : 0).compareTo(x.mains ? 1 : 0),
            (y.desktop ? 1 : 0).compareTo(x.desktop ? 1 : 0),
            (x.metered ? 1 : 0).compareTo(y.metered ? 1 : 0),
            tie(a).compareTo(tie(b)),
            a.compareTo(b),
          ]) {
            if (diff != 0) return diff;
          }
          return 0;
        });
      expect(rankGateways(target, scores), expected);
      final current = ids.last;
      final top = scores[expected.first]!;
      final held = scores[current]!;
      final replace =
          top.inReach && (!held.inReach || top.direct && !held.direct);
      expect(
        electGateway(target, scores, current: current),
        replace ? expected.first : current,
      );
    }
  });

  test('in reach beats not, a direct path beats a relayed one', () {
    expect(rankGateways('c', {'a': gone, 'b': far, 'c': near}), [
      'c',
      'b',
      'a',
    ]);
  });

  test('then quicker, mains, desktop, unmetered', () {
    const slow = RouteScore(heardAgo: Duration(minutes: 1), rttMs: 400);
    const quick = RouteScore(heardAgo: Duration(minutes: 1), rttMs: 40);
    expect(rankGateways('t', {'a': slow, 'b': quick}).first, 'b');
    const plain = RouteScore(heardAgo: Duration(minutes: 1));
    const mains = RouteScore(heardAgo: Duration(minutes: 1), mains: true);
    expect(rankGateways('t', {'a': plain, 'b': mains}).first, 'b');
    const metered = RouteScore(heardAgo: Duration(minutes: 1), metered: true);
    expect(rankGateways('t', {'a': metered, 'b': plain}).first, 'b');
  });

  test('every device ranks the same, and ties spread over targets', () {
    final scores = {'a': far, 'b': far, 'c': far};
    expect(rankGateways('x', scores), rankGateways('x', {...scores}));
    final firsts = {
      for (var i = 0; i < 40; i++) rankGateways('target$i', scores).first,
    };
    expect(firsts.length, greaterThan(1));
  });

  test('the gateway does not flap between equals but yields to reach', () {
    final scores = {'a': far, 'b': far};
    final best = rankGateways('t', scores).first;
    final other = best == 'a' ? 'b' : 'a';
    expect(electGateway('t', scores, current: other), other);
    expect(electGateway('t', {...scores, other: gone}, current: other), best);
    expect(electGateway('t', {}, current: 'a'), isNull);
  });

  test('the pass-on wait grows with the place, to a cap', () {
    const ranked = ['a', 'b', 'c', 'd'];
    expect(passOnDelay('a', ranked), Duration.zero);
    expect(passOnDelay('c', ranked), const Duration(seconds: 4));
    expect(passOnDelay('z', ranked), const Duration(seconds: 8));
    expect(
      passOnDelay('d', ranked, step: const Duration(seconds: 10)),
      const Duration(seconds: 15),
    );
  });

  test('a score read from another device is bounded', () {
    final s = RouteScore.fromJson({'heard': -5, 'rtt': 99999999, 'direct': 1});
    expect(s.heardAgo, isNull);
    expect(s.rttMs, isNull);
    expect(s.direct, isFalse);
    expect(RouteScore.fromJson(near.toJson()).inReach, isTrue);
    expect(RouteScore.fromJson('x').inReach, isFalse);
  });
}

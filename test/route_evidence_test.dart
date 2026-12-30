import 'dart:io';
import 'package:conest/src/models.dart';
import 'package:conest/src/route_evidence.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only the correct peer can consume an open probe, once', () {
    final native = Platform.environment['CONEST_PROBES_NATIVE'];
    if (native != null) expect(RouteEvidence.probesNative, native == '1');
    final table = RouteEvidence();
    expect(table.startProbe('', 'id'), isFalse);
    for (var i = 0; i < 64; i++) {
      expect(table.startProbe('alice', 'id$i'), isTrue);
    }
    expect(table.startProbe('bob', 'other'), isFalse);
    expect(table.matchesProbe('bob', 'id1'), isFalse);
    expect(table.finishProbe('bob', 'id1'), isFalse);
    expect(table.matchesProbe('alice', 'id1'), isTrue);
    expect(table.finishProbe('alice', 'id1'), isTrue);
    expect(table.finishProbe('alice', 'id1'), isFalse);
    expect(table.startProbe('bob', 'id0'), isFalse);
    expect(table.startProbe('bob', 'other'), isTrue);
    table.reset();
    expect(table.matchesProbe('bob', 'other'), isFalse);
    expect(table.startProbe('bob', 'id0'), isTrue);
  });

  test('capability refresh and incoming probe budgets are isolated', () {
    final table = RouteEvidence();
    for (var i = 0; i < 45; i++) {
      expect(table.allowReply('a', i, commit: false), isTrue);
    }
    for (var i = 0; i < 30; i++) {
      expect(table.allowReply('a', i, commit: true), isTrue);
    }
    expect(table.allowReply('a', 59999999, commit: true), isFalse);
    expect(table.allowReply('b', 59999999, commit: true), isTrue);
    expect(table.allowReply('a', 60000000, commit: true), isTrue);
    expect(table.allowReply('a', 60000000, commit: false), isFalse);
    expect(table.capabilities('a', 0), CapabilityRequest.send);
    expect(table.capabilities('a', 19999999), CapabilityRequest.pending);
    expect(table.capabilities('a', 20000000), CapabilityRequest.wait);
    expect(table.capabilities('a', 60000000), CapabilityRequest.send);
    expect(table.capabilities('a', 0), CapabilityRequest.send);
    table.reset();
    expect(table.capabilities('a', 1), CapabilityRequest.send);
    expect(table.allowReply('a', 60000000, commit: true), isTrue);
  });

  test('delivery evidence owns confirmations within one profile', () {
    final native = Platform.environment['CONEST_EVIDENCE_NATIVE'];
    if (native != null) expect(RouteEvidence.native, native == '1');
    expect(MessageRoute.values.length, lessThanOrEqualTo(32));
    final routes = RouteEvidence();
    final other = RouteEvidence();
    routes.stored('a|id', 'mail', 1);
    routes.sent('a', 'a|id', 'radio', MessageRoute.meshCore, 1);
    routes.sent('a', 'a|id', 'direct', MessageRoute.irohDirect, 1);
    routes.confirm('a', 'a|id', {MessageRoute.irohRelay});
    routes.sent('a', 'a|id', 'late', MessageRoute.irohDirect, 5);
    expect(routes.confirmed('a|id'), isTrue);
    expect(routes.handedOff('a|id'), isTrue);
    expect(routes.stores('a|id'), isEmpty);
    expect(routes.suspects('a', 8000000), isEmpty);
    expect(routes.suspects('a', 8000001), {'radio'});
    expect(other.confirmed('a|id'), isFalse);
    routes.confirm('a', 'a|id', null);
    expect(routes.suspects('a', 8000001), isEmpty);
    expect(routes.handedOff('a|id'), isFalse);
    routes.stored('a|id', 'late', 999);
    expect(routes.stores('a|id'), isEmpty);
    routes.reset();
    expect(routes.confirmedCount, 0);
    expect(routes.confirmed('a|id'), isFalse);
  });

  test('store freshness survives full batches and clock changes', () {
    final routes = RouteEvidence();
    for (var i = 0; i < 17; i++) {
      routes.stored('a|🌐', '✉️$i', 10);
    }
    routes.stored('a|🌐', '✉️1', 11);
    final all = routes.stores('a|🌐');
    expect(routes.stores('a|🌐', freshAt: 1800000010), {'✉️1'});
    expect(routes.stores('a|🌐', freshAt: 0), isEmpty);
    expect(all.length, 16);
    expect(all, isNot(contains('✉️16')));
    expect(all, contains('✉️15'));
  });

  test(
    'probe failures never demote another peer and expire at the boundary',
    () {
      final routes = RouteEvidence();
      routes.probe('a', 'direct', 8000000, answered: false);
      routes.probe('b', 'direct', 8000000, answered: false);
      routes.probe('a', 'direct', 9000000, answered: true);
      expect(routes.suspects('a', 9000000), isEmpty);
      expect(routes.suspects('b', 600000000), {'direct'});
      expect(routes.suspects('b', 600000001), isEmpty);
      routes.probe('b', 'direct', 10000000, answered: false);
      expect(routes.suspects('b', 0), isEmpty);
      for (var i = 0; i < 2050; i++) {
        routes.confirm('b', 'b|$i', null);
      }
      expect(routes.confirmedCount, 2048);
      expect(routes.confirmed('b|0'), isFalse);
      expect(routes.confirmed('b|2'), isTrue);
    },
  );
}

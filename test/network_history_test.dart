import 'dart:async';
import 'dart:convert';

import 'package:conest/src/models.dart';
import 'package:conest/src/network_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final t0 = DateTime.utc(2026, 10, 16, 12);

  test(
    'bursts of observations apply the latest label and addresses once',
    () async {
      final history = NetworkHistory();
      final first = Completer<List<String>>();
      var reads = 0;
      Future<bool> observe(String label) => history.observe(
        label,
        addresses: () async {
          if (++reads == 1) return first.future;
          return ['10.0.4.20'];
        },
        cost: NetworkCostClass.unmetered,
        now: () => t0,
      );
      final results = [
        observe('wifi'),
        for (var i = 0; i < 30; i++) observe('mobile'),
        observe('ethernet'),
      ];
      expect(reads, 1);
      first.complete(['10.0.3.20']);
      expect((await Future.wait(results)).where((accepted) => accepted), [
        true,
      ]);
      expect(reads, 2);
      expect(history.networks, hasLength(1));
      expect(history.current!.kind, 'ethernet');
      expect(history.current!.label, contains('10.0.4'));
    },
  );

  test(
    'offline and profile changes retire outstanding address listings',
    () async {
      final history = NetworkHistory();
      final gate = Completer<List<String>>();
      Future<bool> observe(String label) => history.observe(
        label,
        addresses: () => gate.future,
        cost: NetworkCostClass.unmetered,
        now: () => t0,
      );
      final first = observe('wifi');
      final second = observe('mobile');
      expect(await observe('none'), isFalse);
      expect(await second, isFalse);
      expect(history.current, isNull);
      history.cancelObservation();
      expect(
        await history.observe(
          'mobile',
          addresses: () async => [],
          cost: NetworkCostClass.metered,
          now: () => t0,
        ),
        isTrue,
      );
      gate.complete(['192.168.3.20']);
      expect(await first, isFalse);
      expect(history.current!.kind, 'mobile');
      expect(history.networks, hasLength(1));
    },
  );

  NetworkRecord home(NetworkHistory history, DateTime at) => history.enter(
    kind: 'wifi',
    lanSubnets: const ['192.168.3'],
    vpn: false,
    cost: NetworkCostClass.unmetered,
    now: at,
  );

  test('the same network is recognised again', () {
    final history = NetworkHistory();
    final first = home(history, t0);
    history.enter(
      kind: 'mobile',
      lanSubnets: const [],
      vpn: false,
      cost: NetworkCostClass.metered,
      now: t0.add(const Duration(hours: 1)),
    );
    final again = home(history, t0.add(const Duration(hours: 2)));
    expect(again.id, first.id);
    expect(again.seenCount, 2);
    expect(again.label, 'Wi-Fi 192.168.3.x');
    expect(history.networks, hasLength(2));
  });

  test('a route a network keeps cutting is blocked there, not elsewhere', () {
    final history = NetworkHistory();
    home(history, t0);
    history.worked('iroh', t0);
    for (var i = 0; i < 3; i++) {
      history.failed('nostr', RouteFailureKind.reset, t0);
    }
    // A peer away on the LAN times out the same way: never "blocked".
    for (var i = 0; i < 5; i++) {
      history.failed('lan', RouteFailureKind.timeout, t0);
    }
    // A relay that refuses (a server problem) is not the network's doing.
    for (var i = 0; i < 5; i++) {
      history.failed('relay:r.example:7667', RouteFailureKind.refused, t0);
    }
    expect(history.blockedHere(), {'nostr'});

    history.enter(
      kind: 'mobile',
      lanSubnets: const [],
      vpn: false,
      cost: NetworkCostClass.metered,
      now: t0,
    );
    expect(history.blockedHere(), isEmpty);

    // Working again lifts it.
    home(history, t0);
    history.worked('nostr', t0.add(const Duration(minutes: 1)));
    expect(history.blockedHere(), isEmpty);
  });

  test('a route that works some of the time is unreliable, not blocked', () {
    final history = NetworkHistory();
    home(history, t0);
    history.worked('nostr', t0);
    for (var i = 0; i < 4; i++) {
      history.failed(
        'nostr',
        RouteFailureKind.timeout,
        t0.add(Duration(minutes: i + 1)),
      );
    }
    history.worked('iroh', t0.add(const Duration(minutes: 6)));
    expect(history.blockedHere(), isEmpty);
    expect(history.unreliableHere(), {'nostr'});
    // A route that only fails is the one that is blocked.
    for (var i = 0; i < 3; i++) {
      history.failed('tor', RouteFailureKind.reset, t0);
    }
    expect(history.blockedHere(), {'tor'});
    expect(history.unreliableHere(), {'nostr'});
  });

  test('one offline contact does not block a route between devices', () {
    final history = NetworkHistory();
    home(history, t0);
    history.worked('nostr', t0);
    for (var i = 0; i < 6; i++) {
      history.failed('iroh', RouteFailureKind.timeout, t0, peer: 'alice');
    }
    expect(history.blockedHere(), isEmpty);
    // The same route failing for several contacts, with no success: blocked.
    history.failed('iroh', RouteFailureKind.timeout, t0, peer: 'bob');
    expect(history.blockedHere(), {'iroh'});
    // A route of a carrier account fails for the account, not a contact.
    history.failed('matrix', RouteFailureKind.dns, t0, peer: 'alice');
    history.failed('matrix', RouteFailureKind.dns, t0, peer: 'alice');
    history.failed('matrix', RouteFailureKind.dns, t0, peer: 'alice');
    expect(history.blockedHere(), {'iroh', 'matrix'});
    // The route's own infrastructure failing (no contact involved) counts.
    final other = NetworkHistory();
    home(other, t0);
    other.worked('nostr', t0);
    for (var i = 0; i < 3; i++) {
      other.failed('iroh', RouteFailureKind.timeout, t0);
    }
    expect(other.blockedHere(), {'iroh'});
  });

  test('only the last day counts', () {
    final history = NetworkHistory();
    home(history, t0);
    for (var i = 0; i < 3; i++) {
      history.failed('nostr', RouteFailureKind.reset, t0);
    }
    history.worked('iroh', t0);
    expect(history.blockedHere(), {'nostr'});
    // A day later the failures are old, and something worked since.
    final later = t0.add(const Duration(hours: 25));
    history.worked('iroh', later);
    expect(history.blockedHere(now: later), isEmpty);
    // An old success does not excuse failures of today.
    history.worked('tor', t0);
    for (var i = 0; i < 3; i++) {
      history.failed('tor', RouteFailureKind.reset, later);
    }
    expect(history.blockedHere(now: later), {'tor'});
    expect(history.unreliableHere(now: later), isEmpty);
  });

  test('nothing is blocked where nothing works at all', () {
    final history = NetworkHistory();
    home(history, t0);
    for (var i = 0; i < 4; i++) {
      history.failed('nostr', RouteFailureKind.dns, t0);
    }
    expect(history.blockedHere(), isEmpty);
  });

  test('history is bounded and forgets what was not seen for long', () {
    final history = NetworkHistory();
    for (var i = 0; i < NetworkHistory.maxNetworks + 10; i++) {
      history.enter(
        kind: 'wifi',
        lanSubnets: ['10.0.$i'],
        vpn: false,
        cost: NetworkCostClass.unmetered,
        now: t0.add(Duration(minutes: i)),
      );
    }
    expect(history.networks, hasLength(NetworkHistory.maxNetworks));
    // The newest are kept.
    expect(history.networks.first.label, contains('10.0.73'));

    home(history, t0.add(const Duration(days: 1)));
    for (var i = 0; i < NetworkHistory.maxRoutes + 5; i++) {
      history.worked('relay:r$i:7667', t0.add(Duration(days: 1, minutes: i)));
    }
    expect(history.current!.routes, hasLength(NetworkHistory.maxRoutes));

    history.enter(
      kind: 'mobile',
      lanSubnets: const [],
      vpn: false,
      cost: NetworkCostClass.metered,
      now: t0.add(const Duration(days: 40)),
    );
    expect(history.networks, hasLength(1));
  });

  test('it survives a restart', () {
    final history = NetworkHistory();
    home(history, t0);
    history.worked('iroh', t0);
    history.failed('tor', RouteFailureKind.tls, t0, peer: 'alice');
    final restored = NetworkHistory.fromJson(
      jsonDecode(jsonEncode(history.toJson())),
    );
    final record = restored.networks.single;
    expect(record.label, 'Wi-Fi 192.168.3.x');
    expect(record.routes['iroh']!.ok, 1);
    expect(record.routes['tor']!.failures[RouteFailureKind.tls], 1);
    expect(record.routes['tor']!.recent.single.kind, RouteFailureKind.tls);
    expect(record.routes['tor']!.recent.single.peer, isNot('alice'));
    expect(NetworkHistory.fromJson('nonsense').networks, isEmpty);
  });

  test('errors are sorted by what the network did', () {
    expect(
      routeFailureKindOf("Failed host lookup: 'relay.example'"),
      RouteFailureKind.dns,
    );
    expect(
      routeFailureKindOf('Connection reset by peer'),
      RouteFailureKind.reset,
    );
    expect(routeFailureKindOf('HandshakeException: …'), RouteFailureKind.tls);
    expect(routeFailureKindOf('Connection refused'), RouteFailureKind.refused);
    expect(
      routeFailureKindOf('Connection timed out'),
      RouteFailureKind.timeout,
    );
    expect(routeFailureKindOf('weird'), RouteFailureKind.other);
  });
}

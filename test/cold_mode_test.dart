import 'dart:async';
import 'dart:io';

import 'package:conest/src/cold_policy.dart';
import 'package:conest/src/cold_mode.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> log;
  late Map<String, ColdTransportMode> modes;

  ColdHandle handle(String id, {bool exempt = false}) => ColdHandle(
    id: id,
    exempt: exempt,
    start: () async => log.add('start $id'),
    stop: () async => log.add('stop $id'),
  );

  ColdMode make({int fetches = 0}) {
    final cold = ColdMode(
      lingerAfterSend: const Duration(milliseconds: 150),
      holdAfterWake: const Duration(milliseconds: 150),
      wakeEvery: (minutes) => Duration(milliseconds: 100 * minutes),
      fetch: () async => log.add('fetch'),
    )..modeOf = (id) => modes[id] ?? ColdTransportMode.cold;
    cold.setHandles([
      handle('iroh'),
      handle('nostr'),
      handle('lan'),
      handle('telegram', exempt: true),
    ]);
    addTearDown(cold.dispose);
    return cold;
  }

  Future<void> settle([int ms = 40]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  setUp(() {
    log = [];
    modes = {};
  });

  test('idle transports are stopped, chat networks are not touched', () async {
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 0);
    expect(log.toSet(), {'stop iroh', 'stop nostr', 'stop lan'});
    expect(cold.upIds, {'telegram'});
  });

  test('the timer wakes them, fetches, and stops them again', () async {
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 5); // 500 ms here
    log.clear();
    await settle(560);
    expect(log, containsAll(['start iroh', 'start nostr', 'start lan']));
    expect(log, contains('fetch'));
    expect(cold.lastCheckedAt, isNotNull);
    expect(cold.upIds, containsAll(['iroh', 'nostr', 'lan']));
    // The hold ends: cold again.
    await settle(200);
    expect(cold.upIds, {'telegram'});
    expect(
      log.where((l) => l.startsWith('stop')).length,
      greaterThanOrEqualTo(3),
    );
  });

  test('manual only: nothing wakes by itself, a refresh does', () async {
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 0);
    log.clear();
    await settle(300);
    expect(log, isEmpty);
    expect(cold.nextCheckAt, isNull);
    await cold.refresh();
    expect(log, contains('start iroh'));
    expect(log, contains('fetch'));
    await settle(260);
    expect(cold.upIds, {'telegram'});
  });

  test('a send wakes only the routes it needs and they go cold after the '
      'linger', () async {
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 0);
    log.clear();
    await cold.wakeFor(['nostr', 'telegram']);
    expect(log, ['start nostr']);
    expect(cold.upIds, {'nostr', 'telegram'});
    await settle(60);
    // A second send extends the stay.
    await cold.wakeFor(['nostr']);
    await settle(120);
    expect(cold.upIds, contains('nostr'));
    await settle(150);
    expect(cold.upIds, {'telegram'});
  });

  test('a transport set to always on stays up, off never starts', () async {
    modes = {
      'iroh': ColdTransportMode.alwaysOn,
      'nostr': ColdTransportMode.off,
    };
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 0);
    expect(cold.upIds, {'iroh', 'telegram'});
    log.clear();
    await cold.wakeFor(['nostr']);
    await cold.refresh();
    expect(log.where((l) => l == 'start nostr'), isEmpty);
    expect(log.where((l) => l == 'stop iroh'), isEmpty);
  });

  test('leaving cold mode starts everything again', () async {
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 0);
    log.clear();
    await cold.configure(active: false, wakeMinutes: 0);
    expect(cold.upIds, {'iroh', 'nostr', 'lan', 'telegram'});
    expect(cold.active, isFalse);
  });

  test('a route in use (a call, a transfer) is not stopped when its stay '
      'ends, and is once it is free', () async {
    final cold = make();
    var callOverIroh = true;
    cold.inUseRecheck = const Duration(milliseconds: 60);
    cold.inUse = (id) => id == 'iroh' && callOverIroh;
    await cold.configure(active: true, wakeMinutes: 0);
    await cold.wakeFor(['iroh', 'nostr']);
    await settle(260); // The 150 ms stay is over.
    expect(cold.upIds, contains('iroh'));
    expect(cold.upIds, isNot(contains('nostr')));
    callOverIroh = false;
    await settle(150);
    expect(cold.upIds, isNot(contains('iroh')));
  });

  test('replacing the handles during a stay neither loses the stay nor the '
      'state: the route still stops and starts again', () async {
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 0);
    await cold.wakeFor(['nostr']);
    // The controller syncs on every network change: new handle objects.
    cold.setHandles([
      handle('iroh'),
      handle('nostr'),
      handle('lan'),
      handle('telegram', exempt: true),
    ]);
    expect(cold.upIds, contains('nostr'));
    await settle(260);
    expect(cold.upIds, {'telegram'});
    log.clear();
    await cold.wakeFor(['nostr']);
    expect(log, ['start nostr']);
    expect(cold.isCold('lan'), isTrue);
    expect(cold.isCold('nostr'), isFalse);
    expect(cold.isCold('telegram'), isFalse);
  });

  test('something awaiting a retry wakes cold mode between the checks, '
      'also with checks only on request', () async {
    final cold = make();
    cold.retryEvery = const Duration(milliseconds: 100);
    DateTime? due;
    cold.retryDue = () => due;
    await cold.configure(active: true, wakeMinutes: 0);
    log.clear();
    await settle(250);
    expect(log, isEmpty);
    // A message is waiting for its receipt.
    due = DateTime.now().add(const Duration(milliseconds: 50));
    cold.rearm();
    await settle(300);
    expect(log, containsAll(['start iroh', 'fetch']));
    // Nothing waits any more: no further wakes.
    due = null;
    await settle(250);
    log.clear();
    await settle(300);
    expect(log, isEmpty);
  });

  test('a route in use with nothing moving is let go after the deferral '
      'cap, and does not keep a timer going for ever', () async {
    final cold = make();
    cold.inUseRecheck = const Duration(milliseconds: 40);
    cold.maxDeferral = const Duration(milliseconds: 200);
    cold.inUse = (_) => true; // Stuck: reports in use for ever.
    await cold.configure(active: true, wakeMinutes: 0);
    await cold.wakeFor(['iroh']);
    await settle(150); // Stay over; deferred.
    expect(cold.upIds, contains('iroh'));
    await settle(400);
    expect(cold.upIds, isNot(contains('iroh')));
    log.clear();
    await settle(300);
    expect(log, isEmpty, reason: 'it kept checking');
  });

  test('a retry wake runs the retry and holds no route', () async {
    final cold = make();
    cold.retryEvery = const Duration(milliseconds: 80);
    var retries = 0;
    cold.retryDue = () => DateTime.now();
    cold.retryWake = () async => retries++;
    await cold.configure(active: true, wakeMinutes: 0);
    log.clear();
    await settle(400);
    expect(retries, greaterThanOrEqualTo(2));
    expect(log, isEmpty, reason: 'a retry wake started routes: $log');
    expect(cold.upIds, {'telegram'});
  });

  test('wake minutes are normalized to the choices', () {
    expect(normalizeColdWakeMinutes(30), 30);
    expect(normalizeColdWakeMinutes(0), 0);
    expect(normalizeColdWakeMinutes(7), defaultColdWakeMinutes);
    expect(normalizeColdWakeMinutes(null), defaultColdWakeMinutes);
    expect(ColdTransportMode.parse('nonsense'), ColdTransportMode.cold);
  });

  test('retry backoff shares the earliest check and caps at thirty', () {
    final native = Platform.environment['CONEST_COLD_NATIVE'];
    if (native != null) expect(nativeColdPolicyAvailable, native == '1');
    final last = DateTime.utc(2026, 12, 1);
    final check = last.add(const Duration(minutes: 25));
    int? due(int round, DateTime? at) => coldDeadline(
      check: at,
      retry: last,
      last: last,
      spacing: const Duration(minutes: 1),
      round: round,
    );
    expect(
      due(0, null),
      last.add(const Duration(minutes: 1)).microsecondsSinceEpoch,
    );
    expect(
      due(4, check),
      last.add(const Duration(minutes: 16)).microsecondsSinceEpoch,
    );
    expect(due(6, check), check.microsecondsSinceEpoch);
    expect(
      due(7, null),
      last.add(const Duration(minutes: 30)).microsecondsSinceEpoch,
    );
    expect(
      coldRoute(
        ColdPolicy.idle,
        up: true,
        held: false,
        inUse: true,
        age: const Duration(microseconds: 98),
        cap: const Duration(microseconds: 100),
        step: const Duration(seconds: 1),
      ),
      2,
    );
  });

  test(
    'concurrent sends await one slow start and retain a reply window',
    () async {
      final starting = Completer<void>();
      final allow = Completer<void>();
      final route = handle('lan')
        ..start = () async {
          log.add('start lan');
          starting.complete();
          await allow.future;
        };
      final cold = make()..setHandles([route]);
      await cold.configure(active: true, wakeMinutes: 0);
      var sent = 0;
      Future<void> send() async {
        await cold.wakeFor(['lan'], linger: const Duration(milliseconds: 45));
        sent++;
      }

      final first = send();
      await starting.future;
      final second = send();
      await settle(75);
      expect(sent, 0);
      allow.complete();
      await Future.wait([first, second]);
      expect(sent, 2);
      expect(log, ['stop lan', 'start lan']);
      expect(cold.upIds, {'lan'});
      await settle(90);
      expect(cold.upIds, isEmpty);
    },
  );

  test('disabling or replacing a profile retires queued work', () async {
    final cold = make();
    await cold.configure(active: true, wakeMinutes: 0);
    log.clear();
    final pending = cold.refresh();
    cold.retire();
    cold.setHandles([handle('lan', exempt: true)]);
    await pending;
    await cold.configure(active: true, wakeMinutes: 0);
    expect(log, isEmpty);
    expect(cold.upIds, {'lan'});
    cold.setHandles([handle('lan'), handle('iroh', exempt: true)]);
    await cold.configure(active: true, wakeMinutes: 0);
    log.clear();
    final blocked = cold.wakeFor(['lan']);
    modes['lan'] = ColdTransportMode.off;
    await cold.configure(active: true, wakeMinutes: 0);
    await blocked;
    expect(log, isEmpty);
    expect(cold.upIds, {'iroh'});
    await cold.configure(active: false, wakeMinutes: 0);
    expect(log, ['start lan']);
  });

  test(
    'refresh joins a pending fetch and disposal suppresses rearming',
    () async {
      final request = Completer<void>();
      var fetches = 0;
      final cold = ColdMode(
        fetch: () {
          fetches++;
          return request.future;
        },
        wakeEvery: (_) => const Duration(milliseconds: 30),
      );
      await cold.configure(active: true, wakeMinutes: 1);
      final first = cold.refresh();
      final second = cold.refresh();
      await settle(75);
      expect(fetches, 1);
      cold.dispose();
      request.complete();
      await Future.wait([first, second]);
      await settle(45);
      expect(fetches, 1);
      expect(cold.nextCheckAt, isNull);
    },
  );
}

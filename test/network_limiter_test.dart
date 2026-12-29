import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/discord/discord_api.dart';
import 'package:conest/src/limits/network_budgets.dart';
import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/matrix_client.dart';
import 'package:conest/src/telegram/telegram_bot_api.dart';
import 'package:conest/src/transport.dart';
import 'package:conest/src/transport_models.dart';
import 'package:flutter_test/flutter_test.dart';

class _CancellableProbe extends LimiterWaitProbe {
  _CancellableProbe({super.ownerWaits});

  final error = const TransportSendCancelled('Cancelled locally.');

  @override
  Object? get queueCancellation => abandoned ? error : null;
}

/// A clock the test moves by hand; timers fire as it passes them.
class _Clock {
  DateTime now = DateTime.utc(2026, 10, 30, 12);
  final List<_FakeTimer> _timers = [];

  Timer timer(Duration after, void Function() callback) {
    final timer = _FakeTimer(now.add(after), callback);
    _timers.add(timer);
    return timer;
  }

  int get pendingTimers => _timers.where((t) => t.isActive).length;

  Future<void> advance(Duration by) async {
    final end = now.add(by);
    while (true) {
      final due =
          _timers.where((t) => t.isActive && !t.at.isAfter(end)).toList()
            ..sort((a, b) => a.at.compareTo(b.at));
      if (due.isEmpty) break;
      final next = due.first;
      now = next.at.isAfter(now) ? next.at : now;
      next.fire();
      _timers.remove(next);
      await _settle();
    }
    now = end;
    await _settle();
  }

  Future<void> _settle() async {
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.at, this._callback);
  final DateTime at;
  final void Function() _callback;
  bool _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }

  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}

NetworkLimiter _limiter(_Clock clock, LimiterBudget budget) =>
    NetworkLimiter(budget, now: () => clock.now, timer: clock.timer);

/// Resolves to when each acquire got its turn, in seconds from [clock]'s
/// start.
Future<void> _note(
  _Clock clock,
  NetworkLimiter limiter,
  List<int> turns, {
  int cost = 1,
  Duration? maxWait,
  LimiterPriority priority = LimiterPriority.interactive,
}) {
  final start = DateTime.utc(2026, 10, 30, 12);
  return limiter
      .acquire(cost: cost, maxWait: maxWait, priority: priority)
      .then((_) => turns.add(clock.now.difference(start).inMilliseconds));
}

void main() {
  const paced = LimiterBudget(
    name: 'test',
    gap: Duration(seconds: 1),
    burst: 2,
    maxQueue: 4,
    maxWait: Duration(seconds: 30),
  );

  group('pacing', () {
    for (final budget in [
      NetworkBudgets.matrix,
      NetworkBudgets.email(),
      NetworkBudgets.email(chatmail: true),
      NetworkBudgets.xmpp,
    ]) {
      test('M45 ${budget.name} frame estimates match pacing', () async {
        final clock = _Clock();
        final limiter = _limiter(clock, budget);
        final gap = budget.gap;
        final burst = budget.burst;
        expect(limiter.projectedWaitFor(burst), Duration.zero);
        expect(limiter.projectedWaitFor(burst + 1), gap);
        final turns = <int>[];
        for (var i = 0; i < burst - 2; i++) {
          await _note(clock, limiter, turns);
        }
        await clock.advance(gap ~/ 2);
        // Two full tokens and a partial refill can serve the first two
        // frames immediately. The next frame waits only half a gap.
        final estimate = limiter.projectedWaitFor(4);
        expect(estimate, gap + gap ~/ 2);
        for (var i = 0; i < 4; i++) {
          unawaited(_note(clock, limiter, turns));
        }
        await clock.advance(estimate);
        expect(turns.length, burst + 2);
        expect(turns.last, (gap * 2).inMilliseconds);
        await clock.advance(gap * (burst + 1));
        expect(limiter.projectedWaitFor(burst + 1), gap);
        expect(clock.pendingTimers, 0);
        limiter.close();
      });
    }

    test('M45 Chatmail admits the exact rolling quota deadline', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, NetworkBudgets.email(chatmail: true));
      const minute = Duration(minutes: 1);
      expect(limiter.projectedWaitFor(50), const Duration(seconds: 15));
      expect(limiter.projectedWaitFor(51), minute);
      expect(limiter.projectedWaitFor(70), minute);
      expect(
        limiter.projectedWaitFor(71),
        minute + const Duration(milliseconds: 500),
      );
      expect(limiter.projectedWaitFor(101), minute * 2);
      final issued = <int>[];
      final pending = [
        for (var i = 0; i < 50; i++) _note(clock, limiter, issued),
      ];
      expect(limiter.projectedWait, minute);
      await expectLater(
        limiter.acquire(maxWait: minute - const Duration(microseconds: 1)),
        throwsA(isA<LimiterRefused>()),
      );
      pending.add(_note(clock, limiter, issued, maxWait: minute));
      await clock.advance(minute);
      await Future.wait(pending);
      expect(issued, hasLength(51));
      expect(issued[49], 15000);
      expect(issued[50], 60000);
      expect(limiter.usedShare, 31 / 50);
      expect(clock.pendingTimers, 0);
      limiter.close();
    });

    test(
      'M45 staggered quota and provider wait overlap without spending',
      () async {
        final clock = _Clock();
        const policy = LimiterBudget(
          name: 'overlap',
          gap: Duration(seconds: 1),
          burst: 2,
          quota: 3,
          window: Duration(seconds: 10),
        );
        final limiter = _limiter(clock, policy);
        await limiter.acquire();
        await clock.advance(const Duration(seconds: 2));
        await limiter.acquire();
        await clock.advance(const Duration(seconds: 2));
        await limiter.acquire();
        limiter.pushedBack(retryAfter: const Duration(seconds: 5));
        final estimates = [
          for (var count = 1; count <= 6; count++)
            limiter.projectedWaitFor(count).inSeconds,
        ];
        expect(estimates, [6, 8, 10, 16, 18, 20]);
        expect(limiter.restRemaining, const Duration(seconds: 5));
        expect(limiter.usedShare, 1);
        expect(limiter.queueLength, 0);
        final issued = <int>[];
        final pending = [
          for (var i = 0; i < 6; i++) _note(clock, limiter, issued),
        ];
        await clock.advance(const Duration(seconds: 20));
        await Future.wait(pending);
        expect(issued, [for (final wait in estimates) (wait + 4) * 1000]);
        limiter.close();
      },
    );

    test('a burst is paced: the burst at once, then one a gap', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, paced);
      final turns = <int>[];
      for (var i = 0; i < 4; i++) {
        unawaited(_note(clock, limiter, turns));
      }
      await clock.advance(Duration.zero);
      expect(turns, [0, 0], reason: 'the burst goes at once');
      await clock.advance(const Duration(seconds: 3));
      expect(turns, [0, 0, 1000, 2000]);
      expect(clock.pendingTimers, 0, reason: 'no timer while idle');
    });

    test('a quota per window holds sends back until it frees', () async {
      final clock = _Clock();
      final limiter = _limiter(
        clock,
        const LimiterBudget(
          name: 'quota',
          quota: 3,
          window: Duration(minutes: 1),
          maxWait: Duration(minutes: 5),
        ),
      );
      final turns = <int>[];
      for (var i = 0; i < 5; i++) {
        unawaited(_note(clock, limiter, turns));
        await clock.advance(Duration.zero);
        await clock.advance(const Duration(seconds: 10));
      }
      await clock.advance(const Duration(minutes: 2));
      // Three at 0, 10, 20 s; the fourth waits for the first to leave the
      // window (60 s), the fifth for the second (70 s).
      expect(turns, [0, 10000, 20000, 60000, 70000]);
    });

    test('a send whose turn is past its deadline is refused at once', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, paced);
      final turns = <int>[];
      for (var i = 0; i < 4; i++) {
        unawaited(_note(clock, limiter, turns));
      }
      await expectLater(
        limiter.acquire(maxWait: const Duration(milliseconds: 500)),
        throwsA(
          isA<LimiterRefused>().having(
            (e) => e.reason,
            'reason',
            LimiterRefusal.wouldWait,
          ),
        ),
      );
    });
  });

  group('a server asking to slow down', () {
    test('FLOOD_WAIT rests the account exactly that long', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, NetworkBudgets.telegram);
      await expectLater(
        limiter.run<void>(
          () async => throw const TelegramBotException(
            'sendMessage',
            429,
            'Too Many Requests: retry after 7',
            retryAfter: 7,
          ),
        ),
        throwsA(isA<TelegramBotException>()),
      );
      expect(limiter.isResting, isTrue);
      expect(limiter.restRemaining, const Duration(seconds: 7));
      final turns = <int>[];
      unawaited(_note(clock, limiter, turns));
      await clock.advance(const Duration(milliseconds: 6900));
      expect(turns, isEmpty, reason: 'not a moment early');
      await clock.advance(const Duration(milliseconds: 100));
      expect(turns, isEmpty, reason: 'then one gap before the first send');
      await clock.advance(const Duration(seconds: 1));
      expect(turns, [8000]);
    });

    test('every chat on the account rests, not just the one that hit it', () {
      final clock = _Clock();
      final limiter = _limiter(clock, NetworkBudgets.matrix);
      limiter.pushedBack(retryAfter: const Duration(seconds: 20));
      expect(
        limiter.projectedWait,
        greaterThanOrEqualTo(const Duration(seconds: 20)),
      );
      expect(limiter.nearLimit, isTrue);
    });

    test(
      'a wait the server did not name doubles the gap, then eases',
      () async {
        final clock = _Clock();
        final limiter = _limiter(clock, NetworkBudgets.nostrRelay);
        expect(limiter.currentGap, const Duration(milliseconds: 200));
        limiter.pushedBack();
        expect(limiter.currentGap, const Duration(milliseconds: 400));
        limiter.pushedBack();
        expect(limiter.currentGap, const Duration(milliseconds: 800));
        limiter.succeeded();
        expect(limiter.currentGap, const Duration(milliseconds: 600));
        for (var i = 0; i < 8; i++) {
          limiter.succeeded();
        }
        expect(limiter.currentGap, const Duration(milliseconds: 200));
      },
    );

    test('a wait is capped, and the servers\' errors all name theirs', () {
      final clock = _Clock();
      final limiter = _limiter(clock, NetworkBudgets.matrix);
      limiter.pushedBack(retryAfter: const Duration(days: 9));
      expect(limiter.restRemaining, const Duration(hours: 24));
      expect(
        serverSlowDownOf(
          const DiscordException(
            '/x',
            429,
            'slow',
            retryAfter: 2.5,
            global: true,
          ),
        ),
        const Duration(milliseconds: 2500),
      );
      expect(
        serverSlowDownOf(
          const MatrixException(
            'slow',
            status: 429,
            errcode: 'M_LIMIT_EXCEEDED',
            retryAfter: Duration(milliseconds: 1500),
          ),
        ),
        const Duration(milliseconds: 1500),
      );
      expect(
        serverSlowDownOf(const DiscordException('/x', 500, 'broken')),
        isNull,
      );
      expect(serverSlowDownOf(StateError('no')), isNull);
    });

    test('queued sends whose deadline the rest passes give way', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, paced);
      await limiter.acquire();
      await limiter.acquire();
      final waiting = limiter.acquire(maxWait: const Duration(seconds: 5));
      final refused = expectLater(waiting, throwsA(isA<LimiterRefused>()));
      limiter.pushedBack(retryAfter: const Duration(minutes: 1));
      await refused;
    });
  });

  test('each network has its own budget', () {
    expect(NetworkBudgets.forKind(TransportKind.telegram), isNotNull);
    expect(NetworkBudgets.forKind(TransportKind.matrix)!.burst, 10);
    expect(NetworkBudgets.forKind(TransportKind.lan), isNull);
    expect(
      NetworkBudgets.forKind(TransportKind.meshtastic)!.costInBytes,
      isTrue,
    );
    expect(NetworkBudgets.forKind(TransportKind.iroh), isNull);
    final chatmail = NetworkBudgets.forKind(
      TransportKind.deltaChat,
      chatmail: true,
    )!;
    final ordinary = NetworkBudgets.forKind(TransportKind.deltaChat)!;
    expect(chatmail.quota, lessThan(60));
    expect(chatmail.window, const Duration(minutes: 1));
    expect(ordinary.window, const Duration(hours: 1));
  });

  group('a conversation burst is paced, never refused', () {
    // 40 sends in 10 s: twenty messages and a group's copies, or a burst of
    // messages with their receipts. A budget may make them wait, but none
    // may be turned away, and all must have had their turn soon after.
    final budgets = <String, LimiterBudget>{
      'Telegram': NetworkBudgets.telegram,
      'Discord': NetworkBudgets.discord,
      'Matrix': NetworkBudgets.matrix,
      'email (chatmail)': NetworkBudgets.email(chatmail: true),
      'email': NetworkBudgets.email(),
      'Nostr relay': NetworkBudgets.nostrRelay,
      'XMPP': NetworkBudgets.xmpp,
      'Conest relay': NetworkBudgets.conestRelay,
      'Tor and the like': NetworkBudgets.generic,
    };
    for (final MapEntry(key: name, value: budget) in budgets.entries) {
      test(name, () async {
        final clock = _Clock();
        final limiter = _limiter(clock, budget);
        final turns = <int>[];
        var refused = 0;
        for (var i = 0; i < 40; i++) {
          unawaited(
            _note(clock, limiter, turns).onError<LimiterRefused>((_, _) {
              refused++;
            }),
          );
          await clock.advance(const Duration(milliseconds: 250));
        }
        await clock.advance(const Duration(minutes: 3));
        expect(refused, 0, reason: '$refused of 40 sends refused');
        expect(turns, hasLength(40));
        expect(
          turns.last,
          lessThan(const Duration(seconds: 55).inMilliseconds),
          reason: 'the last send waited too long',
        );
      });
    }
  });

  group('hostile servers and clocks', () {
    test('a rest does not hand out the whole burst when it ends', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, NetworkBudgets.matrix);
      limiter.pushedBack(retryAfter: const Duration(seconds: 60));
      final turns = <int>[];
      for (var i = 0; i < 4; i++) {
        unawaited(
          _note(clock, limiter, turns, maxWait: const Duration(minutes: 2)),
        );
      }
      await clock.advance(const Duration(seconds: 70));
      // After the rest the bucket is empty: one a gap, not ten at once.
      expect(turns.length, 4);
      expect(turns.first, greaterThanOrEqualTo(60000));
      // Three gaps between four turns (not all four at the same moment).
      expect(
        turns.last - turns.first,
        greaterThanOrEqualTo(NetworkBudgets.matrix.gap.inMilliseconds * 3),
      );
    });

    test('a clock that jumps back does not stall the account', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, paced);
      await limiter.acquire();
      await limiter.acquire();
      clock.now = clock.now.subtract(const Duration(hours: 1));
      final turns = <int>[];
      unawaited(
        _note(clock, limiter, turns, maxWait: const Duration(seconds: 5)),
      );
      await clock.advance(const Duration(seconds: 3));
      expect(turns, hasLength(1));
    });

    test('an absurd retry-after is capped, not trusted', () {
      final clock = _Clock();
      final limiter = _limiter(clock, NetworkBudgets.matrix);
      limiter.pushedBack(retryAfter: const Duration(days: 4000));
      expect(
        limiter.restRemaining,
        lessThanOrEqualTo(const Duration(hours: 24)),
      );
      expect(
        const DiscordException(
          '/x',
          429,
          'x',
          retryAfter: 86400,
          global: true,
        ).slowDownFor,
        const Duration(days: 1),
      );
    });
  });

  group('a full queue', () {
    test(
      'M45 cancellation retires only this attempt across account queues',
      () async {
        final clock = _Clock();
        const policy = LimiterBudget(
          name: 'shared',
          gap: Duration(seconds: 1),
          quota: 4,
        );
        final first = _limiter(clock, policy);
        final second = _limiter(clock, policy);
        await first.acquire();
        await second.acquire();
        final owners = Set<LimiterWaitProbe>.identity();
        final cancelled = _CancellableProbe(ownerWaits: owners);
        final retry = _CancellableProbe(ownerWaits: owners);
        Future<void> queue(NetworkLimiter limiter, LimiterWaitProbe probe) =>
            runZoned(
              () => limiter.acquire(),
              zoneValues: {LimiterWaitProbe.zoneKey: probe},
            );
        final expected = <Future<void>>[];
        void stale(NetworkLimiter owner) {
          expected.add(
            expectLater(
              queue(owner, cancelled),
              throwsA(same(cancelled.error)),
            ),
          );
        }

        stale(first);
        final wanted = queue(first, retry);
        stale(first);
        stale(second);
        expect(first.queueLength, 3);
        expect(second.queueLength, 1);
        expect(clock.pendingTimers, 2);
        expect(owners, {cancelled, retry});
        cancelled.abandoned = true;
        cancelled.abandoned = true;
        expect(owners, {retry});
        expect(first.queueLength, 1);
        expect(second.queueLength, 0);
        expect(clock.pendingTimers, 1);
        expect(first.projectedWait, const Duration(seconds: 2));
        await Future.wait(expected);
        expect(cancelled.waiting, 0);
        expect(retry.waiting, 1);
        await clock.advance(const Duration(seconds: 1));
        await wanted;
        expect(owners, isEmpty);
        expect(first.usedShare, 0.5);
        expect(second.usedShare, 0.25);
        await expectLater(
          queue(second, cancelled),
          throwsA(same(cancelled.error)),
        );
        expect(second.usedShare, 0.25);
        expect(clock.pendingTimers, 0);
        first.close();
        second.close();
      },
    );

    for (final bytes in [false, true]) {
      test(
        'M45 replace a bulk turn only when the new turn fits, bytes=$bytes',
        () async {
          final clock = _Clock();
          final limiter = _limiter(
            clock,
            LimiterBudget(
              name: 'replacement',
              gap: const Duration(seconds: 1),
              maxQueue: 1,
              quota: bytes ? 10 : null,
              window: const Duration(seconds: 20),
              costInBytes: bytes,
            ),
          );
          await limiter.acquire(cost: bytes ? 10 : 1);
          LimiterRefusal? result;
          final cost = bytes ? 8 : 1;
          final bulk = limiter
              .acquire(cost: cost, priority: LimiterPriority.bulk)
              .then<void>(
                (_) => fail('The displaced send took a turn'),
                onError: (Object error) =>
                    result = (error as LimiterRefused).reason,
              );
          final deadline = Duration(seconds: bytes ? 20 : 1);
          await expectLater(
            limiter.acquire(
              cost: cost,
              maxWait: deadline - const Duration(microseconds: 1),
            ),
            throwsA(
              isA<LimiterRefused>()
                  .having((e) => e.reason, 'reason', LimiterRefusal.wouldWait)
                  .having((e) => e.retryIn, 'retryIn', deadline),
            ),
          );
          expect(result, isNull);
          expect(limiter.queueLength, 1);
          final turn = limiter.acquire(cost: cost, maxWait: deadline);
          await clock.advance(Duration.zero);
          expect(result, LimiterRefusal.shed);
          expect(limiter.queueLength, 1);
          expect(clock.pendingTimers, 1);
          await clock.advance(deadline);
          await Future.wait([turn, bulk]);
          expect(limiter.queueLength, 0);
          expect(clock.pendingTimers, 0);
          if (bytes) expect(limiter.usedShare, 0.8);
          limiter.close();
        },
      );
    }

    test(
      'sheds expired sends, then bulk for interactive, never the reverse',
      () async {
        final clock = _Clock();
        final limiter = _limiter(
          clock,
          const LimiterBudget(
            name: 'full',
            gap: Duration(seconds: 10),
            maxQueue: 3,
            maxWait: Duration(minutes: 5),
          ),
        );
        await limiter.acquire(); // takes the only token
        final results = <String, Object?>{};
        Future<void> queue(
          String name,
          LimiterPriority priority, {
          Duration? maxWait,
        }) => limiter
            .acquire(priority: priority, maxWait: maxWait)
            .then<void>(
              (_) => results[name] = 'turn',
              onError: (Object e) =>
                  results[name] = (e as LimiterRefused).reason,
            );
        unawaited(queue('bulk1', LimiterPriority.bulk));
        unawaited(queue('inter1', LimiterPriority.interactive));
        unawaited(queue('bulk2', LimiterPriority.bulk));
        await clock.advance(Duration.zero);
        expect(limiter.queueLength, 3);

        // A bulk send finds the queue full: refused, nothing displaced.
        await queue('bulk3', LimiterPriority.bulk);
        expect(results['bulk3'], LimiterRefusal.queueFull);
        expect(results.containsKey('bulk1'), isFalse);

        // An interactive send displaces the oldest bulk one.
        unawaited(queue('inter2', LimiterPriority.interactive));
        await clock.advance(Duration.zero);
        expect(results['bulk1'], LimiterRefusal.shed);
        expect(results.containsKey('bulk2'), isFalse);
        expect(limiter.queueLength, 3);

        // Everything else gets its turn in order.
        await clock.advance(const Duration(minutes: 1));
        expect(results['inter1'], 'turn');
        expect(results['bulk2'], 'turn');
        expect(results['inter2'], 'turn');
      },
    );

    test('sheds a send past its deadline before anything else', () async {
      final clock = _Clock();
      final limiter = _limiter(
        clock,
        const LimiterBudget(
          name: 'full',
          gap: Duration(seconds: 10),
          maxQueue: 2,
          maxWait: Duration(minutes: 5),
        ),
      );
      await limiter.acquire();
      final results = <String, Object?>{};
      Future<void> queue(String name, Duration maxWait) => limiter
          .acquire(maxWait: maxWait)
          .then<void>(
            (_) => results[name] = 'turn',
            onError: (Object e) => results[name] = (e as LimiterRefused).reason,
          );
      unawaited(queue('short', const Duration(seconds: 15)));
      unawaited(queue('long', const Duration(minutes: 4)));
      await clock.advance(Duration.zero);
      // The clock jumps past the short one's deadline before its timer runs.
      clock.now = clock.now.add(const Duration(seconds: 16));
      unawaited(queue('new', const Duration(minutes: 4)));
      await clock.advance(Duration.zero);
      expect(results['short'], LimiterRefusal.expired);
      expect(results.containsKey('long'), isFalse);
      limiter.close();
    });

    test('a queue full of interactive sends refuses a newcomer', () async {
      final clock = _Clock();
      final limiter = _limiter(
        clock,
        const LimiterBudget(
          name: 'full',
          gap: Duration(seconds: 10),
          maxQueue: 2,
          maxWait: Duration(minutes: 5),
        ),
      );
      await limiter.acquire();
      for (var i = 0; i < 2; i++) {
        unawaited(limiter.acquire().then<void>((_) {}, onError: (Object _) {}));
      }
      await expectLater(
        limiter.acquire(),
        throwsA(
          isA<LimiterRefused>().having(
            (e) => e.reason,
            'reason',
            LimiterRefusal.queueFull,
          ),
        ),
      );
      limiter.close();
    });
  });

  group('review fixes', () {
    final peer = const TransportPeer(
      deviceId: 'peer',
      transportIdentity: 'peer',
      identityPinned: true,
    );

    test('Reticulum over TCP has no airtime budget, over a radio it has', () {
      expect(
        NetworkBudgets.forKind(TransportKind.reticulum, radio: false),
        isNull,
      );
      expect(
        NetworkBudgets.forKind(TransportKind.reticulum)!.costInBytes,
        isTrue,
      );
    });

    test('queued bytes count for the next send\'s turn', () async {
      final clock = _Clock();
      final limiter = _limiter(
        clock,
        const LimiterBudget(
          name: 'radio',
          costInBytes: true,
          quota: 450,
          maxQueue: 16,
          maxWait: Duration(seconds: 90),
        ),
      );
      final turns = <int>[];
      unawaited(_note(clock, limiter, turns, cost: 300));
      unawaited(_note(clock, limiter, turns, cost: 300));
      await clock.advance(Duration.zero);
      expect(turns, [0], reason: 'the second waits for the window');
      // The second takes the next window; a third 300 bytes is a window
      // further, so it is past 90 s and refused, not queued.
      expect(limiter.projectedWaitFor(1, cost: 300).inSeconds, 120);
      await expectLater(
        limiter.acquire(cost: 300),
        throwsA(isA<LimiterRefused>()),
      );
      await clock.advance(const Duration(minutes: 3));
      expect(turns, [0, 60000]);
    });

    test('M45 byte admission predicts unsplittable queued frames', () async {
      final clock = _Clock();
      final limiter = _limiter(
        clock,
        const LimiterBudget(
          name: 'radio',
          costInBytes: true,
          quota: 10,
          maxWait: Duration(minutes: 2),
        ),
      );
      const minute = Duration(minutes: 1);
      await limiter.acquire(cost: 10);
      expect(limiter.projectedByteWait(3, (_) => 6), minute * 3);
      final turns = <int>[];
      final a = _note(clock, limiter, turns, cost: 6);
      final b = _note(clock, limiter, turns, cost: 6);
      await expectLater(
        limiter.acquire(cost: 6),
        throwsA(
          isA<LimiterRefused>()
              .having((e) => e.reason, 'reason', LimiterRefusal.wouldWait)
              .having((e) => e.retryIn, 'retryIn', minute * 3),
        ),
      );
      expect(limiter.queueLength, 2);
      expect(limiter.projectedByteWait(1, (_) => 4), minute * 2);
      // A short frame still fits the unspent part of that last window.
      final small = _note(clock, limiter, turns, cost: 4);
      await clock.advance(minute * 2);
      await Future.wait([a, b, small]);
      expect(turns, [60000, 120000, 120000]);
      expect(clock.pendingTimers, 0);
      limiter.close();
    });

    test('M45 byte plans overlap pauses with exact rolling releases', () async {
      final clock = _Clock();
      final limiter = _limiter(
        clock,
        const LimiterBudget(
          name: 'radio',
          costInBytes: true,
          quota: 10,
          gap: Duration(seconds: 10),
          burst: 2,
          maxWait: Duration(minutes: 3),
        ),
      );
      const pause = Duration(seconds: 3);
      const envelope = [2, 2, 2, 6, 4];
      Duration forecast({bool idle = false}) => limiter.projectedByteWait(
        envelope.length,
        (index) => envelope[index],
        spacing: pause,
        idle: idle,
      );
      expect(forecast(), const Duration(seconds: 70));
      final start = clock.now;
      final turns = <int>[];
      const issued = [0, 3, 10, 60, 70];
      for (var index = 0; index < envelope.length; index++) {
        if (index > 0) await clock.advance(pause);
        final turn = _note(clock, limiter, turns, cost: envelope[index]);
        final due = start.add(Duration(seconds: issued[index]));
        await clock.advance(due.difference(clock.now));
        expect(turns, hasLength(index + 1));
        await turn;
      }
      expect(turns, [0, 3000, 10000, 60000, 70000]);
      expect(clock.now.difference(start), const Duration(seconds: 70));
      limiter.pushedBack(retryAfter: const Duration(minutes: 2));
      expect(forecast(idle: true), const Duration(seconds: 70));
      expect(forecast(), const Duration(seconds: 210));
      expect(limiter.restRemaining, const Duration(minutes: 2));
      expect(limiter.usedShare, 1);
      expect(clock.pendingTimers, 0);
      limiter.close();
    });

    test('a clock that jumps back does not hold the quota longer', () async {
      final clock = _Clock();
      final limiter = _limiter(
        clock,
        const LimiterBudget(
          name: 'quota',
          quota: 2,
          maxWait: Duration(minutes: 3),
        ),
      );
      await limiter.acquire();
      await limiter.acquire();
      clock.now = clock.now.subtract(const Duration(hours: 1));
      // The window is a minute from now, not an hour and a minute.
      expect(limiter.projectedWait.inSeconds, lessThanOrEqualTo(60));
      final turns = <int>[];
      unawaited(
        _note(clock, limiter, turns, maxWait: const Duration(minutes: 3)),
      );
      await clock.advance(const Duration(minutes: 2));
      expect(turns, hasLength(1));
    });

    test('one Discord route\'s 429 does not rest the whole account', () {
      expect(
        serverSlowDownOf(
          const DiscordException('/x', 429, 'slow', retryAfter: 2.5),
        ),
        isNull,
      );
    });

    test('the limiter\'s own clock only moves forward', () async {
      var last = monotonicNow();
      for (var i = 0; i < 50; i++) {
        final next = monotonicNow();
        expect(next.isBefore(last), isFalse);
        last = next;
      }
      // And that is what a limiter measures on unless a test injects one.
      expect(
        NetworkLimiter(
          const LimiterBudget(name: 'x'),
        ).usesMonotonicClockForTesting,
        isTrue,
      );
    });

    test(
      'an attempt that times out while the account rests is not a failure',
      () async {
        final clock = _Clock();
        final held = _Adapter(TransportKind.iroh, TransportPathKind.direct)
          ..limiter = _limiter(clock, paced)
          ..queueFirst = true
          ..hang = true;
        held.limiter!.pushedBack(retryAfter: const Duration(minutes: 5));
        final registry = TransportRegistry([held]);
        await expectLater(
          registry.deliverEnvelope(
            peer: peer,
            envelope: _envelope(),
            policies: const {},
            attemptTimeout: const Duration(milliseconds: 30),
          ),
          throwsA(isA<StateError>()),
        );
        expect(
          registry.statsFor('peer', TransportKind.iroh)?.failureStreak ?? 0,
          0,
        );
        expect(held.cancelled, [
          'peer|m-peer',
        ], reason: 'the abandoned send is told to stop');
      },
    );

    test('a hung network call is a failure even with other sends queued, '
        'and the next message skips that route', () async {
      final clock = _Clock();
      final hung = _Adapter(TransportKind.iroh, TransportPathKind.direct)
        ..limiter = _limiter(clock, paced)
        ..hang = true;
      final limiter = hung.limiter!;
      // Another chat's sends: the burst is spent and one waits for a turn.
      await limiter.acquire();
      await limiter.acquire();
      final others = limiter.acquire().catchError((Object _) {});
      expect(limiter.queueLength, 1);
      final fallback = _Adapter(
        TransportKind.matrix,
        TransportPathKind.relayed,
      );
      final registry = TransportRegistry([hung, fallback]);
      final first = await registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
        attemptTimeout: const Duration(milliseconds: 30),
      );
      expect(first.receipt.route.transport, TransportKind.matrix);
      expect(registry.statsFor('peer', TransportKind.iroh)!.failureStreak, 1);
      // The next message goes to the working route at once: the hung one is
      // not tried first, so no timeout is waited out.
      final watch = Stopwatch()..start();
      final second = await registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
        attemptTimeout: const Duration(seconds: 20),
      );
      expect(second.receipt.route.transport, TransportKind.matrix);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(hung.cancelled, hasLength(1));
      limiter.close();
      await others;
    });

    test('a send that waited in the limiter, was let through and then hung '
        'is a failure once the margin has passed', () async {
      final clock = _Clock();
      final hung = _Adapter(TransportKind.iroh, TransportPathKind.direct)
        ..limiter = _limiter(clock, paced)
        ..queueFirst = true
        ..hang = true;
      final limiter = hung.limiter!;
      await limiter.acquire();
      await limiter.acquire();
      final registry = TransportRegistry([hung]);
      final result = registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
        attemptTimeout: const Duration(milliseconds: 300),
      );
      final failed = expectLater(result, throwsA(isA<StateError>()));
      // Its turn comes (the fake clock moves on) and the margin after it
      // passes; the network call then hangs for good.
      await clock.advance(const Duration(seconds: 2));
      await clock.advance(const Duration(seconds: 10));
      await failed;
      expect(registry.statsFor('peer', TransportKind.iroh)!.failureStreak, 1);
    });

    test('a frame let through just before the attempt ends is not blamed '
        'on the route, until the margin has passed', () async {
      final clock = _Clock();
      final limiter = _limiter(clock, paced);
      await limiter.acquire();
      await limiter.acquire();
      final probe = LimiterWaitProbe();
      final turn = runZoned(
        limiter.acquire,
        zoneValues: {LimiterWaitProbe.zoneKey: probe},
      );
      expect(probe.excusesTimeout, isTrue);
      await clock.advance(const Duration(seconds: 1));
      await turn;
      expect(probe.isWaiting, isFalse);
      // Just let through: a timeout now still comes from the wait.
      expect(probe.excusesTimeout, isTrue);
      await clock.advance(const Duration(seconds: 4));
      expect(probe.excusesTimeout, isFalse);
    });

    test('a send the registry gave up on is marked abandoned', () async {
      final hung = _Adapter(TransportKind.iroh, TransportPathKind.direct)
        ..hang = true;
      final registry = TransportRegistry([hung]);
      await expectLater(
        registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: const {},
          attemptTimeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<StateError>()),
      );
      expect(hung.probe!.abandoned, isTrue);
    });

    test('an attempt that times out for its own sake is still a failure', () {
      final held = _Adapter(TransportKind.iroh, TransportPathKind.direct)
        ..hang = true;
      final registry = TransportRegistry([held]);
      return expectLater(
        registry
            .deliverEnvelope(
              peer: peer,
              envelope: _envelope(),
              policies: const {},
              attemptTimeout: const Duration(milliseconds: 30),
            )
            .catchError((Object _) => throw 'x'),
        throwsA(anything),
      ).then((_) {
        expect(registry.statsFor('peer', TransportKind.iroh)!.failureStreak, 1);
      });
    });

    test('a send that queued gives no round-trip sample', () async {
      final clock = _Clock();
      final queued = _Adapter(TransportKind.iroh, TransportPathKind.direct)
        ..limiter = _limiter(clock, paced);
      queued.limiter!.pushedBack(retryAfter: const Duration(minutes: 1));
      final registry = TransportRegistry([queued]);
      await registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
      );
      expect(registry.statsFor('peer', TransportKind.iroh)!.rttMs, isNull);
      final free = _Adapter(TransportKind.matrix, TransportPathKind.relayed);
      final other = TransportRegistry([free]);
      await other.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
      );
      expect(other.statsFor('peer', TransportKind.matrix)!.rttMs, isNotNull);
    });
  });

  group('the dispatcher', () {
    final peer = const TransportPeer(
      deviceId: 'peer',
      transportIdentity: 'peer',
      identityPinned: true,
    );

    test('picks another route when one is near its limit', () async {
      final clock = _Clock();
      final direct = _Adapter(TransportKind.iroh, TransportPathKind.direct)
        ..limiter = _limiter(clock, paced);
      final relayed = _Adapter(TransportKind.matrix, TransportPathKind.relayed);
      final registry = TransportRegistry([direct, relayed]);
      // Not throttled: the direct path goes first.
      expect(
        (await registry.routesFor(peer, policies: const {})).first.transport,
        TransportKind.iroh,
      );
      // The direct route's account is told to rest.
      direct.limiter!.pushedBack(retryAfter: const Duration(minutes: 1));
      expect(
        (await registry.routesFor(peer, policies: const {})).first.transport,
        TransportKind.matrix,
      );
      final result = await registry.deliverEnvelope(
        peer: peer,
        envelope: _envelope(),
        policies: const {},
      );
      expect(result.receipt.route.transport, TransportKind.matrix);
      expect(direct.sent, 0);
    });

    test('when every route is held back by a limiter the send is a wait, not '
        'a failure', () async {
      final only = _Adapter(TransportKind.matrix, TransportPathKind.relayed)
        ..refuse = true;
      final registry = TransportRegistry([only]);
      await expectLater(
        registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: const {},
        ),
        throwsA(isA<LimiterRefused>()),
      );
    });

    test(
      'a send the limiter held back does not mark the route failed',
      () async {
        final clock = _Clock();
        final held = _Adapter(TransportKind.iroh, TransportPathKind.direct)
          ..refuse = true;
        final other = _Adapter(TransportKind.matrix, TransportPathKind.relayed);
        final registry = TransportRegistry([held, other]);
        final result = await registry.deliverEnvelope(
          peer: peer,
          envelope: _envelope(),
          policies: const {},
        );
        expect(result.receipt.route.transport, TransportKind.matrix);
        expect(
          registry.statsFor('peer', TransportKind.iroh)?.failureStreak ?? 0,
          0,
        );
        expect(clock.pendingTimers, 0);
      },
    );
  });
}

TransportEnvelope _envelope({String to = 'peer'}) => TransportEnvelope(
  id: 'm-$to',
  recipientDeviceId: to,
  bytes: Uint8List(3),
  createdAt: DateTime.utc(2026, 10, 30),
);

class _Adapter implements TransportAdapter, RateLimited {
  _Adapter(this.kind, this.path);

  @override
  final TransportKind kind;
  final TransportPathKind path;
  @override
  NetworkLimiter? limiter;
  int sent = 0;
  bool refuse = false;

  /// The send never finishes (a send stuck waiting for its turn).
  bool hang = false;

  /// The wait probe the registry handed this adapter's last send.
  LimiterWaitProbe? probe;

  /// The send first waits for its turn behind [limiter], as the carrier
  /// adapters do.
  bool queueFirst = false;
  final List<String> cancelled = [];

  @override
  TransportCapabilities get capabilities => const TransportCapabilities(
    requiresPeerOnline: false,
    supportsStoreForward: false,
    duplex: true,
    requiresUserAction: false,
    supportsAttachmentStreaming: false,
    reportsPath: true,
  );

  RouteCandidate get _route => RouteCandidate(
    transport: kind,
    path: path,
    routeId: kind.name,
    label: kind.label,
    trust: TransportTrustState.pinnedTransport,
  );

  @override
  Stream<TransportInboundEnvelope> get inboundEnvelopes => const Stream.empty();
  @override
  Stream<RouteCandidate> get pathChanges => const Stream.empty();
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> cancel(String operationId) async => cancelled.add(operationId);
  @override
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer) async => [
    _route,
  ];

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    probe = Zone.current[LimiterWaitProbe.zoneKey] as LimiterWaitProbe?;
    if (refuse) throw const LimiterRefused(LimiterRefusal.wouldWait);
    if (queueFirst) await limiter!.acquire(maxWait: const Duration(hours: 1));
    if (hang) await Completer<void>().future;
    sent++;
    return DeliveryReceipt(
      state: DeliveryReceiptState.deliveredToPeer,
      route: route,
      at: DateTime.now().toUtc(),
    );
  }

  @override
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  }) => throw UnimplementedError();
}

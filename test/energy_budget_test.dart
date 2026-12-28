import 'dart:async';
import 'dart:io';

import 'package:conest/src/energy_policy.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _Source implements PowerStateSource {
  PowerState state = const PowerState(
    hasBattery: true,
    charging: false,
    batteryPercent: 80,
  );
  @override
  Future<PowerState> read() async => state;
}

class _RetrySource implements PowerStateSource {
  int reads = 0;
  final ready = Completer<PowerState>();

  @override
  Future<PowerState> read() {
    if (++reads == 1) throw StateError('unavailable');
    return ready.future;
  }
}

void main() {
  const net = NetworkCostClass.unmetered;

  test(
    'M42 a failed synchronous power read can retry and share one read',
    () async {
      final source = _RetrySource();
      var now = DateTime.utc(2026, 9);
      final policy = EnergyPolicy(
        source: source,
        now: () => now,
        isPhone: false,
      );
      await policy.refresh();
      expect(source.reads, 1);
      expect(policy.modeFor(net), EnergyMode.limited);
      now = now.subtract(const Duration(minutes: 5));
      final a = policy.refresh();
      final b = policy.refresh(force: true);
      expect(b, same(a));
      source.ready.complete(const PowerState(hasBattery: false));
      await Future.wait([a, b]);
      expect(source.reads, 2);
      expect(policy.modeFor(net), EnergyMode.unconstrained);
    },
  );

  test('M42 saver crossings rearm policy once per actual transition', () async {
    final source = _Source();
    final policy = EnergyPolicy(source: source, isPhone: false);
    await policy.refresh();
    final seen = <EnergyMode>[];
    policy.onPowerChanged = () => seen.add(policy.modeFor(net));
    for (final (percent, saver) in [
      (20, false),
      (19, false),
      (18, false),
      (20, true),
      (20, false),
      (21, false),
      (21, true),
    ]) {
      source.state = PowerState(
        hasBattery: true,
        charging: false,
        batteryPercent: percent,
        batterySaver: saver,
      );
      await policy.refresh(force: true);
    }
    expect(seen, [EnergyMode.saver, EnergyMode.limited, EnergyMode.saver]);
  });

  test(
    'M42 all power events preserve settings, fanout and quiet limits',
    () async {
      final expected = Platform.environment['CONEST_ENERGY_NATIVE'];
      if (expected != null) expect(EnergyPolicy.isNative, expected == '1');
      const flags = [null, true, false];
      final source = _Source();
      var cases = 0;
      for (final phone in [true, false]) {
        final policy = EnergyPolicy(source: source, isPhone: phone);
        for (final battery in flags) {
          for (final charging in flags) {
            for (final percent in [null, 19, 20, 100]) {
              for (final saver in [false, true]) {
                source.state = PowerState(
                  hasBattery: battery,
                  charging: charging,
                  batteryPercent: percent,
                  batterySaver: saver,
                );
                await policy.refresh(force: true);
                for (final setting in EnergyBudgetSetting.values) {
                  policy.setting = setting;
                  final effective = setting != EnergyBudgetSetting.automatic
                      ? setting
                      : phone || (battery == true && charging == false)
                      ? EnergyBudgetSetting.cold
                      : EnergyBudgetSetting.balanced;
                  expect(policy.effectiveSetting, effective);
                  for (final cost in NetworkCostClass.values) {
                    final expensive =
                        cost == NetworkCostClass.metered ||
                        cost == NetworkCostClass.roaming;
                    var mode = EnergyPolicy.modeOf(source.state, cost);
                    if (effective == EnergyBudgetSetting.fast &&
                        mode == EnergyMode.limited &&
                        !expensive) {
                      mode = EnergyMode.unconstrained;
                    }
                    final budget = mode == EnergyMode.saver
                        ? EnergyBudget.saver
                        : effective == EnergyBudgetSetting.cold
                        ? EnergyBudget.cold
                        : mode == EnergyMode.unconstrained
                        ? EnergyBudget.full
                        : effective == EnergyBudgetSetting.eco
                        ? EnergyBudget.eco
                        : EnergyBudget.reduced;
                    final quiet =
                        mode != EnergyMode.saver &&
                        cost != NetworkCostClass.offline;
                    expect(policy.modeFor(cost), mode);
                    expect(policy.budgetFor(cost), same(budget));
                    expect(policy.quietAllowed(cost, foreground: true), quiet);
                    expect(
                      policy.quietAllowed(cost, foreground: false),
                      quiet && cost != NetworkCostClass.metered,
                    );
                    expect(
                      policy.periodicAllowed(cost),
                      quiet && mode == EnergyMode.unconstrained,
                    );
                    expect(
                      policy.fanoutFor(cost, copiesAllowed: false),
                      isA<SingleRouteFanout>(),
                    );
                    final fanout = policy.fanoutFor(cost, copiesAllowed: true);
                    final group = policy.fanoutFor(
                      cost,
                      copiesAllowed: true,
                      groupSize: 9,
                    );
                    if (budget.maxExtraCopies == 0) {
                      expect(fanout, isA<SingleRouteFanout>());
                      expect(group, isA<SingleRouteFanout>());
                    } else {
                      expect(
                        fanout,
                        mode == EnergyMode.unconstrained
                            ? isA<AllRoutesFanout>()
                            : isA<EscalatingFanout>(),
                      );
                      expect(group, isA<EscalatingFanout>());
                    }
                    cases++;
                  }
                }
              }
            }
          }
        }
      }
      expect(cases, 2880);
    },
  );

  test('M42 policy reads between power or setting events', () async {
    final source = _Source();
    final policy = EnergyPolicy(source: source, isPhone: false);
    await policy.refresh();
    int measure() {
      var weight = 0;
      for (final setting in EnergyBudgetSetting.values) {
        policy.setting = setting;
        for (var i = 0; i < 256; i++) {
          final cost = NetworkCostClass.values[i & 3];
          weight += policy.budgetFor(cost).pollFactor;
          if (policy.quietAllowed(cost, foreground: false)) weight++;
          if (policy.fanoutFor(cost, copiesAllowed: true)
              is SingleRouteFanout) {
            weight++;
          }
        }
      }
      return weight;
    }

    final first = measure();
    for (var i = 0; i < 10; i++) {
      measure();
    }
    var total = 0;
    const rounds = 100;
    final timer = Stopwatch()..start();
    for (var i = 0; i < rounds; i++) {
      total += measure();
    }
    timer.stop();
    expect(total, rounds * first);
    // ignore: avoid_print
    print(
      'M42_ENERGY native=${EnergyPolicy.isNative} events=${rounds * 5} '
      'decisions=${rounds * 5 * 256} us=${timer.elapsedMicroseconds}',
    );
  });

  Future<EnergyPolicy> policy(
    _Source source,
    EnergyBudgetSetting setting,
  ) async {
    final p = EnergyPolicy(source: source)..setting = setting;
    await p.refresh(force: true);
    return p;
  }

  test(
    'eco drops to the minimum while discharging and restores on charging',
    () async {
      final source = _Source();
      final p = await policy(source, EnergyBudgetSetting.eco);
      final onBattery = p.budgetFor(net);
      expect(onBattery.maxActiveTransports, 3);
      expect(onBattery.maxExtraCopies, 0);
      expect(onBattery.hedgedBlocks, isFalse);
      expect(p.fanoutFor(net, copiesAllowed: true), isA<SingleRouteFanout>());
      source.state = const PowerState(
        hasBattery: true,
        charging: true,
        batteryPercent: 80,
      );
      await p.refresh(force: true);
      final plugged = p.budgetFor(net);
      expect(plugged.maxActiveTransports, isNull);
      expect(plugged.hedgedBlocks, isTrue);
      expect(plugged.maxExtraCopies, greaterThan(0));
      expect(p.fanoutFor(net, copiesAllowed: true), isA<AllRoutesFanout>());
    },
  );

  test('intervals follow the mode', () async {
    final source = _Source();
    final balanced = await policy(source, EnergyBudgetSetting.balanced);
    final eco = await policy(source, EnergyBudgetSetting.eco);
    final fast = await policy(source, EnergyBudgetSetting.fast);
    expect(balanced.budgetFor(net).pollFactor, 2);
    expect(eco.budgetFor(net).pollFactor, greaterThan(2));
    expect(fast.budgetFor(net).pollFactor, 1);
    // Fast on battery copies like mains does.
    expect(fast.fanoutFor(net, copiesAllowed: true), isA<AllRoutesFanout>());
  });

  test('fast lifts the battery limit, never metered or roaming', () async {
    final source = _Source();
    final fast = await policy(source, EnergyBudgetSetting.fast);
    expect(fast.modeFor(net), EnergyMode.unconstrained);
    for (final costly in [NetworkCostClass.metered, NetworkCostClass.roaming]) {
      expect(fast.modeFor(costly), EnergyMode.limited, reason: costly.name);
      expect(fast.budgetFor(costly).pollFactor, greaterThan(1));
    }
  });

  test('the setting is read from its source each time', () async {
    var chosen = EnergyBudgetSetting.balanced;
    final p = await policy(_Source(), EnergyBudgetSetting.balanced)
      ..settingSource = () => chosen;
    expect(p.budgetFor(net).pollFactor, 2);
    chosen = EnergyBudgetSetting.fast;
    expect(p.setting, EnergyBudgetSetting.fast);
    expect(p.budgetFor(net).pollFactor, 1);
  });

  test('battery saver stays the strictest whatever the setting', () async {
    final source = _Source()
      ..state = const PowerState(
        hasBattery: true,
        charging: false,
        batteryPercent: 10,
      );
    for (final setting in EnergyBudgetSetting.values) {
      final p = await policy(source, setting);
      final b = p.budgetFor(net);
      expect(b.maxActiveTransports, 2, reason: setting.name);
      expect(b.pollFactor, 8);
      expect(b.hedgedBlocks, isFalse);
    }
  });

  test('the setting persists, and old data loads as automatic', () {
    final eco = const GlobalConnectivityPreferences().copyWith(
      energyBudget: EnergyBudgetSetting.eco,
    );
    expect(
      GlobalConnectivityPreferences.fromJson(eco.toJson()).energyBudget,
      EnergyBudgetSetting.eco,
    );
    expect(
      const GlobalConnectivityPreferences().toJson().containsKey(
        'energyBudget',
      ),
      isFalse,
    );
    expect(
      GlobalConnectivityPreferences.fromJson({
        'energyBudget': 'nonsense',
      }).energyBudget,
      EnergyBudgetSetting.automatic,
    );
    // A chosen Balanced is stored as such; Automatic is the default.
    final balanced = const GlobalConnectivityPreferences().copyWith(
      energyBudget: EnergyBudgetSetting.balanced,
    );
    expect(
      GlobalConnectivityPreferences.fromJson(balanced.toJson()).energyBudget,
      EnergyBudgetSetting.balanced,
    );
    expect(balanced.toJson()['energyBudget'], 'balanced');
  });

  group('Automatic', () {
    EnergyPolicy policy(PowerState power, {required bool phone}) {
      final p = EnergyPolicy(source: _Source()..state = power, isPhone: phone)
        ..setting = EnergyBudgetSetting.automatic;
      return p;
    }

    test(
      'is cold on phones, on laptops on battery, balanced on mains',
      () async {
        final phone = policy(
          const PowerState(hasBattery: true, charging: true),
          phone: true,
        );
        await phone.refresh();
        expect(phone.isCold, isTrue);
        final laptop = policy(
          const PowerState(hasBattery: true, charging: false),
          phone: false,
        );
        await laptop.refresh();
        expect(laptop.isCold, isTrue);
        expect(laptop.budgetFor(NetworkCostClass.unmetered).maxExtraCopies, 0);
        final plugged = policy(
          const PowerState(hasBattery: true, charging: true),
          phone: false,
        );
        await plugged.refresh();
        expect(plugged.isCold, isFalse);
        expect(plugged.effectiveSetting, EnergyBudgetSetting.balanced);
        final desktop = policy(
          const PowerState(hasBattery: false),
          phone: false,
        );
        await desktop.refresh();
        expect(desktop.isCold, isFalse);
      },
    );

    test('an explicit choice wins on every device', () async {
      final phone = policy(
        const PowerState(hasBattery: true, charging: false),
        phone: true,
      )..setting = EnergyBudgetSetting.balanced;
      await phone.refresh();
      expect(phone.isCold, isFalse);
      phone.setting = EnergyBudgetSetting.cold;
      expect(phone.isCold, isTrue);
      final desktop = policy(const PowerState(hasBattery: false), phone: false)
        ..setting = EnergyBudgetSetting.cold;
      expect(desktop.isCold, isTrue);
    });

    test('a policy with a fixed mode (tests) never goes cold alone', () {
      final fixed = EnergyPolicy.fixed(EnergyMode.limited);
      expect(fixed.setting, EnergyBudgetSetting.automatic);
      expect(fixed.isCold, isFalse);
    });
  });
}

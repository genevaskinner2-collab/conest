import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';

import 'linux_network.dart';
import 'platform_bridge.dart';

typedef _CostQuery = ({int revision, String label, bool mobile});

/// Android also signals changes in cost on the same transport. Listen before
/// connectivity_plus filters duplicate transport names, then filter by cost
/// and transport together. No queries between network events.
class NetworkMonitor {
  NetworkMonitor.linux(this.prime, {Stream<LinuxNetworkSample?>? events})
    : cost = null {
    prime('metered');
    _subscription = (events ?? linuxNetworkEvents()).listen((sample) {
      if (_disposed) return;
      if (sample == null) {
        _suspendCost();
        return;
      }
      // A new primary can have the same transport and price. Only an
      // actual replacement merits route checks for an unchanged label.
      if (sample.replaced) _published = null;
      unawaited(_update(sample.links));
    }, onError: (Object _) => _update(const []));
  }

  factory NetworkMonitor.android(
    PlatformBridge bridge,
    void Function(String) prime,
  ) {
    const channel = EventChannel(
      'dev.fluttercommunity.plus/connectivity_status',
    );
    return NetworkMonitor(
      events: channel.receiveBroadcastStream().map(
        (data) => List<String>.from(data as List),
      ),
      snapshot: () async => (await Connectivity().checkConnectivity())
          .map((r) => r.name)
          .toList(),
      cost: bridge.isActiveNetworkMetered,
      prime: prime,
    );
  }

  NetworkMonitor({
    required Stream<List<String>> events,
    Future<List<String>> Function()? snapshot,
    required this.cost,
    required this.prime,
  }) {
    prime('metered');
    _subscription = events.listen(
      _update,
      onError: (Object _) => _update(const []),
    );
    if (snapshot != null) unawaited(_snapshot(snapshot));
  }

  final Future<({bool metered, bool roaming})> Function()? cost;
  final void Function(String) prime;
  late final StreamSubscription<Object?> _subscription;
  void Function(String)? _changed;
  int _revision = 0;
  bool _disposed = false;
  String? _latest;
  String? _published;
  int _reading = 0;
  _CostQuery? _trailing;

  Future<void> _snapshot(Future<List<String>> Function() read) async {
    try {
      final links = await read();
      if (!_disposed && _revision == 0) await _update(links);
    } catch (_) {
      // Retain the conservative starting cost until the stream answers.
    }
  }

  // Revoke an unlimited allowance immediately. Further events in this
  // unresolved burst already share the same conservative starting cost.
  void _suspendCost() {
    if (_latest == null) return;
    _latest = null;
    prime('metered');
  }

  Future<void> _update(List<String> links) async {
    if (_disposed) return;
    final revision = ++_revision;
    _trailing = null;
    final label = links.isEmpty ? 'metered' : links.join(',');
    if (cost == null || links.isEmpty || links.contains('none')) {
      _publish(revision, label);
      return;
    }

    _suspendCost();
    if (_disposed || revision != _revision) return;
    final query = (
      revision: revision,
      label: label,
      mobile: links.contains('mobile'),
    );
    // Let a new route overtake a slow platform call. During churn keep
    // just the newest outstanding label and no extra per-event timers.
    if (_reading >= 2) {
      _trailing = query;
      return;
    }
    await _readCost(query);
  }

  Future<void> _readCost(_CostQuery query) async {
    _reading++;
    try {
      var label = query.label;
      try {
        final value = await cost!().timeout(const Duration(seconds: 2));
        if (value.roaming) {
          label += ',roaming';
        } else if (value.metered && !query.mobile) {
          label += ',metered';
        }
      } catch (_) {
        label += ',metered';
      }
      _publish(query.revision, label);
    } finally {
      _reading--;
      final next = _trailing;
      if (next != null && !_disposed && next.revision == _revision) {
        _trailing = null;
        unawaited(_readCost(next));
      }
    }
  }

  void _publish(int revision, String label) {
    if (_disposed || revision != _revision) return;
    prime(label);
    if (_disposed || revision != _revision) return;
    _latest = label;
    if (_changed != null && _published != label) {
      _published = label;
      _changed!(label);
    }
  }

  /// Startup can restore a vault in parallel with the initial platform query.
  void activate({
    required Future<void> Function(String) initial,
    required void Function(String) changed,
  }) {
    if (_disposed) return;
    _changed = changed;
    if (_latest case final label?) {
      _published = label;
      unawaited(initial(label));
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _trailing = null;
    _changed = null;
    _latest = null;
    await _subscription.cancel();
  }
}

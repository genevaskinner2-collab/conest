import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';

import 'linux_network.dart';
import 'platform_bridge.dart';

/// Android also signals changes in cost on the same transport. Listen before
/// connectivity_plus filters duplicate transport names, then filter by cost
/// and transport together. No queries between network events.
class NetworkMonitor {
  factory NetworkMonitor.linux(void Function(String) prime) => NetworkMonitor(
    events: linuxNetworkEvents(),
    prime: prime,
    // Both cost and interface come from the same atomic property read.
    cost: null,
  );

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
  late final StreamSubscription<List<String>> _subscription;
  void Function(String)? _changed;
  int _revision = 0;
  bool _disposed = false;
  String? _latest;
  String? _published;

  Future<void> _snapshot(Future<List<String>> Function() read) async {
    try {
      final links = await read();
      if (!_disposed && _revision == 0) await _update(links);
    } catch (_) {
      // Retain the conservative starting cost until the stream answers.
    }
  }

  Future<void> _update(List<String> links) async {
    final revision = ++_revision;
    var label = links.join(',');
    if (links.isEmpty) {
      label = 'metered';
    } else if (cost != null && !links.contains('none')) {
      // Revoke an unlimited allowance while the new network is unknown.
      _latest = null;
      prime('metered');
      try {
        final value = await cost!().timeout(const Duration(seconds: 2));
        if (value.roaming) {
          label += ',roaming';
        } else if (value.metered && !links.contains('mobile')) {
          label += ',metered';
        }
      } catch (_) {
        label += ',metered';
      }
    }
    if (_disposed || revision != _revision) return;
    prime(label);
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
    _changed = changed;
    if (_latest case final label?) {
      _published = label;
      unawaited(initial(label));
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await _subscription.cancel();
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'discord_api.dart';
import 'discord_client.dart';

/// Keeps legacy chat settings dormant. Only an injected offline directory
/// can supply the chat model. The real API is reserved for bot transports.
class DiscordService extends ChangeNotifier {
  DiscordService({
    required this.network,
    required this.readAccount,
    required this.writeAccount,
    this.log,
  });

  final DiscordNetwork network;
  final Map<String, Object?>? Function() readAccount;
  final Future<void> Function(Map<String, Object?>? account) writeAccount;
  final void Function(String line)? log;

  DiscordClient? _client;

  DiscordClient? get client => _client;

  bool get supported => network.offlinePreview != null;

  bool get enabled =>
      supported &&
      readAccount()?['enabled'] == true &&
      readAccount()?['accepted'] == true;

  /// Legacy acceptance never grants network access.
  Future<void> enable(String token, {required bool acceptedRisk}) async {
    final preview = network.offlinePreview;
    if (preview == null) {
      throw UnsupportedError('Discord personal-account access is unavailable.');
    }
    if (!acceptedRisk) {
      throw StateError(
        'Accept that this is against Discord\'s terms and may get your '
        'account banned.',
      );
    }
    final trimmed = token.trim();
    if (trimmed.length < 20 || trimmed.length > 200 || trimmed.contains(' ')) {
      throw ArgumentError('That does not look like an account token.');
    }
    await stop();
    final client = DiscordClient(
      api: preview(trimmed),
      pollInterval: network.pollInterval + const Duration(seconds: 2),
      log: log,
    );
    try {
      await client.start();
    } catch (_) {
      client.dispose();
      rethrow;
    }
    _client = client..addListener(notifyListeners);
    await writeAccount({'enabled': true, 'accepted': true, 'token': trimmed});
    notifyListeners();
  }

  /// Never read an old credential to start a personal account.
  Future<void> start() async {
    final preview = network.offlinePreview;
    if (preview == null) return;
    final account = readAccount();
    final token = account?['token'];
    if (_client != null ||
        account?['enabled'] != true ||
        account?['accepted'] != true ||
        token is! String) {
      return;
    }
    final client = DiscordClient(
      api: preview(token),
      pollInterval: network.pollInterval + const Duration(seconds: 2),
      log: log,
    );
    try {
      await client.start();
    } catch (error) {
      log?.call('Discord preview failed (${error.runtimeType}).');
      client.dispose();
      return;
    }
    _client = client..addListener(notifyListeners);
    notifyListeners();
  }

  /// Stops the client but keeps the token.
  Future<void> stop() async {
    final client = _client;
    if (client == null) return;
    _client = null;
    client.removeListener(notifyListeners);
    client.dispose();
    notifyListeners();
  }

  /// Stops the client and forgets the token.
  Future<void> disable() async {
    await stop();
    await writeAccount(null);
    notifyListeners();
  }

  @override
  void dispose() {
    final client = _client;
    _client = null;
    client?.removeListener(notifyListeners);
    client?.dispose();
    super.dispose();
  }
}

part of 'messenger_controller.dart';

/// Policy changes cancel a pending login, even if the user goes back online
/// before the server replies. Removing a saved account works offline.
final class _BotSetup {}

extension _BotCarrierController on MessengerController {
  Object _botTurn(TransportKind kind) => switch (kind) {
    TransportKind.discord => _discordCarrierSettingsTurn,
    TransportKind.telegram => _telegramCarrierSettingsTurn,
    _ => throw ArgumentError.value(kind),
  };

  void _takeBotTurn(TransportKind kind, Object turn) {
    switch (kind) {
      case TransportKind.discord:
        _discordCarrierSettingsTurn = turn;
      case TransportKind.telegram:
        _telegramCarrierSettingsTurn = turn;
      default:
        throw ArgumentError.value(kind);
    }
  }

  void _retireBotSetup(TransportKind kind) {
    if (_botTurn(kind) is _BotSetup) _takeBotTurn(kind, Object());
  }

  void _forgetBotChannel(TransportKind kind) {
    switch (kind) {
      case TransportKind.discord:
        _discordChannel = null;
      case TransportKind.telegram:
        _telegramChannel = null;
      default:
        throw ArgumentError.value(kind);
    }
  }

  bool _botBound(TransportKind kind, CarrierTransportAdapter? adapter) {
    if (_disposed ||
        adapter == null ||
        !identical(adapter, _carrierTransports[kind])) {
      return false;
    }
    // The issuing adapter can survive a restore of the same account. A
    // replacement takes effect as soon as its credentials are published.
    final saved = _snapshot.carrierAccounts[kind.name];
    if (saved == null) return false;
    final channel = adapter.channel;
    switch (kind) {
      case TransportKind.discord:
        if (channel is! DiscordCarrierChannel ||
            !identical(channel, _discordChannel)) {
          return false;
        }
        final config = channel.config;
        final name = saved['username'];
        return config.botId == saved['botId'] &&
            config.token == saved['token'] &&
            config.username ==
                (name is String && name.length <= 64 ? name : '') &&
            config.channelId == saved['channelId'];
      case TransportKind.telegram:
        if (channel is! TelegramCarrierChannel ||
            !identical(channel, _telegramChannel)) {
          return false;
        }
        final config = channel.config;
        return config.botId == saved['botId'] &&
            config.token == saved['token'] &&
            config.username == saved['username'];
      default:
        return false;
    }
  }

  Future<C> _enableBotCarrier<C>(
    TransportKind kind, {
    required Future<C> Function(bool Function() current) check,
    required Map<String, Object?> Function(C config) encode,
    required String Function(C config) status,
    required Future<void> Function() start,
  }) async {
    final device = _requireIdentity().deviceId;
    final owner = appModeOwner;
    if (owner == null ||
        !identical(owner, _openedVaultGeneration) ||
        !_carrierAllowed(kind)) {
      throw StateError(
        'Turn on Online and ${kind.label} in Connectivity first.',
      );
    }
    final turn = _BotSetup();
    _takeBotTurn(kind, turn);
    var registration = _carrierRegistrationTurns[kind];
    var account = _snapshot.carrierAccounts[kind.name];
    bool current() =>
        identical(turn, _botTurn(kind)) &&
        identical(owner, appModeOwner) &&
        identity?.deviceId == device &&
        identical(account, _snapshot.carrierAccounts[kind.name]) &&
        _carrierAllowed(kind);
    bool checking() =>
        current() && identical(registration, _carrierRegistrationTurns[kind]);
    Never changed() => throw StateError('${kind.label} bot setup cancelled.');

    final C config;
    try {
      config = await check(checking);
    } catch (_) {
      if (!checking()) changed();
      rethrow;
    }
    if (!checking()) changed();
    final saved = encode(config);
    // Keep a working bot available if the replacement cannot be saved.
    // The staged write checks the same attempt right up to publication.
    await _saveClientRecord(kind.name, saved, checking);
    account = saved;
    if (!checking()) changed();
    final removal = Object();
    registration = removal;
    await _unregisterCarrierTransport(kind, removal);
    if (!checking()) changed();
    _forgetBotChannel(kind);
    await start();
    if (!current() || !_botBound(kind, _carrierTransports[kind])) changed();
    _setTransientStatus(status(config));
    if (!current()) changed();
    return config;
  }

  Future<void> _disableBotCarrier(TransportKind kind) async {
    final owner = appModeOwner;
    if (owner == null || !identical(owner, _openedVaultGeneration)) return;
    final turn = Object();
    _takeBotTurn(kind, turn);
    final account = _snapshot.carrierAccounts[kind.name];
    final removal = Object();
    bool current() =>
        identical(turn, _botTurn(kind)) &&
        identical(owner, appModeOwner) &&
        identical(removal, _carrierRegistrationTurns[kind]);
    await _unregisterCarrierTransport(kind, removal);
    if (!current() ||
        !identical(account, _snapshot.carrierAccounts[kind.name])) {
      return;
    }
    _forgetBotChannel(kind);
    if (account != null) {
      await _saveClientRecord(kind.name, null, current);
    }
    if (current()) _setTransientStatus('${kind.label} bot carrier removed.');
  }

  Future<void> _openBotCarrier<T extends ManagedCarrierChannel>(
    TransportKind kind, {
    required CarrierTransportAdapter Function() createAdapter,
    required T Function(
      CarrierTransportAdapter adapter,
      void Function(Duration wait) onRateLimited,
    )
    createChannel,
    required void Function(T channel) onAttach,
    required bool advertise,
  }) async {
    final owner = appModeOwner;
    final device = identity?.deviceId;
    final turn = _botTurn(kind);
    final account = _snapshot.carrierAccounts[kind.name];
    if (owner == null || device == null || account == null || !conestActive) {
      return;
    }
    final registration = _carrierRegistrationTurns[kind];
    final previous = _carrierTransports[kind];
    bool current() =>
        identical(owner, appModeOwner) &&
        identity?.deviceId == device &&
        conestActive &&
        identical(turn, _botTurn(kind)) &&
        identical(account, _snapshot.carrierAccounts[kind.name]) &&
        identical(registration, _carrierRegistrationTurns[kind]) &&
        identical(previous, _carrierTransports[kind]);

    final adapter = previous ?? createAdapter();
    await adapter.detach();
    if (!current()) return;
    late final T channel;
    channel = createChannel(adapter, (wait) {
      // Only the adapter that issued the request owns its server wait.
      // Same-profile restores may retain that exact channel.
      if (identical(channel, adapter.channel) && _botBound(kind, adapter)) {
        adapter.limiter?.pushedBack(retryAfter: wait);
      }
    });
    if (!current()) return;
    adapter.attach(channel);
    if (!current() || !identical(channel, adapter.channel)) {
      if (identical(channel, adapter.channel)) await adapter.detach();
      return;
    }
    onAttach(channel);
    // A cold restore also registers disabled carriers. The registry opens
    // the API only when the user's connection policy allows it to run.
    await registerCarrierTransport(adapter, advertise: advertise);
  }
}

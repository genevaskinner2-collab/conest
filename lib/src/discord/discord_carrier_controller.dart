part of '../messenger_controller.dart';

extension _DiscordCarrierController on MessengerController {
  void _retireDiscordBotSetup() => _retireBotSetup(TransportKind.discord);

  Future<String> _enableDiscordBot(String token, String channelId) async {
    final config = await _enableBotCarrier(
      TransportKind.discord,
      check: (current) =>
          checkDiscordBot(token, channelId, _discordNetwork, current: current),
      encode: (config) => config.toJson(),
      status: (_) => 'Discord bot carrier set up.',
      start: () => _startDiscordBot(),
    );
    return config.address;
  }

  Future<void> _disableDiscordBot() =>
      _disableBotCarrier(TransportKind.discord);

  Future<void> _startDiscordBot({bool advertise = true}) async {
    final config = discordBotConfig;
    if (config == null) return;
    late final DiscordCarrierChannel channel;
    await _openBotCarrier<DiscordCarrierChannel>(
      TransportKind.discord,
      createAdapter: () =>
          createDiscordCarrierAdapter(sealer: carrierSealer, now: _now),
      createChannel: (adapter, onRateLimited) =>
          channel = DiscordCarrierChannel(
            config: config,
            network: _discordNetwork,
            onRateLimited: onRateLimited,
            pollInterval: _discordNetwork.pollInterval,
            slowdown: () =>
                (_appInForeground ? 1 : 3) *
                (_energyPolicy.modeFor(_networkCostClass) == EnergyMode.saver
                    ? 2
                    : 1),
            onFrame: (sender, frame) {
              if (identical(channel, adapter.channel) &&
                  _botBound(TransportKind.discord, adapter) &&
                  _carrierAllowed(TransportKind.discord)) {
                adapter.receiveFrame(sender, frame);
              }
            },
            onStatusChanged: () {
              if (identical(channel, adapter.channel) &&
                  _botBound(TransportKind.discord, adapter)) {
                notifyListeners();
              }
            },
            log: (line) => appendDebugLog(line),
          ),
      onAttach: (channel) => _discordChannel = channel,
      advertise: advertise,
    );
  }
}

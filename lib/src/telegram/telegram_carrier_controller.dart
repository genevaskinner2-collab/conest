part of '../messenger_controller.dart';

extension _TelegramCarrierController on MessengerController {
  void _retireTelegramBotSetup() => _retireBotSetup(TransportKind.telegram);

  Future<String> _enableTelegramBot(String token) async {
    final bot = await _enableBotCarrier<TelegramBotConfig>(
      TransportKind.telegram,
      check: (_) => checkTelegramBot(token, _telegramNetwork),
      encode: (bot) => bot.toJson(),
      status: (bot) => 'Telegram bot carrier set up as @${bot.username}.',
      start: _startTelegramCarrier,
    );
    return bot.username;
  }

  Future<void> _disableTelegramBot() =>
      _disableBotCarrier(TransportKind.telegram);

  Future<void> _openTelegramBot({bool advertise = true}) async {
    final bot = telegramBotConfig;
    if (bot == null) return;
    const kind = TransportKind.telegram;
    await _openBotCarrier<TelegramCarrierChannel>(
      kind,
      createAdapter: () =>
          createTelegramCarrierAdapter(sealer: carrierSealer, now: _now),
      createChannel: (adapter, onRateLimited) {
        late final TelegramCarrierChannel channel;
        // A same-profile reload may keep this channel. A replacement must
        // immediately stop receiving callbacks from the outgoing bot.
        bool attached() =>
            appModeOwner != null &&
            identical(adapter.channel, channel) &&
            _botBound(kind, adapter);

        channel = TelegramCarrierChannel(
          config: bot,
          network: _telegramNetwork,
          onRateLimited: onRateLimited,
          onFrame: (sender, frame) {
            if (attached() && _carrierAllowed(kind)) {
              adapter.receiveFrame(sender, frame);
            }
          },
          onStatusChanged: () {
            if (attached()) notifyListeners();
          },
        );
        return channel;
      },
      onAttach: (channel) => _telegramChannel = channel,
      advertise: advertise,
    );
  }
}

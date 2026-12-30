import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';
import '../discord/discord_carrier.dart';
import '../transport_models.dart';
import 'bot_carrier_form.dart';
import 'carrier_switch.dart';

/// The Discord bot carrier in Settings → Connectivity: the token of a bot
/// created in the Discord developer portal, and its state.
class DiscordCarrierPanel extends StatefulWidget {
  const DiscordCarrierPanel({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<DiscordCarrierPanel> createState() => _DiscordCarrierPanelState();
}

class _DiscordCarrierPanelState extends BotCarrierForm<DiscordCarrierPanel> {
  final _channel = TextEditingController();

  @override
  MessengerController get controller => widget.controller;

  @override
  Object? get botBinding {
    final bot = controller.discordBotConfig;
    return (bot?.token, bot?.botId, bot?.username, bot?.channelId);
  }

  @override
  Future<void> saveBot(String token) async {
    await controller.enableDiscordCarrier(token, _channel.text);
  }

  @override
  Future<void> removeBot() => controller.disableDiscordCarrier();

  @override
  void clearBotFields() => _channel.clear();

  @override
  void dispose() {
    _channel.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final actions = botActions;
    final config = controller.discordBotConfig;
    final channel = controller.discordChannel;
    final theme = Theme.of(context);
    final form = config == null || editing;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CarrierSwitch(
          switchKey: const ValueKey('discord-carrier-switch'),
          controller: controller,
          kind: TransportKind.discord,
          title: 'Discord',
          subtitle: l10n.discordCarrierSubtitle,
          configured: config != null,
          busy: busy,
          run: actions.run,
          onSetUp: actions.setup,
          onRemove: actions.remove,
        ),
        if (config != null)
          ListTile(
            key: const ValueKey('discord-carrier-status'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              Icons.circle,
              size: 12,
              color: switch (channel?.state) {
                DiscordCarrierState.connected => Colors.green,
                DiscordCarrierState.connecting => Colors.amber,
                _ => theme.colorScheme.error,
              },
            ),
            title: SelectableText(
              config.username.isEmpty ? config.botId : config.username,
            ),
            subtitle: channel?.lastError == null
                ? null
                : Text(channel!.lastError!, maxLines: 3),
          ),
        if (config != null && !editing)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: const ValueKey('discord-change-bot'),
              onPressed: busy ? null : actions.edit,
              icon: const Icon(Icons.edit_outlined),
              label: Text(l10n.discordChangeBot),
            ),
          ),
        if (form) ...[
          Text(l10n.discordBotHelp, style: theme.textTheme.bodySmall),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('discord-token-field'),
            controller: tokenController,
            enabled: !busy,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            decoration: InputDecoration(
              labelText: l10n.discordBotTokenField,
              isDense: true,
            ),
          ),
          TextField(
            key: const ValueKey('discord-channel-field'),
            controller: _channel,
            enabled: !busy,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            decoration: InputDecoration(
              labelText: l10n.discordChannelField,
              isDense: true,
            ),
          ),
          if (editing)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  FilledButton(
                    key: const ValueKey('discord-save-bot'),
                    onPressed: busy ? null : actions.save,
                    child: Text(l10n.actionSave),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    key: const ValueKey('discord-cancel-bot'),
                    onPressed: busy ? null : actions.cancel,
                    child: Text(l10n.actionCancel),
                  ),
                ],
              ),
            ),
        ],
        if (error case final message?)
          Text(message, style: TextStyle(color: theme.colorScheme.error)),
      ],
    );
  }
}

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';
import '../telegram/telegram_carrier.dart';
import '../transport_models.dart';
import 'bot_carrier_form.dart';
import 'carrier_switch.dart';

/// The Telegram bot carrier in Settings → Connectivity: the token of a bot
/// the user made with @BotFather, and its state.
class TelegramCarrierPanel extends StatefulWidget {
  const TelegramCarrierPanel({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<TelegramCarrierPanel> createState() => _TelegramCarrierPanelState();
}

class _TelegramCarrierPanelState extends BotCarrierForm<TelegramCarrierPanel> {
  @override
  MessengerController get controller => widget.controller;

  @override
  Object? get botBinding {
    final bot = controller.telegramBotConfig;
    return (bot?.token, bot?.botId, bot?.username);
  }

  @override
  Future<void> saveBot(String token) async {
    await controller.enableTelegramCarrier(token);
  }

  @override
  Future<void> removeBot() => controller.disableTelegramCarrier();

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final actions = botActions;
    final config = controller.telegramBotConfig;
    final channel = controller.telegramChannel;
    final theme = Theme.of(context);
    final form = config == null || editing;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CarrierSwitch(
          switchKey: const ValueKey('telegram-carrier-switch'),
          controller: controller,
          kind: TransportKind.telegram,
          title: 'Telegram',
          subtitle: l10n.telegramCarrierSubtitle,
          configured: config != null,
          busy: busy,
          run: actions.run,
          onSetUp: actions.setup,
          onRemove: actions.remove,
        ),
        if (config != null)
          ListTile(
            key: const ValueKey('telegram-carrier-status'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              Icons.circle,
              size: 12,
              color: switch (channel?.state) {
                TelegramCarrierState.connected => Colors.green,
                TelegramCarrierState.connecting => Colors.amber,
                _ => theme.colorScheme.error,
              },
            ),
            title: SelectableText('@${config.username}'),
            subtitle: channel?.lastError == null
                ? null
                : Text(channel!.lastError!, maxLines: 3),
          ),
        if (config != null && !editing)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: const ValueKey('telegram-change-bot'),
              onPressed: busy ? null : actions.edit,
              icon: const Icon(Icons.edit_outlined),
              label: Text(l10n.telegramChangeBot),
            ),
          ),
        if (form) ...[
          Text(l10n.telegramBotHelp, style: theme.textTheme.bodySmall),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('telegram-token-field'),
            controller: tokenController,
            enabled: !busy,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: l10n.telegramBotTokenField,
              isDense: true,
            ),
          ),
          if (editing)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  FilledButton(
                    key: const ValueKey('telegram-save-bot'),
                    onPressed: busy ? null : actions.save,
                    child: Text(l10n.actionSave),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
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

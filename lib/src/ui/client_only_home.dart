import 'dart:async';

import 'package:flutter/material.dart';

import '../telegram/telegram_client.dart';

import '../app_locales.dart';
import '../conest_theme.dart';
import '../messenger_controller.dart';
import '../models.dart';
import 'app_mode_selector.dart';
import 'matrix_home_screen.dart';
import 'discord_chats_screen.dart';
import 'discord_client_panel.dart';
import 'discord_directory_screen.dart';
import 'telegram_chats_screen.dart';
import 'telegram_client_panel.dart';
import 'xmpp_chats_screen.dart';

/// The home screen of a client-only mode (Conest dormant), or null in the
/// Conest modes.
Widget? clientOnlyHome(
  MessengerController controller,
  ConestPalette palette, {
  bool canaryFeatures = false,
}) => switch (controller.appMode) {
  AppMode.matrixOnly => MatrixHomeScreen(
    controller: controller,
    palette: palette,
    notificationOpens: controller.platformBridge.notificationOpens,
  ),
  AppMode.xmppOnly => XmppHomeScreen(controller: controller, palette: palette),
  AppMode.telegramOnly => TelegramHomeScreen(
    controller: controller,
    palette: palette,
    canaryFeatures: canaryFeatures,
  ),
  AppMode.discordOnly => DiscordHomeScreen(
    canaryFeatures: canaryFeatures,
    controller: controller,
    palette: palette,
  ),
  AppMode.conest || AppMode.both => null,
};

/// Onboarding: use the app as a client of another network instead, with no
/// Conest identity.
class ClientOnlyChoices extends StatelessWidget {
  const ClientOnlyChoices({super.key, required this.controller});

  final MessengerController controller;

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const ValueKey('onboarding-xmpp-only'),
          onPressed: () => controller.setAppMode(AppMode.xmppOnly),
          icon: const Icon(Icons.chat_bubble_outline),
          label: Text(l10n.onbXmppInstead),
        ),
        if (controller.telegram.supported) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const ValueKey('onboarding-telegram-only'),
            onPressed: () => controller.setAppMode(AppMode.telegramOnly),
            icon: const Icon(Icons.send_outlined),
            label: Text(l10n.onbTelegramInstead),
          ),
        ],
        if (controller.discord.standaloneSupported) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const ValueKey('onboarding-discord-only'),
            onPressed: () => controller.setAppMode(AppMode.discordOnly),
            icon: const Icon(Icons.forum_outlined),
            label: Text(l10n.discordOnbInstead),
          ),
        ],
      ],
    );
  }
}

/// XMPP-only mode: the account's chats and nothing of Conest.
class XmppHomeScreen extends StatelessWidget {
  const XmppHomeScreen({
    super.key,
    required this.controller,
    required this.palette,
  });

  final MessengerController controller;
  final ConestPalette palette;

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final client = controller.xmppChatClient;
        final chats = controller.xmppChats.chats.values.toList()
          ..sort(
            (a, b) => (b.messages.lastOrNull?.at ?? DateTime(0)).compareTo(
              a.messages.lastOrNull?.at ?? DateTime(0),
            ),
          );
        return Scaffold(
          backgroundColor: palette.panel,
          appBar: AppBar(
            title: const Text('XMPP'),
            actions: [
              IconButton(
                tooltip: l10n.tabSettings,
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: Text(l10n.tabSettings)),
                      body: ListView(
                        padding: const EdgeInsets.all(20),
                        children: [
                          XmppChatsPanel(controller: controller),
                          const SizedBox(height: 24),
                          AppModeSelector(controller: controller),
                        ],
                      ),
                    ),
                  ),
                ),
                icon: const Icon(Icons.settings_outlined),
              ),
            ],
          ),
          floatingActionButton: client == null
              ? null
              : FloatingActionButton(
                  tooltip: l10n.xmppNewChat,
                  onPressed: () => startXmppChat(context, controller),
                  child: const Icon(Icons.edit_outlined),
                ),
          body: controller.xmppClientConfig == null
              ? SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.xmppSignIn,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      XmppChatsPanel(controller: controller),
                      const SizedBox(height: 24),
                      AppModeSelector(controller: controller),
                    ],
                  ),
                )
              : chats.isEmpty
              ? Center(child: Text(l10n.xmppNoChats))
              : ListView(
                  children: [
                    for (final chat in chats)
                      ListTile(
                        key: ValueKey('xmpp-chat-${chat.jid}'),
                        leading: CircleAvatar(
                          child: Icon(
                            chat.room
                                ? Icons.group_outlined
                                : Icons.person_outline,
                          ),
                        ),
                        title: Text(
                          xmppChatTitle(controller, chat),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          chat.request
                              ? l10n.xmppRequestShort
                              : xmppPreview(context, chat.messages.lastOrNull),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: chat.unread > 0
                            ? Badge(label: Text('${chat.unread}'))
                            : null,
                        onTap: () =>
                            openXmppChat(context, controller, chat.jid),
                      ),
                  ],
                ),
        );
      },
    );
  }
}

/// Telegram-only mode: the account's chats and nothing of Conest.
class TelegramHomeScreen extends StatefulWidget {
  const TelegramHomeScreen({
    super.key,
    required this.controller,
    required this.palette,
    this.canaryFeatures = false,
  });

  final MessengerController controller;
  final ConestPalette palette;
  final bool canaryFeatures;

  @override
  State<TelegramHomeScreen> createState() => _TelegramHomeScreenState();
}

class _TelegramHomeScreenState extends State<TelegramHomeScreen> {
  late StreamSubscription<String> _opens;

  void _listen() {
    final controller = widget.controller;
    _opens = controller.platformBridge.notificationOpens.listen((id) {
      if (!mounted ||
          !identical(controller, widget.controller) ||
          controller.appMode != AppMode.telegramOnly) {
        return;
      }
      openTelegramNotification(
        context,
        controller,
        id,
        canaryFeatures: widget.canaryFeatures,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(TelegramHomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller)) {
      unawaited(_opens.cancel());
      _listen();
    }
  }

  @override
  void dispose() {
    unawaited(_opens.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final palette = widget.palette;
    final canaryFeatures = widget.canaryFeatures;
    final l10n = l10nOf(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final service = controller.telegram;
        final client = service.client;
        final actor = client?.selfUserId ?? 0;
        final login = client?.bridgeLogin;
        final ready = client != null &&
            client.auth == TgAuth.ready &&
            service.ownsClient(client);
        return Scaffold(
          backgroundColor: palette.panel,
          appBar: AppBar(
            title: const Text('Telegram'),
            actions: [
              if (ready && login != null)
                TelegramHomeAccounts(
                  key: ObjectKey(login),
                  controller: controller,
                ),
              IconButton(
                tooltip: l10n.tabSettings,
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: Text(l10n.tabSettings)),
                      body: ListView(
                        padding: const EdgeInsets.all(20),
                        children: [
                          TelegramClientPanel(controller: controller),
                          const SizedBox(height: 24),
                          AppModeSelector(controller: controller),
                        ],
                      ),
                    ),
                  ),
                ),
                icon: const Icon(Icons.settings_outlined),
              ),
            ],
          ),
          body: service.changingAccount
              ? Center(child: Text(l10n.telegramConnecting))
              : ready
              ? TelegramChatList(
                  client: client,
                  canaryFeatures: canaryFeatures,
                  open: (id) {
                    if (login == null || !service.ownsClient(client)) return;
                    openTelegramChat(
                      context,
                      controller,
                      id,
                      client: client,
                      actor: actor,
                      expectedLogin: login,
                      canaryFeatures: canaryFeatures,
                    );
                  },
                )
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TelegramClientPanel(controller: controller),
                      const SizedBox(height: 24),
                      AppModeSelector(controller: controller),
                    ],
                  ),
                ),
        );
      },
    );
  }
}

/// Discord-only mode: the account's chats and nothing of Conest.
class DiscordHomeScreen extends StatelessWidget {
  const DiscordHomeScreen({
    super.key,
    required this.controller,
    required this.palette,
    this.canaryFeatures = false,
  });

  final MessengerController controller;
  final ConestPalette palette;
  final bool canaryFeatures;

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final client = controller.discord.client;
        final ready = client?.signedIn ?? false;
        Widget settings() => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DiscordClientPanel(controller: controller),
            const SizedBox(height: 24),
            AppModeSelector(controller: controller),
          ],
        );
        if (!ready) {
          final home = discordDirectoryHome(controller, settings: settings);
          if (home != null) return home;
        }
        return Scaffold(
          backgroundColor: palette.panel,
          appBar: AppBar(
            title: const Text('Discord'),
            actions: [
              IconButton(
                tooltip: l10n.tabSettings,
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: Text(l10n.tabSettings)),
                      body: ListView(
                        padding: const EdgeInsets.all(20),
                        children: [settings()],
                      ),
                    ),
                  ),
                ),
                icon: const Icon(Icons.settings_outlined),
              ),
            ],
          ),
          body: ready
              ? DiscordChatList(
                  controller: controller,
                  client: client!,
                  canaryFeatures: canaryFeatures,
                )
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: settings(),
                ),
        );
      },
    );
  }
}

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../app_locales.dart';
import '../messenger_controller.dart';
import '../network_errors.dart';

/// Personal accounts from older builds can be forgotten locally. Only an
/// offline preview offers sign-in. Bot setup has its own carrier panel.
class DiscordClientPanel extends StatefulWidget {
  const DiscordClientPanel({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<DiscordClientPanel> createState() => _DiscordClientPanelState();
}

class _DiscordClientPanelState extends State<DiscordClientPanel> {
  String? _selected;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(DiscordClientPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
      _selected = null;
      _busy = false;
      _error = null;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<bool> _warn(AppLocalizations l10n) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.discordWarningTitle),
          scrollable: true,
          content: Text(l10n.discordWarningBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.actionCancel),
            ),
            FilledButton(
              key: const ValueKey('discord-accept-risk'),
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.discordWarningAccept),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _enable(String id) async {
    final owner = widget.controller;
    final service = owner.discord;
    final current = service.review(id);
    if (_busy || !current()) return;
    bool sameOwner() => mounted && identical(owner, widget.controller);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final accepted = await _warn(l10nOf(context));
      if (!accepted || !sameOwner() || !current()) return;
      await service.enable(id, acceptedRisk: true);
    } catch (error) {
      if (sameOwner()) setState(() => _error = describeActionError(error));
    } finally {
      if (sameOwner()) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    final service = widget.controller.discord;
    if (!service.supported) {
      final owner = widget.controller;
      final remove = owner.removeDormantDiscordAccount;
      if (remove == null) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.discordLocalAccount, style: theme.textTheme.titleSmall),
          Text(l10n.uiDisabledF4F447),
          OutlinedButton(
            key: const ValueKey('discord-remove'),
            onPressed: _busy
                ? null
                : () async {
                    if (!mounted ||
                        _busy ||
                        !identical(owner, widget.controller)) {
                      return;
                    }
                    setState(() {
                      _busy = true;
                      _error = null;
                    });
                    try {
                      await remove();
                    } catch (_) {
                      if (mounted && identical(owner, widget.controller)) {
                        _error = l10n.uiSaveFailedValue534182(
                          l10n.uiRetry9F5CD8,
                        );
                      }
                    } finally {
                      if (mounted && identical(owner, widget.controller)) {
                        setState(() => _busy = false);
                      }
                    }
                  },
            child: Text(l10n.uiRemoveLocalCopy80FA01),
          ),
          if (_error != null)
            Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
        ],
      );
    }
    final client = service.client;
    final profiles = service.network.offlineProfiles;
    final id = profiles.containsKey(_selected)
        ? _selected!
        : profiles.keys.first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l10n.discordClientTitle, style: theme.textTheme.titleSmall),
        Text(l10n.discordClientSubtitle, style: theme.textTheme.bodySmall),
        const SizedBox(height: 8),
        if (client != null && client.signedIn) ...[
          ListTile(
            key: const ValueKey('discord-signed-in'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.circle, size: 12, color: Colors.green),
            title: Text(l10n.discordSignedInAs(client.selfName)),
          ),
          OutlinedButton(
            key: const ValueKey('discord-remove'),
            onPressed: _busy
                ? null
                : () async {
                    await service.disable();
                  },
            child: Text(l10n.telegramLogOut),
          ),
        ] else ...[
          DropdownButton<String>(
            key: const ValueKey('discord-preview-profile'),
            value: id,
            isExpanded: true,
            items: [
              for (final entry in profiles.entries)
                DropdownMenuItem(
                  value: entry.key,
                  child: Text(
                    entry.value.name,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: _busy
                ? null
                : (value) => setState(() => _selected = value),
          ),
          const SizedBox(height: 8),
          FilledButton(
            key: const ValueKey('discord-enable'),
            onPressed: _busy ? null : () => _enable(id),
            child: Text(l10n.actionContinue),
          ),
        ],
        if (_error != null)
          Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
      ],
    );
  }
}

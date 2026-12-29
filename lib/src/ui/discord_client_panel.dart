import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../app_locales.dart';
import '../messenger_controller.dart';
import '../network_errors.dart';
import 'discord_directory_screen.dart';
import 'route_visibility.dart';

/// OAuth sign-in, offline previews and old local account removal are separate
/// from the bot transport. Legacy credentials cannot enter the OAuth flow.
class DiscordClientPanel extends StatefulWidget {
  const DiscordClientPanel({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<DiscordClientPanel> createState() => _DiscordClientPanelState();
}

class _DiscordClientPanelState extends State<DiscordClientPanel> {
  Object? _profile;
  Object _view = Object();
  DialogRoute<bool>? _warning;
  Object? _warningSelection;
  String? _selected;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _profile = widget.controller.appModeOwner;
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(DiscordClientPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final replaced = !identical(oldWidget.controller, widget.controller);
    if (replaced) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    _syncProfile(replaced: replaced);
  }

  void _syncProfile({bool replaced = false}) {
    final profile = widget.controller.appModeOwner;
    if (!replaced && identical(profile, _profile)) {
      if (_warningSelection != null &&
          !identical(
            _warningSelection,
            widget.controller.discord.oauth.selection,
          )) {
        _closeWarning();
      }
      return;
    }
    _profile = profile;
    _view = Object();
    _selected = null;
    _busy = false;
    _error = null;
    _closeWarning();
  }

  void _closeWarning() {
    final dialog = _warning;
    if (dialog == null) return;
    _warning = null;
    _warningSelection = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _closeWarning();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() => _syncProfile());
  }

  bool _current(Object view) =>
      mounted &&
      identical(view, _view) &&
      _profile != null &&
      identical(widget.controller.appModeOwner, _profile);

  bool _visible(Object view) {
    final state = WidgetsBinding.instance.lifecycleState;
    return _current(view) &&
        (state == null || state == AppLifecycleState.resumed) &&
        TickerMode.valuesOf(context).enabled &&
        allContainingRoutesCurrent(context);
  }

  Future<bool> _warn(
    AppLocalizations l10n, [
    DiscordConsentReview? access,
  ]) async {
    late final DialogRoute<bool> dialog;
    void answer(bool accepted) {
      if (identical(_warning, dialog) && dialog.isCurrent) {
        dialog.navigator?.pop(accepted);
      }
    }

    dialog = DialogRoute<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.discordWarningTitle),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.discordWarningBody),
            if (access != null) ...[
              const Divider(height: 24),
              Text(
                switch (access.action) {
                  DiscordConsentAction.signIn => 'Sign in through your browser',
                  DiscordConsentAction.resume => 'Resume @${access.username}',
                  DiscordConsentAction.replace =>
                    'Replace the saved sign-in for @${access.username}',
                },
                style: Theme.of(context).textTheme.titleSmall,
                textDirection: TextDirection.ltr,
              ),
              if (access.userId case final id?)
                Text('Discord account $id', textDirection: TextDirection.ltr),
              Text(
                'Application ${access.applicationId}',
                textDirection: TextDirection.ltr,
              ),
              const SizedBox(height: 8),
              const Text(
                'Read your profile, server list and your membership details.',
              ),
              if (access.connections)
                const Text(
                  'Includes linked accounts, even those hidden from your profile.',
                ),
              const SizedBox(height: 8),
              Text(
                access.remember
                    ? 'Keep a refresh grant in this encrypted profile to resume later.'
                    : 'Use this sign-in for this session only.',
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => answer(false),
            child: Text(l10n.actionCancel),
          ),
          FilledButton(
            key: const ValueKey('discord-accept-risk'),
            onPressed: () => answer(true),
            child: Text(l10n.discordWarningAccept),
          ),
        ],
      ),
    );
    _warning = dialog;
    _warningSelection = access == null
        ? null
        : widget.controller.discord.oauth.selection;
    try {
      return await Navigator.of(context, rootNavigator: true).push(dialog) ==
          true;
    } finally {
      if (identical(_warning, dialog)) {
        _warning = null;
        _warningSelection = null;
      }
    }
  }

  Future<void> _run(
    Object view,
    Future<void> Function() action, {
    bool removing = false,
    bool Function()? allowed,
  }) async {
    if (_busy || !_visible(view) || allowed?.call() == false) return;
    final l10n = l10nOf(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (_current(view)) {
        _error = removing
            ? l10n.uiSaveFailedValue534182(l10n.uiRetry9F5CD8)
            : describeActionError(error);
      }
    } finally {
      if (_current(view)) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_profile == null) return const SizedBox.shrink();
    final view = _view;
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    final service = widget.controller.discord;
    Widget removeButton(
      String label,
      Future<void> Function() remove, {
      bool Function()? allowed,
    }) => OutlinedButton(
      key: const ValueKey('discord-remove'),
      onPressed: _busy
          ? null
          : () => _run(view, remove, removing: true, allowed: allowed),
      child: Text(label),
    );

    if (!service.supported) {
      final remove = widget.controller.removeDormantDiscordAccount;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (service.canConnect != null)
            DiscordOAuthPanel(
              key: ObjectKey(_profile),
              controller: widget.controller,
              review: (access) => _warn(l10n, access),
              visible: () => _visible(view),
            ),
          if (remove != null) ...[
            Text(l10n.discordLocalAccount, style: theme.textTheme.titleSmall),
            Text(l10n.uiDisabledF4F447),
            removeButton(l10n.uiRemoveLocalCopy80FA01, remove),
          ],
          if (_error != null)
            Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
        ],
      );
    }
    final client = service.client;
    final profiles = service.network.offlineProfiles;
    final saved = service.savedPreviewId;
    final signedInAs =
        client != null && client.signedIn && client.selfId == saved
        ? client.selfName
        : null;
    // disable() retires the client before writing. If the write fails the
    // saved preview can still be removed without opening another session.
    final reviewRemoval =
        saved != null && (client == null || signedInAs != null)
        ? service.review(saved)
        : null;
    final id = profiles.containsKey(_selected)
        ? _selected!
        : saved ?? profiles.keys.first;
    final review = id == saved && reviewRemoval != null
        ? reviewRemoval
        : service.review(id);
    bool current() => identical(service.client, client) && review();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l10n.discordClientTitle, style: theme.textTheme.titleSmall),
        Text(l10n.discordClientSubtitle, style: theme.textTheme.bodySmall),
        const SizedBox(height: 8),
        if (signedInAs != null)
          ListTile(
            key: const ValueKey('discord-signed-in'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.circle, size: 12, color: Colors.green),
            title: Text(l10n.discordSignedInAs(signedInAs)),
          )
        else if (reviewRemoval != null)
          Text('${l10n.discordLocalAccount} · ${profiles[saved]!.name}'),
        if (reviewRemoval != null)
          removeButton(
            signedInAs != null
                ? l10n.telegramLogOut
                : l10n.uiRemoveLocalCopy80FA01,
            service.disable,
            allowed: () =>
                reviewRemoval() &&
                identical(service.client, client) &&
                service.savedPreviewId == saved &&
                (client == null || client.signedIn && client.selfId == saved),
          ),
        if (signedInAs == null) ...[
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
                : (value) {
                    if (_busy ||
                        !_visible(view) ||
                        !current() ||
                        !profiles.containsKey(value)) {
                      return;
                    }
                    setState(() {
                      _view = Object();
                      _selected = value;
                      _error = null;
                    });
                  },
          ),
          const SizedBox(height: 8),
          FilledButton(
            key: const ValueKey('discord-enable'),
            onPressed: _busy
                ? null
                : () => _run(view, () async {
                    final accepted = await _warn(l10n);
                    if (!accepted || !_visible(view) || !current()) return;
                    await service.enable(id, acceptedRisk: true);
                  }, allowed: current),
            child: Text(l10n.actionContinue),
          ),
        ],
        if (_error != null)
          Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
      ],
    );
  }
}

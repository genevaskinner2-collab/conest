import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../app_locales.dart';
import '../bitchat_carrier.dart';
import '../connection_setup.dart';
import '../messenger_controller.dart';
import '../models.dart' show defaultRelayPort;
import '../transport_models.dart';
import '../xmpp/xmpp_registration.dart';
import 'bitchat_carrier_panel.dart';
import 'discord_carrier_panel.dart';
import 'email_carrier_panel.dart';
import 'matrix_account_panel.dart';
import 'meshcore_carrier_panel.dart';
import 'meshtastic_carrier_panel.dart';
import 'nostr_carrier_panel.dart';
import 'reticulum_carrier_panel.dart';
import 'telegram_carrier_panel.dart';
import 'tor_carrier_panel.dart';
import 'xmpp_carrier_panel.dart';

XmppCaptchaSolver setupSolver(BuildContext context, ConnectionSetup setup) {
  // The root overlay survives the transition from setup into chats.
  final navigator = Navigator.of(context, rootNavigator: true);
  return (challenge) async {
    if (!setup.current() || !navigator.mounted) return null;
    final overlay = navigator.overlay;
    if (overlay == null || !overlay.mounted) return null;
    return showXmppCaptcha(overlay.context, challenge, setup.current);
  };
}

String _hint(AppLocalizations l, TransportKind route) => switch (route) {
  TransportKind.lan => l.setupNearby,
  TransportKind.iroh => l.setupDirect,
  TransportKind.conestRelay => l.setupRelay,
  TransportKind.nostr => l.setupNostr,
  TransportKind.tor => l.setupTor,
  TransportKind.bitchat => l.setupBattery,
  TransportKind.deltaChat || TransportKind.xmpp => l.setupSignup,
  TransportKind.reticulum ||
  TransportKind.meshtastic ||
  TransportKind.meshCore => l.setupRadio,
  TransportKind.optical => l.setupOptical,
  _ => l.setupService,
};

IconData _routeIcon(TransportKind route) => switch (route) {
  TransportKind.lan || TransportKind.localSend => Icons.wifi,
  TransportKind.iroh => Icons.swap_horiz,
  TransportKind.conestRelay => Icons.dns_outlined,
  TransportKind.optical => Icons.qr_code_scanner,
  TransportKind.deltaChat => Icons.mail_outline,
  TransportKind.reticulum ||
  TransportKind.meshtastic ||
  TransportKind.meshCore => Icons.settings_input_antenna,
  TransportKind.bitchat => Icons.bluetooth,
  TransportKind.tor => Icons.shield_outlined,
  TransportKind.nostr => Icons.hub_outlined,
  TransportKind.matrix || TransportKind.xmpp => Icons.forum_outlined,
  TransportKind.telegram || TransportKind.discord => Icons.smart_toy_outlined,
};

bool _supported(MessengerController c, TransportKind route) => switch (route) {
  TransportKind.tor => c.torAvailable,
  TransportKind.bitchat => c.bitchatAvailable,
  TransportKind.matrix => c.matrixCarrierAvailable,
  _ => route.userVisible,
};

bool _hasPanel(TransportKind route) =>
    route.isCarrier || route == TransportKind.conestRelay;

bool _configured(MessengerController c, TransportKind route) {
  if (c.identity?.connectivity.policyFor(route) == TransportPolicy.disabled) {
    return false;
  }
  return switch (route) {
    TransportKind.deltaChat => c.emailCarrierConfig != null,
    TransportKind.nostr => c.nostrCarrierConfig != null,
    TransportKind.bitchat => c.bitchatCarrierConfig != null,
    TransportKind.tor => c.torCarrierConfig != null,
    TransportKind.xmpp => c.xmppCarrierConfig != null,
    TransportKind.reticulum => c.reticulumCarrierConfig != null,
    TransportKind.meshtastic => c.meshtasticCarrierConfig != null,
    TransportKind.meshCore => c.meshCoreCarrierConfig != null,
    TransportKind.telegram => c.telegramBotConfig != null,
    TransportKind.discord => c.discordBotConfig != null,
    TransportKind.matrix => c.matrixClient?.signedIn == true,
    TransportKind.conestRelay => c.configuredRelays.isNotEmpty,
    _ => true,
  };
}

Widget? _panel(MessengerController c, TransportKind route) => switch (route) {
  TransportKind.bitchat => BitchatCarrierPanel(controller: c),
  TransportKind.deltaChat => EmailCarrierPanel(controller: c),
  TransportKind.nostr => NostrCarrierPanel(controller: c),
  TransportKind.tor => TorCarrierPanel(controller: c),
  TransportKind.xmpp => XmppCarrierPanel(controller: c),
  TransportKind.matrix => MatrixAccountPanel(controller: c),
  TransportKind.telegram => TelegramCarrierPanel(controller: c),
  TransportKind.discord => DiscordCarrierPanel(controller: c),
  TransportKind.meshtastic => MeshtasticCarrierPanel(controller: c),
  TransportKind.meshCore => MeshCoreCarrierPanel(controller: c),
  TransportKind.reticulum => ReticulumCarrierPanel(controller: c),
  TransportKind.conestRelay => _RelaySetup(controller: c),
  _ => null,
};

class _RelaySetup extends StatefulWidget {
  const _RelaySetup({required this.controller});
  final MessengerController controller;
  @override
  State<_RelaySetup> createState() => _RelaySetupState();
}

class _RelaySetupState extends State<_RelaySetup> {
  final host = TextEditingController();
  final port = TextEditingController(text: '$defaultRelayPort');
  bool busy = false;
  bool error = false;

  @override
  void dispose() {
    host.dispose();
    port.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = l10nOf(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: host,
          decoration: InputDecoration(labelText: l.onbRelayHost),
        ),
        TextField(
          controller: port,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(labelText: l.onbRelayPort),
        ),
        if (error) Text(l.setupFailed),
        FilledButton(
          onPressed: busy
              ? null
              : () async {
                  setState(() => busy = true);
                  try {
                    final n = int.parse(port.text.trim());
                    if (host.text.trim().isEmpty || n < 1 || n > 65535) {
                      throw const FormatException();
                    }
                    await widget.controller.addRelay(
                      host: host.text.trim(),
                      port: n,
                    );
                    if (context.mounted) Navigator.pop(context);
                  } catch (_) {
                    if (mounted) {
                      setState(() {
                        busy = false;
                        error = true;
                      });
                    }
                  }
                },
          child: Text(l.transportsBannerAction),
        ),
      ],
    );
  }
}

Future<void> _configure(
  BuildContext context,
  MessengerController c,
  TransportKind kind,
) async {
  final panel = _panel(c, kind);
  if (panel == null || !_supported(c, kind)) return;
  final owner = c.nostrSettingsOwner;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(kind.label),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: ListenableBuilder(
            listenable: c,
            builder: (context, _) => identical(owner, c.nostrSettingsOwner)
                ? panel
                : const SizedBox.shrink(),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10nOf(context).uiDoneE9B450),
        ),
      ],
    ),
  );
}

class SetupReport extends StatefulWidget {
  const SetupReport({
    super.key,
    required this.controller,
    required this.setup,
    this.showSaved = false,
  });
  final MessengerController controller;
  final ConnectionSetup setup;
  final bool showSaved;

  @override
  State<SetupReport> createState() => _SetupReportState();
}

class _SetupReportState extends State<SetupReport> {
  MessengerController get controller => widget.controller;
  ConnectionSetup get setup => widget.setup;
  Record? revision;
  late Map<TransportKind, SetupResult> states;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(SetupReport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == controller &&
        oldWidget.setup == setup &&
        oldWidget.showSaved == widget.showSaved) {
      return;
    }
    _stop(oldWidget);
    _listen();
  }

  void _listen() {
    setup.addListener(_changed);
    if (setup.stillConfigured != null) controller.addListener(_profileChanged);
    _read();
  }

  void _stop(SetupReport report) {
    report.setup.removeListener(_changed);
    if (report.setup.stillConfigured != null) {
      report.controller.removeListener(_profileChanged);
    }
  }

  @override
  void dispose() {
    _stop(widget);
    super.dispose();
  }

  Record? get _revision => !setup.current() || setup.stillConfigured == null
      ? null
      : (
          controller.carrierAccountRevision,
          controller.identity?.connectivity,
          controller.identity?.configuredRelays.isNotEmpty,
          controller.bitchatChannel?.state,
        );

  void _profileChanged() {
    if (revision != _revision) _changed();
  }

  void _changed() => setState(_read);

  void _read() {
    revision = _revision;
    states = setup.report(
      showSaved: widget.showSaved,
      bluetoothStarting:
          revision != null &&
          controller.bitchatChannel?.state == BitchatCarrierState.starting,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = l10nOf(context);
    if (!setup.current()) return const SizedBox.shrink();
    final completed = states.values
        .where(
          (state) =>
              state != SetupResult.pending && state != SetupResult.working,
        )
        .length;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          liveRegion: true,
          child: Text(
            setup.busy ? l.setupRunning : l.setupResults,
            style: Theme.of(
              context,
            ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
        if (setup.busy && states.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: LinearProgressIndicator(
              value: completed / states.length,
              borderRadius: BorderRadius.circular(4),
            ),
          )
        else
          const Divider(height: 24, thickness: 0),
        // Keep each retry target in place while other checks finish.
        for (final entry in states.entries)
          _result(context, entry.key, entry.value),
      ],
    );
  }

  Widget _result(BuildContext context, TransportKind kind, SetupResult status) {
    final l = l10nOf(context);
    final colors = Theme.of(context).colorScheme;
    final supported = _supported(controller, kind);
    final policy = controller.identity?.connectivity.policyFor(kind);
    final blocked = switch (policy) {
      TransportPolicy.disabled => l.uiDisabledF4F447,
      TransportPolicy.askBeforeUse => l.uiAskFirst1AEB84,
      _ => null,
    };
    final session = setup;
    bool actionable() =>
        mounted &&
        identical(session, setup) &&
        session.current() &&
        states[kind] == status &&
        controller.identity?.connectivity.policyFor(kind) == policy;
    final retry =
        supported &&
        blocked == null &&
        (status == SetupResult.failed || status == SetupResult.needsInput);
    final (label, icon, color) = switch (status) {
      SetupResult.configured => (
        l.setupConfigured,
        Icons.check_circle,
        colors.primary,
      ),
      SetupResult.needsInput => (
        l.setupInput,
        Icons.person_outline,
        colors.onSurfaceVariant,
      ),
      SetupResult.failed => (l.setupFailed, Icons.error_outline, colors.error),
      SetupResult.working => (l.setupRunning, Icons.schedule, colors.primary),
      SetupResult.pending => (
        l.uiQueued6A5998,
        Icons.hourglass_empty,
        colors.onSurfaceVariant,
      ),
    };
    final signup =
        retry &&
        widget.showSaved &&
        (kind == TransportKind.deltaChat || kind == TransportKind.xmpp);
    final subtitle = supported ? blocked ?? label : l.setupUnavailable;
    return ListTile(
      key: ValueKey('setup-result-${kind.name}'),
      contentPadding: EdgeInsets.zero,
      leading: CircleAvatar(
        radius: 18,
        backgroundColor: colors.surfaceContainerHighest,
        child: Icon(
          supported && blocked == null ? icon : Icons.block,
          size: 21,
          color: supported && blocked == null ? color : colors.onSurfaceVariant,
        ),
      ),
      title: Text(
        kind.label,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        signup ? '$subtitle\n${l.setupSignup}' : subtitle,
        style: TextStyle(color: colors.onSurfaceVariant),
      ),
      trailing: retry
          ? IconButton(
              tooltip: '${l.uiRetry9F5CD8} · ${kind.label}',
              icon: const Icon(Icons.refresh),
              onPressed: () {
                if (!actionable()) return;
                setup.start(
                  [kind],
                  background: false,
                  solve: setupSolver(context, setup),
                );
              },
            )
          : null,
      onTap: retry && _hasPanel(kind)
          ? () async {
              if (!actionable()) return;
              final profile = controller;
              await _configure(context, profile, kind);
              session.refreshConfigured(profile, kind);
            }
          : null,
    );
  }
}

class SetupBanner extends StatelessWidget {
  const SetupBanner({
    super.key,
    required this.controller,
    this.inSettings = false,
    this.showSaved = false,
  });
  final bool inSettings;
  final bool showSaved;
  final MessengerController controller;

  @override
  Widget build(BuildContext context) {
    final setup = ConnectionSetup.existing(controller);
    final saved = inSettings && showSaved;
    if (setup == null && !saved) return const SizedBox.shrink();
    final owner = controller.nostrSettingsOwner;
    final l = l10nOf(context);
    Widget tile(BuildContext context, Widget? _) {
      if (setup != null &&
          (!setup.current() ||
              (!inSettings && setup.dismissed) ||
              (!saved && !setup.hasAttempts))) {
        return const SizedBox.shrink();
      }
      return Material(
        color: inSettings
            ? Colors.transparent
            : Theme.of(context).colorScheme.surfaceContainerLow,
        child: ListTile(
          key: ValueKey(inSettings ? 'settings-setup-results' : 'setup-banner'),
          contentPadding: inSettings ? EdgeInsets.zero : null,
          dense: !inSettings,
          leading: Icon(
            inSettings ? Icons.checklist_rounded : Icons.hub_outlined,
          ),
          title: Text(setup?.busy == true ? l.setupRunning : l.setupResults),
          trailing: inSettings
              ? const Icon(Icons.chevron_right)
              : IconButton(
                  tooltip: l.actionClose,
                  icon: const Icon(Icons.close),
                  onPressed: setup!.dismiss,
                ),
          onTap: () {
            if (!context.mounted ||
                !identical(owner, controller.nostrSettingsOwner) ||
                controller.identity == null ||
                !controller.conestActive) {
              return;
            }
            final session = ConnectionSetup.forProfile(controller);
            showDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                content: SizedBox(
                  width: 440,
                  child: SingleChildScrollView(
                    child: SetupReport(
                      controller: controller,
                      setup: session,
                      showSaved: saved,
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(l.actionClose),
                  ),
                ],
              ),
            );
          },
        ),
      );
    }

    if (setup == null) return tile(context, null);
    return ListenableBuilder(listenable: setup, builder: tile);
  }
}

class RouteChoices extends StatefulWidget {
  const RouteChoices({
    super.key,
    required this.controller,
    required this.guided,
    required this.onDone,
    required this.onBack,
  });
  final MessengerController controller;
  final bool guided;
  final VoidCallback onDone;
  final VoidCallback onBack;
  @override
  State<RouteChoices> createState() => _RouteChoicesState();
}

class _RouteChoicesState extends State<RouteChoices> {
  int index = 0;
  bool busy = false;
  bool failed = false;
  late final Object owner = widget.controller.nostrSettingsOwner;
  late final routes = [
    for (final route in {...automaticRoutes, ...TransportKind.values})
      if (_supported(widget.controller, route)) route,
  ];

  Future<void> _choose(TransportKind route, bool enabled) async {
    if (busy) return;
    final c = widget.controller;
    bool current() => mounted && identical(owner, c.nostrSettingsOwner);
    if (!current()) return;
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      final prefs = c.identity!.connectivity;
      final policy = !enabled
          ? TransportPolicy.disabled
          : route == TransportKind.optical
          ? TransportPolicy.askBeforeUse
          : TransportPolicy.automatic;
      if (prefs.policyFor(route) != policy) {
        await c.updateGlobalConnectivity(
          prefs.copyWith(
            lanEnabled: route == TransportKind.lan ? enabled : null,
            transportPolicies: {...prefs.transportPolicies, route: policy},
          ),
        );
      }
      if (!mounted || !current()) return;
      if (enabled &&
          widget.guided &&
          automaticRoutes.contains(route) &&
          (route != TransportKind.conestRelay ||
              c.configuredRelays.isNotEmpty)) {
        final setup = ConnectionSetup.forProfile(c);
        setup.start(
          [route],
          background: false,
          solve: setupSolver(context, setup),
        );
      } else if (enabled && _hasPanel(route)) {
        await _configure(context, c, route);
      }
      if (!current() || !widget.guided) return;
      if (index + 1 == routes.length) {
        widget.onDone();
      } else {
        setState(() => index++);
      }
    } catch (_) {
      if (current()) setState(() => failed = true);
    } finally {
      if (current()) setState(() => busy = false);
    }
  }

  void _back() {
    if (busy) return;
    if (widget.guided && index > 0) {
      setState(() {
        index--;
        failed = false;
      });
    } else {
      widget.onBack();
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _back();
    },
    child: _choices(context),
  );

  Widget _choices(BuildContext context) {
    final l = l10nOf(context);
    final theme = Theme.of(context);
    final c = widget.controller;
    final kind = routes[index];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            BackButton(onPressed: _back),
            Expanded(
              child: Text(
                widget.guided ? l.setupGuided : l.setupManual,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (widget.guided)
              Text(
                '${index + 1} / ${routes.length}',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
        if (widget.guided) ...[
          LinearProgressIndicator(
            value: (index + 1) / routes.length,
            borderRadius: BorderRadius.circular(4),
          ),
          const SizedBox(height: 28),
          Center(
            child: CircleAvatar(
              radius: 32,
              backgroundColor: theme.colorScheme.primary.withValues(alpha: .12),
              child: Icon(
                _routeIcon(kind),
                color: theme.colorScheme.onPrimaryContainer,
                size: 30,
              ),
            ),
          ),
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            header: true,
            child: Text(
              kind.label,
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (automaticRoutes.contains(kind))
            Text(
              l.setupRecommended,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.onPrimaryContainer,
              ),
            ),
          const SizedBox(height: 12),
          Text(
            _hint(l, kind),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyLarge?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 28),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('setup-no'),
                  onPressed: busy ? null : () => _choose(kind, false),
                  child: Text(l.setupNo),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  key: const ValueKey('setup-yes'),
                  onPressed: busy ? null : () => _choose(kind, true),
                  child: Text(l.setupYes),
                ),
              ),
            ],
          ),
        ] else ...[
          const Divider(height: 1, thickness: 0),
          for (final route in routes)
            ListTile(
              key: ValueKey('setup-manual-${route.name}'),
              contentPadding: EdgeInsets.zero,
              minLeadingWidth: 24,
              horizontalTitleGap: 12,
              leading: Icon(
                _routeIcon(route),
                color: theme.colorScheme.onSurfaceVariant,
              ),
              title: Text(
                route.label,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                _hint(l, route),
                style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
              ),
              trailing: Switch(
                value: _configured(c, route),
                onChanged: busy ? null : (value) => _choose(route, value),
              ),
              onTap: busy || !_hasPanel(route)
                  ? null
                  : () => _choose(route, true),
            ),
          FilledButton(
            onPressed: busy ? null : widget.onDone,
            child: Text(l.setupChats),
          ),
        ],
        if (failed)
          Text(l.setupFailed, style: TextStyle(color: theme.colorScheme.error)),
      ],
    );
  }
}

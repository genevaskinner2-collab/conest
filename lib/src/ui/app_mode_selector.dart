import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';
import '../models.dart';
import 'route_visibility.dart';

/// Chooses between Conest, combined chats and supported standalone clients.
class AppModeSelector extends StatefulWidget {
  const AppModeSelector({super.key, required this.controller});

  final MessengerController controller;

  static String describe(AppMode mode) => switch (mode) {
    AppMode.conest =>
      'Conest chats only. Matrix can still carry Conest '
          'messages as a fallback route.',
    AppMode.both =>
      'Conest and Matrix chats side by side, with filters in '
          'the chat list.',
    AppMode.matrixOnly =>
      'A Matrix client only. Conest chats are hidden and '
          'Conest networking stays off on this device.',
    AppMode.discordOnly =>
      'A Discord client only. Conest chats are hidden and '
          'Conest networking stays off on this device.',
    AppMode.telegramOnly =>
      'A Telegram client only. Conest chats are hidden and '
          'Conest networking stays off on this device.',
    AppMode.xmppOnly =>
      'An XMPP client only. Conest chats are hidden and '
          'Conest networking stays off on this device.',
  };

  /// The modes this build offers.
  static List<AppMode> available(MessengerController controller) => [
    AppMode.conest,
    if (controller.matrixAvailable) AppMode.both,
    if (controller.matrixAvailable) AppMode.matrixOnly,
    AppMode.xmppOnly,
    if (controller.telegram.supported) AppMode.telegramOnly,
    if (controller.discord.standaloneSupported) AppMode.discordOnly,
  ];

  static String label(BuildContext context, AppMode mode) => switch (mode) {
    AppMode.conest => l10nOf(context).uiConest26885B,
    AppMode.both => l10nOf(context).uiBoth1F4698,
    AppMode.matrixOnly => l10nOf(context).uiMatrix58947E,
    AppMode.xmppOnly => 'XMPP',
    AppMode.telegramOnly => 'Telegram',
    AppMode.discordOnly => 'Discord',
  };

  /// Stores [mode], confirming first when Conest would go dormant.
  static Future<void> choose(
    BuildContext context,
    MessengerController controller,
    AppMode mode,
  ) => _ModeChange(controller, mode, _viewOf(controller)).run(context);

  @override
  State<AppModeSelector> createState() => _AppModeSelectorState();
}

// Restrict a confirmation to the logins it concerns. Signing into a third
// client while the dialog is open should leave the choice intact.
typedef _ModeView = ({
  Object? owner,
  bool hasIdentity,
  AppMode mode,
  bool matrixAvailable,
  bool telegramAvailable,
  bool discordAvailable,
  Object? matrix,
  Object? telegram,
  Object? discord,
  Object? xmpp,
});

_ModeView _viewOf(MessengerController controller) {
  final matrix = controller.matrixClient;
  final telegram = controller.telegram.client;
  return (
    owner: controller.appModeOwner,
    hasIdentity: controller.hasIdentity,
    mode: controller.appMode,
    matrixAvailable: controller.matrixAvailable,
    telegramAvailable: controller.telegram.supported,
    discordAvailable: controller.discord.standaloneSupported,
    matrix: matrix?.sessionIncarnation ?? matrix,
    telegram: telegram?.bridgeLogin ?? telegram,
    discord: controller.discord.standaloneIncarnation,
    xmpp: controller.xmppChatClient,
  );
}

Object? _login(_ModeView view, AppMode mode) => switch (mode) {
  AppMode.matrixOnly || AppMode.both => view.matrix,
  AppMode.telegramOnly => view.telegram,
  AppMode.discordOnly => view.discord,
  AppMode.xmppOnly => view.xmpp,
  AppMode.conest => null,
};

class _AppModeSelectorState extends State<AppModeSelector> {
  late _ModeView _view;
  _ModeChange? _pending;

  @override
  void initState() {
    super.initState();
    _view = _viewOf(widget.controller);
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(AppModeSelector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    _refresh(_viewOf(widget.controller));
  }

  void _changed() {
    final next = _viewOf(widget.controller);
    if (next != _view) setState(() => _refresh(next));
  }

  void _refresh(_ModeView next) {
    _view = next;
    if (_pending?.matches(widget.controller, next) == false) {
      _pending!.retire();
      _pending = null;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _pending?.retire();
    super.dispose();
  }

  Future<void> _select(_ModeChange change) async {
    if (!mounted ||
        _pending != null ||
        change.mode == _view.mode ||
        !change.matches(widget.controller, _view)) {
      return;
    }
    setState(() => _pending = change);
    try {
      await change.run(context);
    } finally {
      if (mounted && identical(_pending, change)) {
        setState(() {
          _pending = null;
          _view = _viewOf(widget.controller);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final view = _view;
    final mode = view.mode;
    final options = AppModeSelector.available(controller);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10nOf(context).uiAppMode2965FD,
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final option in options)
              ChoiceChip(
                key: ValueKey('app-mode-${option.name}'),
                label: Text(AppModeSelector.label(context, option)),
                selected: option == mode,
                onSelected: _pending != null || view.owner == null
                    ? null
                    : (_) => _select(_ModeChange(controller, option, view)),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          options.contains(mode)
              ? AppModeSelector.describe(mode)
              : l10nOf(context).setupUnavailable,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _ModeChange {
  _ModeChange(this.controller, this.mode, this.before);

  final MessengerController controller;
  final AppMode mode;
  final _ModeView before;
  DialogRoute<bool>? _dialog;
  bool _retired = false;

  bool matches(MessengerController owner, _ModeView now) =>
      !_retired &&
      identical(owner, controller) &&
      before.owner != null &&
      identical(before.owner, now.owner) &&
      before.mode == now.mode &&
      before.hasIdentity == now.hasIdentity &&
      identical(_login(before, before.mode), _login(now, before.mode)) &&
      identical(_login(before, mode), _login(now, mode)) &&
      AppModeSelector.available(controller).contains(mode);

  void retire() {
    _retired = true;
    final dialog = _dialog;
    _dialog = null;
    if (dialog == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  Future<void> run(BuildContext context) async {
    bool current() =>
        context.mounted &&
        !_retired &&
        allContainingRoutesCurrent(context) &&
        TickerMode.valuesOf(context).enabled &&
        matches(controller, _viewOf(controller));
    if (mode == before.mode || !current()) return;
    if (mode.clientOnly && before.hasIdentity) {
      void answer(bool confirmed) {
        final dialog = _dialog;
        if (dialog != null && dialog.isCurrent) {
          dialog.navigator?.pop(confirmed);
        }
      }

      final dialog = DialogRoute<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(
            mode == AppMode.matrixOnly
                ? l10nOf(context).uiUseConestAsAMatrix6A44C5
                : l10nOf(context).appModeClientOnlyTitle(
                    AppModeSelector.label(context, mode),
                  ),
          ),
          content: Text(l10nOf(context).uiYourConestChatsAreHiddenCFD853),
          actions: [
            TextButton(
              onPressed: () => answer(false),
              child: Text(l10nOf(context).actionCancel),
            ),
            FilledButton(
              onPressed: () => answer(true),
              child: Text(l10nOf(context).uiSwitch3E44C9),
            ),
          ],
        ),
      );
      _dialog = dialog;
      final confirmed = await Navigator.of(
        context,
        rootNavigator: true,
      ).push(dialog);
      _dialog = null;
      if (confirmed != true || !current()) return;
    }
    try {
      await controller.setAppMode(mode);
    } catch (error) {
      if (context.mounted && current()) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }
}

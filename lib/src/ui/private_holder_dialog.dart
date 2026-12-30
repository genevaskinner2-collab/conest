import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';
import '../models.dart';
import 'localized_labels.dart';
import 'matrix_account_panel.dart';
import 'route_visibility.dart';

bool _visible(BuildContext context) =>
    context.mounted &&
    WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
    allContainingRoutesCurrent(context);

/// The view that opened the sheet owns the action, even when a root
/// navigator keeps the dialog alive above a replacement settings panel.
class PrivateHolderButton extends StatefulWidget {
  const PrivateHolderButton({
    super.key,
    required this.controller,
    required this.deviceId,
  });

  final MessengerController controller;
  final String deviceId;

  @override
  State<PrivateHolderButton> createState() => _PrivateHolderButtonState();
}

class _PrivateHolderButtonState extends State<PrivateHolderButton> {
  VoidCallback? _retire;

  @override
  void didUpdateWidget(PrivateHolderButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller) ||
        widget.deviceId != oldWidget.deviceId) {
      _retire?.call();
    }
  }

  @override
  void dispose() {
    _retire?.call();
    super.dispose();
  }

  Future<void> _open(PrivateHolderButton source) async {
    if (!mounted ||
        _retire != null ||
        !_visible(context) ||
        !identical(widget, source)) {
      return;
    }
    final editor = source.controller.privateHolderEditor(source.deviceId);
    final lifetime = ValueNotifier<bool>(true);
    var closed = false;
    var active = true;
    _retire = () {
      active = false;
      scheduleMicrotask(() {
        if (!closed) lifetime.value = false;
      });
    };
    final route = DialogRoute<void>(
      context: context,
      builder: (dialog) => ValueListenableBuilder<bool>(
        valueListenable: lifetime,
        builder: (_, alive, _) => PrivateHolderDialog(
          editor: alive ? editor : null,
          active: () => active && mounted,
          matrixLogin: (userId) => MatrixAccountPanel(
            controller: source.controller,
            initialUserId: userId,
          ),
        ),
      ),
    );
    try {
      await Navigator.of(context, rootNavigator: true).push(route);
      await route.completed;
    } finally {
      closed = true;
      _retire = null;
      lifetime.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = widget;
    return TextButton.icon(
      key: ValueKey('private-holder-${source.deviceId}'),
      icon: const Icon(Icons.swap_horiz),
      label: Text(l10nOf(context).devicesForwardTitle),
      onPressed: () => _open(source),
    );
  }
}

class PrivateHolderDialog extends StatefulWidget {
  const PrivateHolderDialog({
    super.key,
    required this.editor,
    required this.active,
    this.matrixLogin,
  });

  final PrivateHolderEditor? editor;
  final bool Function() active;
  final Widget Function(String userId)? matrixLogin;

  @override
  State<PrivateHolderDialog> createState() => _PrivateHolderDialogState();
}

class _PrivateHolderDialogState extends State<PrivateHolderDialog> {
  PrivateHolderAccount? _account;
  PrivateHolderMode? _mode;
  PrivateHolderCommit? _commit;
  bool _busy = false;
  bool _failed = false;
  bool _reviewId = false;
  bool _reviewRetired = false;
  Widget? _login;
  late final _opened = widget.editor;

  bool _current(PrivateHolderEditor editor) =>
      mounted &&
      identical(_opened, editor) &&
      identical(widget.editor, editor) &&
      widget.active() &&
      editor.current();

  void _prepare(
    PrivateHolderEditor editor,
    PrivateHolderAccount? account,
    PrivateHolderMode mode,
  ) {
    if (!mounted ||
        _busy ||
        _reviewId ||
        _commit != null ||
        !_visible(context) ||
        !_current(editor)) {
      return;
    }
    final commit = account == null
        ? editor.withdraw
        : editor.prepare(account.kind, mode);
    setState(() {
      _failed = commit == null;
      _account = account;
      _mode = mode;
      _commit = commit;
    });
  }

  void _matrix(PrivateHolderEditor editor, {required bool confirm}) {
    final hint = editor.matrixLogin;
    final buildForm = widget.matrixLogin;
    if (!mounted ||
        _busy ||
        _reviewRetired ||
        _login != null ||
        _reviewId != confirm ||
        _commit != null ||
        hint == null ||
        buildForm == null ||
        !_visible(context) ||
        !_current(editor)) {
      return;
    }
    if (!confirm) {
      setState(() => _reviewId = true);
      return;
    }
    final id = hint.confirm(consent: true);
    if (!mounted) return;
    if (id == null || id != hint.userId || !_current(editor)) {
      setState(() => _reviewRetired = true);
      return;
    }
    final login = buildForm(id);
    setState(() => _login = login);
  }

  Future<void> _confirm(PrivateHolderEditor editor) async {
    final commit = _commit;
    if (!mounted ||
        commit == null ||
        _busy ||
        !_visible(context) ||
        !_current(editor)) {
      return;
    }
    setState(() => _busy = true);
    var saved = false;
    try {
      saved = await commit();
    } catch (_) {
      // A provider or storage error may include an address or credential.
    }
    if (!mounted) return;
    if (saved && _visible(context)) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _failed = !saved;
      _commit = null;
      _busy = false;
    });
  }

  String _modeLabel(PrivateHolderMode mode) {
    final l = l10nOf(context);
    return switch (mode) {
      PrivateHolderMode.merge => l.devicesForwardMerge,
      PrivateHolderMode.relay => l.uiRelay9F537F,
      _ => l.linkPreviewModeOff,
    };
  }

  Widget _accountRow(PrivateHolderEditor editor, PrivateHolderAccount account) {
    final l = l10nOf(context);
    final network = transportKindLabel(context, account.kind);
    return ExpansionTile(
      key: ValueKey('holder-account-${account.kind.name}'),
      tilePadding: EdgeInsets.zero,
      title: Text(network),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(account.name, textDirection: TextDirection.ltr),
          Text(
            [
              account.available ? l.devicesForwardReady : l.uiUnavailable2C9C1F,
              _modeLabel(account.mode),
            ].join(' · '),
          ),
        ],
      ),
      children: [
        for (final mode in const [
          PrivateHolderMode.merge,
          PrivateHolderMode.relay,
          PrivateHolderMode.off,
        ])
          ListTile(
            key: ValueKey('holder-${account.kind.name}-${mode.name}'),
            contentPadding: EdgeInsets.zero,
            title: Text(_modeLabel(mode)),
            subtitle: switch (mode) {
              PrivateHolderMode.merge => Text(l.devicesForwardMergeHint),
              PrivateHolderMode.relay => Text(l.devicesForwardRelayHint),
              _ => null,
            },
            enabled: mode == PrivateHolderMode.off || account.available,
            onTap: mode == PrivateHolderMode.off || account.available
                ? () => _prepare(editor, account, mode)
                : null,
          ),
      ],
    );
  }

  Widget _contents(PrivateHolderEditor editor) {
    final l = l10nOf(context);
    final text = Theme.of(context).textTheme;
    final account = _account;
    final canSuggestId =
        editor.matrixLogin != null && widget.matrixLogin != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(editor.deviceName, style: text.titleMedium),
        const SizedBox(height: 8),
        if (_reviewId) ...[
          Text(
            editor.matrixLogin!.userId,
            textDirection: TextDirection.ltr,
            style: text.titleSmall,
          ),
          const SizedBox(height: 8),
          Text(l.devicesMatrixIdHint),
        ] else if (_commit == null) ...[
          Text(l.devicesForwardScope),
          const SizedBox(height: 16),
          if (editor.accounts.isNotEmpty || !canSuggestId)
            Text(l.devicesForwardAccount, style: text.labelLarge),
          if (editor.accounts.isEmpty && !canSuggestId)
            Text(l.uiUnavailable2C9C1F),
          for (final row in editor.accounts) _accountRow(editor, row),
          if (canSuggestId)
            OutlinedButton.icon(
              key: const ValueKey('holder-matrix-review'),
              onPressed: () => _matrix(editor, confirm: false),
              icon: const Icon(Icons.login),
              label: Text(l.uiSignInToMatrix652C8F),
            ),
          if (editor.sharing)
            TextButton(
              key: const ValueKey('holder-withdraw'),
              onPressed: () => _prepare(editor, null, PrivateHolderMode.off),
              child: Text(l.devicesForwardStop),
            ),
        ] else ...[
          if (account == null)
            Text(l.devicesForwardStop, style: text.titleSmall)
          else ...[
            Text(l.devicesForwardAccount, style: text.labelLarge),
            Text(transportKindLabel(context, account.kind)),
            Text(account.name, textDirection: TextDirection.ltr),
            Text(
              account.available ? l.devicesForwardReady : l.uiUnavailable2C9C1F,
            ),
            const SizedBox(height: 12),
            Text(_modeLabel(_mode!), style: text.titleSmall),
          ],
          if (_mode == PrivateHolderMode.off)
            Text(l.devicesForwardStopHint)
          else ...[
            Text(
              _mode == PrivateHolderMode.relay
                  ? l.devicesForwardRelayHint
                  : l.devicesForwardMergeHint,
            ),
            const SizedBox(height: 12),
            Text(l.devicesForwardScope),
            const SizedBox(height: 8),
            Text(l.devicesForwardCost),
          ],
        ],
      ],
    );
  }

  Widget _dialog(PrivateHolderEditor? editor) {
    final l = l10nOf(context);
    final ready =
        !_failed && !_reviewRetired && editor != null && _current(editor);
    final login = _login;
    if (login != null && !ready) {
      // The account or link changed, including a successful local sign-in.
      // Never show a replacement account through the previous review.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _visible(context)) Navigator.pop(context);
      });
    }
    return AlertDialog(
      scrollable: true,
      title: Text(_reviewId ? l.uiSignInToMatrix652C8F : l.devicesForwardTitle),
      content: _busy
          ? const LinearProgressIndicator()
          : ready
          ? login ?? _contents(editor)
          : Text(_failed ? l.devicesForwardFailed : l.devicesSyncRetired),
      actions: [
        TextButton(
          onPressed: _busy
              ? null
              : () {
                  if (!mounted || !_visible(context)) return;
                  if (ready && _reviewId && login == null) {
                    editor.matrixLogin?.confirm(consent: false);
                  }
                  Navigator.pop(context);
                },
          child: Text(
            ready && login == null && (_commit != null || _reviewId)
                ? l.actionCancel
                : l.actionClose,
          ),
        ),
        if (ready && _reviewId && login == null)
          FilledButton(
            key: const ValueKey('holder-matrix-continue'),
            onPressed: () => _matrix(editor, confirm: true),
            child: Text(l.actionContinue),
          )
        else if (!_busy && ready && _commit != null)
          FilledButton(
            key: const ValueKey('holder-confirm'),
            onPressed: () => _confirm(editor),
            child: Text(
              _mode == PrivateHolderMode.off
                  ? l.uiStopSharing0E45AE
                  : l.uiAllow3AD0E3,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor;
    if (editor == null) return _dialog(null);
    return ListenableBuilder(
      listenable: editor.changes,
      builder: (_, _) => _dialog(editor),
    );
  }
}

import '../app_locales.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../matrix_service.dart';
import '../messenger_controller.dart';
import '../network_errors.dart';
import 'matrix_verification_dialog.dart';
import 'route_visibility.dart';

/// The Matrix account: password and browser sign-in, sign-out, recovery
/// and session verification. Shown in Settings and on the Matrix-only home.
class MatrixAccountPanel extends StatefulWidget {
  const MatrixAccountPanel({
    super.key,
    required this.controller,
    this.initialUserId,
  });

  final MessengerController controller;
  final String? initialUserId;

  @override
  State<MatrixAccountPanel> createState() => _MatrixAccountPanelState();
}

class _MatrixAccountPanelState extends State<MatrixAccountPanel> {
  final _matrixHomeserverController = TextEditingController();
  final _matrixUserController = TextEditingController();
  final _matrixPasswordController = TextEditingController();

  /// The account page a browser sign-in is waiting on.
  Uri? _matrixBrowserUrl;
  Object? _browser;
  bool _busy = false;
  String? _error;
  MatrixClientService? _client;
  Object? _login;
  Object? _selection;
  bool Function()? _savedCurrent;
  Object _account = Object();
  DialogRoute<dynamic>? _dialog;

  void _bind() {
    _client = widget.controller.matrixClient;
    _login = _client?.sessionIncarnation;
    _selection = _client?.selectionIdentity;
    // A failed restore has no active login. The stored account can still be
    // replaced on the same client, including by another device of this user.
    _savedCurrent = _login == null
        ? widget.controller.matrixAccountGuard()
        : null;
  }

  bool get _sameAccount =>
      identical(widget.controller.matrixClient, _client) &&
      identical(_client?.sessionIncarnation, _login) &&
      identical(_client?.selectionIdentity, _selection) &&
      (_savedCurrent?.call() ?? true);

  bool _current(Object account) =>
      mounted && identical(account, _account) && _sameAccount;

  bool _visible(Object account) {
    final state = WidgetsBinding.instance.lifecycleState;
    return _current(account) &&
        (state == null || state == AppLifecycleState.resumed) &&
        TickerMode.valuesOf(context).enabled &&
        allContainingRoutesCurrent(context);
  }

  void _retire() {
    _account = Object();
    _matrixBrowserUrl = null;
    _browser = null;
    _busy = false;
    _error = null;
    // A root dialog can survive replacement of the settings panel. Remove
    // only the route this account opened, even under another dialog.
    final dialog = _dialog;
    _dialog = null;
    if (dialog != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
      });
    }
  }

  void _rebind() {
    _retire();
    _matrixHomeserverController.clear();
    _matrixUserController.clear();
    _matrixPasswordController.clear();
    _bind();
  }

  @override
  void initState() {
    super.initState();
    _bind();
    // A linked-device review may prefill this one new form. Rebinding
    // after an account or profile change must never restore the suggestion.
    final initial = widget.initialUserId;
    if (initial != null && widget.controller.canPrefillMatrixId) {
      _matrixUserController.text = initial;
    }
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(MatrixAccountPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
      _rebind();
    } else if (!_sameAccount) {
      _rebind();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _retire();
    _matrixHomeserverController.dispose();
    _matrixUserController.dispose();
    _matrixPasswordController.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (!_sameAccount ||
        (_dialog != null &&
            _login == null &&
            _client?.canRetryRestore == false)) {
      _rebind();
    }
    setState(() {});
  }

  Future<T?> _prompt<T>(
    Object account, {
    required WidgetBuilder builder,
    bool barrierDismissible = true,
  }) async {
    if (!_visible(account) || _dialog != null) return null;
    final route = DialogRoute<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (context) =>
          _current(account) ? builder(context) : const SizedBox.shrink(),
    );
    _dialog = route;
    try {
      final result = await Navigator.of(
        context,
        rootNavigator: true,
      ).push(route);
      return _visible(account) ? result : null;
    } finally {
      if (identical(_dialog, route)) _dialog = null;
    }
  }

  // Provider errors can contain private server responses. Keep their details
  // out of the account screen, including after a delayed sync or sign-out.
  String _failureLabel(Object error, {bool sync = false}) {
    final l10n = l10nOf(context);
    final text = error.toString();
    if (text.contains('M_UNKNOWN_TOKEN')) {
      return l10n.statusTheMatrixSignInExpired76ABA4;
    }
    if (text.contains('The browser sign-in was cancelled.')) {
      return l10n.callCancelled;
    }
    if (isTransientNetworkError(error) ||
        text.contains('SocketException') ||
        text.contains('TimeoutException') ||
        text.contains('timed out')) {
      return l10n.uiServerNotReached62FED2;
    }
    return sync ? l10n.uiUnavailable2C9C1F : l10n.settingsActionFailed;
  }

  Future<void> _run(Object account, Future<void> Function() action) async {
    if (!_visible(account) || _busy || _dialog != null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (_current(account)) setState(() => _error = _failureLabel(error));
    } finally {
      if (_current(account)) setState(() => _busy = false);
    }
  }

  Future<void> _signOutOfMatrix(Object account, {bool saved = false}) async {
    bool current() =>
        _current(account) && (!saved || _client?.canRetryRestore == true);
    if (!current()) return;
    final userId =
        _client?.userId ??
        _client?.activePersonalLogin?.userId ??
        (_client?.personalMatrixAccount == true
            ? null
            : widget.controller.matrixStatus?.userId) ??
        l10nOf(context).uiMatrixAccountD69140;
    Object? failure;
    await _run(account, () async {
      try {
        await widget.controller.signOutOfMatrix();
      } catch (error) {
        if (!_current(account)) return;
        if (_client == null) rethrow;
        failure = error;
      }
    });
    if (failure == null || !current()) return;
    final text = '$failure';
    // A server that answered but has no sign-out here (sessions handled by a
    // separate account service) is not a network problem.
    final refused =
        text.contains('M_UNRECOGNIZED') ||
        text.contains('404') ||
        text.contains('M_FORBIDDEN');
    void answer(BuildContext context, bool force) {
      if (current() &&
          context.mounted &&
          _dialog?.isCurrent == true &&
          identical(ModalRoute.of(context), _dialog)) {
        Navigator.pop(context, force);
      }
    }

    final force = await _prompt<bool>(
      account,
      builder: (context) => AlertDialog(
        title: Text(
          refused
              ? l10nOf(context).uiServerRefusedSignOut66337B
              : l10nOf(context).uiServerNotReached62FED2,
        ),
        content: Text(
          refused
              ? l10nOf(context).uiThisServerDoesNotLet9EEC1F(userId)
              : l10nOf(context).uiConestCouldNotSignThis3C1074(userId),
        ),
        actions: [
          TextButton(
            onPressed: () => answer(context, false),
            child: Text(l10nOf(context).uiKeepSignedIn611A13),
          ),
          FilledButton(
            onPressed: () => answer(context, true),
            child: Text(l10nOf(context).uiSignOutHereA6F129),
          ),
        ],
      ),
    );
    if (force == true && current()) {
      await _run(account, () => widget.controller.signOutOfMatrix(force: true));
    }
  }

  Future<String?> _askMatrixPassword(Object account) async {
    var input = '';
    final password = await _prompt<String>(
      account,
      builder: (context) => AlertDialog(
        title: Text(l10nOf(context).uiMatrixPassword34E218),
        content: TextField(
          onChanged: (value) => input = value,
          autofocus: true,
          obscureText: true,
          decoration: InputDecoration(
            labelText: l10nOf(context).uiPassword8BE3C9,
            helperText: l10nOf(context).uiYourServerAsksForIt1594FA,
          ),
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10nOf(context).actionCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, input),
            child: Text(l10nOf(context).actionContinue),
          ),
        ],
      ),
    );
    return password == null || password.isEmpty ? null : password;
  }

  /// Creates the recovery key that unlocks encrypted Matrix history on a
  /// new device, and shows it once.
  Future<void> _setUpMatrixRecovery(
    Object account,
    MatrixClientService client,
  ) async {
    final state = await client.recoveryState().catchError(
      (Object _) => (recovery: 'Unknown', crossSigning: false),
    );
    if (!_visible(account)) return;
    if (state.recovery == 'Enabled' || state.recovery == 'Incomplete') {
      // A new key would replace the one the user already has.
      await _prompt<void>(
        account,
        builder: (context) => AlertDialog(
          title: Text(l10nOf(context).uiRecoveryIsAlreadySetUp371F7F),
          content: Text(
            state.recovery == 'Enabled'
                ? l10nOf(context).uiYourEncryptedMatrixHistoryIsC16CD2
                : l10nOf(context).uiThisAccountAlreadyHasA0CF3D8,
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10nOf(context).uiOK9CE3BD),
            ),
          ],
        ),
      );
      return;
    }
    String recoveryKey;
    try {
      recoveryKey = await client.enableRecovery();
    } on MatrixPasswordRequired {
      final password = await _askMatrixPassword(account);
      if (password == null || !_current(account)) return;
      recoveryKey = await client.enableRecovery(password: password);
    }
    await _prompt<void>(
      account,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(l10nOf(context).uiSaveYourRecoveryKey7851B3),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10nOf(context).uiKeepThisKeySomewhereSafe0C0DFE),
            const SizedBox(height: 12),
            SelectableText(
              recoveryKey,
              style: const TextStyle(fontFamily: 'monospace'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              if (_current(account) &&
                  context.mounted &&
                  allContainingRoutesCurrent(context)) {
                unawaited(Clipboard.setData(ClipboardData(text: recoveryKey)));
              }
            },
            child: Text(l10nOf(context).uiCopyAF74F7),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10nOf(context).uiISavedIt3E2255),
          ),
        ],
      ),
    );
  }

  Future<void> _verifyMatrixSession(
    Object account,
    MatrixClientService client,
  ) async {
    final userId = client.userId;
    final session = client.sessionIncarnation;
    if (userId == null || session == null) return;
    final flow = await client.verifyOwnSession();
    await _prompt<void>(
      account,
      barrierDismissible: false,
      builder: (_) => MatrixVerificationDialog(
        client: client,
        expectedSession: session,
        ownerCurrent: () => _current(account),
        userId: userId,
        flowId: flow,
        weStarted: true,
      ),
    );
  }

  Future<void> _enterMatrixRecoveryKey(
    Object account,
    MatrixClientService client,
  ) async {
    var input = '';
    final key = await _prompt<String>(
      account,
      builder: (context) => AlertDialog(
        title: Text(l10nOf(context).uiEnterRecoveryKey4521B6),
        content: TextField(
          onChanged: (value) => input = value,
          autofocus: true,
          minLines: 1,
          maxLines: 3,
          decoration: InputDecoration(
            hintText: l10nOf(context).uiEsTFromAnotherMatrixAppFCA0C9,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10nOf(context).actionCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, input),
            child: Text(l10nOf(context).uiUnlock1526A1),
          ),
        ],
      ),
    );
    if (key == null || key.trim().isEmpty || !_current(account)) return;
    await client.recover(key);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_client?.switchingAccount == true)
          const Text('Switching Matrix accounts…')
        else ...[
          _content(context),
          if (_client case final client?)
            if (client.canSwitchAccounts?.call() == true)
              _accountPicker(context, client),
        ],
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
      ],
    );
  }

  Widget _accountPicker(BuildContext context, MatrixClientService client) {
    if (!client.supportsAccounts) {
      return client.hasInactiveAccounts
          ? const Text(
              'Update the native Matrix client to open your other accounts.',
            )
          : const SizedBox.shrink();
    }
    final owner = client.selectionOwner;
    final account = _account;
    final main = client.primaryUserId;
    final saved = client.personalAccounts;
    final active = client.activePersonalLogin;
    final adding = client.personalLoginPending;
    final damaged = client.accountListDamaged;
    if (owner == null && !damaged) return const SizedBox.shrink();
    VoidCallback? select(Future<void> Function(Object) change) {
      if (_busy || owner == null) return null;
      return () => _run(account, () async {
        if (identical(owner, client.selectionOwner)) await change(owner);
      });
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 32),
        Text('Matrix accounts', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        const Text(
          'Only the selected account syncs. Additional accounts are saved in this vault and never used as Conest transports. The main account opens on restart or when leaving Matrix-only mode.',
        ),
        if (client.personalMatrixAccount)
          ListTile(
            key: const ValueKey('matrix-main-account'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.person_outline),
            title: Text(main ?? 'Return to main sign-in'),
            subtitle: main == null ? null : const Text('Main account'),
            onTap: select((_) => client.leavePersonalAccount()),
          ),
        for (final entry in saved)
          ListTile(
            key: ObjectKey(entry),
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              entry == active && client.signedIn
                  ? Icons.check_circle_outline
                  : Icons.person_outline,
            ),
            title: Text(entry.userId),
            subtitle: Text('Device ${entry.deviceId} · ${entry.homeserver}'),
            trailing: entry == active && !client.signedIn
                ? const Icon(Icons.refresh)
                : null,
            selected: entry == active && client.signedIn,
            onTap: entry == active && client.signedIn
                ? null
                : select((owner) => client.resumePersonalAccount(owner, entry)),
          ),
        if (damaged)
          const Text(
            'The saved Matrix account list could not be verified. Your saved logins were kept.',
          )
        else if (!adding && saved.length < 16)
          OutlinedButton.icon(
            key: const ValueKey('matrix-add-account'),
            icon: const Icon(Icons.person_add_alt),
            label: const Text('Add Matrix account'),
            onPressed: select(client.addPersonalAccount),
          ),
      ],
    );
  }

  Widget _content(BuildContext context) {
    final account = _account;
    final browser = _browser;
    void destinationChanged(String _) {
      if (!_current(account)) return;
      _matrixPasswordController.clear();
      if (_error != null) setState(() => _error = null);
    }

    final client = _client;
    final status = client?.personalMatrixAccount == true
        ? null
        : widget.controller.matrixStatus;
    if (client == null && status == null) {
      return Text(l10nOf(context).uiTheMatrixClientIsNot01A5B4);
    }
    // A stored account can outlive a failed restore. Only the live client
    // can expose recovery and verification controls.
    final signedIn = client == null ? status?.signedIn == true : _login != null;
    final userId = client?.userId ?? status?.userId;
    final carrier = widget.controller.conestActive;
    final privacy = carrier
        ? 'Used when LAN and Iroh cannot reach a contact who also linked '
              'Matrix. Messages stay end-to-end encrypted; the homeserver '
              'sees which accounts talk and when, never content.'
        : 'Your Matrix chats, with end-to-end encryption in encrypted '
              'rooms.';
    if (signedIn) {
      final error = client?.lastError ?? status?.lastError;
      final detail = client == null || !carrier
          ? privacy
          : 'Your Matrix chats appear in the chat list. $privacy';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              l10nOf(context).uiMatrixValueED6C29((userId).toString()),
            ),
            subtitle: Text(
              error == null
                  ? detail
                  : '$detail\n${_failureLabel(error, sync: true)}',
            ),
            trailing: TextButton(
              onPressed: _busy ? null : () => _signOutOfMatrix(account),
              child: Text(l10nOf(context).uiSignOutDC1649),
            ),
          ),
          if (client != null && client.signedIn)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          account,
                          () => _setUpMatrixRecovery(account, client),
                        ),
                  icon: const Icon(Icons.key_outlined),
                  label: Text(l10nOf(context).uiSetUpRecoveryFD3804),
                ),
                OutlinedButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          account,
                          () => _enterMatrixRecoveryKey(account, client),
                        ),
                  icon: const Icon(Icons.lock_open_outlined),
                  label: Text(l10nOf(context).uiEnterRecoveryKey4521B6),
                ),
                OutlinedButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          account,
                          () => _verifyMatrixSession(account, client),
                        ),
                  icon: const Icon(Icons.verified_user_outlined),
                  label: Text(l10nOf(context).uiVerifyWithAnotherSession9ED031),
                ),
              ],
            ),
          if (client != null &&
              client.supportsNotifications &&
              client.sessionIncarnation != null)
            SwitchListTile(
              key: const ValueKey('matrix-notifications'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Matrix message notifications'),
              subtitle: const Text(
                'While Matrix is syncing, show a private alert on this device. Names and messages stay hidden.',
              ),
              value: client.notificationsEnabled,
              onChanged: _busy
                  ? null
                  : (value) => _run(
                      account,
                      () => client.setNotificationsEnabled(_login!, value),
                    ),
            ),
          if (client != null && client.signedIn)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10nOf(context).uiShowJoinsLeavesAndProfile9FA764),
              subtitle: Text(
                l10nOf(context).uiInMatrixRoomsCollapsedIntoD20CAB,
              ),
              value: widget.controller.matrixShowMembership,
              onChanged: _busy
                  ? null
                  : (value) => _run(
                      account,
                      () => widget.controller.setMatrixShowMembership(value),
                    ),
            ),
        ],
      );
    }
    if (client != null &&
        client.personalMatrixAccount &&
        (client.activePersonalLogin != null || client.userId != null)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(client.activePersonalLogin?.userId ?? client.userId!),
          const Text(
            'This Matrix account could not be opened. Select an account below to retry, or sign out here.',
          ),
          TextButton(
            onPressed: _busy ? null : () => _signOutOfMatrix(account),
            child: Text(l10nOf(context).uiSignOutDC1649),
          ),
        ],
      );
    }
    final savedUser =
        client?.canRetryRestore == true && status != null && status.signedIn
        ? status.userId
        : null;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            client?.personalLoginPending == true
                ? 'Sign in to an additional Matrix account'
                : carrier
                ? l10nOf(context).uiMatrixFallbackAA082C
                : l10nOf(context).uiMatrixAccountD69140,
            style: Theme.of(
              context,
            ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text(privacy),
          if (savedUser != null && client != null) ...[
            ListTile(
              key: const ValueKey('matrix-saved-account'),
              contentPadding: EdgeInsets.zero,
              title: Text(l10nOf(context).uiMatrixValueED6C29(savedUser)),
              subtitle: Text(l10nOf(context).uiUnavailable2C9C1F),
            ),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('matrix-retry-restore'),
                  icon: const Icon(Icons.refresh),
                  label: Text(l10nOf(context).uiRetry9F5CD8),
                  onPressed: _busy
                      ? null
                      : () {
                          if (!client.canRetryRestore) return;
                          unawaited(
                            _run(account, () {
                              _matrixPasswordController.clear();
                              return widget.controller
                                  .retryMatrixClientRestore();
                            }),
                          );
                        },
                ),
                if (client.userId == null || client.userId == savedUser)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _signOutOfMatrix(account, saved: true),
                    child: Text(l10nOf(context).uiSignOutDC1649),
                  ),
              ],
            ),
          ],
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.end,
            children: [
              SizedBox(
                width: 260,
                child: TextField(
                  controller: _matrixUserController,
                  onChanged: destinationChanged,
                  enabled: !_busy,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: l10nOf(context).uiMatrixUser70A560,
                    helperText: l10nOf(context).uiForExampleNameMatrixOrg63C60A,
                  ),
                ),
              ),
              SizedBox(
                width: 260,
                child: TextField(
                  controller: _matrixHomeserverController,
                  onChanged: destinationChanged,
                  enabled: !_busy,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: l10nOf(context).uiHomeserverOptional70DF85,
                    helperText: l10nOf(context).uiFoundFromTheUserId69A3AB,
                  ),
                ),
              ),
              SizedBox(
                width: 220,
                child: TextField(
                  controller: _matrixPasswordController,
                  enabled: !_busy,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: l10nOf(context).uiPassword8BE3C9,
                  ),
                ),
              ),
              FilledButton.tonal(
                onPressed: _busy
                    ? null
                    : () => _run(account, () {
                        final password = _matrixPasswordController.text;
                        _matrixPasswordController.clear();
                        return widget.controller.signInToMatrix(
                          homeserver: _matrixHomeserverController.text,
                          user: _matrixUserController.text,
                          password: password,
                        );
                      }),
                child: Text(l10nOf(context).uiSignInToMatrix652C8F),
              ),
              if (client != null)
                OutlinedButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          account,
                          () => _signInToMatrixWithBrowser(account),
                        ),
                  icon: const Icon(Icons.open_in_browser),
                  label: Text(l10nOf(context).uiSignInWithBrowserC995DF),
                ),
            ],
          ),
          const SizedBox(height: 4),
          if (client != null)
            Text(
              l10nOf(context).uiAccountsThatSignInThrough64868A,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (_matrixBrowserUrl case final url?)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(l10nOf(context).uiFinishSigningInInYour9F41A4),
                  TextButton(
                    onPressed: () {
                      if (_visible(account) &&
                          identical(_browser, browser) &&
                          identical(_matrixBrowserUrl, url)) {
                        unawaited(
                          Clipboard.setData(
                            ClipboardData(text: url.toString()),
                          ),
                        );
                      }
                    },
                    child: Text(l10nOf(context).uiCopyLink2F84EE),
                  ),
                  TextButton(
                    onPressed: () {
                      if (_visible(account) &&
                          identical(_browser, browser) &&
                          identical(_matrixBrowserUrl, url)) {
                        setState(() => _matrixBrowserUrl = null);
                        widget.controller.cancelMatrixBrowserSignIn();
                      }
                    },
                    child: Text(l10nOf(context).actionCancel),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _signInToMatrixWithBrowser(Object account) async {
    final browser = _browser = Object();
    bool current() => _current(account) && identical(_browser, browser);
    _matrixPasswordController.clear();
    try {
      await widget.controller.signInToMatrixWithBrowser(
        homeserver: _matrixHomeserverController.text,
        user: _matrixUserController.text,
        openUrl: (url) async {
          if (!current()) return;
          setState(() => _matrixBrowserUrl = url);
          if (!_visible(account)) return;
          try {
            await widget.controller.openExternalUrl(url);
          } catch (_) {
            // The link stays available to copy.
          }
        },
      );
    } finally {
      if (current()) {
        _browser = null;
        setState(() => _matrixBrowserUrl = null);
      }
    }
  }
}

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_locales.dart';
import '../../l10n/app_localizations.dart';
import '../messenger_controller.dart';
import '../network_errors.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_devices.dart';
import '../telegram/telegram_mods.dart';
import '../telegram/telegram_profile.dart';
import '../telegram/telegram_service.dart';
import 'route_visibility.dart';
import 'telegram_devices.dart';
import 'telegram_profile.dart';
import 'telegram_relay_review.dart';

typedef _LoginScope = ({
  TelegramService service,
  Object? profile,
  TelegramClient? client,
  TgAuth? auth,
  int? challenge,
  TelegramBridgeLogin? login,
  bool enabled,
});

mixin _AccountConsent<T extends StatefulWidget> on State<T> {
  DialogRoute<bool>? _confirming;

  void _dismissConsent() {
    final dialog = _confirming;
    if (dialog == null) return;
    _confirming = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  @override
  void dispose() {
    _dismissConsent();
    super.dispose();
  }

  Future<void> _changeAccount(
    TelegramClient? client,
    bool Function() current,
    Future<void> Function() change, {
    TelegramLocalAccount? remove,
  }) async {
    bool visible() =>
        mounted && current() && allContainingRoutesCurrent(context);
    if (!visible() || _confirming != null) return;
    final drafts = client?.draftRevision;
    if (remove != null || drafts != null) {
      final l10n = l10nOf(context);
      void answer(BuildContext dialog, bool yes) {
        if (mounted &&
            current() &&
            dialog.mounted &&
            _confirming?.isCurrent == true &&
            identical(ModalRoute.of(dialog), _confirming)) {
          Navigator.pop(dialog, yes);
        }
      }

      final route = DialogRoute<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(
            remove == null
                ? l10n.uiDiscardChangesD3F0B4
                : 'Telegram · ${l10n.settingsAccount} ${remove.number}',
          ),
          content: drafts == null
              ? null
              : Text(l10n.chatDraftPreview(l10n.uiNotSentBE2B9D)),
          actions: [
            TextButton(
              key: const ValueKey('telegram-account-cancel'),
              onPressed: () => answer(context, false),
              child: Text(l10n.actionCancel),
            ),
            FilledButton(
              key: ValueKey(
                remove == null
                    ? 'telegram-discard-before-switch'
                    : 'telegram-account-remove-confirm',
              ),
              onPressed: () => answer(context, true),
              child: Text(
                remove == null ? l10n.uiDiscard36FFF6 : l10n.telegramLogOut,
              ),
            ),
          ],
        ),
      );
      _confirming = route;
      try {
        final yes = await Navigator.of(
          context,
          rootNavigator: true,
        ).push(route);
        if (yes != true || !visible() || client?.draftRevision != drafts) {
          return;
        }
      } finally {
        if (identical(_confirming, route)) _confirming = null;
      }
    }
    await change();
  }
}

/// Home shows the selected local slot, without opening inactive databases
/// or retaining names or phone numbers for other accounts.
class TelegramHomeAccounts extends StatefulWidget {
  const TelegramHomeAccounts({super.key, required this.controller});
  final MessengerController controller;

  @override
  State<TelegramHomeAccounts> createState() => _TelegramHomeAccountsState();
}

class _TelegramHomeAccountsState extends State<TelegramHomeAccounts>
    with _AccountConsent {
  @override
  Widget build(BuildContext context) {
    final service = widget.controller.telegram;
    final client = service.client;
    final login = client?.bridgeLogin;
    if (client == null || login == null || !service.ownsClient(client)) {
      return const SizedBox.shrink();
    }
    final accounts = service.accounts;
    if (accounts.length < 2) return const SizedBox.shrink();
    final selected = accounts.singleWhere((a) => a.selected);
    final l10n = l10nOf(context);
    bool current() =>
        mounted &&
        identical(widget.controller.telegram, service) &&
        service.ownsClient(client) &&
        identical(client.bridgeLogin, login);
    return PopupMenuButton<TelegramLocalAccount>(
      key: const ValueKey('telegram-home-accounts'),
      tooltip: l10n.settingsAccount,
      icon: Badge(
        label: Text('${selected.number}'),
        child: const Icon(Icons.switch_account_outlined),
      ),
      itemBuilder: (_) => [
        for (final account in accounts)
          CheckedPopupMenuItem(
            key: ValueKey('telegram-home-account-${account.number}'),
            value: account,
            checked: account.selected,
            enabled: !account.selected,
            child: Text('${l10n.settingsAccount} ${account.number}'),
          ),
      ],
      onSelected: (account) async {
        if (account.selected || !current()) return;
        try {
          await _changeAccount(
            client,
            current,
            () => service.selectAccount(account),
          );
        } catch (_) {
          if (current() && context.mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(l10n.uiRetry9F5CD8)));
          }
        }
      },
    );
  }
}

/// The Telegram client in Settings → Connectivity: turn it on, sign in with
/// a phone number (or a QR code), see who is signed in, open the mod
/// settings, and log out. Hidden in builds without Conest's Telegram keys
/// or TDLib.
class TelegramClientPanel extends StatefulWidget {
  const TelegramClientPanel({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<TelegramClientPanel> createState() => _TelegramClientPanelState();
}

class _TelegramClientPanelState extends State<TelegramClientPanel>
    with _AccountConsent {
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _code = TextEditingController();
  final _password = TextEditingController();
  late _LoginScope _scope;
  Object _view = Object();
  Object? _accountOperation;
  Object? _loginOperation;
  bool _enterPhone = false;
  String? _error;

  bool get _accountBusy => _accountOperation != null;
  bool get _busy => _accountBusy || _loginOperation != null;

  // A restored profile can be visible before the previous engine closes.
  // Neither its sign-in prompts nor an active login belong to this panel.
  TelegramClient? _panelClient(TelegramService service) {
    final client = service.client;
    return client != null && service.ownsClient(client) ? client : null;
  }

  _LoginScope _readScope() {
    final service = widget.controller.telegram;
    final client = _panelClient(service);
    final owner = service.bridgeOwner;
    return (
      service: service,
      profile: owner == null ? service : owner(),
      client: client,
      auth: client?.auth,
      challenge: client?.challengeRevision,
      login: client?.bridgeLogin,
      enabled: service.enabled,
    );
  }

  bool _current(Object view) =>
      mounted &&
      identical(_view, view) &&
      _scope.profile != null &&
      _scope == _readScope();

  bool _visible(Object view) =>
      _current(view) && allContainingRoutesCurrent(context);

  @override
  void initState() {
    super.initState();
    _scope = _readScope();
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant TelegramClientPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final replaced = !identical(oldWidget.controller, widget.controller);
    if (replaced) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    _refreshLogin(replaced: replaced);
  }

  void _refreshLogin({bool replaced = false}) {
    final next = _readScope();
    if (!replaced && next == _scope) return;
    if (replaced ||
        !identical(next.service, _scope.service) ||
        !identical(next.profile, _scope.profile) ||
        _confirming != null) {
      _accountOperation = null;
      _dismissConsent();
    }
    // TDLib can announce the next challenge before the previous request
    // completes. Only that challenge owns its fields and submit button.
    _scope = next;
    _view = Object();
    _loginOperation = null;
    _enterPhone = false;
    _error = null;
    _clearSignInFields();
  }

  void _clearSignInFields() {
    _phone.clear();
    _email.clear();
    _code.clear();
    _password.clear();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _phone.dispose();
    _email.dispose();
    _code.dispose();
    _password.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    _refreshLogin();
    setState(() {});
  }

  Future<void> _run(
    Object view,
    Future<void> Function() action, {
    bool disabling = false,
    bool signIn = false,
  }) async {
    if (!_visible(view) || _accountBusy || (signIn && _busy)) return;
    final scope = _scope;
    final service = scope.service;
    final operation = Object();
    bool current() =>
        mounted &&
        identical(operation, signIn ? _loginOperation : _accountOperation) &&
        identical(service, widget.controller.telegram) &&
        identical(scope.profile, _readScope().profile);
    setState(() {
      if (signIn) {
        _loginOperation = operation;
      } else {
        _accountOperation = operation;
      }
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      // retireSession can revoke the login before a failed logout returns,
      // without emitting an authorization update. Keep retries usable.
      if (current()) _refreshLogin();
      // A failed close detaches the client but retains the local key.
      // Keep that failure visible for retry on the same vault only.
      if (mounted &&
          current() &&
          (!signIn || (!_accountBusy && scope.client?.authError == null)) &&
          (identical(scope.client, service.client) ||
              (disabling && service.enabled && service.client == null))) {
        final message = signIn
            ? l10nOf(context).uiRetry9F5CD8
            : describeActionError(error);
        setState(() => _error = message);
      }
    } finally {
      if (current()) {
        setState(() {
          _refreshLogin();
          if (signIn) {
            _loginOperation = null;
          } else {
            _accountOperation = null;
          }
        });
      }
    }
  }

  Widget _field(
    TextEditingController text,
    String label,
    Key key, {
    bool obscure = false,
    TextInputType? keyboardType,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: TextField(
      key: key,
      controller: text,
      enabled: !_busy,
      obscureText: obscure,
      keyboardType: keyboardType,
      enableIMEPersonalizedLearning: false,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(labelText: label, isDense: true),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final view = _view;
    final service = widget.controller.telegram;
    if (!service.supported) return const SizedBox.shrink();
    final l10n = l10nOf(context);
    if (service.changingAccount) return Text(l10n.telegramConnecting);
    final theme = Theme.of(context);
    final client = _panelClient(service);
    final on = service.enabled;
    final accounts = service.accounts;
    final multiple = accounts.length > 1;
    Future<void> change(
      Future<void> Function() action, {
      TelegramLocalAccount? remove,
    }) => _changeAccount(client, () => _current(view), action, remove: remove);
    Future<void> removeSelected() {
      final account = accounts.singleWhere((a) => a.selected);
      return change(() => service.removeAccount(account), remove: account);
    }

    final signedIn = client?.bridgeLogin != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile.adaptive(
          key: const ValueKey('telegram-client-switch'),
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.telegramClientTitle),
          subtitle: Text(l10n.telegramClientSubtitle),
          value: on,
          onChanged: _accountBusy || (on && accounts.length != 1)
              ? null
              : (value) => _run(
                  view,
                  value ? service.enable : removeSelected,
                  disabling: !value,
                ),
        ),
        if (on) Text(l10n.telegramUnofficial, style: theme.textTheme.bodySmall),
        if (on && (multiple || signedIn))
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final account in accounts)
                ChoiceChip(
                  key: ValueKey('telegram-account-${account.number}'),
                  label: Text('${l10n.settingsAccount} ${account.number}'),
                  selected: account.selected,
                  onSelected: _accountBusy || account.selected
                      ? null
                      : (_) => _run(
                          view,
                          () => change(() => service.selectAccount(account)),
                          disabling: true,
                        ),
                ),
              if (accounts.length < TelegramService.maxAccounts && signedIn)
                ActionChip(
                  key: const ValueKey('telegram-account-add'),
                  avatar: const Icon(Icons.person_add_alt_1, size: 18),
                  label: Text(l10n.uiAdd61CC55),
                  onPressed: _accountBusy
                      ? null
                      : () => _run(
                          view,
                          () => change(service.addAccount),
                          disabling: true,
                        ),
                ),
              if (multiple)
                TextButton(
                  key: const ValueKey('telegram-account-remove'),
                  onPressed: _accountBusy
                      ? null
                      : () => _run(view, removeSelected, disabling: true),
                  child: Text(l10n.telegramLogOut),
                ),
            ],
          ),
        if (on && client == null && service.canConnect?.call() == false)
          Text(l10n.uiOfflineE01FA7, key: const ValueKey('telegram-offline'))
        else if (on && client == null && !_busy)
          TextButton(
            key: const ValueKey('telegram-account-resume'),
            onPressed: () => _run(view, service.start),
            child: Text(l10n.uiRetry9F5CD8),
          ),
        if (on && client != null) ..._signIn(client, l10n, theme),
        if (_error != null)
          Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
      ],
    );
  }

  List<Widget> _signIn(
    TelegramClient client,
    AppLocalizations l10n,
    ThemeData theme,
  ) {
    final view = _view;
    final authError = client.authError;
    final challenge = _scope.challenge;
    final service = widget.controller.telegram;
    final login = client.bridgeLogin;
    final retry = client.retryChats;
    final master = widget.controller.identity?.notificationsEnabled ?? true;
    Widget action(
      String label,
      Key key,
      Future<void> Function() run, {
      bool signIn = true,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: FilledButton(
        key: key,
        onPressed: _busy ? null : () => _run(view, run, signIn: signIn),
        child: Text(label),
      ),
    );
    void togglePhone() {
      if (!_visible(view) || _busy) return;
      setState(() {
        _view = Object();
        _enterPhone = !_enterPhone;
        _error = null;
        _clearSignInFields();
      });
    }

    Widget phoneChoice() => TextButton(
      key: ValueKey(
        _enterPhone ? 'telegram-cancel-phone' : 'telegram-back-to-phone',
      ),
      onPressed: _busy ? null : togglePhone,
      child: Text(_enterPhone ? l10n.actionCancel : l10n.telegramPhoneField),
    );

    Widget requestCode() => TextButton(
      key: const ValueKey('telegram-request-code'),
      onPressed: _busy
          ? null
          : () => _run(
              view,
              () => client.requestAnotherCode(challenge!),
              signIn: true,
            ),
      child: Text(l10n.uiRequestAgain7B0434),
    );

    Future<void> requestQr() => _run(view, () {
      // Going back to the QR from manual phone entry can leave TDLib on
      // the same waitQr stage. Retire that phone control immediately.
      if (_enterPhone) _view = Object();
      _enterPhone = false;
      _clearSignInFields();
      return client.requestQrLogin(revision: challenge);
    }, signIn: true);

    final step = _enterPhone ? TgAuth.waitPhone : client.auth;
    return [
      switch (step) {
        TgAuth.starting => ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: const SizedBox.square(
            dimension: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          title: Text(l10n.telegramConnecting),
        ),
        TgAuth.closed || TgAuth.loggedOut => action(
          l10n.uiRetry9F5CD8,
          const ValueKey('telegram-restart-sign-in'),
          service.start,
          signIn: false,
        ),
        TgAuth.waitPhone => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _field(
              _phone,
              l10n.telegramPhoneField,
              const ValueKey('telegram-phone-field'),
            ),
            action(
              l10n.actionContinue,
              const ValueKey('telegram-phone-continue'),
              () => client.submitPhone(_phone.text, revision: challenge),
            ),
          ],
        ),
        TgAuth.waitEmail => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _field(
              _email,
              l10n.telegramEmailField,
              const ValueKey('telegram-email-field'),
              keyboardType: TextInputType.emailAddress,
            ),
            action(
              l10n.actionContinue,
              const ValueKey('telegram-email-continue'),
              () {
                final address = _email.text;
                _email.clear();
                return client.submitEmail(challenge!, address);
              },
            ),
          ],
        ),
        TgAuth.waitEmailCode => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _field(
              _code,
              l10n.telegramEmailCodeField,
              const ValueKey('telegram-email-code-field'),
              obscure: true,
            ),
            action(
              l10n.actionContinue,
              const ValueKey('telegram-email-code-continue'),
              () {
                final code = _code.text;
                _code.clear();
                return client.submitEmailCode(challenge!, code);
              },
            ),
            if (client.canRequestAnotherCode) requestCode(),
          ],
        ),
        TgAuth.waitCode => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _field(
              _code,
              l10n.telegramCodeField,
              const ValueKey('telegram-code-field'),
              obscure: true,
            ),
            action(
              l10n.actionContinue,
              const ValueKey('telegram-code-continue'),
              () {
                final code = _code.text;
                _code.clear();
                return client.submitCode(code, revision: challenge);
              },
            ),
            if (client.canRequestAnotherCode) requestCode(),
          ],
        ),
        TgAuth.waitPassword => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _field(
              _password,
              l10n.telegramPasswordField,
              const ValueKey('telegram-password-field'),
              obscure: true,
            ),
            action(
              l10n.actionContinue,
              const ValueKey('telegram-password-continue'),
              () {
                final password = _password.text;
                _password.clear();
                return client.submitPassword(password, revision: challenge);
              },
            ),
          ],
        ),
        TgAuth.waitQr => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (client.qrLink != null)
              SizedBox.square(
                dimension: 220,
                child: QrImageView(
                  key: const ValueKey('telegram-qr'),
                  data: client.qrLink!,
                  backgroundColor: Colors.white,
                ),
              ),
            Text(l10n.telegramQrHint, style: theme.textTheme.bodySmall),
            phoneChoice(),
          ],
        ),
        TgAuth.noAccount => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.telegramNoAccount,
              key: const ValueKey('telegram-no-account'),
            ),
            phoneChoice(),
          ],
        ),
        TgAuth.ready => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // TDLib can be ready before getMe confirms which account it opened.
            if (login != null)
              ListTile(
                key: const ValueKey('telegram-signed-in'),
                dense: true,
                onTap: _busy
                    ? null
                    : () {
                        if (!_visible(view) || _busy) return;
                        final owner = widget.controller;
                        final profile = TelegramProfile(client, login);
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => TelegramProfileScreen(
                              profile: profile,
                              session: owner,
                              current: () => _current(view),
                            ),
                          ),
                        );
                      },
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.circle,
                  size: 12,
                  color: client.connection == TelegramConnection.online
                      ? Colors.green
                      : Theme.of(context).disabledColor,
                ),
                subtitle: switch (client.connection) {
                  TelegramConnection.offline => Text(l10n.uiOfflineE01FA7),
                  TelegramConnection.connecting ||
                  TelegramConnection.syncing => Text(l10n.telegramConnecting),
                  _ => null,
                },
                trailing: IconButton(
                  key: const ValueKey('telegram-devices'),
                  tooltip: l10n.uiDevicesDF485C,
                  icon: const Icon(Icons.devices_outlined),
                  onPressed: _busy
                      ? null
                      : () {
                          if (!_visible(view) || _busy) return;
                          final devices = TelegramDevices(client, login);
                          final owner = widget.controller;
                          Navigator.push(
                            context,
                            MaterialPageRoute<void>(
                              builder: (_) => TelegramDevicesScreen(
                                devices: devices,
                                session: owner,
                                current: () => _current(view),
                              ),
                            ),
                          );
                        },
                ),
                title: Text(
                  l10n.telegramSignedInAs(
                    client.selfName.isEmpty ? '?' : client.selfName,
                  ),
                ),
              )
            else if (retry == null && !_busy && _error == null)
              Text(
                l10n.telegramConnecting,
                key: const ValueKey('telegram-panel-connecting'),
              ),
            if (retry != null)
              TextButton.icon(
                key: const ValueKey('telegram-panel-retry-list'),
                icon: const Icon(Icons.refresh),
                label: Text(l10n.telegramRetryList),
                onPressed: _busy
                    ? null
                    : () {
                        final state = WidgetsBinding.instance.lifecycleState;
                        if (!_visible(view) ||
                            _busy ||
                            (state != null &&
                                state != AppLifecycleState.resumed) ||
                            !TickerMode.valuesOf(context).enabled ||
                            !identical(client.retryChats, retry)) {
                          return;
                        }
                        retry();
                      },
              ),
            if (login != null && service.supportsNotifications)
              SwitchListTile.adaptive(
                key: const ValueKey('telegram-notifications'),
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.uiMessageNotifications595635),
                subtitle: Text('Telegram · ${l10n.notificationNewMessage}'),
                value: service.notificationsEnabled,
                onChanged: _busy || (!master && !service.notificationsEnabled)
                    ? null
                    : (on) => _run(
                        view,
                        () => service.setNotificationsEnabled(login, on),
                      ),
              ),
            if (login != null &&
                service.bridgeAvailable &&
                service.relayReviewPending)
              TelegramRelayReviewPanel(
                key: ObjectKey(login),
                service: service,
                enabled: !_busy,
                current: () => _visible(view),
              )
            else if (login != null && service.bridgeAvailable)
              SwitchListTile.adaptive(
                key: const ValueKey('telegram-relay-saved'),
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.telegramRelaySaved),
                subtitle: Text(l10n.telegramRelayNote),
                value: service.bridge.savedMessages,
                onChanged: _busy
                    ? null
                    : (value) {
                        if (!_visible(view) ||
                            _busy ||
                            service.relayReviewPending ||
                            !service.bridgeAvailable) {
                          return;
                        }
                        service.bridge.savedMessages = value;
                        service.saveBridge();
                      },
              ),
            if (login != null)
              Row(
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('telegram-mods-open'),
                    onPressed: _busy
                        ? null
                        : () {
                            if (!_visible(view) || _busy) return;
                            final owner = widget.controller;
                            Navigator.of(context).push<void>(
                              MaterialPageRoute(
                                builder: (_) => _current(view)
                                    ? TelegramModsScreen(controller: owner)
                                    : Scaffold(
                                        appBar: AppBar(
                                          title: Text(l10n.telegramMods),
                                        ),
                                      ),
                              ),
                            );
                          },
                    icon: const Icon(Icons.tune),
                    label: Text(l10n.telegramMods),
                  ),
                ],
              ),
          ],
        ),
      },
      if (step == TgAuth.waitPhone || client.canCorrectLoginNumber)
        Wrap(
          children: [
            if (client.canCorrectLoginNumber) phoneChoice(),
            TextButton(
              key: const ValueKey('telegram-qr-login'),
              onPressed: _busy ? null : requestQr,
              child: Text(l10n.telegramQrLogin),
            ),
          ],
        ),
      if (authError != null &&
          (!client.canCorrectLoginNumber ||
              _enterPhone == authError.startsWith('PHONE_NUMBER_')))
        Text(
          authError,
          key: const ValueKey('telegram-auth-error'),
          style: TextStyle(color: theme.colorScheme.error),
        ),
    ];
  }
}

/// The mod settings: word filters, the deleted-message notice, translation
/// language and plugins.
class TelegramModsScreen extends StatefulWidget {
  const TelegramModsScreen({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<TelegramModsScreen> createState() => _TelegramModsScreenState();
}

class _TelegramModsScreenState extends State<TelegramModsScreen> {
  late final TextEditingController _words;
  late final TextEditingController _language;
  final _plugin = TextEditingController();
  String? _pluginError;

  late final TelegramMods _mods;
  late final TelegramService _service;
  bool get _current =>
      mounted &&
      identical(widget.controller.telegram, _service) &&
      identical(_service.mods, _mods);

  void _changed() {
    if (!mounted || _current) return;
    _words.clear();
    _language.clear();
    _plugin.clear();
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _service = widget.controller.telegram;
    _mods = _service.mods;
    _service.addListener(_changed);
    _words = TextEditingController(text: _mods.hiddenWords.join('\n'));
    _language = TextEditingController(text: _mods.translateTo);
  }

  @override
  void dispose() {
    _service.removeListener(_changed);
    _words.dispose();
    _language.dispose();
    _plugin.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_current) return;
    _mods.hiddenWords = [
      for (final line in _words.text.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ].take(TelegramMods.maxHiddenWords).toList();
    _mods.translateTo = _language.text.trim().toLowerCase();
    await _service.saveMods();
    if (_current) _service.client?.refresh();
  }

  /// Shows what the plugin may do and installs it only if the user agrees.
  Future<void> _installPlugin() async {
    if (!_current) return;
    final l10n = l10nOf(context);
    final plugin = TelegramRulePlugin.parse(_plugin.text);
    if (plugin == null) {
      setState(() => _pluginError = l10n.telegramPluginBad);
      return;
    }
    final permissions = plugin.permissions.isEmpty
        ? l10n.telegramPluginNoPermissions
        : _permissions(plugin);
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.telegramPluginConfirmTitle(plugin.name)),
        content: Text(l10n.telegramPluginPermissions(permissions)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.actionCancel),
          ),
          FilledButton(
            key: const ValueKey('telegram-plugin-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.telegramPluginInstallButton),
          ),
        ],
      ),
    );
    if (yes != true || !_current) return;
    final ok = _mods.install(_plugin.text);
    setState(() {
      _pluginError = ok ? null : l10n.telegramPluginBad;
      if (ok) _plugin.clear();
    });
    if (ok) await _save();
  }

  String _permissions(TelegramPlugin plugin) {
    final l10n = l10nOf(context);
    return [
      for (final permission in plugin.permissions)
        switch (permission) {
          TelegramPermission.readMessages => l10n.telegramPermReadMessages,
          TelegramPermission.editOutgoing => l10n.telegramPermEditOutgoing,
          TelegramPermission.commands => l10n.telegramPermCommands,
        },
    ].join(', ');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    if (!_current) {
      return Scaffold(appBar: AppBar(title: Text(l10n.telegramMods)));
    }
    return Scaffold(
      appBar: AppBar(title: Text(l10n.telegramMods)),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          TextField(
            key: const ValueKey('telegram-hidden-words'),
            controller: _words,
            minLines: 2,
            maxLines: 6,
            decoration: InputDecoration(labelText: l10n.telegramHiddenWords),
            onChanged: (_) => _save(),
          ),
          const SizedBox(height: 12),
          SwitchListTile.adaptive(
            key: const ValueKey('telegram-deleted-notice'),
            contentPadding: EdgeInsets.zero,
            title: Text(l10n.telegramDeletedNoticeSwitch),
            subtitle: Text(l10n.telegramDeletedNoticeNote),
            value: _mods.deletedNotice,
            onChanged: (value) {
              setState(() => _mods.deletedNotice = value);
              _save();
            },
          ),
          TextField(
            key: const ValueKey('telegram-translate-to'),
            controller: _language,
            decoration: InputDecoration(labelText: l10n.telegramTranslateTo),
            onChanged: (_) => _save(),
          ),
          const SizedBox(height: 20),
          Text(l10n.telegramPlugins, style: theme.textTheme.titleSmall),
          Text(l10n.telegramPluginHelp, style: theme.textTheme.bodySmall),
          for (final plugin in _mods.plugins)
            ListTile(
              key: ValueKey('telegram-plugin-${plugin.id}'),
              contentPadding: EdgeInsets.zero,
              title: Text(plugin.name),
              subtitle: Text(
                l10n.telegramPluginPermissions(_permissions(plugin)),
              ),
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                onPressed: () {
                  setState(() => _mods.remove(plugin.id));
                  _save();
                },
              ),
            ),
          TextField(
            key: const ValueKey('telegram-plugin-source'),
            controller: _plugin,
            minLines: 2,
            maxLines: 8,
            decoration: InputDecoration(
              labelText: l10n.telegramPluginInstall,
              errorText: _pluginError,
            ),
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('telegram-plugin-install'),
              onPressed: _installPlugin,
              child: Text(l10n.actionSave),
            ),
          ),
        ],
      ),
    );
  }
}

import 'dart:async';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_locales.dart';
import '../discord/discord_account.dart';
import '../discord/discord_directory.dart';
import '../discord/discord_export.dart';
import '../discord/discord_oauth.dart';
import '../messenger_controller.dart';
import 'network_chat_sources.dart' show NetworkChat;
import 'route_visibility.dart';

part 'discord_export.dart';
part 'discord_invite.dart';
part 'discord_member_checks.dart';
part 'discord_offline_servers.dart';
part 'discord_picture.dart';
part 'discord_posting.dart';

/// An ordinary Discord-only session opens on its server list. The account
/// key retires search state and nested views on every selection, even A→B→A.
Widget? discordDirectoryHome(
  MessengerController controller, {
  required Widget Function() settings,
}) {
  final account = controller.discord.oauth;
  final owner = account.incarnation;
  if (owner == null || !account.canConnect()) return null;
  return _DirectoryScreen(
    controller,
    account,
    owner,
    key: ObjectKey(owner),
    settings: settings,
  );
}

/// The directory and explicit favorites share this login's lifetime.
/// Server shortcuts are local. They carry no unread count or message date.
List<NetworkChat> discordDirectoryEntries(
  MessengerController controller, {
  bool Function()? ownerCurrent,
  ValueNotifier<Object>? view,
}) {
  final account = controller.discord.oauth;
  final directory = account.directory;
  final owner = account.incarnation;
  final lifetime = view?.value;
  if (directory == null || owner == null) return const [];
  bool selected() =>
      identical(lifetime, view?.value) &&
      (ownerCurrent?.call() ?? true) &&
      identical(controller.discord.oauth, account) &&
      identical(account.incarnation, owner) &&
      account.canConnect() &&
      controller.showsChatNetwork('discord');
  if (!selected()) return const [];
  Iterable<String> search() sync* {
    yield directory.displayName;
    yield directory.username;
    yield directory.userId;
    for (final guild in directory.guilds) {
      yield guild.name;
      yield guild.id;
    }
  }

  NetworkChat shortcut(DiscordFavorites favorites, DiscordGuild guild) {
    bool current() =>
        selected() &&
        identical(directory, account.directory) &&
        identical(account.favorites, favorites);
    return NetworkChat(
      network: 'discord',
      id: 'favorite-${directory.userId}-${guild.id}',
      title: 'Discord favorite',
      preview: guild.name,
      session: owner,
      current: current,
      messages: () => [guild.name, guild.id],
      open: (context) => Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => _DirectoryScreen(
            controller,
            account,
            owner,
            selected: current,
            view: view,
            initial: guild,
          ),
        ),
      ),
    );
  }

  return [
    NetworkChat(
      network: 'discord',
      id: 'directory-${directory.userId}',
      title: 'Discord servers',
      preview: '@${directory.username} · ${directory.guilds.length} servers',
      session: owner,
      current: () => selected() && identical(directory, account.directory),
      messages: search,
      open: (context) => Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => _DirectoryScreen(
            controller,
            account,
            owner,
            selected: selected,
            view: view,
          ),
        ),
      ),
    ),
    if (account.favorites case final favorites?)
      for (final guild in favorites.ordered.take(favorites.ids.length))
        shortcut(favorites, guild),
  ];
}

String _errorText(DiscordSignInError error) => switch (error) {
  DiscordSignInError.denied => 'Discord did not grant access.',
  DiscordSignInError.application =>
    'Discord did not accept the app. Ask its owner to check the Application ID and registered redirect. Refreshing a saved login requires Public Client.',
  DiscordSignInError.scope =>
    'Discord did not accept the requested permissions. You can try again without optional linked accounts.',
  DiscordSignInError.browser =>
    'Could not open your browser. Check the default browser and try again.',
  DiscordSignInError.callback =>
    'Could not open the local sign-in callback. Close any other Conest sign-in and try again.',
  DiscordSignInError.expired => 'Access expired. Sign in again.',
  DiscordSignInError.invalid => 'Discord returned unexpected account details.',
  DiscordSignInError.rateLimited =>
    'Discord asked us to wait. Try again later.',
  DiscordSignInError.timeout => 'Discord sign-in or refresh timed out.',
  DiscordSignInError.readTimeout =>
    'Discord did not respond. Try refreshing again.',
  DiscordSignInError.cancelled => 'Sign-in cancelled.',
  DiscordSignInError.storage =>
    'Could not update saved sign-ins. Check the saved accounts and try again.',
  DiscordSignInError.offline => 'Go online to connect to Discord.',
  DiscordSignInError.unavailable =>
    'Discord is unavailable. Check your connection and application setup.',
};

String _waitText(BuildContext context, DateTime deadline) {
  final at = deadline.add(const Duration(microseconds: 999999));
  String two(int value) => value.toString().padLeft(2, '0');
  final day = DateUtils.isSameDay(at, DateTime.now())
      ? ''
      : '${MaterialLocalizations.of(context).formatShortDate(at)} ';
  return 'Discord asked us to wait. Try again after $day${two(at.hour)}:${two(at.minute)}:${two(at.second)}.';
}

enum DiscordConsentAction { signIn, resume, replace }

/// Public metadata only. The dialog never receives a stored login grant,
/// a callback or browser proof.
typedef DiscordConsentReview = ({
  DiscordConsentAction action,
  String applicationId,
  String? userId,
  String? username,
  bool connections,
  bool remember,
});

class DiscordOAuthPanel extends StatefulWidget {
  const DiscordOAuthPanel({
    super.key,
    required this.controller,
    required this.review,
    required this.visible,
  });
  final MessengerController controller;
  final Future<bool> Function(DiscordConsentReview) review;
  final bool Function() visible;

  @override
  State<DiscordOAuthPanel> createState() => _DiscordOAuthPanelState();
}

class _DiscordOAuthPanelState extends State<DiscordOAuthPanel> {
  final _app = TextEditingController(
    text: DiscordAccount.configured ? DiscordAccount.applicationId : '',
  );

  @override
  void dispose() {
    _app.dispose();
    super.dispose();
  }

  bool _reviewing = false;
  bool _includeConnections = false;
  bool _remember = false;

  Future<void> _connect(
    DiscordAccount account,
    Object selection, [
    DiscordSavedLogin? saved,
    bool? replacementLinks,
  ]) async {
    if (_reviewing ||
        !widget.visible() ||
        !identical(selection, account.selection) ||
        !account.canConnect()) {
      return;
    }
    final id = _app.text;
    final links = _includeConnections;
    final remember = _remember;
    setState(() => _reviewing = true);
    try {
      final consent = await widget.review((
        action: saved == null
            ? DiscordConsentAction.signIn
            : replacementLinks == null
            ? DiscordConsentAction.resume
            : DiscordConsentAction.replace,
        applicationId: saved?.applicationId ?? id,
        userId: saved?.userId,
        username: saved?.username,
        connections: replacementLinks ?? saved?.connections ?? links,
        remember: saved != null || remember,
      ));
      if (!mounted ||
          !consent ||
          _app.text != id ||
          _includeConnections != links ||
          _remember != remember ||
          !widget.visible() ||
          !identical(selection, account.selection) ||
          !identical(widget.controller.discord.oauth, account)) {
        return;
      }
      Future<void> open(Uri uri) async {
        if (!mounted ||
            !widget.visible() ||
            !account.canConnect() ||
            !identical(widget.controller.discord.oauth, account)) {
          throw DiscordSignInError.cancelled;
        }
        await widget.controller.openExternalUrl(uri);
      }

      if (saved != null) {
        if (replacementLinks == null) {
          await account.resume(selection, saved, acceptedRisk: consent);
        } else {
          await account.reauthorize(
            selection,
            saved,
            acceptedRisk: consent,
            includeConnections: replacementLinks,
            open: open,
          );
        }
        return;
      }
      await account.connect(
        remember: remember,
        clientId: id,
        owner: selection,
        acceptedRisk: consent,
        includeConnections: links,
        open: open,
      );
    } finally {
      if (mounted) {
        setState(() {
          _reviewing = false;
          _includeConnections = false;
          _remember = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final accounts = widget.controller.discord.accounts;
    final account = accounts.current;
    final selection = account.selection;
    final directory = account.directory;
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    final stored = account.storedLogin;
    void disconnect() {
      if (widget.visible() && identical(stored, account.storedLogin)) {
        account.disconnect(selection);
      }
    }

    final switching = account.busy || _reviewing || !account.canConnect();
    Widget replacement(DiscordSavedLogin saved) => _ReplaceLogin(
      key: ValueKey((selection, saved)),
      saved: saved,
      request: switching
          ? null
          : (links) => _connect(account, selection, saved, links),
    );
    void changeAccount(DiscordDirectory? target) {
      if (switching ||
          !widget.visible() ||
          !identical(accounts.current, account) ||
          !identical(selection, account.selection)) {
        return;
      }
      _includeConnections = false;
      _remember = false;
      if (target == null) {
        accounts.add(selection);
      } else {
        accounts.select(selection, target);
      }
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.discordClientTitle, style: theme.textTheme.titleSmall),
          if (accounts.others.isNotEmpty) ...[
            const Text('Switch Discord account'),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final other in accounts.others)
                  ActionChip(
                    key: ValueKey('discord-oauth-switch-${other.userId}'),
                    tooltip: other.userId,
                    label: Text('@${other.username}'),
                    onPressed: switching ? null : () => changeAccount(other),
                  ),
                TextButton(
                  key: const ValueKey('discord-oauth-sign-out-all'),
                  onPressed: account.committing
                      ? null
                      : () {
                          if (widget.visible()) accounts.signOutAll(selection);
                        },
                  child: const Text('Sign out all locally'),
                ),
              ],
            ),
            const Divider(),
          ],
          if (!DiscordDirectory.available)
            const Text('Update the app to use Discord account sign-in.')
          else if (account.replacementOwner case final attempt?) ...[
            const LinearProgressIndicator(),
            if (account.committing)
              const Text('Updating saved sign-in…')
            else ...[
              const Text(
                'Finish sign-in in your browser and return to Conest.',
              ),
              TextButton(
                onPressed: () {
                  if (widget.visible()) account.cancelReplacement(attempt);
                },
                child: Text(l10n.actionCancel),
              ),
            ],
          ] else if (directory != null) ...[
            Text(l10n.discordSignedInAs(directory.displayName)),
            Text('@${directory.username}'),
            if (stored != null)
              Text(
                '${identical(stored, account.savedLogin) ? "Sign-in saved in this profile." : "This profile has an earlier saved sign-in for this account."} '
                'Close the session to keep ${stored.hasServers ? "the saved sign-in and offline list" : "the saved sign-in"}. Choose Resume to reconnect.',
              ),
            if (DiscordDirectory.features.offline && account.savedLogin != null)
              _OfflineActions(
                controller: widget.controller,
                account: account,
                owner: selection,
                saved: account.savedLogin!,
                directory: directory,
                visible: widget.visible,
              ),
            Wrap(
              spacing: 8,
              children: [
                FilledButton.icon(
                  key: const ValueKey('discord-oauth-servers'),
                  onPressed: () {
                    if (!widget.visible() ||
                        !identical(selection, account.incarnation)) {
                      return;
                    }
                    Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => _DirectoryScreen(
                          widget.controller,
                          account,
                          selection,
                        ),
                      ),
                    );
                  },
                  icon: const Icon(Icons.dns_outlined),
                  label: Text('Servers (${directory.guilds.length})'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('discord-oauth-add'),
                  onPressed: switching ? null : () => changeAccount(null),
                  icon: const Icon(Icons.person_add_outlined),
                  label: Text(
                    accounts.saved.isEmpty
                        ? 'Add account'
                        : 'Add or resume account',
                  ),
                ),
                if (stored != null)
                  OutlinedButton(
                    key: const ValueKey('discord-oauth-close-session'),
                    onPressed: account.busy || _reviewing
                        ? null
                        : () {
                            if (widget.visible()) {
                              account.closeSession(selection, stored);
                            }
                          },
                    child: const Text('Close session'),
                  ),
                OutlinedButton(
                  key: const ValueKey('discord-oauth-sign-out'),
                  onPressed: account.committing ? null : disconnect,
                  child: Text(
                    stored == null
                        ? 'Sign out locally'
                        : 'Sign out and forget saved data',
                  ),
                ),
              ],
            ),
            if (DiscordDirectory.features.reauthorize &&
                account.savedLogin != null)
              replacement(account.savedLogin!),
            Text(
              'To revoke the grant, remove the application in Discord’s Authorized Apps.',
              style: theme.textTheme.bodySmall,
            ),
          ] else if (account.pendingLogin case final pending?) ...[
            Text(
              'Continue as @${pending.username}',
              style: theme.textTheme.titleSmall,
            ),
            Text(
              'Discord account ${pending.userId}',
              textDirection: TextDirection.ltr,
            ),
            const Text(
              'Discord confirmed your profile. The server list did not finish loading. You can try once more without reopening the browser.',
            ),
            if (account.busy) const LinearProgressIndicator(),
            if (account.committing)
              const Text('Updating saved sign-ins…')
            else
              Wrap(
                spacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('discord-oauth-complete'),
                    label: const Text('Retry server list'),
                    icon: const Icon(Icons.refresh),
                    onPressed: switching || account.retryAt != null
                        ? null
                        : () {
                            if (widget.visible()) {
                              account.completeLogin(selection, pending);
                            }
                          },
                  ),
                  TextButton(
                    onPressed: disconnect,
                    child: Text(l10n.actionCancel),
                  ),
                ],
              ),
          ] else if (account.busy) ...[
            const LinearProgressIndicator(),
            if (account.committing)
              const Text('Updating saved sign-ins…')
            else ...[
              Text(
                account.remembered
                    ? 'Resuming Discord…'
                    : 'Finish sign-in in your browser and return to Conest.',
              ),
              TextButton(onPressed: disconnect, child: Text(l10n.actionCancel)),
            ],
          ] else ...[
            if (accounts.savedDamaged)
              const Text(
                'Saved Discord sign-ins could not be read. They have been left unchanged.',
              ),
            for (final saved in accounts.saved) ...[
              ListTile(
                key: ValueKey('discord-oauth-saved-${saved.userId}'),
                contentPadding: EdgeInsets.zero,
                title: Text(
                  account.needsSignIn(saved)
                      ? 'Sign in again as @${saved.username}'
                      : 'Resume @${saved.username}',
                ),
                subtitle: Text(
                  [
                    'Application ${saved.applicationId}',
                    if (saved.connections) 'Includes linked accounts',
                    if (account.needsSignIn(saved))
                      'Reopen in browser with the same permissions',
                  ].join(' · '),
                ),
                onTap: switching
                    ? null
                    : () => _connect(
                        account,
                        selection,
                        saved,
                        account.needsSignIn(saved) ? saved.connections : null,
                      ),
                trailing: IconButton(
                  key: ValueKey('discord-oauth-forget-${saved.userId}'),
                  tooltip: 'Forget saved sign-in',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: _reviewing
                      ? null
                      : () {
                          if (widget.visible()) {
                            account.forget(selection, saved);
                          }
                        },
                ),
              ),
              if (DiscordDirectory.features.reauthorize) replacement(saved),
              if (saved.hasServers)
                _OfflineActions(
                  controller: widget.controller,
                  account: account,
                  owner: selection,
                  saved: saved,
                  visible: widget.visible,
                ),
            ],
            const Text(
              'Sign in with Discord to view your profile, servers and membership details. Live messages stay in Discord.',
            ),
            if (!DiscordAccount.configured) ...[
              const SizedBox(height: 8),
              const Text(
                'Use the Application ID of a trusted Discord OAuth2 app. Enable Public Client and register this redirect in the Discord Developer Portal.',
              ),
              SelectableText(DiscordAuthorization.callback.toString()),
              TextField(
                key: const ValueKey('discord-oauth-application'),
                controller: _app,
                enabled: !_reviewing,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Public Application ID',
                ),
                keyboardType: TextInputType.number,
                inputFormatters: [
                  TextInputFormatter.withFunction(
                    (oldValue, newValue) =>
                        RegExp(r'^[0-9]{0,20}$').hasMatch(newValue.text)
                        ? newValue
                        : oldValue,
                  ),
                ],
                onChanged: (_) => setState(() {}),
              ),
            ],
            if (DiscordDirectory.features.connections)
              CheckboxListTile(
                key: const ValueKey('discord-oauth-consent-links'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Also allow viewing linked accounts'),
                subtitle: Text(
                  DiscordDirectory.features.sharing
                      ? 'Optional. Includes hidden accounts, activity sharing and friend sync settings.'
                      : 'Optional. Includes accounts hidden from your Discord profile.',
                ),
                value: _includeConnections,
                onChanged: _reviewing
                    ? null
                    : (value) =>
                          setState(() => _includeConnections = value ?? false),
              ),
            if (accounts.canRemember)
              CheckboxListTile(
                key: const ValueKey('discord-oauth-remember'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Remember this sign-in'),
                subtitle: const Text(
                  'Save a refresh grant in this encrypted profile. Choose Resume to reconnect after restart.',
                ),
                value: _remember,
                onChanged: _reviewing
                    ? null
                    : (value) => setState(() => _remember = value ?? false),
              ),
            if (!account.canConnect())
              Text(_errorText(DiscordSignInError.offline)),
            FilledButton.icon(
              key: const ValueKey('discord-oauth-connect'),
              onPressed:
                  !_reviewing &&
                      validDiscordApplicationId(_app.text) &&
                      account.canConnect()
                  ? () => _connect(account, selection)
                  : null,
              icon: const Icon(Icons.open_in_browser),
              label: const Text('Sign in with Discord'),
            ),
          ],
          if (account.retryAt case final until?)
            Text(_waitText(context, until)),
          if (account.error case final error?
              when account.pendingLogin == null &&
                  (error != DiscordSignInError.rateLimited ||
                      account.retryAt == null))
            Text(
              _errorText(error),
              style: TextStyle(color: theme.colorScheme.error),
            ),
        ],
      ),
    );
  }
}

class _ReplaceLogin extends StatefulWidget {
  const _ReplaceLogin({
    required super.key,
    required this.saved,
    required this.request,
  });
  final DiscordSavedLogin saved;
  final ValueChanged<bool>? request;

  @override
  State<_ReplaceLogin> createState() => _ReplaceLoginState();
}

class _ReplaceLoginState extends State<_ReplaceLogin> {
  late bool _links = widget.saved.connections;

  @override
  Widget build(BuildContext context) {
    final saved = widget.saved;
    final request = widget.request;
    return ExpansionTile(
      key: ValueKey('discord-replace-${saved.userId}'),
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: const Text('Sign in again or change access'),
      children: [
        Text(
          'Use @${saved.username} with application ${saved.applicationId}. This replaces the saved sign-in for that Discord account and keeps your offline list.',
        ),
        CheckboxListTile(
          key: ValueKey('discord-replace-links-${saved.userId}'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Allow viewing linked accounts'),
          subtitle: const Text(
            'Includes hidden accounts, activity sharing and friend sync settings.',
          ),
          value: _links,
          onChanged: request == null
              ? null
              : (value) => setState(() => _links = value ?? false),
        ),
        FilledButton.tonalIcon(
          key: ValueKey('discord-replace-browser-${saved.userId}'),
          icon: const Icon(Icons.open_in_browser),
          label: const Text('Continue in browser'),
          onPressed: request == null ? null : () => request(_links),
        ),
      ],
    );
  }
}

class _DirectoryScreen extends StatefulWidget {
  const _DirectoryScreen(
    this.controller,
    this.account,
    this.owner, {
    super.key,
    this.settings,
    this.initial,
    this.selected,
    this.view,
  });
  final Widget Function()? settings;
  final DiscordGuild? initial;
  final bool Function()? selected;
  final ValueNotifier<Object>? view;
  final MessengerController controller;
  final DiscordAccount account;
  final Object owner;
  @override
  State<_DirectoryScreen> createState() => _DirectoryScreenState();
}

enum _LinkFilter { public, activity, friends, revoked }

enum _DirectoryPage { servers, access, links, checks }

typedef _ServerControls = ({
  bool busy,
  bool waiting,
  bool connections,
  bool access,
  bool checks,
  bool invites,
});

class _DirectoryScreenState extends State<_DirectoryScreen> {
  final _query = TextEditingController();
  // The field's horizontal offset must not overwrite the list's saved offset.
  final _queryScroll = ScrollController(keepScrollOffset: false);
  final _linkSearch = TextEditingController();
  bool _retired = false;

  @override
  void initState() {
    super.initState();
    _retired = widget.selected?.call() == false;
    _selected = widget.initial;
    _snapshot = widget.account.directory;
    widget.view?.addListener(_retire);
  }

  void _retire() {
    if (_retired) return;
    _retired = true;
    // The source may have gone away during a parent build.
    scheduleMicrotask(() {
      if (mounted) setState(() {});
    });
  }

  String _search = '';
  bool _managed = false;
  bool _favoritesOnly = false;
  DiscordServerOrder _order = DiscordServerOrder.name;
  DiscordServerGroup _group = DiscordServerGroup.any;
  Object? _lastQuery;
  ({_ServerControls controls, ListView view})? _serverList;
  List<DiscordGuild> _rows = const [];
  DiscordPrivilege? _privilege;
  bool _switching = false;
  bool _export = false;
  bool _invite = false;
  bool _posting = false;
  DiscordDirectory? _snapshot;
  DiscordGuild? _selected;
  DiscordMembership? _membership;
  _DirectoryPage _page = _DirectoryPage.servers;
  DiscordAccess? _access;
  String _linkQuery = '';
  _LinkFilter? _filter;
  List<DiscordLinkedAccount>? _accounts;
  ({Object query, ListView view})? _linkedList;
  bool _openFailed = false;

  @override
  void dispose() {
    widget.view?.removeListener(_retire);
    _query.dispose();
    _queryScroll.dispose();
    _linkSearch.dispose();
    super.dispose();
  }

  bool get _current =>
      mounted &&
      !_retired &&
      (widget.selected?.call() ?? true) &&
      identical(widget.controller.discord.oauth, widget.account) &&
      identical(widget.account.incarnation, widget.owner) &&
      widget.account.canConnect();

  bool get _visible =>
      _current &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  void _settings() {
    if (!_visible) return;
    final controller = widget.controller;
    final profile = controller.appModeOwner;
    final mode = controller.appMode;
    final settings = widget.settings;
    if (profile == null || settings == null) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(l10nOf(context).tabSettings)),
          body: ListenableBuilder(
            listenable: controller,
            builder: (context, _) {
              if (!identical(controller.appModeOwner, profile) ||
                  controller.appMode != mode) {
                return const Center(
                  child: Text('This profile is no longer active.'),
                );
              }
              return ListView(
                padding: const EdgeInsets.all(20),
                children: [settings()],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _switchAccounts() {
    final others = widget.controller.discord.accounts.others.toList(
      growable: false,
    );
    return SizedBox(
      height: MediaQuery.textScalerOf(context).scale(16) + 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: others.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final other = others[index];
          return Center(
            child: ActionChip(
              key: ValueKey('discord-home-account-${other.userId}'),
              label: Text('@${other.username}'),
              tooltip: other.userId,
              onPressed: widget.account.busy
                  ? null
                  : () {
                      if (!_visible ||
                          !_switching ||
                          _selected != null ||
                          _page != _DirectoryPage.servers) {
                        return;
                      }
                      widget.controller.discord.accounts.select(
                        widget.owner,
                        other,
                      );
                    },
            ),
          );
        },
      ),
    );
  }

  void _back() {
    _linkSearch.clear();
    setState(() {
      if (_page != _DirectoryPage.checks || _selected == null) {
        _page = _DirectoryPage.servers;
      }
      _selected = null;
      _access = null;
      _filter = null;
      _linkQuery = '';
      _accounts = null;
      _membership = null;
      _openFailed = false;
    });
  }

  Future<void> _review(DiscordDirectory directory) async {
    if (!_visible ||
        !identical(directory, widget.account.directory) ||
        widget.account.busy ||
        _selected != null ||
        _page == _DirectoryPage.links ||
        _page == _DirectoryPage.checks ||
        widget.account.retryAt != null ||
        !widget.account.canReviewAccess) {
      return;
    }
    setState(() {
      _page = _DirectoryPage.access;
      _access = null;
    });
    final result = await widget.account.reviewAccess(directory);
    if (_current && _page == _DirectoryPage.access && result != null) {
      setState(() => _access = result);
    }
  }

  Future<void> _connections(DiscordDirectory directory) async {
    if (!_visible ||
        _selected != null ||
        _page == _DirectoryPage.checks ||
        _page == _DirectoryPage.access ||
        !identical(directory, widget.account.directory) ||
        widget.account.busy ||
        widget.account.retryAt != null) {
      return;
    }
    setState(() {
      _page = _DirectoryPage.links;
      _accounts = null;
    });
    final result = await widget.account.connections(directory);
    if (_current && _page == _DirectoryPage.links && result != null) {
      setState(() => _accounts = result);
    }
  }

  void _openChecked(
    DiscordDirectory data,
    DiscordGuild guild,
    DiscordMembership sample,
  ) {
    final account = widget.account;
    if (!_visible ||
        _page != _DirectoryPage.checks ||
        _selected != null ||
        account.busy ||
        sample.guildId != guild.id ||
        account
                .checkedMemberships(widget.owner, data)
                ?.entries
                .contains(sample) !=
            true) {
      return;
    }
    setState(() {
      _selected = guild;
      _membership = sample;
    });
  }

  Future<void> _details(
    DiscordDirectory directory,
    DiscordGuild guild, {
    bool refresh = false,
  }) async {
    if (!_visible ||
        !identical(directory, widget.account.directory) ||
        ((_page != _DirectoryPage.servers || refresh) &&
            !identical(_selected, guild)) ||
        widget.account.busy) {
      return;
    }
    setState(() {
      _selected = guild;
      _membership = null;
      _openFailed = false;
    });
    final result = await widget.account.membership(
      directory,
      guild,
      refresh: refresh,
    );
    if (_current &&
        identical(directory, widget.account.directory) &&
        identical(guild, _selected) &&
        result != null) {
      setState(() => _membership = result);
    }
  }

  Future<void> _open(DiscordGuild guild) async {
    if (!_visible ||
        !identical(_selected, guild) ||
        widget.account.directory?.guilds.contains(guild) != true) {
      return;
    }
    try {
      await widget.controller.openExternalUrl(
        Uri.https('discord.com', '/channels/${guild.id}'),
      );
    } catch (_) {
      if (_current && identical(_selected, guild)) {
        setState(() => _openFailed = true);
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final account = widget.account;
      final data = account.directory;
      if (!_current || data == null) {
        _retired = true;
        _snapshot = null;
        _selected = null;
        _membership = null;
        _access = null;
        _accounts = null;
        _linkedList = null;
        _lastQuery = null;
        _serverList = null;
        _rows = const [];
        return Scaffold(
          appBar: AppBar(title: const Text('Discord')),
          body: const Center(
            child: Text('This account is no longer available.'),
          ),
        );
      }
      if (!identical(_snapshot, data)) {
        // A refresh in another route invalidates every nested snapshot,
        // even for the same Discord user.
        _snapshot = data;
        _selected = null;
        _membership = null;
        _access = null;
        _accounts = null;
        _page = _DirectoryPage.servers;
        _export = false;
        _invite = false;
        _posting = false;
      }
      final guild = _selected;
      final root = guild == null && _page == _DirectoryPage.servers;
      if (_page != _DirectoryPage.servers || _posting || _invite || _export) {
        _serverList = null;
      }
      if (_accounts == null) _linkedList = null;
      if (_posting) {
        return _PostingScreen(
          key: ObjectKey(data),
          account: account,
          owner: widget.owner,
          directory: data,
          visible: () =>
              _visible && _posting && identical(account.directory, data),
          open: widget.controller.openExternalUrl,
          close: () {
            if (_visible && _posting) setState(() => _posting = false);
          },
        );
      }
      if (_invite) {
        return _InviteScreen(
          key: ObjectKey(data),
          account: account,
          owner: widget.owner,
          directory: data,
          visible: () =>
              _visible && _invite && identical(account.directory, data),
          open: widget.controller.openExternalUrl,
          close: () {
            if (_visible && _invite) setState(() => _invite = false);
          },
        );
      }
      if (_export) {
        return _ExportScreen(
          key: ObjectKey(data),
          account: account,
          owner: widget.owner,
          current: () =>
              _current && _export && identical(account.directory, data),
          close: () {
            if (_visible && _export) setState(() => _export = false);
          },
        );
      }
      return PopScope(
        canPop: root || widget.initial != null,
        onPopInvokedWithResult: (popped, result) {
          if (!popped && !root) _back();
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(switch (_page) {
              _DirectoryPage.access => 'Authorized app',
              _DirectoryPage.links => 'Linked accounts',
              _DirectoryPage.servers => guild?.name ?? 'Discord',
              _DirectoryPage.checks => guild?.name ?? 'Recently checked',
            }, overflow: TextOverflow.ellipsis),
            leading: root || widget.initial != null
                ? null
                : BackButton(onPressed: _back),
            actions: [
              if (root && account.canPostToChannel)
                IconButton(
                  key: const ValueKey('discord-channel-posting'),
                  tooltip: 'Post to a Discord channel',
                  icon: const Icon(Icons.post_add),
                  onPressed: account.busy
                      ? null
                      : () {
                          if (!_visible ||
                              _selected != null ||
                              _page != _DirectoryPage.servers ||
                              _invite ||
                              _export ||
                              !identical(account.directory, data)) {
                            return;
                          }
                          setState(() => _posting = true);
                        },
                ),
              if (root &&
                  widget.settings != null &&
                  widget.controller.discord.accounts.others.isNotEmpty)
                IconButton(
                  key: const ValueKey('discord-home-switch'),
                  tooltip: 'Switch Discord account',
                  isSelected: _switching,
                  icon: const Icon(Icons.switch_account_outlined),
                  onPressed: account.busy
                      ? null
                      : () {
                          if (_visible) {
                            setState(() => _switching = !_switching);
                          }
                        },
                ),
              if (root && widget.settings != null)
                IconButton(
                  key: const ValueKey('discord-home-settings'),
                  tooltip: l10nOf(context).tabSettings,
                  icon: const Icon(Icons.settings_outlined),
                  onPressed: _settings,
                ),
              if (_page != _DirectoryPage.checks || guild != null)
                IconButton(
                  tooltip: 'Refresh',
                  icon: const Icon(Icons.refresh),
                  onPressed: account.busy || account.retryAt != null
                      ? null
                      : () {
                          if (!_visible ||
                              account.retryAt != null ||
                              !identical(data, account.directory)) {
                            return;
                          }
                          if (_page == _DirectoryPage.access) {
                            _review(data);
                          } else if (_page == _DirectoryPage.links) {
                            _connections(data);
                          } else if (guild == null) {
                            account.refresh(data);
                          } else {
                            _details(data, guild, refresh: true);
                          }
                        },
                ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                if (root && _switching && widget.settings != null)
                  _switchAccounts(),
                if (account.busy) const LinearProgressIndicator(),
                if (account.retryAt case final until?)
                  Padding(
                    key: const ValueKey('discord-oauth-wait'),
                    padding: const EdgeInsets.all(12),
                    child: Text(_waitText(context, until)),
                  ),
                if (account.error case final error?
                    when error != DiscordSignInError.rateLimited ||
                        account.retryAt == null)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(_errorText(error)),
                  ),
                Expanded(
                  child: switch (_page) {
                    _DirectoryPage.links => _links(data),
                    _DirectoryPage.access => _accessInfo(data),
                    _DirectoryPage.checks =>
                      guild != null
                          ? _server(guild)
                          : _MemberChecks(
                              account: account,
                              directory: data,
                              owner: widget.owner,
                              open: (server, sample) =>
                                  _openChecked(data, server, sample),
                            ),
                    _DirectoryPage.servers => _servers(data, guild),
                  },
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  String _orderLabel(DiscordServerOrder value) => switch (value) {
    DiscordServerOrder.name => 'Server name',
    DiscordServerOrder.newest => 'Newest servers',
    DiscordServerOrder.members => 'Most members',
    DiscordServerOrder.online => 'Most online',
  };

  String _groupLabel(DiscordServerGroup value) => switch (value) {
    DiscordServerGroup.any => 'All servers',
    DiscordServerGroup.owner => 'Servers I own',
    DiscordServerGroup.administrator => 'Administrator or owner',
    DiscordServerGroup.community => 'Community servers',
    DiscordServerGroup.verified => 'Verified servers',
  };

  Widget _serverOptions(DiscordDirectory data) => PopupMenuButton<Object>(
    key: const ValueKey('discord-server-options'),
    tooltip: 'Sort and filter servers',
    icon: const Icon(Icons.sort),
    onSelected: (value) {
      if (!_visible || !identical(widget.account.directory, data)) return;
      setState(() {
        if (value is DiscordServerOrder) _order = value;
        if (value is DiscordServerGroup) _group = value;
      });
    },
    itemBuilder: (_) => [
      for (final value in DiscordServerOrder.values)
        CheckedPopupMenuItem<Object>(
          value: value,
          checked: value == _order,
          child: Text(_orderLabel(value)),
        ),
      const PopupMenuDivider(),
      for (final value in DiscordServerGroup.values)
        CheckedPopupMenuItem<Object>(
          value: value,
          checked: value == _group,
          child: Text(_groupLabel(value)),
        ),
    ],
  );

  Widget _servers(DiscordDirectory data, DiscordGuild? guild) {
    // Keep only the mounted viewport. Restoring a pixel offset in a list of
    // variable-height rows would lay out every server before it on Back.
    final list = guild == null ? _list(data) : _serverList?.view;
    if (list == null) return _server(guild!); // Direct favorite shortcut.
    return Stack(
      fit: StackFit.expand,
      children: [
        Visibility(visible: guild == null, maintainState: true, child: list),
        if (guild != null) _server(guild),
      ],
    );
  }

  Object get _serverQuery => (
    widget.account.directory,
    widget.account.favorites,
    _managed,
    _favoritesOnly,
    _order,
    _group,
    _search,
    _privilege,
  );

  Widget _list(DiscordDirectory data) {
    final account = widget.account;
    final favorites = account.favorites;
    final query = _serverQuery;
    final controls = (
      busy: account.busy,
      waiting: account.retryAt != null,
      connections: account.canReadConnections,
      access: account.canReviewAccess,
      checks: account.canViewChecks,
      invites: account.canReviewInvites,
    );
    // The controller also reports changes from unrelated conversations.
    // Keep the lazy delegate and its visible rows for the same inputs.
    final cached = _serverList;
    if (cached != null && _lastQuery == query && cached.controls == controls) {
      return cached.view;
    }
    if (_lastQuery != query) {
      _rows = data.findServers(
        favorites: favorites,
        text: _search,
        managed: _managed,
        favoritesOnly: _favoritesOnly,
        privilege: _privilege,
        group: _group,
        order: _order,
      );
      _lastQuery = query;
    }
    final rows = _rows;
    late final ListView list;
    bool current() =>
        identical(_serverList?.view, list) &&
        _visible &&
        _selected == null &&
        _page == _DirectoryPage.servers &&
        !_posting &&
        !_invite &&
        !_export &&
        query == _serverQuery;
    VoidCallback? open(DiscordGuild guild) => controls.busy
        ? null
        : () {
            if (current()) _details(data, guild);
          };

    list = ListView.builder(
      key: PageStorageKey((widget.owner, 'discord-oauth-servers')),
      primary: false,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      itemCount: rows.isEmpty ? 2 : rows.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _profile(context, data, controls, open),
              if (controls.connections)
                TextButton.icon(
                  key: const ValueKey('discord-oauth-links'),
                  onPressed: controls.busy || controls.waiting
                      ? null
                      : () => _connections(data),
                  icon: const Icon(Icons.link),
                  label: const Text('View linked accounts'),
                ),
              const SizedBox(height: 14),
              TextField(
                key: const ValueKey('discord-oauth-search'),
                enableSuggestions: false,
                autocorrect: false,
                controller: _query,
                scrollController: _queryScroll,
                decoration: InputDecoration(
                  labelText: 'Find a server by name or ID',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: DiscordDirectory.features.serverQuery
                      ? _serverOptions(data)
                      : null,
                ),
                onChanged: (s) {
                  final search = s.trim();
                  if (search != _search) setState(() => _search = search);
                },
              ),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (_order != DiscordServerOrder.name)
                    InputChip(
                      label: Text(_orderLabel(_order)),
                      onDeleted: () =>
                          setState(() => _order = DiscordServerOrder.name),
                    ),
                  if (_group != DiscordServerGroup.any)
                    InputChip(
                      label: Text(_groupLabel(_group)),
                      onDeleted: () =>
                          setState(() => _group = DiscordServerGroup.any),
                    ),
                  if (favorites != null &&
                      (favorites.ids.isNotEmpty || _favoritesOnly))
                    FilterChip(
                      key: const ValueKey('discord-oauth-favorites'),
                      label: const Text('Favorites'),
                      selected: _favoritesOnly,
                      onSelected: (value) =>
                          setState(() => _favoritesOnly = value),
                    ),
                  FilterChip(
                    label: const Text('Servers I manage'),
                    selected: _managed,
                    onSelected: (v) => setState(() => _managed = v),
                  ),
                  if (DiscordDirectory.features.privileges)
                    if (_privilege case final privilege?)
                      InputChip(
                        label: Text(_privilegeName(privilege)),
                        onDeleted: () => setState(() => _privilege = null),
                      )
                    else
                      PopupMenuButton<DiscordPrivilege>(
                        key: const ValueKey('discord-oauth-server-filter'),
                        tooltip: 'Filter by server permission',
                        onSelected: (value) {
                          if (_visible &&
                              identical(widget.account.directory, data)) {
                            setState(() => _privilege = value);
                          }
                        },
                        itemBuilder: (_) => [
                          for (final item in DiscordPrivilege.values)
                            PopupMenuItem(
                              value: item,
                              child: Text(_privilegeName(item)),
                            ),
                        ],
                        child: const Padding(
                          padding: EdgeInsets.symmetric(
                            vertical: 14,
                            horizontal: 8,
                          ),
                          child: Text('Filter by permission'),
                        ),
                      ),
                ],
              ),
              Text(
                '${rows.length} servers',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ],
          );
        }
        if (rows.isEmpty) {
          return const Padding(
            padding: EdgeInsets.only(top: 32),
            child: Text('No servers to show.'),
          );
        }
        final guild = rows[index - 1];
        return ListTile(
          key: ValueKey(guild.id),
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            guild.verified ? Icons.verified_outlined : Icons.dns_outlined,
          ),
          title: Text(guild.name, overflow: TextOverflow.ellipsis),
          subtitle: Text(_caption(guild)),
          trailing: favorites == null
              ? const Icon(Icons.chevron_right)
              : IconButton(
                  key: ValueKey('discord-favorite-${guild.id}'),
                  tooltip: favorites.contains(guild)
                      ? 'Remove from favorites'
                      : 'Add to favorites',
                  isSelected: favorites.contains(guild),
                  icon: const Icon(Icons.star_outline),
                  selectedIcon: const Icon(Icons.star),
                  onPressed: controls.busy
                      ? null
                      : () {
                          if (!current()) return;
                          widget.account.setFavorite(
                            widget.owner,
                            favorites,
                            guild,
                            !favorites.contains(guild),
                          );
                        },
                ),
          onTap: open(guild),
        );
      },
    );
    _serverList = (controls: controls, view: list);
    return list;
  }

  Widget _profile(
    BuildContext context,
    DiscordDirectory data,
    _ServerControls controls,
    VoidCallback? Function(DiscordGuild) open,
  ) {
    final date = MaterialLocalizations.of(context).formatMediumDate;
    return ExpansionTile(
      key: PageStorageKey((widget.owner, 'discord-oauth-profile')),
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Text(data.displayName),
      subtitle: Text('@${data.username}'),
      leading: data.accent == null
          ? const Icon(Icons.account_circle_outlined)
          : CircleAvatar(
              backgroundColor: Color(0xff000000 | data.accent!),
              child: Icon(
                Icons.person,
                color:
                    ThemeData.estimateBrightnessForColor(
                          Color(0xff000000 | data.accent!),
                        ) ==
                        Brightness.dark
                    ? Colors.white
                    : Colors.black,
              ),
            ),
      children: [
        // SelectableText's scroll offset must not read the ExpansionTile's
        // saved boolean when this profile is opened or restored.
        SelectableText(
          'User ID · ${data.userId}',
          key: PageStorageKey((widget.owner, 'discord-oauth-profile-id')),
        ),
        for (final banner in [
          if (data.avatarPath != null) false,
          if (data.bannerPath != null) true,
        ])
          Builder(
            key: ValueKey((data, banner)),
            builder: (context) => Visibility.of(context)
                ? _Picture(
                    key: ValueKey((data, banner)),
                    banner: banner,
                    account: widget.account,
                    owner: widget.owner,
                    directory: data,
                    visible: () =>
                        _visible &&
                        _selected == null &&
                        _page == _DirectoryPage.servers,
                  )
                : const SizedBox.shrink(),
          ),
        if (controls.access)
          TextButton.icon(
            key: const ValueKey('discord-oauth-access'),
            onPressed: controls.busy || controls.waiting
                ? null
                : () => _review(data),
            icon: const Icon(Icons.verified_user_outlined),
            label: const Text('Review authorized app'),
          ),
        if (controls.checks)
          TextButton.icon(
            key: const ValueKey('discord-member-checks'),
            onPressed: controls.busy
                ? null
                : () {
                    if (_visible &&
                        _selected == null &&
                        _page == _DirectoryPage.servers &&
                        identical(data, widget.account.directory)) {
                      setState(() => _page = _DirectoryPage.checks);
                    }
                  },
            icon: const Icon(Icons.history),
            label: const Text('Recently checked memberships'),
          ),
        if (DiscordDirectory.features.localExport)
          TextButton.icon(
            key: const ValueKey('discord-export'),
            onPressed: controls.busy
                ? null
                : () {
                    if (_visible &&
                        _selected == null &&
                        _page == _DirectoryPage.servers &&
                        identical(data, widget.account.directory)) {
                      setState(() => _export = true);
                    }
                  },
            icon: const Icon(Icons.folder_open_outlined),
            label: const Text('Browse my exported messages'),
          ),
        if (controls.invites)
          TextButton.icon(
            key: const ValueKey('discord-invite'),
            onPressed: controls.busy
                ? null
                : () {
                    if (_visible &&
                        _selected == null &&
                        _page == _DirectoryPage.servers &&
                        identical(data, widget.account.directory)) {
                      setState(() => _invite = true);
                    }
                  },
            icon: const Icon(Icons.link_outlined),
            label: const Text('Review a server invite'),
          ),
        if (data.locale case final locale?) Text('Discord language · $locale'),
        if (data.created case final created?)
          Text('Joined Discord · ${date(created.toLocal())}'),
        if (data.badges.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('Public badges', style: Theme.of(context).textTheme.titleSmall),
          Wrap(
            spacing: 6,
            children: [
              for (final badge in data.badges)
                Chip(label: Text(_badgeName(badge))),
            ],
          ),
        ],
        if (data.taggedGuild case final guild?)
          ListTile(
            key: const ValueKey('discord-oauth-primary-server'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.sell_outlined),
            title: Text('Server tag · ${data.tag}'),
            subtitle: Text(guild.name),
            trailing: const Icon(Icons.chevron_right),
            onTap: open(guild),
          ),
      ],
    );
  }

  String _badgeName(DiscordBadge badge) => switch (badge) {
    DiscordBadge.staff => 'Discord staff',
    DiscordBadge.partner => 'Partnered server owner',
    DiscordBadge.hypeSquad => 'HypeSquad Events',
    DiscordBadge.bugHunter => 'Bug Hunter Level 1',
    DiscordBadge.bravery => 'House Bravery',
    DiscordBadge.brilliance => 'House Brilliance',
    DiscordBadge.balance => 'House Balance',
    DiscordBadge.earlySupporter => 'Early Nitro supporter',
    DiscordBadge.bugHunter2 => 'Bug Hunter Level 2',
    DiscordBadge.earlyDeveloper => 'Early verified bot developer',
    DiscordBadge.moderator => 'Moderator programs alumni',
  };

  String _privilegeName(DiscordPrivilege value) => switch (value) {
    DiscordPrivilege.manageServer => 'Manage server',
    DiscordPrivilege.manageChannels => 'Manage channels',
    DiscordPrivilege.manageRoles => 'Manage roles',
    DiscordPrivilege.manageEvents => 'Manage events',
    DiscordPrivilege.manageExpressions => 'Manage expressions',
    DiscordPrivilege.manageWebhooks => 'Manage webhooks',
    DiscordPrivilege.viewAuditLog => 'View audit log',
    DiscordPrivilege.manageMessages => 'Manage messages',
    DiscordPrivilege.manageThreads => 'Manage threads',
    DiscordPrivilege.manageNicknames => 'Manage nicknames',
    DiscordPrivilege.muteMembers => 'Mute members',
    DiscordPrivilege.timeoutMembers => 'Time out members',
    DiscordPrivilege.kickMembers => 'Kick members',
    DiscordPrivilege.banMembers => 'Ban members',
  };

  String _caption(DiscordGuild guild) => [
    switch (guild.role) {
      DiscordRole.owner => 'Owner',
      DiscordRole.administrator => 'Administrator',
      DiscordRole.manager => 'Manager',
      DiscordRole.member => 'Member',
    },
    if (guild.members != null) '≈${guild.members} members',
    if (guild.online != null) '≈${guild.online} online',
  ].join(' · ');

  String _setting(bool? enabled) => switch (enabled) {
    true => 'On',
    false => 'Off',
    null => 'Unavailable',
  };

  Widget _accessInfo(DiscordDirectory directory) {
    final details = _access;
    if (details == null) return _retry(directory, _DirectoryPage.access);
    final expires = details.expires.toLocal();
    final format = MaterialLocalizations.of(context);
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(details.name, style: Theme.of(context).textTheme.titleLarge),
        SelectableText('Application ID · ${details.applicationId}'),
        Text('Authorized by @${directory.username}'),
        const Divider(height: 32),
        Text('Read access', style: Theme.of(context).textTheme.titleMedium),
        const Text('Your profile, server list and memberships'),
        if (details.connections)
          const Text('Your linked accounts, including hidden ones'),
        const SizedBox(height: 16),
        Text(
          'Current access expires ${format.formatMediumDate(expires)} ${format.formatTimeOfDay(TimeOfDay.fromDateTime(expires))}',
        ),
        Text(
          widget.account.remembered
              ? 'This profile can renew access when you resume.'
              : 'Sign-in lasts for this session.',
        ),
        const SizedBox(height: 16),
        const Text(
          'To revoke access, remove this application from Authorized Apps in Discord.',
        ),
      ],
    );
  }

  Widget _retry(DiscordDirectory data, _DirectoryPage page) {
    final account = widget.account;
    if (account.busy || account.retryAt != null) return const SizedBox.shrink();
    return Center(
      child: OutlinedButton.icon(
        key: const ValueKey('discord-oauth-retry'),
        icon: const Icon(Icons.refresh),
        label: Text(
          page == _DirectoryPage.links
              ? 'Retry linked accounts'
              : 'Retry app details',
        ),
        onPressed: () {
          if (_page != page || !_visible) return;
          if (page == _DirectoryPage.links) {
            _connections(data);
          } else {
            _review(data);
          }
        },
      ),
    );
  }

  Widget _links(DiscordDirectory data) {
    final links = _accounts;
    if (links == null) return _retry(data, _DirectoryPage.links);
    if (links.isEmpty) return const Center(child: Text('No linked accounts.'));
    final query = (links, _linkQuery, _filter);
    final cached = _linkedList;
    if (cached != null && cached.query == query) return cached.view;
    final rows = _linkQuery.isEmpty && _filter == null
        ? links
        : links
              .where(
                (link) =>
                    (_linkQuery.isEmpty || link.matches(_linkQuery)) &&
                    switch (_filter) {
                      _LinkFilter.public => link.onProfile == true,
                      _LinkFilter.activity => link.showActivity == true,
                      _LinkFilter.friends => link.friendSync == true,
                      _LinkFilter.revoked => link.revoked,
                      null => true,
                    },
              )
              .toList(growable: false);
    final view = ListView.builder(
      key: const ValueKey('discord-oauth-linked-list'),
      padding: const EdgeInsets.all(16),
      itemCount: rows.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const ValueKey('discord-oauth-linked-search'),
                controller: _linkSearch,
                enableSuggestions: false,
                autocorrect: false,
                onChanged: (query) =>
                    setState(() => _linkQuery = query.trim().toLowerCase()),
                decoration: const InputDecoration(
                  labelText: 'Find an account or service',
                  prefixIcon: Icon(Icons.search),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                children: [
                  for (final filter in _LinkFilter.values)
                    if (DiscordDirectory.features.sharing ||
                        filter == _LinkFilter.public ||
                        filter == _LinkFilter.revoked)
                      FilterChip(
                        key: ValueKey('discord-oauth-filter-${filter.name}'),
                        selected: _filter == filter,
                        label: Text(switch (filter) {
                          _LinkFilter.public => 'On profile',
                          _LinkFilter.activity => 'Activity sharing',
                          _LinkFilter.friends => 'Friend sync',
                          _LinkFilter.revoked => 'Revoked',
                        }),
                        onSelected: (on) =>
                            setState(() => _filter = on ? filter : null),
                      ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '${rows.length} of ${links.length} linked accounts',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ],
          );
        }
        final link = rows[index - 1];
        if (!DiscordDirectory.features.sharing) {
          return ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(link.name),
            subtitle: Text(
              [
                link.provider,
                if (link.revoked) 'Revoked' else if (link.verified) 'Verified',
                if (link.onProfile == true) 'Visible on profile',
              ].join(' · '),
            ),
          );
        }
        return ExpansionTile(
          key: ObjectKey(link),
          tilePadding: EdgeInsets.zero,
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          leading: Icon(switch (link.onProfile) {
            true => Icons.visibility_outlined,
            false => Icons.visibility_off_outlined,
            null => Icons.help_outline,
          }),
          title: Text(link.name),
          subtitle: Text(
            [
              link.provider,
              if (link.revoked)
                'Revoked'
              else if (link.verified)
                'Verified'
              else
                'Unverified',
              switch (link.onProfile) {
                true => 'Visible on profile',
                false => 'Hidden on profile',
                null => 'Visibility unknown',
              },
            ].join(' · '),
          ),
          children: [
            if (link.revoked)
              const Text('Connection revoked.')
            else ...[
              Text('Friend sync · ${_setting(link.friendSync)}'),
              Text('Activity sharing · ${_setting(link.showActivity)}'),
            ],
            const SizedBox(height: 12),
          ],
        );
      },
    );
    _linkedList = (query: query, view: view);
    return view;
  }

  String _memberStatus(DiscordMemberStatus status) => switch (status) {
    DiscordMemberStatus.voiceGuest =>
      'Guest access is limited to the voice channel you were invited to.',
    DiscordMemberStatus.nameBlocked =>
      'AutoMod blocked your username, display name or nickname.',
    DiscordMemberStatus.tagBlocked => 'AutoMod blocked your server tag.',
    DiscordMemberStatus.muted => 'Muted in voice channels',
    DiscordMemberStatus.deafened => 'Deafened in voice channels',
    DiscordMemberStatus.onboarded => 'Onboarding complete',
    DiscordMemberStatus.onboarding => 'Finish onboarding in Discord.',
    DiscordMemberStatus.guideComplete => 'Server Guide tasks complete',
    DiscordMemberStatus.guideStarted => 'Server Guide tasks in progress',
    DiscordMemberStatus.verificationExempt => 'Exempt from server verification',
    DiscordMemberStatus.rejoined => 'You rejoined this server.',
  };

  Widget _server(DiscordGuild guild) {
    final membership = _membership;
    final timeout = membership?.timeoutUntil?.toLocal();
    final limited = timeout != null && timeout.isAfter(DateTime.now());
    final date = MaterialLocalizations.of(context).formatMediumDate;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(guild.name, style: Theme.of(context).textTheme.titleLarge),
        SelectableText(guild.id),
        Text(_caption(guild)),
        for (final banner in [
          if (guild.iconPath != null) false,
          if (guild.bannerPath != null) true,
        ])
          _Picture(
            key: ValueKey((guild, banner)),
            banner: banner,
            account: widget.account,
            owner: widget.owner,
            directory: widget.account.directory!,
            guild: guild,
            visible: () => _visible && identical(guild, _selected),
          ),
        if (guild.created case final created?)
          Text('Created · ${date(created.toLocal())}'),
        if (guild.verified) const Text('Verified server'),
        if (guild.community) const Text('Community server'),
        if (membership == null && !widget.account.busy)
          OutlinedButton(
            key: const ValueKey('discord-load-membership'),
            onPressed: widget.account.retryAt != null
                ? null
                : () {
                    final current = widget.account.directory;
                    if (current != null && current.guilds.contains(guild)) {
                      _details(current, guild);
                    }
                  },
            child: const Text('Load my membership'),
          ),
        if (membership != null) ...[
          const Divider(height: 32),
          Text('My membership', style: Theme.of(context).textTheme.titleMedium),
          Text(
            'Checked · ${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(membership.checkedAt.toLocal()))}',
          ),
          for (final banner in [
            if (membership.avatarPath != null) false,
            if (membership.bannerPath != null) true,
          ])
            _Picture(
              key: ValueKey((membership, banner)),
              banner: banner,
              account: widget.account,
              owner: widget.owner,
              directory: widget.account.directory!,
              guild: guild,
              membership: membership,
              visible: () =>
                  _visible &&
                  identical(guild, _selected) &&
                  identical(membership, _membership),
            ),
          if (membership.nickname case final nick?) Text('Nickname · $nick'),
          Text('Roles · ${membership.roleCount}'),
          if (membership.joined case final join?)
            Text('Joined · ${date(join.toLocal())}'),
          if (membership.boosting case final boost?)
            Text('Boosting since · ${date(boost.toLocal())}'),
          if (membership.pending) const Text('Membership screening pending'),
          if (limited)
            Text(
              'Communication timeout until ${date(timeout)} at ${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(timeout))}',
            ),
          for (final status in membership.status) Text(_memberStatus(status)),
        ],
        if (guild.privileges.isNotEmpty) ...[
          const Divider(height: 32),
          Text(
            'My server permissions',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (limited &&
              guild.role != DiscordRole.owner &&
              guild.role != DiscordRole.administrator)
            const Text(
              'These management permissions are suspended during the timeout.',
            )
          else
            const Text(
              'Management permissions reported by Discord. Channel rules, role order and two-factor requirements may limit access.',
            ),
          const SizedBox(height: 8),
          for (final permission in guild.privileges)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Text(_privilegeName(permission)),
            ),
        ],
        const SizedBox(height: 24),
        OutlinedButton.icon(
          icon: const Icon(Icons.open_in_new),
          onPressed: () => _open(guild),
          label: const Text('Open server in Discord'),
        ),
        const Text('Discord will use the account signed in there.'),
        if (_openFailed) const Text('Could not open Discord.'),
      ],
    );
  }
}

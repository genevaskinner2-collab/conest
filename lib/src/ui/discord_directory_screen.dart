import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_locales.dart';
import '../discord/discord_account.dart';
import '../discord/discord_directory.dart';
import '../discord/discord_oauth.dart';
import '../messenger_controller.dart';
import 'route_visibility.dart';

String _errorText(DiscordSignInError error) => switch (error) {
  DiscordSignInError.denied => 'Discord did not grant access.',
  DiscordSignInError.expired => 'Access expired. Sign in again.',
  DiscordSignInError.invalid => 'Discord returned unexpected account details.',
  DiscordSignInError.rateLimited =>
    'Discord asked us to wait. Try again later.',
  DiscordSignInError.timeout => 'Discord sign-in or refresh timed out.',
  DiscordSignInError.cancelled => 'Sign-in cancelled.',
  DiscordSignInError.offline => 'Go online to connect to Discord.',
  DiscordSignInError.unavailable =>
    'Discord is unavailable. Check your connection and application setup.',
};

class DiscordOAuthPanel extends StatefulWidget {
  const DiscordOAuthPanel({
    super.key,
    required this.controller,
    required this.review,
    required this.visible,
  });
  final MessengerController controller;
  final Future<bool> Function() review;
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

  Future<void> _connect(DiscordAccount account, Object selection) async {
    if (_reviewing ||
        !widget.visible() ||
        !identical(selection, account.selection) ||
        !account.canConnect()) {
      return;
    }
    final id = _app.text;
    final links = _includeConnections;
    setState(() => _reviewing = true);
    try {
      final consent = await widget.review();
      if (!mounted ||
          !consent ||
          _app.text != id ||
          _includeConnections != links ||
          !widget.visible() ||
          !identical(widget.controller.discord.oauth, account)) {
        return;
      }
      await account.connect(
        clientId: id,
        owner: selection,
        acceptedRisk: consent,
        includeConnections: links,
        open: (uri) async {
          if (!mounted || !widget.visible() || !account.canConnect()) {
            throw DiscordSignInError.cancelled;
          }
          await widget.controller.openExternalUrl(uri);
        },
      );
    } finally {
      if (mounted) {
        setState(() {
          _reviewing = false;
          _includeConnections = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final account = widget.controller.discord.oauth;
    final selection = account.selection;
    final directory = account.directory;
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    void disconnect() {
      if (widget.visible()) account.disconnect(selection);
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.discordClientTitle, style: theme.textTheme.titleSmall),
          if (!DiscordDirectory.available)
            const Text('Update the app to use Discord account sign-in.')
          else if (directory != null) ...[
            Text(l10n.discordSignedInAs(directory.displayName)),
            Text('@${directory.username}'),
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
                OutlinedButton(
                  key: const ValueKey('discord-oauth-sign-out'),
                  onPressed: disconnect,
                  child: const Text('Sign out locally'),
                ),
              ],
            ),
            Text(
              'To revoke the grant, remove the application in Discord’s Authorized Apps.',
              style: theme.textTheme.bodySmall,
            ),
          ] else if (account.busy) ...[
            const LinearProgressIndicator(),
            const Text('Finish sign-in in your browser and return to Conest.'),
            TextButton(onPressed: disconnect, child: Text(l10n.actionCancel)),
          ] else ...[
            const Text(
              'Sign in with Discord to view your profile, servers and membership details. This read-only connection lasts for this session. Personal messages stay in Discord.',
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
            CheckboxListTile(
              key: const ValueKey('discord-oauth-consent-links'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Also allow viewing linked accounts'),
              subtitle: const Text(
                'Optional. Includes accounts hidden from your Discord profile.',
              ),
              value: _includeConnections,
              onChanged: _reviewing
                  ? null
                  : (value) =>
                        setState(() => _includeConnections = value ?? false),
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
          if (account.error case final error?)
            Text(
              _errorText(error),
              style: TextStyle(color: theme.colorScheme.error),
            ),
        ],
      ),
    );
  }
}

class _DirectoryScreen extends StatefulWidget {
  const _DirectoryScreen(this.controller, this.account, this.owner);
  final MessengerController controller;
  final DiscordAccount account;
  final Object owner;
  @override
  State<_DirectoryScreen> createState() => _DirectoryScreenState();
}

class _DirectoryScreenState extends State<_DirectoryScreen> {
  final _query = TextEditingController();
  String _search = '';
  bool _managed = false;
  DiscordGuild? _selected;
  DiscordMembership? _membership;
  bool _showLinks = false;
  List<DiscordLinkedAccount>? _accounts;
  bool _openFailed = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  bool get _current =>
      mounted &&
      identical(widget.controller.discord.oauth, widget.account) &&
      identical(widget.account.incarnation, widget.owner) &&
      widget.account.canConnect();

  bool get _visible =>
      _current &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  void _back() {
    setState(() {
      _selected = null;
      _showLinks = false;
      _accounts = null;
      _membership = null;
      _openFailed = false;
    });
  }

  Future<void> _connections(DiscordDirectory directory) async {
    if (!_visible ||
        !identical(directory, widget.account.directory) ||
        widget.account.busy) {
      return;
    }
    setState(() {
      _showLinks = true;
      _accounts = null;
    });
    final result = await widget.account.connections(directory);
    if (_current && _showLinks && result != null) {
      setState(() => _accounts = result);
    }
  }

  Future<void> _details(DiscordDirectory directory, DiscordGuild guild) async {
    if (!_visible ||
        !identical(directory, widget.account.directory) ||
        widget.account.busy) {
      return;
    }
    setState(() {
      _selected = guild;
      _membership = null;
      _openFailed = false;
    });
    final result = await widget.account.membership(directory, guild);
    if (_current && identical(guild, _selected) && result != null) {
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
        return Scaffold(
          appBar: AppBar(title: const Text('Discord')),
          body: const Center(
            child: Text('This account is no longer available.'),
          ),
        );
      }
      final guild = _selected;
      final root = guild == null && !_showLinks;
      return PopScope(
        canPop: root,
        onPopInvokedWithResult: (popped, result) {
          if (!popped && !root) _back();
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(
              _showLinks ? 'Linked accounts' : guild?.name ?? 'Discord',
              overflow: TextOverflow.ellipsis,
            ),
            leading: root ? null : BackButton(onPressed: _back),
            actions: [
              IconButton(
                tooltip: 'Refresh',
                icon: const Icon(Icons.refresh),
                onPressed: account.busy
                    ? null
                    : () {
                        if (!_visible || !identical(data, account.directory)) {
                          return;
                        }
                        if (_showLinks) {
                          _connections(data);
                        } else if (guild == null) {
                          account.refresh(data);
                        } else {
                          _details(data, guild);
                        }
                      },
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                if (account.busy) const LinearProgressIndicator(),
                if (account.error case final error?)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(_errorText(error)),
                  ),
                Expanded(
                  child: _showLinks
                      ? _links()
                      : guild == null
                      ? _list(data)
                      : _server(guild),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  Widget _list(DiscordDirectory data) {
    final rows = data.guilds
        .where(
          (g) =>
              (!_managed || g.role != DiscordRole.member) && g.matches(_search),
        )
        .toList(growable: false);
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      itemCount: rows.isEmpty ? 2 : rows.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                data.displayName,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              SelectableText('@${data.username}  ·  ${data.userId}'),
              if (widget.account.canReadConnections)
                TextButton.icon(
                  key: const ValueKey('discord-oauth-links'),
                  onPressed: widget.account.busy
                      ? null
                      : () => _connections(data),
                  icon: const Icon(Icons.link),
                  label: const Text('View linked accounts'),
                ),
              const SizedBox(height: 14),
              TextField(
                key: const ValueKey('discord-oauth-search'),
                controller: _query,
                decoration: const InputDecoration(
                  labelText: 'Find a server by name or ID',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (s) =>
                    setState(() => _search = s.trim().toLowerCase()),
              ),
              FilterChip(
                label: const Text('Servers I manage'),
                selected: _managed,
                onSelected: (v) => setState(() => _managed = v),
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
          trailing: const Icon(Icons.chevron_right),
          onTap: widget.account.busy ? null : () => _details(data, guild),
        );
      },
    );
  }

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

  Widget _links() {
    final links = _accounts;
    if (links == null) return const SizedBox.shrink();
    if (links.isEmpty) return const Center(child: Text('No linked accounts.'));
    return ListView.builder(
      itemCount: links.length,
      itemBuilder: (context, index) {
        final link = links[index];
        return ListTile(
          leading: Icon(
            link.onProfile
                ? Icons.visibility_outlined
                : Icons.visibility_off_outlined,
          ),
          title: Text(link.name),
          subtitle: Text(
            [
              link.provider,
              if (link.revoked) 'Revoked' else if (link.verified) 'Verified',
              link.onProfile ? 'Visible on profile' : 'Hidden on profile',
            ].join(' · '),
          ),
        );
      },
    );
  }

  Widget _server(DiscordGuild guild) {
    final membership = _membership;
    final date = MaterialLocalizations.of(context).formatMediumDate;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(guild.name, style: Theme.of(context).textTheme.titleLarge),
        SelectableText(guild.id),
        Text(_caption(guild)),
        if (guild.verified) const Text('Verified server'),
        if (guild.community) const Text('Community server'),
        if (membership != null) ...[
          const Divider(height: 32),
          Text('My membership', style: Theme.of(context).textTheme.titleMedium),
          if (membership.nickname case final nick?) Text('Nickname · $nick'),
          Text('Roles · ${membership.roleCount}'),
          if (membership.joined case final join?)
            Text('Joined · ${date(join.toLocal())}'),
          if (membership.boosting case final boost?)
            Text('Boosting since · ${date(boost.toLocal())}'),
          if (membership.pending) const Text('Membership screening pending'),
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

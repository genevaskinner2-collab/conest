import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../discord/discord_client.dart';
import '../messenger_controller.dart';
import '../network_errors.dart';
import 'route_visibility.dart';

String discordChannelTitle(DcChannel channel) => switch (channel.kind) {
  DcChannelKind.dm ||
  DcChannelKind.groupDm => channel.name.isEmpty ? '?' : channel.name,
  _ => '#${channel.name}',
};

bool get _foreground =>
    WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

void openDiscordChannel(
  BuildContext context,
  MessengerController controller,
  DcChannel channel, {
  required bool Function() ownerCurrent,
  ValueNotifier<Object>? view,
}) {
  if (!context.mounted ||
      !_foreground ||
      !allContainingRoutesCurrent(context)) {
    return;
  }
  final client = controller.discord.client;
  if (client == null) return;
  final actor = client.selfId;
  final server = channel.guildId;
  bool current() =>
      context.mounted &&
      ownerCurrent() &&
      identical(controller.discord.client, client) &&
      client.signedIn &&
      actor.isNotEmpty &&
      actor == client.selfId &&
      (server == null
          ? client.dms.contains(channel)
          : client.guilds.any((g) => g.id == server) &&
                client.channelsOf(server).contains(channel));
  if (!current()) return;
  bool? admitted;
  unawaited(
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) =>
            (admitted ??=
                _foreground && allContainingRoutesCurrent(context) && current())
            ? DiscordChannelScreen(
                controller: controller,
                channel: channel,
                view: view,
              )
            : Scaffold(
                appBar: AppBar(),
                body: Center(child: Text(l10nOf(context).xmppChatGone)),
              ),
      ),
    ),
  );
}

/// Direct messages and servers; a server opens to its text channels.
class DiscordChatList extends StatefulWidget {
  const DiscordChatList({
    super.key,
    required this.controller,
    required this.client,
    this.canaryFeatures = false,
  });

  final MessengerController controller;
  final DiscordClient client;
  final bool canaryFeatures;

  @override
  State<DiscordChatList> createState() => _DiscordChatListState();
}

/// The visible list has at most one range per guild. Even with many expanded
/// servers, building the ranges never walks their channel lists.
class _Rows {
  _Rows(this.dms) : length = dms.isEmpty ? 0 : dms.length + 1;
  final List<DcChannel> dms;
  int length;
  final servers = <({int start, DcGuild guild, List<DcChannel> channels})>[];

  void add(DcGuild guild, List<DcChannel> channels) {
    if (servers.isEmpty) length++;
    servers.add((start: length, guild: guild, channels: channels));
    length += 1 + channels.length;
  }

  int serverAt(int row) {
    int lo = 0, hi = servers.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (servers[mid].start <= row) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo - 1;
  }
}

class _DiscordChatListState extends State<DiscordChatList> {
  final Set<String> _open = {};
  final _text = TextEditingController();
  String _actor = '';
  String _query = '';
  final _view = ValueNotifier(Object());
  Object get _scope => _view.value;
  Object _revision = Object();
  _Rows? _rows;
  DcGuild? _searchGuild;
  List<DcChannel>? _dms;
  List<DcGuild>? _guilds;
  final _loaded = <String, List<DcChannel>>{};

  String get _currentActor {
    final client = widget.client;
    return identical(client, widget.controller.discord.client) &&
            client.signedIn
        ? client.selfId
        : '';
  }

  @override
  void initState() {
    super.initState();
    widget.controller.discord.addListener(_changed);
    _refresh();
  }

  @override
  void didUpdateWidget(DiscordChatList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller)) {
      oldWidget.controller.discord.removeListener(_changed);
      widget.controller.discord.addListener(_changed);
    }
    if (!identical(widget.controller, oldWidget.controller) ||
        !identical(widget.client, oldWidget.client) ||
        widget.canaryFeatures != oldWidget.canaryFeatures) {
      _refresh();
    }
  }

  void _refresh() {
    _view.value = Object();
    _actor = _currentActor;
    _query = '';
    _text.clear();
    _open.clear();
    _searchGuild = null;
    _updateRows();
  }

  @override
  void dispose() {
    widget.controller.discord.removeListener(_changed);
    _view.value = Object();
    _view.dispose();
    _text.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (_actor != _currentActor) {
      setState(_refresh);
      return;
    }
    final client = widget.client;
    if (_actor.isNotEmpty &&
        (!identical(_dms, client.dms) ||
            !identical(_guilds, client.guilds) ||
            _loaded.entries.any(
              (e) => !identical(e.value, client.channelsOf(e.key)),
            ))) {
      setState(_updateRows);
    }
  }

  void _updateRows() {
    _revision = Object();
    _rows = null;
    _loaded.clear();
    if (_actor.isEmpty) {
      _dms = null;
      _guilds = null;
      return;
    }
    final client = widget.client;
    if (!identical(_guilds, client.guilds)) _searchGuild = null;
    _dms = client.dms;
    _guilds = client.guilds;
    for (final guild in client.guilds) {
      _loaded[guild.id] = client.channelsOf(guild.id);
    }
    _open.removeWhere((id) => !_loaded.containsKey(id));
    if (_query.isNotEmpty) {
      final guild = _searchGuild;
      // Focus a selected search result instead of losing it below all DMs.
      if (guild != null && client.guilds.contains(guild)) {
        _rows = _Rows(const [])..add(guild, _loaded[guild.id]!);
      } else {
        _searchGuild = null;
        unawaited(_search(_revision, _query));
      }
      return;
    }
    final rows = _Rows(client.dms);
    for (final guild in client.guilds) {
      rows.add(guild, _open.contains(guild.id) ? _loaded[guild.id]! : const []);
    }
    _rows = rows;
  }

  bool _current(Object revision) =>
      mounted &&
      identical(_revision, revision) &&
      _actor.isNotEmpty &&
      _actor == _currentActor;

  // Avoid spending a whole frame scanning up to 200 × 1,000 loaded channels.
  // A new query, list or session invalidates this local operation.
  Future<void> _search(Object turn, String query) async {
    await WidgetsBinding.instance.endOfFrame;
    if (!_current(turn)) return;
    final dms = <DcChannel>[];
    final clock = Stopwatch()..start();
    int count = 0;
    bool yieldFrame() {
      if (++count % 128 != 0 ||
          count < 4096 && clock.elapsedMicroseconds < 1800) {
        return false;
      }
      count = 0;
      return true;
    }

    for (final dm in _dms!) {
      if (discordChannelTitle(dm).toLowerCase().contains(query)) dms.add(dm);
      if (yieldFrame()) {
        await WidgetsBinding.instance.endOfFrame;
        if (!_current(turn)) return;
        clock.reset();
      }
    }
    final rows = _Rows(dms);
    final channelQuery = query.startsWith('#') ? query.substring(1) : query;
    for (final guild in _guilds!) {
      final channels = <DcChannel>[];
      for (final channel in _loaded[guild.id]!) {
        if (channel.name.toLowerCase().contains(channelQuery)) {
          channels.add(channel);
        }
        if (yieldFrame()) {
          await WidgetsBinding.instance.endOfFrame;
          if (!_current(turn)) return;
          clock.reset();
        }
      }
      if (guild.name.toLowerCase().contains(query) || channels.isNotEmpty) {
        rows.add(guild, channels);
      }
    }
    setState(() => _rows = rows);
  }

  void _filter(Object scope, String raw) {
    if (!mounted || !identical(scope, _scope) || _currentActor != _actor) {
      return;
    }
    final next = raw.trim().toLowerCase();
    if (next != _query) {
      setState(() {
        _query = next;
        _searchGuild = null;
        _updateRows();
      });
    }
  }

  bool _active(Object turn) =>
      _current(turn) && _foreground && allContainingRoutesCurrent(context);

  Future<void> _toggle(Object turn, DcGuild guild) async {
    final client = widget.client;
    if (!_active(turn) || !client.guilds.contains(guild)) return;
    final searching = _query.isNotEmpty;
    final close = searching
        ? identical(_searchGuild, guild)
        : _open.contains(guild.id);
    setState(() {
      if (searching) {
        _searchGuild = close ? null : guild;
      } else if (close) {
        _open.remove(guild.id);
      } else {
        _open.add(guild.id);
      }
      _updateRows();
    });
    if (close) return;
    final expanded = _revision;
    try {
      await client.loadChannels(guild.id);
    } catch (error) {
      if (mounted && _active(expanded) && client.guilds.contains(guild)) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(describeActionError(error))));
      }
    }
  }

  Widget _item(_Rows rows, int index, Object turn) {
    final l10n = l10nOf(context);
    final serverTitle = rows.dms.isEmpty ? 0 : rows.dms.length + 1;
    if (index == 0 || index == serverTitle) {
      final dm = index != serverTitle;
      return Padding(
        padding: EdgeInsets.fromLTRB(16, dm ? 8 : 12, 16, 4),
        child: Text(
          dm ? l10n.discordDirectMessages : l10n.discordServers,
          style: Theme.of(context).textTheme.labelLarge,
        ),
      );
    }
    final dm = index < serverTitle;
    final range = dm ? null : rows.servers[rows.serverAt(index)];
    if (range != null && index == range.start) {
      final guild = range.guild;
      return ListTile(
        key: ValueKey('discord-guild-${guild.id}'),
        leading: const CircleAvatar(child: Icon(Icons.groups_outlined)),
        title: Text(guild.name),
        trailing: Icon(
          (_query.isEmpty
                  ? _open.contains(guild.id)
                  : identical(_searchGuild, guild))
              ? Icons.expand_less
              : Icons.expand_more,
        ),
        onTap: () => _toggle(turn, guild),
      );
    }
    final channel = range == null
        ? rows.dms[index - 1]
        : range.channels[index - range.start - 1];
    return ListTile(
      key: ValueKey(
        dm ? 'discord-dm-${channel.id}' : 'discord-channel-${channel.id}',
      ),
      contentPadding: dm
          ? null
          : const EdgeInsetsDirectional.only(start: 72, end: 16),
      dense: dm ? null : true,
      leading: dm
          ? const CircleAvatar(child: Icon(Icons.person_outline))
          : null,
      title: Text(discordChannelTitle(channel)),
      onTap: () {
        if (!_active(turn)) return;
        if (range != null && !widget.client.guilds.contains(range.guild)) {
          return;
        }
        openDiscordChannel(
          context,
          widget.controller,
          channel,
          ownerCurrent: () => _current(turn),
          view: _view,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = l10nOf(context);
    final scope = _scope;
    final turn = _revision;
    final rows = _rows;
    if (_actor.isEmpty || _actor != _currentActor) {
      return const SizedBox.shrink();
    }
    final list = rows == null
        ? const Center(child: CircularProgressIndicator())
        : rows.length == 0
        ? Center(
            child: Text(
              _query.isEmpty
                  ? strings.discordNoChats
                  : strings.uiNoChatsFoundC6BD82,
            ),
          )
        : ListView.builder(
            key: ObjectKey(scope),
            itemCount: rows.length,
            itemBuilder: (_, index) => _item(rows, index, turn),
          );
    if (!widget.canaryFeatures) return list;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: TextField(
            key: const ValueKey('discord-list-search'),
            controller: _text,
            maxLength: 100,
            onChanged: (s) => _filter(scope, s),
            decoration: InputDecoration(
              counterText: '',
              hintText: strings.discordListSearch,
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: strings.uiClearSearch67300D,
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        if (_active(turn)) {
                          _text.clear();
                          _filter(scope, '');
                        }
                      },
                    ),
            ),
          ),
        ),
        Expanded(child: list),
      ],
    );
  }
}

enum _HistoryLoad { loading, failed, needsRefresh, ready }

/// One channel: it looks for news only while this screen is open, and
/// sends, edits, deletes and reacts only when the user does.
class DiscordChannelScreen extends StatefulWidget {
  const DiscordChannelScreen({
    super.key,
    required this.controller,
    required this.channel,
    this.view,
  });

  final ValueNotifier<Object>? view;

  final MessengerController controller;
  final DcChannel channel;

  @override
  State<DiscordChannelScreen> createState() => _DiscordChannelScreenState();
}

class _DiscordChannelScreenState extends State<DiscordChannelScreen> {
  final _text = TextEditingController();
  void Function()? _stopWatching;
  DcMessage? _replyTo;
  DcMessage? _editing;

  late final _service = widget.controller.discord;
  late final _owner = _service.client;
  late final _actor = _owner?.selfId;
  late final _view = widget.view;
  late final _scope = _view?.value;
  bool _retired = false;
  bool _sending = false;
  Object _draft = Object();
  _HistoryLoad _history = _HistoryLoad.loading;

  DiscordClient? get _client =>
      mounted &&
          !_retired &&
          identical(_scope, _view?.value) &&
          identical(_service.client, _owner) &&
          _owner?.signedIn == true &&
          _owner?.selfId == _actor &&
          !_owner!.wasChannelRemoved(widget.channel)
      ? _owner
      : null;

  bool get _active =>
      _client != null && _foreground && allContainingRoutesCurrent(context);

  @override
  void initState() {
    super.initState();
    _service.addListener(_changed);
    _view?.addListener(_changed);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(DiscordChannelScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller) ||
        !identical(widget.channel, oldWidget.channel) ||
        !identical(widget.view, oldWidget.view)) {
      _retire();
    }
  }

  void _reload() {
    if (!_active ||
        (_history != _HistoryLoad.failed &&
            _history != _HistoryLoad.needsRefresh)) {
      return;
    }
    setState(() => _history = _HistoryLoad.loading);
    unawaited(_load());
  }

  Future<void> _load() async {
    final client = _client;
    if (client == null) return;
    try {
      final loaded = await client.loadMessages(widget.channel.id);
      if (_client != client) return;
      if (!loaded) {
        setState(() => _history = _HistoryLoad.failed);
        return;
      }
      if (!_active) {
        setState(() => _history = _HistoryLoad.needsRefresh);
        return;
      }
      final stop = client.watch(widget.channel.id);
      if (_client != client) {
        stop();
      } else {
        _stopWatching = stop;
        setState(() => _history = _HistoryLoad.ready);
      }
    } catch (error) {
      if (_client != client) return;
      setState(() => _history = _HistoryLoad.failed);
      _toast(error);
    }
  }

  void _retire() {
    if (_retired) return;
    _retired = true;
    _stopWatching?.call();
    _stopWatching = null;
    _service.removeListener(_changed);
    _view?.removeListener(_changed);
    _replyTo = _editing = null;
  }

  @override
  void dispose() {
    _retire();
    _text.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted || _retired) return;
    if (_client != null) {
      setState(() {});
      return;
    }
    // A source view may retire while its parent is building.
    _retire();
    scheduleMicrotask(() {
      if (!mounted) return;
      _text.clear();
      setState(() {});
    });
  }

  void _toast(Object error) {
    if (!_active) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(describeActionError(error))));
  }

  bool _sameRow(DcMessage message) =>
      _client
          ?.messagesOf(widget.channel.id)
          .any(
            (m) =>
                m.id == message.id &&
                m.authorId == message.authorId &&
                m.text == message.text &&
                m.edited == message.edited,
          ) ??
      false;

  Future<void> _send() async {
    final client = _client;
    final text = _text.text.trim();
    final target = _editing ?? _replyTo;
    if (client == null ||
        text.isEmpty ||
        _sending ||
        !_active ||
        (target != null && !_sameRow(target))) {
      return;
    }
    final draft = _draft;
    setState(() => _sending = true);
    try {
      if (_editing != null) {
        await client.edit(widget.channel.id, _editing!.id, text);
      } else {
        await client.send(widget.channel.id, text, replyTo: _replyTo?.id);
      }
      if (_client != client || !identical(draft, _draft)) return;
      _replyTo = _editing = null;
      _text.clear();
    } catch (error) {
      _toast(error);
    } finally {
      if (_client == client) setState(() => _sending = false);
    }
  }

  Future<void> _menu(DcMessage message) async {
    final client = _client;
    if (client == null || !_active || !_sameRow(message)) return;
    final mine = message.authorId == client.selfId;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Wrap(
          children: [
            for (final emoji in const ['👍', '❤', '😂'])
              TextButton(
                onPressed: () => Navigator.pop(context, 'react:$emoji'),
                child: Text(emoji, style: const TextStyle(fontSize: 22)),
              ),
            ListTile(
              key: const ValueKey('discord-reply'),
              leading: const Icon(Icons.reply),
              title: Text(l10nOf(context).xmppReply),
              onTap: () => Navigator.pop(context, 'reply'),
            ),
            if (mine)
              ListTile(
                key: const ValueKey('discord-edit'),
                leading: const Icon(Icons.edit_outlined),
                title: Text(l10nOf(context).xmppEdit),
                onTap: () => Navigator.pop(context, 'edit'),
              ),
            if (mine)
              ListTile(
                key: const ValueKey('discord-delete'),
                leading: const Icon(Icons.delete_outline),
                title: Text(l10nOf(context).telegramDeleteForAll),
                onTap: () => Navigator.pop(context, 'delete'),
              ),
          ],
        ),
      ),
    );
    if (action == null || !_active || !_sameRow(message)) return;
    try {
      if (action.startsWith('react:')) {
        await client.react(
          widget.channel.id,
          message.id,
          action.substring(6),
          stillCurrent: () => _client == client && _active,
        );
      } else if (action == 'reply') {
        setState(() {
          _draft = Object();
          _replyTo = message;
          _editing = null;
        });
      } else if (action == 'edit') {
        setState(() {
          _draft = Object();
          _editing = message;
          _replyTo = null;
          _text.text = message.text;
        });
      } else if (action == 'delete') {
        await client.delete(widget.channel.id, message.id);
      }
    } catch (error) {
      _toast(error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    final client = _client;
    if (client == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l10n.xmppChatGone)),
      );
    }
    final messages = client.messagesOf(widget.channel.id).reversed.toList();
    final reloadLabel = switch (_history) {
      _HistoryLoad.failed => l10n.telegramRetryOpen,
      _HistoryLoad.needsRefresh => l10n.devicesSyncRefresh,
      _ => null,
    };
    final reload = reloadLabel == null
        ? null
        : TextButton(onPressed: _reload, child: Text(reloadLabel));
    return Scaffold(
      appBar: AppBar(title: Text(discordChannelTitle(widget.channel))),
      body: Column(
        children: [
          if (messages.isNotEmpty && reload != null) reload,
          Expanded(
            child: ListView.builder(
              reverse: true,
              itemCount: messages.length + 1,
              itemBuilder: (context, index) {
                if (messages.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(16),
                    child: Center(
                      child:
                          reload ??
                          Text(
                            _history == _HistoryLoad.loading
                                ? l10n.uiLoading33CE41
                                : l10n.uiNoMessagesYetC04921,
                          ),
                    ),
                  );
                }
                if (index == messages.length) {
                  return TextButton(
                    key: const ValueKey('discord-load-older'),
                    onPressed: () async {
                      if (!_active) return;
                      try {
                        await client.loadMessages(
                          widget.channel.id,
                          older: true,
                        );
                      } catch (error) {
                        _toast(error);
                      }
                    },
                    child: Text(l10n.discordLoadOlder),
                  );
                }
                final message = messages[index];
                final mine = message.authorId == client.selfId;
                return Align(
                  alignment: mine
                      ? AlignmentDirectional.centerEnd
                      : AlignmentDirectional.centerStart,
                  child: GestureDetector(
                    onLongPress: () => _menu(message),
                    child: Container(
                      key: ValueKey('discord-message-${message.id}'),
                      margin: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      padding: const EdgeInsets.all(10),
                      constraints: const BoxConstraints(maxWidth: 520),
                      decoration: BoxDecoration(
                        color: mine
                            ? theme.colorScheme.primaryContainer
                            : theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (!mine)
                            Text(
                              message.author,
                              style: theme.textTheme.labelSmall,
                            ),
                          if (message.text.isNotEmpty)
                            SelectableText(message.text),
                          for (final file in message.attachments)
                            TextButton(
                              onPressed: () {
                                if (!_active ||
                                    !client
                                        .messagesOf(widget.channel.id)
                                        .contains(message)) {
                                  return;
                                }
                                widget.controller.openExternalUrl(
                                  Uri.parse(file.url),
                                );
                              },
                              child: Text(file.name.isEmpty ? '…' : file.name),
                            ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (message.reactions.isNotEmpty)
                                Text(
                                  message.reactions.entries
                                      .map((e) => '${e.key} ${e.value}')
                                      .join('  '),
                                ),
                              if (message.edited)
                                Padding(
                                  padding: const EdgeInsets.only(left: 6),
                                  child: Text(
                                    l10n.xmppEdited,
                                    style: theme.textTheme.labelSmall,
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          if (_replyTo != null || _editing != null)
            ListTile(
              dense: true,
              title: Text(
                (_editing ?? _replyTo)!.text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => setState(() {
                  _draft = Object();
                  _replyTo = null;
                  _editing = null;
                  _text.clear();
                }),
              ),
            ),
          SafeArea(
            child: Row(
              children: [
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: const ValueKey('discord-composer'),
                    controller: _text,
                    onChanged: (_) => _draft = Object(),
                    minLines: 1,
                    maxLines: 5,
                    decoration: InputDecoration(
                      hintText: l10n.xmppMessageHint,
                      border: InputBorder.none,
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('discord-send'),
                  onPressed: _sending ? null : _send,
                  icon: const Icon(Icons.send),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

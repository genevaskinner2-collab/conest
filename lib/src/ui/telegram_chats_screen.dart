import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show SchedulerPhase;
import 'package:flutter/services.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';
import '../network_errors.dart';
import '../telegram/telegram_audio.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_delivery.dart';
import '../telegram/telegram_dialogs.dart';
import '../telegram/telegram_document.dart';
import '../telegram/telegram_forward.dart';
import '../telegram/telegram_list_actions.dart';
import '../telegram/telegram_profile.dart';
import '../telegram/telegram_recovery.dart';
import '../telegram/telegram_bridge.dart';
import '../telegram/telegram_members.dart';
import '../telegram/telegram_models.dart';
import '../telegram/telegram_outbox.dart';
import '../telegram/telegram_schedule.dart';
import '../telegram/telegram_search.dart';
import '../telegram/telegram_video.dart';
import 'horizontal_chip_row.dart';
import 'courier_chat.dart';
import 'message_info_dialog.dart';
import 'route_visibility.dart';
import 'file_metadata_consent.dart';
import 'telegram_album_dialog.dart';
import 'telegram_attachment.dart';
import 'telegram_comment_composer.dart';
import 'telegram_creation.dart';
import 'telegram_forward.dart';
import 'telegram_invitation.dart';
import 'telegram_photo.dart';
import 'telegram_poll_composer.dart';
import 'telegram_poll_dialog.dart';
import 'telegram_profile.dart';
import 'telegram_schedule.dart';
import 'telegram_spoiler_composer.dart';
import 'telegram_spoiler_screen.dart';
import 'telegram_video_screen.dart';
import 'telegram_voice.dart';

part 'telegram_context_screen.dart';
part 'telegram_downloads.dart';

Future<bool> _openTelegramDocument(
  MessengerController controller,
  TelegramClient client,
  TgFile file,
  String path,
  bool Function() current, {
  bool history = false,
}) async {
  if (!current()) return false;
  if (Platform.isAndroid) {
    return TelegramDocument.open(
      root: client.filesDirectory,
      path: path,
      name: file.name,
      expectedSize: file.size,
      current: current,
      grant: controller.platformBridge.openTelegramDocument,
    );
  }
  try {
    final uri = await TelegramDocument.desktopUri(
      client.filesDirectory,
      path,
      file.size,
      expectedName: history ? file.name : null,
    );
    if (uri == null || !current()) return false;
    await controller.openExternalUrl(uri);
    return true;
  } catch (_) {
    // A platform exception may include a private local path.
    return false;
  }
}

/// What to call a chat: Saved Messages by its own name.
String telegramChatTitle(BuildContext? context, TgChat chat) =>
    chat.kind == TgChatKind.saved
    ? l10nOf(context).telegramSaved
    : (chat.title.isEmpty ? '?' : chat.title);

/// A message as the chat list and replies show it.
String telegramPreview(BuildContext? context, TgMessage? message) {
  if (message == null) return l10nOf(context).uiNewChat009BF6;
  final content = message.content;
  if (content.kind == TgContentKind.deleted) {
    return l10nOf(context).telegramDeletedBySender;
  }
  if (content.poll case final poll?) return poll.question;
  if (content.text.isNotEmpty) return content.text;
  return switch (content.kind) {
    TgContentKind.text => '',
    TgContentKind.sticker => content.text,
    _ =>
      content.file?.name.isNotEmpty ?? false
          ? content.file!.name
          : l10nOf(context).xmppFile,
  };
}

/// Consume a local alert only in the session that displayed it. Expired
/// tokens never fall through to a Conest or bridged conversation.
bool openTelegramNotification(
  BuildContext context,
  MessengerController controller,
  String id, {
  bool canaryFeatures = false,
}) {
  if (!id.startsWith('tg-notice-')) return false;
  final target = controller.telegram.takeNotification(id);
  if (target != null && controller.identity?.notificationsEnabled != false) {
    openTelegramChat(
      context,
      controller,
      target.chatId,
      client: target.client,
      actor: target.client.selfUserId,
      expectedLogin: target.login,
      canaryFeatures: canaryFeatures,
    );
  }
  return true;
}

void openTelegramChat(
  BuildContext context,
  MessengerController controller,
  int chatId, {
  required TelegramClient client,
  required int actor,
  TelegramBridgeLogin? expectedLogin,
  bool canaryFeatures = false,
}) {
  bool current() =>
      actor > 0 &&
      identical(client, controller.telegram.client) &&
      (expectedLogin == null || identical(client.bridgeLogin, expectedLogin)) &&
      client.auth == TgAuth.ready &&
      client.selfUserId == actor &&
      client.chats.containsKey(chatId);
  if (!current()) return;
  unawaited(
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => current()
            ? TelegramChatScreen(
                controller: controller,
                chatId: chatId,
                canaryFeatures: canaryFeatures,
              )
            : _chatGone(context),
      ),
    ),
  );
}

Widget _chatGone(BuildContext context) => Scaffold(
  appBar: AppBar(),
  body: Center(child: Text(l10nOf(context).xmppChatGone)),
);

/// The chat list with the user's folders as tabs.
class TelegramChatList extends StatefulWidget {
  const TelegramChatList({
    super.key,
    required this.client,
    required this.open,
    this.canaryFeatures = false,
  });

  final TelegramClient client;
  final bool canaryFeatures;
  final void Function(int chatId) open;

  @override
  State<TelegramChatList> createState() => _TelegramChatListState();
}

class _TelegramChatListState extends State<TelegramChatList>
    with WidgetsBindingObserver {
  String _list = 'main';
  Object _scope = Object();
  int _actor = 0;
  TelegramBridgeLogin? _login;
  List<TgFolder> _folders = const [];
  final _positions = <String, PageStorageBucket>{};
  Widget? _body;
  bool _ticking = true;
  bool _composing = false;

  bool get _foreground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  void _select(String list) {
    _list = list;
    _scope = Object();
    _body = null;
  }

  void _syncClient({bool replaced = false}) {
    final client = widget.client;
    final actor = client.auth == TgAuth.ready ? client.selfUserId : 0;
    if (replaced || actor != _actor || !identical(_login, client.bridgeLogin)) {
      _actor = actor;
      _login = client.bridgeLogin;
      _composing = false;
      _positions.clear();
      _select('main');
    }
    if (!identical(_folders, client.folders)) {
      _folders = client.folders;
      final keys = {for (final folder in _folders) folder.key};
      bool removed(String key) =>
          key.startsWith('folder:') && !keys.contains(key);
      _positions.removeWhere((key, _) => removed(key));
      if (removed(_list)) _select('main');
    }
  }

  @override
  void initState() {
    super.initState();
    _syncClient();
    widget.client.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(TelegramChatList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.client, oldWidget.client)) {
      oldWidget.client.removeListener(_changed);
      widget.client.addListener(_changed);
      _syncClient(replaced: true);
    } else if (widget.canaryFeatures != oldWidget.canaryFeatures) {
      _select(_list);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.client.removeListener(_changed);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) setState(() {});
  }

  void _changed() {
    if (!mounted) return;
    _syncClient();
    if (_body == null || (_ticking && _foreground)) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    _syncClient();
    _ticking = TickerMode.valuesOf(context).enabled;
    // The standalone home also listens to the controller. Reuse the mounted
    // list under an opaque route, even when that parent rebuilds. The next
    // visible frame takes a fresh snapshot without losing the search field.
    if (!_ticking || !_foreground) return _body ?? const SizedBox.shrink();
    final l10n = l10nOf(context);
    final client = widget.client;
    bool canAct() =>
        mounted &&
        identical(client, widget.client) &&
        _foreground &&
        TickerMode.valuesOf(context).enabled &&
        allContainingRoutesCurrent(context);
    final retry = client.retryChats;
    final recovery = retry == null
        ? null
        : TextButton(
            key: const ValueKey('telegram-retry-list'),
            onPressed: () {
              if (canAct()) retry();
            },
            child: Text(l10n.telegramRetryList),
          );
    if (_actor <= 0) {
      return Center(child: recovery ?? Text(l10n.telegramConnecting));
    }
    final login = _login;
    if (_composing && login != null) {
      bool current() =>
          _composing && canAct() && identical(login, client.bridgeLogin);
      void leave() {
        if (current()) setState(() => _composing = false);
      }

      return _body = _TelegramPeerPicker(
        key: ObjectKey(login),
        client: client,
        current: current,
        leave: leave,
        open: (chat) {
          if (!current() || !identical(client.chats[chat.id], chat)) return;
          leave();
          widget.open(chat.id);
        },
      );
    }
    final archived = client.hasArchivedChats;
    if (!archived) _positions.remove('archive');
    final tabs = <(String, String)>[
      ('main', l10n.telegramAllChats),
      for (final folder in client.folders) (folder.key, folder.title),
      if (archived) ('archive', l10n.telegramArchive),
    ];
    if (!tabs.any((tab) => tab.$1 == _list)) {
      _select('main');
    }
    final scope = _scope;
    final list = _list;
    bool current() =>
        identical(scope, _scope) &&
        canAct() &&
        _actor == client.selfUserId &&
        identical(_login, client.bridgeLogin);
    return _body = Column(
      children: [
        ?recovery,
        if (client.connection == TelegramConnection.offline)
          Text(
            l10n.uiOfflineE01FA7,
            key: const ValueKey('telegram-list-offline'),
          )
        else if (client.connection == TelegramConnection.connecting ||
            client.connection == TelegramConnection.syncing)
          Text(l10n.telegramConnecting),
        if (tabs.length > 1)
          HorizontalChipRow(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            children: [
              for (final (key, title) in tabs)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    key: ValueKey('telegram-tab-$key'),
                    label: Text(title),
                    selected: key == _list,
                    onSelected: (_) {
                      if (current() && key != _list) {
                        setState(() => _select(key));
                      }
                    },
                  ),
                ),
            ],
          ),
        Expanded(
          child: PageStorage(
            key: ObjectKey(scope),
            bucket: _positions.putIfAbsent(list, PageStorageBucket.new),
            child: _TelegramChatRows(
              client: client,
              login: client.bridgeLogin,
              list: list,
              chats: client.chatList(list),
              search: widget.canaryFeatures,
              current: current,
              compose: () {
                if (current() && client.bridgeLogin != null) {
                  setState(() => _composing = true);
                }
              },
              open: (chat) {
                if (current() &&
                    chat.orders.containsKey(list) &&
                    identical(client.chats[chat.id], chat)) {
                  widget.open(chat.id);
                }
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// The parent sorts once per list refresh. Typing filters that snapshot only.
class _TelegramChatRows extends StatefulWidget {
  const _TelegramChatRows({
    required this.client,
    required this.login,
    required this.list,
    required this.chats,
    required this.open,
    required this.search,
    required this.current,
    required this.compose,
  });
  final TelegramClient client;
  final TelegramBridgeLogin? login;
  final String list;
  final List<TgChat> chats;
  final bool search;
  final VoidCallback compose;
  final bool Function() current;
  final void Function(TgChat chat) open;
  @override
  State<_TelegramChatRows> createState() => _TelegramChatRowsState();
}

// All chat rows have a single-line title and preview. Measure those lines
// with the active theme and text scale so a deep restore can skip directly
// to the viewport without building the preceding rows or their previews.
class _ChatRowExtent extends ListTile {
  const _ChatRowExtent()
    : super(
        title: const Text('\u00a0', maxLines: 1),
        subtitle: const Text('\u00a0', maxLines: 1),
      );
}

class _TelegramChatRowsState extends State<_TelegramChatRows> {
  late final _text = widget.search ? TextEditingController() : null;
  MaterialPageRoute<void>? _listPage;
  String _query = '';
  Object _revision = Object();
  bool _organizing = false;
  TelegramDialogFilter _filter = TelegramDialogFilter.all;

  bool _hasDraft(TgChat chat) =>
      widget.login != null &&
      identical(widget.login, widget.client.bridgeLogin) &&
      identical(widget.client.chats[chat.id], chat) &&
      widget.client.draftOf(chat.id) != null;

  Widget _filterMenu(BuildContext context, Object revision) {
    final labels = l10nOf(context);
    (String, IconData) option(TelegramDialogFilter choice) => switch (choice) {
      TelegramDialogFilter.all => (labels.telegramAllChats, Icons.filter_list),
      TelegramDialogFilter.unread => (
        labels.telegramFilterUnread,
        Icons.mark_email_unread_outlined,
      ),
      TelegramDialogFilter.direct => (
        labels.autoMediaDirect,
        Icons.person_outline,
      ),
      TelegramDialogFilter.groups => (
        labels.autoMediaGroups,
        Icons.group_outlined,
      ),
      TelegramDialogFilter.channels => (
        labels.telegramFilterChannels,
        Icons.campaign_outlined,
      ),
      TelegramDialogFilter.drafts => (
        labels.telegramFilterDrafts,
        Icons.edit_note_outlined,
      ),
      TelegramDialogFilter.mentions => (
        labels.telegramUnreadMentions,
        Icons.alternate_email,
      ),
      TelegramDialogFilter.reactions => (
        labels.telegramUnreadReactions,
        Icons.add_reaction_outlined,
      ),
    };
    final (label, icon) = option(_filter);
    final active = _filter != TelegramDialogFilter.all;
    return PopupMenuButton<TelegramDialogFilter>(
      key: const ValueKey('telegram-chat-filter'),
      tooltip: active ? label : labels.uiFilterD7DECF,
      icon: Icon(
        icon,
        color: active ? Theme.of(context).colorScheme.primary : null,
      ),
      initialValue: _filter,
      onSelected: (choice) {
        if (!mounted ||
            !identical(revision, _revision) ||
            !widget.current() ||
            choice == _filter) {
          return;
        }
        setState(() {
          _filter = choice;
          _revision = Object();
        });
      },
      itemBuilder: (context) => [
        for (final choice in TelegramDialogFilter.values)
          CheckedPopupMenuItem(
            key: ValueKey('telegram-chat-filter-${choice.name}'),
            value: choice,
            checked: choice == _filter,
            child: Text(option(choice).$1),
          ),
      ],
    );
  }

  Widget? _activity(BuildContext context, TgChat chat) {
    final count = chat.unread > 0
        ? Badge(
            label: Text('${chat.unread}'),
            backgroundColor: chat.muted
                ? Theme.of(context).disabledColor
                : null,
          )
        : chat.pinnedIn(widget.list)
        ? const Icon(Icons.push_pin_outlined, size: 18)
        : null;
    if (!chat.markedUnread &&
        chat.unreadMentions == 0 &&
        chat.unreadReactions == 0) {
      return count;
    }
    final labels = l10nOf(context);
    Widget hint(String message, IconData icon, String name) => Tooltip(
      message: message,
      child: Padding(
        padding: const EdgeInsetsDirectional.only(end: 4),
        child: Icon(icon, key: ValueKey('telegram-$name-${chat.id}'), size: 17),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (chat.unreadMentions > 0)
          hint(
            '${labels.telegramUnreadMentions} · ${chat.unreadMentions}',
            Icons.alternate_email,
            'mentions',
          ),
        if (chat.unreadReactions > 0)
          hint(
            '${labels.telegramUnreadReactions} · ${chat.unreadReactions}',
            Icons.add_reaction_outlined,
            'reactions',
          ),
        if (chat.markedUnread)
          hint(
            labels.telegramMarkUnread,
            Icons.mark_email_unread_outlined,
            'marked',
          ),
        ?count,
      ],
    );
  }

  Future<void> _organize(
    TgChat chat,
    Object revision,
    TgMessage? displayed,
  ) async {
    bool current() =>
        mounted && identical(revision, _revision) && widget.current();
    if (_organizing || !current()) return;
    final actions = TelegramListActions.prepare(
      widget.client,
      chat,
      widget.list,
      displayed: displayed,
    );
    if (actions == null) return;
    final labels = l10nOf(context);
    final listTitle =
        actions.folder?.title ??
        (widget.list == 'archive'
            ? labels.telegramArchive
            : labels.telegramAllChats);
    final restore = actions.home == 'archive';
    final canMarkRead = widget.search && actions.canMarkRead;
    final canInspect =
        widget.search &&
        chat.kind != TgChatKind.secret &&
        chat.kind != TgChatKind.other;
    var inspect = false;
    _organizing = true;
    try {
      final selection = await showModalBottomSheet<TelegramListAction>(
        context: context,
        builder: (context) => SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  key: canInspect
                      ? const ValueKey('telegram-list-details')
                      : null,
                  leading: canInspect ? const Icon(Icons.info_outline) : null,
                  title: Text(
                    telegramChatTitle(context, chat),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: canInspect
                      ? Text(labels.uiChatDetails15DAEC)
                      : null,
                  onTap: !canInspect
                      ? null
                      : () {
                          if (!context.mounted ||
                              !allContainingRoutesCurrent(context)) {
                            return;
                          }
                          inspect = true;
                          Navigator.pop(context);
                        },
                ),
                SwitchListTile(
                  key: const ValueKey('telegram-pin'),
                  secondary: const Icon(Icons.push_pin_outlined),
                  title: Text(labels.uiPinnedValue834309(listTitle)),
                  value: actions.pinned,
                  onChanged: (_) =>
                      Navigator.pop(context, TelegramListAction.togglePin),
                ),
                if (canMarkRead)
                  ListTile(
                    key: const ValueKey('telegram-list-mark-read'),
                    leading: const Icon(Icons.mark_email_read_outlined),
                    title: Text(labels.notificationMarkRead),
                    onTap: () {
                      if (context.mounted &&
                          allContainingRoutesCurrent(context)) {
                        Navigator.pop(context, TelegramListAction.markRead);
                      }
                    },
                  ),
                SwitchListTile(
                  key: const ValueKey('telegram-toggle-unread'),
                  secondary: const Icon(Icons.mark_email_unread_outlined),
                  title: Text(labels.telegramMarkUnread),
                  value: actions.markedUnread,
                  onChanged: (_) =>
                      Navigator.pop(context, TelegramListAction.toggleUnread),
                ),
                if (actions.home != null)
                  ListTile(
                    key: const ValueKey('telegram-move'),
                    leading: Icon(
                      restore
                          ? Icons.unarchive_outlined
                          : Icons.archive_outlined,
                    ),
                    title: Text(
                      restore
                          ? labels.telegramAllChats
                          : labels.telegramArchive,
                    ),
                    onTap: () =>
                        Navigator.pop(context, TelegramListAction.move),
                  ),
              ],
            ),
          ),
        ),
      );
      if (!current()) return;
      if (inspect) {
        final login = widget.login;
        if (login == null || !actions.current) return;
        final profile = TelegramProfile(widget.client, login, chat: chat);
        await _openListPage(
          (client, active) => TelegramProfileScreen(
            profile: profile,
            session: client,
            current: active,
          ),
        );
        return;
      }
      if (selection == null) return;
      var accepted = false;
      try {
        accepted = await actions.apply(selection, stillCurrent: current);
      } catch (_) {
        // Do not display TDLib error text or account details.
      }
      if (!accepted && mounted && current()) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(labels.uiUnavailable2C9C1F)));
      }
    } finally {
      _organizing = false;
    }
  }

  Future<void> _openDownloads() => _openListPage(
    (client, active) =>
        _TelegramDownloadsScreen(client: client, current: active),
  );

  /// Neither profile lookup nor download management opens a conversation.
  Future<void> _openListPage(
    Widget Function(TelegramClient client, bool Function() active) buildPage,
  ) async {
    if (!mounted || !widget.search || !widget.current() || _listPage != null) {
      return;
    }
    final client = widget.client;
    final login = widget.login;
    if (login == null || !identical(login, client.bridgeLogin)) return;
    late final MaterialPageRoute<void> route;
    bool active() =>
        mounted &&
        identical(_listPage, route) &&
        identical(widget.client, client) &&
        identical(client.bridgeLogin, login);
    route = MaterialPageRoute<void>(
      allowSnapshotting: false,
      builder: (_) => buildPage(client, active),
    );
    _listPage = route;
    try {
      await Navigator.of(context).push(route);
    } finally {
      if (identical(_listPage, route)) _listPage = null;
    }
  }

  @override
  void dispose() {
    // Login and profile changes retire this list even under an opaque route.
    // Remove only its own route, leaving any newer dialog in place.
    final route = _listPage;
    _listPage = null;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    _text?.dispose();
    super.dispose();
  }

  void _changed(String value) {
    if (!mounted) return;
    final next = value.trim().toLowerCase();
    if (next == _query) return;
    setState(() {
      _query = next;
      _revision = Object();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final revision = _revision;
    final needle = _query;
    bool matches(TgChat chat) =>
        telegramChatTitle(context, chat).toLowerCase().contains(needle);
    final unfiltered = needle.isEmpty && _filter == TelegramDialogFilter.all;
    final candidates = TelegramDialogs.filter(widget.chats, _filter, _hasDraft);
    final shown = needle.isEmpty
        ? candidates
        : candidates.where(matches).toList(growable: false);
    bool selectable(TgChat row) =>
        mounted &&
        identical(revision, _revision) &&
        (needle.isEmpty || matches(row)) &&
        (_filter == TelegramDialogFilter.all ||
            TelegramDialogs.filter([row], _filter, _hasDraft).isNotEmpty);
    final page = widget.search ? widget.client.nextChatPage(widget.list) : null;
    final next = page == null
        ? null
        : TextButton.icon(
            key: ValueKey('telegram-next-chats-${widget.list}'),
            icon: Icon(page.retry ? Icons.refresh : Icons.expand_more),
            label: Text(
              page.retry
                  ? l10n.telegramRetryList
                  : MaterialLocalizations.of(context).nextPageTooltip,
            ),
            onPressed: () {
              if (mounted &&
                  identical(revision, _revision) &&
                  widget.current()) {
                page.run();
              }
            },
          );
    final list = shown.isEmpty
        ? Center(
            child: Text(
              unfiltered ? l10n.telegramNoChats : l10n.uiNoChatsFoundC6BD82,
            ),
          )
        : ListView.builder(
            // Save just the unfiltered offset. Queries neither overwrite
            // that position nor allocate persistent storage for each edit.
            key: unfiltered
                ? const PageStorageKey('telegram-chat-offset')
                : ObjectKey(revision),
            prototypeItem: const _ChatRowExtent(),
            itemCount: shown.length + (next == null ? 0 : 1),
            itemBuilder: (context, index) {
              if (index == shown.length) return Center(child: next);
              final chat = shown[index];
              final last = chat.lastMessage;
              final preview =
                  widget.client.showsPreview(widget.login, chat, last)
                  ? telegramPreview(context, last)
                  : '';
              // Resolve only the presence of a local unsent draft when
              // returning to this list. Never render its private contents.
              final draft = _hasDraft(chat);
              return ListTile(
                key: ValueKey('telegram-chat-${chat.id}'),
                leading: CircleAvatar(
                  child: draft
                      ? Icon(
                          Icons.edit_note_outlined,
                          key: ValueKey('telegram-draft-${chat.id}'),
                          semanticLabel: l10n.chatDraftPreview(
                            l10n.uiNotSentBE2B9D,
                          ),
                        )
                      : Icon(switch (chat.kind) {
                          TgChatKind.saved => Icons.bookmark_outline,
                          TgChatKind.channel => Icons.campaign_outlined,
                          TgChatKind.group => Icons.group_outlined,
                          _ => Icons.person_outline,
                        }),
                ),
                title: Text(
                  telegramChatTitle(context, chat),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  preview,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: _activity(context, chat),
                onLongPress: () {
                  if (selectable(chat)) {
                    unawaited(
                      _organize(chat, revision, preview.isEmpty ? null : last),
                    );
                  }
                },
                onTap: () {
                  if (selectable(chat)) widget.open(chat);
                },
              );
            },
          );
    if (!widget.search) {
      return Column(
        children: [
          TextButton.icon(
            key: const ValueKey('telegram-new-chat'),
            onPressed: widget.compose,
            icon: const Icon(Icons.edit_square),
            label: Text(l10n.uiNewChat009BF6),
          ),
          Expanded(child: list),
        ],
      );
    }
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('telegram-search'),
                controller: _text,
                maxLength: maxTelegramNameChars,
                textInputAction: TextInputAction.search,
                onChanged: _changed,
                decoration: InputDecoration(
                  hintText: l10n.searchChats,
                  counterText: '',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: needle.isEmpty
                      ? null
                      : IconButton(
                          key: const ValueKey('telegram-clear-search'),
                          tooltip: l10n.uiClearSearch67300D,
                          onPressed: () {
                            if (!mounted || !identical(revision, _revision)) {
                              return;
                            }
                            _text?.clear();
                            _changed('');
                          },
                          icon: const Icon(Icons.clear),
                        ),
                ),
              ),
            ),
            _filterMenu(context, revision),
            if (widget.login != null)
              IconButton(
                key: const ValueKey('telegram-downloads'),
                tooltip: l10n.telegramDownloads,
                onPressed: _openDownloads,
                icon: Badge.count(
                  count: widget.client.activeDownloadCount,
                  isLabelVisible: widget.client.activeDownloadCount > 0,
                  child: const Icon(Icons.downloading_outlined),
                ),
              ),
            IconButton(
              key: const ValueKey('telegram-new-chat'),
              tooltip: l10n.uiNewChat009BF6,
              onPressed: widget.compose,
              icon: const Icon(Icons.edit_square),
            ),
          ],
        ),
        Expanded(child: list),
        if (shown.isEmpty) ?next,
      ],
    );
  }
}

/// One Telegram chat: messages, replies, reactions, edits, deletions, files,
/// sponsored messages in channels, and the mod actions.
class TelegramChatScreen extends StatelessWidget {
  const TelegramChatScreen({
    super.key,
    required this.controller,
    required this.chatId,
    this.canaryFeatures = false,
  });

  final MessengerController controller;
  final int chatId;
  final bool canaryFeatures;

  @override
  Widget build(BuildContext context) => _ChatSession(
    key: ValueKey((controller, chatId)),
    controller: controller,
    chatId: chatId,
    canaryFeatures: canaryFeatures,
  );
}

// A route belongs to the account that opened it. A new client must never
// inherit the previous account's chat ID, draft or read permissions.
class _ChatSession extends StatefulWidget {
  const _ChatSession({
    super.key,
    required this.controller,
    required this.chatId,
    required this.canaryFeatures,
  });

  final MessengerController controller;
  final int chatId;
  final bool canaryFeatures;

  @override
  State<_ChatSession> createState() => _TelegramChatScreenState();
}

// Returning no destination leaves the viewport alone. A destination without
// a specific message goes to the latest messages.
typedef _HistoryDestination = ({TgMessage? row});

// Keep progress snapshots of the same file highlighted, without retaining
// an evicted message, caption or file path in the route.
final class _HistoryTarget {
  _HistoryTarget(TgChat chat, TgMessage row)
    : _chat = WeakReference(chat),
      id = row.id,
      _edited = row.editedAt,
      _revision = WeakReference(row.content.revision);

  final WeakReference<TgChat> _chat;
  final int id;
  final DateTime? _edited;
  final WeakReference<Object> _revision;

  bool matches(TgChat chat, TgMessage row) =>
      identical(chat, _chat.target) &&
      row.id == id &&
      row.editedAt == _edited &&
      identical(row.content.revision, _revision.target);
}

class _TelegramChatScreenState extends State<_ChatSession>
    with WidgetsBindingObserver {
  final _text = TextEditingController();
  TgMessage? _replyTo;
  TgMessage? _editing;
  TelegramDraft? _draft;
  StreamSubscription<int>? _draftChanges;
  bool _syncingDraft = false;
  bool _busy = false;
  bool _picking = false;
  final _scroll = ScrollController();
  final _viewportKey = GlobalKey();
  final _newestKey = GlobalKey();
  late final _service = widget.controller.telegram;
  late final TelegramClient? _opened;
  late final int? _actor;
  late final TelegramBridgeLogin? _login;
  late final (TgChatKind, int)? _peer;
  bool _retired = false;
  bool _ready = false;
  bool _openedInTd = false;
  bool _openFailed = false;
  final _openingRecovery = TelegramRecovery();
  late final _olderRecovery = TelegramRecovery();
  bool Function()? _olderPage;
  bool _readingOlder = false;
  TelegramConnection? _historyConnection;
  TgChat? _openingChat;
  int _openTurn = 0;
  int? _initialUnreadAnchor;
  _HistoryTarget? _historyTarget;
  bool _scrolledWhileOpening = false;
  bool _anchorPositioned = false;
  bool _blockAutoRead = false;
  bool _requireScrollAfterHistory = false;
  TelegramEarlierHistory? _earlier;
  bool _scrollingHistory = false;
  TgMessage? _userReached;
  bool _reportedAds = false;
  bool _openingSponsor = false;
  final _sponsorViewport = GlobalKey();
  final _sponsorText = GlobalKey();
  bool _scheduled = false;
  bool _reading = false;
  int? _seen;
  TgMessage? _renderedNewest;
  TgSponsored? _sponsored;
  // Do not keep translated text alive after its source leaves the cache.
  final _translated = Expando<({DateTime? editedAt, String text})>();

  static const _quickReactions = ['👍', '❤', '😂', '😮', '😢', '🎉'];

  TelegramClient? get _client {
    final client = _opened;
    return !_retired &&
            client != null &&
            identical(client, _service.client) &&
            client.auth == TgAuth.ready &&
            identical(client.bridgeLogin, _login) &&
            client.selfUserId == _actor
        ? client
        : null;
  }

  bool _current() => mounted && _client != null;

  void _restoreDraft() {
    final client = _client;
    if (client == null) return;
    _syncingDraft = true;
    try {
      _draft = client.draftOf(widget.chatId);
      _replyTo = client.draftReply(widget.chatId);
      final text = _draft?.text ?? '';
      if (_text.text != text) {
        _text.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
    } finally {
      _syncingDraft = false;
    }
  }

  void _saveDraft({bool targetChanged = false}) {
    if (_syncingDraft || _editing != null || !_current()) return;
    final text = _text.text;
    if (!targetChanged && text == (_draft?.text ?? '')) return;
    _syncingDraft = true;
    try {
      _draft = _client!.saveDraft(
        _login!,
        widget.chatId,
        text,
        reply: _replyTo,
      );
    } finally {
      _syncingDraft = false;
    }
  }

  void _draftChanged(int chatId) {
    if (!_current() ||
        chatId != widget.chatId ||
        _syncingDraft ||
        _editing != null) {
      return;
    }
    setState(_restoreDraft);
  }

  @override
  void initState() {
    super.initState();
    final client = _service.client;
    _opened =
        client != null &&
            client.auth == TgAuth.ready &&
            client.bridgeLogin != null &&
            client.selfUserId > 0 &&
            client.chats.containsKey(widget.chatId)
        ? client
        : null;
    _actor = _opened?.selfUserId;
    _login = _opened?.bridgeLogin;
    final chat = _opened?.chats[widget.chatId];
    _peer = chat == null ? null : (chat.kind, chat.userId);
    _restoreDraft();
    _text.addListener(_saveDraft);
    _draftChanges = _opened?.draftChanges.listen(_draftChanged);
    _service.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(_scheduleVisible);
    if (_opened case final active?) unawaited(_open(active));
  }

  // Retry only the interrupted read, once, on the same visible route.
  // Never replay a send, change the draft or consume an unseen message.
  void _recoverOpening(TelegramClient client) {
    final turn = _openTurn;
    if (!_openFailed || !client.canAutoRecover || !_visible) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current() &&
          _openFailed &&
          _openTurn == turn &&
          identical(_openingChat, client.chats[widget.chatId]) &&
          client.connection == TelegramConnection.online &&
          client.canAutoRecover &&
          _service.ownsClient(client) &&
          _visible) {
        unawaited(_open(client, retry: true, automatic: true));
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _forgetOlder() {
    _olderRecovery.finish();
    _olderPage = null;
    _readingOlder = false;
  }

  void _resumeOlder(TelegramClient client, TgChat chat, bool Function() page) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          identical(_olderPage, page) &&
          page() &&
          client.connection == TelegramConnection.online) {
        unawaited(_readOlder(client, chat, automatic: true));
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  // Keep the composer available during this read. Only an explicit page
  // action can arm a single reconnect, and only for the same visible chat.
  Future<void> _readOlder(
    TelegramClient client,
    TgChat chat, {
    bool automatic = false,
  }) async {
    final samePage = client.retainOlderPage(chat);
    bool mayResume() =>
        widget.canaryFeatures &&
        chat.supportsHistoryPages &&
        client.canAutoRecover &&
        _service.ownsClient(client);
    bool current() =>
        mounted &&
        identical(client, _client) &&
        identical(_service, widget.controller.telegram) &&
        samePage() &&
        _visible &&
        (!automatic || mayResume());
    if (_busy || _readingOlder || !current()) return;
    setState(() {
      _olderPage = current;
      _readingOlder = true;
      _historyConnection = client.connection;
      _olderRecovery.finish();
      if (!automatic && widget.canaryFeatures) {
        _olderRecovery.start(
          offline: client.connection == TelegramConnection.offline,
        );
      }
      if (automatic) {
        _blockAutoRead = true;
        _requireScrollAfterHistory = true;
        _scrollingHistory = false;
        _userReached = null;
      }
    });
    var transient = false;
    try {
      await client.loadOlder(
        chat.id,
        stillCurrent: () => identical(_olderPage, current) && current(),
      );
    } catch (error) {
      // The retry button replaces diagnostics that may contain private data.
      transient = TelegramRecovery.transient(error);
    }
    if (!mounted || !identical(_olderPage, current)) return;
    if (!current()) {
      setState(_forgetOlder);
      return;
    }
    // The cursor didn't advance. Always retain a manual retry, even after
    // incomplete data, permission errors, flood limits or a failed recovery.
    setState(() => _readingOlder = false);
    if (transient && !automatic && mayResume()) {
      if (_olderRecovery.failed()) _resumeOlder(client, chat, current);
    } else {
      _olderRecovery.finish();
    }
  }

  Future<void> _open(
    TelegramClient client, {
    bool retry = false,
    bool automatic = false,
  }) async {
    if (retry) {
      if (!_current() || !_openFailed || !_visible) return;
      setState(() => _openFailed = false);
    }
    final turn = ++_openTurn;
    final original = _openingChat = client.chats[widget.chatId];
    _historyConnection = client.connection;
    _openingRecovery.start(
      offline: _historyConnection == TelegramConnection.offline,
    );
    bool active() =>
        _current() &&
        (!automatic ||
            turn == _openTurn &&
                identical(original, client.chats[widget.chatId]) &&
                client.canAutoRecover &&
                _visible);

    bool needsUnreadAnchor() {
      final chat = client.chats[widget.chatId];
      return widget.canaryFeatures &&
          chat != null &&
          chat.unread > 0 &&
          (chat.currentInboxMarker ?? 0) > 0;
    }

    final openingWithUnread = needsUnreadAnchor();
    try {
      final admitted = _openedInTd
          ? await client.loadOpeningPage(
              widget.chatId,
              stillCurrent: active,
              captureUnread: widget.canaryFeatures,
            )
          : await client.openChat(
              widget.chatId,
              stillCurrent: active,
              captureUnread: widget.canaryFeatures,
              refreshLatest: retry,
              onOpened: () => _openedInTd = true,
            );
      _openingRecovery.finish();
      if (!_current()) return;
      if (!active()) {
        setState(() => _openFailed = true);
        return;
      }
      _openingChat = null;
      final positionUnread =
          admitted &&
          widget.canaryFeatures &&
          !_scrolledWhileOpening &&
          _routeVisible;
      setState(() {
        _initialUnreadAnchor = positionUnread
            ? client.firstUnreadAnchor(widget.chatId)
            : null;
        _blockAutoRead =
            automatic || !admitted || openingWithUnread || needsUnreadAnchor();
        if (automatic) _requireScrollAfterHistory = true;
        _ready = true;
      });
      final group = client.chats[widget.chatId];
      if (group != null &&
          (group.kind == TgChatKind.group ||
              group.kind == TgChatKind.channel)) {
        unawaited(client.refreshGroupRole(group));
      }
      final ads = await client.sponsoredFor(widget.chatId);
      if (!_current() || ads.isEmpty) return;
      // A single placement follows history. Never stack sponsored rows
      // without the required number of intervening ordinary messages.
      setState(() {
        _sponsored = ads.first;
        _reportedAds = false;
      });
    } catch (error) {
      if (!_current()) return;
      if (_ready) {
        if (_visible) _toast(error);
      } else {
        setState(() => _openFailed = true);
        if (!TelegramRecovery.transient(error) || !active()) {
          _openingRecovery.finish();
        } else if (_openingRecovery.failed()) {
          _recoverOpening(client);
        }
      }
    }
  }

  @override
  void didUpdateWidget(_ChatSession oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.canaryFeatures) {
      if (_earlier?.searching == true) _earlier?.close();
      _historyTarget = null;
      if (oldWidget.canaryFeatures) _forgetOlder();
    }
  }

  @override
  void dispose() {
    unawaited(_draftChanges?.cancel());
    _earlier?.close();
    WidgetsBinding.instance.removeObserver(this);
    _service.removeListener(_changed);
    final client = _client;
    _retired = true;
    if (client != null) unawaited(client.closeChat(widget.chatId));
    _scroll.dispose();
    _text.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted || _retired) return;
    final client = _client;
    final chat = client?.chats[widget.chatId];
    if (chat == null || _peer != (chat.kind, chat.userId)) {
      // A replacement snapshot can update an existing chat. Once absent,
      // however, a later snapshot cannot inherit this route or its draft.
      _retired = true;
      unawaited(_draftChanges?.cancel());
      _draft = null;
      _replyTo = null;
      _editing = null;
      _historyTarget = null;
      _text.clear();
      _earlier?.close();
      if (client != null) unawaited(client.closeChat(widget.chatId));
    } else if (!_ready && client != null) {
      if (!identical(chat, _openingChat)) {
        _openingRecovery.finish();
      } else if (_historyConnection != client.connection) {
        _historyConnection = client.connection;
        if (_historyConnection == TelegramConnection.offline) {
          _openingRecovery.disconnected();
        } else if (_historyConnection == TelegramConnection.online &&
            _openingRecovery.connected()) {
          _recoverOpening(client);
        }
      }
    }
    final older = _olderPage;
    if (older != null) {
      if (client == null || chat == null || !older()) {
        _forgetOlder();
      } else if (_historyConnection != client.connection) {
        _historyConnection = client.connection;
        if (_historyConnection == TelegramConnection.offline) {
          _olderRecovery.disconnected();
        } else if (_historyConnection == TelegramConnection.online &&
            _olderRecovery.connected()) {
          _resumeOlder(client, chat, older);
        }
      }
    }
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleVisible();
    } else if (_olderPage != null) {
      setState(_forgetOlder);
    } else if (!_ready) {
      _openTurn++;
      _openingRecovery.finish();
    }
  }

  void _scheduleVisible() {
    if (!_ready || _scheduled || _picking || !_current()) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (_current()) {
        _anchorPositioned = true;
        _markVisible();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool get _visible => !_picking && _routeVisible;

  bool get _routeVisible {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        TickerMode.valuesOf(context).enabled &&
        allContainingRoutesCurrent(context);
  }

  bool _historyScroll(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (!widget.canaryFeatures && !_requireScrollAfterHistory) return false;
    if (!_ready &&
        (notification is ScrollStartNotification &&
                notification.dragDetails != null ||
            notification is UserScrollNotification &&
                notification.direction != ScrollDirection.idle)) {
      _scrolledWhileOpening = true;
    }
    if (!_blockAutoRead) return false;
    if (notification is UserScrollNotification) {
      _scrollingHistory = notification.direction != ScrollDirection.idle;
    } else if (notification is ScrollUpdateNotification && _scrollingHistory) {
      _userReached = notification.metrics.extentBefore == 0 && _visible
          ? _renderedNewest
          : null;
    }
    return false;
  }

  void _markVisible() {
    final client = _client;
    final reached =
        _userReached != null && identical(_userReached, _renderedNewest);
    _userReached = null;
    if (client == null || !_visible || !_scroll.hasClients) return;
    final visibleAtAnchor =
        _blockAutoRead &&
        (reached ||
            (!_requireScrollAfterHistory &&
                _initialUnreadAnchor != null &&
                client.firstUnreadAnchor(widget.chatId) ==
                    _initialUnreadAnchor)) &&
        _newestFullyVisible();
    if (_blockAutoRead && !visibleAtAnchor) return;
    final chat = widget.chatId;
    if (!client.chats.containsKey(chat)) return;
    final sponsor = _sponsored;
    if (!_reportedAds && sponsor != null && _sponsorVisible()) {
      _reportedAds = true;
      unawaited(client.sponsoredShown(chat, sponsor));
    }
    final row = _renderedNewest;
    if (_reading ||
        row == null ||
        _seen == row.id ||
        (_scroll.position.extentBefore > 0 && !visibleAtAnchor) ||
        _scroll.position.viewportDimension <= 0 ||
        !identical(client.readTarget(chat), row)) {
      return;
    }
    if (reached) {
      _blockAutoRead = false;
      _requireScrollAfterHistory = false;
    }
    _reading = true;
    unawaited(() async {
      try {
        await client.markRead(chat);
        if (_current() && _visible) _seen = row.id;
      } catch (_) {
        // Wait for a later view or client event. Never poll for a retry.
      } finally {
        _reading = false;
        if (_current() && _renderedNewest?.id != row.id) _scheduleVisible();
      }
    }());
  }

  bool _sponsorVisible() {
    final viewport = _sponsorViewport.currentContext?.findRenderObject();
    final body = _sponsorText.currentContext?.findRenderObject();
    if (viewport is! RenderBox ||
        body is! RenderBox ||
        !viewport.hasSize ||
        !body.hasSize ||
        body.size.isEmpty) {
      return false;
    }
    final bounds = viewport.localToGlobal(Offset.zero) & viewport.size;
    final text = body.localToGlobal(Offset.zero) & body.size;
    return bounds.contains(text.topLeft) &&
        bounds.contains(text.bottomRight - const Offset(0.01, 0.01));
  }

  Future<void> _openSponsored(TelegramClient client, TgSponsored ad) async {
    final chat = widget.chatId;
    bool valid() =>
        mounted &&
        identical(client, _client) &&
        identical(ad, _sponsored) &&
        client.currentSponsored(chat, ad);
    if (_openingSponsor || !valid() || !_visible || ad.url.isEmpty) return;
    _openingSponsor = true;
    try {
      await widget.controller.openExternalUrl(Uri.parse(ad.url));
      if (valid()) await client.sponsoredOpened(chat, ad);
    } catch (_) {
      if (mounted && valid() && _visible) {
        _toast(StateError(l10nOf(context).uiUnavailable2C9C1F));
      }
    } finally {
      _openingSponsor = false;
    }
  }

  bool _newestFullyVisible() {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    final row = _newestKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox ||
        row is! RenderBox ||
        !viewport.hasSize ||
        !row.hasSize) {
      return false;
    }
    final bounds = viewport.localToGlobal(Offset.zero) & viewport.size;
    final rowBounds = row.localToGlobal(Offset.zero) & row.size;
    return bounds.contains(rowBounds.topLeft) &&
        bounds.contains(rowBounds.bottomRight - const Offset(0.01, 0.01));
  }

  void _toast(Object error) {
    if (!mounted) return;
    final message = error is TelegramFilterBlocked
        ? l10nOf(context).telegramFilterBlocked
        : describeActionError(error);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _run(
    Future<void> Function() action, {
    bool Function()? stillCurrent,
  }) async {
    if (stillCurrent != null && !stillCurrent()) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (_current() && (stillCurrent?.call() ?? true)) _toast(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send({bool silent = false, DateTime? sendAt}) async {
    if (!_current() || _busy || !_visible) return;
    final client = _client!;
    final draft = _text.value;
    final text = draft.text.trim();
    final editing = _editing;
    if ((text.isEmpty && editing?.content.supportsCaption != true) ||
        client.chats[widget.chatId]?.canPost != true) {
      return;
    }
    final reply = _replyTo;
    final saved = identical(client.draftOf(widget.chatId), _draft)
        ? _draft
        : null;
    if (editing == null && saved?.submitting == true) return;
    final target = editing ?? reply;
    if (target != null && !client.hasCurrentTarget(target)) {
      _toast(StateError(l10nOf(context).telegramStaleTarget));
      return;
    }
    await _run(() async {
      if (editing != null) {
        await client.edit(
          widget.chatId,
          editing.id,
          text,
          stillCurrent: () =>
              _current() &&
              identical(_client, client) &&
              _visible &&
              identical(_editing, editing) &&
              identical(_text.value, draft) &&
              client.hasCurrentTarget(editing),
        );
      } else {
        final accepted = await client.sendText(
          widget.chatId,
          text,
          draft: saved,
          replyTo: reply?.id,
          silent: silent,
          sendAt: sendAt,
        );
        if (!accepted) {
          if (mounted && _current()) {
            _toast(StateError(l10nOf(context).telegramFilterBlocked));
          }
          return;
        }
        // The client also clears a matching draft if this route closed or
        // was reopened before the send completed.
        if (saved != null) return;
      }
      if (!_current() ||
          !identical(_text.value, draft) ||
          !identical(editing, _editing) ||
          !identical(reply, _replyTo)) {
        return;
      }
      setState(() {
        _editing = null;
        _restoreDraft();
      });
    });
  }

  List<PopupMenuEntry<VoidCallback>> _sendOptions(
    TelegramClient client,
    TgChat chat,
  ) {
    final l10n = l10nOf(context);
    final draft = _text.value;
    final reply = _replyTo;
    bool current() =>
        mounted &&
        identical(client, _client) &&
        identical(chat, client.chats[widget.chatId]) &&
        chat.canPost &&
        !_busy &&
        _editing == null &&
        identical(reply, _replyTo) &&
        identical(draft, _text.value) &&
        _visible;
    return [
      PopupMenuItem(
        value: () {
          if (current()) unawaited(_send(silent: true));
        },
        child: Text(l10n.telegramSendSilently),
      ),
      if (chat.kind != TgChatKind.secret && chat.kind != TgChatKind.other)
        PopupMenuItem(
          value: () {
            if (current()) unawaited(_schedule(current));
          },
          child: Text(l10n.telegramSchedule),
        ),
      if (reply == null && TelegramSpoilerReview.available(client, chat))
        PopupMenuItem(
          key: const ValueKey('telegram-new-spoiler'),
          value: () {
            if (!current()) return;
            final title = chat.title;
            bool available() =>
                _current() &&
                identical(_client, client) &&
                identical(client.chats[chat.id], chat) &&
                _service.ownsClient(client) &&
                chat.title == title &&
                TelegramSpoilerReview.available(client, chat);
            if (!available()) return;
            Navigator.push<void>(
              context,
              MaterialPageRoute(
                allowSnapshotting: false,
                builder: (_) => TelegramSpoilerComposer(
                  client: client,
                  chat: chat,
                  session: _service,
                  current: available,
                ),
              ),
            );
          },
          child: Text(l10n.telegramNewSpoiler),
        ),
      if (reply == null && TelegramPollReview.available(chat))
        PopupMenuItem(
          key: const ValueKey('telegram-new-poll'),
          value: () {
            if (!current()) return;
            final title = chat.title;
            bool available() =>
                _current() &&
                identical(_client, client) &&
                identical(client.chats[chat.id], chat) &&
                _service.ownsClient(client) &&
                chat.title == title &&
                TelegramPollReview.available(chat);
            if (!available()) return;
            showDialog<void>(
              context: context,
              builder: (_) => TelegramPollComposer(
                client: client,
                chat: chat,
                session: _service,
                current: available,
              ),
            );
          },
          child: Row(
            children: [
              const Icon(Icons.poll_outlined),
              const SizedBox(width: 8),
              Expanded(child: Text(l10n.uiNewPoll6D62BD)),
            ],
          ),
        ),
      if (chat.permits(TgContentKind.photo))
        PopupMenuItem(
          key: const ValueKey('telegram-send-photo'),
          value: () {
            if (current()) unawaited(_attach(type: FileType.image));
          },
          child: Row(
            children: [
              const Icon(Icons.photo_outlined),
              const SizedBox(width: 8),
              Expanded(child: Text(l10n.autoMediaPhotos)),
            ],
          ),
        ),
      if (reply == null && TelegramAlbumReview.available(client, chat))
        PopupMenuItem(
          key: const ValueKey('telegram-send-album'),
          value: () {
            if (current()) unawaited(_photoAlbum(client, chat));
          },
          child: Row(
            children: [
              const Icon(Icons.photo_library_outlined),
              const SizedBox(width: 8),
              Expanded(child: Text(l10n.telegramPhotoAlbum)),
            ],
          ),
        ),
      if (chat.permits(TgContentKind.video))
        PopupMenuItem(
          key: const ValueKey('telegram-send-video'),
          value: () {
            if (current()) unawaited(_attach(type: FileType.video));
          },
          child: Row(
            children: [
              const Icon(Icons.videocam_outlined),
              const SizedBox(width: 8),
              Expanded(child: Text('${l10n.autoMediaVideos} (MP4)')),
            ],
          ),
        ),
      if (chat.permits(TgContentKind.voice))
        PopupMenuItem(
          key: const ValueKey('telegram-record-voice'),
          value: () {
            if (current()) unawaited(_voice(client, chat, reply));
          },
          child: Row(
            children: [
              const Icon(Icons.mic_none),
              const SizedBox(width: 8),
              Expanded(child: Text(l10n.deltaRecordVoice)),
            ],
          ),
        ),
    ];
  }

  Future<void> _voice(
    TelegramClient client,
    TgChat chat,
    TgMessage? reply,
  ) async {
    final title = telegramChatTitle(context, chat);
    final original = chat.title;
    bool current() =>
        _current() &&
        identical(client, _client) &&
        identical(chat, client.chats[widget.chatId]) &&
        chat.title == original &&
        chat.permits(TgContentKind.voice) &&
        _editing == null &&
        identical(reply, _replyTo) &&
        (reply == null || client.hasCurrentTarget(reply));
    if (_busy || !_visible || !current()) return;
    await _run(() async {
      final service = widget.controller.voiceMessageService;
      TelegramDelivery? delivery;
      final accepted = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => TelegramVoiceDialog(
          service: service,
          session: _service,
          destination: title,
          current: current,
          submit: (preview, valid) async {
            delivery = await client.sendVoice(
              chat,
              preview,
              reply: reply,
              stillCurrent: valid,
            );
          },
        ),
      );
      if (!mounted || !current() || accepted != true) return;
      if (reply != null) {
        setState(() {
          _replyTo = null;
          _saveDraft(targetChanged: true);
        });
      }
      if (delivery == TelegramDelivery.pending) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10nOf(context).uiQueued6A5998)));
      }
    }, stillCurrent: current);
  }

  Future<void> _schedule(bool Function() current) async {
    final sendAt = await pickTelegramTime(context, current);
    if (sendAt != null && mounted && current()) await _send(sendAt: sendAt);
  }

  // A native chooser can cover the chat without pushing a Flutter route
  // or pausing the app. Recheck visibility as soon as it closes, even if
  // the user cancelled or the selected file is still uploading.
  Future<T> _withFilePicker<T>(Future<T> Function() choose) async {
    _picking = true;
    try {
      return await choose();
    } finally {
      _picking = false;
      _scheduleVisible();
    }
  }

  // Read only the chosen local image's metadata. Keep it out of the global
  // image cache and let TDLib own the actual file upload.
  Future<({int width, int height})?> _photoSize(String path) async {
    final labels = l10nOf(context);
    try {
      final file = File(path);
      final stat = await file.stat();
      if (!_current()) return null;
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
        throw const FormatException();
      }
      if (stat.size > 10 * 1024 * 1024) {
        if (_current() && _visible) {
          _toast(StateError(labels.uiImageIsLargerThanTheEE56C5('10')));
        }
        return null;
      }
      final data = await ui.ImmutableBuffer.fromFilePath(path);
      try {
        if (!_current()) return null;
        final image = await ui.ImageDescriptor.encoded(data);
        try {
          return (width: image.width, height: image.height);
        } finally {
          image.dispose();
        }
      } finally {
        data.dispose();
      }
    } catch (_) {
      throw StateError(labels.uiCouldNotDecodeThisImage3EAA16);
    }
  }

  Future<void> _photoAlbum(TelegramClient client, TgChat chat) async {
    final labels = l10nOf(context);
    final owner = widget.controller;
    final service = _service;
    final allowCaption = widget.canaryFeatures;
    final title = chat.title;
    final name = client.ownNameRevision;
    bool owned() =>
        mounted &&
        identical(owner, widget.controller) &&
        allowCaption == widget.canaryFeatures &&
        identical(client, _client) &&
        service.ownsClient(client) &&
        identical(chat, client.chats[chat.id]) &&
        name != null &&
        identical(name, client.ownNameRevision) &&
        title == chat.title &&
        _replyTo == null &&
        _editing == null &&
        TelegramAlbumReview.available(client, chat);
    bool active() => owned() && _visible;
    if (_busy || !active()) return;

    Future<T?> confirm<T>(Widget Function(BuildContext) dialog) async {
      if (!mounted || !active()) return null;
      final result = await showDialog<T>(
        context: context,
        builder: (_) => ListenableBuilder(
          listenable: Listenable.merge([service, client]),
          builder: (context, _) => owned()
              ? dialog(context)
              : AlertDialog(
                  title: Text(labels.uiUnavailable2C9C1F),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(labels.actionClose),
                    ),
                  ],
                ),
        ),
      );
      return active() ? result : null;
    }

    var submitted = false;
    await _run(() async {
      try {
        final picked = await _withFilePicker(
          () => FilePicker.pickFiles(
            type: FileType.image,
            allowMultiple: true,
            withData: false,
          ),
        );
        if (picked == null || !owned()) return;
        if (!active()) await WidgetsBinding.instance.endOfFrame;
        if (!active()) return;
        await withTelegramPhotoAlbum(
          controller: owner,
          selected: [
            for (final item in picked.files)
              (path: item.path ?? '', name: item.name),
          ],
          current: active,
          dimensions: _photoSize,
          consent: (file, partial) async =>
              await confirm<bool>(
                (_) =>
                    FileMetadataConsentDialog(fileName: file, partial: partial),
              ) ==
              true,
          submit: (photos) async {
            if (!active()) return;
            final review = TelegramAlbumReview.prepare(client, chat, photos);
            if (review == null) throw StateError('Album unavailable.');
            final approved = await confirm<TelegramAlbumReview>(
              (_) => TelegramAlbumDialog(
                review: review,
                allowCaption: allowCaption,
                current: owned,
              ),
            );
            if (approved == null || !active()) return;
            submitted = true;
            final outcome = await approved.sendConfirmed(stillCurrent: active);
            if (!active()) return;
            if (outcome == TelegramDelivery.invalid) {
              _toast(StateError(labels.telegramAlbumUnconfirmed));
            } else if (outcome == TelegramDelivery.failed) {
              _toast(StateError(labels.uiNotSentBE2B9D));
            }
          },
        );
      } catch (_) {
        if (active()) {
          _toast(
            StateError(
              submitted
                  ? labels.telegramAlbumUnconfirmed
                  : labels.telegramAlbumSelection,
            ),
          );
        }
      }
    }, stillCurrent: active);
  }

  Future<void> _attach({FileType type = FileType.any}) async {
    final client = _client;
    final id = widget.chatId;
    final chat = client?.chats[id];
    final kind = switch (type) {
      FileType.image => TgContentKind.photo,
      FileType.video => TgContentKind.video,
      _ => TgContentKind.document,
    };
    if (client == null ||
        chat == null ||
        !chat.permits(kind) ||
        _busy ||
        _draft?.submitting == true ||
        _editing != null ||
        !_visible) {
      return;
    }
    final reply = _replyTo;
    if (reply != null && !client.hasCurrentTarget(reply)) {
      _toast(StateError(l10nOf(context).telegramStaleTarget));
      return;
    }
    final caption = _text.text;
    // The system picker may change focus and selection without editing text.
    var changed = false;
    void trackCaption() {
      if (_text.text != caption) changed = true;
    }

    bool sameDraft() =>
        _current() &&
        identical(chat, client.chats[id]) &&
        chat.permits(kind) &&
        !changed &&
        _editing == null &&
        identical(reply, _replyTo);

    final labels = l10nOf(context);
    Future<void> pickAndSend() async {
      final text = caption.trim();
      final reviewedCaption = client.filteredEditOrCaption(chat, text);
      final FilePickerResult? picked;
      try {
        picked = await _withFilePicker(
          () => FilePicker.pickFiles(
            type: type == FileType.video ? FileType.custom : type,
            allowedExtensions: type == FileType.video
                ? const ['mp4', 'm4v']
                : null,
          ),
        );
      } catch (_) {
        throw StateError(
          labels.uiCouldNotOpenFilePicker8FF0C0(labels.uiUnavailable2C9C1F),
        );
      }
      if (!mounted || picked == null || !_current()) return;
      // A platform result can precede the app's resumed notification.
      if (!allContainingRoutesCurrent(context)) return;
      if (!sameDraft() || (reply != null && !client.hasCurrentTarget(reply))) {
        _toast(StateError(labels.uiNotSentBE2B9D));
        return;
      }
      if (client.filteredEditOrCaption(chat, text) != reviewedCaption) {
        throw TelegramFilterBlocked();
      }
      final path = picked.files.singleOrNull?.path;
      if (path == null || path.trim().isEmpty) {
        throw StateError(
          labels.uiValueLocalFilePathUnavailable217177(labels.uiFile2C3CAF),
        );
      }
      final name = picked.files.single.name;
      final saved = _draft;
      bool current() =>
          mounted &&
          sameDraft() &&
          identical(saved, client.draftOf(id)) &&
          (reply == null || client.hasCurrentTarget(reply)) &&
          allContainingRoutesCurrent(context);
      try {
        await sendTelegramAttachment(
          controller: widget.controller,
          path: path,
          name: name,
          current: current,
          confirm: (partial) async {
            if (!mounted || !current()) return false;
            return showFileMetadataConsent(context, name, partial: partial);
          },
          send: (source, generatedName) async {
            final photo = type == FileType.image
                ? await _photoSize(source)
                : null;
            if ((type == FileType.image && photo == null) || !current()) return;
            TelegramVideo? video;
            if (type == FileType.video) {
              try {
                video = await TelegramVideo.inspect(source);
              } on FormatException {
                if (current() && _visible) {
                  _toast(
                    StateError(
                      labels.uiCouldNotReadValueValue695755(
                        'MP4',
                        labels.uiUnavailable2C9C1F,
                      ),
                    ),
                  );
                }
                return;
              }
              if (!current()) return;
            }
            await client.sendFile(
              id,
              source,
              generatedName: generatedName,
              stillCurrent: current,
              draft: saved,
              photo: photo,
              video: video,
              caption: text,
              reviewedCaption: reviewedCaption,
              replyTo: reply?.id,
            );
          },
        );
      } on TelegramFilterBlocked {
        rethrow;
      } catch (error) {
        throw StateError(
          labels.uiCouldNotSendAttachmentValueEFF771(
            isTransientNetworkError(error)
                ? labels.uiServerNotReached62FED2
                : labels.uiUnavailable2C9C1F,
          ),
        );
      }
      if (saved == null && sameDraft()) setState(_restoreDraft);
    }

    _text.addListener(trackCaption);
    try {
      await _run(
        pickAndSend,
        stillCurrent: () => _visible && identical(chat, client.chats[id]),
      );
    } finally {
      _text.removeListener(trackCaption);
    }
  }

  Future<void> _export() async {
    final client = _client;
    if (client == null || !_current() || !_visible) return;
    final chat = client.chats[widget.chatId];
    if (chat == null || !chat.supportsExport) return;
    final bytes = utf8.encode(client.exportChat(widget.chatId));
    try {
      await _withFilePicker(
        () => FilePicker.saveFile(
          fileName: 'telegram-chat-${widget.chatId}.json',
          bytes: bytes,
        ),
      );
    } catch (error) {
      if (_current() &&
          _visible &&
          identical(_client, client) &&
          identical(client.chats[widget.chatId], chat)) {
        _toast(error);
      }
    }
  }

  Future<void> _showSpoilers(
    TelegramClient client,
    TgChat chat,
    TgMessage message, {
    bool editing = false,
  }) async {
    bool current() =>
        _current() &&
        identical(client, _client) &&
        _service.ownsClient(client) &&
        identical(client.chats[widget.chatId], chat) &&
        client.hasCurrentTarget(message) &&
        !message.selfDestruct &&
        !message.content.secret &&
        !message.scheduled &&
        message.content.spoilers != null &&
        (!editing || chat.supportsEdit(message));
    if (!_visible || !current()) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        allowSnapshotting: false,
        builder: (_) => TelegramSpoilerScreen(
          client: client,
          message: message,
          session: _service,
          current: current,
          editing: editing,
        ),
      ),
    );
  }

  bool _reactable(TgChat chat, TgMessage message) =>
      message.id > 0 &&
      !message.scheduled &&
      !message.selfDestruct &&
      message.content.kind != TgContentKind.deleted &&
      message.sendState == TgSendState.sent &&
      (chat.canReact || message.myReactions.isNotEmpty);

  Future<void> _chooseReaction(
    TelegramClient client,
    TgChat chat,
    TgMessage message, {
    String? quick,
    bool fromCounts = false,
  }) async {
    bool source() =>
        _current() &&
        identical(_client, client) &&
        identical(chat, client.chats[widget.chatId]) &&
        _reactable(chat, message) &&
        client.hasCurrentTarget(message) &&
        (!fromCounts ||
            widget.canaryFeatures &&
                identical(widget.controller.telegram, _service) &&
                _service.ownsClient(client) &&
                identical(
                  client.visibleMessage(chat.id, message.id)?.reactions,
                  message.reactions,
                ));
    bool current() => source() && _visible;
    if (_busy || !current()) return;
    final l10n = l10nOf(context);
    await _run(() async {
      TelegramReactionMenu? menu;
      final String? emoji;
      if (quick == null) {
        final choices = await client.reactionsFor(
          message,
          stillCurrent: current,
        );
        if (!mounted || !current() || !choices.current) return;
        if (choices.options.isEmpty) {
          throw StateError(l10n.uiUnavailable2C9C1F);
        }
        menu = choices;
        emoji = await showModalBottomSheet<String>(
          context: context,
          builder: (context) => SafeArea(
            child: ListenableBuilder(
              listenable: _service,
              builder: (context, _) {
                if (!source() || !choices.current) {
                  return ListTile(title: Text(l10n.telegramStaleTarget));
                }
                return GridView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.all(12),
                  itemCount: choices.options.length,
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 68,
                    mainAxisExtent: 58,
                  ),
                  itemBuilder: (context, index) {
                    final option = choices.options[index];
                    return IconButton(
                      key: ValueKey('telegram-option-$option'),
                      isSelected: message.myReactions.contains(option),
                      style: message.myReactions.contains(option)
                          ? IconButton.styleFrom(
                              backgroundColor: Theme.of(
                                context,
                              ).colorScheme.secondaryContainer,
                            )
                          : null,
                      icon: Text(option, style: const TextStyle(fontSize: 24)),
                      onPressed: () {
                        if (context.mounted &&
                            source() &&
                            choices.current &&
                            allContainingRoutesCurrent(context)) {
                          Navigator.pop(context, option);
                        }
                      },
                    );
                  },
                );
              },
            ),
          ),
        );
      } else {
        emoji = quick;
      }
      if (emoji == null || !current()) return;
      await client.react(
        widget.chatId,
        message.id,
        emoji,
        expected: message,
        menu: menu,
        stillCurrent: current,
      );
    }, stillCurrent: current);
  }

  Future<void> _menu(TgMessage message) async {
    final client = _client;
    if (client == null || !mounted || !_visible) return;
    final l10n = l10nOf(context);
    final text = message.content.text;
    final forward = TelegramForward.prepare(client, message);
    final chat = client.chats[widget.chatId];
    final reactable = chat != null && _reactable(chat, message);
    final reactions = chat?.canReact == true
        ? _quickReactions
        : _quickReactions.where(message.myReactions.contains);
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Wrap(
            children: [
              if (reactable)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: Wrap(
                    spacing: 4,
                    children: [
                      for (final emoji in reactions)
                        TextButton(
                          key: ValueKey('telegram-react-$emoji'),
                          onPressed: () =>
                              Navigator.pop(context, 'react:$emoji'),
                          child: Text(
                            emoji,
                            style: const TextStyle(fontSize: 22),
                          ),
                        ),
                      IconButton(
                        key: const ValueKey('telegram-more-reactions'),
                        tooltip: l10n.deltaReact,
                        onPressed: () =>
                            Navigator.pop(context, 'more-reactions'),
                        icon: const Icon(Icons.add_reaction_outlined),
                      ),
                    ],
                  ),
                ),
              if (message.outgoing &&
                  !message.scheduled &&
                  message.content.kind != TgContentKind.other &&
                  chat?.permits(message.content.kind) == true &&
                  message.sendState == TgSendState.failed)
                ListTile(
                  key: const ValueKey('telegram-retry-send'),
                  leading: const Icon(Icons.refresh),
                  title: Text(l10n.uiRetry9F5CD8),
                  onTap: () => Navigator.pop(context, 'retry'),
                ),
              ListTile(
                key: const ValueKey('telegram-reply'),
                leading: const Icon(Icons.reply),
                title: Text(l10n.xmppReply),
                onTap: () => Navigator.pop(context, 'reply'),
              ),
              if (widget.canaryFeatures && client.canChangeSavedPin(message))
                SwitchListTile(
                  key: const ValueKey('telegram-pin-saved'),
                  secondary: const Icon(Icons.push_pin_outlined),
                  title: Text(l10n.uiPinnedValue834309(l10n.telegramSaved)),
                  value: message.isPinned!,
                  onChanged: (_) => Navigator.pop(context, 'saved-pin'),
                ),
              if (forward != null)
                ListTile(
                  key: const ValueKey('telegram-forward'),
                  leading: const Icon(Icons.forward_outlined),
                  title: Text(l10n.menuForward),
                  onTap: () => Navigator.pop(context, 'forward'),
                ),
              if (text.isNotEmpty && chat?.access(message).copy == true)
                ListTile(
                  leading: const Icon(Icons.copy),
                  title: Text(l10n.xmppCopy),
                  onTap: () => Navigator.pop(context, 'copy'),
                ),
              if (text.isNotEmpty && chat?.access(message).copy == true)
                ListTile(
                  key: const ValueKey('telegram-translate'),
                  leading: const Icon(Icons.translate),
                  title: Text(l10n.telegramTranslate),
                  onTap: () => Navigator.pop(context, 'translate'),
                ),
              if (chat?.supportsEdit(message) == true)
                ListTile(
                  key: const ValueKey('telegram-edit'),
                  leading: const Icon(Icons.edit_outlined),
                  title: Text(
                    message.content.spoilers != null
                        ? l10n.telegramEditSpoiler
                        : l10n.xmppEdit,
                  ),
                  onTap: () => Navigator.pop(context, 'edit'),
                ),
              if (chat?.supportsDeletion(message, forEveryone: false) == true ||
                  widget.canaryFeatures && client.canDiscardFailed(message))
                ListTile(
                  key: const ValueKey('telegram-delete-me'),
                  leading: const Icon(Icons.delete_outline),
                  title: Text(l10n.telegramDeleteForMe),
                  onTap: () => Navigator.pop(context, 'delete-me'),
                ),
              if (chat?.supportsDeletion(message, forEveryone: true) == true)
                ListTile(
                  key: const ValueKey('telegram-delete-all'),
                  leading: const Icon(Icons.delete_forever_outlined),
                  title: Text(l10n.telegramDeleteForAll),
                  onTap: () => Navigator.pop(context, 'delete-all'),
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null || !_current() || !_visible) return;
    if (!client.hasCurrentTarget(message)) {
      _toast(StateError(l10nOf(context).telegramStaleTarget));
      return;
    }
    if (action.startsWith('react:') || action == 'more-reactions') {
      if (!reactable) return;
      await _chooseReaction(
        client,
        chat,
        message,
        quick: action == 'more-reactions' ? null : action.substring(6),
      );
      return;
    }
    switch (action) {
      case 'saved-pin':
        if (_busy) return;
        bool current() =>
            _current() &&
            widget.canaryFeatures &&
            identical(client, _client) &&
            identical(chat, client.chats[widget.chatId]) &&
            identical(_service, widget.controller.telegram) &&
            _service.ownsClient(client) &&
            _visible;
        await _run(
          () => client.changeSavedPin(message, stillCurrent: current),
          stillCurrent: current,
        );
      case 'retry':
        if (_busy) return;
        bool current() => _current() && identical(_client, client) && _visible;
        await _run(() async {
          var accepted = false;
          try {
            accepted = await client.retryFailed(message, stillCurrent: current);
          } catch (_) {
            // Provider errors can contain private data.
          }
          if (!accepted && current()) {
            _toast(StateError(l10n.uiRetryFailed7B6CA4));
          }
        }, stillCurrent: current);
      case 'reply':
        setState(() {
          if (_editing != null) {
            _editing = null;
            _restoreDraft();
          }
          _replyTo = message;
          _saveDraft(targetChanged: true);
        });
      case 'forward':
        if (forward == null || _busy) return;
        bool current() => _current() && identical(_client, client) && _visible;
        await _run(() async {
          final choice = await chooseTelegramDestination(
            context,
            forward,
            current: current,
          );
          if (choice == null || !current()) return;
          TelegramForwardState result;
          try {
            result = await forward.send(choice, stillCurrent: current);
          } catch (_) {
            result = TelegramForwardState.denied;
          }
          if (!mounted || !current()) return;
          final feedback = switch (result) {
            TelegramForwardState.stale => l10n.telegramStaleTarget,
            TelegramForwardState.denied => l10n.uiCouldNotForwardValue80193D(
              l10n.uiUnavailable2C9C1F,
            ),
            TelegramForwardState.queued => l10n.uiForwardedMessageQueuedC82DA4,
            TelegramForwardState.sent => l10n.forwardedSummary(1),
          };
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(feedback)));
        }, stillCurrent: current);
      case 'copy':
        if (!identical(client.chats[widget.chatId], chat) ||
            chat?.access(message).copy != true) {
          return;
        }
        await Clipboard.setData(ClipboardData(text: text));
      case 'translate':
        bool current() =>
            _current() &&
            identical(_client, client) &&
            _visible &&
            identical(client.chats[widget.chatId], chat) &&
            chat?.access(message).copy == true &&
            client.hasCurrentTarget(message);
        await _run(() async {
          final result = await client.translate(text);
          if (!current()) return;
          setState(() {
            _translated[message.content.revision] = (
              editedAt: message.editedAt,
              text: result,
            );
          });
        }, stillCurrent: current);
      case 'edit':
        if (_busy ||
            !identical(client.chats[widget.chatId], chat) ||
            chat?.supportsEdit(message) != true) {
          return;
        }
        if (message.content.spoilers != null) {
          await _showSpoilers(client, chat!, message, editing: true);
          return;
        }
        setState(() {
          _editing = message;
          _replyTo = null;
          _text.text = text;
        });
      case 'delete-me':
      case 'delete-all':
        if (_busy || chat == null) return;
        final everyone = action == 'delete-all';
        final discard = message.sendState == TgSendState.failed;
        final title = chat.title;
        bool current() =>
            _current() &&
            identical(client, _client) &&
            identical(chat, client.chats[widget.chatId]) &&
            chat.title == title &&
            (discard
                ? !everyone &&
                      widget.canaryFeatures &&
                      identical(_service, widget.controller.telegram) &&
                      _service.ownsClient(client) &&
                      client.canDiscardFailed(message)
                : chat.supportsDeletion(message, forEveryone: everyone) &&
                      client.hasCurrentTarget(message));
        if (!current()) return;
        final session = Listenable.merge([_service, client]);
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => ListenableBuilder(
            listenable: session,
            builder: (context, _) {
              final valid = current();
              return AlertDialog(
                title: Text(l10n.uiDeleteMessageD536CF),
                content: Text(
                  valid
                      ? telegramChatTitle(context, chat)
                      : l10n.telegramStaleTarget,
                ),
                actions: [
                  TextButton(
                    key: const ValueKey('telegram-cancel-delete'),
                    onPressed: () => Navigator.pop(context, false),
                    child: Text(l10n.actionCancel),
                  ),
                  if (valid)
                    FilledButton(
                      key: const ValueKey('telegram-confirm-delete'),
                      onPressed: () => Navigator.pop(context, true),
                      child: Text(
                        everyone
                            ? l10n.telegramDeleteForAll
                            : l10n.telegramDeleteForMe,
                      ),
                    ),
                ],
              );
            },
          ),
        );
        if (confirmed != true || _busy) return;
        bool active() => current() && _visible;
        await _run(
          () => discard
              ? client.discardFailed(message, stillCurrent: active)
              : client.delete(
                  widget.chatId,
                  message.id,
                  forEveryone: everyone,
                  stillCurrent: active,
                ),
          stillCurrent: active,
        );
    }
  }

  Future<void> _addMembers(TelegramClient client, TgChat group) async {
    bool session() =>
        mounted &&
        identical(client, _client) &&
        identical(client.chats[widget.chatId], group);
    bool active() => session() && _visible;
    if (_busy || !active()) return;
    setState(() => _busy = true);
    TelegramCreation? action;
    try {
      action = await TelegramCreation.additions(
        client,
        group,
        stillCurrent: active,
      );
    } catch (_) {
      // Provider diagnostics may contain account or contact information.
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    final creator = action;
    if (!mounted || !active()) {
      creator?.close();
      return;
    }
    if (creator == null) {
      _toast(StateError(l10nOf(context).uiUnavailable2C9C1F));
      return;
    }
    try {
      await Navigator.push<TgChat>(
        context,
        MaterialPageRoute(
          allowSnapshotting: false,
          builder: (_) => TelegramCreationScreen(
            client: client,
            creator: creator,
            current: session,
          ),
        ),
      );
    } finally {
      creator.close();
    }
  }

  Future<void> _browseMembers(TelegramClient client, TgChat source) async {
    if (!_visible || _busy || !identical(client, _client)) return;
    final members = client.memberDirectory(source);
    if (members == null) return;
    bool session() => mounted && identical(client, _client) && members.current;
    try {
      final target = await Navigator.push<TgChat>(
        context,
        MaterialPageRoute(
          allowSnapshotting: false,
          builder: (context) => ListenableBuilder(
            listenable: _service,
            builder: (context, _) {
              if (!session()) return _chatGone(context);
              bool active() {
                final state = WidgetsBinding.instance.lifecycleState;
                return context.mounted &&
                    session() &&
                    (state == null || state == AppLifecycleState.resumed) &&
                    allContainingRoutesCurrent(context);
              }

              return Scaffold(
                body: SafeArea(
                  child: _TelegramPeerPicker(
                    key: ObjectKey(members),
                    members: members,
                    client: client,
                    current: active,
                    leave: () {
                      if (active()) Navigator.pop(context);
                    },
                    open: (chat) {
                      if (active()) Navigator.pop(context, chat);
                    },
                  ),
                ),
              );
            },
          ),
        ),
      );
      if (target == null || !session()) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          !session() ||
          !_visible ||
          !identical(client.chats[target.id], target)) {
        return;
      }
      openTelegramChat(
        context,
        widget.controller,
        target.id,
        client: client,
        actor: client.selfUserId,
        expectedLogin: _login,
        canaryFeatures: widget.canaryFeatures,
      );
    } finally {
      members.close();
    }
  }

  Future<void> _jumpToDate(
    TelegramClient client,
    TgChat chat,
    bool Function() current,
  ) async {
    final login = client.bridgeLogin;
    final title = chat.title;
    bool valid() =>
        mounted &&
        current() &&
        !_busy &&
        _ready &&
        login != null &&
        identical(login, client.bridgeLogin) &&
        _service.ownsClient(client) &&
        chat.title == title &&
        TelegramMessageContext.canJumpToDate(chat);
    if (!valid()) return;
    final now = DateTime.now();
    final first = DateTime(2013);
    if (now.isBefore(first)) return;
    final last = chat.lastMessage?.date.toLocal();
    final selected = await showDatePicker(
      context: context,
      firstDate: first,
      lastDate: now,
      initialDate: last != null && !last.isBefore(first) && !last.isAfter(now)
          ? last
          : now,
      helpText: l10nOf(context).telegramJumpDate,
    );
    if (selected == null || !valid()) return;
    await _browseEarlier(client, chat, day: selected);
  }

  void _jumpToReply(
    TelegramClient client,
    TgChat chat,
    TgMessage source,
    TgMessage original,
  ) {
    // Both rows were visible when the quote was built. If either changed,
    // never turn a stale local jump into a new request for old content.
    if (mounted &&
        widget.canaryFeatures &&
        _ready &&
        !_busy &&
        _earlier == null &&
        identical(client, _client) &&
        identical(_service, widget.controller.telegram) &&
        identical(chat, client.chats[widget.chatId]) &&
        _service.ownsClient(client) &&
        _visible &&
        source.replyToId == original.id &&
        TelegramMessageContext.available(chat, source) &&
        TelegramMessageContext.available(chat, original) &&
        client.hasCurrentTarget(source) &&
        client.hasCurrentTarget(original)) {
      _moveInHistory(_HistoryTarget(chat, original));
    }
  }

  Future<void> _browseEarlier(
    TelegramClient client,
    TgChat chat, {
    bool search = false,
    TelegramHistoryFilter? filter,
    TgMessage? post,
    TgMessage? reply,
    int? unreadMarker,
    DateTime? day,
  }) async {
    bool current() =>
        mounted &&
        (!search && unreadMarker == null && day == null ||
            _service.ownsClient(client)) &&
        (!search ||
            widget.canaryFeatures &&
                identical(_service, widget.controller.telegram)) &&
        identical(client, _client) &&
        identical(chat, client.chats[widget.chatId]);
    if (!current() || !_visible || !_ready || _busy) return;
    final view = day != null
        ? TelegramMessageContext.fromDate(client, chat, day)
        : unreadMarker != null
        ? TelegramMessageContext.fromUnread(client, chat, unreadMarker)
        : reply == null
        ? null
        : TelegramMessageContext.fromReply(client, chat, reply);
    final history = reply != null || unreadMarker != null || day != null
        ? view?.history
        : post != null
        ? client.comments(chat, post)
        : search
        ? client.searchHistory(chat)
        : filter != null
        ? client.filteredHistory(chat, filter)
        : client.earlierHistory(chat);
    if (history == null) return;
    _earlier = history;
    // Returning from an old page never grants a read of incoming rows.
    _blockAutoRead = true;
    _requireScrollAfterHistory = true;
    _scrollingHistory = false;
    _userReached = null;
    try {
      final destination = await Navigator.of(context).push<_HistoryDestination>(
        MaterialPageRoute(
          allowSnapshotting: false,
          builder: (_) => view != null
              ? _MessageContextScreen(
                  view: view,
                  stillCurrent: current,
                  controller: widget.controller,
                )
              : _EarlierMessages(
                  history: history,
                  stillCurrent: current,
                  controller: widget.controller,
                ),
        ),
      );
      if (destination == null || !current() || !history.current) return;
      final row = destination.row;
      if (row == null) {
        _moveInHistory(null);
      } else if (search &&
          row.chatId == chat.id &&
          client.hasCurrentTarget(row)) {
        _moveInHistory(_HistoryTarget(chat, row));
      }
    } finally {
      if (identical(_earlier, history)) _earlier = null;
      history.onRetired = null;
      history.close();
    }
  }

  void _moveInHistory(_HistoryTarget? target) {
    if (!_scroll.hasClients) return;
    // Neither a jump nor a return to latest is the user's scroll to read.
    _userReached = null;
    _scrollingHistory = false;
    _blockAutoRead = true;
    _requireScrollAfterHistory = true;
    _scroll.jumpTo(0);
    setState(() {
      _initialUnreadAnchor = null;
      _historyTarget = target;
    });
  }

  Future<void> _stopDownload(
    TelegramClient client,
    TgChat chat,
    TgMessage message,
    TgFile transfer,
  ) async {
    bool current() =>
        mounted &&
        widget.canaryFeatures &&
        identical(_client, client) &&
        _visible &&
        identical(client.chats[widget.chatId], chat) &&
        identical(client.visibleMessage(widget.chatId, message.id), message) &&
        identical(client.files[transfer.id], transfer) &&
        message.content.file?.id == transfer.id &&
        transfer.downloading &&
        !transfer.downloaded;
    if (!current() || client.stoppingDownload(transfer.id)) return;
    try {
      // TDLib cancels by file ID. Wait for updateFile to change the display
      // on every message that references this same transfer.
      await client.cancelDownload(transfer);
    } catch (error) {
      if (current()) _toast(error);
    }
  }

  Future<void> _useAttachment(
    TelegramClient client,
    TgChat chat,
    TgMessage message,
    TgFile file, {
    bool playVideo = false,
  }) async {
    final videoViewer =
        TelegramVideoScreen.supported && message.content.isVideo;
    if (playVideo && !videoViewer) return;
    bool current() {
      // The local login proof retires before TDLib reports sign-out.
      if (!mounted ||
          !identical(client, _client) ||
          client.bridgeLogin == null ||
          !identical(chat, client.chats[widget.chatId]) ||
          !_visible) {
        return false;
      }
      final row = client.visibleMessage(chat.id, message.id);
      final attached = row?.content.file;
      return row != null &&
          chat
              .access(
                row,
                videoViewer: videoViewer,
                audioViewer: TelegramAudio.supported,
              )
              .fetch &&
          (file.path == null ||
              playVideo ||
              row.content.kind == TgContentKind.photo ||
              chat.access(row).external) &&
          row.senderId == message.senderId &&
          row.outgoing == message.outgoing &&
          row.content.kind == message.content.kind &&
          attached != null &&
          attached.id == file.id &&
          attached.id > 0 &&
          attached.path == file.path &&
          (file.path == null ||
              attached.size == file.size && attached.name == file.name) &&
          (attached.downloaded || !attached.downloading);
    }

    final path = file.path;
    if (path == null) {
      await _run(() => client.download(file), stillCurrent: current);
      return;
    }
    if (!current()) return;
    if (playVideo || message.content.kind == TgContentKind.photo) {
      bool eligible() =>
          mounted &&
          identical(client, _client) &&
          identical(chat, client.chats[widget.chatId]) &&
          !message.selfDestruct &&
          client.hasCurrentTarget(message) &&
          client.visibleMessage(chat.id, message.id)?.content.file?.path ==
              path;
      if (!eligible()) return;
      final session = Listenable.merge([_service, client]);
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          allowSnapshotting: false,
          builder: (_) => playVideo
              ? TelegramVideoScreen(
                  session: session,
                  current: () => eligible() && _service.ownsClient(client),
                  prepare: (active) => TelegramVideoScreen.prepareLocal(
                    client.filesDirectory,
                    path,
                    active,
                  ),
                  circular: message.content.kind == TgContentKind.videoNote,
                  presented: () => client.videoOpened(message),
                )
              : TelegramPhotoScreen(
                  root: client.filesDirectory,
                  path: path,
                  current: eligible,
                  session: session,
                  presented: () => client.photoOpened(message),
                ),
        ),
      );
      return;
    }
    final l10n = l10nOf(context);
    final target = client.visibleMessage(chat.id, message.id);
    if (target == null) return;
    bool canShare() =>
        current() &&
        _service.ownsClient(client) &&
        client.hasCurrentTarget(target) &&
        chat.access(target).external;
    if (!canShare() || _busy) return;
    await _run(() async {
      final opened = await _openTelegramDocument(
        widget.controller,
        client,
        file,
        path,
        canShare,
      );
      if (!opened && canShare()) {
        _toast(
          l10n.uiCouldNotOpenValueValue283326(
            l10n.xmppFile,
            l10n.uiUnavailable2C9C1F,
          ),
        );
      }
    }, stillCurrent: canShare);
  }

  Widget _content(
    TelegramClient client,
    TgChat chat,
    TgMessage message,
    ThemeData theme,
  ) {
    final l10n = l10nOf(context);
    final content = message.content;
    if (content.kind == TgContentKind.deleted) {
      return Text(
        l10n.telegramDeletedBySender,
        key: ValueKey('telegram-deleted-${message.id}'),
        style: theme.textTheme.bodyMedium?.copyWith(
          fontStyle: FontStyle.italic,
          color: theme.hintColor,
        ),
      );
    }
    if (content.poll case final poll?) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(poll.question),
          TextButton.icon(
            key: ValueKey('telegram-poll-${message.id}'),
            icon: const Icon(Icons.poll_outlined),
            label: Text(telegramPollLabel(context, poll)),
            onPressed: () {
              bool current() => _current() && _service.ownsClient(client);
              if (!current() || !_visible) return;
              final ballot = TelegramBallot.open(client, chat, message);
              if (ballot == null) return;
              showDialog<void>(
                context: context,
                builder: (_) => TelegramPollDialog(
                  ballot: ballot,
                  current: current,
                  session: _service,
                ),
              );
            },
          ),
        ],
      );
    }
    final file = content.file;
    final videoViewer = content.isVideo && TelegramVideoScreen.supported;
    final music =
        content.kind == TgContentKind.audio && TelegramAudio.supported;
    final access = file == null
        ? null
        : chat.access(message, videoViewer: videoViewer, audioViewer: music);
    final player =
        file != null &&
            file.path != null &&
            access?.fetch == true &&
            (music || content.kind == TgContentKind.voice)
        ? TelegramVoicePlayButton(
            root: client.filesDirectory,
            durationSeconds: widget.canaryFeatures ? file.durationSeconds : 0,
            music: music,
            opened: () => music
                ? client.audioListened(message)
                : client.voiceListened(message),
            key: ValueKey('telegram-play-${message.id}'),
            path: file.path!,
            service: () => widget.controller.voiceMessageService,
            current: () =>
                _current() &&
                _visible &&
                identical(chat, client.chats[widget.chatId]) &&
                client.hasCurrentTarget(message) &&
                client
                        .visibleMessage(chat.id, message.id)
                        ?.content
                        .file
                        ?.path ==
                    file.path,
          )
        : null;
    final timed = player != null && player.durationSeconds > 0;
    final transfer =
        widget.canaryFeatures &&
            file != null &&
            file.id > 0 &&
            file.downloading &&
            !file.downloaded
        ? client.files[file.id]
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (file != null)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.insert_drive_file_outlined, size: 18),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  file.name.isEmpty ? l10n.xmppFile : file.name,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              if (content.noteOpened == false)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 4),
                  child: Icon(
                    Icons.circle,
                    key: ValueKey('telegram-unheard-${message.id}'),
                    size: 7,
                    color: theme.colorScheme.primary,
                    semanticLabel: content.kind == TgContentKind.videoNote
                        ? l10n.uiPlayPreview47BB44
                        : l10n.uiPlayVoiceMessageB16684,
                  ),
                ),
              if (file.path != null && videoViewer && access?.fetch == true)
                IconButton(
                  key: ValueKey('telegram-play-video-${message.id}'),
                  visualDensity: VisualDensity.compact,
                  tooltip: l10n.uiPlayPreview47BB44,
                  icon: const Icon(Icons.play_circle_outline),
                  onPressed: () => _useAttachment(
                    client,
                    chat,
                    message,
                    file,
                    playVideo: true,
                  ),
                ),
              if (!timed && player != null) player,
              if (access?.fetch != true)
                const Icon(Icons.lock_outline, size: 16)
              else if (file.downloaded &&
                  (content.kind == TgContentKind.photo ||
                      access?.external == true))
                IconButton(
                  key: ValueKey('telegram-open-${message.id}'),
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    content.kind == TgContentKind.photo
                        ? Icons.photo_outlined
                        : Icons.open_in_new,
                    size: 18,
                  ),
                  tooltip: content.kind == TgContentKind.photo
                      ? l10n.autoMediaPhotos
                      : null,
                  onPressed: () => _useAttachment(client, chat, message, file),
                )
              else if (file.downloaded)
                const Icon(Icons.lock_outline, size: 16)
              else if (file.downloading)
                SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    value: file.size > 0
                        ? file.downloadedBytes / file.size
                        : null,
                  ),
                )
              else
                TextButton(
                  key: ValueKey('telegram-download-${message.id}'),
                  onPressed: () => _useAttachment(client, chat, message, file),
                  child: Text(l10n.telegramDownload),
                ),
            ],
          )
        else if (content.kind != TgContentKind.text &&
            content.kind != TgContentKind.sticker)
          Text(content.typeName.isEmpty ? '…' : content.typeName),
        if (timed) player,
        if (transfer != null && transfer.downloading && !transfer.downloaded)
          ListenableBuilder(
            listenable: client.downloadStops,
            builder: (context, _) => TextButton(
              key: ValueKey('telegram-stop-${message.id}'),
              onPressed: client.stoppingDownload(transfer.id)
                  ? null
                  : () => _stopDownload(client, chat, message, transfer),
              child: Text(l10n.telegramStopDownload),
            ),
          ),
        if (content.text.isNotEmpty) Text(content.text),
        if (content.spoilers != null &&
            !message.selfDestruct &&
            !message.scheduled &&
            !content.secret)
          TextButton(
            key: ValueKey('telegram-reveal-${message.id}'),
            onPressed: () => _showSpoilers(client, chat, message),
            child: Text(l10n.telegramShowSpoiler),
          ),
        if (_translated[content.revision] case final translation?
            when translation.editedAt == message.editedAt &&
                chat.access(message).copy)
          Text(
            translation.text,
            style: theme.textTheme.bodySmall?.copyWith(
              fontStyle: FontStyle.italic,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    final client = _client;
    final chat = client?.chats[widget.chatId];
    if (client == null || chat == null) {
      return _chatGone(context);
    }
    final messages = client.messagesOf(widget.chatId);
    if (!_anchorPositioned &&
        _initialUnreadAnchor != null &&
        (!_routeVisible ||
            client.firstUnreadAnchor(widget.chatId) != _initialUnreadAnchor)) {
      _initialUnreadAnchor = null;
    }
    _renderedNewest = messages.lastOrNull;
    if (allContainingRoutesCurrent(context)) {
      _scheduleVisible();
    } else {
      // A nested route need not rebuild when a root dialog closes.
      // Scope focus is a wakeup only, never evidence of visibility.
      FocusScope.of(context);
    }
    // Keep the client's oldest-first snapshot. Both history layouts use
    // newest-first indices, so translate only the rows built for the viewport.
    final anchorId = _historyTarget?.id ?? _initialUnreadAnchor;
    var anchorIndex = -1;
    if (anchorId != null) {
      final at = TelegramClient.historyIndexOf(messages, anchorId);
      if (at >= 0 && (_historyTarget?.matches(chat, messages[at]) ?? true)) {
        anchorIndex = messages.length - 1 - at;
      } else {
        _initialUnreadAnchor = null;
        _historyTarget = null;
        _userReached = null;
        _scrollingHistory = false;
      }
    }
    final target = _historyTarget;
    final center = target == null
        ? const ValueKey('telegram-unread-center')
        : const ValueKey('telegram-search-center');
    Widget messageRow(BuildContext context, int index) {
      if (index == messages.length) {
        if (!_ready) return const SizedBox(height: 8);
        final id = widget.chatId;
        if (client.historyComplete(id)) return const SizedBox(height: 8);
        // The live window evicts its oldest rows, even those hidden by
        // filters. Beyond the raw limit only the separate viewer can
        // preserve an older page.
        if (client.historyWindowFull(id)) {
          return Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                Text(
                  l10n.telegramHistoryLimit(maxTelegramMessagesPerChat),
                  textAlign: TextAlign.center,
                ),
                if (client.canBrowseEarlier(chat))
                  TextButton(
                    key: const ValueKey('telegram-earlier-open'),
                    onPressed: _busy
                        ? null
                        : () => _browseEarlier(client, chat),
                    child: Text(l10n.telegramEarlierMessages),
                  ),
              ],
            ),
          );
        }
        return TextButton(
          key: const ValueKey('telegram-load-older'),
          onPressed: _busy || _readingOlder
              ? null
              : () => unawaited(_readOlder(client, chat)),
          child: Text(
            _readingOlder
                ? l10n.uiLoadingHistory02CB12
                : _olderPage != null
                ? l10n.telegramRetryOpen
                : l10n.telegramLoadOlder,
          ),
        );
      }
      final at = messages.length - 1 - index;
      final message = messages[at];
      final mine = message.outgoing;
      final replyId = message.replyToId;
      final quoted = replyId == null
          ? null
          : client.visibleMessage(widget.chatId, replyId);
      final canJump =
          replyId != null &&
          replyId > 0 &&
          replyId < message.id &&
          TelegramMessageContext.available(chat, message) &&
          (!widget.canaryFeatures ||
              quoted == null ||
              TelegramMessageContext.available(chat, quoted));
      Widget reactionCounts() {
        // Keep each pair together and make the whole summary one tap target,
        // even in large groups with many different emoji.
        final separator = widget.canaryFeatures ? '\u00a0' : ' ';
        final text = Text(
          message.reactions.entries
              .map((e) => '${e.key}$separator${e.value}')
              .join('  '),
        );
        if (!widget.canaryFeatures || !_reactable(chat, message)) return text;
        return Builder(
          builder: (context) {
            final style = DefaultTextStyle.of(context).style;
            return Semantics(
              label: l10n.deltaReact,
              child: TextButton(
                key: ValueKey('telegram-reactions-${message.id}'),
                style: TextButton.styleFrom(
                  textStyle: style,
                  foregroundColor: style.color,
                  backgroundColor: style.color?.withValues(alpha: .1),
                  minimumSize: const Size(48, 36),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                ),
                onPressed: _busy
                    ? null
                    : () => _chooseReaction(
                        client,
                        chat,
                        message,
                        fromCounts: true,
                      ),
                child: text,
              ),
            );
          },
        );
      }

      final receipt = mine ? chat.receipt(message) : TelegramReceipt.hidden;
      final metadata = <Widget>[
        if (widget.canaryFeatures &&
            message.isPinned == true &&
            client.canChangeSavedPin(message))
          Icon(
            Icons.push_pin_outlined,
            key: ValueKey('telegram-pinned-${message.id}'),
            semanticLabel: l10n.uiPinnedValue834309(l10n.telegramSaved),
            size: 15,
          ),
        if (message.reactions.isNotEmpty) reactionCounts(),
        if (message.editedAt != null)
          Padding(
            padding: const EdgeInsets.only(left: 6),
            child: Text(l10n.xmppEdited, style: theme.textTheme.labelSmall),
          ),
        if (receipt != TelegramReceipt.hidden)
          Padding(
            padding: const EdgeInsets.only(left: 6),
            child: Tooltip(
              message: receipt == TelegramReceipt.read
                  ? l10n.deliveryRead
                  : l10n.uiSent27E770,
              child: Icon(
                receipt == TelegramReceipt.read ? Icons.done_all : Icons.done,
                key: ValueKey('telegram-receipt-${message.id}'),
                size: 15,
              ),
            ),
          ),
        if (message.sendState == TgSendState.sending)
          const Padding(
            padding: EdgeInsets.only(left: 6),
            child: Icon(Icons.schedule, size: 12),
          ),
        if (message.sendState == TgSendState.failed)
          Padding(
            padding: const EdgeInsets.only(left: 6),
            child: Icon(
              Icons.error_outline,
              size: 14,
              color: theme.colorScheme.error,
            ),
          ),
      ];
      final selectable =
          chat.access(message).copy &&
          (quoted == null || chat.access(quoted).copy);
      final body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (quoted != null || canJump)
            InkWell(
              key: ValueKey('telegram-reply-context-${message.id}'),
              onTap: !canJump
                  ? null
                  : widget.canaryFeatures && quoted != null
                  ? () => _jumpToReply(client, chat, message, quoted)
                  : () => _browseEarlier(client, chat, reply: message),
              child: Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  quoted == null
                      ? l10n.telegramOriginalMessage
                      : telegramPreview(context, quoted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: canJump
                        ? theme.colorScheme.primary
                        : theme.hintColor,
                  ),
                ),
              ),
            ),
          _content(client, chat, message, theme),
          if (chat.kind == TgChatKind.channel &&
              chat.channelMember &&
              message.replyCount >= 0 &&
              !message.selfDestruct &&
              !message.scheduled &&
              message.content.kind != TgContentKind.deleted &&
              message.sendState == TgSendState.sent)
            TextButton.icon(
              key: ValueKey('telegram-comments-${message.id}'),
              onPressed: _busy
                  ? null
                  : () => _browseEarlier(client, chat, post: message),
              icon: const Icon(Icons.forum_outlined, size: 18),
              label: Text('${l10n.telegramComments} · ${message.replyCount}'),
            ),
        ],
      );
      Widget bubble(String sender) => CourierRoomBubble(
        key: index == 0 ? _newestKey : null,
        contentKey: ValueKey((message.content.revision, selectable)),
        bubbleKey: ValueKey('telegram-message-${message.id}'),
        outgoing: mine,
        sender: sender.isEmpty ? null : sender,
        time: message.date,
        previousTime: at > 0 ? messages[at - 1].date : null,
        onMenu: message.content.kind == TgContentKind.deleted
            ? null
            : () => _menu(message),
        trailing: metadata,
        child: selectable ? body : SelectionContainer.disabled(child: body),
      );
      final row =
          mine || chat.kind == TgChatKind.private || message.senderId <= 0
          ? bubble('')
          : ValueListenableBuilder<String>(
              valueListenable: client.senderName(message.senderId),
              builder: (_, name, _) => bubble(name),
            );
      if (target == null || index != anchorIndex) return row;
      return Semantics(
        key: ValueKey('telegram-search-target-${message.id}'),
        selected: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.secondaryContainer,
            border: BorderDirectional(
              start: BorderSide(color: theme.colorScheme.primary, width: 3),
            ),
          ),
          child: row,
        ),
      );
    }

    final history = anchorIndex < 0
        ? ListView.builder(
            controller: _scroll,
            reverse: true,
            itemCount: messages.length + 1,
            itemBuilder: messageRow,
          )
        : CustomScrollView(
            controller: _scroll,
            reverse: true,
            center: center,
            anchor: target != null && anchorIndex > 0 ? 0.4 : 0,
            slivers: [
              SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) =>
                      messageRow(context, anchorIndex - 1 - index),
                  childCount: anchorIndex,
                ),
              ),
              SliverList(
                key: center,
                delegate: SliverChildBuilderDelegate(
                  (context, index) => messageRow(context, anchorIndex + index),
                  childCount: messages.length + 1 - anchorIndex,
                ),
              ),
            ],
          );
    return Scaffold(
      appBar: courierRoomHeader(
        context,
        network: switch (client.connection) {
          TelegramConnection.offline => 'Telegram · ${l10n.uiOfflineE01FA7}',
          TelegramConnection.connecting ||
          TelegramConnection.syncing => l10n.telegramConnecting,
          _ => 'Telegram',
        },
        seed: 'telegram:${widget.chatId}',
        title: telegramChatTitle(context, chat),
        actions: [
          if (target != null || anchorIndex > 0)
            IconButton(
              key: target == null
                  ? const ValueKey('telegram-unread-latest')
                  : const ValueKey('telegram-search-latest'),
              tooltip: l10n.telegramLatestMessages,
              icon: const Icon(Icons.vertical_align_bottom),
              onPressed: () {
                if (mounted &&
                    identical(target, _historyTarget) &&
                    (target != null || anchorId == _initialUnreadAnchor) &&
                    identical(client, _client) &&
                    identical(_service, widget.controller.telegram) &&
                    identical(chat, client.chats[widget.chatId]) &&
                    _service.ownsClient(client) &&
                    _visible) {
                  _moveInHistory(null);
                }
              },
            ),
          PopupMenuButton<VoidCallback>(
            key: const ValueKey('telegram-chat-menu'),
            // A rebuild can replace onSelected while the menu is open.
            // Keep each choice bound to its original owner and display.
            onSelected: (choose) => choose(),
            itemBuilder: (_) {
              final owner = widget.controller.identity;
              final bridge = _service.bridge;
              final revision = bridge.chatRevision;
              final on = bridge.chats.contains(chat.id);
              final unreadMarker = TelegramMessageContext.unreadMarker(chat);
              bool current() =>
                  mounted &&
                  identical(client, _client) &&
                  identical(owner, widget.controller.identity) &&
                  identical(_service, widget.controller.telegram) &&
                  identical(chat, client.chats[widget.chatId]) &&
                  _visible;
              return [
                if (widget.canaryFeatures &&
                    _ready &&
                    client.canSearchHistory(chat))
                  PopupMenuItem(
                    key: const ValueKey('telegram-search-history'),
                    value: () {
                      if (current()) {
                        unawaited(_browseEarlier(client, chat, search: true));
                      }
                    },
                    child: Text(l10n.uiSearchMessagesABEA65),
                  ),
                if (_ready && TelegramMessageContext.canJumpToDate(chat))
                  PopupMenuItem(
                    key: const ValueKey('telegram-jump-to-date'),
                    value: () {
                      if (current()) {
                        unawaited(_jumpToDate(client, chat, current));
                      }
                    },
                    child: Text(l10n.telegramJumpDate),
                  ),
                if (_ready && unreadMarker != null)
                  PopupMenuItem(
                    key: const ValueKey('telegram-first-unread'),
                    value: () {
                      if (current()) {
                        unawaited(
                          _browseEarlier(
                            client,
                            chat,
                            unreadMarker: unreadMarker,
                          ),
                        );
                      }
                    },
                    child: Text(l10n.telegramFirstUnread),
                  ),
                if (_ready &&
                    chat.kind != TgChatKind.secret &&
                    chat.kind != TgChatKind.other)
                  for (final filter in TelegramHistoryFilter.values)
                    if (switch (filter) {
                      TelegramHistoryFilter.pinned => true,
                      TelegramHistoryFilter.mentions => chat.unreadMentions > 0,
                      TelegramHistoryFilter.reactions =>
                        chat.unreadReactions > 0,
                    })
                      PopupMenuItem(
                        key: ValueKey('telegram-${filter.name}-list'),
                        value: () {
                          if (current()) {
                            unawaited(
                              _browseEarlier(client, chat, filter: filter),
                            );
                          }
                        },
                        child: Text(
                          switch (filter) {
                            TelegramHistoryFilter.pinned =>
                              l10n.uiPinnedValue834309(
                                telegramChatTitle(context, chat),
                              ),
                            TelegramHistoryFilter.mentions =>
                              '${l10n.telegramUnreadMentions} · ${chat.unreadMentions}',
                            TelegramHistoryFilter.reactions =>
                              '${l10n.telegramUnreadReactions} · ${chat.unreadReactions}',
                          },
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                if (chat.kind != TgChatKind.secret &&
                    chat.kind != TgChatKind.other)
                  PopupMenuItem(
                    key: const ValueKey('telegram-schedule-list'),
                    value: () {
                      if (!current() || _busy) return;
                      final schedule = TelegramSchedule(client, chat);
                      if (!schedule.current) return;
                      final canary = widget.canaryFeatures;
                      final session = _service;
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          allowSnapshotting: false,
                          builder: (_) => TelegramScheduleScreen(
                            schedule: schedule,
                            canaryFeatures: canary,
                            session: session,
                            current: () =>
                                _current() &&
                                identical(client, _client) &&
                                identical(session, _service) &&
                                session.ownsClient(client) &&
                                canary == widget.canaryFeatures,
                          ),
                        ),
                      );
                    },
                    child: Text(l10n.uiScheduledMessages98CEF4),
                  ),
                if (chat.supportsExport)
                  PopupMenuItem(
                    value: () {
                      if (current()) unawaited(_export());
                    },
                    child: Text(l10n.telegramExport),
                  ),
                if (_service.bridgeAvailable &&
                    !_service.relayReviewPending &&
                    chat.kind != TgChatKind.saved &&
                    (chat.supportsExport || on))
                  CheckedPopupMenuItem(
                    key: const ValueKey('telegram-relay-chat'),
                    value: () {
                      if (!current() ||
                          !_service.bridgeAvailable ||
                          _service.relayReviewPending ||
                          (!chat.supportsExport && !on) ||
                          !identical(bridge, _service.bridge) ||
                          !identical(revision, bridge.chatRevision) ||
                          on != bridge.chats.contains(chat.id)) {
                        return;
                      }
                      if (!bridge.setChat(chat.id, !on)) {
                        _toast(StateError('Too many relayed chats.'));
                        return;
                      }
                      _service.saveBridge();
                    },
                    checked: on,
                    child: Text(l10n.telegramRelayChat),
                  ),
                if (chat.kind == TgChatKind.group ||
                    chat.kind == TgChatKind.channel &&
                        chat.channelAdministrator)
                  PopupMenuItem(
                    key: const ValueKey('telegram-chat-members'),
                    value: () {
                      if (current()) unawaited(_browseMembers(client, chat));
                    },
                    child: Text(l10n.uiMembers1CB449),
                  ),
                if (chat.kind == TgChatKind.group &&
                    (chat.supergroupId > 0 || chat.basicGroupId > 0))
                  PopupMenuItem(
                    key: const ValueKey('telegram-add-members'),
                    value: () {
                      if (current()) unawaited(_addMembers(client, chat));
                    },
                    child: Text(l10n.uiAddMember170AD0),
                  ),
                PopupMenuItem(
                  key: const ValueKey('telegram-chat-details'),
                  value: () {
                    final login = client.bridgeLogin;
                    if (login == null || !current() || _busy) return;
                    final profile = TelegramProfile(client, login, chat: chat);
                    Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) => TelegramProfileScreen(
                          profile: profile,
                          session: _service,
                          current: () =>
                              _current() && identical(client, _client),
                        ),
                      ),
                    );
                  },
                  child: Text(l10n.uiChatDetails15DAEC),
                ),
              ];
            },
          ),
        ],
      ),
      body: Column(
        children: [
          if (_openFailed)
            TextButton(
              key: const ValueKey('telegram-retry-open'),
              onPressed: () => unawaited(_open(client, retry: true)),
              child: Text(l10n.telegramRetryOpen),
            ),
          Expanded(
            child: Padding(
              padding: courierHistoryInsets,
              child: SizedBox.expand(
                key: _viewportKey,
                child: NotificationListener<ScrollNotification>(
                  onNotification: _historyScroll,
                  child: history,
                ),
              ),
            ),
          ),
          if (_sponsored case final ad?
              when client.currentSponsored(chat.id, ad))
            ConstrainedBox(
              key: _sponsorViewport,
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .22,
              ),
              child: SingleChildScrollView(
                primary: false,
                child: Container(
                  key: ValueKey('telegram-sponsored-${ad.id}'),
                  margin: const EdgeInsets.fromLTRB(10, 2, 10, 2),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    border: Border.all(color: theme.dividerColor),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          key: _sponsorText,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${ad.recommended ? l10n.setupRecommended : l10n.telegramSponsored} · ${ad.title}',
                              style: theme.textTheme.labelSmall,
                            ),
                            Text(ad.text),
                            if (ad.disclosure.isNotEmpty)
                              Text(
                                ad.disclosure,
                                style: theme.textTheme.bodySmall,
                              ),
                          ],
                        ),
                      ),
                      if (ad.url.isNotEmpty)
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 112),
                          child: TextButton(
                            onPressed: () =>
                                unawaited(_openSponsored(client, ad)),
                            child: Text(
                              ad.buttonText.isEmpty
                                  ? l10n.telegramOpenSponsored
                                  : ad.buttonText,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          if (!chat.canPost)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(l10n.telegramChannelReadOnly),
            )
          else ...[
            if (_replyTo != null || _editing != null)
              ListTile(
                dense: true,
                title: Text(
                  client.hasCurrentTarget((_editing ?? _replyTo)!)
                      ? telegramPreview(context, _editing ?? _replyTo)
                      : l10n.telegramStaleTarget,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() {
                    if (_editing != null) {
                      _editing = null;
                      _restoreDraft();
                    } else {
                      _replyTo = null;
                      _saveDraft(targetChanged: true);
                    }
                  }),
                ),
              ),
            CourierComposer(
              controller: _text,
              onSend: _busy ? null : _send,
              fieldKey: const ValueKey('telegram-composer'),
              sendKey: const ValueKey('telegram-send'),
              leading: [
                IconButton(
                  tooltip: l10n.xmppAttach,
                  onPressed:
                      _busy ||
                          _editing != null ||
                          !chat.permits(TgContentKind.document)
                      ? null
                      : _attach,
                  icon: const Icon(Icons.attach_file),
                ),
              ],
              trailing: [
                PopupMenuButton<VoidCallback>(
                  key: const ValueKey('telegram-send-options'),
                  icon: const Icon(Icons.expand_less),
                  enabled: !_busy && _editing == null,
                  onSelected: (action) => action(),
                  itemBuilder: (_) => _sendOptions(client, chat),
                ),
              ],
              hint: _editing?.content.supportsCaption == true
                  ? l10n.uiCaptionDA5C59
                  : l10n.xmppMessageHint,
            ),
          ],
        ],
      ),
    );
  }
}

class _EarlierMessages extends StatefulWidget {
  const _EarlierMessages({
    required this.history,
    required this.stillCurrent,
    required this.controller,
  });
  final MessengerController controller;

  final TelegramEarlierHistory history;
  final bool Function() stillCurrent;

  @override
  State<_EarlierMessages> createState() => _EarlierMessagesState();
}

class _EarlierMessagesState extends State<_EarlierMessages> {
  bool _loading = false;
  bool _failed = false;
  bool _retryNewer = false;
  int _revision = 0;
  final _query = TextEditingController();
  Object _scan = Object();
  TelegramSearchFilter _filter = TelegramSearchFilter.all;
  ({List<TgMessage> rows, int total})? _matches;

  bool get _active =>
      mounted && widget.stillCurrent() && widget.history.current;

  bool _canPublish() {
    final state = WidgetsBinding.instance.lifecycleState;
    return _active &&
        (state == null || state == AppLifecycleState.resumed) &&
        TickerMode.valuesOf(context).enabled &&
        allContainingRoutesCurrent(context);
  }

  @override
  void initState() {
    super.initState();
    widget.history.onRetired = _retired;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_active) return;
      if (widget.history.searching) {
        _find();
      } else {
        unawaited(_load());
      }
    });
  }

  void _find() {
    if (!_active) return;
    final scan = _scan = Object();
    bool current() => _active && identical(scan, _scan);
    setState(() => _matches = null);
    unawaited(
      widget.history
          .search(_query.text, filter: _filter, stillCurrent: current)
          .then((value) {
            if (current()) setState(() => _matches = value);
          }),
    );
  }

  void _retired() {
    _scan = Object();
    _matches = null;
    void clear() {
      if (!mounted) return;
      _query.clear();
      setState(() {});
    }

    // The underlying chat can retire while its parent is rebuilding.
    if (WidgetsBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => clear());
    } else {
      clear();
    }
  }

  void _openResult(TgMessage row, Object scan) {
    if (!_loading &&
        identical(scan, _scan) &&
        _canPublish() &&
        widget.history.client.hasCurrentTarget(row)) {
      Navigator.of(context).pop<_HistoryDestination>((row: row));
    }
  }

  Future<void> _showContext(TgMessage row) async {
    if (_loading || !_canPublish()) return;
    final view = TelegramMessageContext.fromPage(widget.history, row);
    if (view == null) return;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          allowSnapshotting: false,
          builder: (_) => _MessageContextScreen(
            view: view,
            stillCurrent: () => _active,
            controller: widget.controller,
          ),
        ),
      );
    } finally {
      view.close();
    }
  }

  Future<void> _load({bool newer = false}) async {
    final page = widget.history;
    if (_loading || !_active || !(newer ? page.canGoNewer : page.canContinue)) {
      return;
    }
    setState(() => _loading = true);
    final loaded = await page.load(stillCurrent: _canPublish, newer: newer);
    if (!_active) return;
    setState(() {
      _loading = false;
      _failed = !loaded;
      _retryNewer = newer;
      if (loaded && (newer || page.canContinue || page.filter != null)) {
        _revision++;
      }
    });
    if (loaded && page.searching) _find();
  }

  @override
  void dispose() {
    _query.dispose();
    widget.history.onRetired = null;
    widget.history.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    if (!_active) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l10n.uiUnavailable2C9C1F)),
      );
    }
    final page = widget.history;
    final matches = _matches;
    final scan = _scan;
    final revision = _revision;
    void move({bool newer = false}) {
      if (identical(scan, _scan) && revision == _revision && _canPublish()) {
        unawaited(_load(newer: newer));
      }
    }

    String label(TelegramSearchFilter filter) => switch (filter) {
      TelegramSearchFilter.all => l10n.contentRoutingEverything,
      TelegramSearchFilter.mine => l10n.uiYou905CB3,
      TelegramSearchFilter.photos => l10n.autoMediaPhotos,
      TelegramSearchFilter.videos => l10n.autoMediaVideos,
      TelegramSearchFilter.files => l10n.autoMediaFiles,
      TelegramSearchFilter.voice => l10n.autoMediaVoice,
      TelegramSearchFilter.music => l10n.autoMediaMusic,
    };
    final rows = page.searching
        ? matches?.rows ?? const <TgMessage>[]
        : page.visibleRows;
    return Scaffold(
      appBar: AppBar(
        title: Text(switch (page.filter) {
          TelegramHistoryFilter.pinned => l10n.uiPinnedValue834309(
            telegramChatTitle(context, page.chat),
          ),
          TelegramHistoryFilter.mentions => l10n.telegramUnreadMentions,
          TelegramHistoryFilter.reactions => l10n.telegramUnreadReactions,
          null when page.comments => l10n.telegramComments,
          null =>
            page.searching && !page.showingOlderResults
                ? telegramChatTitle(context, page.chat)
                : l10n.telegramEarlierMessages,
        }),
        actions: [
          if (page.searching)
            PopupMenuButton<TelegramSearchFilter>(
              key: const ValueKey('telegram-history-filter'),
              tooltip: l10n.uiFilterD7DECF,
              icon: Badge(
                isLabelVisible: _filter != TelegramSearchFilter.all,
                child: const Icon(Icons.filter_list),
              ),
              itemBuilder: (_) => [
                for (final filter in TelegramSearchFilter.values)
                  CheckedPopupMenuItem(
                    key: ValueKey(('telegram-history-filter', filter)),
                    checked: filter == _filter,
                    value: filter,
                    child: Text(label(filter)),
                  ),
              ],
              onSelected: (filter) {
                if (!_canPublish() || filter == _filter) return;
                _filter = filter;
                _find();
              },
            ),
          IconButton(
            key: const ValueKey('telegram-earlier-latest'),
            tooltip: l10n.telegramLatestMessages,
            icon: const Icon(Icons.vertical_align_bottom),
            onPressed: () {
              if (_canPublish()) {
                Navigator.of(context).pop<_HistoryDestination>((row: null));
              }
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (page.searching)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: TextField(
                  key: const ValueKey('telegram-history-query'),
                  controller: _query,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.search,
                  inputFormatters: [
                    TextInputFormatter.withFunction(
                      (previous, next) =>
                          next.text.length <= 256 ? next : previous,
                    ),
                  ],
                  onChanged: (_) => _find(),
                  decoration: InputDecoration(
                    hintText: l10n.uiSearchMessagesABEA65,
                    labelText: _filter == TelegramSearchFilter.all
                        ? null
                        : label(_filter),
                    prefixIcon: const Icon(Icons.search),
                    suffixText: matches == null
                        ? null
                        : '${rows.length} / ${matches.total}',
                    suffixIcon: _query.text.isEmpty
                        ? null
                        : IconButton(
                            key: const ValueKey('telegram-history-clear'),
                            tooltip: l10n.uiClearSearch67300D,
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              if (!_active) return;
                              _query.clear();
                              _find();
                            },
                          ),
                  ),
                ),
              ),
            Expanded(
              child: rows.isEmpty
                  ? page.searching && !_failed && !_loading
                        ? Center(
                            child: matches == null
                                ? const LinearProgressIndicator()
                                : Icon(
                                    Icons.search_off,
                                    semanticLabel: '0 / ${matches.total}',
                                  ),
                          )
                        : Center(
                            child: Text(
                              _loading
                                  ? l10n.uiLoading33CE41
                                  : _failed
                                  ? l10n.uiUnavailable2C9C1F
                                  : page.filter != null || page.comments
                                  ? l10n.uiNone3C6B18
                                  : l10n.telegramNoEarlier,
                            ),
                          )
                  : ListView.builder(
                      key: ValueKey(_revision),
                      reverse: true,
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        final live =
                            page.searching && page.client.hasCurrentTarget(row);
                        return ListTile(
                          key: ValueKey('telegram-earlier-${row.id}'),
                          leading: live
                              ? Icon(
                                  Icons.arrow_forward,
                                  semanticLabel: l10n.uiOpenCF9B77,
                                )
                              : null,
                          onTap: !live || _loading
                              ? null
                              : () => _openResult(row, scan),
                          trailing:
                              !page.comments &&
                                  TelegramMessageContext.available(
                                    page.chat,
                                    row,
                                  )
                              ? IconButton(
                                  key: ValueKey(
                                    'telegram-show-context-${row.id}',
                                  ),
                                  icon: const Icon(Icons.subject),
                                  tooltip: l10n.telegramShowContext,
                                  onPressed: _loading
                                      ? null
                                      : () {
                                          if (identical(scan, _scan)) {
                                            unawaited(_showContext(row));
                                          }
                                        },
                                )
                              : null,
                          title: Text(
                            [
                              telegramPreview(context, row),
                              if (page.searching &&
                                  row.content.text.isNotEmpty &&
                                  row.content.file?.name.isNotEmpty == true)
                                row.content.file!.name,
                            ].join('\n'),
                          ),
                          subtitle: _historyDetails(context, page.client, row),
                        );
                      },
                    ),
            ),
            if (_loading)
              const LinearProgressIndicator()
            else if (page.canContinue || page.canGoNewer)
              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  if (page.canContinue)
                    TextButton(
                      key: const ValueKey('telegram-earlier-next'),
                      onPressed: move,
                      child: Text(
                        _failed && !_retryNewer
                            ? l10n.uiRetry9F5CD8
                            : l10n.telegramLoadOlder,
                      ),
                    ),
                  if (page.canGoNewer)
                    TextButton(
                      key: const ValueKey('telegram-earlier-newer'),
                      onPressed: () => move(newer: true),
                      child: Text(
                        _failed && _retryNewer
                            ? l10n.uiRetry9F5CD8
                            : l10n.telegramNewerContext,
                      ),
                    ),
                ],
              )
            else if (rows.isNotEmpty &&
                (!page.searching || page.showingOlderResults))
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(l10n.telegramNoEarlier),
              ),
            if (page.showCommentComposer)
              TelegramCommentComposer(history: page, current: _canPublish),
          ],
        ),
      ),
    );
  }
}

/// A chat relayed from another of the account's devices: read only.
class TelegramBridgedChatScreen extends StatefulWidget {
  const TelegramBridgedChatScreen({
    super.key,
    required this.controller,
    required this.chatId,
    required this.expectedChat,
  });

  final MessengerController controller;
  final String chatId;
  final BridgedChat expectedChat;

  @override
  State<TelegramBridgedChatScreen> createState() =>
      _TelegramBridgedChatScreenState();
}

class _TelegramBridgedChatScreenState extends State<TelegramBridgedChatScreen> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _markVisibleRead();
  }

  void _markVisibleRead() {
    if (ModalRoute.of(context)?.isCurrent != true ||
        widget.controller.telegram.client?.auth == TgAuth.ready ||
        !identical(
          widget.controller.telegramBridgeInbox.chats[widget.chatId],
          widget.expectedChat,
        )) {
      return;
    }
    widget.controller.markBridgedTelegramRead(widget.chatId);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    _markVisibleRead();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    final chat = widget.controller.telegramBridgeInbox.chats[widget.chatId];
    if (chat == null ||
        !identical(chat, widget.expectedChat) ||
        widget.controller.telegram.client?.auth == TgAuth.ready) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l10n.uiUnavailable2C9C1F)),
      );
    }
    return Scaffold(
      appBar: courierRoomHeader(
        context,
        network: 'Telegram',
        seed: 'telegram-bridge:${chat.id}',
        title: chat.saved ? l10n.telegramSaved : chat.title,
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView.builder(
              reverse: true,
              padding: courierHistoryInsets,
              itemCount: chat.messages.length,
              itemBuilder: (context, index) {
                final position = chat.messages.length - 1 - index;
                final m = chat.messages[position];
                return CourierRoomBubble(
                  bubbleKey: ValueKey('telegram-bridged-${m.id}'),
                  outgoing: m.outgoing,
                  time: m.at,
                  previousTime: position == 0
                      ? null
                      : chat.messages[position - 1].at,
                  sender: !m.outgoing && m.from.isNotEmpty ? m.from : null,
                  child: Text(m.text),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              l10n.telegramBridgeReadOnly,
              style: theme.textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}

class _TelegramPeerPicker extends StatefulWidget {
  const _TelegramPeerPicker({
    super.key,
    required this.client,
    required this.current,
    required this.leave,
    required this.open,
    this.members,
  });

  final TelegramDirectory? members;
  final TelegramClient client;
  final bool Function() current;
  final VoidCallback leave;
  final ValueChanged<TgChat> open;

  @override
  State<_TelegramPeerPicker> createState() => _TelegramPeerPickerState();
}

class _TelegramPeerPickerState extends State<_TelegramPeerPicker> {
  late final _directory = widget.members ?? TelegramDirectory(widget.client);
  final _query = TextEditingController();
  bool _busy = false;
  bool _opening = false;
  bool _failed = false;
  bool _searched = false;
  int _revision = 0;

  bool get _active => mounted && widget.current() && _directory.current;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_active && _revision == 0) unawaited(_search());
    });
  }

  @override
  void dispose() {
    if (widget.members == null) _directory.close();
    _query.dispose();
    super.dispose();
  }

  void _changed(String value) {
    if (_opening) return;
    _directory.reset();
    setState(() {
      _revision++;
      _busy = _failed = _searched = false;
    });
  }

  Future<void> _search({bool more = false}) async {
    if (!_active || _busy) return;
    final revision = ++_revision;
    bool current() => _active && revision == _revision;
    setState(() {
      _busy = true;
      _failed = false;
    });
    var ok = false;
    try {
      ok = more
          ? await _directory.next(stillCurrent: current)
          : await _directory.search(_query.text, stillCurrent: current);
    } catch (_) {
      // A TDLib diagnostic may include the user's private query.
    } finally {
      if (mounted && revision == _revision) {
        setState(() {
          _searched = true;
          _busy = false;
          _failed = !ok;
        });
      }
    }
  }

  Future<void> _create({required bool channel}) async {
    if (!_active || _busy) return;
    final client = widget.client;
    final creator = TelegramCreation(client, channel: channel);
    bool current() =>
        mounted && identical(client, widget.client) && _directory.current;
    final chat = await Navigator.push(
      context,
      MaterialPageRoute<TgChat>(
        builder: (_) => TelegramCreationScreen(
          client: client,
          creator: creator,
          current: current,
        ),
      ),
    );
    await _returnToDialog(client, chat);
  }

  Future<void> _returnToDialog(TelegramClient client, TgChat? chat) async {
    if (chat == null || !mounted || !_directory.current) return;
    // The covered picker regains its ticker in the next frame after pop.
    await WidgetsBinding.instance.endOfFrame;
    if (_active &&
        identical(client, widget.client) &&
        identical(client.chats[chat.id], chat)) {
      widget.open(chat);
    }
  }

  Future<void> _invitation() async {
    if (!_active || _busy || widget.members != null) return;
    final client = widget.client;
    final invitation = TelegramInvitation(client);
    bool current() =>
        mounted && identical(client, widget.client) && _directory.current;
    try {
      final chat = await Navigator.push(
        context,
        MaterialPageRoute<TgChat>(
          allowSnapshotting: false,
          builder: (_) => TelegramInvitationScreen(
            client: client,
            invitation: invitation,
            current: current,
          ),
        ),
      );
      await _returnToDialog(client, chat);
    } finally {
      invitation.close();
    }
  }

  Future<void> _open(TelegramPeer? peer) async {
    if (!_active || _busy) return;
    setState(() {
      _opening = _busy = true;
      _failed = false;
    });
    TgChat? chat;
    try {
      chat = await _directory.select(peer, stillCurrent: () => _active);
    } catch (_) {
      // Only a confirmed chat can be opened.
    } finally {
      if (mounted) {
        setState(() {
          _busy = _opening = false;
          _failed = chat == null;
        });
      }
    }
    if (chat != null && _active) widget.open(chat);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final rows = _directory.peers;
    final members = widget.members != null;
    return PopScope(
      canPop: members,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && mounted) widget.leave();
      },
      child: Column(
        children: [
          Row(
            children: [
              BackButton(onPressed: widget.leave),
              Expanded(
                child: TextField(
                  key: const ValueKey('telegram-directory-query'),
                  controller: _query,
                  enabled: !_opening,
                  onChanged: _changed,
                  onSubmitted: (_) => unawaited(_search()),
                  maxLength: maxTelegramNameChars,
                  textInputAction: TextInputAction.search,
                  textCapitalization: TextCapitalization.none,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: members
                        ? l10n.uiMembers1CB449
                        : l10n.searchContacts,
                    hintText: members
                        ? widget.members?.group?.title
                        : '@username',
                    counterText: '',
                    suffixIcon: IconButton(
                      key: const ValueKey('telegram-directory-submit'),
                      tooltip: l10n.actionSearch,
                      onPressed: _busy ? null : () => unawaited(_search()),
                      icon: const Icon(Icons.search),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              key: ValueKey((
                'telegram-directory',
                _query.text.isEmpty,
                _searched,
              )),
              children: [
                if (!members) ...[
                  ListTile(
                    key: const ValueKey('telegram-directory-saved'),
                    leading: const Icon(Icons.bookmark_outline),
                    title: Text(l10n.telegramSaved),
                    onTap: _busy ? null : () => unawaited(_open(null)),
                  ),
                  Wrap(
                    alignment: WrapAlignment.spaceEvenly,
                    children: [
                      TextButton.icon(
                        key: const ValueKey('telegram-new-group'),
                        icon: const Icon(Icons.group_add_outlined),
                        onPressed: _busy ? null : () => _create(channel: false),
                        label: Text(l10n.uiNewGroupF9850C),
                      ),
                      TextButton.icon(
                        key: const ValueKey('telegram-new-channel'),
                        icon: const Icon(Icons.campaign_outlined),
                        onPressed: _busy ? null : () => _create(channel: true),
                        label: Text(l10n.uiChannelValue76ED1D('').trim()),
                      ),
                      TextButton.icon(
                        key: const ValueKey('telegram-by-invitation'),
                        icon: const Icon(Icons.link_outlined),
                        onPressed: _busy ? null : _invitation,
                        label: Text(l10n.uiJoinWithAnInviteC76024),
                      ),
                    ],
                  ),
                ],
                if (_failed)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      members
                          ? l10n.uiUnavailable2C9C1F
                          : l10n.bitchatStartChatFailed,
                    ),
                  )
                else if (_searched && !_busy && rows.isEmpty)
                  ListTile(title: Text(l10n.uiNoContactsFound816015)),
                for (final peer in rows)
                  ListTile(
                    key: ObjectKey(peer),
                    leading: Icon(switch (peer.kind) {
                      TgChatKind.channel => Icons.campaign_outlined,
                      TgChatKind.group => Icons.group_outlined,
                      TgChatKind.saved => Icons.bookmark_outline,
                      _ => Icons.person_outline,
                    }),
                    title: Text(
                      peer.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: members
                        ? Text(
                            [
                              if (peer.role == TelegramRole.owner)
                                l10n.uiOwner89FF31,
                              if (peer.role == TelegramRole.administrator)
                                l10n.roleAdmin,
                              '#${peer.userId}',
                            ].join(' · '),
                          )
                        : _query.text.trim().startsWith('@')
                        ? Text(_query.text.trim())
                        : Text('#${peer.userId}'),
                    onTap: _busy ? null : () => unawaited(_open(peer)),
                  ),
                if (_directory.hasMore)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => unawaited(_search(more: true)),
                    child: Text(
                      MaterialLocalizations.of(context).nextPageTooltip,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

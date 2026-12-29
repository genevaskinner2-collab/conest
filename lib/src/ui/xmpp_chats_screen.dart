import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_locales.dart';
import '../conest_theme.dart';
import '../messenger_controller.dart';
import '../network_errors.dart';
import '../xmpp/xmpp_chat_client.dart';
import '../xmpp/xmpp_chats.dart';
import '../xmpp/xmpp_files.dart';
import 'courier_chat.dart';
import 'linked_text.dart';
import 'route_visibility.dart';
import 'xmpp_omemo_screens.dart';

/// What to call [jid] in XMPP chats: the room's subject or the contact
/// list's name, else the address.
String xmppChatTitle(MessengerController controller, XmppChat chat) =>
    (chat.title?.isNotEmpty ?? false)
    ? chat.title!
    : controller.xmppChats.names[chat.jid] ?? chat.jid;

/// The last message as the chat list shows it.
String xmppPreview(BuildContext? context, XmppChatMessage? message) {
  if (message == null) return l10nOf(context).uiNewChat009BF6;
  if (message.retracted) return l10nOf(context).xmppRetracted;
  if (message.fileUrl != null) return l10nOf(context).xmppFile;
  return message.text;
}

bool _visible(BuildContext context) {
  final state = WidgetsBinding.instance.lifecycleState;
  return context.mounted &&
      (state == null || state == AppLifecycleState.resumed) &&
      TickerMode.valuesOf(context).enabled &&
      allContainingRoutesCurrent(context);
}

/// One started XMPP client in one profile. A saved chat can survive replacing
/// the client, and a stopped client can start again with the same address.
final class XmppChatLogin {
  XmppChatLogin._(this._client, this._profile, this._generation);

  final XmppChatClient _client;
  final Object _profile;
  final int _generation;
  static final _logins = Expando<XmppChatLogin>();
  final _sessions = Expando<Object>();

  static XmppChatLogin? of(MessengerController controller) {
    final client = controller.xmppChatClient;
    if (client == null) return null;
    final profile = controller.appModeOwner;
    final generation = client.readGeneration;
    if (profile == null || generation == null) return null;
    final previous = _logins[client];
    if (previous != null && previous.current(controller)) return previous;
    return _logins[client] = XmppChatLogin._(client, profile, generation);
  }

  bool current(MessengerController controller) =>
      identical(_profile, controller.appModeOwner) &&
      identical(_client, controller.xmppChatClient) &&
      _client.readGeneration == _generation;

  /// Identity for desktop selection. Ordinary message updates keep it stable.
  Object sessionOf(XmppChat chat) => _sessions[chat.incarnation] ??= Object();
}

void openXmppChat(
  BuildContext context,
  MessengerController controller,
  String jid, {
  bool Function()? ownerCurrent,
}) {
  final login = XmppChatLogin.of(controller);
  final profile = controller.appModeOwner;
  final chat = controller.xmppChats.chats[jid]?.incarnation;
  // Keep the standalone client's cached history readable while offline.
  bool current() =>
      profile != null &&
      identical(controller.appModeOwner, profile) &&
      (login?.current(controller) ?? controller.xmppChatClient == null) &&
      chat != null &&
      identical(controller.xmppChats.chats[jid]?.incarnation, chat);
  bool allowed() => current() && (ownerCurrent?.call() ?? true);
  if (!_visible(context) || !allowed()) return;
  bool? admitted;
  unawaited(
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => (admitted ??= allowed() && _visible(context))
            ? XmppChatScreen(controller: controller, jid: jid, current: current)
            : _chatGone(context),
      ),
    ),
  );
}

Widget _chatGone(BuildContext context) => Scaffold(
  appBar: AppBar(),
  body: Center(child: Text(l10nOf(context).xmppChatGone)),
);

/// Asks for an address or `xmpp:` link and opens the chat: a person, or a
/// group chat joined under a nickname.
Future<void> startXmppChat(
  BuildContext context,
  MessengerController controller, {
  bool Function()? ownerCurrent,
}) async {
  final login = XmppChatLogin.of(controller);
  if (login == null) return;
  bool current() => login.current(controller) && (ownerCurrent?.call() ?? true);
  if (!_visible(context) || !current()) return;
  final client = login._client;
  var address = '';
  var nick = '';
  var room = false;
  final l10n = l10nOf(context);
  void answer(BuildContext dialog, bool open) {
    if (dialog.mounted && ModalRoute.isCurrentOf(dialog) == true) {
      Navigator.of(dialog).pop(open);
    }
  }

  final result = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(l10n.xmppNewChat),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('xmpp-new-chat-address'),
              autofocus: true,
              autocorrect: false,
              decoration: InputDecoration(labelText: l10n.xmppNewChatAddress),
              onChanged: (value) {
                address = value;
                final link = parseXmppUri(value);
                if (link?.action == 'join' && !room) {
                  setState(() => room = true);
                }
              },
            ),
            CheckboxListTile(
              key: const ValueKey('xmpp-new-chat-room'),
              contentPadding: EdgeInsets.zero,
              value: room,
              title: Text(l10n.xmppGroupChat),
              onChanged: (value) => setState(() => room = value ?? false),
            ),
            if (room)
              TextFormField(
                initialValue: nick,
                onChanged: (value) => nick = value,
                decoration: InputDecoration(labelText: l10n.xmppNickname),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => answer(context, false),
            child: Text(l10n.actionCancel),
          ),
          FilledButton(
            key: const ValueKey('xmpp-new-chat-open'),
            onPressed: () => answer(context, true),
            child: Text(l10n.xmppOpenChat),
          ),
        ],
      ),
    ),
  );
  if (result != true || !context.mounted || !_visible(context) || !current()) {
    return;
  }
  try {
    final jid = room
        ? client.joinRoom(
            address,
            nick: nick.trim().isEmpty ? null : nick.trim(),
          )
        : client.startChat(address);
    if (current()) {
      openXmppChat(context, controller, jid, ownerCurrent: current);
    }
  } catch (error) {
    if (!current() || !_visible(context)) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(describeActionError(error))));
  }
}

/// One XMPP chat: messages, replies, reactions, corrections, retractions,
/// files, and the request banner for strangers.
class XmppChatScreen extends StatefulWidget {
  const XmppChatScreen({
    super.key,
    required this.controller,
    required this.jid,
    this.current,
  });

  final MessengerController controller;
  final String jid;
  final bool Function()? current;

  @override
  State<XmppChatScreen> createState() => _XmppChatScreenState();
}

class _XmppChatScreenState extends State<XmppChatScreen> with WidgetsBindingObserver {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  final _viewportKey = GlobalKey();
  final _newestKey = GlobalKey();
  XmppChatClient? _readClient;
  int? _readGeneration;
  Object? _readChat;
  XmppChatMessage? _renderedNewest;
  Object? _renderedRevision;
  bool _readScheduled = false;
  bool _readPending = false;
  Object _viewToken = Object();
  XmppChatClient? _viewClient;
  int? _viewGeneration;
  Object? _viewChat;
  Object? _attachmentTurn;
  bool _picking = false;
  String _lastDraftText = '';
  int _draftRevision = 0;
  XmppChatMessage? _replyTo;
  XmppChatMessage? _editing;
  bool _busy = false;
  bool _retired = false;
  int _seen = -1;

  static const _quickReactions = ['👍', '❤', '😂', '😮', '😢', '🎉'];

  XmppChatClient? get _client => widget.controller.xmppChatClient;

  void _noteDraft() {
    if (_text.text != _lastDraftText) {
      _lastDraftText = _text.text;
      _draftRevision++;
    }
  }

  void _bindComposerScope() {
    _viewToken = Object();
    _viewClient = widget.controller.xmppChatClient;
    _viewGeneration = _viewClient?.readGeneration;
    _viewChat = widget.controller.xmppChats.chats[widget.jid]?.incarnation;
  }

  bool _currentComposer(Object token) {
    if (!mounted || _retired || widget.current?.call() == false) return false;
    final client = _viewClient;
    final chat = widget.controller.xmppChats.chats[widget.jid];
    return identical(token, _viewToken) &&
        client != null &&
        identical(client, widget.controller.xmppChatClient) &&
        _viewGeneration != null &&
        client.readGeneration == _viewGeneration &&
        chat != null &&
        identical(chat.incarnation, _viewChat);
  }

  void _replaceComposerScope() {
    _attachmentTurn = null;
    _picking = false;
    _text.clear();
    _replyTo = null;
    _editing = null;
    _busy = false;
    _bindComposerScope();
  }

  void _bindReadScope() {
    _readClient = widget.controller.xmppChatClient;
    _readGeneration = _readClient?.readGeneration;
    _readChat = widget.controller.xmppChats.chats[widget.jid]?.incarnation;
    _renderedNewest = null;
    _renderedRevision = null;
    _seen = -1;
  }

  @override
  void initState() {
    super.initState();
    _bindReadScope();
    _bindComposerScope();
    _text.addListener(_noteDraft);
    widget.controller.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(_scheduleRead);
    _requestRead();
  }

  @override
  void didUpdateWidget(covariant XmppChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller) || oldWidget.jid != widget.jid) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
      _replaceComposerScope();
      // A reused route does not inherit read authority for another scope.
      _readPending = false;
      _readClient = null;
      _readGeneration = null;
      _readChat = null;
      _renderedNewest = null;
      _renderedRevision = null;
      _seen = -1;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scroll.removeListener(_scheduleRead);
    _scroll.dispose();
    widget.controller.removeListener(_changed);
    _text.removeListener(_noteDraft);
    _text.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _scheduleRead();
  }

  void _changed() {
    if (!mounted || _retired) return;
    if (widget.current?.call() == false) {
      _readPending = false;
      _text.clear();
      _replyTo = null;
      _editing = null;
      setState(() => _retired = true);
      return;
    }
    if (!_currentComposer(_viewToken)) _replaceComposerScope();
    setState(() {});
    _requestRead();
  }

  void _requestRead() {
    _readPending = true;
    _scheduleRead();
  }

  void _scheduleRead() {
    if (!mounted || !_readPending || _readScheduled || _picking) return;
    _readScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readScheduled = false;
      if (mounted) _markRead();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool _newestFullyVisible() {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    final newest = _newestKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || newest is! RenderBox ||
        !viewport.hasSize || !newest.hasSize || viewport.size.isEmpty || newest.size.isEmpty) {
      return false;
    }
    final bounds = viewport.localToGlobal(Offset.zero) & viewport.size;
    final row = newest.localToGlobal(Offset.zero) & newest.size;
    return bounds.contains(row.topLeft) && bounds.contains(row.bottomRight - const Offset(0.01, 0.01));
  }

  void _markRead() {
    if (_retired || _picking || widget.current?.call() == false) return;
    final client = _readClient;
    final chat = widget.controller.xmppChats.chats[widget.jid];
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final rendered = _renderedNewest;
    if (client == null || !identical(client, _client) || _readGeneration == null ||
        client.readGeneration != _readGeneration || chat == null || chat.request ||
        !identical(chat.incarnation, _readChat) || chat.messages.isEmpty) {
      _readPending = false;
      return;
    }
    if ((lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
        !allContainingRoutesCurrent(context) || !TickerMode.valuesOf(context).enabled ||
        !_scroll.hasClients || _scroll.position.extentBefore > 0 ||
        _scroll.position.viewportDimension <= 0 || !_newestFullyVisible() ||
        rendered == null || !identical(chat.messages.last, rendered) ||
        !identical(rendered.revision, _renderedRevision)) {
      return;
    }
    final count = chat.messages.length;
    if (chat.unread == 0 && count == _seen) {
      _readPending = false;
      return;
    }
    _readPending = false;
    _seen = count;
    client.markRead(widget.jid);
  }

  Future<void> _run(Future<void> Function() action, {bool Function()? reportError, String? safeError}) async {
    final token = _viewToken;
    if (_busy || !_currentComposer(token)) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted && _currentComposer(token) && (reportError?.call() ?? true)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(safeError ?? describeActionError(error))),
        );
      }
    } finally {
      if (_currentComposer(token)) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    final token = _viewToken;
    final client = _viewClient;
    final jid = widget.jid;
    final raw = _text.text;
    final text = raw.trim();
    final revision = _draftRevision;
    final editing = _editing;
    final reply = _replyTo;
    if (client == null || text.isEmpty || !_currentComposer(token)) return;
    final chat = widget.controller.xmppChats.chats[jid];
    if (chat == null || chat.request) return;
    bool targetCurrent(XmppChatMessage? target) {
      if (target == null) return true;
      final currentChat = widget.controller.xmppChats.chats[jid];
      final current = currentChat?.messages.where((m) => m.id == target.id).firstOrNull;
      return current != null && !current.retracted &&
          identical(current.revision, target.revision);
    }
    if (!targetCurrent(editing) || !targetCurrent(reply)) return;
    await _run(() async {
      if (!_currentComposer(token) || !targetCurrent(editing) ||
          !targetCurrent(reply)) {
        return;
      }
      if (editing != null) {
        await client.correct(jid, editing.id, text);
      } else {
        await client.sendText(jid, text, replyTo: reply?.id);
      }
      if (!_currentComposer(token) || _draftRevision != revision ||
          _text.text != raw || !identical(_editing, editing) ||
          !identical(_replyTo, reply)) {
        return;
      }
      _text.clear();
      setState(() {
        _editing = null;
        _replyTo = null;
      });
    });
  }

  Future<void> _attach() async {
    final token = _viewToken;
    final client = _viewClient;
    final jid = widget.jid;
    final chat = widget.controller.xmppChats.chats[jid];
    if (_attachmentTurn != null ||
        _busy ||
        client == null ||
        chat == null ||
        chat.request ||
        !_currentComposer(token)) {
      return;
    }
    final turn = Object();
    _attachmentTurn = turn;
    final l10n = l10nOf(context);
    bool current() {
      if (!mounted ||
          !identical(_attachmentTurn, turn) ||
          !_currentComposer(token)) {
        return false;
      }
      final now = widget.controller.xmppChats.chats[jid];
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      return (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
          allContainingRoutesCurrent(context) &&
          TickerMode.valuesOf(context).enabled &&
          now != null &&
          !now.request &&
          now.room == chat.room &&
          now.nick == chat.nick &&
          now.encryption == chat.encryption;
    }

    try {
      await _run(() async {
        if (!current()) return;
        // A native chooser may leave the Flutter route and lifecycle current.
        // Resume reads on dismissal, independently of preparation and upload.
        final FilePickerResult? picked;
        _picking = true;
        try {
          picked = await FilePicker.pickFiles();
        } finally {
          if (identical(_attachmentTurn, turn)) {
            _picking = false;
            _scheduleRead();
          }
        }
        if (picked == null || !mounted || !current()) return;
        final path = picked.files.singleOrNull?.path;
        if (path == null || path.trim().isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                l10n.uiValueLocalFilePathUnavailable217177(l10n.uiFile2C3CAF),
              ),
            ),
          );
          return;
        }
        final upload = await prepareXmppUpload(path);
        try {
          if (!mounted || !current()) return;
          if (upload.needsConsent) {
            final go = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: Text(l10n.xmppMetadataTitle),
                content: Text(l10n.xmppMetadataBody),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: Text(l10n.actionCancel),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: Text(l10n.xmppSendAnyway),
                  ),
                ],
              ),
            );
            if (go != true || !current()) return;
          }
          if (!current()) return;
          await client.sendFile(
            jid,
            upload.file,
            contentType: xmppContentType(upload.file.path),
          );
        } finally {
          await upload.discard();
        }
      }, reportError: current, safeError: l10n.uiCouldNotSendAttachmentValueEFF771(l10n.brokenPartNotice));
    } finally {
      if (identical(_attachmentTurn, turn)) _attachmentTurn = null;
    }
  }

  Future<void> _actions(XmppChatMessage message, XmppChat chat) async {
    final token = _viewToken;
    final client = _viewClient;
    if (client == null || _picking || !_currentComposer(token) ||
        !identical(chat.incarnation, _viewChat) || message.retracted) {
      return;
    }
    final l10n = l10nOf(context);
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              spacing: 8,
              children: [
                for (final emoji in _quickReactions)
                  ActionChip(
                    label: Text(emoji),
                    onPressed: () => Navigator.pop(context, 'react:$emoji'),
                  ),
              ],
            ),
            ListTile(
              leading: const Icon(Icons.reply),
              title: Text(l10n.xmppReply),
              onTap: () => Navigator.pop(context, 'reply'),
            ),
            ListTile(
              leading: const Icon(Icons.copy),
              title: Text(l10n.xmppCopy),
              onTap: () => Navigator.pop(context, 'copy'),
            ),
            if (message.outgoing) ...[
              ListTile(
                key: const ValueKey('xmpp-message-edit'),
                leading: const Icon(Icons.edit_outlined),
                title: Text(l10n.xmppEdit),
                onTap: () => Navigator.pop(context, 'edit'),
              ),
              ListTile(
                key: const ValueKey('xmpp-message-retract'),
                leading: const Icon(Icons.delete_outline),
                title: Text(l10n.xmppRetract),
                onTap: () => Navigator.pop(context, 'retract'),
              ),
            ],
          ],
        ),
      ),
    );
    if (choice == null || !_currentComposer(token)) return;
    final currentChat = widget.controller.xmppChats.chats[widget.jid];
    final currentMessage = currentChat?.messages.where((m) => m.id == message.id).firstOrNull;
    if (currentChat == null || currentChat.room != chat.room || currentChat.nick != chat.nick ||
        currentChat.request != chat.request || currentChat.encryption != chat.encryption ||
        currentMessage == null || currentMessage.retracted ||
        !identical(currentMessage.revision, message.revision)) {
      return;
    }
    if (choice.startsWith('react:')) {
      final emoji = choice.substring(6);
      final me = chat.room ? (chat.nick ?? '') : client.jid;
      final mine = {
        for (final MapEntry(:key, :value) in currentMessage.reactions.entries)
          if (value.contains(me)) key,
      };
      // Tapping a reaction already given takes it back.
      final next = mine.contains(emoji) ? (mine..remove(emoji)) : {emoji};
      await _run(() => client.react(widget.jid, message.id, next));
      return;
    }
    switch (choice) {
      case 'reply':
        setState(() {
          _replyTo = message;
          _editing = null;
        });
      case 'copy':
        await Clipboard.setData(ClipboardData(text: message.text));
      case 'edit':
        setState(() {
          _editing = message;
          _replyTo = null;
          _text.text = message.text;
        });
      case 'retract':
        await _run(() => client.retract(widget.jid, message.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_retired || widget.current?.call() == false) return _chatGone(context);
    final l10n = l10nOf(context);
    final controller = widget.controller;
    final chat = controller.xmppChats.chats[widget.jid];
    final client = _client;
    final view = _viewToken;
    _renderedNewest = chat?.messages.lastOrNull;
    _renderedRevision = _renderedNewest?.revision;
    if (allContainingRoutesCurrent(context)) _scheduleRead();
    final palette = ConestPalette.of(context);
    if (chat == null) return _chatGone(context);
    return Scaffold(
      appBar: courierRoomHeader(
        context,
        title: xmppChatTitle(controller, chat),
        network: 'XMPP',
        seed: 'xmpp:${chat.jid}',
        status: Row(
          children: [
            if (xmppShowsLock(chat))
              const Padding(
                padding: EdgeInsetsDirectional.only(end: 4),
                child: Icon(Icons.lock_outline, size: 12),
              ),
            Flexible(
              child: Text(
                // What protects this chat, said plainly.
                'XMPP · ${xmppEncryptionLabel(context, chat, verified: xmppChatVerified(controller, chat))} · '
                '${chat.room ? l10n.xmppGroupChat : chat.jid}',
                key: const ValueKey('xmpp-encryption-mark'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        actions: [
          PopupMenuButton<String>(
            onSelected: (value) async {
              if (_picking || !_currentComposer(view) || !_visible(context)) return;
              if (value == 'leave') {
                client?.removeChat(widget.jid);
                if (context.mounted) Navigator.pop(context);
              } else if (value == 'block') {
                await _run(() async => client?.block(widget.jid));
                if (context.mounted) Navigator.pop(context);
              } else if (value == 'encryption') {
                await showXmppEncryptionDialog(
                  context,
                  widget.controller,
                  widget.jid,
                );
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'leave',
                child: Text(
                  chat.room ? l10n.xmppLeaveRoom : l10n.xmppDeleteChat,
                ),
              ),
              if (!chat.room && client?.omemo != null)
                PopupMenuItem(
                  value: 'encryption',
                  child: Text(l10n.xmppEncryptionMenu),
                ),
              if (!chat.room)
                PopupMenuItem(value: 'block', child: Text(l10n.xmppBlock)),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          if (chat.request)
            MaterialBanner(
              key: const ValueKey('xmpp-request-banner'),
              content: Text(
                chat.room ? l10n.xmppRoomInvitation : l10n.xmppRequest,
              ),
              actions: [
                if (!chat.room)
                  TextButton(
                    onPressed: () =>
                        _run(() async => client?.block(widget.jid)),
                    child: Text(l10n.xmppBlock),
                  ),
                FilledButton(
                  key: const ValueKey('xmpp-request-accept'),
                  onPressed: () => _run(() async {
                    client?.acceptRequest(widget.jid);
                  }),
                  child: Text(l10n.xmppAccept),
                ),
              ],
            ),
          Expanded(
            child: SizedBox.expand(
              key: _viewportKey,
              child: ListView.builder(
                controller: _scroll,
                reverse: true,
                padding: courierHistoryInsets,
                itemCount: chat.messages.length,
                itemBuilder: (context, index) {
                  final message =
                      chat.messages[chat.messages.length - 1 - index];
                  final previousIndex = chat.messages.length - 2 - index;
                  final bubble = _bubble(
                    context,
                    chat,
                    message,
                    palette,
                    previousIndex < 0 ? null : chat.messages[previousIndex].at,
                  );
                  return index == 0
                      ? KeyedSubtree(key: _newestKey, child: bubble)
                      : bubble;
                },
              ),
            ),
          ),
          if (_replyTo != null || _editing != null)
            ListTile(
              dense: true,
              leading: Icon(
                _editing != null ? Icons.edit_outlined : Icons.reply,
              ),
              title: Text(
                xmppSnippet((_editing ?? _replyTo)!.text),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => setState(() {
                  _replyTo = null;
                  if (_editing != null) _text.clear();
                  _editing = null;
                }),
              ),
            ),
          if (!chat.request)
            CourierComposer(
              controller: _text,
              onSend: _busy || client == null ? null : _send,
              fieldKey: const ValueKey('xmpp-composer'),
              sendKey: const ValueKey('xmpp-send'),
              leading: [
                if (client?.canSendFiles ?? false)
                  IconButton(
                    tooltip: l10n.xmppAttach,
                    onPressed: _busy ? null : _attach,
                    icon: const Icon(Icons.attach_file),
                  ),
              ],
              hint: l10n.xmppMessageHint,
            ),
        ],
      ),
    );
  }

  Widget _bubble(
    BuildContext context,
    XmppChat chat,
    XmppChatMessage message,
    ConestPalette palette,
    DateTime? previousTime,
  ) {
    final l10n = l10nOf(context);
    final theme = Theme.of(context);
    final token = _viewToken;
    final outgoing = message.outgoing;
    final state = switch (message.state) {
      XmppMessageState.sending => Icons.schedule,
      XmppMessageState.sent => Icons.check,
      XmppMessageState.delivered => Icons.done_all,
      XmppMessageState.read => Icons.visibility_outlined,
      XmppMessageState.failed => Icons.error_outline,
    };
    return CourierRoomBubble(
      contentKey: ValueKey((message.id, message.text)),
      bubbleKey: ValueKey('xmpp-message-${message.id}'),
      outgoing: outgoing,
      time: message.at,
      previousTime: previousTime,
      sender: chat.room && !outgoing ? message.from : null,
      onMenu: () => _actions(message, chat),
      palette: palette,
      plainText:
          message.replySnippet == null &&
          message.fileUrl == null &&
          message.text.length <= 2048 &&
          message.reactions.isEmpty,
      trailing: [
        if (message.editedAt != null) Text(l10n.xmppEdited),
        if (message.security == XmppSecurity.omemo2Verified) ...[
          const Icon(Icons.lock_outline, size: 12),
        ] else if (message.security == XmppSecurity.omemo2) ...[
          const Icon(Icons.gpp_maybe_outlined, size: 12),
        ] else if (xmppSecurityNote(context, message) case final note?
            when message.security != XmppSecurity.unreadable) ...[
          Text(
            note,
            style: theme.textTheme.labelSmall?.copyWith(
              color:
                  message.security == XmppSecurity.untrusted ||
                      message.security == XmppSecurity.unconfirmed
                  ? theme.colorScheme.error
                  : null,
            ),
          ),
        ],
        if (outgoing) Icon(state, size: 14),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (message.replySnippet != null)
            Container(
              margin: const EdgeInsets.only(bottom: 4),
              padding: const EdgeInsetsDirectional.only(start: 6),
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: palette.primary, width: 2),
                ),
              ),
              child: Text(
                message.replySnippet!,
                maxLines: 2,
                style: theme.textTheme.bodySmall,
              ),
            ),
          if (message.security == XmppSecurity.unreadable)
            Text(
              l10n.xmppUnreadable,
              key: const ValueKey('xmpp-unreadable'),
              style: theme.textTheme.bodyMedium?.copyWith(
                fontStyle: FontStyle.italic,
              ),
            )
          else if (message.retracted)
            Text(
              l10n.xmppRetracted,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontStyle: FontStyle.italic,
              ),
            )
          else if (message.fileUrl != null)
            ActionChip(
              avatar: const Icon(Icons.insert_drive_file_outlined),
              label: Text(
                Uri.parse(message.fileUrl!).pathSegments.lastOrNull ??
                    l10n.xmppFile,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onPressed: () {
                if (!context.mounted || _picking || !_currentComposer(token)) return;
                final lifecycle = WidgetsBinding.instance.lifecycleState;
                final currentChat =
                    widget.controller.xmppChats.chats[widget.jid];
                final currentMessage = currentChat?.messages
                    .where((m) => m.id == message.id)
                    .firstOrNull;
                if ((lifecycle != null &&
                        lifecycle != AppLifecycleState.resumed) ||
                    !allContainingRoutesCurrent(context) ||
                    !TickerMode.valuesOf(context).enabled ||
                    currentChat == null ||
                    !identical(currentChat.incarnation, chat.incarnation) ||
                    currentMessage == null ||
                    currentMessage.retracted ||
                    currentMessage.security == XmppSecurity.unreadable ||
                    !identical(currentMessage.revision, message.revision) ||
                    currentMessage.fileUrl != message.fileUrl) {
                  return;
                }
                widget.controller.openExternalUrl(Uri.parse(message.fileUrl!));
              },
            )
          else
            LinkedText(
              message.text,
              openUrl: widget.controller.openExternalUrl,
            ),
          if (message.reactions.isNotEmpty)
            Wrap(
              spacing: 4,
              children: [
                for (final MapEntry(:key, :value) in message.reactions.entries)
                  Chip(
                    visualDensity: VisualDensity.compact,
                    label: Text('$key ${value.length}'),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class XmppChatsPanel extends StatefulWidget {
  const XmppChatsPanel({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<XmppChatsPanel> createState() => _XmppChatsPanelState();
}

class _XmppChatsPanelState extends State<XmppChatsPanel> {
  final _jid = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  bool _other = false;
  String? _error;

  @override
  void dispose() {
    _jid.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = describeActionError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final l10n = l10nOf(context);
        final controller = widget.controller;
        final config = controller.xmppClientConfig;
        final client = controller.xmppChatClient;
        final login = XmppChatLogin.of(controller);
        bool current() =>
            mounted &&
            identical(widget.controller, controller) &&
            login != null &&
            login.current(controller);
        final carrier = controller.xmppCarrierConfig;
        final useOther = _other || carrier == null;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile.adaptive(
              key: const ValueKey('xmpp-chats-switch'),
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.xmppChats),
              subtitle: Text(
                config == null
                    ? l10n.xmppChatsSubtitle
                    : '${config.jid} · ${client?.connected ?? false ? l10n.xmppConnected : l10n.xmppConnecting}',
              ),
              value: config != null,
              onChanged: _busy
                  ? null
                  : (on) => _run(
                      on
                          ? () => controller.enableXmppChats(
                              jid: useOther ? _jid.text : null,
                              password: useOther ? _password.text : null,
                            )
                          : controller.disableXmppChats,
                    ),
            ),
            if (config == null) ...[
              if (carrier != null)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _other,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _other = value ?? false),
                  title: Text(l10n.xmppChatsOtherAccount),
                ),
              if (useOther) ...[
                TextField(
                  key: const ValueKey('xmpp-chats-jid'),
                  controller: _jid,
                  enabled: !_busy,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: l10n.xmppAddressField,
                    isDense: true,
                  ),
                ),
                TextField(
                  key: const ValueKey('xmpp-chats-password'),
                  controller: _password,
                  enabled: !_busy,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: l10n.xmppPasswordField,
                    isDense: true,
                  ),
                ),
              ],
            ] else ...[
              if (client?.omemo != null)
                XmppLegacyOmemoTile(controller: controller),
              ListTile(
                key: const ValueKey('xmpp-new-chat'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.add_comment_outlined),
                title: Text(l10n.xmppNewChat),
                onTap: login == null
                    ? null
                    : () {
                        if (current()) {
                          unawaited(
                            startXmppChat(
                              context,
                              controller,
                              ownerCurrent: current,
                            ),
                          );
                        }
                      },
              ),
            ],
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        );
      },
    );
  }
}

import '../app_locales.dart';
import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../main.dart' show buildDeltaAttachment;
import '../delta_chats.dart';
import 'delta_content_widgets.dart';
import '../messenger_controller.dart';
import 'link_cleaning.dart';
import 'courier_chat.dart';
import 'linked_text.dart';
import 'route_visibility.dart';

// DeltaChat is replaced on every message. The account and the last deletion
// of this chat survive those updates but change when a key is reused.
final _afterDeletion = Expando<Expando<Object>>();

Object? deltaChatSession(MessengerController controller, String key) {
  final owner = controller.deltaChatOwner;
  if (owner == null || !controller.conestActive) return null;
  final chats = controller.deltaChats;
  if (!chats.chats.containsKey(key)) return null;
  final deleted = chats.deleted[key];
  if (deleted == null) return owner;
  final sessions = _afterDeletion[owner] ??= Expando<Object>();
  return sessions[deleted] ??= Object();
}

bool _visible(BuildContext context) {
  final lifecycle = WidgetsBinding.instance.lifecycleState;
  return context.mounted &&
      (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
      TickerMode.valuesOf(context).enabled &&
      allContainingRoutesCurrent(context);
}

/// Delta Chat in Settings → Connectivity: on or off, this account's
/// invite, and the chats.
class DeltaChatPanel extends StatefulWidget {
  const DeltaChatPanel({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<DeltaChatPanel> createState() => _DeltaChatPanelState();
}

class _DeltaChatPanelState extends State<DeltaChatPanel> {
  bool _busy = false;
  String? _error;

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final controller = widget.controller;
        final email = controller.emailCarrierConfig;
        final on = controller.deltaChatEnabled;
        final link = controller.deltaInviteLink;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile.adaptive(
              key: const ValueKey('delta-chat-switch'),
              contentPadding: EdgeInsets.zero,
              title: Text(l10nOf(context).uiDeltaChat8BDA67),
              subtitle: Text(
                email == null
                    ? l10nOf(context).uiChatWithDeltaChatUsers3B8607
                    : l10nOf(
                        context,
                      ).uiChatWithDeltaChatUsersABD3F5((email.mail).toString()),
              ),
              value: on,
              onChanged: _busy || email == null
                  ? null
                  : (value) => _run(
                      value
                          ? controller.enableDeltaChat
                          : controller.disableDeltaChat,
                    ),
            ),
            if (on && link != null) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10nOf(context).uiYourDeltaChatInviteEE073F),
                subtitle: Text(l10nOf(context).uiShowTheQRCodeTo0769AD),
                trailing: Wrap(
                  children: [
                    IconButton(
                      tooltip: l10nOf(context).uiShowQRCode2DF2DD,
                      icon: const Icon(Icons.qr_code),
                      onPressed: () => showDeltaInviteQr(
                        context,
                        'Your Delta Chat invite',
                        link,
                      ),
                    ),
                    IconButton(
                      tooltip: l10nOf(context).uiCopyLink2F84EE,
                      icon: const Icon(Icons.copy),
                      onPressed: () =>
                          Clipboard.setData(ClipboardData(text: link)),
                    ),
                  ],
                ),
              ),
              ListTile(
                key: const ValueKey('delta-chats'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.forum_outlined),
                title: Text(l10nOf(context).uiDeltaChatChats8EBCBC),
                trailing: controller.deltaChats.totalUnread == 0
                    ? const Icon(Icons.chevron_right)
                    : Badge(
                        label: Text("${(controller.deltaChats.totalUnread)}"),
                      ),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => DeltaChatsScreen(controller: controller),
                  ),
                ),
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

/// Shows [link] as a QR code to scan with Delta Chat.
void showDeltaInviteQr(BuildContext context, String title, String link) {
  showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 280,
        height: 280,
        child: QrImageView(
          data: link,
          backgroundColor: Colors.white,
          padding: const EdgeInsets.all(12),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Clipboard.setData(ClipboardData(text: link)),
          child: Text(l10nOf(context).uiCopyLink2F84EE),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10nOf(context).uiDoneE9B450),
        ),
      ],
    ),
  );
}

/// A Delta Chat chat's title: the group's name, or the person's.
String deltaChatTitle(MessengerController controller, DeltaChat chat) =>
    chat.isGroup
    ? (chat.name ?? 'Group')
    : (chat.name ?? controller.deltaName(chat.key));

/// All Delta Chat chats, joining by invite and new groups.
class DeltaChatsScreen extends StatelessWidget {
  const DeltaChatsScreen({super.key, required this.controller});

  final MessengerController controller;

  Future<void> _join(BuildContext context, bool Function() current) async {
    if (!current()) return;
    final field = TextEditingController();
    final invite = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10nOf(context).uiJoinWithAnInviteC76024),
        content: TextField(
          key: const ValueKey('delta-invite-field'),
          controller: field,
          autofocus: true,
          minLines: 1,
          maxLines: 4,
          decoration: const InputDecoration(
            hintText: 'https://i.delta.chat/#…',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10nOf(context).actionCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(field.text),
            child: Text(l10nOf(context).uiJoinE0D731),
          ),
        ],
      ),
    );
    field.dispose();
    if (invite == null ||
        invite.trim().isEmpty ||
        !context.mounted ||
        !current()) {
      return;
    }
    try {
      final key = await controller.joinDeltaChat(invite);
      if (context.mounted && current()) openDeltaChat(context, controller, key);
    } catch (error) {
      if (context.mounted && current()) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("${(error)}")));
      }
    }
  }

  Future<void> _newGroup(BuildContext context, bool Function() current) async {
    if (!current()) return;
    final peers = [
      for (final peer in controller.deltaChats.peers.values)
        if (peer.key != null) peer,
    ]..sort((a, b) => (a.name ?? a.addr).compareTo(b.name ?? b.addr));
    final result = await showDialog<(String, List<String>)>(
      context: context,
      builder: (context) => _NewGroupDialog(peers: peers),
    );
    if (result == null || !context.mounted || !current()) return;
    try {
      final key = await controller.createDeltaGroup(result.$1, result.$2);
      if (context.mounted && current()) openDeltaChat(context, controller, key);
    } catch (error) {
      if (context.mounted && current()) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("${(error)}")));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final owner = controller.deltaChatOwner;
        if (owner == null || !controller.conestActive) {
          return Scaffold(
            appBar: AppBar(),
            body: Center(child: Text(l10nOf(context).uiUnavailable2C9C1F)),
          );
        }
        bool current() =>
            _visible(context) &&
            identical(owner, controller.deltaChatOwner) &&
            controller.conestActive;
        VoidCallback open(String key) {
          final session = deltaChatSession(controller, key);
          return () {
            if (current() &&
                identical(session, deltaChatSession(controller, key))) {
              openDeltaChat(context, controller, key);
            }
          };
        }

        final chats = controller.deltaChats.chats.values.toList()
          ..sort(
            (a, b) => (b.messages.lastOrNull?.at ?? DateTime(0)).compareTo(
              a.messages.lastOrNull?.at ?? DateTime(0),
            ),
          );
        return Scaffold(
          appBar: AppBar(
            title: Text(l10nOf(context).uiDeltaChat8BDA67),
            actions: [
              IconButton(
                tooltip: l10nOf(context).uiNewGroupF9850C,
                icon: const Icon(Icons.group_add_outlined),
                onPressed: () => _newGroup(context, current),
              ),
            ],
          ),
          floatingActionButton: FloatingActionButton(
            tooltip: l10nOf(context).uiJoinWithAnInviteC76024,
            onPressed: () => _join(context, current),
            child: const Icon(Icons.qr_code_scanner),
          ),
          body: chats.isEmpty
              ? Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      l10nOf(context).uiNoDeltaChatChatsYetF4C538,
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView(
                  children: [
                    for (final chat in chats)
                      ListTile(
                        leading: deltaChatAvatar(controller, chat),
                        title: Text(deltaChatTitle(controller, chat)),
                        subtitle: Text(
                          chat.kept
                              ? (chat.messages.lastOrNull?.preview(
                                      DateTime.now(),
                                    ) ??
                                    '')
                              : 'Request: ${chat.messages.lastOrNull?.preview(DateTime.now()) ?? ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: chat.unread == 0
                            ? null
                            : Badge(label: Text("${(chat.unread)}")),
                        onTap: open(chat.key),
                      ),
                  ],
                ),
        );
      },
    );
  }
}

class _NewGroupDialog extends StatefulWidget {
  const _NewGroupDialog({required this.peers});

  final List<DeltaPeer> peers;

  @override
  State<_NewGroupDialog> createState() => _NewGroupDialogState();
}

class _NewGroupDialogState extends State<_NewGroupDialog> {
  final _name = TextEditingController();
  final _chosen = <String>{};

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(l10nOf(context).uiNewDeltaChatGroup7D5142),
      content: SizedBox(
        width: 360,
        child: ListView(
          shrinkWrap: true,
          children: [
            TextField(
              controller: _name,
              decoration: InputDecoration(
                labelText: l10nOf(context).uiGroupNameEBB7E1,
              ),
            ),
            if (widget.peers.isEmpty)
              Padding(
                padding: EdgeInsets.only(top: 12),
                child: Text(l10nOf(context).uiNobodyToAddYetStart0983BB),
              ),
            for (final peer in widget.peers)
              CheckboxListTile(
                value: _chosen.contains(peer.fingerprint),
                title: Text(peer.name ?? peer.addr),
                subtitle: Text(
                  peer.verified ? l10nOf(context).uiVerifiedEC734B : peer.addr,
                ),
                onChanged: (value) => setState(
                  () => value == true
                      ? _chosen.add(peer.fingerprint)
                      : _chosen.remove(peer.fingerprint),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10nOf(context).actionCancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop((
            _name.text.trim().isEmpty ? 'Group' : _name.text.trim(),
            _chosen.toList(),
          )),
          child: Text(l10nOf(context).actionCreate),
        ),
      ],
    );
  }
}

void openDeltaChat(
  BuildContext context,
  MessengerController controller,
  String key, {
  bool Function()? ownerCurrent,
}) {
  final session = deltaChatSession(controller, key);
  if (session == null || !_visible(context) || ownerCurrent?.call() == false) {
    return;
  }
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => _DeltaChatScreen(
        controller: controller,
        chatKey: key,
        session: session,
        ownerCurrent: ownerCurrent,
      ),
    ),
  );
}

class _DeltaChatScreen extends StatefulWidget {
  const _DeltaChatScreen({
    required this.controller,
    required this.chatKey,
    required this.session,
    this.ownerCurrent,
  });

  final MessengerController controller;
  final String chatKey;
  final Object session;
  final bool Function()? ownerCurrent;

  @override
  State<_DeltaChatScreen> createState() => _DeltaChatScreenState();
}

class _DeltaChatScreenState extends State<_DeltaChatScreen>
    with WidgetsBindingObserver {
  final _composer = TextEditingController();
  final _scroll = ScrollController(keepScrollOffset: false);
  String? _error;
  bool _sending = false;
  bool _picking = false;
  bool _retired = false;
  bool _reading = false;
  bool _readScheduled = false;
  bool _readWanted = false;
  DeltaChat? _rendered;
  Timer? _expiryTimer;

  bool get _current =>
      mounted &&
      !_retired &&
      identical(
        widget.session,
        deltaChatSession(widget.controller, widget.chatKey),
      ) &&
      widget.ownerCurrent?.call() != false;

  bool get _canAct => _current && !_picking && _visible(context);

  void _changed() {
    if (_retired || _current) return;
    _retired = true;
    _expiryTimer?.cancel();
    _rendered = null;
    _composer.clear();
  }

  @override
  void initState() {
    super.initState();
    _expiryTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
    widget.controller.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(_scheduleRead);
    _changed();
  }

  @override
  void dispose() {
    _expiryTimer?.cancel();
    unawaited(
      interruptDeltaVoiceOnClose(
        widget.controller.voiceMessageService,
        widget.chatKey,
      ).catchError((_) {}),
    );
    widget.controller.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);
    _scroll.dispose();
    _composer.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _scheduleRead();
  }

  void _scheduleRead() {
    if (!_readWanted || _reading || _readScheduled || _picking || !_current) {
      return;
    }
    _readScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readScheduled = false;
      if (_canAct) unawaited(_markRead());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _markRead() async {
    final chat = _rendered;
    if (chat == null ||
        !_readWanted ||
        !identical(chat, widget.controller.deltaChats.chats[widget.chatKey]) ||
        !_scroll.hasClients ||
        _scroll.position.extentBefore > 0 ||
        _scroll.position.viewportDimension <= 0) {
      return;
    }
    _reading = true;
    try {
      await widget.controller.markDeltaChatRead(widget.chatKey);
    } catch (_) {
      // Retry on a subsequent view or chat change, never poll.
    } finally {
      _reading = false;
      if (!identical(_rendered, chat)) _scheduleRead();
    }
  }

  Future<void> _send() async {
    if (!_canAct ||
        _sending ||
        widget.controller.deltaChats.chats[widget.chatKey]?.left != false) {
      return;
    }
    finishComposerLinks(_composer);
    final draft = _composer.value;
    if (draft.text.trim().isEmpty) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.controller.sendDeltaMessage(widget.chatKey, draft.text);
      if (_current && identical(draft, _composer.value)) _composer.clear();
    } catch (error) {
      if (_canAct) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _attach(bool photos) async {
    if (!_canAct || _sending) return;
    final controller = widget.controller;
    final key = widget.chatKey;
    final chat = controller.deltaChats.chats[key];
    if (chat == null || chat.left) return;
    final caption = _composer.text;
    bool current() {
      if (!_current || _composer.text != caption) return false;
      final now = controller.deltaChats.chats[key];
      return now != null &&
          !now.left &&
          now.groupId == chat.groupId &&
          listEquals(now.members, chat.members) &&
          mapEquals(now.memberAdded, chat.memberAdded) &&
          mapEquals(now.memberRemoved, chat.memberRemoved);
    }

    setState(() => _sending = true);
    try {
      await pickDeltaFiles(
        context,
        controller,
        key,
        photos: photos,
        caption: caption,
        stillCurrent: current,
        picking: (value) {
          _picking = value;
          if (!value) _scheduleRead();
        },
      );
    } catch (error) {
      if (mounted && _canAct && current()) {
        final labels = l10nOf(context);
        final message = error is ArgumentError && error.message is String
            ? error.message as String
            : labels.uiUnavailable2C9C1F;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(labels.uiCouldNotSendAttachmentValueEFF771(message)),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _act(
    Future<void> Function() action, {
    BuildContext? dialog,
  }) async {
    bool current() => _current && !_picking && _visible(dialog ?? context);
    if (!current()) return;
    try {
      await action();
    } catch (error) {
      if (mounted && current()) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("${(error)}")));
      }
    }
  }

  Future<void> _members(DeltaChat chat) async {
    if (!_canAct) return;
    final controller = widget.controller;
    await showDialog<void>(
      context: context,
      builder: (context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final current = controller.deltaChats.chats[chat.key];
          if (!_current || current == null) {
            return AlertDialog(
              content: Text(l10nOf(context).uiChatDeleted73DC61),
            );
          }
          final others = [
            for (final peer in controller.deltaChats.peers.values)
              if (peer.key != null &&
                  !current.members.contains(peer.fingerprint))
                peer,
          ];
          return AlertDialog(
            title: Text(
              l10nOf(
                context,
              ).uiValueMembersCEF563((current.members.length + 1)),
            ),
            content: SizedBox(
              width: 360,
              child: ListView(
                shrinkWrap: true,
                children: [
                  ListTile(title: Text(l10nOf(context).uiYou905CB3)),
                  for (final member in current.members)
                    ListTile(
                      title: Text(controller.deltaName(member)),
                      subtitle: Text(
                        controller.deltaChats.peers[member]?.verified ?? false
                            ? l10nOf(context).uiVerifiedEC734B
                            : controller.deltaChats.peers[member]?.addr ?? '',
                      ),
                      trailing: current.left
                          ? null
                          : IconButton(
                              tooltip: l10nOf(context).uiRemoveE96390,
                              icon: const Icon(Icons.person_remove_outlined),
                              onPressed: () => _act(
                                () => controller.removeDeltaGroupMember(
                                  chat.key,
                                  member,
                                ),
                                dialog: context,
                              ),
                            ),
                    ),
                  if (!current.left)
                    for (final peer in others)
                      ListTile(
                        leading: const Icon(Icons.person_add_outlined),
                        title: Text(
                          l10nOf(context).uiAddValueF546E5(
                            (peer.name ?? peer.addr).toString(),
                          ),
                        ),
                        onTap: () => _act(
                          () => controller.addDeltaGroupMember(
                            chat.key,
                            peer.fingerprint,
                          ),
                          dialog: context,
                        ),
                      ),
                ],
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(l10nOf(context).uiDoneE9B450),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final controller = widget.controller;
        final chat = _current
            ? controller.deltaChats.chats[widget.chatKey]
            : null;
        if (chat == null) {
          return Scaffold(
            appBar: AppBar(),
            body: Center(child: Text(l10nOf(context).uiChatDeleted73DC61)),
          );
        }
        if (!identical(_rendered, chat)) {
          _rendered = chat;
          _readWanted =
              chat.unread > 0 ||
              chat.messages.any((message) => message.wantsReceipt);
        }
        if (allContainingRoutesCurrent(context)) {
          _scheduleRead();
        } else {
          // A nested inbox may only regain focus when a root dialog closes.
          FocusScope.of(context);
        }
        final peer = chat.isGroup
            ? null
            : controller.deltaChats.peers[chat.key];
        final waiting =
            controller.deltaChats.joins.any(
              (join) =>
                  join.fingerprint == chat.key ||
                  (chat.groupId != null && join.groupId == chat.groupId),
            ) ||
            (peer != null && peer.key == null);
        return Scaffold(
          appBar: courierRoomHeader(
            context,
            title: deltaChatTitle(controller, chat),
            network: 'Delta Chat',
            seed: 'deltaChat:${chat.key}',
            avatar: deltaListAvatar(controller, 'deltaChat:${chat.key}'),
            badge: peer?.verified == true
                ? Tooltip(
                    message: l10nOf(context).uiVerifiedWithAnInviteBD826F,
                    child: const Icon(Icons.verified_user, size: 18),
                  )
                : null,
            actions: [
              if (chat.isGroup && !chat.left) ...[
                IconButton(
                  tooltip: l10nOf(context).uiMembers1CB449,
                  icon: const Icon(Icons.group_outlined),
                  onPressed: () => _members(chat),
                ),
                IconButton(
                  tooltip: l10nOf(context).uiGroupInviteD64669,
                  icon: const Icon(Icons.qr_code),
                  onPressed: () => _act(() async {
                    final link = await controller.deltaGroupInviteLink(
                      chat.key,
                    );
                    if (context.mounted &&
                        _canAct &&
                        controller.deltaChats.chats[chat.key]?.left == false) {
                      showDeltaInviteQr(
                        context,
                        'Invite to ${deltaChatTitle(controller, chat)}',
                        link,
                      );
                    }
                  }),
                ),
              ],
              PopupMenuButton<String>(
                onSelected: (action) => _act(() async {
                  switch (action) {
                    case 'leave':
                      await controller.leaveDeltaGroup(chat.key);
                    case 'delete':
                      final owner = controller.deltaChatOwner;
                      await controller.deleteDeltaChat(chat.key);
                      if (context.mounted &&
                          _visible(context) &&
                          identical(owner, controller.deltaChatOwner) &&
                          !controller.deltaChats.chats.containsKey(chat.key)) {
                        Navigator.of(context).pop();
                      }
                  }
                }),
                itemBuilder: (context) => [
                  if (chat.isGroup && !chat.left)
                    PopupMenuItem(
                      value: 'leave',
                      child: Text(l10nOf(context).uiLeaveGroup925789),
                    ),
                  PopupMenuItem(
                    value: 'delete',
                    child: Text(l10nOf(context).uiDeleteChatDB9121),
                  ),
                ],
              ),
            ],
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  waiting
                      ? l10nOf(context).uiWaitingForTheInviteTo1C712D
                      : chat.kept
                      ? l10nOf(context).uiEncryptedWithOpenPGPDeltaChat9C6326
                      : l10nOf(context).uiARequestFromSomeoneYouAE0967,
                ),
              ),
              Expanded(
                child: ListView.builder(
                  controller: _scroll,
                  reverse: true,
                  padding: courierHistoryInsets,
                  itemCount: chat.messages.length,
                  itemBuilder: (context, index) {
                    final message =
                        chat.messages[chat.messages.length - 1 - index];
                    if (message.info) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Center(
                          child: Text(
                            message.text,
                            style: theme.textTheme.labelMedium,
                          ),
                        ),
                      );
                    }
                    final position = chat.messages.length - 1 - index;
                    return CourierRoomBubble(
                      key: ObjectKey(message),
                      outgoing: message.outgoing,
                      sender: chat.isGroup && !message.outgoing
                          ? controller.deltaName(message.author)
                          : null,
                      time: message.at,
                      previousTime: position == 0
                          ? null
                          : chat.messages[position - 1].at,

                      trailing: [
                        if (message.editedAt != null)
                          Text(l10nOf(context).xmppEdited),
                        if (message.outgoing)
                          Text(switch (message.state) {
                            DeltaMessageState.read => l10nOf(
                              context,
                            ).uiReadA7AFDD,
                            DeltaMessageState.failed => l10nOf(
                              context,
                            ).uiNotSentBE2B9D,
                            DeltaMessageState.sent => l10nOf(
                              context,
                            ).uiSent27E770,
                          }),
                      ],
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (message.deleted)
                            Text(l10nOf(context).uiMessageDeleted3271A7)
                          else ...[
                            if (message.text.isNotEmpty)
                              LinkedText(
                                message.text,
                                openUrl: widget.controller.openExternalUrl,
                              ),
                            if (message.pending != null)
                              Text(
                                '${message.pending!.name}, ${(message.pending!.size / (1024 * 1024)).toStringAsFixed(1)} MB, '
                                '${message.pendingExpired(DateTime.now()) ? 'not received' : 'downloading…'}',
                              ),
                            for (final attachment in message.attachments)
                              buildDeltaAttachment(
                                context,
                                controller,
                                attachment,
                                message.outgoing,
                              ),
                            if (message.reactions.values.any(
                              (v) => v.isNotEmpty,
                            ))
                              Wrap(
                                spacing: 4,
                                children: [
                                  for (final emoji
                                      in message.reactions.values
                                          .where((v) => v.isNotEmpty)
                                          .toSet())
                                    Chip(
                                      label: Text(
                                        '$emoji ${message.reactions.values.where((v) => v == emoji).length}',
                                      ),
                                    ),
                                ],
                              ),
                            if (!chat.left)
                              DeltaMessageMenu(
                                controller: controller,
                                chat: chat,
                                message: message,
                                act: _act,
                              ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              CourierComposer(
                controller: _composer,
                onSend: _sending || chat.left ? null : _send,
                fieldKey: const ValueKey('delta-composer'),
                enabled: !chat.left,
                leading: [
                  PopupMenuButton<bool>(
                    tooltip: l10nOf(context).deltaAttach,
                    enabled: !chat.left && !_sending,
                    icon: const Icon(Icons.attach_file),
                    itemBuilder: (_) => [
                      const PopupMenuItem(value: false, child: Text('File')),
                      const PopupMenuItem(
                        value: true,
                        child: Text('Photo or video'),
                      ),
                    ],
                    onSelected: _attach,
                  ),
                ],
                trailing: [
                  DeltaVoiceComposer(
                    controller: controller,
                    chatKey: chat.key,
                    enabled: !chat.left && !_sending,
                    act: _act,
                  ),
                ],
                hint: chat.left
                    ? l10nOf(context).uiYouAreNotInThisCF5BD5
                    : l10nOf(context).uiMessage68F414,
              ),
            ],
          ),
        );
      },
    );
  }
}

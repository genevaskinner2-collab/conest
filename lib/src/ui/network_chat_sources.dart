import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../bitchat_chats.dart';
import '../messenger_controller.dart';
import '../conest_theme.dart';
import '../discord/discord_client.dart';
import '../models.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_models.dart';
import 'bitchat_chats_screen.dart';
import 'delta_chats_screen.dart';
import 'matrix_room_screen.dart';
import 'nostr_chats_screen.dart';
import 'radio_chats_screen.dart';
import 'route_visibility.dart';
import 'discord_chats_screen.dart';
import 'discord_directory_screen.dart';
import 'telegram_chats_screen.dart';
import 'xmpp_chats_screen.dart';
import '../radio_chats.dart';

bool _canOpen(BuildContext context) {
  final state = WidgetsBinding.instance.lifecycleState;
  return context.mounted &&
      (state == null || state == AppLifecycleState.resumed) &&
      TickerMode.valuesOf(context).enabled &&
      allContainingRoutesCurrent(context);
}

/// A chat on another network, as the chat list shows it.
class NetworkChat {
  const NetworkChat({
    required this.network,
    required this.id,
    required this.title,
    required String preview,
    bool Function()? previewVisible,
    required void Function(BuildContext) open,
    bool Function()? current,
    this.session,
    this.at,
    this.unread = 0,
    this.isGroup = false,
    this.memberCount = 0,
    String Function()? searchText,
    Iterable<String> Function()? messages,
  }) : _preview = preview,
       _open = open,
       _current = current,
       _searchText = searchText,
       _messages = messages,
       _previewVisible = previewVisible;

  /// The [NetworkChatSource.id] it comes from.
  final String network;

  /// Unique within the account on this network.
  final String id;

  /// A new session can reuse chat IDs, even when returning to the same user.
  final Object? session;
  final String title;
  final String _preview;
  final bool Function()? _previewVisible;
  final bool Function()? _current;
  bool get _available => _current?.call() ?? true;
  String get preview =>
      _available && (_previewVisible?.call() ?? true) ? _preview : '';
  final DateTime? at;
  final int unread;
  final bool isGroup;
  final int memberCount;

  /// What a search also looks through (message texts), built only when
  /// searching.
  final String Function()? _searchText;
  final Iterable<String> Function()? _messages;
  String Function()? get searchText =>
      _searchText == null && _messages == null ? null : _readText;
  String _readText() => _available
      ? _messages?.call().join('\n') ?? _searchText?.call() ?? ''
      : '';

  bool matches(String query) {
    if (!_available) return false;
    if (query.isEmpty || title.toLowerCase().contains(query)) return true;
    // Preserve multiline searches across messages. Ordinary queries can
    // stop on the first hit without joining an entire room's history.
    final messages = _messages;
    if (messages != null && !query.contains('\n')) {
      return messages().any((text) => text.toLowerCase().contains(query));
    }
    return _readText().toLowerCase().contains(query);
  }

  final void Function(BuildContext) _open;
  void open(BuildContext context) {
    if (_current != null && (!_available || !_canOpen(context))) return;
    _open(context);
  }
}

/// One network whose chats the chat list can show beside Conest's.
abstract class NetworkChatSource {
  const NetworkChatSource();

  /// A stable id, used for filters and the "show in chat list" setting.
  String get id;

  /// The name in chips and badges.
  String get label;

  /// Whether it has chats to show right now (signed in, turned on).
  bool get active;

  List<NetworkChat> chats([BuildContext? context]);
}

/// The networks available to [controller], whether shown or not.
List<NetworkChatSource> networkChatSources(
  MessengerController controller,
  ConestPalette palette, {
  bool canaryFeatures = false,
  bool Function()? discordOwnerCurrent,
  ValueNotifier<Object>? discordView,
}) => [
  MatrixChatSource(controller, palette, ownerCurrent: discordOwnerCurrent),
  NostrChatSource(controller),
  DeltaChatSource(controller, ownerCurrent: discordOwnerCurrent),
  XmppChatSource(controller, ownerCurrent: discordOwnerCurrent),
  TelegramChatSource(
    controller,
    canaryFeatures: canaryFeatures,
    ownerCurrent: discordOwnerCurrent,
  ),
  DiscordChatSource(
    controller,
    ownerCurrent: discordOwnerCurrent,
    view: discordView,
  ),
  TelegramBridgeChatSource(controller, ownerCurrent: discordOwnerCurrent),
  BitchatChatSource(controller),
  RadioChatSource(
    'meshcore',
    meshCoreChatsAccess(controller),
    () => controller.meshCoreAppMessages,
    controller,
  ),
  RadioChatSource(
    'meshtastic',
    meshtasticChatsAccess(controller),
    () => controller.meshtasticAppMessages,
    controller,
  ),
];

/// A radio's app chats (Meshtastic, MeshCore).
class RadioChatSource extends NetworkChatSource {
  const RadioChatSource(this.id, this.access, this._active, this.controller);

  @override
  final String id;
  final RadioChatsAccess access;
  final bool Function() _active;
  final MessengerController controller;

  @override
  String get label => access.network;

  @override
  bool get active => _active();

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    if (!active) return const [];
    final chats = access.chats();
    return [
      for (final MapEntry(key: key, value: messages) in chats.chats.entries)
        NetworkChat(
          network: id,
          id: key,
          title: access.title(key),
          preview: messages.lastOrNull?.text ?? l10nOf(context).uiNewChat009BF6,
          at: messages.lastOrNull?.at.toLocal(),
          unread: chats.unread[key] ?? 0,
          isGroup: RadioChats.isChannel(key),
          searchText: () => messages.map((message) => message.text).join('\n'),
          open: (context) => openRadioChat(context, controller, access, key),
        ),
    ];
  }
}

/// Nostr private chats (NIP-17).
class NostrChatSource extends NetworkChatSource {
  const NostrChatSource(this.controller);

  final MessengerController controller;

  @override
  String get id => 'nostr';

  @override
  String get label => 'Nostr';

  @override
  bool get active =>
      controller.conestActive && controller.nostrDirectConfig != null;

  @override
  List<NetworkChat> chats([BuildContext? context]) => [
    if (active)
      for (final chat in controller.nostrChats.chats.values)
        NetworkChat(
          network: id,
          id: chat.key,
          title: nostrChatTitle(controller, chat),
          preview:
              chat.messages.lastOrNull?.text ?? l10nOf(context).uiNewChat009BF6,
          at: chat.messages.lastOrNull?.at.toLocal(),
          unread: chat.unread,
          isGroup: chat.isGroup,
          memberCount: chat.isGroup ? chat.people.length + 1 : 0,
          searchText: () =>
              chat.messages.map((message) => message.text).join('\n'),
          open: (context) => openNostrChat(context, controller, chat.key),
        ),
  ];
}

/// Delta Chat chats over the email account.
class DeltaChatSource extends NetworkChatSource {
  const DeltaChatSource(this.controller, {this.ownerCurrent});

  final MessengerController controller;
  final bool Function()? ownerCurrent;

  @override
  String get id => 'deltaChat';

  @override
  String get label => 'Delta Chat';

  @override
  bool get active =>
      controller.conestActive && controller.deltaChatOwner != null;

  @override
  List<NetworkChat> chats([BuildContext? context]) => [
    if (active)
      for (final chat in controller.deltaChats.chats.values)
        () {
          final key = chat.key;
          final session = deltaChatSession(controller, key);
          final last = chat.messages.lastOrNull;
          bool current() =>
              session != null &&
              (ownerCurrent?.call() ?? true) &&
              identical(deltaChatSession(controller, key), session) &&
              controller.showsChatNetwork(id);
          return NetworkChat(
            network: id,
            id: key,
            session: session,
            current: current,
            title: deltaChatTitle(controller, chat),
            preview:
                last?.preview(DateTime.now()) ??
                l10nOf(context).uiNewChat009BF6,
            previewVisible: () => identical(
              controller.deltaChats.chats[key]?.messages.lastOrNull,
              last,
            ),
            at: last?.at.toLocal(),
            unread: chat.unread,
            isGroup: chat.isGroup,
            memberCount: chat.isGroup ? chat.members.length + 1 : 0,
            messages: () =>
                controller.deltaChats.chats[key]?.messages.map((m) => m.text) ??
                const [],
            open: (context) =>
                openDeltaChat(context, controller, key, ownerCurrent: current),
          );
        }(),
  ];
}

/// XMPP chats: people, requests and group chats (M51).
class XmppChatSource extends NetworkChatSource {
  const XmppChatSource(this.controller, {this.ownerCurrent});

  final MessengerController controller;
  final bool Function()? ownerCurrent;

  @override
  String get id => 'xmpp';

  @override
  String get label => 'XMPP';

  @override
  bool get active => controller.xmppChatClient?.readGeneration != null;

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    final login = XmppChatLogin.of(controller);
    if (login == null) return const [];
    return [
      for (final chat in controller.xmppChats.chats.values)
        () {
          final jid = chat.jid;
          final incarnation = chat.incarnation;
          final last = chat.messages.lastOrNull;
          final revision = last?.revision;
          bool current() =>
              (ownerCurrent?.call() ?? true) &&
              login.current(controller) &&
              identical(
                controller.xmppChats.chats[jid]?.incarnation,
                incarnation,
              ) &&
              controller.showsChatNetwork(id);
          return NetworkChat(
            network: id,
            id: jid,
            session: login.sessionOf(chat),
            current: current,
            title: xmppChatTitle(controller, chat),
            preview: xmppPreview(context, last),
            previewVisible: () => identical(
              controller.xmppChats.chats[jid]?.messages.lastOrNull?.revision,
              revision,
            ),
            at: last?.at.toLocal(),
            unread: chat.unread,
            isGroup: chat.room,
            messages: () =>
                controller.xmppChats.chats[jid]?.messages.map((m) => m.text) ??
                const [],
            open: (context) =>
                openXmppChat(context, controller, jid, ownerCurrent: current),
          );
        }(),
    ];
  }
}

/// Telegram chats relayed from another of the account's devices (M30).
class TelegramBridgeChatSource extends NetworkChatSource {
  const TelegramBridgeChatSource(this.controller, {this.ownerCurrent});

  final MessengerController controller;
  final bool Function()? ownerCurrent;

  @override
  String get id => 'telegram-bridge';

  @override
  String get label => 'Telegram';

  @override
  bool get active =>
      controller.telegram.client?.auth != TgAuth.ready &&
      controller.telegramBridgeInbox.chats.isNotEmpty;

  @override
  List<NetworkChat> chats([BuildContext? context]) => [
    if (active)
      for (final chat in controller.telegramBridgeInbox.chats.values)
        () {
          final last = chat.messages.lastOrNull;
          return NetworkChat(
            network: id,
            id: chat.id,
            session: chat,
            current: () =>
                (ownerCurrent?.call() ?? true) &&
                active &&
                identical(
                  controller.telegramBridgeInbox.chats[chat.id],
                  chat,
                ) &&
                controller.showsChatNetwork(id),
            title: chat.saved ? l10nOf(context).telegramSaved : chat.title,
            preview: last?.text ?? '',
            previewVisible: () => identical(chat.messages.lastOrNull, last),
            at: last?.at.toLocal(),
            unread: chat.unread,
            messages: () => chat.messages.map((m) => m.text),
            open: (context) => unawaited(
              Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => TelegramBridgedChatScreen(
                    controller: controller,
                    chatId: chat.id,
                    expectedChat: chat,
                  ),
                ),
              ),
            ),
          );
        }(),
  ];
}

/// The user's Discord direct messages (M31), when the opt-in client is on.
class DiscordChatSource extends NetworkChatSource {
  const DiscordChatSource(this.controller, {this.ownerCurrent, this.view});

  final ValueNotifier<Object>? view;

  final bool Function()? ownerCurrent;

  final MessengerController controller;

  @override
  String get id => 'discord';

  @override
  String get label => 'Discord';

  @override
  bool get active =>
      controller.discord.client?.signedIn == true ||
      controller.discord.oauth.directory != null;

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    final client = controller.discord.client;
    if (client == null) {
      return discordDirectoryEntries(controller, ownerCurrent: ownerCurrent, view: view);
    }
    if (!active) return const [];
    final actor = client.selfId;
    final lifetime = view?.value;
    final channels = client.dms;
    return [
      for (final (index, channel) in channels.indexed)
        () {
          final last = client.messagesOf(channel.id).lastOrNull;
          bool current() =>
              identical(view?.value, lifetime) &&
              (ownerCurrent?.call() ?? true) &&
              identical(controller.discord.client, client) &&
              client.signedIn &&
              client.selfId == actor &&
              identical(client.dms, channels) &&
              index < channels.length &&
              identical(channels[index], channel) &&
              controller.showsChatNetwork(id);
          return NetworkChat(
            network: id,
            id: channel.id,
            session: client,
            current: current,
            title: discordChannelTitle(channel),
            preview: last?.text ?? '',
            previewVisible: () =>
                identical(client.messagesOf(channel.id).lastOrNull, last),
            isGroup: channel.kind == DcChannelKind.groupDm,
            open: (context) => openDiscordChannel(
              context,
              controller,
              channel,
              view: view,
              ownerCurrent: current,
            ),
          );
        }(),
    ];
  }
}

/// The user's Telegram chats (M30), when the client is signed in.
class TelegramChatSource extends NetworkChatSource {
  const TelegramChatSource(
    this.controller, {
    this.canaryFeatures = false,
    this.ownerCurrent,
  });

  final MessengerController controller;
  final bool canaryFeatures;
  final bool Function()? ownerCurrent;

  @override
  String get id => 'telegram';

  @override
  String get label => 'Telegram';

  @override
  bool get active => controller.telegram.client?.auth == TgAuth.ready;

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    final client = controller.telegram.client;
    final login = client?.bridgeLogin;
    if (client == null || login == null) return const [];
    final actor = client.selfUserId;
    return [
      for (final chat in client.chatList())
        () {
          final last = chat.lastMessage;
          bool current() =>
              (ownerCurrent?.call() ?? true) &&
              identical(controller.telegram.client, client) &&
              identical(login, client.bridgeLogin) &&
              identical(client.chats[chat.id], chat) &&
              chat.orders.containsKey('main') &&
              controller.showsChatNetwork(id);
          return NetworkChat(
            network: id,
            id: '${chat.id}',
            session: login,
            current: current,
            title: telegramChatTitle(context, chat),
            preview: telegramPreview(context, last),
            previewVisible: () => client.showsPreview(login, chat, last),
            at: last?.date.toLocal(),
            unread: chat.unread,
            isGroup:
                chat.kind == TgChatKind.group ||
                chat.kind == TgChatKind.channel,
            messages: () => client
                .messagesOf(chat.id)
                .map((message) => message.content.text),
            open: (context) => openTelegramChat(
              context,
              controller,
              chat.id,
              client: client,
              actor: actor,
              expectedLogin: login,
              canaryFeatures: canaryFeatures,
            ),
          );
        }(),
    ];
  }
}

/// Matrix rooms and DMs from the full Matrix client.
class MatrixChatSource extends NetworkChatSource {
  const MatrixChatSource(this.controller, this.palette, {this.ownerCurrent});

  final MessengerController controller;
  final ConestPalette palette;
  final bool Function()? ownerCurrent;

  @override
  String get id => 'matrix';

  @override
  String get label => 'Matrix';

  @override
  bool get active =>
      controller.appMode != AppMode.conest &&
      controller.matrixClient?.sessionIncarnation != null;

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    final matrix = controller.matrixClient;
    final login = matrix?.sessionIncarnation;
    if (matrix == null || login == null || !active) return const [];
    return [
      for (final room in matrix.orderedRooms)
        () {
          final incarnation = matrix.roomIncarnation(room.roomId);
          final last = room.invited ? null : matrix.lastVisible(room.roomId);
          final revision = last?.contentRevision;
          bool current() =>
              (ownerCurrent?.call() ?? true) &&
              identical(controller.matrixClient, matrix) &&
              identical(matrix.sessionIncarnation, login) &&
              incarnation != null &&
              identical(matrix.roomIncarnation(room.roomId), incarnation) &&
              controller.appMode != AppMode.conest &&
              controller.showsChatNetwork(id);
          return NetworkChat(
            network: id,
            id: room.roomId,
            // Membership survives summary updates but not leaving and
            // rejoining a room, even with the same user and room IDs.
            session: incarnation,
            current: current,
            title: room.invited
                ? l10nOf(
                    context,
                  ).uiInvitationValue6F0633((room.name).toString())
                : room.name,
            preview: room.invited
                ? l10nOf(context).uiMatrixInvitation525106
                : last == null
                ? (room.encrypted
                      ? l10nOf(context).networkEncryptedMatrixChat
                      : l10nOf(context).networkMatrixChat)
                : matrixPreview(last),
            previewVisible: () =>
                room.invited ||
                (revision == last?.contentRevision &&
                    identical(matrix.lastVisible(room.roomId), last)),
            at: last?.timestamp.toLocal(),
            unread: room.unread,
            isGroup: !room.direct,
            memberCount: room.direct ? 0 : room.members,
            messages: room.invited
                ? null
                : () =>
                      matrix
                          .loadedTimeline(room.roomId)
                          ?.visibleBodies(
                            showMembership: matrix.showMembershipEvents,
                          ) ??
                      const [],
            open: (context) {
              bool? admitted;
              unawaited(
                Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (context) =>
                        (admitted ??= current() && _canOpen(context))
                        ? MatrixRoomScreen(
                            client: matrix,
                            roomId: room.roomId,
                            palette: palette,
                          )
                        : Scaffold(
                            appBar: AppBar(),
                            body: Center(
                              child: Text(l10nOf(context).xmppChatGone),
                            ),
                          ),
                  ),
                ),
              );
            },
          );
        }(),
    ];
  }
}

/// bitchat's mesh chat and private chats with bitchat users nearby.
class BitchatChatSource extends NetworkChatSource {
  const BitchatChatSource(this.controller);

  final MessengerController controller;

  @override
  String get id => 'bitchat';

  @override
  String get label => 'bitchat';

  @override
  bool get active => controller.bitchatCarrierConfig != null;

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    if (!active) return const [];
    final chats = controller.bitchatChats;
    final nearby = {
      for (final peer in controller.bitchatNearbyPeers)
        peer.peerId: peer.nickname,
    };
    String name(String peer) =>
        nearby[peer] ?? chats.nicknameOf(peer) ?? peer.substring(0, 8);
    return [
      NetworkChat(
        network: id,
        id: BitchatChats.meshKey,
        title: l10nOf(context).uiMeshChatNearbyA35A63,
        preview: chats.mesh.isEmpty
            ? l10nOf(context).networkEveryoneBluetooth
            : l10nOf(context).uiValueValue6EF45D(
                (chats.mesh.last.outgoing
                        ? l10nOf(context).uiYou905CB3
                        : chats.mesh.last.nickname)
                    .toString(),
                (chats.mesh.last.text).toString(),
              ),
        at: chats.mesh.lastOrNull?.at.toLocal(),
        unread: chats.unread[BitchatChats.meshKey] ?? 0,
        isGroup: true,
        memberCount: nearby.length,
        searchText: () => chats.mesh.map((message) => message.text).join('\n'),
        open: (context) => openBitchatChat(
          context,
          controller,
          BitchatChats.meshKey,
          'Mesh chat',
        ),
      ),
      for (final MapEntry(key: peer, value: messages) in chats.direct.entries)
        NetworkChat(
          network: id,
          id: peer,
          title: name(peer),
          preview: messages.last.text,
          at: messages.last.at.toLocal(),
          unread: chats.unread[peer] ?? 0,
          searchText: () => messages.map((message) => message.text).join('\n'),
          open: (context) =>
              openBitchatChat(context, controller, peer, name(peer)),
        ),
    ];
  }
}

/// Settings: which networks' chats the chat list shows beside Conest's.
class NetworkChatsSettings extends StatelessWidget {
  const NetworkChatsSettings({
    super.key,
    required this.controller,
    required this.palette,
  });

  final MessengerController controller;
  final ConestPalette palette;

  @override
  Widget build(BuildContext context) {
    final sources = [
      for (final source in networkChatSources(controller, palette))
        if (source.active) source,
    ];
    if (sources.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Text(
          l10nOf(context).uiChatsFromOtherNetworks13CDCD,
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        for (final source in sources)
          SwitchListTile.adaptive(
            key: ValueKey('network-chats-${source.id}'),
            contentPadding: EdgeInsets.zero,
            title: Text(
              l10nOf(
                context,
              ).uiShowValueChatsInTheBC0E41((source.label).toString()),
            ),
            subtitle: Text(l10nOf(context).uiWithAFilterOfTheir4FD18E),
            value: controller.showsChatNetwork(source.id),
            onChanged: (value) =>
                unawaited(controller.setShowsChatNetwork(source.id, value)),
          ),
      ],
    );
  }
}

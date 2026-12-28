import '../app_locales.dart';
import 'dart:async';

import 'package:flutter/material.dart';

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
import 'discord_chats_screen.dart';
import 'telegram_chats_screen.dart';
import 'xmpp_chats_screen.dart';
import '../radio_chats.dart';

/// A chat on another network, as the chat list shows it.
class NetworkChat {
  const NetworkChat({
    required this.network,
    required this.id,
    required this.title,
    required String preview,
    bool Function()? previewVisible,
    required this.open,
    this.session,
    this.at,
    this.unread = 0,
    this.isGroup = false,
    this.memberCount = 0,
    this.searchText,
  }) : _preview = preview,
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
  String get preview => (_previewVisible?.call() ?? true) ? _preview : '';
  final DateTime? at;
  final int unread;
  final bool isGroup;
  final int memberCount;

  /// What a search also looks through (message texts), built only when
  /// searching.
  final String Function()? searchText;
  final void Function(BuildContext context) open;

  bool matches(String query) =>
      query.isEmpty ||
      title.toLowerCase().contains(query) ||
      (searchText?.call().toLowerCase().contains(query) ?? false);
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
  MatrixChatSource(controller, palette),
  NostrChatSource(controller),
  DeltaChatSource(controller),
  XmppChatSource(controller),
  TelegramChatSource(controller, canaryFeatures: canaryFeatures),
  DiscordChatSource(
    controller,
    ownerCurrent: discordOwnerCurrent,
    view: discordView,
  ),
  TelegramBridgeChatSource(controller),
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
  const DeltaChatSource(this.controller);

  final MessengerController controller;

  @override
  String get id => 'deltaChat';

  @override
  String get label => 'Delta Chat';

  @override
  bool get active => controller.conestActive && controller.deltaChatEnabled;

  @override
  List<NetworkChat> chats([BuildContext? context]) => [
    if (active)
      for (final chat in controller.deltaChats.chats.values)
        NetworkChat(
          network: id,
          id: chat.key,
          title: deltaChatTitle(controller, chat),
          preview:
              chat.messages.lastOrNull?.preview(DateTime.now()) ??
              l10nOf(context).uiNewChat009BF6,
          at: chat.messages.lastOrNull?.at.toLocal(),
          unread: chat.unread,
          isGroup: chat.isGroup,
          memberCount: chat.isGroup ? chat.members.length + 1 : 0,
          searchText: () =>
              chat.messages.map((message) => message.text).join('\n'),
          open: (context) => openDeltaChat(context, controller, chat.key),
        ),
  ];
}

/// XMPP chats: people, requests and group chats (M51).
class XmppChatSource extends NetworkChatSource {
  const XmppChatSource(this.controller);

  final MessengerController controller;

  @override
  String get id => 'xmpp';

  @override
  String get label => 'XMPP';

  @override
  bool get active => controller.xmppChatClient != null;

  @override
  List<NetworkChat> chats([BuildContext? context]) => [
    if (active)
      for (final chat in controller.xmppChats.chats.values)
        NetworkChat(
          network: id,
          id: chat.jid,
          title: xmppChatTitle(controller, chat),
          preview: xmppPreview(context, chat.messages.lastOrNull),
          at: chat.messages.lastOrNull?.at.toLocal(),
          unread: chat.unread,
          isGroup: chat.room,
          searchText: () =>
              chat.messages.map((message) => message.text).join('\n'),
          open: (context) => openXmppChat(context, controller, chat.jid),
        ),
  ];
}

/// Telegram chats relayed from another of the account's devices (M30).
class TelegramBridgeChatSource extends NetworkChatSource {
  const TelegramBridgeChatSource(this.controller);

  final MessengerController controller;

  @override
  String get id => 'telegram-bridge';

  @override
  String get label => 'Telegram';

  @override
  bool get active => controller.telegram.client?.auth != TgAuth.ready &&
      controller.telegramBridgeInbox.chats.isNotEmpty;

  @override
  List<NetworkChat> chats([BuildContext? context]) => [
    if (active)
    for (final chat in controller.telegramBridgeInbox.chats.values)
      NetworkChat(
        network: id,
        id: chat.id,
        title: chat.saved ? l10nOf(context).telegramSaved : chat.title,
        preview: chat.messages.lastOrNull?.text ?? '',
        at: chat.messages.lastOrNull?.at.toLocal(),
        unread: chat.unread,
        searchText: () => chat.messages.map((m) => m.text).join('\n'),
        open: (context) {
          if (!active ||
              !identical(controller.telegramBridgeInbox.chats[chat.id], chat)) {
            return;
          }
          unawaited(
            Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => TelegramBridgedChatScreen(
                  controller: controller,
                  chatId: chat.id,
                  expectedChat: chat,
                ),
              ),
            ),
          );
        },
      ),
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
  bool get active => controller.discord.client?.signedIn ?? false;

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    final client = controller.discord.client;
    if (client == null || !active) return const [];
    final actor = client.selfId;
    final lifetime = view?.value;
    return [
      for (final channel in client.dms)
        NetworkChat(
          network: id,
          id: channel.id,
          title: discordChannelTitle(channel),
          preview: client.messagesOf(channel.id).lastOrNull?.text ?? '',
          isGroup: channel.kind == DcChannelKind.groupDm,
          open: (context) => openDiscordChannel(
            context,
            controller,
            channel,
            view: view,
            ownerCurrent: () =>
                identical(view?.value, lifetime) &&
                identical(controller.discord.client, client) &&
                client.selfId == actor &&
                (ownerCurrent?.call() ?? true),
          ),
        ),
    ];
  }
}

/// The user's Telegram chats (M30), when the client is signed in.
class TelegramChatSource extends NetworkChatSource {
  const TelegramChatSource(this.controller, {this.canaryFeatures = false});

  final MessengerController controller;
  final bool canaryFeatures;

  @override
  String get id => 'telegram';

  @override
  String get label => 'Telegram';

  @override
  bool get active => controller.telegram.client?.auth == TgAuth.ready;

  bool Function() _previewCheck(
    TelegramClient client,
    TelegramBridgeLogin? login,
    TgChat chat,
    TgMessage? last,
  ) => () =>
      identical(controller.telegram.client, client) &&
      client.showsPreview(login, chat, last);

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    final client = controller.telegram.client;
    if (client == null || !active) return const [];
    final actor = client.selfUserId;
    final login = client.bridgeLogin;
    return [
      for (final chat in client.chatList())
        NetworkChat(
          network: id,
          id: '${chat.id}',
          session: login ?? client,
          title: telegramChatTitle(context, chat),
          preview: telegramPreview(context, chat.lastMessage),
          previewVisible: _previewCheck(client, login, chat, chat.lastMessage),
          at: chat.lastMessage?.date.toLocal(),
          unread: chat.unread,
          isGroup:
              chat.kind == TgChatKind.group || chat.kind == TgChatKind.channel,
          searchText: () => client
              .messagesOf(chat.id)
              .map((message) => message.content.text)
              .join('\n'),
          open: (context) => openTelegramChat(
            context,
            controller,
            chat.id,
            client: client,
            actor: actor,
            expectedLogin: login,
            canaryFeatures: canaryFeatures,
          ),
        ),
    ];
  }
}

/// Matrix rooms and DMs from the full Matrix client.
class MatrixChatSource extends NetworkChatSource {
  const MatrixChatSource(this.controller, this.palette);

  final MessengerController controller;
  final ConestPalette palette;

  @override
  String get id => 'matrix';

  @override
  String get label => 'Matrix';

  @override
  bool get active =>
      controller.appMode != AppMode.conest &&
      (controller.matrixClient?.signedIn ?? false);

  @override
  List<NetworkChat> chats([BuildContext? context]) {
    final matrix = controller.matrixClient;
    if (matrix == null || !active) return const [];
    return [
      for (final room in matrix.rooms)
        () {
          final last = matrix.lastVisible(room.roomId);
          return NetworkChat(
            network: id,
            id: room.roomId,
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
            at: last?.timestamp.toLocal(),
            unread: room.unread,
            isGroup: !room.direct,
            memberCount: room.direct ? 0 : room.members,
            searchText: () => matrix
                .timeline(room.roomId)
                .items
                .map((item) => item.body)
                .join('\n'),
            open: (context) => unawaited(
              Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => MatrixRoomScreen(
                    client: matrix,
                    roomId: room.roomId,
                    palette: palette,
                  ),
                ),
              ),
            ),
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

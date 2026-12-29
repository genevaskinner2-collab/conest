part of 'telegram_client.dart';

final class TelegramRoomReview {
  TelegramRoomReview._(this.title, this.channel, Iterable<TelegramPeer> users)
    : members = List.unmodifiable(users);
  final String title;
  final bool channel;
  final List<TelegramPeer> members;
}

typedef TelegramRoomResult = ({TgChat? chat, List<TelegramPeer>? failed});

/// One explicit room creation. Uncertain replies consume the confirmation;
/// the caller can inspect its chat list without issuing a duplicate creation.
final class TelegramCreation {
  TelegramCreation(TelegramClient client, {required this.channel})
    : directory = TelegramDirectory(client);

  final TelegramDirectory directory;
  final bool channel;
  final _chosen = <int, TelegramPeer>{};
  TelegramRoomReview? _review;
  bool _sending = false;
  bool _submitted = false;
  bool get current => directory.current;
  bool get submitted => _submitted;
  List<TelegramPeer> get selected =>
      current ? List.unmodifiable(_chosen.values) : const [];

  bool choose(TelegramPeer peer, bool include) {
    if (channel || !current || _sending || _submitted) return false;
    if (include) {
      if (peer._chat != null ||
          !directory._peers.contains(peer) ||
          _chosen.length >= TelegramPolicy.contacts ||
          _chosen.containsKey(peer.userId)) {
        return false;
      }
      _chosen[peer.userId] = peer;
    } else {
      if (!identical(_chosen[peer.userId], peer)) return false;
      _chosen.remove(peer.userId);
    }
    _review = null;
    return true;
  }

  TelegramRoomReview? review(String input) {
    final title = input.trim();
    if (_sending ||
        _submitted ||
        !current ||
        title.isEmpty ||
        title.runes.length > 128 ||
        RegExp(r'[\x00-\x1f]').hasMatch(title)) {
      return null;
    }
    return _review = TelegramRoomReview._(title, channel, _chosen.values);
  }

  Future<bool> _contactCurrent(TelegramPeer peer) async {
    final user = await directory._client.engine.send({
      '@type': 'getUser',
      'user_id': peer.userId,
    });
    final type = user['type'];
    if (user['@type'] != 'user' ||
        tdDecimalInt(user['id']) != peer.userId ||
        user['is_contact'] != true ||
        type is! Map ||
        type['@type'] != 'userTypeRegular') {
      return false;
    }
    final label = [
      tdText(user['first_name'], 100),
      tdText(user['last_name'], 100),
    ].join(' ').trim();
    return label == peer.name;
  }

  Future<TelegramRoomResult?> createConfirmed(
    TelegramRoomReview review, {
    required bool Function() stillCurrent,
  }) async {
    bool valid() => current && identical(review, _review) && stillCurrent();
    if (_sending || _submitted || !valid()) return null;
    final client = directory._client;
    final actor = directory._login._actor;
    final ids = [for (final member in review.members) member.userId];
    if (TelegramInvites.failures(actor, ids, const []) == null ||
        (channel && ids.isNotEmpty)) {
      return null;
    }
    _sending = true;
    try {
      for (var start = 0; start < ids.length; start += 4) {
        final checked = await Future.wait(
          review.members.skip(start).take(4).map(_contactCurrent),
        );
        if (!valid() || checked.any((active) => !active)) return null;
      }
      final settings = await client.engine.send({
        '@type': 'getDefaultMessageAutoDeleteTime',
      });
      final seconds = tdDecimalInt(settings['time']);
      if (!valid() ||
          settings['@type'] != 'messageAutoDeleteTime' ||
          seconds == null ||
          seconds < 0 ||
          seconds > 365 * 86400 ||
          seconds % 86400 != 0) {
        return null;
      }
      _submitted = true;
      final answer = await client.engine.send({
        '@type': channel
            ? 'createNewSupergroupChat'
            : 'createNewBasicGroupChat',
        'title': review.title,
        'message_auto_delete_time': seconds,
        if (channel) ...{
          'is_forum': false,
          'is_channel': true,
          'description': '',
          'for_import': false,
        } else
          'user_ids': ids,
      });
      if (!valid()) return null;
      final id = tdDecimalInt(answer[channel ? 'id' : 'chat_id']);
      if (id == null ||
          id >= 0 ||
          answer['@type'] != (channel ? 'chat' : 'createdBasicGroupChat')) {
        return null;
      }
      final failed = channel
          ? <TelegramPeer>[]
          : _failed(answer, actor, ids, review.members);
      var chat = client.chats[id];
      if (chat == null) {
        try {
          final raw = channel
              ? answer
              : await client.engine.send({'@type': 'getChat', 'chat_id': id});
          if (!valid()) return null;
          final candidate = directory._parseChat(raw);
          if (candidate != null &&
              candidate.id == id &&
              candidate.kind ==
                  (channel ? TgChatKind.channel : TgChatKind.group) &&
              !client.chats.containsKey(id)) {
            client._storeChat(candidate);
          }
          chat = client.chats[id];
        } catch (_) {
          // The room already exists. Never create it again to recover a
          // missing chat snapshot.
        }
      }
      if (!valid()) return null;
      if (chat?.kind != (channel ? TgChatKind.channel : TgChatKind.group)) {
        chat = null;
      }
      return (chat: chat, failed: failed);
    } finally {
      _sending = false;
    }
  }

  static List<TelegramPeer>? _failed(
    Map answer,
    int actor,
    List<int> ids,
    List<TelegramPeer> members,
  ) {
    final report = answer['failed_to_add_members'];
    if (report == null && ids.isEmpty) return const [];
    if (report is! Map || report['@type'] != 'failedToAddMembers') return null;
    final rows = report['failed_to_add_members'];
    if (rows is! List || rows.length > ids.length) return null;
    final rejected = <int>[];
    for (final row in rows) {
      if (row is! Map || row['@type'] != 'failedToAddMember') return null;
      rejected.add(tdDecimalInt(row['user_id']) ?? 0);
    }
    final order = TelegramInvites.failures(actor, ids, rejected);
    return order == null ? null : [for (final i in order) members[i]];
  }
}

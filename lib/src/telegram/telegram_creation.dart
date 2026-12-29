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
    : directory = TelegramDirectory(client),
      _source = null,
      _title = null;

  TelegramCreation._adding(TelegramClient client, TelegramDirectory source)
    : _source = source,
      _title = source.group!.title,
      directory = TelegramDirectory(client),
      channel = false;

  final TelegramDirectory? _source;
  final String? _title;
  int _limit = TelegramPolicy.contacts;
  TgChat? get target => _source?.group;
  int get limit => _limit;

  /// Do not read contacts until Telegram confirms an active group and
  /// sufficient rights for this login. The same proof is requested again
  /// after the final review.
  static Future<TelegramCreation?> additions(
    TelegramClient client,
    TgChat group, {
    required bool Function() stillCurrent,
  }) async {
    if (group.kind != TgChatKind.group ||
        group.id >= 0 ||
        (group.basicGroupId > 0) == (group.supergroupId > 0) ||
        group.title.trim().isEmpty ||
        !stillCurrent()) {
      return null;
    }
    final source = client.memberDirectory(group);
    if (source == null) return null;
    source._guardInvites = true;
    final creator = TelegramCreation._adding(client, source);
    var accepted = false;
    try {
      final limit = await creator._capacity(stillCurrent);
      if (limit == 0 || !creator.current || !stillCurrent()) return null;
      creator._limit = limit;
      accepted = true;
      return creator;
    } finally {
      if (!accepted) creator.close();
    }
  }

  void close() {
    _source?.close();
    directory.close();
    _chosen.clear();
    _review = null;
  }

  Future<int> _capacity(bool Function() active) async {
    final group = target!;
    final client = directory._client;
    final actor = directory._login._actor;
    if (!current || !active()) return 0;
    final raw = await client.engine.send({
      '@type': 'getChat',
      'chat_id': group.id,
    });
    if (!current || !active()) return 0;
    final fresh = directory._parseChat(raw);
    if (fresh == null ||
        fresh.kind != TgChatKind.group ||
        fresh.id != group.id ||
        fresh.basicGroupId != group.basicGroupId ||
        fresh.supergroupId != group.supergroupId ||
        raw['title'] != _title) {
      return 0;
    }
    final me = await client.engine.send({
      '@type': 'getChatMember',
      'chat_id': group.id,
      'member_id': {'@type': 'messageSenderUser', 'user_id': actor},
    });
    if (!current || !active()) return 0;
    final member = TelegramMembers.parse(me);
    if (member == null || member.id != actor) return 0;
    bool permits(Object? data, String type) =>
        data is Map &&
        data['@type'] == type &&
        data['can_invite_users'] == true;
    final status = me['status'];
    final own =
        status is Map &&
        (member.role == TelegramRole.administrator
            ? permits(status['rights'], 'chatAdministratorRights')
            : permits(status['permissions'], 'chatPermissions'));
    return TelegramInvites.limit(
      group.supergroupId > 0,
      member.role,
      permits(raw['permissions'], 'chatPermissions'),
      own,
    );
  }

  final TelegramDirectory directory;
  final bool channel;
  final _chosen = <int, TelegramPeer>{};
  TelegramRoomReview? _review;
  bool _sending = false;
  bool _submitted = false;
  bool get current =>
      directory.current &&
      (_source == null ||
          ((_submitted || _source.current) &&
              identical(directory._client.chats[target!.id], target) &&
              target!.title == _title));
  bool get submitted => _submitted;
  List<TelegramPeer> get selected =>
      current ? List.unmodifiable(_chosen.values) : const [];

  bool choose(TelegramPeer peer, bool include) {
    if (channel || !current || _sending || _submitted) return false;
    if (include) {
      if (peer._chat != null ||
          !directory._peers.contains(peer) ||
          _chosen.length >= _limit ||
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
    final title = _title ?? input.trim();
    if (_sending ||
        _submitted ||
        !current ||
        (target != null && _chosen.isEmpty) ||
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
      if (target case final group?) {
        final capacity = await _capacity(valid);
        if (!valid() || ids.isEmpty || ids.length > capacity) return null;
        _submitted = true;
        // The add itself can immediately cause membership updates. It must
        // never enable another add under the previous confirmation.
        _source!.close();
        final answer = await client.engine.send({
          '@type': ids.length == 1 ? 'addChatMember' : 'addChatMembers',
          'chat_id': group.id,
          if (ids.length == 1) ...{
            'user_id': ids.single,
            'forward_limit': 0,
          } else
            'user_ids': ids,
        });
        if (!valid()) return null;
        return (
          chat: group,
          failed: _failed(
            {'failed_to_add_members': answer},
            actor,
            ids,
            review.members,
          ),
        );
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

part of 'telegram_client.dart';

/// One reviewed text poll, independent of any message draft or reply.
/// The exact filtered labels and posting identity must remain current.
final class TelegramPollReview {
  TelegramPollReview._(
    this._client,
    this._chat,
    this._login,
    this._name,
    this._input,
    this.fields,
  ) : title = _chat.title,
      account = _client.selfName;
  final TelegramClient _client;
  final TgChat _chat;
  final TelegramBridgeLogin _login;
  final Object _name;
  final List<String> _input;
  final List<String> fields;
  final String title;
  final String account;
  bool _used = false;
  bool get channel => _chat.kind == TgChatKind.channel;

  static bool available(TgChat chat) =>
      chat.id < 0 &&
      chat.id >= -TelegramPolicy.maxUser &&
      chat.title.trim().isNotEmpty &&
      chat.permits(TgContentKind.poll) &&
      chat.canPost &&
      (chat.kind == TgChatKind.group ||
          chat.kind == TgChatKind.channel && chat.channelAdministrator) &&
      ((chat.basicGroupId > 0 &&
              chat.supergroupId == 0 &&
              chat.kind == TgChatKind.group) ||
          (chat.supergroupId > 0 && chat.basicGroupId == 0));

  bool get current =>
      identical(_login, _client.bridgeLogin) &&
      identical(_name, _client.ownNameRevision) &&
      identical(_chat, _client.chats[_chat.id]) &&
      _chat.title == title &&
      available(_chat);

  static List<String>? _filter(TelegramClient client, List<String> items) {
    final labels = <String>[];
    for (final item in items) {
      final label = client.mods.outgoing(item)?.trim();
      if (label == null || label.length > 510) return null;
      labels.add(label);
    }
    return List.unmodifiable(labels);
  }

  static TelegramPollReview? prepare(
    TelegramClient client,
    TgChat chat,
    String question,
    String choices,
  ) {
    final login = client.bridgeLogin;
    final name = client.ownNameRevision;
    if (login == null ||
        name == null ||
        client.selfName.trim().isEmpty ||
        !identical(client.chats[chat.id], chat) ||
        !available(chat) ||
        question.length > 510 ||
        choices.length > 2048) {
      return null;
    }
    final input = <String>[
      question.trim(),
      ...const LineSplitter()
          .convert(choices.trim())
          .map((line) => line.trim()),
    ];
    if (input.length < 3 ||
        input.length > 11 ||
        input.any((item) => item.isEmpty)) {
      return null;
    }
    final labels = _filter(client, input);
    if (labels == null || !TelegramPoll.validInput(labels)) return null;
    return TelegramPollReview._(client, chat, login, name, input, labels);
  }

  bool _sender(Object? sender) =>
      sender is Map &&
      (channel
          ? sender['@type'] == 'messageSenderChat' &&
                tdDecimalInt(sender['chat_id']) == _chat.id
          : sender['@type'] == 'messageSenderUser' &&
                tdDecimalInt(sender['user_id']) == _client.selfUserId);

  Future<bool> _recheck(bool Function() active) async {
    final send = _client.engine.send;
    final option = await send({
      '@type': 'getOption',
      'name': 'poll_answer_count_max',
    });
    final limit = tdDecimalInt(option['value']);
    if (!active() ||
        option['@type'] != 'optionValueInteger' ||
        limit == null ||
        !TelegramPoll.validInput(fields, limit: limit)) {
      return false;
    }

    final basic = _chat.basicGroupId != 0;
    final group = await send(
      basic
          ? {'@type': 'getBasicGroup', 'basic_group_id': _chat.basicGroupId}
          : {'@type': 'getSupergroup', 'supergroup_id': _chat.supergroupId},
    );
    if (!active()) return false;
    if (basic) {
      if (group['@type'] != 'basicGroup' ||
          tdDecimalInt(group['id']) != _chat.basicGroupId ||
          group['is_active'] != true ||
          tdDecimalInt(group['upgraded_to_supergroup_id']) != 0) {
        return false;
      }
    } else if (group['@type'] != 'supergroup' ||
        tdDecimalInt(group['id']) != _chat.supergroupId ||
        group['is_channel'] != channel ||
        group['is_forum'] != false ||
        group['is_broadcast_group'] != false ||
        group['is_direct_messages_group'] != false ||
        tdDecimalInt(group['paid_message_star_count']) != 0 ||
        channel &&
            (group['sign_messages'] != false ||
                group['show_message_sender'] != false)) {
      return false;
    }
    final status = group['status'];
    final role = TelegramRole.parse(status);
    if (status is! Map || role == TelegramRole.absent) return false;
    final rights = role == TelegramRole.owner ? status : status['rights'];
    if (!channel &&
        !basic &&
        role.administratorOrOwner &&
        (rights is! Map || rights['is_anonymous'] != false)) {
      return false;
    }

    final raw = await send({'@type': 'getChat', 'chat_id': _chat.id});
    final sender = raw['message_sender_id'];
    final permissions = raw['permissions'];
    if (!active() ||
        raw['@type'] != 'chat' ||
        tdDecimalInt(raw['id']) != _chat.id ||
        raw['title'] != title ||
        raw['block_list'] != null ||
        sender != null && !_sender(sender) ||
        permissions is! Map ||
        permissions['@type'] != 'chatPermissions') {
      return false;
    }
    final fresh = TgChat.parse(raw, selfUserId: _client.selfUserId);
    if (fresh == null ||
        fresh.kind != _chat.kind ||
        fresh.basicGroupId != _chat.basicGroupId ||
        fresh.supergroupId != _chat.supergroupId) {
      return false;
    }
    fresh.applyRole(
      role.code,
      status['permissions'],
      publisher: rights is Map && rights['can_post_messages'] == true,
    );
    return fresh.canPost && fresh.permits(TgContentKind.poll);
  }

  bool _matches(Map response) {
    final body = response['content'];
    if (!_sender(response['sender_id']) ||
        response['scheduling_state'] != null ||
        body is! Map ||
        body['@type'] != 'messagePoll') {
      return false;
    }
    final poll = body['poll'];
    if (poll is! Map ||
        poll['is_anonymous'] != true ||
        poll['allows_multiple_answers'] != false ||
        poll['type'] is! Map ||
        poll['type']['@type'] != 'pollTypeRegular' ||
        poll['question'] is! Map ||
        poll['question']['text'] != fields.first) {
      return false;
    }
    final options = poll['options'];
    if (options is! List || options.length != fields.length - 1) return false;
    for (final (i, option) in options.indexed) {
      if (option is! Map ||
          option['@type'] != 'pollOption' ||
          option['text'] is! Map ||
          option['text']['text'] != fields[i + 1]) {
        return false;
      }
    }
    return true;
  }

  Future<TelegramDelivery> sendConfirmed({
    required bool Function() stillCurrent,
  }) async {
    final key = (_login, _chat.id);
    if (_used ||
        !current ||
        !stillCurrent() ||
        _client._publishingPolls.containsKey(key)) {
      return TelegramDelivery.failed;
    }
    _client._publishingPolls[key] = false;
    bool active() =>
        _client._publishingPolls[key] == false && current && stillCurrent();
    _used = true;
    var dispatched = false;
    try {
      if (!await _recheck(active) ||
          !active() ||
          !listEquals(fields, _filter(_client, _input))) {
        return TelegramDelivery.failed;
      }
      Map<String, Object> label(String text) => {
        '@type': 'formattedText',
        'text': text,
      };
      dispatched = true;
      final response = await _client.engine.send({
        '@type': 'sendMessage',
        'chat_id': _chat.id,
        'options': {
          ..._client._sendOptions(false, null),
          'allow_paid_broadcast': false,
          'paid_message_star_count': 0,
        },
        'input_message_content': {
          '@type': 'inputMessagePoll',
          'question': label(fields.first),
          'options': [
            for (final answer in fields.skip(1))
              {'@type': 'inputPollOption', 'text': label(answer)},
          ],
          'type': {
            '@type': 'inputPollTypeRegular',
            'allow_adding_options': false,
          },
          'is_anonymous': true,
          'allows_multiple_answers': false,
          'allows_revoting': false,
          'members_only': false,
          'country_codes': <String>[],
          'shuffle_options': false,
          'hide_results_until_closes': false,
          'open_period': 0,
          'close_date': 0,
          'is_closed': false,
        },
      });
      if (!active() || !_matches(response)) return TelegramDelivery.invalid;
      return TelegramDelivery.check(_chat.id, response);
    } catch (error) {
      if (!dispatched ||
          error is TdError && const {400, 403, 429}.contains(error.code)) {
        return TelegramDelivery.failed;
      }
      return TelegramDelivery.invalid;
    } finally {
      _client._publishingPolls.remove(key);
    }
  }
}

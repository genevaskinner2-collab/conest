part of 'telegram_client.dart';

/// One reviewed text poll, independent of any message draft or reply.
/// The exact filtered labels and posting identity must remain current.
final class TelegramPollReview extends _TelegramSinglePost {
  TelegramPollReview._(
    super.client,
    super.chat,
    super.login,
    super.name,
    this._input,
    this.fields,
  );
  final List<String> _input;
  final List<String> fields;
  static bool available(TgChat chat) =>
      _TelegramPostReview.groupAvailable(chat) &&
      chat.permits(TgContentKind.poll);

  @override
  bool get _available => available(_chat);
  @override
  TgContentKind get _kind => TgContentKind.poll;
  @override
  bool get _rulesMatch => listEquals(fields, _filter(_client, _input));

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

  @override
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

    return super._recheck(active);
  }

  @override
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

  @override
  Map<String, Object?> get _content {
    Map<String, Object> label(String text) => {
      '@type': 'formattedText',
      'text': text,
    };

    return {
      '@type': 'inputMessagePoll',
      'question': label(fields.first),
      'options': [
        for (final answer in fields.skip(1))
          {'@type': 'inputPollOption', 'text': label(answer)},
      ],
      'type': {'@type': 'inputPollTypeRegular', 'allow_adding_options': false},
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
    };
  }
}

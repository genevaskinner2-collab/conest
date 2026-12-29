import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';
import 'telegram_spoilers.dart';

typedef _Native = Int32 Function(Pointer<Uint8>, Size, Uint8, Int64, Int64);
typedef _Projection = int Function(Pointer<Uint8>, int, int, int, int);

typedef _CreateNative = Uint8 Function(Pointer<Uint16>, Size, Size);
typedef _Create = int Function(Pointer<Uint16>, int, int);
typedef TelegramPollOption = ({
  int index,
  String id,
  String text,
  bool chosen,
  bool pending,
  int? percentage,
});

/// TDLib's option_order controls presentation. Only an option's original
/// zero-based position can be used in setPollAnswer. Voter lists and hidden
/// results never enter the view model.
final class TelegramPoll {
  const TelegramPoll._(
    this.id,
    this.question,
    this.description,
    this.options,
    this.anonymous,
    this.quiz,
    this.closed,
    this._close,
    this._eligible,
  );

  final int id;
  final String question;
  final String description;
  final List<TelegramPollOption> options;
  final bool anonymous;
  final bool quiz;
  final bool closed;
  final int _close;
  final bool _eligible;
  static int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  bool get expired => closed || _close != 0 && _close <= _now;
  bool get answerable => _eligible && !expired;

  /// Include option labels in local search and incoming word filters without
  /// copying this user's choices, pending votes or live totals.
  String get plainText => [
    question,
    if (description.isNotEmpty) description,
    for (final item in options) item.text,
  ].join('\n');

  /// A count update is harmless. Validate identity, text and order of all
  /// options before accepting an answer from a reviewed dialog.
  bool sameBallot(TelegramPoll other) {
    if (identical(this, other)) return true;
    if (id != other.id ||
        question != other.question ||
        description != other.description ||
        anonymous != other.anonymous ||
        quiz != other.quiz ||
        _close != other._close ||
        options.length != other.options.length) {
      return false;
    }
    for (var i = 0; i < options.length; i++) {
      final a = options[i];
      final b = other.options[i];
      if (a.index != b.index || a.id != b.id || a.text != b.text) return false;
    }
    return true;
  }

  static final _create = _loadCreate();
  static bool get nativeCreate => _create != null;
  static _Create? _loadCreate() {
    const symbol = 'conest_telegram_poll_create_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_CreateNative, _Create>(symbol, isLeaf: true);
  }

  /// Check the exact post-filter text and the latest provider option limit.
  /// Input is the question followed by one entry for each answer.
  static bool validInput(List<String> fields, {int limit = 10}) {
    if (fields.length < 3 ||
        fields.length > 11 ||
        limit < 2 ||
        fields.first.length > 510 ||
        fields.skip(1).any((item) => item.length > 200)) {
      return false;
    }
    final native = _create;
    if (native != null) {
      return using((arena) {
        final units = fields.fold<int>(0, (n, item) => n + 1 + item.length);
        final data = arena<Uint16>(units);
        final words = data.asTypedList(units);
        var at = 0;
        for (final item in fields) {
          words[at++] = item.length;
          words.setRange(at, at + item.length, item.codeUnits);
          at += item.length;
        }
        return native(data, units, limit > 10 ? 10 : limit) == 1;
      });
    }
    if (fields.length - 1 > limit) return false;
    final seen = <String>{};
    for (final (i, field) in fields.indexed) {
      if (i != 0 && !seen.add(field)) return false;
      var count = 0;
      var content = false;
      for (final c in field.runes) {
        if (++count > (i == 0 ? 255 : 100) ||
            c < 0x20 ||
            c >= 0x7f && c <= 0x9f ||
            c == 0x2028 ||
            c == 0x2029 ||
            c >= 0xd800 && c <= 0xdfff) {
          return false;
        }
        // Match Unicode White_Space after excluding line breaks and controls.
        if (c != 0x20 &&
            c != 0xa0 &&
            c != 0x1680 &&
            (c < 0x2000 || c > 0x200a) &&
            c != 0x202f &&
            c != 0x205f &&
            c != 0x3000) {
          content = true;
        }
      }
      if (!content) return false;
    }
    return true;
  }

  static final _native = _load();
  static bool get native => _native != null;
  static _Projection? _load() {
    const symbol = 'conest_telegram_poll_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Projection>(symbol, isLeaf: true);
  }

  static int _plan(List<(int, int)> rows, int flags, int close) {
    final native = _native;
    final now = _now;
    if (native != null) {
      return using((arena) {
        final input = arena<Uint8>(rows.length * 2);
        for (final (i, row) in rows.indexed) {
          input[2 * i] = row.$1;
          input[2 * i + 1] = row.$2;
        }
        return native(input, rows.length, flags, close, now);
      });
    }
    final seen = <int>{};
    var vote = flags & 127 == 127 && (close == 0 || close > now);
    for (final (at, state) in rows) {
      if (!seen.add(at)) return -1;
      if (state != 0) vote = false;
    }
    return (vote ? 1 : 0) | (flags & 128 != 0 ? 2 : 0);
  }

  static TelegramPoll? parse(Map content, int? id) {
    final poll = content['poll'];
    if (poll is! Map || poll['@type'] != 'poll' || id == null || id == 0) {
      return null;
    }
    final raw = poll['options'];
    final order = poll['option_order'];
    final close = poll['close_date'];
    final kind = poll['type'];
    final anonymous = poll['is_anonymous'];
    final closed = poll['is_closed'];
    if (raw is! List ||
        raw.length < 2 ||
        raw.length > 64 ||
        order is! List ||
        (order.isNotEmpty && order.length != raw.length) ||
        close is! int ||
        close < 0 ||
        close > 0x7fffffff ||
        kind is! Map ||
        anonymous is! bool ||
        closed is! bool) {
      return null;
    }
    final quiz = kind['@type'] == 'pollTypeQuiz';
    if (!quiz && kind['@type'] != 'pollTypeRegular') return null;
    var plain = content['media'] == null && poll['can_get_voters'] == false;
    String? text(Object? field, int limit) {
      if (field is! Map) return null;
      final value = field['text'];
      final entities = field['entities'];
      if (entities != null && (entities is! List || entities.isNotEmpty)) {
        plain = false;
      }
      if (value is! String || value.length > limit) return null;
      return TelegramSpoilers.parse(value, entities)?.masked ?? value;
    }

    final question = text(poll['question'], 600);
    final description = content['description'] == null
        ? ''
        : text(content['description'], 4096);
    if (question == null || question.trim().isEmpty || description == null) {
      return null;
    }
    final rows = <(int, int)>[];
    final options = <TelegramPollOption>[];
    final ids = <String>{};
    for (var i = 0; i < raw.length; i++) {
      final index = order.isEmpty ? i : order[i];
      if (index is! int || index < 0 || index >= raw.length) return null;
      final row = raw[index];
      if (row is! Map || row['@type'] != 'pollOption') return null;
      final label = text(row['text'], 200);
      final key = row['id'];
      final chosen = row['is_chosen'];
      final pending = row['is_being_chosen'];
      if (label == null ||
          label.trim().isEmpty ||
          key is! String ||
          key.length > 256 ||
          key.isNotEmpty && !ids.add(key) ||
          chosen is! bool ||
          pending is! bool) {
        return null;
      }
      if (key.isEmpty) plain = false;
      rows.add((
        index,
        (chosen ? 1 : 0) | (pending ? 2 : 0) | (row['media'] != null ? 4 : 0),
      ));
      final percent = row['vote_percentage'];
      options.add((
        index: index,
        id: key,
        text: label,
        chosen: chosen,
        pending: pending,
        percentage: percent is int && percent >= 0 && percent <= 100
            ? percent
            : null,
      ));
    }
    final countries = poll['country_codes'];
    final flags =
        (anonymous ? 1 : 0) |
        (!quiz ? 2 : 0) |
        (poll['allows_multiple_answers'] == false ? 4 : 0) |
        (!closed ? 8 : 0) |
        (poll['vote_restriction_reason'] == null ? 16 : 0) |
        (poll['members_only'] == false && countries is List && countries.isEmpty
            ? 32
            : 0) |
        (plain ? 64 : 0) |
        (poll['can_see_results'] == true ? 128 : 0);
    final plan = _plan(rows, flags, close);
    if (plan < 0 || plan > 3) return null;
    return TelegramPoll._(
      id,
      question,
      description,
      List.unmodifiable([
        for (final item in options)
          if (plan & 2 != 0)
            item
          else
            (
              index: item.index,
              id: item.id,
              text: item.text,
              chosen: item.chosen,
              pending: item.pending,
              percentage: null,
            ),
      ]),
      anonymous,
      quiz,
      closed,
      close,
      plan & 1 != 0,
    );
  }
}

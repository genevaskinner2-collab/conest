import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/discord/discord_api.dart';
import 'package:conest/src/transfer/file_providers/discord_piece.dart';
import 'package:flutter_test/flutter_test.dart';

const _id = (
  bot: '111111111111111111',
  channel: '222222222222222222',
  recipient: '333333333333333333',
  binding: 'part-a',
);
const _message = '444444444444444444';

class _Journal implements DiscordPieceJournal {
  final entries = <DiscordPieceId, Object>{};
  final complete = <DiscordPieceId>{};
  void Function()? onLookup;

  @override
  DiscordPieceReservation? reserve(DiscordPieceId piece) {
    if (entries.containsKey(piece) || complete.contains(piece)) return null;
    final token = entries[piece] = Object();
    bool current() => identical(entries[piece], token);
    return (
      current: current,
      rollback: () {
        if (current()) entries.remove(piece);
      },
      confirm: (message) {
        if (!current()) return false;
        entries[piece] = message;
        return true;
      },
    );
  }

  @override
  String? owned(DiscordPieceId piece) {
    onLookup?.call();
    final value = entries[piece];
    return value is String ? value : null;
  }

  @override
  bool authenticatedCompletion(DiscordPieceId piece) =>
      complete.contains(piece);

  @override
  void removed(DiscordPieceId piece, String message) {
    if (entries[piece] == message) entries.remove(piece);
  }
}

class _Api extends Fake implements DiscordApi {
  final calls = <String>[];
  final reply = <String, Object>{};
  final frame = Uint8List(1482);
  bool failDelete = false;
  Completer<void>? gate;

  @override
  Future<Object?> call(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    calls.add(method);
    expect(query, isNull);
    final route = '/channels/${_id.channel}/messages';
    if (method == 'POST') {
      expect(path, route);
      final text = '<@${_id.recipient}> ${base64.encode(frame)}';
      expect(text.length, 1998);
      expect(body, {
        'content': text,
        'allowed_mentions': {
          'parse': <String>[],
          'users': [_id.recipient],
        },
        'flags': 4096,
      });
      await gate?.future;
      return {
        'id': _message,
        'channel_id': _id.channel,
        'author': {'id': _id.bot, 'bot': true},
        'content': text,
        ...reply,
      };
    }
    expect(method, 'DELETE');
    expect(path, '$route/$_message');
    expect(body, isNull);
    if (failDelete) throw DiscordException(path, 429, 'retry');
    return null;
  }
}

void main() {
  late _Journal journal;
  late _Api api;
  late bool allowed;
  DiscordPiece start() => DiscordPiece(api, journal, _id, () => allowed);

  setUp(() {
    journal = _Journal();
    api = _Api();
    allowed = true;
  });

  test('bounds the full mention and base64 before reservation', () async {
    for (final size in [0, 1483, 1501]) {
      expect(await start().send(Uint8List(size)), isFalse);
    }
    expect(journal.entries, isEmpty);
    expect(api.calls, isEmpty);
    expect(await start().send(api.frame), isTrue);
  });

  test('cancellation at authorization releases the unsent piece', () async {
    late final DiscordPiece task;
    task = DiscordPiece(api, journal, _id, () {
      if (journal.entries.isNotEmpty) task.cancel();
      return true;
    });
    expect(await task.send(api.frame), isFalse);
    expect(api.calls, isEmpty);
    expect(journal.entries, isEmpty);
    expect(await start().send(api.frame), isTrue);
    expect(api.calls, ['POST']);
  });

  test('completion during authorization prevents a redundant post', () async {
    final task = DiscordPiece(api, journal, _id, () {
      if (journal.entries.containsKey(_id)) journal.complete.add(_id);
      return true;
    });

    expect(await task.send(api.frame), isFalse);
    expect(journal.entries, isEmpty);
    expect(journal.complete, contains(_id));
    expect(await start().send(api.frame), isFalse);
    expect(api.calls, isEmpty);
  });

  test('a failed check cannot release a replacement reservation', () async {
    final task = DiscordPiece(api, journal, _id, () {
      if (journal.entries.isEmpty) return true;
      journal.entries[_id] = Object();
      throw StateError('session replaced');
    });
    await expectLater(task.send(api.frame), throwsStateError);
    expect(await start().send(api.frame), isFalse);
    expect(api.calls, isEmpty);
  });

  test('revocation during lookup preserves the post for retry', () async {
    expect(await start().send(api.frame), isTrue);
    journal.complete.add(_id);
    journal.onLookup = () => allowed = false;
    expect(await start().cleanup(), isFalse);
    expect(api.calls, ['POST']);
    journal.onLookup = null;
    expect(journal.owned(_id), _message);
    allowed = true;
    expect(await start().cleanup(), isTrue);
    expect(api.calls, ['POST', 'DELETE']);
  });

  test('completion withdrawn during lookup prevents deletion', () async {
    expect(await start().send(api.frame), isTrue);
    journal.complete.add(_id);
    journal.onLookup = () => journal.complete.remove(_id);
    expect(await start().cleanup(), isFalse);
    expect(api.calls, ['POST']);
    journal.onLookup = null;
    expect(journal.owned(_id), _message);
    journal.complete.add(_id);
    expect(await start().cleanup(), isTrue);
    expect(api.calls, ['POST', 'DELETE']);
  });

  test('permission check cannot redirect or delete a replaced post', () async {
    expect(await start().send(api.frame), isTrue);
    journal.complete.add(_id);
    const replacement = '555555555555555555';
    var checks = 0;
    final task = DiscordPiece(api, journal, _id, () {
      if (++checks == 2) journal.entries[_id] = replacement;
      return true;
    });
    expect(await task.cleanup(), isFalse);
    expect(api.calls, ['POST']);
    expect(journal.owned(_id), replacement);
  });

  test('replacement during authorization prevents dispatch', () async {
    final replacement = Object();
    final task = DiscordPiece(api, journal, _id, () {
      if (journal.entries.containsKey(_id)) journal.entries[_id] = replacement;
      return true;
    });
    expect(await task.send(api.frame), isFalse);
    expect(journal.entries[_id], same(replacement));
    expect(api.calls, isEmpty);
  });

  test('late reply cannot claim a replacement reservation', () async {
    final gate = api.gate = Completer<void>();
    final pending = start().send(api.frame);
    final replacement = journal.entries[_id] = Object();
    gate.complete();
    expect(await pending, isFalse);
    expect(journal.entries[_id], same(replacement));
    journal.complete.add(_id);
    expect(await start().cleanup(), isFalse);
    expect(api.calls, ['POST']);
  });

  test('lost reply keeps the reservation without ownership', () async {
    final gate = api.gate = Completer<void>();
    final pending = start().send(api.frame);
    gate.completeError(TimeoutException('no reply'));
    await expectLater(pending, throwsA(isA<TimeoutException>()));
    api.gate = null;
    expect(await start().send(api.frame), isFalse);
    journal.complete.add(_id);
    expect(await start().cleanup(), isFalse);
    expect(api.calls, ['POST']);
  });

  test('one reservation survives concurrent attempts and restart', () async {
    final pending = start().send(api.frame);
    expect(await start().send(api.frame), isFalse);
    expect(await pending, isTrue);
    expect(await start().cleanup(), isFalse);
    journal.complete.add(_id);
    expect(await start().cleanup(), isTrue);
    expect(await start().cleanup(), isFalse);
    expect(await start().send(api.frame), isFalse);
    expect(api.calls, ['POST', 'DELETE']);
  });

  for (final entry in <String, Object>{
    'channel_id': _id.recipient,
    'author': {'id': _id.recipient, 'bot': true},
    'id': '../other',
    'content': 'different',
  }.entries) {
    test('wrong ${entry.key} grants no deletion or automatic retry', () async {
      api.reply[entry.key] = entry.value;
      expect(await start().send(api.frame), isFalse);
      expect(await start().send(api.frame), isFalse);
      journal.complete.add(_id);
      expect(await start().cleanup(), isFalse);
      expect(api.calls, ['POST']);
    });
  }

  for (final message in ['0$_message', '18446744073709551616']) {
    test('invalid reply ID $message leaves the piece pending', () async {
      api.reply['id'] = message;
      expect(await start().send(api.frame), isFalse);
      expect(journal.owned(_id), isNull);
      expect(await start().send(api.frame), isFalse);
      expect(api.calls, ['POST']);
    });

    test('invalid saved ID $message cannot authorize DELETE', () async {
      journal.entries[_id] = message;
      journal.complete.add(_id);
      expect(await start().cleanup(), isFalse);
      expect(api.calls, isEmpty);
      expect(journal.owned(_id), message);
    });
  }

  test('an alias of the sending bot cannot be a recipient', () async {
    final alias = (
      bot: _id.bot,
      channel: _id.channel,
      recipient: '0${_id.bot}',
      binding: _id.binding,
    );
    final piece = DiscordPiece(api, journal, alias, () => allowed);
    expect(await piece.send(api.frame), isFalse);
    expect(journal.entries, isEmpty);
    expect(api.calls, isEmpty);
  });

  test('a webhook reply cannot establish ownership after restart', () async {
    api.reply['webhook_id'] = _id.bot;
    expect(await start().send(api.frame), isFalse);
    expect(journal.owned(_id), isNull);
    expect(await start().send(api.frame), isFalse);
    journal.complete.add(_id);
    expect(await start().cleanup(), isFalse);
    expect(api.calls, ['POST']);
  });

  test('late reply records ownership after cancellation', () async {
    final task = start();
    final gate = api.gate = Completer<void>();
    final pending = task.send(api.frame);
    task.cancel();
    gate.complete();
    expect(await pending, isFalse);
    expect(journal.owned(_id), _message);
    journal.complete.add(_id);
    expect(await task.cleanup(), isFalse);
    allowed = false;
    expect(await start().cleanup(), isFalse);
    expect(api.calls, ['POST']);
  });

  test('another channel cannot use the saved message ID', () async {
    expect(await start().send(api.frame), isTrue);
    final other = (
      bot: _id.bot,
      channel: _message,
      recipient: _id.recipient,
      binding: _id.binding,
    );
    journal.complete.add(other);
    final task = DiscordPiece(api, journal, other, () => true);
    expect(await task.cleanup(), isFalse);
    expect(api.calls, ['POST']);
  });

  test('rate limit preserves the exact post for a later retry', () async {
    expect(await start().send(api.frame), isTrue);
    journal.complete.add(_id);
    api.failDelete = true;
    await expectLater(start().cleanup(), throwsA(isA<DiscordException>()));
    expect(journal.owned(_id), _message);
    api.failDelete = false;
    expect(await start().cleanup(), isTrue);
    expect(journal.owned(_id), isNull);
  });
}

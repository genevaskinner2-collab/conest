import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/telegram/telegram_bot_api.dart';
import 'package:conest/src/transfer/file_providers/telegram_piece.dart';
import 'package:flutter_test/flutter_test.dart';

const _piece = (botId: 7, chatId: 31, binding: 'part-a');
const _post = (piece: _piece, messageId: 42);

class _Journal implements TelegramPieceJournal {
  final pending = <TelegramPieceId, Object>{};
  TelegramPost? sent;
  TelegramPieceId? completed;

  @override
  TelegramPieceReservation? reserve(TelegramPieceId piece) {
    expect(piece, _piece);
    if (sent != null || completed == piece || pending.containsKey(piece)) {
      return null;
    }
    final token = pending[piece] = Object();
    bool current() => identical(pending[piece], token);
    return (
      current: current,
      rollback: () {
        if (current()) pending.remove(piece);
      },
      confirm: (messageId) {
        if (!current()) return false;
        expect(sent, isNull);
        pending.remove(piece);
        sent = (piece: piece, messageId: messageId);
        return true;
      },
    );
  }

  @override
  TelegramPost? owned(TelegramPieceId piece) {
    expect(piece, _piece);
    onLookup?.call();
    return sent;
  }

  void Function()? onLookup;

  @override
  bool authenticatedCompletion(TelegramPieceId piece) => completed == piece;

  @override
  void forget(TelegramPost post) {
    expect(post, sent);
    sent = null;
  }
}

class _Bot extends Fake implements TelegramBotApi {
  final calls = <String>[];
  final reply = <String, Object>{
    'message_id': 42,
    'from': {'id': 7, 'is_bot': true},
    'chat': {'id': 31},
  };
  final frame = Uint8List(2820);
  bool deleted = true;
  Completer<void>? gate;

  @override
  Future<Object?> call(
    String method, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    calls.add(method);
    if (method == 'sendMessage') {
      final text = base64.encode(frame);
      expect(text.length, 3760);
      expect(parameters, {
        'chat_id': 31,
        'text': text,
        'disable_notification': true,
        'protect_content': true,
      });
      await gate?.future;
      return {'text': text, ...reply};
    }
    expect(method, 'deleteMessage');
    expect(parameters, {'chat_id': 31, 'message_id': 42});
    await gate?.future;
    return deleted;
  }
}

void main() {
  late _Bot bot;
  late _Journal journal;
  late bool allowed;
  TelegramPiece start() => TelegramPiece(bot, journal, _piece, () => allowed);

  setUp(() {
    bot = _Bot();
    journal = _Journal();
    allowed = true;
  });

  test('bounds framed bytes and checks permission before sending', () async {
    expect(await start().send(Uint8List(0)), isFalse);
    expect(await start().send(Uint8List(3073)), isFalse);
    allowed = false;
    expect(await start().send(bot.frame), isFalse);
    expect(bot.calls, isEmpty);
  });

  test('rejects the first frame too large for existing receivers', () async {
    const receiverLimit = (2800 + 16) * 4 ~/ 3 + 8;
    final oversized = Uint8List(bot.frame.length + 1);
    expect(base64.encode(oversized).length, greaterThan(receiverLimit));
    final attempt = start();
    expect(await attempt.send(oversized), isFalse);
    expect(await attempt.send(Uint8List(3072)), isFalse);
    expect(bot.calls, isEmpty);
    expect(base64.encode(bot.frame).length, lessThanOrEqualTo(receiverLimit));
    expect(await attempt.send(bot.frame), isTrue);
    expect(bot.calls, ['sendMessage']);
  });

  test('a denied permission check cannot start a nested send', () async {
    late final TelegramPiece attempt;
    late final Future<bool> nested;
    var checks = 0;
    attempt = TelegramPiece(bot, journal, _piece, () {
      if (++checks > 1) return true;
      nested = attempt.send(bot.frame);
      return false;
    });

    expect(await attempt.send(bot.frame), isFalse);
    expect(await nested, isFalse);
    expect(checks, 1);
    expect(bot.calls, isEmpty);
    expect(journal.pending, isEmpty);
    expect(await attempt.send(bot.frame), isTrue);
    expect(bot.calls, ['sendMessage']);
  });

  test('ownership lookup during send cannot start cleanup', () async {
    final attempt = start();
    journal.sent = _post;
    journal.completed = _piece;
    late final Future<bool> nested;
    journal.onLookup = () {
      journal.onLookup = null;
      nested = attempt.cleanup();
    };

    expect(await attempt.send(bot.frame), isFalse);
    expect(await nested, isFalse);
    expect(journal.sent, _post);
    expect(bot.calls, isEmpty);
    expect(await attempt.cleanup(), isTrue);
    expect(bot.calls, ['deleteMessage']);
  });

  test('completion during authorization prevents a redundant post', () async {
    final attempt = TelegramPiece(bot, journal, _piece, () {
      if (journal.pending.containsKey(_piece)) journal.completed = _piece;
      return true;
    });

    expect(await attempt.send(bot.frame), isFalse);
    expect(journal.pending, isEmpty);
    expect(journal.sent, isNull);
    expect(journal.completed, _piece);
    expect(await start().send(bot.frame), isFalse);
    expect(await start().cleanup(), isFalse);
    expect(bot.calls, isEmpty);
  });

  test('revocation at reservation prevents dispatch', () async {
    var checks = 0;
    final attempt = TelegramPiece(bot, journal, _piece, () => ++checks == 1);
    expect(await attempt.send(bot.frame), isFalse);
    expect(bot.calls, isEmpty);
    expect(journal.sent, isNull);
    expect(journal.pending, isEmpty);
    expect(await start().send(bot.frame), isTrue);
    expect(bot.calls, ['sendMessage']);
  });

  test('a thrown permission check releases only an unsent piece', () async {
    final attempt = TelegramPiece(bot, journal, _piece, () {
      if (journal.pending.isNotEmpty) throw StateError('account closed');
      return true;
    });
    await expectLater(attempt.send(bot.frame), throwsStateError);
    expect(bot.calls, isEmpty);
    expect(journal.pending, isEmpty);
    expect(await start().send(bot.frame), isTrue);
  });

  test('rollback cannot release a replacement reservation', () async {
    final attempt = TelegramPiece(bot, journal, _piece, () {
      if (journal.pending.isEmpty) return true;
      journal.pending[_piece] = Object();
      return false;
    });
    expect(await attempt.send(bot.frame), isFalse);
    expect(await start().send(bot.frame), isFalse);
    expect(bot.calls, isEmpty);
  });

  test('two attempts share one reservation before acknowledgement', () async {
    final gate = bot.gate = Completer<void>();
    final first = start().send(bot.frame);
    final second = start().send(bot.frame);
    gate.complete();
    expect(await first, isTrue);
    expect(await second, isFalse);
    expect(journal.pending, isEmpty);
    expect(journal.sent, _post);
    expect(bot.calls, ['sendMessage']);
  });

  test('replacement during authorization blocks dispatch', () async {
    final replacement = Object();
    final task = TelegramPiece(bot, journal, _piece, () {
      if (journal.pending.isNotEmpty) journal.pending[_piece] = replacement;
      return true;
    });
    expect(await task.send(bot.frame), isFalse);
    expect(journal.pending[_piece], same(replacement));
    expect(journal.sent, isNull);
    expect(bot.calls, isEmpty);
  });

  test('late reply cannot claim a replacement reservation', () async {
    final gate = bot.gate = Completer<void>();
    final pending = start().send(bot.frame);
    final replacement = journal.pending[_piece] = Object();
    gate.complete();
    expect(await pending, isFalse);
    expect(journal.pending[_piece], same(replacement));
    expect(journal.sent, isNull);
    expect(await start().send(bot.frame), isFalse);
    journal.completed = _piece;
    expect(await start().cleanup(), isFalse);
    expect(bot.calls, ['sendMessage']);
  });

  test('lost acknowledgement blocks resend and grants no cleanup', () async {
    final gate = bot.gate = Completer<void>();
    final first = start().send(bot.frame);
    gate.completeError(TimeoutException('no reply'));
    await expectLater(first, throwsA(isA<TimeoutException>()));

    final restored = _Journal()..pending.addAll(journal.pending);
    journal = restored;
    bot.gate = null;
    expect(await start().send(bot.frame), isFalse);
    journal.completed = _piece;
    expect(await start().cleanup(), isFalse);
    expect(journal.sent, isNull);
    expect(bot.calls, ['sendMessage']);
  });

  test('one protected post survives restart until completion', () async {
    final attempt = start();
    final pending = attempt.send(bot.frame);
    expect(await attempt.send(bot.frame), isFalse);
    expect(await pending, isTrue);
    expect(journal.sent, _post);
    expect(await start().send(bot.frame), isFalse);
    expect(await start().cleanup(), isFalse);
    journal.completed = _piece;
    expect(await start().cleanup(), isTrue);
    expect(await start().cleanup(), isFalse);
    expect(await start().send(bot.frame), isFalse);
    expect(bot.calls, ['sendMessage', 'deleteMessage']);
  });

  for (final entry in <String, Object>{
    'message_id': 0,
    'from': {'id': 9, 'is_bot': true},
    'chat': {'id': 32},
    'text': 'different',
  }.entries) {
    test('mismatched ${entry.key} never grants cleanup', () async {
      bot.reply[entry.key] = entry.value;
      final attempt = start();
      expect(await attempt.send(bot.frame), isFalse);
      expect(await attempt.send(bot.frame), isFalse);
      expect(await start().send(bot.frame), isFalse);
      journal.completed = _piece;
      expect(await start().cleanup(), isFalse);
      expect(bot.calls, ['sendMessage']);
    });
  }

  test('cancelled send retains ownership without reporting success', () async {
    final attempt = start();
    final gate = bot.gate = Completer<void>();
    final pending = attempt.send(bot.frame);
    attempt.cancel();
    gate.complete();
    expect(await pending, isFalse);
    expect(journal.sent, _post);
    journal.completed = _piece;
    expect(await attempt.cleanup(), isFalse);
    expect(bot.calls, ['sendMessage']);
  });

  test('another binding or revoked account cannot delete', () async {
    journal.completed = _piece;
    journal.sent = (piece: (botId: 7, chatId: 31, binding: 'b'), messageId: 42);
    expect(await start().cleanup(), isFalse);
    journal.sent = _post;
    allowed = false;
    expect(await start().cleanup(), isFalse);
    expect(bot.calls, isEmpty);
  });

  test('permission callback cannot dispatch a second deletion', () async {
    journal.completed = _piece;
    journal.sent = _post;
    late TelegramPiece attempt;
    late Future<bool> nested;
    var entered = false;
    attempt = TelegramPiece(bot, journal, _piece, () {
      if (!entered) {
        entered = true;
        nested = attempt.cleanup();
      }
      return true;
    });
    expect(await attempt.cleanup(), isTrue);
    expect(await nested, isFalse);
    expect(bot.calls, ['deleteMessage']);
    expect(journal.sent, isNull);
  });

  test('cancellation during ownership lookup preserves the post', () async {
    journal.completed = _piece;
    journal.sent = _post;
    final attempt = start();
    journal.onLookup = attempt.cancel;
    expect(await attempt.cleanup(), isFalse);
    expect(bot.calls, isEmpty);
    expect(journal.sent, _post);
    journal.onLookup = null;
    expect(await start().cleanup(), isTrue);
    expect(bot.calls, ['deleteMessage']);
  });

  test('withdrawn completion blocks deletion until reverified', () async {
    journal.completed = _piece;
    journal.sent = _post;
    journal.onLookup = () => journal.completed = null;
    expect(await start().cleanup(), isFalse);
    expect(bot.calls, isEmpty);
    expect(journal.sent, _post);

    journal.onLookup = null;
    journal.completed = _piece;
    expect(await start().cleanup(), isTrue);
    expect(bot.calls, ['deleteMessage']);
  });

  test('a post replaced during authorization blocks deletion', () async {
    journal.completed = _piece;
    journal.sent = _post;
    const replacement = (piece: _piece, messageId: 43);
    var lookedUp = false;
    journal.onLookup = () => lookedUp = true;
    final attempt = TelegramPiece(bot, journal, _piece, () {
      if (lookedUp) journal.sent = replacement;
      return true;
    });
    expect(await attempt.cleanup(), isFalse);
    expect(bot.calls, isEmpty);
    expect(journal.sent, replacement);
  });

  test('failed deletion retains the record and allows a retry', () async {
    journal.completed = _piece;
    journal.sent = _post;
    bot.deleted = false;
    final attempt = start();
    expect(await attempt.cleanup(), isFalse);
    expect(journal.sent, _post);
    bot.deleted = true;
    expect(await attempt.cleanup(), isTrue);
    expect(journal.sent, isNull);
  });

  test('late deletion never clears a newer ownership record', () async {
    journal.completed = _piece;
    journal.sent = _post;
    final gate = bot.gate = Completer<void>();
    final attempt = start();
    final pending = attempt.cleanup();
    expect(await attempt.cleanup(), isFalse);
    journal.sent = (piece: _piece, messageId: 43);
    gate.complete();
    expect(await pending, isTrue);
    expect(journal.sent?.messageId, 43);
    expect(bot.calls, ['deleteMessage']);
  });
}

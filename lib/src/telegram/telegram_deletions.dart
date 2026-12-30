import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';
import 'telegram_policy.dart';

typedef _Native =
    Int32 Function(Pointer<Int64>, Size, Size, Int64, Uint8, Pointer<Uint8>);
typedef _Plan =
    int Function(Pointer<Int64>, int, int, int, int, Pointer<Uint8>);
typedef TelegramDeletionResult = ({bool changed, TgMessage? preview});

/// Compact an ordered window once for each bounded portion of a permanent
/// removal. A preview outside the window cannot identify its replacement.
abstract final class TelegramDeletions {
  static const batch = 512;
  static const _remove = 1;
  static const _notice = 2;
  static const _tail = 3;
  static final _native = _load();
  static bool get native => _native != null;

  static _Plan? _load() {
    const symbol = 'conest_telegram_deletions_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
  }

  // Telegram message IDs are positive. Negative inputs mark outgoing rows.
  static int _encode(TgMessage? row) {
    if (row == null || row.id <= 0 || row.id > TelegramPolicy.maxUser) return 0;
    return row.outgoing ? -row.id : row.id;
  }

  static TelegramDeletionResult apply(
    List<TgMessage> rows,
    Set<int> removed, {
    required TgMessage? preview,
    required bool notices,
    required void Function(TgMessage row) onFileRemoved,
  }) {
    if (removed.isEmpty || rows.isEmpty && preview == null) {
      return (changed: false, preview: preview);
    }
    final plan = _native;
    if (plan != null &&
        rows.length <= maxTelegramMessagesPerChat &&
        removed.length <= batch) {
      return using((arena) {
        final input = arena<Int64>(rows.length + removed.length);
        final output = arena<Uint8>(rows.length + 1);
        var index = 0;
        for (final row in rows) {
          input[index++] = _encode(row);
        }
        for (final id in removed) {
          input[index++] = id;
        }
        final last = plan(
          input,
          rows.length,
          removed.length,
          _encode(preview),
          notices ? 1 : 0,
          output,
        );
        if (last < 0 || last > _tail) {
          throw StateError('Invalid Telegram deletion window.');
        }
        return _compact(
          rows,
          preview,
          last,
          output.asTypedList(rows.length),
          onFileRemoved,
        );
      });
    }

    int action(TgMessage? row) {
      if (row == null || _encode(row) == 0 || !removed.contains(row.id)) {
        return 0;
      }
      return notices && !row.outgoing ? _notice : _remove;
    }

    var last = action(preview);
    final actions = Uint8List(rows.length);
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      actions[i] = action(row);
      if (actions[i] != 0 && row.id == preview?.id) last = _tail;
    }
    return _compact(rows, preview, last, actions, onFileRemoved);
  }

  static TgMessage _deleted(TgMessage row) =>
      row.content.kind == TgContentKind.deleted
      ? row
      : TgMessage(
          id: row.id,
          chatId: row.chatId,
          date: row.date,
          outgoing: row.outgoing,
          senderId: row.senderId,
          senderName: row.senderName,
          content: TgContent.deleted,
          canBeSaved: false,
        );

  static TelegramDeletionResult _compact(
    List<TgMessage> rows,
    TgMessage? preview,
    int last,
    Uint8List actions,
    void Function(TgMessage row) onFileRemoved,
  ) {
    var keep = 0;
    var changed = false;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (actions[i] != 0 && row.content.file != null) onFileRemoved(row);
      if (actions[i] == _remove) continue;
      final next = actions[i] == _notice ? _deleted(row) : row;
      if (keep != i || !identical(next, row)) {
        rows[keep] = next;
        changed = true;
      }
      keep++;
    }
    if (keep < rows.length) {
      rows.removeRange(keep, rows.length);
      changed = true;
    }
    final next = switch (last) {
      _tail => rows.lastOrNull,
      _notice => _deleted(preview!),
      _remove => null,
      _ => preview,
    };
    return (changed: changed || !identical(next, preview), preview: next);
  }
}

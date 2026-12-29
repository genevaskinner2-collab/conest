import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../native_library.dart';
import 'telegram_models.dart';

typedef _HistoryNative = Int32 Function(Pointer<Int64>, Size, Pointer<Uint32>);
typedef _History = int Function(Pointer<Int64>, int, Pointer<Uint32>);
typedef _DirectoryNative =
    Int32 Function(Int64, Size, Pointer<Int64>, Size, Pointer<Uint32>);
typedef _Directory =
    int Function(int, int, Pointer<Int64>, int, Pointer<Uint32>);
typedef TelegramSelection = ({List<int> positions, bool more});

/// TDLib owns the full data. The core selects rows using only numeric IDs.
abstract final class TelegramPolicy {
  static const contacts = 256;
  static const page = 24;
  static const maxUser = (1 << 53) - 1;
  static const _more = 1 << 16;
  static final _backend = _load();
  static bool get native => _backend != null;

  static ({_Directory directory, _History history})? _load() {
    const directory = 'conest_telegram_directory_v1';
    const history = 'conest_telegram_history_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      final available = library.providesSymbol(directory);
      if (available != library.providesSymbol(history)) {
        throw StateError('Incomplete Telegram selection ABI');
      }
      if (!available) return null;
      return (
        directory: library.lookupFunction<_DirectoryNative, _Directory>(
          directory,
          isLeaf: true,
        ),
        history: library.lookupFunction<_HistoryNative, _History>(
          history,
          isLeaf: true,
        ),
      );
    }
    return null;
  }

  static TelegramSelection _select(List<int> ids, int max, _History select) {
    return using((arena) {
      final count = ids.length;
      final input = arena<Int64>(count);
      input.asTypedList(count).setAll(0, ids);
      final output = arena<Uint32>(count);
      final raw = select(input, count, output);
      final length = raw & 0xffff;
      if (raw < 0 || raw > _more + max || length > max || length > count) {
        throw StateError('Invalid Telegram selection');
      }
      final positions = List<int>.generate(length, (i) {
        final index = output[i];
        if (index >= count) throw StateError('Invalid Telegram row');
        return index;
      }, growable: false);
      return (positions: positions, more: raw & _more != 0);
    });
  }

  static TelegramSelection directory(int actor, int offset, List<int> ids) {
    if (actor <= 0 ||
        actor > maxUser ||
        offset < 0 ||
        offset > ids.length ||
        ids.length > contacts) {
      throw ArgumentError('Invalid Telegram contact page');
    }
    if (ids.isEmpty) return (positions: const [], more: false);
    final native = _backend;
    if (native != null) {
      return _select(
        ids,
        page,
        (input, count, out) =>
            native.directory(actor, offset, input, count, out),
      );
    }
    // Older builds do not export the Telegram selection functions.
    final seen = <int>{};
    final result = <int>[];
    for (var i = 0; i < ids.length; i++) {
      final id = ids[i];
      if (id == actor ||
          id <= 0 ||
          id > maxUser ||
          !seen.add(id) ||
          seen.length <= offset) {
        continue;
      }
      if (result.length == page) return (positions: result, more: true);
      result.add(i);
    }
    return (positions: result, more: false);
  }

  static TelegramSelection history(List<int> ids) {
    if (ids.length > maxTelegramMessagesPerChat + 100) {
      throw ArgumentError('Oversized Telegram page');
    }
    if (ids.isEmpty) return (positions: const [], more: false);
    final native = _backend;
    if (native != null) {
      return _select(ids, maxTelegramMessagesPerChat, native.history);
    }
    final byId = {for (var i = 0; i < ids.length; i++) ids[i]: i};
    final order = byId.values.toList()
      ..sort((a, b) => ids[a].compareTo(ids[b]));
    final excess = order.length - maxTelegramMessagesPerChat;
    if (excess > 0) order.removeRange(0, excess);
    return (positions: order, more: excess > 0);
  }
}

import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';
import 'telegram_models.dart';
import 'telegram_photo.dart';

typedef _HistoryNative = Int32 Function(Pointer<Int64>, Size, Pointer<Uint32>);
typedef _History = int Function(Pointer<Int64>, int, Pointer<Uint32>);
typedef _HistoryPageNative =
    Int32 Function(Pointer<Int64>, Size, Size, Size, Uint8, Pointer<Uint32>);
typedef _HistoryPage =
    int Function(Pointer<Int64>, int, int, int, int, Pointer<Uint32>);
typedef _DirectoryNative =
    Int32 Function(Int64, Size, Pointer<Int64>, Size, Pointer<Uint32>);
typedef _Directory =
    int Function(int, int, Pointer<Int64>, int, Pointer<Uint32>);
typedef _CursorNative = Int64 Function(Int64, Int64, Pointer<Int64>, Size);
typedef _Cursor = int Function(int, int, Pointer<Int64>, int);
typedef _DiscussionNative =
    Int64 Function(Int64, Int64, Int64, Pointer<Int64>, Size);
typedef _Discussion = int Function(int, int, int, Pointer<Int64>, int);
typedef _ContextNative = Int64 Function(Int64, Int64, Pointer<Int64>, Size);
typedef _Context = int Function(int, int, Pointer<Int64>, int);
typedef _DateNative = Int64 Function(Int64, Int64, Int64, Int64);
typedef _DateCheck = int Function(int, int, int, int);
typedef _MediaNative = Uint8 Function(Pointer<Int64>, Size);
typedef _MediaCheck = int Function(Pointer<Int64>, int);
typedef _BudgetNative =
    Uint8 Function(Int64, Int64, Int64, Int64, Uint8, Pointer<Int64>, Size);
typedef _Budget = int Function(int, int, int, int, int, Pointer<Int64>, int);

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
    final library = telegramNativeLibrary;
    if (library == null) return null;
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

  static TelegramSelection _select(List<int> ids, int max, _History select) {
    return using((arena) {
      final count = ids.length;
      final input = arena<Int64>(count);
      input.asTypedList(count).setAll(0, ids);
      final output = arena<Uint32>(count);
      final raw = select(input, count, output);
      return _selection(raw, output, count, max);
    });
  }

  static TelegramSelection _selection(
    int raw,
    Pointer<Uint32> output,
    int count,
    int max,
  ) {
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

  static final _cursor = _loadCursor();
  static bool get nativeCursor => _cursor != null;
  static _Cursor? _loadCursor() {
    const symbol = 'conest_telegram_cursor_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_CursorNative, _Cursor>(symbol, isLeaf: true);
  }

  /// Pin results include the next start position. Older history can repeat
  /// its anchor. Invalid pages leave the last accepted cursor untouched.
  static ({bool skip, int next})? cursor(
    int before,
    List<TgMessage> rows, {
    int? continuation,
  }) {
    if (rows.length > 100 || (continuation != null && continuation < 0)) {
      return null;
    }
    final native = _cursor;
    if (native != null) {
      final result = using((arena) {
        final ids = rows.isEmpty
            ? nullptr.cast<Int64>()
            : arena<Int64>(rows.length);
        for (var i = 0; i < rows.length; i++) {
          ids[i] = rows[i].id;
        }
        return native(before, continuation ?? -1, ids, rows.length);
      });
      if (result < 0 || result >= 1 << 54) return null;
      return (skip: result > maxUser, next: result & maxUser);
    }
    if (before < 0 || before > maxUser || before == 0 && continuation == null) {
      return null;
    }
    var previous = maxUser + 1;
    for (final row in rows) {
      final id = row.id;
      if (id <= 0 || id >= previous || before != 0 && id > before) return null;
      previous = id;
    }
    if (continuation != null) {
      if (continuation >= previous || before > 0 && continuation >= before) {
        return null;
      }
      return (skip: false, next: continuation);
    }
    final skip = rows.firstOrNull?.id == before;
    return (skip: skip, next: rows.length == (skip ? 1 : 0) ? 0 : previous);
  }

  static final _calendar = _loadCalendar();
  static bool get nativeDateContext => _calendar != null;
  static _DateCheck? _loadCalendar() {
    const symbol = 'conest_telegram_date_context_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_DateNative, _DateCheck>(
      symbol,
      isLeaf: true,
    );
  }

  /// Last searchable second, zero for an earlier day, negative on failure.
  static int dateContext(int start, int next, int now, [int timestamp = 0]) {
    final native = _calendar;
    if (native != null) return native(start, next, now, timestamp);
    if (start <= 0 ||
        start > 0x7fffffff ||
        next < start + 20 * 3600 ||
        next > start + 28 * 3600 ||
        now < start ||
        now > 0x7fffffff ||
        timestamp < 0) {
      return -1;
    }
    final through = now < next ? now : next - 1;
    if (timestamp > through) return -1;
    return timestamp > 0 && timestamp < start ? 0 : through;
  }

  static final _media = _loadMedia('conest_telegram_history_media_v1');
  static final _mediaAudio = _loadMedia('conest_telegram_history_media_v2');
  static final _mediaDocument = _loadMedia('conest_telegram_history_media_v3');
  static bool get nativeHistoryDocument => _mediaDocument != null;
  static bool get nativeHistoryMedia => _media != null;
  static bool get nativeHistoryAudio => _mediaAudio != null;
  static _MediaCheck? _loadMedia(String symbol) {
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_MediaNative, _MediaCheck>(
      symbol,
      isLeaf: true,
    );
  }

  /// A file request is authorized for one exact presentation of one row.
  /// A repeated filename or a shared TDLib file ID alone cannot authorize it.
  static bool historyMedia(TgMessage shown, TgMessage fresh) {
    final prior = shown.content.file;
    final file = fresh.content.file;
    if (prior == null ||
        file == null ||
        prior.name != file.name ||
        !shown.content.sameText(fresh.content)) {
      return false;
    }
    List<int> fields(TgMessage row, TgFile media) => [
      row.chatId,
      row.id,
      row.senderId,
      row.date.millisecondsSinceEpoch ~/ 1000,
      (row.editedAt?.millisecondsSinceEpoch ?? 0) ~/ 1000,
      (row.outgoing ? 4 : 0) |
          switch (row.content.kind) {
            TgContentKind.photo => 1,
            TgContentKind.video => 2,
            TgContentKind.videoNote => 3,
            TgContentKind.voice => 8,
            TgContentKind.audio => 9,
            TgContentKind.document => row.saveGranted ? 26 : 10,
            _ => 0,
          },
      media.id,
      media.size,
    ];
    final expected = fields(shown, prior);
    final actual = fields(fresh, file);
    final check = switch (fresh.content.kind) {
      TgContentKind.voice || TgContentKind.audio => _mediaAudio,
      TgContentKind.document => _mediaDocument,
      _ => _media,
    };
    if (check != null) {
      return using((arena) {
        final input = arena<Int64>(16);
        final data = input.asTypedList(16);
        data.setAll(0, expected);
        data.setAll(8, actual);
        return check(input, 16) == 1;
      });
    }
    for (var i = 0; i < 8; i++) {
      if (expected[i] != actual[i]) return false;
    }
    final [chat, id, sender, date, edit, kind, fileId, size] = actual;
    final limit = switch (kind) {
      1 || 5 => TelegramPhoto.bytes,
      2 || 3 || 6 || 7 || 9 || 13 => 256 * 1024 * 1024,
      8 || 12 => 64 * 1024 * 1024,
      26 || 30 => 512 * 1024 * 1024,
      _ => 0,
    };
    return chat != 0 &&
        chat >= -maxUser &&
        chat <= maxUser &&
        id > 0 &&
        id <= maxUser &&
        sender != 0 &&
        sender >= -maxUser &&
        sender <= maxUser &&
        date > 0 &&
        date <= 0x7fffffff &&
        (edit == 0 || edit >= date && edit <= 0x7fffffff) &&
        fileId > 0 &&
        fileId <= 0x7fffffff &&
        size > 0 &&
        size <= limit;
  }

  static const maxTransfers = 2000;
  static final _budget = _loadBudget();
  static bool get nativeBudget => _budget != null;

  static _Budget? _loadBudget() {
    const symbol = 'conest_telegram_download_budget_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_BudgetNative, _Budget>(symbol, isLeaf: true);
  }

  /// Combine a fresh sample of the files volume with outstanding transfers.
  /// A later Android viewing copy is checked against its own cache volume.
  static bool downloadFits(
    TgFile file,
    List<TgFile> transfers, {
    required int free,
    required int total,
    required bool reserve,
  }) {
    if (transfers.length >= maxTransfers) return false;
    final check = _budget;
    if (check != null) {
      int decide(Pointer<Int64> data) => check(
        file.id,
        file.size,
        free,
        total,
        reserve ? 1 : 0,
        data,
        transfers.length,
      );
      if (transfers.isEmpty) return decide(nullptr) == 1;
      return using((arena) {
        final data = arena<Int64>(transfers.length * 3);
        var index = 0;
        for (final other in transfers) {
          data[index++] = other.id;
          data[index++] = other.size;
          data[index++] = other.downloadedBytes;
        }
        return decide(data) == 1;
      });
    }

    // Older native libraries have no transfer admission function.
    bool valid(int id) => id > 0 && id <= 0x7fffffff;
    if (!valid(file.id) ||
        file.size <= 0 ||
        file.size > 512 << 20 ||
        free < file.size ||
        free > total) {
      return false;
    }
    var left = free - file.size;
    for (final other in transfers) {
      if (other.id == file.id ||
          !valid(other.id) ||
          other.size <= 0 ||
          other.downloadedBytes < 0 ||
          other.downloadedBytes > other.size) {
        return false;
      }
      final remaining = other.size - other.downloadedBytes;
      if (remaining > left) return false;
      left -= remaining;
    }
    return left >= 128 << 20 &&
        (!reserve || left >= total ~/ 10 + (total % 10 == 0 ? 0 : 1));
  }

  static final _context = _loadContext('conest_telegram_context_v1');
  static final _unreadContext = _loadContext(
    'conest_telegram_unread_context_v1',
  );
  static bool get nativeContext => _context != null;
  static bool get nativeUnreadContext => _unreadContext != null;
  static _Context? _loadContext(String symbol) {
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_ContextNative, _Context>(
      symbol,
      isLeaf: true,
    );
  }

  /// Each entry is (chat, message, suppression flags), newest first.
  /// Only the first unread lookup adds bit 3 for outgoing messages.
  static ({int visible, int at})? context(
    int chat,
    int anchor,
    List<(int, int, int)> rows, {
    bool firstUnread = false,
  }) {
    if (rows.isEmpty || rows.length > 31) return null;
    final native = firstUnread ? _unreadContext : _context;
    if (native != null) {
      final result = using((arena) {
        final input = arena<Int64>(3 * rows.length);
        for (final (i, row) in rows.indexed) {
          input[3 * i] = row.$1;
          input[3 * i + 1] = row.$2;
          input[3 * i + 2] = row.$3;
        }
        return native(chat, anchor, input, rows.length);
      });
      if (result < 0) return null;
      final at = result >> 32;
      final visible = result & 0xffffffff;
      if (at > 15 ||
          at >= rows.length ||
          visible >> rows.length != 0 ||
          visible & (1 << at) == 0 ||
          (firstUnread
              ? rows[at].$2 <= anchor || rows[at].$3 != 0
              : rows[at].$2 != anchor)) {
        return null;
      }
      return (visible: visible, at: at);
    }
    if (chat == 0 ||
        chat < -maxUser ||
        chat > maxUser ||
        anchor <= 0 ||
        anchor > maxUser) {
      return null;
    }
    var previous = maxUser + 1;
    var at = -1;
    var visible = 0;
    final allowed = firstUnread ? 15 : 7;
    for (final (i, row) in rows.indexed) {
      final (peer, id, flags) = row;
      if (peer != chat ||
          id <= 0 ||
          id >= previous ||
          flags < 0 ||
          flags > allowed) {
        return null;
      }
      previous = id;
      if (flags & 7 == 0) {
        visible |= 1 << i;
        if (id == anchor && i <= 15) at = i;
      }
    }
    if (firstUnread) {
      while (--at >= 0) {
        if (rows[at].$3 & 8 == 0) break;
      }
    }
    return at < 0 || visible & (1 << at) == 0
        ? null
        : (visible: visible, at: at);
  }

  static final _discussion = _loadDiscussion();
  static bool get nativeDiscussion => _discussion != null;
  static _Discussion? _loadDiscussion() {
    const symbol = 'conest_telegram_discussion_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_DiscussionNative, _Discussion>(
      symbol,
      isLeaf: true,
    );
  }

  /// Each entry carries the response's chat, message and topic IDs.
  static ({bool skip, int next})? discussion(
    int chat,
    int root,
    int before,
    List<(int, int, int)> rows,
  ) {
    if (rows.length > 50) return null;
    final native = _discussion;
    if (native != null) {
      final result = using((arena) {
        final input = rows.isEmpty
            ? nullptr.cast<Int64>()
            : arena<Int64>(3 * rows.length);
        for (final (i, row) in rows.indexed) {
          input[3 * i] = row.$1;
          input[3 * i + 1] = row.$2;
          input[3 * i + 2] = row.$3;
        }
        return native(chat, root, before, input, rows.length);
      });
      if (result < 0 || result >= 1 << 54) return null;
      return (skip: result > maxUser, next: result & maxUser);
    }
    if (chat >= 0 ||
        chat < -maxUser ||
        root <= 0 ||
        root > maxUser ||
        before != 0 && (before <= root || before > maxUser)) {
      return null;
    }
    var previous = maxUser + 1;
    for (final (peer, id, topic) in rows) {
      if (peer != chat ||
          id < root ||
          id >= previous ||
          before > 0 && id > before ||
          topic != root && !(id == root && topic == 0)) {
        return null;
      }
      previous = id;
    }
    final skip = rows.firstOrNull?.$2 == before;
    final end = rows.length == (skip ? 1 : 0) || previous == root;
    return (skip: skip, next: end ? 0 : previous);
  }

  static final _historyPage = _loadHistoryPage();
  static bool get nativeHistoryPage => _historyPage != null;
  static _HistoryPage? _loadHistoryPage() {
    const symbol = 'conest_telegram_history_page_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_HistoryPageNative, _HistoryPage>(
      symbol,
      isLeaf: true,
    );
  }

  /// Cache IDs followed by one entry per raw reply slot, zero for failed
  /// decodes. Null rejects a page. An empty selection proves exhaustion.
  static ({TelegramSelection window, bool valid})? historyPage(
    List<int> ids, {
    required int cached,
    required int requested,
    required bool refresh,
  }) {
    if (cached < 0 ||
        cached > maxTelegramMessagesPerChat ||
        requested < 1 ||
        requested > 100 ||
        ids.length < cached ||
        ids.length > cached + requested) {
      return null;
    }
    final select = _historyPage;
    if (select != null) {
      return using((arena) {
        const partial = 1 << 17;
        final count = ids.length;
        final input = count == 0 ? nullptr.cast<Int64>() : arena<Int64>(count);
        final output = count == 0
            ? nullptr.cast<Uint32>()
            : arena<Uint32>(count);
        if (count > 0) input.asTypedList(count).setAll(0, ids);
        final raw = select(
          input,
          count,
          cached,
          requested,
          refresh ? 1 : 0,
          output,
        );
        if (raw == -1) return null;
        return (
          window: _selection(
            raw & ~partial,
            output,
            count,
            maxTelegramMessagesPerChat,
          ),
          valid: raw & partial == 0,
        );
      });
    }

    // Older native libraries only expose the final window selection.
    for (var i = 1; i < cached; i++) {
      if (ids[i - 1] >= ids[i]) return null;
    }
    final before = refresh || cached == 0 ? 0 : ids.first;
    final repeated = before > 0 && ids.length > cached && ids[cached] == before;
    if (ids.length == cached + (repeated ? 1 : 0)) {
      if (refresh || repeated && requested == 1) return null;
      return (window: (positions: const <int>[], more: false), valid: true);
    }
    final positions = [for (var i = 0; i < cached; i++) i];
    var valid = before >= 0 && before <= maxUser;
    var previous = maxUser + 1;
    Set<int>? known;
    for (var i = cached + (repeated ? 1 : 0); i < ids.length; i++) {
      final id = ids[i];
      if (id <= 0 || id > maxUser) {
        valid = false;
        continue;
      }
      if (before > 0 && id >= before) {
        valid = false;
        known ??= ids.take(cached).toSet();
        if (known.contains(id)) continue;
      }
      if (id >= previous) valid = false;
      previous = id;
      positions.add(i);
    }
    if (positions.length == cached) return null;
    final plan = history([for (final i in positions) ids[i]]);
    return (
      window: (
        positions: [for (final i in plan.positions) positions[i]],
        more: plan.more,
      ),
      valid: valid,
    );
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

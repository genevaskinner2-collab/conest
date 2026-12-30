part of 'telegram_bridge.dart';

typedef _BridgeNative =
    Int32 Function(Pointer<Int64>, Size, Size, Int64, Pointer<Uint32>);
typedef _BridgeOrder =
    int Function(Pointer<Int64>, int, int, int, Pointer<Uint32>);
typedef _BridgeDelivery = ({BridgedMessage message, String title, bool saved});
typedef _BatchesNative = Int64 Function(Pointer<Uint32>, Size, Size, Uint32);
typedef _Batches = int Function(Pointer<Uint32>, int, int, int);

/// The native call handles one chat from a single envelope. The wire and
/// saved representations continue to use decimal string IDs.
abstract final class TelegramBridgePolicy {
  static final _native = _load();
  static bool get native => _native != null;

  static final _plan = _loadBatches();
  static bool get nativeBatches => _plan != null;
  static const _shell = 25; // {"type":"tgx","items":[]}

  static _Batches? _loadBatches() {
    const symbol = 'conest_telegram_bridge_batches_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_BatchesNative, _Batches>(
      symbol,
      isLeaf: true,
    );
  }

  /// One bit per row ends a batch. Only wire sizes cross the native boundary,
  /// and every row still needs its live grant at the actual handoff.
  static int _batches(Queue<_BridgeItem> queue, int limit, int budget) {
    const capacity = TelegramBridgeBatcher.maxReceivedItems;
    final count = queue.length.clamp(1, capacity);
    final plan = _plan;
    if (plan != null && budget <= 0xffffffff) {
      return using((arena) {
        final sizes = arena<Uint32>(count);
        var index = 0;
        for (final item in queue.take(count)) {
          sizes[index++] = item.bytes;
        }
        final ends = plan(sizes, count, limit, budget);
        if (ends <= 0 || ends.bitLength != count) {
          throw StateError('Invalid Telegram bridge batch plan.');
        }
        return ends;
      });
    }

    // Compatibility with a package from before the outbound planner.
    var ends = 1 << (count - 1);
    var used = _shell;
    var rows = 0;
    var index = 0;
    for (final item in queue.take(count)) {
      if (rows != 0 && (rows == limit || used + 1 + item.bytes > budget)) {
        ends |= 1 << (index - 1);
        used = _shell;
        rows = 0;
      }
      used += item.bytes + (rows == 0 ? 0 : 1);
      rows++;
      index++;
    }
    return ends;
  }

  static _BridgeOrder? _load() {
    const symbol = 'conest_telegram_bridge_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_BridgeNative, _BridgeOrder>(
      symbol,
      isLeaf: true,
    );
  }

  /// Legacy IDs can contain leading zeroes or occupy twenty decimal digits.
  /// Compare length first and then lexicographic digits, without int64 loss.
  static bool _encode(
    Pointer<Int64> data,
    int at,
    BridgedMessage row,
    int flags,
  ) {
    final id = row.id;
    if (id.isEmpty || id.length > 20) return false;
    var high = 0;
    var low = 0;
    for (var i = 0; i < id.length; i++) {
      final digit = id.codeUnitAt(i) - 48;
      if (digit < 0 || digit > 9) return false;
      if (i < id.length - 10) {
        high = high * 10 + digit;
      } else {
        low = low * 10 + digit;
      }
    }
    data[at] = row.at.microsecondsSinceEpoch;
    data[at + 1] = id.length * 10000000000 + high;
    data[at + 2] = low;
    data[at + 3] = flags | (row.outgoing ? 1 : 0);
    return true;
  }

  /// Null selects the legacy algorithm for a missing native library or
  /// previously stored non-decimal IDs. No partial native result is applied.
  static bool? _merge(
    BridgedChat chat,
    List<_BridgeDelivery> fresh, {
    int? legacyUnread,
    Set<Object?>? restoredIds,
  }) {
    final select = _native;
    final retained = chat.messages.length;
    final count = retained + fresh.length;
    if (select == null ||
        count == 0 ||
        retained > TelegramBridgeInbox.maxMessagesPerChat) {
      return null;
    }
    return using((arena) {
      final input = arena<Int64>(count * 4);
      final read = restoredIds ?? chat._unread;
      for (var i = 0; i < retained; i++) {
        final row = chat.messages[i];
        if (!_encode(input, i * 4, row, read.contains(row.id) ? 2 : 0)) {
          return null;
        }
      }
      for (var i = 0; i < fresh.length; i++) {
        final row = fresh[i];
        if (!_encode(
          input,
          (retained + i) * 4,
          row.message,
          row.title.isNotEmpty ? 4 : 0,
        )) {
          return null;
        }
      }
      final out = arena<Uint32>(count + 4);
      final size = select(input, count, retained, legacyUnread ?? -1, out);
      bool invalidSource(int source) =>
          source != 0 && (source <= retained || source > count);
      if (size < 0 ||
          size > count ||
          size > TelegramBridgeInbox.maxMessagesPerChat ||
          out[0] > fresh.length ||
          invalidSource(out[1]) ||
          invalidSource(out[2]) ||
          out[3] > 1) {
        throw StateError('Invalid Telegram bridge plan.');
      }
      final restoring = fresh.isEmpty;
      if (!restoring && out[0] == 0) return false;

      final rows = <BridgedMessage>[];
      final unread = <String>{};
      final pending = <int>[];
      for (var i = 0; i < size; i++) {
        final value = out[4 + i];
        final index = value & 255;
        if (index >= count || value > 511) {
          throw StateError('Invalid Telegram bridge row.');
        }
        final row = index < retained
            ? chat.messages[index]
            : fresh[index - retained].message;
        rows.add(row);
        if (value & 256 != 0) {
          if (index < retained) {
            unread.add(row.id);
          } else {
            pending.add(index - retained);
          }
        }
      }
      chat.messages
        ..clear()
        ..addAll(rows);
      if (restoring) {
        chat._unread.addAll(unread);
        chat._outOfOrder = restoredIds != null;
      } else {
        chat._unread.removeWhere((id) => !unread.contains(id));
        // Preserve insertion order of the saved unreadIds list.
        for (final index in pending..sort()) {
          chat._unread.add(fresh[index].message.id);
        }
        if (out[3] != 0) chat._outOfOrder = true;
        if (out[1] != 0) chat.title = fresh[out[1] - 1 - retained].title;
        if (out[2] != 0) chat.saved = fresh[out[2] - 1 - retained].saved;
      }
      return true;
    });
  }
}

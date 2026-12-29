import 'dart:ffi';

import 'telegram_native.dart';

typedef _Native = Int32 Function(Int64, Int64, Uint8, Int64, Int64);
typedef _Inbox = int Function(int, int, int, int, int);

enum TelegramInboxChange {
  ignore,
  countOnly,
  withMarker;

  static final _native = _load();
  static bool get native => _native != null;

  static _Inbox? _load() {
    const symbol = 'conest_telegram_inbox_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Inbox>(symbol, isLeaf: true);
  }

  static TelegramInboxChange decide(
    int prior,
    int? floor,
    bool current,
    int next,
    int? marker,
  ) {
    final decide = _native;
    if (decide != null) {
      final output = decide(
        prior,
        floor ?? -1,
        current ? 1 : 0,
        next,
        marker ?? -1,
      );
      return switch (output) {
        1 => countOnly,
        2 => withMarker,
        _ => ignore,
      };
    }
    if (next < 0) return ignore;
    if (marker == null) return current || prior != next ? countOnly : ignore;
    if (marker < (floor ?? 0) ||
        (current && marker == floor && prior == next)) {
      return ignore;
    }
    return withMarker;
  }
}

typedef _ActivityNative =
    Int64 Function(Int64, Uint8, Int64, Int64, Int64, Int64);
typedef _Activity = int Function(int, int, int, int, int, int);

/// TDLib sends both full summaries and changes for a single message.
/// Preserve unrelated counters and never synthesize an inbox read marker.
extension type const TelegramActivity._(int _value) {
  static const empty = TelegramActivity._(0);
  static const _count = 0x7fffffff;
  int get mentions => _value & _count;
  int get reactions => (_value >> 31) & _count;
  bool get marked => _value & (1 << 62) != 0;

  static final _native = _load();
  static bool get native => _native != null;
  static _Activity? _load() {
    const symbol = 'conest_telegram_activity_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_ActivityNative, _Activity>(
      symbol,
      isLeaf: true,
    );
  }

  TelegramActivity update({
    required Object? type,
    required int messageId,
    required int mentions,
    required int reactions,
    required int marked,
  }) {
    final event = switch (type) {
      'chat' => 0,
      'updateChatIsMarkedAsUnread' => 1,
      'updateChatUnreadMentionCount' => 2,
      'updateChatUnreadReactionCount' => 3,
      'updateMessageMentionRead' => 4,
      'updateMessageUnreadReactions' => 5,
      _ => -1,
    };
    if (event < 0) return this;
    final native = _native;
    if (native != null) {
      return TelegramActivity._(
        native(_value, event, messageId, mentions, reactions, marked),
      );
    }
    if (event >= 4 && (messageId <= 0 || messageId >= 1 << 53)) return this;
    var next = _value;
    if (event <= 1 && (marked == 0 || marked == 1)) {
      next = next & ~(1 << 62) | (marked << 62);
    }
    if ((event == 0 || event == 2 || event == 4) &&
        mentions >= 0 &&
        mentions <= _count) {
      next = next & ~_count | mentions;
    }
    if ((event == 0 || event == 3 || event == 5) &&
        reactions >= 0 &&
        reactions <= _count) {
      next = next & ~(_count << 31) | (reactions << 31);
    }
    return TelegramActivity._(next);
  }
}

import 'dart:ffi';

import 'telegram_native.dart';
import 'telegram_models.dart';

typedef _DeliveryNative =
    Int32 Function(Int64, Int64, Int64, Uint8, Uint8, Uint8);
typedef _Delivery = int Function(int, int, int, int, int, int);

/// TDLib reports admission separately from delivery. Early results are
/// already scoped by the caller to the chat and exact submitted draft.
enum TelegramDelivery {
  invalid,
  failed,
  pending,
  sent;

  static final _native = _load();
  static bool get native => _native != null;

  static _Delivery? _load() {
    const symbol = 'conest_telegram_delivery_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_DeliveryNative, _Delivery>(
      symbol,
      isLeaf: true,
    );
  }

  static TelegramDelivery check(
    int destination,
    Map message, {
    Map<int, bool>? earlyFailures,
  }) {
    final chat = tdDecimalInt(message['chat_id']) ?? 0;
    final id = tdDecimalInt(message['id']) ?? 0;
    final outgoing =
        message['@type'] == 'message' && message['is_outgoing'] == true;
    final state = switch (message['sending_state']) {
      null => 0,
      {'@type': 'messageSendingStatePending'} => 1,
      {'@type': 'messageSendingStateFailed'} => 2,
      _ => 3,
    };
    final early = switch (earlyFailures?[id]) {
      null => 0,
      false => 1,
      true => 2,
    };
    final decide = _native;
    if (decide != null) {
      final raw = decide(destination, chat, id, outgoing ? 1 : 0, state, early);
      return raw >= 0 && raw < values.length ? values[raw] : invalid;
    }
    if (destination == 0 ||
        chat != destination ||
        id <= 0 ||
        !outgoing ||
        state == 3) {
      return invalid;
    }
    if (state == 2 || early == 2) return failed;
    return state == 1 && early == 0 ? pending : sent;
  }
}

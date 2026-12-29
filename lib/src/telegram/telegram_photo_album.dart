import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_delivery.dart';
import 'telegram_native.dart';
import 'telegram_policy.dart';

typedef _AlbumNative = Int32 Function(Pointer<Int64>, Size, Uint8);
typedef _Album = int Function(Pointer<Int64>, int, int);
typedef TelegramPhotoSlot = (int, int, int, int, int, int);

/// Photo dimensions and byte counts are checked before dispatch. Afterwards
/// every admitted outgoing row must belong to a single, complete album.
abstract final class TelegramPhotoAlbum {
  static final _check = _load();
  static bool get native => _check != null;
  static _Album? _load() {
    const symbol = 'conest_telegram_photo_album_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_AlbumNative, _Album>(symbol, isLeaf: true);
  }

  static TelegramDelivery check(
    List<TelegramPhotoSlot> slots, {
    required bool response,
  }) {
    if (slots.length < 2 || slots.length > 10) return TelegramDelivery.invalid;
    final native = _check;
    if (native != null) {
      return using((arena) {
        final input = arena<Int64>(slots.length * 6);
        for (final (i, slot) in slots.indexed) {
          input[i * 6] = slot.$1;
          input[i * 6 + 1] = slot.$2;
          input[i * 6 + 2] = slot.$3;
          input[i * 6 + 3] = slot.$4;
          input[i * 6 + 4] = slot.$5;
          input[i * 6 + 5] = slot.$6;
        }
        return switch (native(input, slots.length, response ? 1 : 0)) {
          2 => TelegramDelivery.pending,
          3 => TelegramDelivery.sent,
          _ => TelegramDelivery.invalid,
        };
      });
    }
    var result = TelegramDelivery.sent;
    final ids = <int>{};
    for (final (size, width, height, id, album, status) in slots) {
      if (size < 1 ||
          size > 10 * 1024 * 1024 ||
          width < 1 ||
          width > 10000 ||
          height < 1 ||
          height > 10000) {
        return TelegramDelivery.invalid;
      }
      if (!response) {
        if (id != 0 || album != 0 || status != 0) {
          return TelegramDelivery.invalid;
        }
        continue;
      }
      if (id < 1 ||
          id > TelegramPolicy.maxUser ||
          !ids.add(id) ||
          album == 0 ||
          album != slots.first.$5) {
        return TelegramDelivery.invalid;
      }
      if (status == TelegramDelivery.pending.index) {
        result = TelegramDelivery.pending;
      } else if (status != TelegramDelivery.sent.index) {
        return TelegramDelivery.invalid;
      }
    }
    return response ? result : TelegramDelivery.pending;
  }
}

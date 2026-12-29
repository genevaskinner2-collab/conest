import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';

typedef _Native = Int64 Function(Pointer<Uint16>, Size, Size, Size, Uint8);
typedef _Search = int Function(Pointer<Uint16>, int, int, int, int);

enum TelegramSearchFilter {
  all(0),
  mine(1),
  photos(2),
  videos(3),
  files(4),
  voice(5),
  music(6);

  const TelegramSearchFilter(this._code);
  final int _code;
}

/// Search a bounded chunk of already-visible history. No query or row is
/// retained across calls. UTF-16 case conversion follows the Dart host.
abstract final class TelegramSearch {
  static const chunk = 32;
  static final _native = _load();
  static bool get native => _native != null;

  static _Search? _load() {
    const symbol = 'conest_telegram_search_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Search>(symbol);
  }

  static int _media(TgContentKind kind) => switch (kind) {
    TgContentKind.photo => 2,
    TgContentKind.video || TgContentKind.videoNote => 3,
    TgContentKind.document => 4,
    TgContentKind.voice => 5,
    TgContentKind.audio => 6,
    _ => 0,
  };

  static void append(
    List<TgMessage> output,
    List<TgMessage> rows,
    String folded,
    TelegramSearchFilter filter,
  ) {
    if (rows.isEmpty) return;
    if (rows.length > chunk) {
      throw ArgumentError('Telegram search page too large.');
    }
    if (folded.isEmpty && filter == TelegramSearchFilter.all) {
      output.addAll(rows);
      return;
    }
    final decide = _native;
    final fields = <(int, String, String)>[];
    var size = folded.length;
    var supported = decide != null && size <= 512;
    for (final row in rows) {
      final flags = _media(row.content.kind) | (row.outgoing ? 8 : 0);
      final text = folded.isEmpty ? '' : row.content.text.toLowerCase();
      final name = folded.isEmpty
          ? ''
          : row.content.file?.name.toLowerCase() ?? '';
      fields.add((flags, text, name));
      size += 3 + text.length + name.length;
      supported = supported && text.length <= 65535 && name.length <= 65535;
    }
    if (supported && size <= 131072) {
      final mask = using((arena) {
        final input = arena<Uint16>(size);
        final data = input.asTypedList(size);
        var at = 0;
        void copy(String value) {
          if (value.isEmpty) return;
          data.setRange(at, at + value.length, value.codeUnits);
          at += value.length;
        }

        copy(folded);
        for (final (flags, text, name) in fields) {
          data[at++] = flags;
          data[at++] = text.length;
          data[at++] = name.length;
          copy(text);
          copy(name);
        }
        return decide!(input, size, folded.length, rows.length, filter._code);
      });
      if (mask < 0 || mask >> rows.length != 0) return;
      for (var i = 0; i < rows.length; i++) {
        if ((mask & (1 << i)) != 0) output.add(rows[i]);
      }
      return;
    }

    for (var i = 0; i < rows.length; i++) {
      final (flags, text, name) = fields[i];
      final include = switch (filter) {
        TelegramSearchFilter.all => true,
        TelegramSearchFilter.mine => flags & 8 != 0,
        _ => flags & 7 == filter._code,
      };
      if (include &&
          (folded.isEmpty || text.contains(folded) || name.contains(folded))) {
        output.add(rows[i]);
      }
    }
  }
}

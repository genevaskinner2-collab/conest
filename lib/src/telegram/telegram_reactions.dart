import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';

typedef _Native = Int32 Function(Pointer<Uint16>, Size, Uint8, Pointer<Uint16>);
typedef _Select = int Function(Pointer<Uint16>, int, int, Pointer<Uint16>);

/// Only standard emoji travel to addMessageReaction. Custom IDs, Stars and
/// subscription actions have separate contracts and never enter this menu.
abstract final class TelegramReactions {
  static final _native = _load();
  static bool get native => _native != null;
  static _Select? _load() {
    const symbol = 'conest_telegram_reactions_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Select>(symbol, isLeaf: true);
  }

  static final _controls = RegExp(
    r'[\x00-\x20\x7f-\x9f\u2028-\u202e\u2066-\u2069\ud800-\udfff]',
    unicode: true,
  );
  static bool valid(Object? value) =>
      value is String &&
      value.isNotEmpty &&
      value.length <= 16 &&
      !_controls.hasMatch(value);

  static List<String> project(Set<String> mine, Map? available) {
    final emoji = <String>[];
    final ids = <String, int>{};
    final rows = <(int, int)>[];
    void add(String value, int state) {
      final id = ids.putIfAbsent(value, () {
        emoji.add(value);
        return emoji.length - 1;
      });
      rows.add((id, state));
    }

    for (final value in mine.take(32)) {
      if (valid(value)) add(value, 0);
    }
    var allowed =
        available != null &&
        available['@type'] == 'availableReactions' &&
        available['unavailability_reason'] == null &&
        available['are_tags'] == false;
    if (allowed) {
      var remaining = 256;
      for (final key in const [
        'top_reactions',
        'recent_reactions',
        'popular_reactions',
      ]) {
        final entries = available[key];
        if (entries is! List || entries.length > remaining) {
          allowed = false;
          break;
        }
        remaining -= entries.length;
        for (final entry in entries) {
          if (entry is! Map || entry['@type'] != 'availableReaction') continue;
          final type = entry['type'];
          if (type is! Map || type['@type'] != 'reactionTypeEmoji') continue;
          final value = type['emoji'];
          if (valid(value)) {
            add(value as String, entry['needs_premium'] == false ? 1 : 2);
          }
        }
      }
    }
    if (rows.isEmpty) return const [];
    final select = _native;
    if (select != null) {
      return using((arena) {
        final input = arena<Uint16>(rows.length * 2);
        final output = arena<Uint16>(rows.length);
        for (final (i, row) in rows.indexed) {
          input[2 * i] = row.$1;
          input[2 * i + 1] = row.$2;
        }
        final n = select(input, rows.length, allowed ? 1 : 0, output);
        if (n < 0 || n > emoji.length) return const <String>[];
        return List.unmodifiable([
          for (var i = 0; i < n; i++) emoji[output[i]],
        ]);
      });
    }
    final states = List<int>.filled(emoji.length, 0);
    for (final row in rows) {
      states[row.$1] |= 1 << row.$2;
    }
    return List.unmodifiable([
      for (final (i, value) in emoji.indexed)
        if (states[i] & 1 != 0 || allowed && states[i] == 2) value,
    ]);
  }
}

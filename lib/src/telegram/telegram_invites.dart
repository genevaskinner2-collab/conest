import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';
import 'telegram_policy.dart';

typedef _Native =
    Int32 Function(
      Int64,
      Pointer<Int64>,
      Size,
      Pointer<Int64>,
      Size,
      Pointer<Uint32>,
    );
typedef _Failures =
    int Function(
      int,
      Pointer<Int64>,
      int,
      Pointer<Int64>,
      int,
      Pointer<Uint32>,
    );

abstract final class TelegramInvites {
  static final _native = _load();
  static bool get native => _native != null;

  static _Failures? _load() {
    const symbol = 'conest_telegram_invites_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Failures>(symbol, isLeaf: true);
  }

  /// Null is an invalid roster or response, never a successful invitation.
  static List<int>? failures(int actor, List<int> contacts, List<int> failed) {
    final n = contacts.length;
    if (actor <= 0 ||
        actor > TelegramPolicy.maxUser ||
        n > TelegramPolicy.contacts ||
        failed.length > n) {
      return null;
    }
    if (n == 0) return const [];
    final select = _native;
    if (select != null) {
      return using((arena) {
        final ids = arena<Int64>(n);
        ids.asTypedList(n).setAll(0, contacts);
        final reported = failed.isEmpty
            ? nullptr.cast<Int64>()
            : arena<Int64>(failed.length);
        if (failed.isNotEmpty) {
          reported.asTypedList(failed.length).setAll(0, failed);
        }
        final out = arena<Uint32>(n);
        final count = select(actor, ids, n, reported, failed.length, out);
        if (count != failed.length) return null;
        return List<int>.generate(count, (i) {
          final index = out[i];
          if (index >= n) throw StateError('Invalid Telegram invite index.');
          return index;
        });
      });
    }
    final unmatched = failed.toSet();
    if (unmatched.length != failed.length) return null;
    final seen = <int>{actor};
    final result = <int>[];
    for (var i = 0; i < n; i++) {
      final id = contacts[i];
      if (id <= 0 || id > TelegramPolicy.maxUser || !seen.add(id)) return null;
      if (unmatched.remove(id)) result.add(i);
    }
    return unmatched.isEmpty ? result : null;
  }
}

import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_members.dart';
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

typedef _LimitNative = Uint8 Function(Uint8, Uint8, Uint8, Uint8);
typedef _Limit = int Function(int, int, int, int);

abstract final class TelegramInvites {
  static final _capacity = _loadLimit();
  static bool get nativeLimit => _capacity != null;

  static _Limit? _loadLimit() {
    const symbol = 'conest_telegram_invite_limit_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_LimitNative, _Limit>(symbol, isLeaf: true);
  }

  static int limit(
    bool supergroup,
    TelegramRole role,
    bool defaults,
    bool individual,
  ) {
    final choose = _capacity;
    if (choose != null) {
      final result = choose(
        supergroup ? 1 : 0,
        role.code,
        defaults ? 1 : 0,
        individual ? 1 : 0,
      );
      return result == (supergroup ? 20 : 1) ? result : 0;
    }
    final mayInvite = switch (role) {
      TelegramRole.owner => true,
      TelegramRole.administrator => individual,
      TelegramRole.restricted => defaults && individual,
      TelegramRole.member => defaults,
      TelegramRole.absent => false,
    };
    return mayInvite ? (supergroup ? 20 : 1) : 0;
  }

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

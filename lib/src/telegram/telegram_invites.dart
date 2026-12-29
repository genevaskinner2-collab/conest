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

typedef _ReviewNative = Uint8 Function(Pointer<Int64>, Size);
typedef _Review = int Function(Pointer<Int64>, int);

abstract final class TelegramInvites {
  static final _inviteReview = _loadReview();
  static bool get nativeReview => _inviteReview != null;

  static _Review? _loadReview() {
    const symbol = 'conest_telegram_invite_review_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_ReviewNative, _Review>(symbol, isLeaf: true);
  }

  /// Eligible, joined and pending approval stay distinct. No link, title or
  /// login data is passed to the numeric review policy.
  static int review({
    required int chat,
    required int flags,
    required int grant,
    required int fresh,
    required int rights,
    required int remaining,
    required int elapsedMs,
    int event = 0,
    int result = 0,
  }) {
    final check = _inviteReview;
    if (check != null) {
      return using((arena) {
        final input = arena<Int64>(9);
        input.asTypedList(9).setAll(0, [
          chat,
          flags,
          grant,
          fresh,
          rights,
          remaining,
          elapsedMs,
          event,
          result,
        ]);
        return check(input, 9);
      });
    }
    if (chat < -TelegramPolicy.maxUser ||
        chat > 0 ||
        chat != fresh ||
        flags != rights ||
        flags < 1 ||
        flags > 31 ||
        flags & 3 == 0 ||
        flags & 3 == 1 && flags & 4 != 0 ||
        grant < 0 ||
        grant > 0x7fffffff ||
        remaining < 0 ||
        remaining > grant ||
        elapsedMs < 0 ||
        elapsedMs >= 60000 ||
        grant > 0 &&
            (chat == 0 ||
                remaining == 0 ||
                elapsedMs >= grant * 1000 ||
                (grant - remaining) * 1000 > elapsedMs + 1000)) {
      return 0;
    }
    return switch (event) {
      0 when result == 0 => 1,
      1
          when flags & 8 == 0 &&
              result >= -TelegramPolicy.maxUser &&
              result < 0 &&
              (chat == 0 || chat == result) =>
        2,
      2 when flags & 8 != 0 && result == 0 => 3,
      _ => 0,
    };
  }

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

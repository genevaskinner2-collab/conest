import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';
import 'telegram_policy.dart';

typedef _Native =
    Int32 Function(Int64, Uint8, Uint8, Pointer<Int64>, Size, Pointer<Uint32>);
typedef _Members =
    int Function(int, int, int, Pointer<Int64>, int, Pointer<Uint32>);

enum TelegramRole {
  absent(0),
  member(1),
  restricted(2),
  administrator(3),
  owner(4);

  const TelegramRole(this.code);
  final int code;

  bool get administratorOrOwner => this == administrator || this == owner;

  static TelegramRole parse(Object? status) => switch (status) {
    {'@type': 'chatMemberStatusMember'} => member,
    {'@type': 'chatMemberStatusRestricted', 'is_member': true} => restricted,
    {
      '@type': 'chatMemberStatusAdministrator',
      'rights': {'@type': 'chatAdministratorRights'},
    } =>
      administrator,
    {'@type': 'chatMemberStatusCreator', 'is_member': true} => owner,
    _ => absent,
  };
}

typedef TelegramMember = ({int id, TelegramRole role});

abstract final class TelegramMembers {
  static const limit = 200;
  static final _native = _load();
  static bool get native => _native != null;

  static _Members? _load() {
    const symbol = 'conest_telegram_members_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Members>(symbol, isLeaf: true);
  }

  static TelegramMember? parse(Object? raw) {
    if (raw is! Map || raw['@type'] != 'chatMember') return null;
    final sender = raw['member_id'];
    if (sender is! Map || sender['@type'] != 'messageSenderUser') return null;
    final id = tdDecimalInt(sender['user_id']);
    if (id == null || id <= 0 || id > TelegramPolicy.maxUser) return null;
    return (id: id, role: TelegramRole.parse(raw['status']));
  }

  /// A null result means the response cannot be shown with this authority.
  static List<TelegramMember>? select(
    int actor,
    TelegramRole viewer,
    bool channel,
    List<TelegramMember> members,
  ) {
    final n = members.length;
    if (n > limit) return null;
    final select = _native;
    if (select != null) {
      return using((arena) {
        final pairs = n == 0 ? nullptr.cast<Int64>() : arena<Int64>(n * 2);
        final positions = n == 0 ? nullptr.cast<Uint32>() : arena<Uint32>(n);
        for (var i = 0; i < n; i++) {
          pairs[2 * i] = members[i].id;
          pairs[2 * i + 1] = members[i].role.code;
        }
        final count = select(
          actor,
          viewer.code,
          channel ? 1 : 0,
          pairs,
          n,
          positions,
        );
        if (count < 0 || count > n) return null;
        final result = <TelegramMember>[];
        for (var i = 0; i < count; i++) {
          final at = positions[i];
          if (at >= n) return null;
          result.add(members[at]);
        }
        return result;
      });
    }
    if (actor <= 0 ||
        actor > TelegramPolicy.maxUser ||
        viewer == TelegramRole.absent ||
        (channel && !viewer.administratorOrOwner)) {
      return null;
    }
    final seen = <int, TelegramRole>{};
    final result = <TelegramMember>[];
    for (final member in members) {
      final id = member.id;
      if (id <= 0 || id > TelegramPolicy.maxUser) continue;
      if (id == actor && member.role != viewer) return null;
      final previous = seen[id];
      if (previous != null) {
        if (previous != member.role) return null;
        continue;
      }
      seen[id] = member.role;
      if (id != actor && member.role != TelegramRole.absent) result.add(member);
    }
    return result;
  }
}

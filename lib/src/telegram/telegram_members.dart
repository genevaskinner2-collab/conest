import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';
import 'telegram_policy.dart';

typedef _Native =
    Int32 Function(Int64, Uint8, Uint8, Pointer<Int64>, Size, Pointer<Uint32>);
typedef _Members =
    int Function(int, int, int, Pointer<Int64>, int, Pointer<Uint32>);
typedef _ReviewNative =
    Uint8 Function(Int64, Int64, Uint8, Uint8, Uint8, Uint16);
typedef _Review = int Function(int, int, int, int, int, int);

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
  static final _review = _loadReview();
  static bool get nativeReview => _review != null;

  static _Members? _load() {
    const symbol = 'conest_telegram_members_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Members>(symbol, isLeaf: true);
  }

  static _Review? _loadReview() {
    const symbol = 'conest_telegram_reviewed_group_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_ReviewNative, _Review>(symbol, isLeaf: true);
  }

  /// Collect only explicit settings from the fresh group lookup. The chat
  /// still has to permit the requested content under this particular role.
  static ({TelegramRole role, Object? permissions, bool publisher})?
  reviewedGroup(TgChat chat, Map group) {
    final status = group['status'];
    if (status is! Map) return null;
    final role = TelegramRole.parse(status);
    final rights = role == TelegramRole.owner ? status : status['rights'];
    final kind = switch (chat.kind) {
      TgChatKind.group when chat.supergroupId == 0 => 1,
      TgChatKind.group when chat.basicGroupId == 0 => 2,
      TgChatKind.channel when chat.basicGroupId == 0 => 3,
      _ => 0,
    };
    final actual = switch (group) {
      {'@type': 'basicGroup'} => 1,
      {'@type': 'supergroup', 'is_channel': false} => 2,
      {'@type': 'supergroup', 'is_channel': true} => 3,
      _ => 0,
    };
    final expected = kind == 1 ? chat.basicGroupId : chat.supergroupId;
    final found = tdDecimalInt(group['id']) ?? 0;
    final evidence =
        (group['is_active'] == true ? 1 : 0) |
        (tdDecimalInt(group['upgraded_to_supergroup_id']) == 0 ? 2 : 0) |
        (group['is_forum'] == false ? 4 : 0) |
        (group['is_broadcast_group'] == false ? 8 : 0) |
        (group['is_direct_messages_group'] == false ? 16 : 0) |
        (tdDecimalInt(group['paid_message_star_count']) == 0 ? 32 : 0) |
        (rights is Map && rights['is_anonymous'] == false ? 64 : 0) |
        (group['sign_messages'] == false ? 128 : 0) |
        (group['show_message_sender'] == false ? 256 : 0);
    final review = _review;
    const activeOriginalGroup = 1 | 2;
    const freeOrdinaryGroup = 4 | 8 | 16 | 32;
    const unsignedChannel = freeOrdinaryGroup | 128 | 256;
    final allowed = review != null
        ? review(expected, found, kind, actual, role.code, evidence) == 1
        : expected > 0 &&
              expected == found &&
              kind == actual &&
              role != TelegramRole.absent &&
              switch (kind) {
                1 => evidence & activeOriginalGroup == activeOriginalGroup,
                2 =>
                  evidence & freeOrdinaryGroup == freeOrdinaryGroup &&
                      (!role.administratorOrOwner || evidence & 64 != 0),
                3 => evidence & unsignedChannel == unsignedChannel,
                _ => false,
              };
    if (!allowed) return null;
    return (
      role: role,
      permissions: status['permissions'],
      publisher: rights is Map && rights['can_post_messages'] == true,
    );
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

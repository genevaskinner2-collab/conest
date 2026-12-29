import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../native_library.dart';

enum DiscordRole { owner, administrator, manager, member }

/// A read-only directory from Discord OAuth. Separate from channel and bot IDs.
final class DiscordGuild {
  DiscordGuild._(Map<String, dynamic> row)
    : id = row['id'] as String,
      name = row['name'] as String,
      role = DiscordRole.values.byName(row['role'] as String),
      members = row['members'] as int?,
      online = row['online'] as int?,
      verified = row['verified'] as bool,
      community = row['community'] as bool;

  final String id;
  final String name;
  final DiscordRole role;
  final int? members;
  final int? online;
  final bool verified;
  final bool community;
  late final _folded = name.toLowerCase();
  bool matches(String query) => _folded.contains(query) || id == query;
}

final class DiscordDirectory {
  DiscordDirectory._(Map<String, dynamic> result)
    : userId = result['id'] as String,
      username = result['username'] as String,
      displayName = result['display'] as String,
      guilds = List.unmodifiable(
        (result['guilds'] as List).cast<Map<String, dynamic>>().map(
          DiscordGuild._,
        ),
      );

  final String userId;
  final String username;
  final String displayName;
  final List<DiscordGuild> guilds;

  static bool get available => _project != null;

  factory DiscordDirectory.fromResponses(
    Object? user,
    Object? guilds, {
    String? expected,
  }) => DiscordDirectory._(
    _projection({
      'kind': 'directory',
      'expected': expected,
      'user': user,
      'guilds': guilds,
    }),
  );
}

final class DiscordLinkedAccount {
  DiscordLinkedAccount._(Map<String, dynamic> row)
    : provider = row['provider'] as String,
      name = row['name'] as String,
      verified = row['verified'] as bool,
      revoked = row['revoked'] as bool,
      onProfile = row['public'] as bool;

  final String provider;
  final String name;
  final bool verified;
  final bool revoked;
  final bool onProfile;

  static List<DiscordLinkedAccount> fromResponse(
    Object? data, {
    required String expected,
  }) {
    final result = _projection({
      'kind': 'connections',
      'expected': expected,
      'connections': data,
    });
    final rows = (result['accounts'] as List).cast<Map<String, dynamic>>();
    return List.unmodifiable(rows.map(DiscordLinkedAccount._));
  }
}

final class DiscordMembership {
  DiscordMembership._(Map<String, dynamic> result)
    : guildId = result['guild'] as String,
      nickname = result['nickname'] as String?,
      roleCount = result['roleCount'] as int,
      pending = result['pending'] as bool,
      joined = DateTime.tryParse(result['joined'] as String? ?? ''),
      boosting = DateTime.tryParse(result['boosting'] as String? ?? '');

  final String guildId;
  final String? nickname;
  final int roleCount;
  final bool pending;
  final DateTime? joined;
  final DateTime? boosting;

  factory DiscordMembership.fromResponse(
    Object? member, {
    required String expected,
    required String guildId,
  }) => DiscordMembership._(
    _projection({
      'kind': 'membership',
      'expected': expected,
      'guild': guildId,
      'member': member,
    }),
  );
}

typedef _Native =
    Int32 Function(Pointer<Uint8>, UintPtr, Pointer<Uint8>, UintPtr);
typedef _Project = int Function(Pointer<Uint8>, int, Pointer<Uint8>, int);

_Project? _load() {
  const name = 'conest_discord_directory_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    return library.lookupFunction<_Native, _Project>(name);
  }
  return null;
}

final _project = _load();

Map<String, dynamic> _projection(Map<String, Object?> request) {
  final project = _project;
  if (project == null) throw UnsupportedError('Discord client unavailable.');
  final bytes = utf8.encode(jsonEncode(request));
  const capacity = 256 * 1024;
  if (bytes.length > 2 * 1024 * 1024) throw const FormatException();
  return using((arena) {
    final source = arena<Uint8>(bytes.length);
    source.asTypedList(bytes.length).setAll(0, bytes);
    final output = arena<Uint8>(capacity);
    final size = project(source, bytes.length, output, capacity);
    if (size <= 0 || size > capacity) throw const FormatException();
    return jsonDecode(utf8.decode(output.asTypedList(size)))
        as Map<String, dynamic>;
  });
}

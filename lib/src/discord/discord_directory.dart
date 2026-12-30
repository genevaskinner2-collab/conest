import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../conversation_search.dart';
import '../native_library.dart';

part 'discord_compat.dart';

enum DiscordRole { owner, administrator, manager, member }

enum DiscordServerOrder { name, newest, members, online }

enum DiscordServerGroup { any, owner, administrator, community, verified }

/// Display-only administrative permissions from a server summary.
enum DiscordPrivilege {
  manageServer,
  manageChannels,
  manageRoles,
  manageEvents,
  manageExpressions,
  manageWebhooks,
  viewAuditLog,
  manageMessages,
  manageThreads,
  manageNicknames,
  muteMembers,
  timeoutMembers,
  kickMembers,
  banMembers,
}

enum DiscordBadge {
  staff,
  partner,
  hypeSquad,
  bugHunter,
  bravery,
  brilliance,
  balance,
  earlySupporter,
  bugHunter2,
  earlyDeveloper,
  moderator,
}

DateTime? _created(Object? ms) =>
    ms is int ? DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true) : null;

/// A read-only directory from Discord OAuth. Separate from channel and bot IDs.
final class DiscordGuild {
  DiscordGuild._(Map<String, dynamic> row)
    : id = row['id'] as String,
      name = row['name'] as String,
      iconPath = DiscordDirectory.features.pictures
          ? row['iconPath'] as String?
          : null,
      bannerPath = DiscordDirectory.features.nativePictures
          ? row['bannerPath'] as String?
          : null,
      created = _created(row['created']),
      role = DiscordRole.values.byName(row['role'] as String),
      _bits = row['bits'] as String?,
      privileges = Set.unmodifiable(
        (row['privileges'] as List? ?? const [])
            .cast<String>()
            .map((name) => _privileges[name])
            .whereType<DiscordPrivilege>(),
      ),
      members = row['members'] as int?,
      online = row['online'] as int?,
      verified = row['verified'] as bool,
      community = row['community'] as bool;

  final String id;
  final String name;
  final String? iconPath;
  final String? bannerPath;
  final DateTime? created;
  final DiscordRole role;
  final String? _bits;
  static final _privileges = DiscordPrivilege.values.asNameMap();
  final Set<DiscordPrivilege> privileges;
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
      avatarPath = features.pictures ? result['avatarPath'] as String? : null,
      bannerPath = features.nativePictures
          ? result['bannerPath'] as String?
          : null,
      accent = result['accent'] as int?,
      locale = result['locale'] as String?,
      created = _created(result['created']),
      badges = List.unmodifiable(
        (result['badges'] as List? ?? const [])
            .cast<String>()
            .map((name) => _badges[name])
            .whereType<DiscordBadge>(),
      ),
      tag = result['tag']?['text'] as String?,
      _tagId = result['tag']?['id'] as String?,
      guilds = List.unmodifiable(
        (result['guilds'] as List).cast<Map<String, dynamic>>().map(
          DiscordGuild._,
        ),
      );

  final String userId;
  final String username;
  final String displayName;
  final String? avatarPath;
  final String? bannerPath;
  final int? accent;
  final String? locale;
  static final _badges = DiscordBadge.values.asNameMap();
  final DateTime? created;
  final List<DiscordBadge> badges;
  final String? tag;
  final String? _tagId;
  final List<DiscordGuild> guilds;
  late final DiscordGuild? taggedGuild = _tagId == null
      ? null
      : guilds.where((guild) => guild.id == _tagId).firstOrNull;

  // Only projects fields used by the local query. No login, CDN path,
  // online request or individual member information is involved.
  late final _servers = [
    for (final guild in guilds)
      [
        guild.id,
        guild.name,
        guild.role == DiscordRole.owner,
        guild._bits,
        guild.members,
        guild.online,
        guild.community,
        guild.verified,
      ],
  ];

  Object? _filters;
  List<DiscordGuild> _filtered = const [];

  List<DiscordGuild> findServers({
    DiscordFavorites? favorites,
    String text = '',
    bool favoritesOnly = false,
    bool managed = false,
    DiscordPrivilege? privilege,
    DiscordServerOrder order = DiscordServerOrder.name,
    DiscordServerGroup group = DiscordServerGroup.any,
  }) {
    if (favorites != null && !identical(favorites.directory, this)) {
      throw const FormatException();
    }
    final query = text.trim();
    if (query.length > 1024) return const [];
    if (!features.serverQuery) {
      if (order != DiscordServerOrder.name || group != DiscordServerGroup.any) {
        throw UnsupportedError('Update the Discord client to sort servers.');
      }
      return _legacyServers(
        this,
        favorites,
        text: query,
        managed: managed,
        favoritesOnly: favoritesOnly,
        privilege: privilege,
      );
    }
    // The full server metadata changes only with a refresh or an explicit
    // filter. Typing reuses the order and the shared native UTF-16 scanner.
    final filters = (
      favorites?.ids,
      favoritesOnly,
      managed,
      privilege,
      group,
      order,
    );
    if (_filters != filters) {
      if (!favoritesOnly &&
          !managed &&
          privilege == null &&
          order == DiscordServerOrder.name &&
          group == DiscordServerGroup.any) {
        _filtered = favorites?.ordered ?? guilds;
      } else {
        final result = _projection({
          'kind': 'serverQuery',
          'owner': userId,
          'expected': favorites?.directory.userId ?? userId,
          'servers': _servers,
          'favorites': favorites?.ids ?? const <String>[],
          'managed': managed,
          'favoritesOnly': favoritesOnly,
          'group': group.name,
          'order': order.name,
          'privilege': privilege?.name,
        }, capacity: 2048);
        _filtered = List<DiscordGuild>.unmodifiable([
          for (final i in (result['order'] as List).cast<int>()) guilds[i],
        ]);
      }
      _filters = filters;
    }
    if (query.isEmpty || _filtered.isEmpty) return _filtered;
    final search = ConversationSearch([query.toLowerCase()]);
    final hits = <DiscordGuild>[];
    try {
      var start = 0;
      for (var i = 0; i < _filtered.length; i++) {
        final guild = _filtered[i];
        search.add(guild.id == query ? null : guild._folded);
        if (!search.full && i + 1 < _filtered.length) continue;
        for (var mask = search.take(); mask != 0; mask >>= 1, start++) {
          if (mask.isOdd) hits.add(_filtered[start]);
        }
        start = i + 1;
      }
    } finally {
      search.dispose();
    }
    return hits;
  }

  static bool acceptsPicture(List<int> bytes, {bool banner = false}) =>
      features.pictures &&
      (!banner || features.nativePictures) &&
      bytes.length >= 24 &&
      _projection({
            'kind': 'picture_header',
            if (banner) 'banner': true,
            'bytes': bytes.length,
            'header': bytes.take(24).toList(growable: false),
          }, capacity: 64)['ok'] ==
          true;

  static final features = DiscordFeatures._read();
  static bool get available =>
      features.directory &&
      (!features.advertised || features.grant && features.requests);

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

typedef DiscordServerName = ({String id, String name});

/// A server absent from the latest list may reappear on refresh.
typedef DiscordServerChange = ({
  DiscordServerName? previous,
  DiscordServerName? current,
});

final class _FavoriteOrder {
  _FavoriteOrder._(this.order, this.ids);
  final List<int> order;
  final List<String> ids;
  late final _selected = ids.toSet();

  factory _FavoriteOrder({
    required String expected,
    required String owner,
    required List<String> guilds,
    required List<String> favorites,
    required String edit,
    String? guild,
    bool? enabled,
  }) {
    final result = _projection({
      'kind': 'favorites',
      'expected': expected,
      'owner': owner,
      'guilds': guilds,
      'favorites': favorites,
      'edit': edit,
      'guild': ?guild,
      'enabled': ?enabled,
    }, capacity: 2048);
    final order = (result['order'] as List).cast<int>();
    final count = result['count'] as int;
    return _FavoriteOrder._(
      order,
      List.unmodifiable([for (final index in order.take(count)) guilds[index]]),
    );
  }
}

/// One directory revision and one account. Changing a favorite is local.
/// Only a user-requested offline copy persists the chosen order.
final class DiscordFavorites {
  DiscordFavorites._(this.directory, this._plan);
  final DiscordDirectory directory;
  final _FavoriteOrder _plan;
  List<String> get ids => _plan.ids;
  bool contains(DiscordGuild guild) => _plan._selected.contains(guild.id);
  late final ordered = List<DiscordGuild>.unmodifiable([
    for (final i in _plan.order) directory.guilds[i],
  ]);

  factory DiscordFavorites.open(
    DiscordDirectory directory, {
    DiscordFavorites? previous,
    DiscordOfflineDirectory? saved,
  }) {
    final owner =
        previous?.directory.userId ?? saved?.owner ?? directory.userId;
    final ids = previous?.ids ?? saved?.favorites ?? const <String>[];
    return DiscordFavorites._(
      directory,
      _FavoriteOrder(
        expected: directory.userId,
        owner: owner,
        guilds: [for (final guild in directory.guilds) guild.id],
        favorites: ids,
        edit: 'refresh',
      ),
    );
  }

  DiscordFavorites change(DiscordGuild guild, bool enabled) {
    if (!directory.guilds.contains(guild)) throw const FormatException();
    return DiscordFavorites._(
      directory,
      _FavoriteOrder(
        expected: directory.userId,
        owner: directory.userId,
        guilds: [for (final guild in directory.guilds) guild.id],
        favorites: ids,
        edit: 'set',
        guild: guild.id,
        enabled: enabled,
      ),
    );
  }
}

/// A saved name and ID are never accepted as a live DiscordGuild.
final class DiscordOfflineDirectory {
  DiscordOfflineDirectory._(this._data, this._plan);
  final _FavoriteOrder? _plan;
  String get owner => _data['owner'] as String;
  List<String> get favorites => _plan?.ids ?? const [];
  bool isFavorite(String id) => _plan?._selected.contains(id) ?? false;
  late final ordered = _plan == null
      ? servers
      : List<DiscordServerName>.unmodifiable([
          for (final i in _plan.order) servers[i],
        ]);
  final Map<String, dynamic> _data;
  late final savedAt = DateTime.fromMillisecondsSinceEpoch(
    _data['savedAt'] as int,
    isUtc: true,
  );
  late final servers = List<DiscordServerName>.unmodifiable([
    for (final row in (_data['servers'] as List).cast<Map>())
      (id: row['id'] as String, name: row['name'] as String),
  ]);

  factory DiscordOfflineDirectory.read(String expected, Object? data) {
    if (data is! Map || data['owner'] is! String || data['savedAt'] is! int) {
      throw const FormatException();
    }
    final rows = data['servers'];
    if (rows is! List || rows.length > 200) throw const FormatException();
    final servers = <Map<String, String>>[];
    for (final row in rows) {
      if (row is! Map || row['id'] is! String || row['name'] is! String) {
        throw const FormatException();
      }
      servers.add({'id': row['id'] as String, 'name': row['name'] as String});
    }
    final copy = _projection({
      'kind': 'offline',
      'owner': data['owner'],
      'expected': expected,
      'savedAt': data['savedAt'],
      'servers': servers,
    });
    final favorites = data['favorites'];
    if (favorites == null || !DiscordDirectory.features.favorites) {
      return DiscordOfflineDirectory._(copy, null);
    }
    if (favorites is! List ||
        favorites.length > 200 ||
        favorites.any((id) => id is! String)) {
      throw const FormatException();
    }
    return DiscordOfflineDirectory._(
      copy,
      _FavoriteOrder(
        expected: expected,
        owner: copy['owner'] as String,
        guilds: [
          for (final row in copy['servers'] as List) row['id'] as String,
        ],
        favorites: favorites.cast<String>(),
        edit: 'open',
      ),
    );
  }

  static List<Map<String, String>> _servers(DiscordDirectory directory) => [
    for (final server in directory.guilds)
      {'id': server.id, 'name': server.name},
  ];

  List<DiscordServerChange>? changes(String expected, DiscordDirectory active) {
    if (!DiscordDirectory.features.changes) return null;
    final result = _projection({
      'kind': 'changes',
      'owner': _data['owner'],
      'expected': expected,
      'saved': _data['servers'],
      'user': active.userId,
      'current': _servers(active),
    });
    DiscordServerName current(int index) {
      final server = active.guilds[index];
      return (id: server.id, name: server.name);
    }

    return List<DiscordServerChange>.unmodifiable([
      for (final i in (result['added'] as List).cast<int>())
        (previous: null, current: current(i)),
      for (final pair in (result['renamed'] as List).cast<List>())
        (previous: servers[pair[0] as int], current: current(pair[1] as int)),
      for (final i in (result['absent'] as List).cast<int>())
        (previous: servers[i], current: null),
    ]);
  }

  static Map<String, dynamic> capture(
    DiscordDirectory directory, {
    DiscordFavorites? favorites,
  }) {
    if (favorites != null && !identical(favorites.directory, directory)) {
      throw const FormatException();
    }
    final result = _projection({
      'kind': 'offline',
      'owner': directory.userId,
      'expected': directory.userId,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'servers': _servers(directory),
    });
    if (favorites != null && favorites.ids.isNotEmpty) {
      result['favorites'] = favorites.ids;
    }
    return result;
  }
}

enum DiscordAdmission { ignore, denied, exchange }

/// Only public authorization fields and response shape are passed to
/// native code. The adapter retains the PKCE verifier and authorization code.
abstract final class DiscordBrowserPolicy {
  static Map<String, String> parameters({
    required String application,
    required String state,
    required String challenge,
    required bool connections,
    bool channelPosting = false,
  }) {
    if (channelPosting &&
        (!DiscordDirectory.features.channelPosting || connections)) {
      throw const FormatException();
    }
    if (!DiscordDirectory.features.browser) {
      return {
        'client_id': application,
        'response_type': 'code',
        'prompt': 'consent',
        'scope': _legacyScopes(connections).join(' '),
        'state': state,
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
      };
    }
    return _projection({
      'kind': channelPosting ? 'channelBrowser' : 'browser',
      'application': application,
      'state': state,
      'challenge': challenge,
      'connections': connections,
    }, capacity: 512).cast<String, String>();
  }

  static Duration? openingWindow({
    required String error,
    required Duration elapsed,
    required Duration renewIn,
    required Duration? retryIn,
  }) {
    if (!DiscordDirectory.features.completeSignIn) return null;
    final result = _projection({
      'kind': 'completeSignIn',
      'error': error,
      'elapsed': elapsed.inMicroseconds,
      'renewIn': renewIn.inMicroseconds,
      'retryIn': retryIn?.inMicroseconds ?? 0,
    }, capacity: 64);
    final remaining = result['remaining'];
    return remaining is int && remaining > 0
        ? Duration(microseconds: remaining)
        : null;
  }

  static String? issue(Object? code, {required bool exchange}) {
    if (!DiscordDirectory.features.oauthRecovery ||
        code is! String ||
        code.isEmpty ||
        code.length > 64 ||
        code.contains(RegExp('[^a-z_]'))) {
      return null;
    }
    return _projection({
          'kind': 'oauthIssue',
          'code': code,
          'exchange': exchange,
        }, capacity: 64)['issue']
        as String?;
  }

  static DiscordAdmission admit({
    required String issued,
    required String state,
    required String issuer,
    required int? codeLength,
    required bool error,
    required bool duplicate,
    required bool implicit,
  }) {
    if (!DiscordDirectory.features.browser) {
      if (state != issued ||
          issuer != 'https://discord.com' ||
          duplicate ||
          implicit) {
        return DiscordAdmission.ignore;
      }
      if (error && codeLength == null) return DiscordAdmission.denied;
      if (!error &&
          codeLength != null &&
          codeLength > 0 &&
          codeLength <= 2048) {
        return DiscordAdmission.exchange;
      }
      return DiscordAdmission.ignore;
    }
    final result = _projection({
      'kind': 'redirect',
      'issued': issued,
      'state': state,
      'issuer': issuer,
      'codeLength': codeLength,
      'error': error,
      'duplicate': duplicate,
      'implicit': implicit,
    }, capacity: 64);
    return DiscordAdmission.values.byName(result['admission'] as String);
  }
}

enum DiscordRead {
  authorize,
  resume,
  refresh,
  member,
  connections,
  authorization,
}

/// Construct outbound URLs only from the single path segment accepted by
/// the native policy. Never reuse the pasted string as a URL.
final class DiscordInviteLink {
  const DiscordInviteLink._(this.code);
  final String code;

  Uri get external => Uri.https('discord.com', '/invite/$code');

  static DiscordInviteLink? parse(String raw) {
    if (!DiscordDirectory.features.serverInvite || raw.length > 256) {
      return null;
    }
    try {
      final result = _projection({
        'kind': 'inviteLink',
        'raw': raw,
      }, capacity: 256);
      return DiscordInviteLink._(result['code'] as String);
    } on FormatException {
      return null;
    }
  }
}

final class DiscordServerInvite {
  DiscordServerInvite._(this.link, Map<String, dynamic> data, this.expires)
    : guildId = data['guildId'] as String,
      guildName = data['guildName'] as String,
      channel = data['channel'] as String?,
      members = data['members'] as int?,
      online = data['online'] as int?,
      guest = data['guest'] as bool;

  final DiscordInviteLink link;
  final String guildId;
  final String guildName;
  final String? channel;
  final int? members;
  final int? online;
  final bool guest;
  final DateTime? expires;

  /// Application HTTP overrides use the same Rust projection as the
  /// default native client, which already returns only reviewed fields.
  static DiscordServerInvite? read(
    DiscordInviteLink link,
    Object? result, {
    bool projected = false,
  }) {
    if (result is! Map<String, dynamic>) return null;
    try {
      final data = projected
          ? result
          : _projection({
              'kind': 'serverInvite',
              'code': link.code,
              'invite': result,
            }, capacity: 8192);
      final raw = data['expires'] as String?;
      final expires = raw == null ? null : DateTime.tryParse(raw);
      if (raw != null && expires?.isUtc != true) return null;
      return DiscordServerInvite._(link, data, expires);
    } on FormatException {
      return null;
    }
  }
}

final class DiscordAccess {
  DiscordAccess._(
    this.applicationId,
    this.name,
    this.expires,
    this.connections,
  );

  final String applicationId;
  final String name;
  final DateTime expires;
  final bool connections;

  factory DiscordAccess.fromResponse(
    Object? response, {
    required String application,
    required String expected,
    required bool connections,
  }) {
    final result = _projection({
      'kind': 'authorization',
      'application': application,
      'expected': expected,
      'connections': connections,
      'response': response,
    }, capacity: 2048);
    final expires = DateTime.parse(result['expires'] as String);
    if (!expires.isUtc) throw const FormatException();
    return DiscordAccess._(
      result['application'] as String,
      result['name'] as String,
      expires,
      result['connections'] as bool,
    );
  }
}

/// Sequencing, cooldowns and whether to renew and verify the owner again
/// are native decisions. The adapter supplies a monotonic time snapshot.
final class DiscordReadPlan {
  DiscordReadPlan._(Map<String, dynamic> result)
    : error = result['error'] as String?,
      exchange = result['exchange'] as String?,
      identify = result['identify'] as String?,
      path = result['path'] as String?,
      query = (result['query'] as Map?)?.cast<String, String>();

  final String? error;
  final String? exchange;
  final String? identify;
  final String? path;
  final Map<String, String>? query;

  factory DiscordReadPlan({
    required DiscordRead read,
    required DiscordDirectory? directory,
    required String? expected,
    required String? guildId,
    required bool connections,
    required bool renewable,
    required Duration? renewIn,
    required Duration? retryIn,
  }) => DiscordReadPlan._(
    !DiscordDirectory.features.advertised && !DiscordDirectory.features.requests
        ? _legacyRead(
            read: read,
            directory: directory,
            expected: expected,
            guildId: guildId,
            connections: connections,
            renewable: renewable,
            renewIn: renewIn,
            retryIn: retryIn,
          )
        : _projection({
            'kind': 'request',
            'read': read.name,
            'expected': expected,
            'owner': directory?.userId,
            'connections': connections,
            'renewable': renewable,
            'renewIn': renewIn?.inMicroseconds,
            'retryIn': retryIn?.inMicroseconds ?? 0,
            'guild': guildId,
            'guilds': [
              if (read == DiscordRead.member && directory != null)
                for (final guild in directory.guilds) guild.id,
            ],
          }, capacity: 512),
  );
}

/// Only public grant metadata crosses the projection boundary. Keep the
/// bearer and refresh values exclusively in the platform HTTP adapter.
final class DiscordGrant {
  DiscordGrant._(Map<String, dynamic> result)
    : connections = result['connections'] as bool,
      renewAfter = Duration(seconds: result['renewAfter'] as int);

  final bool connections;
  final Duration renewAfter;

  factory DiscordGrant.fromMetadata({
    required String type,
    required String scope,
    required int seconds,
    required bool includeConnections,
  }) => DiscordGrant._(
    !DiscordDirectory.features.advertised && !DiscordDirectory.features.grant
        ? _legacyGrant(type, scope, seconds, includeConnections)
        : _projection({
            'kind': 'grant',
            'type': type,
            'scope': scope,
            'seconds': seconds,
            'connections': includeConnections,
          }, capacity: 256),
  );

  static List<int?> sessionPlan({
    required List<Map<String, Object>> saved,
    required String edit,
    String? expected,
    Map<String, Object>? next,
    bool? reviewedConnections,
  }) {
    final result = _projection({
      'kind': 'sessions',
      'reviewedConnections': ?reviewedConnections,
      'saved': saved,
      'edit': edit,
      'expected': expected,
      'next': next,
    }, capacity: 1024);
    return (result['plan'] as List).cast<int?>();
  }

  static ({String error, Duration? retryAfter}) failure({
    required int status,
    required bool exchange,
    double? header,
    double? body,
  }) {
    if (!DiscordDirectory.features.advertised &&
        !DiscordDirectory.features.grant) {
      return _legacyFailure(status, exchange, header, body);
    }
    final result = _projection({
      'kind': 'failure',
      'status': status,
      'exchange': exchange,
      'header': header?.isFinite == true ? header : null,
      'body': body?.isFinite == true ? body : null,
    }, capacity: 256);
    final delay = result['seconds'] as int?;
    return (
      error: result['error'] as String,
      retryAfter: delay == null ? null : Duration(seconds: delay),
    );
  }
}

final class DiscordLinkedAccount {
  DiscordLinkedAccount._(Map<String, dynamic> row)
    : provider = row['provider'] as String,
      name = row['name'] as String,
      verified = row['verified'] as bool,
      revoked = row['revoked'] as bool,
      onProfile = row['public'] as bool?,
      friendSync = row['friends'] as bool?,
      showActivity = row['activity'] as bool?;

  final String provider;
  final String name;
  final bool verified;
  final bool revoked;
  final bool? onProfile;
  final bool? friendSync;
  final bool? showActivity;

  late final _folded = '$provider $name'.toLowerCase();
  bool matches(String query) => _folded.contains(query);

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

enum DiscordMemberStatus {
  voiceGuest,
  nameBlocked,
  tagBlocked,
  muted,
  deafened,
  onboarded,
  onboarding,
  guideComplete,
  guideStarted,
  verificationExempt,
  rejoined,
}

final class DiscordMembership {
  DiscordMembership._(this.ownerId, Map<String, dynamic> result)
    : checkedAt = DateTime.now().toUtc(),
      guildId = result['guild'] as String,
      nickname = result['nickname'] as String?,
      avatarPath = DiscordDirectory.features.memberAvatar
          ? result['avatarPath'] as String?
          : null,
      bannerPath = DiscordDirectory.features.nativePictures
          ? result['bannerPath'] as String?
          : null,
      roleCount = result['roleCount'] as int,
      pending = result['pending'] as bool,
      status = List.unmodifiable(
        (result['status'] as List? ?? const [])
            .cast<String>()
            .map((name) => _status[name])
            .whereType<DiscordMemberStatus>(),
      ),
      timeoutUntil = DateTime.tryParse(result['timeoutUntil'] as String? ?? ''),
      joined = DateTime.tryParse(result['joined'] as String? ?? ''),
      boosting = DateTime.tryParse(result['boosting'] as String? ?? '');

  final String ownerId;
  final DateTime checkedAt;
  final String guildId;
  final String? nickname;
  final String? avatarPath;
  final String? bannerPath;
  final int roleCount;
  static final _status = DiscordMemberStatus.values.asNameMap();
  final List<DiscordMemberStatus> status;
  final DateTime? timeoutUntil;
  final bool pending;
  final DateTime? joined;
  final DateTime? boosting;

  factory DiscordMembership.fromResponse(
    Object? member, {
    required String expected,
    required String guildId,
  }) => DiscordMembership._(
    expected,
    _projection({
      'kind': 'membership',
      'expected': expected,
      'guild': guildId,
      'member': member,
    }),
  );
}

typedef DiscordMemberChecks = ({
  List<DiscordMembership> entries,
  Duration validFor,
});

/// A short-lived view of the current user's own membership. The native
/// planner gets only server IDs and sample times, never personal fields.
final class DiscordMemberViews {
  DiscordMemberViews(this.directory);
  final DiscordDirectory directory;
  List<DiscordMembership> _rows = const [];

  List<List<Object>> get _samples => [
    for (final row in _rows)
      [row.guildId, row.checkedAt.millisecondsSinceEpoch],
  ];

  DiscordMemberChecks? checked(DiscordDirectory current, Duration remaining) {
    if (!identical(directory, current) ||
        remaining <= Duration.zero ||
        _rows.isEmpty ||
        !DiscordDirectory.features.memberChecks) {
      return null;
    }
    final result = _projection({
      'kind': 'memberChecks',
      'owner': directory.userId,
      'expected': current.userId,
      'now': DateTime.now().millisecondsSinceEpoch,
      'saved': _samples,
    }, capacity: 256);
    _rows = List.unmodifiable([
      for (final index in (result['order'] as List).cast<int>()) _rows[index],
    ]);
    final expiry = result['expiresMs'];
    if (_rows.isEmpty || expiry is! int || expiry <= 0) return null;
    final age = Duration(milliseconds: expiry);
    return (entries: _rows, validFor: age < remaining ? age : remaining);
  }

  DiscordMembership? lookup(
    DiscordDirectory current,
    String guildId, {
    DiscordMembership? replace,
  }) {
    if (!identical(directory, current) ||
        !current.guilds.any((guild) => guild.id == guildId) ||
        replace != null &&
            (replace.ownerId != current.userId || replace.guildId != guildId)) {
      return null;
    }
    final plan = _projection({
      'kind': 'memberCache',
      'owner': directory.userId,
      'expected': replace?.ownerId ?? current.userId,
      'guild': guildId,
      'insert': replace != null,
      'now': (replace?.checkedAt ?? DateTime.now()).millisecondsSinceEpoch,
      'saved': _samples,
    }, capacity: 256);
    _rows = [
      for (final index in (plan['order'] as List).cast<int?>())
        index == null ? replace! : _rows[index],
    ];
    return _rows.firstOrNull?.guildId == guildId ? _rows.first : null;
  }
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

Map<String, dynamic> _projection(
  Map<String, Object?> request, {
  int capacity = 256 * 1024,
}) {
  final project = _project;
  if (project == null) throw UnsupportedError('Discord client unavailable.');
  final bytes = utf8.encode(jsonEncode(request));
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

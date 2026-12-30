part of 'discord_directory.dart';

/// Early builds shared a symbol but introduced commands incrementally.
/// Probe once, with synthetic non-secret metadata. Never downgrade after
/// an actual operation has failed or after an unknown version announcement.
final class DiscordFeatures {
  const DiscordFeatures._(this._features, this.advertised);
  final Set<String> _features;
  final bool advertised;
  bool get directory => _features.contains('directory');
  bool get connections => _features.contains('connections');
  bool get sessions => _features.contains('sessions');
  bool get sharing => _features.contains('sharing');
  bool get offline => _features.contains('offline');
  bool get changes => offline && _features.contains('changes');
  bool get favorites => _features.contains('favorites');
  bool get serverQuery => _features.contains('serverQuery');
  bool get memberCache => _features.contains('memberCache');
  bool get memberChecks => memberCache && _features.contains('memberChecks');
  bool get membershipStatus => _features.contains('membershipStatus');
  bool get nativeHttp => _features.contains('nativeHttp');
  bool get channelPosting =>
      nativeHttp && browser && _features.contains('channelPosting');
  bool get channelReactions =>
      channelPosting && _features.contains('channelReactions');
  bool get serverInvite => nativeHttp && _features.contains('serverInvite');
  bool get localExport => _features.contains('localExport');
  bool get oauthRecovery => _features.contains('oauthRecovery');
  bool get completeSignIn => _features.contains('completeSignIn');
  bool get pictures => _features.contains('pictures');
  bool get memberAvatar => pictures && _features.contains('memberAvatar');
  bool get nativePictures =>
      nativeHttp && pictures && _features.contains('nativePictures');
  bool get reauthorize => sessions && _features.contains('reauthorize');
  bool get browser => _features.contains('browser');
  bool get authorization => _features.contains('authorization');
  bool get appearance => _features.contains('appearance');
  bool get privileges => _features.contains('privileges');
  bool get badges => _features.contains('badges');
  bool get requests => _features.contains('request');
  bool get grant => _features.contains('grant');

  static DiscordFeatures _read() {
    if (_project == null) return const DiscordFeatures._({}, false);
    Map<String, dynamic>? probe(Map<String, Object?> request) {
      try {
        return _projection(request, capacity: 1024);
      } on FormatException {
        return null;
      }
    }

    final announced = probe({'kind': 'capabilities'});
    if (announced != null) {
      final features = announced['features'];
      return DiscordFeatures._(
        announced['version'] == 1 && features is List
            ? features.whereType<String>().toSet()
            : const {},
        true,
      );
    }
    final profile = probe({
      'kind': 'directory',
      'user': {
        'id': '1',
        'username': 'u',
        'accent_color': 1,
        'locale': 'en-GB',
        'public_flags': 64,
      },
      'guilds': [],
    });
    final links = probe({
      'kind': 'connections',
      'expected': '1',
      'connections': [
        {
          'id': '1',
          'name': 'u',
          'type': 'steam',
          'verified': true,
          'visibility': 0,
          'friend_sync': true,
          'show_activity': false,
        },
      ],
    })?['accounts'];
    final link = links is List && links.length == 1 ? links.single : null;
    return DiscordFeatures._({
      if (profile?['id'] == '1') 'directory',
      if (profile?['created'] is int && profile?['badges'] is List) 'badges',
      if (profile?['accent'] == 1 && profile?['locale'] == 'en-GB')
        'appearance',
      if (link is Map) 'connections',
      if (link is Map && link['friends'] == true && link['activity'] == false)
        'sharing',
      if (probe({'kind': 'sessions', 'edit': 'open', 'saved': []})?['plan']
          is List)
        'sessions',
      if (probe({
            'kind': 'grant',
            'type': 'Bearer',
            'scope': 'identify guilds guilds.members.read',
            'seconds': 60,
            'connections': false,
          })?['renewAfter'] ==
          30)
        'grant',
      if (probe({
            'kind': 'request',
            'read': 'authorize',
            'connections': false,
            'renewable': false,
            'retryIn': 0,
            'guilds': [],
          })?['exchange'] ==
          'authorization_code')
        'request',
    }, false);
  }
}

/// The original name, ID, management and permission filters remain
/// available on older binaries. Additional sort options require Rust.
List<DiscordGuild> _legacyServers(
  DiscordDirectory directory,
  DiscordFavorites? favorites, {
  required String text,
  required bool managed,
  required bool favoritesOnly,
  required DiscordPrivilege? privilege,
}) {
  final needle = text.trim().toLowerCase();
  return (favorites?.ordered ?? directory.guilds)
      .where(
        (g) =>
            (!favoritesOnly || favorites?.contains(g) == true) &&
            (!managed || g.role != DiscordRole.member) &&
            (privilege == null || g.privileges.contains(privilege)) &&
            g.matches(needle),
      )
      .toList(growable: false);
}

/// Compatibility for libraries predating native request plans. Keep the
/// earlier fixed self-only endpoints and the exact owner/scope checks.
Map<String, dynamic> _legacyRead({
  required DiscordRead read,
  required DiscordDirectory? directory,
  required String? expected,
  required String? guildId,
  required bool connections,
  required bool renewable,
  required Duration? renewIn,
  required Duration? retryIn,
}) {
  if (retryIn != null && retryIn > Duration.zero) {
    return {'error': 'rateLimited'};
  }
  if (read == DiscordRead.authorization) return {'error': 'unavailable'};
  final login = read == DiscordRead.authorize;
  final resume = read == DiscordRead.resume;
  final linked = read == DiscordRead.connections;
  final member = read == DiscordRead.member;
  if (login || resume) {
    if (directory != null ||
        renewIn != null ||
        (expected == null) != login ||
        (resume && !DiscordDirectory.features.sessions)) {
      return {'error': 'invalid'};
    }
  } else if (directory == null || directory.userId != expected) {
    return {'error': 'invalid'};
  }
  if (linked && (!connections || !DiscordDirectory.features.connections)) {
    return {'error': 'denied'};
  }
  if (member && directory?.guilds.any((g) => g.id == guildId) != true) {
    return {'error': 'invalid'};
  }
  if (!login && !resume && renewIn == null) return {'error': 'expired'};
  final refresh = resume || (!login && renewIn! <= Duration.zero);
  if (refresh && !renewable) return {'error': 'expired'};
  const me = '/api/v10/users/@me';
  return {
    if (login)
      'exchange': 'authorization_code'
    else if (refresh)
      'exchange': 'refresh_token',
    if (refresh || (!member && !linked)) 'identify': me,
    'path': member
        ? '$me/guilds/$guildId/member'
        : linked
        ? '$me/connections'
        : '$me/guilds',
    if (!member && !linked) 'query': {'with_counts': 'true', 'limit': '200'},
  };
}

Set<String> _legacyScopes(bool links) => {
  'identify',
  'guilds',
  'guilds.members.read',
  if (links) 'connections',
};

Map<String, dynamic> _legacyGrant(
  String type,
  String scope,
  int seconds,
  bool links,
) {
  final required = _legacyScopes(links);
  if (type.toLowerCase() != 'bearer' ||
      seconds < 1 ||
      seconds > 31536000 ||
      scope.length > 256) {
    throw const FormatException();
  }
  for (final value in scope.trim().split(RegExp(r'[ \t\r\n\f]+'))) {
    if (!required.remove(value)) throw const FormatException();
  }
  if (required.isNotEmpty) throw const FormatException();
  return {
    'connections': links,
    'renewAfter': seconds - (seconds ~/ 2).clamp(0, 30),
  };
}

({String error, Duration? retryAfter}) _legacyFailure(
  int status,
  bool exchange,
  double? header,
  double? body,
) {
  if (status == 429) {
    final hints = [
      header,
      body,
    ].whereType<double>().where((s) => s.isFinite && s >= 0);
    final wait = hints.isEmpty
        ? 60
        : hints.reduce((a, b) => a > b ? a : b).clamp(1, 86400).ceil();
    return (error: 'rateLimited', retryAfter: Duration(seconds: wait));
  }
  return (
    error: status == 401 || status == 400 && exchange
        ? 'expired'
        : status == 403
        ? 'denied'
        : 'unavailable',
    retryAfter: null,
  );
}

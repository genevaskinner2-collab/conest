part of 'discord_oauth.dart';

/// Only the OAuth adapter and encrypted vault handle the refresh grant.
/// Stored logins cannot start networking until explicitly selected.
final class DiscordSavedLogin {
  const DiscordSavedLogin._(
    this.userId,
    this.username,
    this.applicationId,
    this.connections,
    this._refresh, [
    this._offline,
  ]);

  factory DiscordSavedLogin._decode(Object? data) {
    if (data is! Map ||
        data['id'] is! String ||
        data['username'] is! String ||
        data['application'] is! String ||
        data['connections'] is! bool ||
        data['refresh'] is! String ||
        !_OAuthConnection._validToken(data['refresh'] as String)) {
      throw const FormatException();
    }
    return DiscordSavedLogin._(
      data['id'] as String,
      data['username'] as String,
      data['application'] as String,
      data['connections'] as bool,
      data['refresh'] as String,
      data['offline'],
    );
  }

  final String userId;
  final String username;
  final String applicationId;
  final bool connections;
  final String _refresh;
  final Object? _offline;

  bool get hasServers => _offline != null && DiscordDirectory.features.offline;
  DiscordOfflineDirectory? openServers() {
    if (!hasServers) return null;
    try {
      return DiscordOfflineDirectory.read(userId, _offline);
    } on FormatException {
      return null;
    }
  }

  DiscordSavedLogin _withServers(Object? data) => DiscordSavedLogin._(
    userId,
    username,
    applicationId,
    connections,
    _refresh,
    data,
  );

  bool _matches(DiscordSavedLogin other) =>
      userId == other.userId &&
      applicationId == other.applicationId &&
      username == other.username &&
      connections == other.connections &&
      _refresh == other._refresh &&
      identical(_offline, other._offline);

  Map<String, Object> get _profile => {
    'id': userId,
    'username': username,
    'application': applicationId,
    'connections': connections,
  };
}

abstract interface class DiscordPersistentConnection
    implements DiscordConnection {
  Future<DiscordDirectory> resume(DiscordSavedLogin saved);
  set onVerified(Future<void> Function(DiscordSavedLogin)? callback);
}

typedef DiscordSessionWrite =
    Future<void> Function(Map<String, Object?>? data, bool Function() current);

/// The vault owns the only durable copy. Rust admits records and determines
/// which slots survive an edit. Dart retains the corresponding opaque grants.
final class DiscordSessionStore {
  DiscordSessionStore({required this.read, required this.write});
  final Map<String, Object?>? Function() read;
  final DiscordSessionWrite write;

  Map<String, Object?>? _source;
  List<DiscordSavedLogin> _saved = const [];
  bool _damaged = false;

  void retire() {
    _source = null;
    _saved = const [];
    _damaged = false;
  }

  bool get damaged {
    _load();
    return _damaged;
  }

  List<DiscordSavedLogin> get saved {
    _load();
    return _saved;
  }

  void _load() {
    final data = read();
    if (identical(_source, data)) return;
    final previous = {for (final record in _saved) record.userId: record};
    retire();
    if (data == null) return;
    _source = data;
    try {
      final rows = data['accounts'];
      if (data['version'] != 1 || rows is! List || rows.length > 64) {
        throw const FormatException();
      }
      final entries = rows
          .map(DiscordSavedLogin._decode)
          .toList(growable: false);
      DiscordGrant.sessionPlan(
        saved: [for (final account in entries) account._profile],
        edit: 'open',
      );
      _saved = List.unmodifiable([
        for (final record in entries)
          if (previous[record.userId]?._matches(record) == true)
            previous[record.userId]!
          else
            record,
      ]);
    } catch (_) {
      // Never replace an unrecognized or unreadable vault record implicitly.
      _damaged = true;
    }
  }

  Future<void> setServers(
    DiscordSavedLogin saved,
    DiscordDirectory? directory,
    bool Function() current, {
    DiscordFavorites? favorites,
  }) async {
    if (directory != null && saved.userId != directory.userId) {
      throw DiscordSignInError.invalid;
    }
    await replace(
      saved,
      saved._withServers(
        directory == null
            ? null
            : DiscordOfflineDirectory.capture(directory, favorites: favorites),
      ),
      current,
      keepServers: false,
    );
  }

  Future<void> replace(
    DiscordSavedLogin? before,
    DiscordSavedLogin? next,
    bool Function() current, {
    bool keepServers = true,
    bool? reviewedConnections,
  }) async {
    if (reviewedConnections != null &&
        (before == null ||
            next == null ||
            !DiscordDirectory.features.reauthorize)) {
      throw DiscordSignInError.invalid;
    }
    final entries = saved;
    if (_damaged ||
        (before != null && !entries.contains(before)) ||
        !current()) {
      throw DiscordSignInError.storage;
    }
    // Rotating a grant never updates the user's explicit offline copy.
    if (keepServers && next != null) {
      final owner = next.userId;
      final prior =
          before ?? entries.where((entry) => entry.userId == owner).firstOrNull;
      if (prior != null) next = next._withServers(prior._offline);
    }
    final plan = DiscordGrant.sessionPlan(
      saved: [for (final entry in entries) entry._profile],
      edit: next == null
          ? 'forget'
          : before == null
          ? 'authorize'
          : reviewedConnections != null
          ? 'reauthorize'
          : 'renew',
      expected: before?.userId,
      next: next?._profile,
      reviewedConnections: reviewedConnections,
    );
    if (before != null && next != null && before._matches(next)) return;
    final ordered = [
      for (final source in plan) source == null ? next! : entries[source],
    ];
    final beforeWrite = _source;
    await write(
      ordered.isEmpty
          ? null
          : {
              'version': 1,
              'accounts': [
                for (final entry in ordered)
                  {
                    ...entry._profile,
                    'refresh': entry._refresh,
                    if (entry._offline != null) 'offline': entry._offline,
                  },
              ],
            },
      () => current() && identical(read(), beforeWrite),
    );
    if (!current()) return;
    _load();
    if (_damaged || _saved.length != ordered.length) {
      throw DiscordSignInError.storage;
    }
    for (var i = 0; i < ordered.length; i++) {
      if (!_saved[i]._matches(ordered[i])) throw DiscordSignInError.storage;
    }
  }

  Future<void> clear(bool Function() current) async {
    if (read() == null || !current()) return;
    if (damaged) throw DiscordSignInError.storage;
    await write(null, current);
    if (!current()) return;
    if (read() != null) throw DiscordSignInError.storage;
    retire();
  }
}

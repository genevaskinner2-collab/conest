part of 'discord_oauth.dart';

/// Only the OAuth adapter and encrypted vault handle the refresh grant.
/// Stored logins cannot start networking until explicitly selected.
final class DiscordSavedLogin {
  const DiscordSavedLogin._(
    this.userId,
    this.username,
    this.applicationId,
    this.connections,
    this._refresh,
  );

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
    );
  }

  final String userId;
  final String username;
  final String applicationId;
  final bool connections;
  final String _refresh;

  bool _matches(DiscordSavedLogin other) =>
      userId == other.userId &&
      applicationId == other.applicationId &&
      username == other.username &&
      connections == other.connections &&
      _refresh == other._refresh;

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

  Future<void> replace(
    DiscordSavedLogin? before,
    DiscordSavedLogin? next,
    bool Function() current,
  ) async {
    final entries = saved;
    if (_damaged ||
        (before != null && !entries.contains(before)) ||
        !current()) {
      throw DiscordSignInError.storage;
    }
    if (before != null && next != null && before._matches(next)) return;
    final plan = DiscordGrant.sessionPlan(
      saved: [for (final entry in entries) entry._profile],
      edit: next == null
          ? 'forget'
          : before == null
          ? 'authorize'
          : 'renew',
      expected: before?.userId,
      next: next?._profile,
    );
    final ordered = [
      for (final source in plan) source == null ? next! : entries[source],
    ];
    await write(
      ordered.isEmpty
          ? null
          : {
              'version': 1,
              'accounts': [
                for (final entry in ordered)
                  {...entry._profile, 'refresh': entry._refresh},
              ],
            },
      current,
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

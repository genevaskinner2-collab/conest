import 'dart:async';

import 'discord_directory.dart';
import 'discord_oauth.dart';

/// Discord browser grants owned by one open Conest profile. A parked
/// account keeps its own in-memory directory and client, but cannot make
/// requests. Only an explicit switch activates it again.
final class DiscordAccounts {
  DiscordAccounts({
    required this.canConnect,
    required this.changed,
    DiscordConnection Function()? connection,
    DiscordSessionStore? store,
  }) : _connection = connection,
       _store = store;

  final bool Function() canConnect;
  final void Function() changed;
  final DiscordConnection Function()? _connection;
  final DiscordSessionStore? _store;

  bool get savedDamaged => _store?.damaged == true;
  bool get canRemember => _store != null && !savedDamaged;
  Iterable<DiscordSavedLogin> get saved =>
      (_store?.saved ?? const <DiscordSavedLogin>[]).where(
        (entry) =>
            entry.userId != _current.directory?.userId &&
            !_parked.containsKey(entry.userId),
      );
  final _parked = <String, DiscordAccount>{};
  late DiscordAccount _current = _newAccount();
  bool _disposed = false;

  DiscordAccount get current => _current;
  bool get signedIn => _parked.isNotEmpty || _current.directory != null;
  Iterable<DiscordDirectory> get others =>
      _parked.values.map((account) => account.directory!);

  DiscordAccount _newAccount() {
    late final DiscordAccount account;
    account = DiscordAccount(
      connection: _connection,
      store: _store,
      canConnect: () =>
          !_disposed && identical(_current, account) && canConnect(),
      changed: () {
        if (_disposed || !identical(_current, account)) return;
        // A reauthorization may return the same person with a different
        // grant. Replace it atomically, never union the two sets of scopes.
        final id = account.directory?.userId;
        if (id != null) _parked.remove(id)?.dispose();
        changed();
      },
    );
    return account;
  }

  bool _canSwitch(Object owner) =>
      !_disposed &&
      identical(owner, _current.selection) &&
      !_current.busy &&
      canConnect();

  void add(Object owner) {
    if (!_canSwitch(owner) || _current.directory == null) return;
    _activate(_newAccount());
  }

  void select(Object owner, DiscordDirectory target) {
    if (!_canSwitch(owner)) return;
    final next = _parked[target.userId];
    if (next == null || !identical(next.directory, target)) return;
    _parked.remove(target.userId);
    _activate(next);
  }

  void _activate(DiscordAccount next) {
    final previous = _current;
    final id = previous.directory?.userId;
    if (id == null) {
      previous.dispose();
    } else {
      previous._selection = Object();
      _parked[id] = previous;
    }
    // Returning to A after A -> B must not reactivate A's old route.
    next._selection = Object();
    _current = next;
    changed();
  }

  Future<void> signOutAll(Object owner) async {
    if (_disposed ||
        !identical(owner, _current.selection) ||
        _current._committing) {
      return;
    }
    retire();
    if (_store == null) {
      changed();
    } else {
      await _current._forget(null);
    }
  }

  void retire() {
    _current.dispose();
    for (final account in _parked.values) {
      account.dispose();
    }
    _parked.clear();
    _store?.retire();
    if (!_disposed) _current = _newAccount();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    retire();
  }
}

/// One local profile's browser grant. Going offline or changing vaults
/// retires the in-memory session. Explicit logout also forgets the grant.
/// The bot carrier, dormant account and preview stores are never consulted.
final class DiscordAccount {
  DiscordAccount({
    required this.canConnect,
    required this.changed,
    DiscordConnection Function()? connection,
    DiscordSessionStore? store,
  }) : _connection =
           connection ?? (() => DiscordConnection(allowed: canConnect)),
       _store = store;

  static const applicationId = String.fromEnvironment(
    'CONEST_DISCORD_CLIENT_ID',
  );
  static bool get configured => validDiscordApplicationId(applicationId);

  final bool Function() canConnect;
  final void Function() changed;
  final DiscordConnection Function() _connection;
  final DiscordSessionStore? _store;
  DiscordSavedLogin? _saved;
  bool _remember = false;
  bool _committing = false;

  bool get committing => _committing;
  bool get remembered => _saved != null;
  DiscordSavedLogin? get savedLogin => _directory == null ? null : _saved;

  Object _selection = Object();
  DiscordConnection? _active;
  DiscordDirectory? _directory;
  DiscordFavorites? _favorites;
  DiscordFavorites? get favorites => _favorites;
  DiscordSignInError? _error;
  bool _readConnections = false;
  bool _busy = false;
  bool _disposed = false;

  /// Bound to a single login, not a particular directory refresh.
  Object? get incarnation => _directory == null ? null : _selection;
  Object get selection => _selection;
  DiscordDirectory? get directory => _directory;
  DiscordSignInError? get error => _error;
  bool get busy => _busy;
  bool get canReadConnections => _directory != null && _readConnections;

  void retire() {
    _selection = Object();
    final retired = _active;
    _active = null;
    _remember = false;
    _committing = false;
    _saved = null;
    _directory = null;
    _favorites = null;
    _readConnections = false;
    _busy = false;
    _error = null;
    retired?.close();
  }

  void dispose() {
    _disposed = true;
    retire();
  }

  Future<void> disconnect(Object owner) async {
    if (_disposed || _committing || !identical(owner, _selection)) return;
    // Cancelling a resume keeps the saved login. Signing out of an
    // established directory forgets it, including earlier grants for this ID.
    final id = _directory?.userId;
    final saved = id == null
        ? null
        : _store?.saved.where((s) => s.userId == id).firstOrNull;
    retire();
    if (saved == null) {
      changed();
    } else {
      await _forget(saved);
    }
  }

  Future<void> forget(Object owner, DiscordSavedLogin entry) async {
    if (_disposed ||
        _busy ||
        !identical(owner, _selection) ||
        _store?.saved.contains(entry) != true ||
        _directory != null) {
      return;
    }
    await _forget(entry);
  }

  void setFavorite(
    Object owner,
    DiscordFavorites current,
    DiscordGuild guild,
    bool enabled,
  ) {
    if (_disposed ||
        _busy ||
        !canConnect() ||
        !identical(owner, _selection) ||
        !identical(current, _favorites) ||
        !identical(current.directory, _directory) ||
        !current.directory.guilds.contains(guild) ||
        current.contains(guild) == enabled) {
      return;
    }
    _favorites = current.change(guild, enabled);
    changed();
  }

  Future<void> saveServers(
    Object owner,
    DiscordSavedLogin entry, {
    DiscordDirectory? directory,
  }) async {
    final store = _store;
    if (_disposed ||
        _busy ||
        !DiscordDirectory.features.offline ||
        store == null ||
        !identical(owner, _selection) ||
        !store.saved.contains(entry) ||
        (_directory != null && !identical(entry, _saved)) ||
        (directory != null &&
            (!identical(directory, _directory) || !canConnect()))) {
      return;
    }
    await _editSaved((current) async {
      await store.setServers(
        entry,
        directory,
        current,
        favorites: directory == null ? null : _favorites,
      );
      if (current() && identical(entry, _saved)) {
        _saved = store.saved.singleWhere(
          (record) => record.userId == entry.userId,
        );
      }
    });
  }

  Future<void> _forget(DiscordSavedLogin? entry) => _editSaved(
    (current) => entry == null
        ? _store!.clear(current)
        : _store!.replace(entry, null, current),
  );

  Future<void> _editSaved(Future<void> Function(bool Function()) change) async {
    final owner = _selection;
    bool current() => !_disposed && identical(owner, _selection);
    _error = null;
    _busy = true;
    _committing = true;
    try {
      changed();
      if (!current()) return;
      await change(current);
    } catch (_) {
      if (current()) _error = DiscordSignInError.storage;
    } finally {
      if (current()) {
        _committing = false;
        _busy = false;
        changed();
      }
    }
  }

  Future<void> resume(
    Object owner,
    DiscordSavedLogin saved, {
    required bool acceptedRisk,
  }) async {
    if (!acceptedRisk ||
        _disposed ||
        _busy ||
        _active != null ||
        !identical(owner, _selection) ||
        !canConnect() ||
        _store?.saved.contains(saved) != true) {
      return;
    }
    final client = _connection();
    if (client is! DiscordPersistentConnection) {
      client.close();
      _error = DiscordSignInError.storage;
      changed();
      return;
    }
    _active = client;
    _selection = Object();
    _readConnections = saved.connections;
    _saved = saved;
    _remember = true;
    await _run((_) => client.resume(saved));
  }

  Future<void> connect({
    required String clientId,
    required Object owner,
    required bool acceptedRisk,
    required DiscordBrowser open,
    bool includeConnections = false,
    bool remember = false,
  }) async {
    if (!acceptedRisk ||
        _disposed ||
        _busy ||
        _active != null ||
        !identical(_selection, owner) ||
        !canConnect() ||
        (remember && (_store == null || _store.damaged)) ||
        !validDiscordApplicationId(clientId)) {
      return;
    }
    _active = _connection();
    _selection = Object();
    _readConnections = includeConnections;
    _remember = remember;
    await _run(
      (client) => client.authorize(
        clientId,
        open,
        includeConnections: includeConnections,
      ),
    );
  }

  Future<void> refresh(DiscordDirectory current) async {
    if (!identical(_directory, current)) return;
    await _run((client) => client.refresh(current.userId));
  }

  bool get canReviewAccess =>
      _directory != null &&
      _active is DiscordAccessReader &&
      DiscordDirectory.features.authorization;

  Future<DiscordAccess?> reviewAccess(DiscordDirectory current) async {
    if (!canReviewAccess || !identical(current, _directory)) return null;
    final result = await _run(
      (client) => (client as DiscordAccessReader).readAccess(current.userId),
    );
    return identical(current, _directory) ? result : null;
  }

  Future<List<DiscordLinkedAccount>?> connections(
    DiscordDirectory current,
  ) async {
    if (!canReadConnections || !identical(current, _directory)) return null;
    final result = await _run((client) => client.connections(current.userId));
    return identical(current, _directory) ? result : null;
  }

  Future<DiscordMembership?> membership(
    DiscordDirectory current,
    DiscordGuild guild,
  ) async {
    if (!identical(_directory, current) || !current.guilds.contains(guild)) {
      return null;
    }
    final result = await _run(
      (client) => client.membership(current.userId, guild.id),
    );
    if (!identical(_directory, current) || result?.guildId != guild.id) {
      return null;
    }
    return result;
  }

  Future<void> _checkpoint(
    DiscordSavedLogin saved,
    bool Function() current,
  ) async {
    if (!current() || !canConnect()) throw DiscordSignInError.cancelled;
    final expected = _directory?.userId ?? _saved?.userId;
    if ((expected != null && saved.userId != expected) ||
        saved.connections != _readConnections) {
      throw DiscordSignInError.invalid;
    }
    final store = _store!;
    _committing = true;
    try {
      changed();
      await store.replace(_saved, saved, () => current() && canConnect());
      if (!current()) return;
      _saved = store.saved.singleWhere((s) => s.userId == saved.userId);
    } catch (_) {
      throw DiscordSignInError.storage;
    } finally {
      if (current()) {
        _committing = false;
        changed();
      }
    }
  }

  Future<T?> _run<T>(
    Future<T> Function(DiscordConnection client) action,
  ) async {
    final client = _active;
    final owner = _selection;
    if (_disposed || _busy || client == null || !canConnect()) return null;
    bool current() => !_disposed && identical(owner, _selection);
    _busy = true;
    _error = null;
    try {
      changed();
      if (!current() || !canConnect()) return null;
      if (_remember) {
        if (client is! DiscordPersistentConnection) {
          throw DiscordSignInError.storage;
        }
        client.onVerified = (saved) => _checkpoint(saved, current);
      }
      final value = await action(client);
      if (!current() || !canConnect()) return null;
      if (value is DiscordDirectory) {
        final expected = _directory?.userId ?? _saved?.userId;
        if (expected != null && expected != value.userId) {
          throw DiscordSignInError.invalid;
        }
      }
      if (_remember && _saved == null) throw DiscordSignInError.storage;
      if (value is DiscordDirectory) {
        if (DiscordDirectory.features.favorites) {
          _favorites = DiscordFavorites.open(
            value,
            previous: _favorites,
            saved: _favorites == null ? _saved?.openServers() : null,
          );
        }
        _directory = value;
      }
      return value;
    } catch (error) {
      if (!current()) return null;
      final reason = switch (error) {
        DiscordSignInError e => e,
        TimeoutException() => DiscordSignInError.timeout,
        FormatException() => DiscordSignInError.invalid,
        _ => DiscordSignInError.unavailable,
      };
      if (_directory == null ||
          reason == DiscordSignInError.offline ||
          reason == DiscordSignInError.expired ||
          reason == DiscordSignInError.invalid ||
          reason == DiscordSignInError.timeout) {
        retire();
        _error = reason;
        changed();
      } else {
        _error = reason;
      }
      return null;
    } finally {
      if (client is DiscordPersistentConnection) client.onVerified = null;
      if (current()) {
        if (!canConnect()) retire();
        _busy = false;
        changed();
      }
    }
  }
}

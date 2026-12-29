import 'dart:async';

import 'discord_directory.dart';
import 'discord_oauth.dart';

/// One local profile's browser grant. Logout, going offline, or changing the
/// vault discards the entire in-memory session, including any refresh token.
/// The bot carrier, dormant account and preview stores are never consulted.
final class DiscordAccount {
  DiscordAccount({
    required this.canConnect,
    required this.changed,
    DiscordConnection Function()? connection,
  }) : _connection = connection ?? DiscordConnection.new;

  static const applicationId = String.fromEnvironment(
    'CONEST_DISCORD_CLIENT_ID',
  );
  static bool get configured => validDiscordApplicationId(applicationId);

  final bool Function() canConnect;
  final void Function() changed;
  final DiscordConnection Function() _connection;

  Object _selection = Object();
  DiscordConnection? _active;
  DiscordDirectory? _directory;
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
    _directory = null;
    _readConnections = false;
    _busy = false;
    _error = null;
    retired?.close();
  }

  void dispose() {
    _disposed = true;
    retire();
  }

  void disconnect(Object owner) {
    if (_disposed || !identical(owner, _selection)) return;
    retire();
    changed();
  }

  Future<void> connect({
    required String clientId,
    required Object owner,
    required bool acceptedRisk,
    required DiscordBrowser open,
    bool includeConnections = false,
  }) async {
    if (!acceptedRisk ||
        _disposed ||
        _busy ||
        _active != null ||
        !identical(_selection, owner) ||
        !canConnect() ||
        !validDiscordApplicationId(clientId)) {
      return;
    }
    _active = _connection();
    _selection = Object();
    _readConnections = includeConnections;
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

  Future<T?> _run<T>(
    Future<T> Function(DiscordConnection client) action,
  ) async {
    final client = _active;
    final owner = _selection;
    if (_disposed || _busy || client == null) return null;
    bool current() => !_disposed && identical(owner, _selection);
    _busy = true;
    _error = null;
    try {
      changed();
      if (!current() || !canConnect()) return null;
      final value = await action(client);
      if (!current() || !canConnect()) return null;
      if (value is DiscordDirectory) {
        if (_directory != null && _directory!.userId != value.userId) {
          throw DiscordSignInError.invalid;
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
      if (current()) {
        if (!canConnect()) retire();
        _busy = false;
        changed();
      }
    }
  }
}

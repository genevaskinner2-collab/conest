import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'discord_directory.dart';
import 'discord_oauth.dart';

part 'discord_picture.dart';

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
    previous._picture?.cancel();
    previous._clearMemberships();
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
  String? _expiredUser;
  bool _remember = false;
  bool _committing = false;

  bool get committing => _committing;
  bool get remembered => _saved != null;

  bool needsSignIn(DiscordSavedLogin entry) =>
      !_disposed &&
      _directory == null &&
      _expiredUser == entry.userId &&
      DiscordDirectory.features.reauthorize &&
      _store?.saved.contains(entry) == true;
  DiscordSavedLogin? get savedLogin => _directory == null ? null : _saved;

  Object _selection = Object();
  DiscordConnection? _active;
  ({Object owner, DiscordPersistentConnection client})? _replacement;
  Object? get replacementOwner => _replacement?.owner;
  DiscordDirectory? _directory;
  DiscordFavorites? _favorites;
  DiscordFavorites? get favorites => _favorites;
  DiscordSignInError? _error;
  DiscordPostTarget? _destination;
  DiscordPostTarget? get _postTarget => _destination;
  set _postTarget(DiscordPostTarget? target) {
    if (!identical(_destination, target)) _sentPosts = const [];
    _destination = target;
  }

  List<DiscordPostReceipt> _sentPosts = const [];
  List<DiscordPostReceipt> get sentChannelPosts =>
      postTarget == null ? const [] : _sentPosts;
  DiscordPostingError? _postingError;
  Object? _choice;
  DiscordPictureRequest? _picture;
  final _clock = Stopwatch()..start();
  Duration _pictureRetry = Duration.zero;
  Timer? _retryTimer;
  Timer? _openingTimer;
  DiscordPendingLogin? _opening;
  DateTime? _retryAt;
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
  DateTime? get retryAt =>
      _retryAt != null && !_disposed && canConnect() ? _retryAt : null;

  DiscordPendingLogin? get pendingLogin =>
      !_disposed && _opening != null && canConnect() ? _opening : null;

  void _clearOpening() {
    _openingTimer?.cancel();
    _openingTimer = null;
    _opening = null;
  }

  bool _keepOpening(DiscordConnection client, DiscordSignInError reason) {
    if (_opening != null ||
        _directory != null ||
        _saved != null ||
        client is! DiscordLoginContinuation ||
        !DiscordDirectory.features.completeSignIn ||
        (reason != DiscordSignInError.unavailable &&
            reason != DiscordSignInError.readTimeout &&
            reason != DiscordSignInError.rateLimited)) {
      return false;
    }
    final prompt = client.pending;
    if (prompt == null || prompt.window <= Duration.zero) return false;
    _opening = prompt;
    if (reason == DiscordSignInError.rateLimited) _showCooldown(client);
    _openingTimer = Timer(prompt.window, () {
      if (!identical(_opening, prompt) || _committing) return;
      retire();
      _error = DiscordSignInError.expired;
      changed();
    });
    return true;
  }

  Future<void> completeLogin(Object owner, DiscordPendingLogin prompt) async {
    final client = _active;
    if (client is! DiscordLoginContinuation ||
        !identical(owner, _selection) ||
        !identical(prompt, pendingLogin) ||
        _busy ||
        _retryAt != null) {
      return;
    }
    await _run((_) => client.complete(prompt));
  }

  void _cancelCooldown() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAt = null;
  }

  /// One UI wake-up per 429 response on a live grant. The transport
  /// independently checks the monotonic deadline before every request.
  void _showCooldown(DiscordConnection client) {
    if (client is! DiscordRetryInfo) return;
    final wait = client.retryIn;
    if (wait == null || wait <= Duration.zero) return;
    _cancelCooldown();
    _retryAt = DateTime.now().add(wait);
    _retryTimer = Timer(wait + const Duration(milliseconds: 1), () {
      _retryTimer = null;
      _retryAt = null;
      if (_error == DiscordSignInError.rateLimited) _error = null;
      if (!_disposed && canConnect()) changed();
    });
  }

  void retire() {
    _clearOpening();
    _cancelCooldown();
    _picture?.cancel();
    final pending = _replacement;
    _replacement = null;
    pending?.client.close();
    _selection = Object();
    final retired = _active;
    _active = null;
    _remember = false;
    _committing = false;
    _saved = null;
    _expiredUser = null;
    _directory = null;
    _favorites = null;
    _postTarget = null;
    _postingError = null;
    _choice = null;
    _readConnections = false;
    _busy = false;
    _error = null;
    retired?.close();
  }

  void dispose() {
    _disposed = true;
    retire();
  }

  /// The same person may have an earlier saved grant while using a
  /// temporary session. Only [savedLogin] can be updated by this session.
  DiscordSavedLogin? get storedLogin {
    final id = _directory?.userId;
    return id == null
        ? null
        : _store?.saved.where((s) => s.userId == id).firstOrNull;
  }

  /// Stop using this grant without changing the saved sign-in. A future
  /// resume requires another explicit choice and a fresh identity check.
  void closeSession(Object owner, DiscordSavedLogin saved) {
    if (_disposed ||
        _busy ||
        !identical(owner, incarnation) ||
        !identical(saved, storedLogin)) {
      return;
    }
    retire();
    changed();
  }

  Future<void> disconnect(Object owner) async {
    if (_disposed || _committing || !identical(owner, _selection)) return;
    // Cancelling a resume keeps the saved login. Signing out of an
    // established directory forgets it, including earlier grants for this ID.
    final saved = storedLogin;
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

  DiscordPictureRequest? picture(
    Object owner,
    DiscordDirectory current, {
    DiscordGuild? guild,
    DiscordMembership? membership,
    bool banner = false,
  }) {
    if (_disposed ||
        _busy ||
        _picture != null ||
        _clock.elapsed < _pictureRetry ||
        !identical(owner, incarnation) ||
        !identical(current, _directory) ||
        !canConnect() ||
        (guild != null && !current.guilds.contains(guild))) {
      return null;
    }
    final Duration? window;
    if (_active case DiscordImageLifetime session) {
      window = session.remainingAccess(current);
      if (window == null || window <= Duration.zero) return null;
    } else {
      window = null;
    }
    final String? path;
    if (membership == null) {
      path = guild == null
          ? (banner ? current.bannerPath : current.avatarPath)
          : (banner ? guild.bannerPath : guild.iconPath);
    } else {
      if (_active case DiscordMembershipHistory client
          when guild != null &&
              membership.ownerId == current.userId &&
              membership.guildId == guild.id &&
              identical(
                client.recentMembership(current, guild.id),
                membership,
              )) {
        path = banner ? membership.bannerPath : membership.avatarPath;
      } else {
        return null;
      }
    }
    return path == null
        ? null
        : (_picture = DiscordPictureRequest._(
            this,
            owner,
            current,
            path,
            guild?.id,
            banner,
            window,
          ));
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

  void cancelReplacement(Object owner) {
    final pending = _replacement;
    if (_disposed ||
        _committing ||
        pending == null ||
        !identical(pending.owner, owner)) {
      return;
    }
    _replacement = null;
    _busy = false;
    pending.client.close();
    changed();
  }

  /// A fresh browser grant for a saved account can change linked-account
  /// access. Retain the previous login until the replacement is verified
  /// and the encrypted vault has committed it.
  Future<void> reauthorize(
    Object owner,
    DiscordSavedLogin saved, {
    required bool acceptedRisk,
    required bool includeConnections,
    required DiscordBrowser open,
  }) async {
    final store = _store;
    if (!acceptedRisk ||
        _disposed ||
        _busy ||
        !DiscordDirectory.features.reauthorize ||
        includeConnections && !DiscordDirectory.features.connections ||
        !identical(owner, _selection) ||
        !canConnect() ||
        store == null ||
        !store.saved.contains(saved) ||
        _active != null && !identical(_saved, saved)) {
      return;
    }
    final candidate = _connection();
    if (identical(candidate, _active)) return;
    if (candidate is! DiscordPersistentConnection) {
      candidate.close();
      _error = DiscordSignInError.storage;
      changed();
      return;
    }
    final attempt = Object();
    _replacement = (owner: attempt, client: candidate);
    bool current() =>
        !_disposed &&
        identical(_selection, owner) &&
        identical(replacementOwner, attempt) &&
        canConnect();
    _busy = true;
    _error = null;
    DiscordSavedLogin? issued;
    candidate.onVerified = (grant) async {
      if (!current()) throw DiscordSignInError.cancelled;
      if (issued != null ||
          grant.userId != saved.userId ||
          grant.applicationId != saved.applicationId ||
          grant.connections != includeConnections) {
        throw DiscordSignInError.invalid;
      }
      issued = grant;
    };
    try {
      changed();
      if (!current()) return;
      final data = await candidate.authorize(
        saved.applicationId,
        open,
        includeConnections: includeConnections,
      );
      if (!current()) return;
      final grant = issued;
      if (grant == null || data.userId != saved.userId) {
        throw DiscordSignInError.invalid;
      }
      final favorites = DiscordDirectory.features.favorites
          ? DiscordFavorites.open(
              data,
              previous: _favorites,
              saved: _favorites == null ? saved.openServers() : null,
            )
          : null;
      _committing = true;
      changed();
      if (!current()) return;
      try {
        await store.replace(
          saved,
          grant,
          current,
          reviewedConnections: includeConnections,
        );
      } catch (_) {
        throw DiscordSignInError.storage;
      }
      if (!current()) return;
      final replacement = store.saved.singleWhere(
        (s) => s.userId == saved.userId,
      );
      _cancelCooldown();
      _picture?.cancel();
      final previous = _active;
      _selection = Object();
      _active = candidate;
      _expiredUser = null;
      _saved = replacement;
      _remember = true;
      _readConnections = includeConnections;
      _directory = data;
      _favorites = favorites;
      _postTarget = null;
      _postingError = null;
      previous?.close();
    } catch (error) {
      if (current()) _error = _reason(error);
    } finally {
      candidate.onVerified = null;
      if (!identical(candidate, _active)) candidate.close();
      if (identical(replacementOwner, attempt)) {
        _replacement = null;
        _busy = false;
        _committing = false;
        if (!canConnect()) retire();
        changed();
      }
    }
  }

  Future<void> refresh(DiscordDirectory current) async {
    if (!identical(_directory, current)) return;
    await _run((client) => client.refresh(current.userId));
  }

  DiscordChannelGateway? get _posting {
    final active = _active;
    return active is DiscordChannelAccess
        ? (active as DiscordChannelAccess).posting
        : null;
  }

  bool get canPostToChannel =>
      !_disposed && _directory != null && canConnect() && _posting != null;
  DiscordPostTarget? get postTarget => canPostToChannel ? _postTarget : null;
  DiscordPostingError? get postingError => _postingError;

  bool _postCurrent(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget? target,
  ) =>
      canPostToChannel &&
      identical(owner, incarnation) &&
      identical(current, _directory) &&
      identical(target, _postTarget) &&
      (target == null || target.server(current) != null);

  Future<void> chooseChannel(
    Object owner,
    DiscordDirectory current,
    Object choice,
    DiscordBrowser open,
  ) async {
    if (_busy || retryAt != null || !_postCurrent(owner, current, null)) return;
    _choice = choice;
    try {
      await _run((_) async {
        if (!identical(_choice, choice)) return;
        final gateway = _posting!;
        final target = await gateway.choose(current, open);
        if (!_postCurrent(owner, current, null)) return;
        if (!identical(_choice, choice)) {
          // A route may close after the gateway delivered its result but
          // before this continuation runs. Clear only its local credential.
          await gateway.forget(current, target);
          return;
        }
        if (target.server(current) == null) throw DiscordPostingError.consent;
        _postTarget = target;
      });
    } finally {
      if (identical(_choice, choice)) _choice = null;
    }
  }

  void cancelChannelChoice(Object choice) {
    if (!identical(_choice, choice)) return;
    _choice = null;
    _posting?.cancelChoice();
  }

  Future<String?> sendChannelText(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
    String text,
  ) async {
    if (!_postCurrent(owner, current, target) ||
        text.trim().isEmpty ||
        text.length > 2000) {
      return null;
    }
    final message = await _run((_) async {
      final receipt = await _posting!.send(current, target, text);
      if (_postCurrent(owner, current, target)) _recordPost(receipt);
      return receipt.id;
    });
    return _postCurrent(owner, current, target) ? message : null;
  }

  // The native session owns the bounded receipt window. Never project
  // message bodies from the channel or persist this text in a saved login.
  void _recordPost(DiscordPostReceipt receipt) {
    _sentPosts = List.unmodifiable([
      if (receipt.revision != null) receipt,
      for (final entry in _sentPosts)
        if (entry.id != receipt.id && entry.id != receipt.expired) entry,
    ]);
  }

  bool get canReadPostReactions =>
      canPostToChannel && _posting?.supportsPostReactions == true;

  Future<List<DiscordPostReaction>?> readPostReactions(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt post,
  ) async {
    if (!canReadPostReactions) return null;
    return _usePost(owner, current, target, post, (gateway, active) async {
      final result = await gateway.reactions(current, target, post);
      return active() ? result : null;
    });
  }

  void _forgetPost(DiscordPostReceipt post) {
    _sentPosts = List.unmodifiable(
      _sentPosts.where((item) => !identical(item, post)),
    );
  }

  Future<T?> _usePost<T>(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt post,
    Future<T?> Function(DiscordChannelGateway gateway, bool Function() active)
    use,
  ) async {
    bool active() =>
        _postCurrent(owner, current, target) && _sentPosts.contains(post);
    if (post.revision == null || !active()) return null;
    return _run<T?>((_) async {
      if (!active()) return null;
      try {
        return await use(_posting!, active);
      } on DiscordPostingError catch (issue) {
        if (issue == DiscordPostingError.postChanged && active()) {
          _forgetPost(post);
        }
        rethrow;
      }
    });
  }

  Future<bool> editChannelPost(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt post,
    String text,
  ) => _changeChannelPost(owner, current, target, post, text);

  Future<bool> deleteChannelPost(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt post,
  ) => _changeChannelPost(owner, current, target, post, null);

  Future<bool> _changeChannelPost(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt post,
    String? replacement,
  ) async {
    if (replacement != null &&
        (replacement == post.text ||
            replacement.trim().isEmpty ||
            replacement.length > 2000)) {
      return false;
    }
    return await _usePost<bool>(owner, current, target, post, (
          gateway,
          active,
        ) async {
          if (replacement == null) {
            await gateway.deletePost(current, target, post);
            if (!active()) return false;
            _forgetPost(post);
          } else {
            final receipt = await gateway.editPost(
              current,
              target,
              post,
              replacement,
            );
            if (!active() || receipt.id != post.id) return false;
            _recordPost(receipt);
          }
          return true;
        }) ??
        false;
  }

  Future<bool> removeChannel(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
  ) => _closeChannel(owner, current, target, removeFromDiscord: true);

  Future<bool> disconnectChannel(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target,
  ) => _closeChannel(owner, current, target, removeFromDiscord: false);

  Future<bool> _closeChannel(
    Object owner,
    DiscordDirectory current,
    DiscordPostTarget target, {
    required bool removeFromDiscord,
  }) async {
    if (!_postCurrent(owner, current, target)) return false;
    return await _run((_) async {
          if (!_postCurrent(owner, current, target)) return false;
          if (removeFromDiscord) {
            await _posting!.remove(current, target);
          } else {
            await _posting!.forget(current, target);
          }
          if (!_postCurrent(owner, current, target)) return false;
          _postTarget = null;
          return true;
        }, localDisconnect: !removeFromDiscord) ??
        false;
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

  bool get canReviewInvites =>
      DiscordDirectory.features.serverInvite &&
      _active is DiscordInviteReader &&
      incarnation != null;

  Duration? inviteWindow(Object owner, DiscordDirectory current) {
    if (!canReviewInvites ||
        !identical(owner, incarnation) ||
        !identical(current, _directory) ||
        !canConnect()) {
      return null;
    }
    final remaining = (_active as DiscordInviteReader).inviteWindow(current);
    return remaining != null && remaining > Duration.zero ? remaining : null;
  }

  Future<DiscordServerInvite?> reviewInvite(
    Object owner,
    DiscordDirectory current,
    DiscordInviteLink link,
  ) async {
    if (inviteWindow(owner, current) == null) return null;
    final result = await _run(
      (client) => (client as DiscordInviteReader).readInvite(current, link),
    );
    if (result == null ||
        !identical(result.link, link) ||
        inviteWindow(owner, current) == null) {
      return null;
    }
    return result;
  }

  bool get canViewChecks =>
      DiscordDirectory.features.memberChecks &&
      _active is DiscordMembershipHistory &&
      incarnation != null;

  DiscordMemberChecks? checkedMemberships(
    Object owner,
    DiscordDirectory current,
  ) {
    if (!canViewChecks ||
        !identical(owner, incarnation) ||
        !identical(current, _directory) ||
        !canConnect()) {
      return null;
    }
    final result = (_active as DiscordMembershipHistory).checkedMemberships(
      current,
    );
    if (result == null ||
        result.validFor <= Duration.zero ||
        result.entries.any((entry) => entry.ownerId != current.userId)) {
      return null;
    }
    return result;
  }

  void _clearMemberships() {
    if (_active case DiscordMembershipHistory history) {
      history.clearMemberships();
    }
  }

  Future<DiscordMembership?> membership(
    DiscordDirectory current,
    DiscordGuild guild, {
    bool refresh = false,
  }) async {
    if (_disposed ||
        _busy ||
        !identical(_directory, current) ||
        !current.guilds.contains(guild) ||
        !canConnect()) {
      return null;
    }
    if (_active case DiscordMembershipHistory history
        when !refresh &&
            (_error == null || _error == DiscordSignInError.rateLimited)) {
      final recent = history.recentMembership(current, guild.id);
      if (recent != null &&
          recent.ownerId == current.userId &&
          recent.guildId == guild.id) {
        return recent;
      }
    }
    final owner = _selection;
    final result = await _run(
      (client) => client.membership(current.userId, guild.id),
    );
    if (!identical(owner, _selection) ||
        !identical(_directory, current) ||
        result == null ||
        result.guildId != guild.id ||
        result.ownerId != current.userId ||
        !canConnect()) {
      return null;
    }
    return result;
  }

  Future<void> _checkpoint(
    DiscordSavedLogin saved,
    bool Function() current,
  ) async {
    if (!current() || !canConnect()) throw DiscordSignInError.cancelled;
    final expected = _directory?.userId ?? _saved?.userId ?? _opening?.userId;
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

  static DiscordSignInError _reason(Object error) => switch (error) {
    DiscordSignInError e => e,
    TimeoutException() => DiscordSignInError.timeout,
    FormatException() => DiscordSignInError.invalid,
    _ => DiscordSignInError.unavailable,
  };

  Future<T?> _run<T>(
    Future<T> Function(DiscordConnection client) action, {
    bool localDisconnect = false,
  }) async {
    final client = _active;
    final owner = _selection;
    if (_disposed ||
        _busy ||
        _retryAt != null && !localDisconnect ||
        client == null ||
        !canConnect()) {
      return null;
    }
    bool current() => !_disposed && identical(owner, _selection);
    _busy = true;
    _error = null;
    _postingError = null;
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
        final expected =
            _directory?.userId ?? _saved?.userId ?? _opening?.userId;
        if (expected != null && expected != value.userId) {
          throw DiscordSignInError.invalid;
        }
      }
      if (_remember && _saved == null) throw DiscordSignInError.storage;
      if (value is DiscordDirectory) {
        _picture?.cancel();
        if (DiscordDirectory.features.favorites) {
          _favorites = DiscordFavorites.open(
            value,
            previous: _favorites,
            saved: _favorites == null ? _saved?.openServers() : null,
          );
        }
        _clearOpening();
        _expiredUser = null;
        if (_postTarget?.server(value) == null) _postTarget = null;
        _directory = value;
      }
      return value;
    } on DiscordPostingError catch (issue) {
      if (current()) {
        _postingError = issue;
        if (issue == DiscordPostingError.changed) _postTarget = null;
      }
      return null;
    } catch (error) {
      if (!current()) return null;
      final reason = _reason(error);
      if (_keepOpening(client, reason)) {
        _error = reason;
        return null;
      }
      if (reason == DiscordSignInError.rateLimited && _directory != null) {
        _showCooldown(client);
      } else {
        _clearMemberships();
      }
      if (_directory == null ||
          reason == DiscordSignInError.offline ||
          reason == DiscordSignInError.expired ||
          reason == DiscordSignInError.application ||
          reason == DiscordSignInError.scope ||
          reason == DiscordSignInError.invalid ||
          reason == DiscordSignInError.timeout) {
        final expired = reason == DiscordSignInError.expired
            ? _saved?.userId
            : null;
        retire();
        _expiredUser = expired;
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

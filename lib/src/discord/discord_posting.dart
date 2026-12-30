part of 'discord_oauth.dart';

/// Channel posting is a separate, optional consent. Directory logins keep
/// their original read-only scopes. No webhook token crosses this boundary.
abstract interface class DiscordChannelAccess {
  DiscordChannelGateway? get posting;
}

abstract interface class DiscordChannelGateway {
  bool get supportsPostReactions;
  Future<List<DiscordPostReaction>> reactions(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
  );
  Future<DiscordPostTarget> choose(
    DiscordDirectory current,
    DiscordBrowser open,
  );
  void cancelChoice();
  Future<DiscordPostReceipt> send(
    DiscordDirectory current,
    DiscordPostTarget target,
    String text,
  );
  Future<DiscordPostReceipt> editPost(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
    String text,
  );
  Future<void> deletePost(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
  );
  Future<void> remove(DiscordDirectory current, DiscordPostTarget target);
  Future<void> forget(DiscordDirectory current, DiscordPostTarget target);
}

/// Counts from one explicit read. No user list, remote icon or per-user
/// reaction state is returned by the native client.
typedef DiscordPostReaction = ({String? name, bool custom, int count});

enum DiscordPostingError {
  consent,
  changed,
  member,
  text,
  inspection,
  postChanged,
  unconfirmed,
  refresh,
  disconnect,
}

/// A native receipt confirms the message ID. Only a response that also
/// confirmed the exact text carries an editable session revision.
final class DiscordPostReceipt {
  const DiscordPostReceipt(this.id, this.text, {this.revision, this.expired});
  final String id;
  final String text;
  final int? revision;
  final String? expired;

  static DiscordPostReceipt _read(
    Map<String, dynamic> row,
    String text, {
    String? expected,
  }) {
    final id = row['message'];
    final revision = row['revision'];
    final expired = row['expired'];
    if (id is! String ||
        id.isEmpty ||
        expected != null && id != expected ||
        revision != null && (revision is! int || revision <= 0) ||
        expired != null && expired is! String) {
      throw DiscordPostingError.unconfirmed;
    }
    return DiscordPostReceipt(
      id,
      text,
      revision: revision as int?,
      expired: expired as String?,
    );
  }
}

final class DiscordPostTarget {
  const DiscordPostTarget({
    required this.owner,
    required this.guild,
    required this.channel,
    required this.hook,
    required this.name,
  });
  final String owner;
  final String guild;
  final String channel;
  final String hook;
  final String name;

  DiscordGuild? server(DiscordDirectory directory) => owner == directory.userId
      ? directory.guilds.where((g) => g.id == guild).firstOrNull
      : null;

  Map<String, String> get _view => {
    'owner': owner,
    'guild': guild,
    'channel': channel,
    'hook': hook,
    'name': name,
  };
}

final class _ChannelGateway implements DiscordChannelGateway {
  _ChannelGateway(this._login);
  final _OAuthConnection _login;
  _OAuthConnection? _listener;

  @override
  bool get supportsPostReactions => DiscordDirectory.features.channelReactions;

  @override
  Future<List<DiscordPostReaction>> reactions(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
  ) async {
    if (!supportsPostReactions || original.revision == null) {
      throw DiscordPostingError.inspection;
    }
    final result = await _command(current, {
      'path': 'channelReactions',
      'target': target._view,
      'message': original.id,
      'revision': original.revision,
    });
    final rows = result['reactions'];
    if (result['message'] != original.id ||
        result['revision'] != original.revision ||
        rows is! List ||
        rows.length > 64) {
      throw DiscordPostingError.inspection;
    }
    final reactions = <DiscordPostReaction>[];
    for (final row in rows) {
      if (row case {
        'name': final String? name,
        'custom': final bool custom,
        'count': final int count,
      } when (custom || name != null) && count > 0) {
        reactions.add((name: name, custom: custom, count: count));
      } else {
        throw DiscordPostingError.inspection;
      }
    }
    return List.unmodifiable(reactions);
  }

  @override
  void cancelChoice() {
    _listener?.close();
    _listener = null;
  }

  _DiscordHttp _check(DiscordDirectory current, {bool release = false}) {
    _login._check();
    final http = _login._http;
    if (http == null || !identical(current, _login._directory)) {
      throw DiscordSignInError.cancelled;
    }
    // Dropping a local channel uses only the existing session and target.
    // It must remain available while all provider requests are suspended.
    if (release) return http;
    if (_login.remainingAccess(current) == null) {
      throw DiscordPostingError.refresh;
    }
    if (_login.retryIn != null) throw DiscordSignInError.rateLimited;
    return http;
  }

  @override
  Future<DiscordPostTarget> choose(
    DiscordDirectory current,
    DiscordBrowser open,
  ) async {
    _check(current);
    if (_listener != null) throw DiscordSignInError.cancelled;
    final flow = DiscordAuthorization.forChannel(_login._application!);
    // Cancellation owns only this temporary callback listener. The original
    // grant remains usable after browser dismissal or failed consent.
    final listener = _listener = _OAuthConnection(allowed: _login._allowed);
    try {
      final code = await listener._browser(flow, open);
      if (!identical(_listener, listener)) throw DiscordSignInError.cancelled;
      final row = await _command(current, {
        'path': 'channelAuthorize',
        'connections': false,
        'form': {
          'client_id': flow.applicationId,
          'grant_type': 'authorization_code',
          'code': code,
          'code_verifier': flow._verifier,
          'redirect_uri': DiscordAuthorization.callback.toString(),
        },
      });
      if (!identical(_listener, listener)) {
        // The user closed the view after returning from the browser.
        // Drop the just-issued local credential without a remote DELETE.
        await _command(current, {'path': 'channelForget', 'target': row});
        throw DiscordSignInError.cancelled;
      }
      final target = DiscordPostTarget(
        owner: row['owner'] as String,
        guild: row['guild'] as String,
        channel: row['channel'] as String,
        hook: row['hook'] as String,
        name: row['name'] as String,
      );
      if (target.server(current) == null) throw DiscordPostingError.consent;
      return target;
    } on TimeoutException {
      throw DiscordPostingError.consent;
    } finally {
      listener.close();
      if (identical(_listener, listener)) _listener = null;
    }
  }

  @override
  Future<DiscordPostReceipt> send(
    DiscordDirectory current,
    DiscordPostTarget target,
    String text,
  ) async {
    final row = await _command(current, {
      'path': 'channelSend',
      'target': target._view,
      'text': text,
    });
    return DiscordPostReceipt._read(row, text);
  }

  @override
  Future<DiscordPostReceipt> editPost(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
    String text,
  ) async {
    final row = await _command(current, {
      'path': 'channelEditPost',
      'target': target._view,
      'message': original.id,
      'revision': original.revision,
      'text': text,
    });
    return DiscordPostReceipt._read(row, text, expected: original.id);
  }

  @override
  Future<void> deletePost(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
  ) async {
    final row = await _command(current, {
      'path': 'channelDeletePost',
      'target': target._view,
      'message': original.id,
      'revision': original.revision,
    });
    if (row['deleted'] != original.id) throw DiscordPostingError.unconfirmed;
  }

  @override
  Future<void> remove(
    DiscordDirectory current,
    DiscordPostTarget target,
  ) async {
    final row = await _command(current, {
      'path': 'channelRemove',
      'target': target._view,
    });
    if (row['removed'] != true) throw DiscordPostingError.unconfirmed;
  }

  @override
  Future<void> forget(
    DiscordDirectory current,
    DiscordPostTarget target,
  ) async {
    final row = await _command(current, {
      'path': 'channelForget',
      'target': target._view,
    });
    if (row['forgotten'] != true) throw DiscordPostingError.disconnect;
  }

  Future<Map<String, dynamic>> _command(
    DiscordDirectory current,
    Map<String, Object?> command,
  ) async {
    final release = command['path'] == 'channelForget';
    final http = _check(current, release: release);
    final Map<String, dynamic> response;
    final fallback = switch (command['path']) {
      'channelAuthorize' => DiscordPostingError.consent,
      'channelForget' => DiscordPostingError.disconnect,
      'channelReactions' => DiscordPostingError.inspection,
      _ => DiscordPostingError.unconfirmed,
    };
    try {
      // The native ticket already has a deadline and cancellation. Do not
      // race a second timer that could re-enable Send during the first POST.
      response = await http.send({...command, 'owner': current.userId});
    } catch (_) {
      throw fallback;
    }
    _login._check();
    if (!identical(current, _login._directory)) {
      throw DiscordSignInError.cancelled;
    }
    switch (response['error']) {
      case 'channel':
        throw DiscordPostingError.values.asNameMap()[response['issue']] ??
            fallback;
      case 'rateLimited' || 'expired' when release:
        // Older libraries checked the grant even for local release. A
        // failed disconnect must not retire the login or move its deadline.
        throw DiscordPostingError.disconnect;
      case 'rateLimited':
        _login._retryAt =
            _login._clock.elapsed +
            Duration(seconds: response['seconds'] as int);
        throw DiscordSignInError.rateLimited;
      case 'expired':
        throw DiscordSignInError.expired;
      case 'cancelled':
        throw DiscordSignInError.cancelled;
    }
    final data = response['ok'];
    if (data is! Map<String, dynamic>) throw fallback;
    return data;
  }
}

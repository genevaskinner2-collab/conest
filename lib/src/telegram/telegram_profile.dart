import 'telegram_client.dart';
import 'telegram_models.dart';

enum TelegramJoin { rejected, requested, joined }

enum TelegramMute {
  inherited(-1),
  unmuted(0),
  hour(3600),
  eightHours(28800),
  day(86400),
  indefinite(2147483647);

  const TelegramMute(this.seconds);
  final int seconds;
}

final class TelegramDetails {
  const TelegramDetails._({
    required this.title,
    this.firstName,
    this.lastName,
    this.username,
    this.description,
    this.members,
    this.muted,
    this.inherited = false,
    this.canJoin = false,
  });
  final String title;
  final String? firstName, lastName, username, description;
  final int? members;
  final bool? muted;
  final bool inherited;
  final bool canJoin;
}

/// A details view belongs to one TDLib login and, when opened from a chat,
/// one exact cached chat. Only the settings entry can edit the user's profile.
final class TelegramProfile {
  TelegramProfile(this.client, this._login, {this.chat});
  final TelegramClient client;
  final TelegramBridgeLogin _login;
  final TgChat? chat;
  bool get own => chat == null;
  bool get current =>
      identical(client.bridgeLogin, _login) &&
      (chat == null || identical(client.chats[chat!.id], chat));
  TelegramDetails? _shown;
  bool _busy = false;

  Future<Map<String, dynamic>> _read(
    Map<String, Object?> request,
    String type, {
    int? id,
  }) async {
    if (!current) throw StateError('Telegram account changed.');
    final result = await client.engine.send(request);
    if (!current ||
        result['@type'] != type ||
        (id != null && tdDecimalInt(result['id']) != id)) {
      throw StateError('Telegram details unavailable.');
    }
    return result;
  }

  Future<Map<String, dynamic>> _chat() async {
    final row = chat!;
    final result = await _read(
      {'@type': 'getChat', 'chat_id': row.id},
      'chat',
      id: row.id,
    );
    final actual = TgChat.parse(result, selfUserId: client.selfUserId);
    if (actual == null ||
        row.kind != actual.kind ||
        row.userId != actual.userId ||
        row.basicGroupId != actual.basicGroupId ||
        row.supergroupId != actual.supergroupId) {
      throw StateError('Telegram peer changed.');
    }
    return result;
  }

  static String? _username(Map data) {
    final usernames = data['usernames'];
    final names = usernames is Map ? usernames['active_usernames'] : null;
    final value = names is List ? names.firstOrNull : null;
    return value is String && RegExp(r'^[a-zA-Z0-9_]{1,64}$').hasMatch(value)
        ? value
        : null;
  }

  static Map? _settings(Map chat) {
    final settings = chat['notification_settings'];
    if (settings is! Map ||
        settings['@type'] != 'chatNotificationSettings' ||
        settings['use_default_mute_for'] is! bool ||
        (tdDecimalInt(settings['mute_for']) ?? -1) < 0) {
      return null;
    }
    return settings;
  }

  Future<bool?> _muted(Map settings, TgChatKind kind) async {
    if (settings['use_default_mute_for'] == false) {
      return tdDecimalInt(settings['mute_for'])! > 0;
    }
    final scope = switch (kind) {
      TgChatKind.channel => 'notificationSettingsScopeChannelChats',
      TgChatKind.group => 'notificationSettingsScopeGroupChats',
      _ => 'notificationSettingsScopePrivateChats',
    };
    final inherited = await _read({
      '@type': 'getScopeNotificationSettings',
      'scope': {'@type': scope},
    }, 'scopeNotificationSettings');
    final value = tdDecimalInt(inherited['mute_for']);
    return value != null && value >= 0 ? value > 0 : null;
  }

  Future<TelegramDetails> _details() async {
    final row = chat;
    final snapshot = row == null ? null : await _chat();
    final settings = snapshot == null ? null : _settings(snapshot);
    bool? muted;
    if (settings != null && row != null) {
      try {
        muted = await _muted(settings, row.kind);
      } catch (_) {
        if (!current) rethrow;
      }
    }
    final inherited = settings?['use_default_mute_for'] == true;
    if (row == null ||
        row.kind == TgChatKind.private ||
        row.kind == TgChatKind.saved) {
      final id = row?.userId ?? client.selfUserId;
      if (id <= 0) throw const FormatException();
      final user = await _read(
        row == null ? {'@type': 'getMe'} : {'@type': 'getUser', 'user_id': id},
        'user',
        id: id,
      );
      final first = tdText(user['first_name'], 100);
      final last = tdText(user['last_name'], 100);
      String? bio;
      try {
        final full = await _read({
          '@type': 'getUserFullInfo',
          'user_id': id,
        }, 'userFullInfo');
        final data = full['bio'];
        if (data == null) {
          bio = '';
        } else if (data is Map && data['text'] is String) {
          bio = tdText(data['text'], 4096);
        }
      } catch (_) {
        if (!current) rethrow;
      }
      return TelegramDetails._(
        title: row?.title ?? '$first $last'.trim(),
        firstName: first,
        lastName: last,
        description: bio,
        username: _username(user),
        muted: muted,
        inherited: inherited,
      );
    }
    int? count;
    var canJoin = false;
    String? bio, name;
    final type = snapshot?['type'];
    if (type is Map &&
        (row.kind == TgChatKind.group || row.kind == TgChatKind.channel)) {
      final basic = type['@type'] == 'chatTypeBasicGroup';
      final key = basic ? 'basic_group_id' : 'supergroup_id';
      final id = tdDecimalInt(type[key]);
      if (id != null && id > 0) {
        try {
          final group = await _read(
            {'@type': basic ? 'getBasicGroup' : 'getSupergroup', key: id},
            basic ? 'basicGroup' : 'supergroup',
            id: id,
          );
          name = _username(group);
          canJoin = !basic && _joinable(row, group, name);
          final members = tdDecimalInt(group['member_count']);
          if (members != null && members > 0 && members <= 0x7fffffff) {
            count = members;
          }
          final info = await _read({
            '@type': basic ? 'getBasicGroupFullInfo' : 'getSupergroupFullInfo',
            key: id,
          }, basic ? 'basicGroupFullInfo' : 'supergroupFullInfo');
          bio = tdText(info['description'], 4096);
        } catch (_) {
          if (!current) rethrow;
        }
      }
    }
    return TelegramDetails._(
      title: row.title,
      username: name,
      description: bio,
      members: count,
      canJoin: canJoin,
      muted: muted,
      inherited: inherited,
    );
  }

  static bool _joinable(TgChat row, Map group, String? username) {
    final status = group['status'];
    return row.supergroupId > 0 &&
        tdDecimalInt(group['id']) == row.supergroupId &&
        group['is_channel'] == (row.kind == TgChatKind.channel) &&
        group['is_direct_messages_group'] != true &&
        username != null &&
        _username(group) == username &&
        status is Map &&
        status['@type'] == 'chatMemberStatusLeft';
  }

  /// Joining is separate from looking up a public name. Never substitute
  /// a new owner of the handle, run approval bots or retry automatically.
  Future<TelegramJoin> joinConfirmed(
    TelegramDetails shown, {
    required bool Function() stillCurrent,
  }) async {
    final row = chat;
    bool valid() => current && identical(_shown, shown) && stillCurrent();
    if (row == null || !shown.canJoin || _busy || !valid()) {
      return TelegramJoin.rejected;
    }
    _busy = true;
    try {
      final result = await _chat();
      if (!valid() || result['title'] != shown.title) {
        return TelegramJoin.rejected;
      }
      final group = await _read(
        {'@type': 'getSupergroup', 'supergroup_id': row.supergroupId},
        'supergroup',
        id: row.supergroupId,
      );
      if (!valid() || !_joinable(row, group, shown.username)) {
        return TelegramJoin.rejected;
      }
      _shown = null;
      final answer = await client.engine.send({
        '@type': 'joinChat',
        'chat_id': row.id,
      });
      if (!current) return TelegramJoin.rejected;
      return switch (answer['@type']) {
        'chatJoinResultSuccess'
            when tdDecimalInt(answer['chat_id']) == row.id =>
          TelegramJoin.joined,
        'chatJoinResultRequestSent' => TelegramJoin.requested,
        _ => TelegramJoin.rejected,
      };
    } finally {
      _busy = false;
    }
  }

  Future<TelegramDetails> load() async {
    if (_busy || !current) throw StateError('Telegram profile unavailable.');
    _busy = true;
    _shown = null;
    try {
      final result = await _details();
      if (!current) throw StateError('Telegram account changed.');
      return _shown = result;
    } finally {
      _busy = false;
    }
  }

  Future<bool> _apply(
    TelegramDetails shown,
    bool Function() stillCurrent,
    Future<Map<String, Object?>?> Function() prepare,
  ) async {
    bool valid() => current && identical(_shown, shown) && stillCurrent();
    if (_busy || !valid()) return false;
    _busy = true;
    try {
      final request = await prepare();
      if (request == null || !valid()) return false;
      _shown = null;
      final answer = await client.engine.send(request);
      return current && answer['@type'] == 'ok';
    } finally {
      _busy = false;
    }
  }

  Future<bool> mute(
    TelegramDetails shown,
    TelegramMute duration, {
    required bool Function() stillCurrent,
  }) => _apply(shown, stillCurrent, () async {
    if (own || shown.muted == null) return null;
    final result = await _chat();
    final settings = _settings(result);
    if (settings == null ||
        result['title'] != shown.title ||
        settings['use_default_mute_for'] != shown.inherited ||
        await _muted(settings, chat!.kind) != shown.muted) {
      return null;
    }
    // Preserve current sounds, previews, story and mention preferences.
    return {
      '@type': 'setChatNotificationSettings',
      'chat_id': chat!.id,
      'notification_settings': {
        ...settings,
        'use_default_mute_for': duration == TelegramMute.inherited,
        'mute_for': duration.seconds < 0 ? 0 : duration.seconds,
      },
    };
  });

  Future<bool> changeName(
    TelegramDetails shown,
    String first, {
    required bool Function() stillCurrent,
  }) => _apply(shown, stillCurrent, () async {
    final name = first.trim();
    if (!own || name.isEmpty || name.runes.length > 64) return null;
    final user = await _read({'@type': 'getMe'}, 'user', id: client.selfUserId);
    if (user['first_name'] != shown.firstName ||
        (user['last_name'] ?? '') != shown.lastName) {
      return null;
    }
    return {
      '@type': 'setName',
      'first_name': name,
      'last_name': shown.lastName,
    };
  });

  Future<bool> changeBio(
    TelegramDetails shown,
    String text, {
    required bool Function() stillCurrent,
  }) => _apply(shown, stillCurrent, () async {
    if (!own || shown.description == null || text.length > 4096) return null;
    final full = await _read({
      '@type': 'getUserFullInfo',
      'user_id': client.selfUserId,
    }, 'userFullInfo');
    final bio = full['bio'];
    final original = switch (bio) {
      null => '',
      {'text': final String value} => value,
      _ => null,
    };
    if (original != shown.description) return null;
    return {'@type': 'setBio', 'bio': text.trim()};
  });
}

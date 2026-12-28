part of 'telegram_service.dart';

/// A selection presented to the local UI. A stale choice can never select
/// another account that later reuses the same display number.
final class TelegramLocalAccount {
  const TelegramLocalAccount._(
    this.number,
    this.selected,
    this._id,
    this._profile,
    this._turn,
  );

  final int number;
  final bool selected;
  final String _id;
  final Object? _profile;
  final Object _turn;
}

final class _Session {
  const _Session(this.id, this.number, this.key);

  static const primary = 'primary';
  final String id;
  final int number;
  final String key;

  bool get original => id == primary;

  // Keep the existing TDLib layout. Independent sessions are siblings
  // of that directory, never children removed by a primary logout.
  Directory folder(Directory root) =>
      Directory(p.join(root.path, original ? 'telegram' : 'telegram-$id'));

  Map<String, Object?> toJson() => {'id': id, 'number': number, 'dbKey': key};
}

/// Private to the encrypted client slot. Every key occurs once, and the
/// one-account representation retains its original directory and fields.
final class _Sessions {
  const _Sessions(this.all, this.active);
  final List<_Session> all;
  final _Session active;

  static final _idPattern = RegExp(r'^[0-9a-f]{32}$');

  static bool extended(Map<String, Object?>? raw) =>
      raw != null &&
      (raw.containsKey('localSessions') || raw.containsKey('selectedSession'));

  static _Sessions? read(Map<String, Object?>? raw) {
    if (raw == null) return null;
    final selected = raw['selectedSession'] ?? _Session.primary;
    final key = raw['dbKey'];
    final result = <_Session>[];
    if (key is String && key.isNotEmpty) {
      if (selected != _Session.primary) return null;
      result.add(_Session(_Session.primary, 1, key));
    }
    if (extended(raw)) {
      final saved = raw['localSessions'];
      if (saved is! List ||
          saved.isEmpty ||
          saved.length + result.length > TelegramService.maxAccounts ||
          raw['selectedSession'] is! String ||
          (selected == _Session.primary
              ? result.isEmpty
              : raw.containsKey('dbKey'))) {
        return null;
      }
      for (final item in saved) {
        if (item is! Map) return null;
        final id = item['id'];
        final number = item['number'];
        final stored = item['dbKey'];
        if (id is! String ||
            number is! int ||
            number < 1 ||
            number > TelegramService.maxAccounts ||
            stored is! String ||
            stored.isEmpty ||
            (id == _Session.primary
                ? number != 1
                : id.length != 32 || !_idPattern.hasMatch(id)) ||
            result.any(
              (row) =>
                  row.id == id || row.number == number || row.key == stored,
            )) {
          return null;
        }
        result.add(_Session(id, number, stored));
      }
      result.sort((a, b) => a.number.compareTo(b.number));
    }
    final active = result.where((row) => row.id == selected).firstOrNull;
    return active == null ? null : _Sessions(result, active);
  }

  _Sessions add() {
    if (all.length >= TelegramService.maxAccounts) {
      throw StateError('Remove a Telegram account before adding another.');
    }
    var number = 1;
    while (all.any((row) => row.number == number)) {
      number++;
    }
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final added = _Session(id, number, TelegramService._newKey());
    return _Sessions([...all, added], added);
  }

  _Sessions select(String id) =>
      _Sessions(all, all.singleWhere((account) => account.id == id));

  bool matches(Map<String, Object?>? raw) {
    final other = read(raw);
    if (other == null ||
        active.id != other.active.id ||
        all.length != other.all.length) {
      return false;
    }
    return all.every(
      (row) => other.all.any(
        (held) =>
            row.id == held.id &&
            row.key == held.key &&
            row.number == held.number,
      ),
    );
  }

  _Sessions? withoutActive() {
    final rest = all.where((account) => account.id != active.id).toList();
    return rest.isEmpty ? null : _Sessions(rest, rest.first);
  }

  Map<String, Object?> toJson() => {
    'enabled': true,
    // Older builds must never open the original directory with another
    // session's key. Only the original account uses the legacy dbKey.
    if (active.original) 'dbKey': active.key,
    if (all.length > 1 || !active.original) ...{
      'selectedSession': active.id,
      'localSessions': [
        for (final account in all)
          if (!active.original || !account.original) account.toJson(),
      ],
    },
  };
}

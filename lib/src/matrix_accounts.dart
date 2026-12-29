part of 'matrix_service.dart';

typedef MatrixAccountsWriter =
    Future<void> Function(Map<String, dynamic>? value, bool Function() current);

/// A parked login can only resume via the owning service. The UI can
/// identify a device without receiving a credential or filesystem path.
final class MatrixSavedAccount {
  MatrixSavedAccount._(this._data);
  final Map<String, dynamic> _data;
  String get userId => _data['userId'] as String;
  String get deviceId => _data['deviceId'] as String;
  String get homeserver => _data['homeserver'] as String;
  String get _store => _data['store'] as String;
}

final class _Selection {
  _Selection([this.saved]);
  MatrixSavedAccount? saved;
  Map<String, dynamic>? atSelection;
}

final class _MatrixAccounts {
  _MatrixAccounts(this.client);
  final MatrixClientService client;
  MatrixAccountPolicy? get policy => switch (client._api) {
    MatrixAccountApi api => api.accountPolicy,
    _ => null,
  };
  bool get available =>
      policy != null &&
      client.readPrimary != null &&
      client.readAccounts != null &&
      client.writeAccounts != null;

  Map<String, dynamic>? _source;
  Map<String, dynamic>? _main;
  bool _damaged = false;
  List<MatrixSavedAccount> _saved = const [];

  void release() {
    _source = null;
    _main = null;
    _saved = const [];
    _damaged = false;
  }

  static void _credential(Map<String, dynamic> entry) {
    final token = entry['accessToken'];
    if (token is! String ||
        token.isEmpty ||
        entry['refreshToken'] != null && entry['refreshToken'] is! String ||
        entry['oauthClientId'] != null && entry['oauthClientId'] is! String) {
      throw const FormatException();
    }
  }

  void _load() {
    final data = client.readAccounts?.call();
    final main = client.readPrimary?.call();
    if (identical(data, _source) && identical(main, _main)) return;
    final retained = {for (final entry in _saved) entry._store: entry};
    release();
    _source = data;
    _main = main;
    if (data == null) return;
    try {
      final rows = data['accounts'];
      if (data['version'] != 1 ||
          rows is! List ||
          rows.length > 16 ||
          policy == null) {
        throw const FormatException();
      }
      final values = rows.cast<Map<String, dynamic>>();
      for (final entry in values) {
        _credential(entry);
      }
      policy!.plan(saved: values, primary: main, edit: 'open');
      _saved = List.unmodifiable([
        for (final entry in values)
          if (identical(retained[entry['store']]?._data, entry))
            retained[entry['store']]!
          else
            MatrixSavedAccount._(entry),
      ]);
    } catch (_) {
      _damaged = true;
    }
  }

  List<MatrixSavedAccount> get saved {
    _load();
    return _saved;
  }

  bool get damaged {
    _load();
    return _damaged;
  }

  Future<void> publish(
    _Selection selection,
    Map<String, dynamic>? next,
    bool Function() current,
  ) async {
    _load();
    final before = selection.saved;
    if (next == null && before == null) return;
    if (!current() ||
        !available ||
        _damaged ||
        before == null && !identical(selection.atSelection, _source) ||
        before != null && !_saved.contains(before)) {
      throw StateError('The saved Matrix account changed.');
    }
    if (next != null) _credential(next);
    final plan = policy!.plan(
      saved: [for (final row in _saved) row._data],
      primary: _main,
      edit: next == null
          ? 'remove'
          : before == null
          ? 'add'
          : 'renew',
      expected: before?._store,
      next: next,
    );
    if (next != null &&
        before != null &&
        next.length == before._data.length &&
        next.entries.every(
          (e) =>
              before._data.containsKey(e.key) && before._data[e.key] == e.value,
        )) {
      return;
    }
    final rows = [
      for (final index in plan)
        if (index == null) next! else _saved[index]._data,
    ];
    final update = rows.isEmpty
        ? null
        : <String, dynamic>{'version': 1, 'accounts': rows};
    final prior = _source;
    final main = _main;
    await client.writeAccounts!(
      update,
      () =>
          current() &&
          identical(client.readPrimary!(), main) &&
          identical(client.readAccounts!(), prior),
    );
    if (!current()) return;
    if (!identical(client.readAccounts!(), update)) {
      throw StateError('The Matrix account was not saved.');
    }
    _load();
    if (_damaged) throw StateError('The Matrix account was not saved.');
    selection.atSelection = next == null ? update : null;
    selection.saved = next == null
        ? null
        : _saved.singleWhere((e) => identical(e._data, next));
  }
}

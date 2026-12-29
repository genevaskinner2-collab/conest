import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';
import 'telegram_client.dart';
import 'telegram_models.dart';

typedef _Native = Int32 Function(Pointer<Int64>, Size, Pointer<Uint32>);
typedef _Sessions = int Function(Pointer<Int64>, int, Pointer<Uint32>);

/// Only displayable labels and the identity needed to verify a confirmed
/// sign-out. No IP addresses, phone numbers, or authentication fields.
final class TelegramDevice {
  TelegramDevice._(
    this._id,
    this._api,
    this._created,
    this.local,
    this.model,
    this.platform,
    this.application,
    this.lastActive,
  );

  final int _id, _api, _created;
  final bool local;
  final String model, platform, application;
  final DateTime lastActive;

  static final _controls = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
  );

  static TelegramDevice _parse(Object? value) {
    if (value is! Map || value['@type'] != 'session') {
      throw const FormatException();
    }
    final id = tdDecimalInt(value['id']);
    final api = tdDecimalInt(value['api_id']);
    final local = value['is_current'];
    final created = tdDecimalInt(value['log_in_date']);
    final active = tdDecimalInt(value['last_active_date']);
    if (id == null ||
        api == null ||
        api < 0 ||
        api > 0x7fffffff ||
        local is! bool ||
        created == null ||
        created < 0 ||
        created > 0x7fffffff ||
        active == null ||
        active < 0 ||
        active > 0x7fffffff) {
      throw const FormatException();
    }
    String label(String key) {
      final text = value[key];
      if (text is! String || text.length > 256) throw const FormatException();
      return text.replaceAll(_controls, '').trim();
    }

    return TelegramDevice._(
      id,
      api,
      created,
      local,
      label('device_model'),
      label('platform'),
      label('application_name'),
      tdDateTime(active)!,
    );
  }

  bool _sameDevice(TelegramDevice other) =>
      _id == other._id &&
      _api == other._api &&
      _created == other._created &&
      local == other.local &&
      model == other.model &&
      platform == other.platform &&
      application == other.application;
}

final class TelegramDevices {
  TelegramDevices(this.client, this._login);

  final TelegramClient client;
  final TelegramBridgeLogin _login;
  List<TelegramDevice> _presented = const [];
  bool _busy = false;
  bool get current => identical(client.bridgeLogin, _login);

  static final _native = _load();
  static bool get native => _native != null;
  static _Sessions? _load() {
    const symbol = 'conest_telegram_sessions_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Sessions>(symbol, isLeaf: true);
  }

  static List<TelegramDevice> _order(List<TelegramDevice> devices) {
    final n = devices.length;
    final order = _native;
    if (order != null) {
      return using((arena) {
        final rows = arena<Int64>(3 * n);
        final out = arena<Uint32>(n);
        for (var i = 0; i < n; i++) {
          final device = devices[i];
          rows[3 * i] = device._id;
          rows[3 * i + 1] = device.lastActive.millisecondsSinceEpoch ~/ 1000;
          rows[3 * i + 2] = device.local ? 1 : 0;
        }
        if (order(rows, n, out) != n) throw const FormatException();
        return List.unmodifiable([for (var i = 0; i < n; i++) devices[out[i]]]);
      });
    }
    final seen = <int>{};
    var local = 0;
    for (final device in devices) {
      if (!seen.add(device._id) || (!device.local && device._id == 0)) {
        throw const FormatException();
      }
      if (device.local) local++;
    }
    if (local != 1) throw const FormatException();
    final indices = List.generate(n, (i) => i);
    indices.sort((a, b) {
      final x = devices[a];
      final y = devices[b];
      if (x.local != y.local) return x.local ? -1 : 1;
      final order = y.lastActive.compareTo(x.lastActive);
      return order == 0 ? a.compareTo(b) : order;
    });
    return List.unmodifiable([for (final index in indices) devices[index]]);
  }

  Future<List<TelegramDevice>> _read() async {
    final answer = await client.engine.send({'@type': 'getActiveSessions'});
    if (!current) throw StateError('Telegram account changed.');
    final rows = answer['sessions'];
    if (answer['@type'] != 'sessions' ||
        rows is! List ||
        rows.isEmpty ||
        rows.length > 256) {
      throw const FormatException();
    }
    return _order([for (final row in rows) TelegramDevice._parse(row)]);
  }

  Future<List<TelegramDevice>> refresh() async {
    if (_busy || !current) throw StateError('Telegram devices unavailable.');
    _busy = true;
    _presented = const [];
    try {
      return _presented = await _read();
    } finally {
      _busy = false;
    }
  }

  /// Refetch after the dialog closes. An absent, replaced or local session
  /// never inherits a confirmation, even when titles look identical.
  Future<bool> signOutConfirmed(
    TelegramDevice chosen, {
    required bool Function() stillCurrent,
  }) async {
    if (_busy ||
        !current ||
        !stillCurrent() ||
        chosen.local ||
        !_presented.contains(chosen)) {
      return false;
    }
    final local = _presented.first;
    _presented = const [];
    _busy = true;
    try {
      final fresh = await _read();
      if (!current ||
          !stillCurrent() ||
          !local._sameDevice(fresh.first) ||
          !fresh.skip(1).any(chosen._sameDevice)) {
        return false;
      }
      final answer = await client.engine.send({
        '@type': 'terminateSession',
        'session_id': chosen._id.toString(),
      });
      return current && answer['@type'] == 'ok';
    } finally {
      _busy = false;
    }
  }
}

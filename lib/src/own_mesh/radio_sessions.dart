import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import '../radio/byte_link.dart';
import 'local_sessions.dart';

enum RadioMedium { serial, bluetooth, tcp }

typedef _Resource = (RadioMedium, String, int);

/// One local authority across all radio protocols. Injected connectors
/// represent independent sets of hardware unless given a shared pool.
final class RadioSessions {
  static final _hardware = RadioSessions();
  static final _injected = Expando<RadioSessions>();

  static RadioSessions forConnector(Object? connector) =>
      connector == null ? _hardware : _injected[connector] ??= RadioSessions();

  final _pool = LocalSessions<_Resource>();

  RadioSession request(RadioMedium medium, String address, {int port = 0}) {
    final trimmed = address.trim();
    final name = switch (medium) {
      RadioMedium.serial =>
        trimmed.startsWith('/')
            ? path.posix.normalize(trimmed)
            : trimmed.toLowerCase(),
      RadioMedium.bluetooth => trimmed.toUpperCase(),
      RadioMedium.tcp =>
        InternetAddress.tryParse(trimmed)?.address ??
            trimmed.toLowerCase().replaceFirst(RegExp(r'\.$'), ''),
    };
    final key = (medium, name, medium == RadioMedium.tcp ? port : 0);
    return RadioSession._(_pool.request(key));
  }
}

/// The channel owns this claim before invoking the connector. Cancellation
/// withdraws a waiter immediately. An opening or connected owner must first
/// finish all cleanup, even after the channel itself has stopped.
final class RadioSession {
  RadioSession._(this._claim);
  final LocalSession<_Resource> _claim;
  _RadioLink? _link;
  Future<bool>? _closing;

  Future<bool> get ready => _claim.ready;
  void cancel() => _claim.cancel();

  /// A failed handshake may close the link itself. Track this exact
  /// close so a second cleanup cannot mask its failure.
  ByteLink bind(ByteLink source) {
    if (_link != null || _closing != null || !_claim.current) {
      throw StateError('The radio session is not available.');
    }
    return _link = _RadioLink(source);
  }

  Future<bool> finish(Future<void> Function()? close) =>
      _closing ??= Future.microtask(() => _finish(close));

  Future<bool> _finish(Future<void> Function()? close) async {
    cancel();
    if (!_claim.current) return false;
    var confirmed = true;
    try {
      await close?.call();
    } catch (_) {
      confirmed = false;
    }
    final link = _link;
    if (link != null) {
      try {
        await link.close();
        if (link.source case RadioCloseEvidence evidence) {
          confirmed = confirmed && evidence.closeConfirmed;
        }
      } catch (_) {
        confirmed = false;
      }
    }
    _link = null;
    _claim.finish(confirmed: confirmed);
    return confirmed;
  }
}

final class _RadioLink implements ByteLink {
  _RadioLink(this.source);
  final ByteLink source;
  Future<void>? _closing;

  @override
  String get label => source.label;
  @override
  bool get keepsMessages => source.keepsMessages;
  @override
  Stream<Uint8List> get input => source.input;
  @override
  Future<Object?> get closed => source.closed;
  @override
  Future<void> write(List<int> bytes) {
    if (_closing != null) throw StateError('The radio link is closing.');
    return source.write(bytes);
  }

  @override
  Future<void> close() => _closing ??= Future.microtask(source.close);
}

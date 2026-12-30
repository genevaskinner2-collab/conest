import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import '../radio/byte_link.dart';
import 'mesh_owner.dart';

enum RadioMedium { serial, bluetooth, tcp }

typedef _Resource = (RadioMedium, String, int);

/// One local authority across all radio protocols. Injected connectors
/// represent independent sets of hardware unless given a shared pool.
final class RadioSessions {
  static final _hardware = RadioSessions();
  static final _injected = Expando<RadioSessions>();

  static RadioSessions forConnector(Object? connector) =>
      connector == null ? _hardware : _injected[connector] ??= RadioSessions();

  final _slots = <_Resource, _RadioSlot>{};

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
    final claim = RadioSession._(this, key);
    final slot = _slots[key];
    final action = MeshOwner.radioSession(
      resources: _slots.length,
      waiting: slot?.waiting.length ?? 0,
      held: slot?.holder != null,
      uncertain: slot != null && slot.holder == null,
    );
    switch (action) {
      case RadioAction.open:
        _slots[key] = _RadioSlot(claim);
        claim._ready.complete(true);
      case RadioAction.wait:
        slot!.waiting.add(claim);
      default:
        claim._ready.complete(false);
    }
    return claim;
  }

  void _cancel(RadioSession claim) {
    final slot = _slots[claim._key];
    if (slot != null && slot.waiting.remove(claim)) {
      claim._ready.complete(false);
    }
  }

  void _finish(RadioSession claim, bool confirmed) {
    final key = claim._key;
    final slot = _slots[key];
    if (slot == null) return;
    final action = MeshOwner.radioSession(
      resources: _slots.length,
      waiting: slot.waiting.length,
      held: slot.holder != null,
      uncertain: slot.holder == null,
      finished: true,
      current: identical(slot.holder, claim),
      confirmed: confirmed,
    );
    switch (action) {
      case RadioAction.release:
        _slots.remove(key);
      case RadioAction.handoff:
        final next = slot.waiting.removeAt(0);
        slot.holder = next;
        next._ready.complete(true);
      case RadioAction.quarantine:
        // Retain just the bounded resource key. A timeout, a new profile
        // or a new caller cannot prove that the platform released it.
        slot.holder = null;
        for (final waiter in slot.waiting) {
          waiter._ready.complete(false);
        }
        slot.waiting.clear();
      default:
        return;
    }
  }
}

final class _RadioSlot {
  _RadioSlot(this.holder);
  RadioSession? holder;
  final waiting = <RadioSession>[];
}

/// The channel owns this claim before invoking the connector. Cancellation
/// withdraws a waiter immediately. An opening or connected owner must first
/// finish all cleanup, even after the channel itself has stopped.
final class RadioSession {
  RadioSession._(this._pool, this._key);
  final RadioSessions _pool;
  final _Resource _key;
  final _ready = Completer<bool>();
  _RadioLink? _link;
  Future<bool>? _closing;

  Future<bool> get ready => _ready.future;
  void cancel() => _pool._cancel(this);

  /// A failed handshake may close the link itself. Track this exact
  /// close so a second cleanup cannot mask its failure.
  ByteLink bind(ByteLink source) {
    if (_link != null ||
        _closing != null ||
        !identical(_pool._slots[_key]?.holder, this)) {
      throw StateError('The radio session is not available.');
    }
    return _link = _RadioLink(source);
  }

  Future<bool> finish(Future<void> Function()? close) =>
      _closing ??= Future.microtask(() => _finish(close));

  Future<bool> _finish(Future<void> Function()? close) async {
    cancel();
    if (!identical(_pool._slots[_key]?.holder, this)) return false;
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
    _pool._finish(this, confirmed);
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

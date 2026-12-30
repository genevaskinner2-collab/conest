import 'dart:ffi';
import 'dart:typed_data';

import 'conversation_receipts.dart' show ReceiptState;
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _ProjectNative = Int32 Function(Uint8, Uint8, Uint16);
typedef _Project = int Function(int, int, int);
typedef _ChooseNative = Int32 Function(Uint8);
typedef _Choose = int Function(int);
typedef _Calls = ({_Project project, Uint8List choices, Uint16List settled});

final _native = _load();
bool get nativeConversationTransfersAvailable => _native != null;

_Calls? _load() {
  const project = 'conest_conversation_transfer_v1';
  const choose = 'conest_conversation_transfer_row_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(project) || !library.providesSymbol(choose)) {
      return null;
    }
    final calls = (
      project: library.lookupFunction<_ProjectNative, _Project>(
        project,
        isLeaf: true,
      ),
      choose: library.lookupFunction<_ChooseNative, _Choose>(
        choose,
        isLeaf: true,
      ),
    );
    if (calls.project(0, 0, 0) != 11 ||
        calls.project(6, 0, 0) != 422 ||
        calls.project(6, 4, 0) != 296 ||
        calls.project(6, 0, 1023) != 464 ||
        calls.project(12, 0, 0) != -1 ||
        calls.choose(0) != 2 ||
        calls.choose(1) != 1 ||
        calls.choose(2) != 3 ||
        calls.choose(3) != 0 ||
        calls.choose(4) != 0 ||
        calls.choose(16) != -1) {
      throw StateError('Transfer projection ABI mismatch.');
    }
    // A long panel can contain thousands of inactive files with the same
    // facts. Keep the small decision tables independent of any profile.
    final choices = Uint8List(16);
    for (var i = 0; i < choices.length; i++) {
      final choice = calls.choose(i);
      if (choice < 0 || choice > 3) {
        throw StateError('Invalid transfer row selection.');
      }
      choices[i] = choice;
    }
    return (project: calls.project, choices: choices, settled: Uint16List(168));
  }
  return null;
}

extension type const TransferProjection._(int _bits) {
  int get phase => _bits & 15;
  bool get counted => _bits & 128 != 0;
  bool get _candidate => _bits & 256 != 0;

  int bytes({
    required int local,
    required int? session,
    required int? received,
    required int? peer,
    required int? preparing,
  }) => switch ((_bits >> 4) & 7) {
    0 => 0,
    1 => local,
    2 => session!,
    3 => received!,
    4 => peer!,
    5 => preparing!,
    _ => throw StateError('Invalid transfer progress source.'),
  };
}

/// Session and phase tags follow TransferState and TransferPhase respectively.
/// Only counter presence is needed to choose the source, including zero.
TransferProjection projectTransfer({
  required int? session,
  required ReceiptState delivery,
  bool recovering = false,
  bool live = false,
  bool paused = false,
  bool finalizing = false,
  bool verifying = false,
  bool awaiting = false,
  bool available = false,
  bool preparingBytes = false,
  bool peerBytes = false,
  bool receivedBytes = false,
}) {
  final stored = session == null
      ? 0
      : RangeError.checkValueInInterval(session, 0, 10) + 1;
  final native = _native;
  if (native != null) {
    final flags =
        (recovering ? 1 : 0) |
        (live ? 2 : 0) |
        (paused ? 4 : 0) |
        (finalizing ? 8 : 0) |
        (verifying ? 16 : 0) |
        (awaiting ? 32 : 0) |
        (available ? 64 : 0) |
        (preparingBytes ? 128 : 0) |
        (peerBytes ? 256 : 0) |
        (receivedBytes ? 512 : 0);
    // 12 session tags x 7 delivery states x local availability.
    final settled = flags & ~64 == 0;
    final slot = (stored * 7 + delivery.index) * 2 + ((flags >> 6) & 1);
    if (settled && native.settled[slot] != 0) {
      return TransferProjection._(native.settled[slot] - 1);
    }
    final result = native.project(stored, delivery.index, flags);
    if (result < 0 || result > 511 || result & 15 > 11) {
      throw StateError('Invalid transfer projection.');
    }
    if (settled) native.settled[slot] = result + 1;
    return TransferProjection._(result);
  }

  // Compatibility with libraries predating the transfer projection.
  const phases = [11, 0, 1, 3, 4, 5, 6, 8, 9, 10, 3, 2];
  bool counted(int phase) => phase != 2 && phase < 8;
  final delivered =
      delivery == ReceiptState.delivered || delivery == ReceiptState.read;
  final phase = recovering
      ? 0
      : delivered && !live
      ? 8
      : paused
      ? 6
      : finalizing || verifying && !delivered
      ? 7
      : awaiting
      ? 2
      : session != null
      ? phases[stored]
      : available
      ? 8
      : delivery == ReceiptState.failed
      ? 9
      : delivery == ReceiptState.canceled
      ? 10
      : 11;
  final source = preparingBytes
      ? 5
      : peerBytes
      ? 4
      : receivedBytes
      ? 3
      : session != null
      ? 2
      : available
      ? 1
      : 0;
  return TransferProjection._(
    phase |
        source << 4 |
        (counted(phase) ? 128 : 0) |
        (live || counted(phases[stored]) ? 256 : 0),
  );
}

/// Positions in the startup attachment subset, owned by a single profile.
/// Missing IDs are negative hits only for this exact immutable list.
final class TransferBadgeIndex {
  final _positions = Expando<Map<String, int>>();
}

/// One synchronous pass over the current profile. A badge can probe a
/// warmed history by active ID. The panel retains the exact chat order.
final class TransferSelection<T extends Object, S extends Object> {
  TransferSelection({
    required bool badge,
    required List<S> sessions,
    required String Function(S) id,
    required int Function(S) state,
    required Map<String, Object?> inbound,
    required Map<String, Object?> outbound,
    required Set<String> dismissed,
  }) : _badge = badge,
       _dismissed = dismissed {
    if (badge) {
      for (final key in outbound.keys) {
        _sessions[key] = null;
      }
      for (final key in inbound.keys) {
        _sessions[key] = null;
      }
    }
    // The first stored record wins, including a terminal record that
    // removes a later pending duplicate from the badge candidates.
    for (final session in sessions.reversed) {
      final key = id(session);
      if (!badge ||
          projectTransfer(
            session: state(session),
            delivery: ReceiptState.pending,
            live: outbound.containsKey(key) || inbound.containsKey(key),
          )._candidate) {
        _sessions[key] = session;
      } else {
        _sessions.remove(key);
      }
    }
    if (badge && dismissed.isNotEmpty) {
      _sessions.removeWhere((key, _) => dismissed.contains(key));
    }
  }

  final bool _badge;
  final Set<String> _dismissed;
  final _sessions = <String, S?>{};
  final _saved = <String, T>{};
  final _seen = <String>{};

  bool get complete => _badge && _sessions.isEmpty;

  /// An unopened history with many files need not build the full panel
  /// map to show a few active transfers. Resolve all misses in one pass.
  /// For a large backlog the caller can still scan the subset directly.
  bool startup(
    TransferBadgeIndex index,
    List<T> files,
    bool saved,
    String Function(T) id,
    void Function(T, S?) include,
  ) {
    if (!_badge || _sessions.length > 64) return false;
    if (complete) return true;
    final keys = _sessions.keys.toList(growable: false);
    final held = index._positions[files] ??= <String, int>{};
    if (held.length + keys.length > 64 &&
        keys.any((key) => !held.containsKey(key))) {
      held.clear();
    }
    Map<String, int>? missing;
    for (final key in keys) {
      if (!held.containsKey(key)) (missing ??= {})[key] = -1;
    }
    if (missing != null) {
      var left = missing.length;
      for (var i = 0; i < files.length; i++) {
        final key = id(files[i]);
        if (missing[key] != -1) continue;
        missing[key] = i;
        if (--left == 0) break;
      }
      held.addAll(missing);
    }
    for (final key in keys) {
      final ordinal = held[key]!;
      if (ordinal >= 0) _offer(key, files[ordinal], saved, include);
    }
    return true;
  }

  /// Input maps are ordered by last occurrence with first-row values.
  void indexed(
    Map<String, T> rows,
    bool saved,
    void Function(T, S?) include, {
    bool last = false,
  }) {
    if (rows.isEmpty || complete) return;
    if (!_badge) {
      for (final id in rows.keys.toList(growable: false).reversed) {
        _offer(id, rows[id]!, saved, include, last: last);
      }
    } else if (_sessions.length == 1) {
      final id = _sessions.keys.first;
      final row = rows[id];
      if (row != null) _offer(id, row, saved, include);
    } else if (_sessions.length < rows.length) {
      // Only a direct hit consumes a candidate, so a Saved pass can
      // borrow the keys without copying them.
      final keys = saved
          ? _sessions.keys
          : _sessions.keys.toList(growable: false);
      for (final id in keys) {
        final row = rows[id];
        if (row != null) _offer(id, row, saved, include);
      }
    } else {
      for (final entry in rows.entries) {
        if (_sessions.containsKey(entry.key)) {
          _offer(entry.key, entry.value, saved, include);
          if (complete) return;
        }
      }
    }
  }

  /// Arbitrary caller-owned rows must still observe in-place changes.
  void offerBadge(String id, T row, bool saved, void Function(T, S?) include) {
    if (!_badge) throw StateError('A panel needs the full attachment order.');
    if (_sessions.containsKey(id)) _offer(id, row, saved, include);
  }

  void _offer(
    String id,
    T row,
    bool saved,
    void Function(T, S?) include, {
    bool last = false,
  }) {
    final prior = _saved.isEmpty ? null : _saved[id];
    final excluded =
        !_badge && _dismissed.isNotEmpty && _dismissed.contains(id);
    // Each indexed map is already unique. The last room need only test
    // for earlier matches, without growing a set for the whole panel.
    final emitted =
        !_badge &&
        !saved &&
        (last ? _seen.isNotEmpty && _seen.contains(id) : !_seen.add(id));
    final action =
        _native?.choices[(saved ? 1 : 0) |
            (prior != null ? 2 : 0) |
            (excluded ? 4 : 0) |
            (emitted ? 8 : 0)] ??
        (excluded || emitted || saved && prior != null
            ? 0
            : saved
            ? 1
            : prior != null
            ? 3
            : 2);
    switch (action) {
      case 0:
        return;
      case 1:
        _saved[id] = row;
      case 2:
      case 3:
        final session = _badge ? _sessions.remove(id) : _sessions[id];
        include(action == 2 ? row : prior!, session);
      default:
        throw StateError('Invalid transfer row selection.');
    }
  }
}

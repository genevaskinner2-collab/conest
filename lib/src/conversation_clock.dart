import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

part 'conversation_restore_plan.dart';

enum ReadClock { restoreMark, restoreArrival, importHistory }

typedef _Native = Int64 Function(Uint8, Int64, Int64, Int64);
typedef _Clock = int Function(int, int, int, int);
const _absent = -0x8000000000000000;
const _invalid = 0x7fffffffffffffff;
const _first = -8640000000000000000;
final _clock = _load();

_Clock? _load() {
  const name = 'conest_history_clock_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Clock>(name, isLeaf: true);
    if (call(0, 9, 5, _absent) != 5 ||
        call(1, 9, 10, 5) != 6 ||
        call(2, _absent, 10, 4) != 3 ||
        call(2, _absent, 10, _first) != _absent ||
        call(3, 0, 0, 0) != _invalid) {
      throw StateError('History clock ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeReadClockAvailable => _clock != null;

/// Null leaves the existing field alone. Keep the UTC/local form of the
/// timestamp being used, including the previous import cutoff convention.
DateTime? adjustReadClock(
  ReadClock event,
  DateTime? previous,
  DateTime candidate, {
  DateTime? edge,
}) {
  final prior = previous?.microsecondsSinceEpoch ?? _absent;
  final at = candidate.microsecondsSinceEpoch;
  final bound = edge?.microsecondsSinceEpoch ?? _absent;
  final native = _clock;
  final int result;
  if (native != null) {
    result = native(event.index, prior, at, bound);
  } else {
    switch (event) {
      case ReadClock.restoreMark:
        if (edge != null) throw ArgumentError.value(edge, 'edge');
        result = prior > at ? at : _absent;
      case ReadClock.restoreArrival:
        if (edge == null) throw ArgumentError.notNull('edge');
        result = at <= bound
            ? _absent
            : at <= prior
            ? bound
            : bound + 1;
      case ReadClock.importHistory:
        if (bound == _first) return null;
        final mark = bound == _absent || bound > at ? at : bound - 1;
        result = mark > prior ? mark : _absent;
    }
  }
  if (result == _absent) return null;
  if (result == _invalid) throw ArgumentError.value(edge, 'edge');
  if (result == at && event != ReadClock.restoreArrival) return candidate;
  if (result == bound) return edge;
  return DateTime.fromMicrosecondsSinceEpoch(result, isUtc: edge!.isUtc);
}

typedef _ControlNative = Int32 Function(Uint16, Int64, Int64, Int64);
typedef _Control = int Function(int, int, int, int);
final _control = _loadControl();

_Control? _loadControl() {
  const name = 'conest_history_control_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_ControlNative, _Control>(
      name,
      isLeaf: true,
    );
    if (call(507, 4, 3, 4) != 1 ||
        call(511, 4, 3, 4) != 0 ||
        call(123, 1, 0, 0) != 1 ||
        call(1024, 0, 0, 0) != -1) {
      throw StateError('Legacy transfer projection ABI mismatch.');
    }
    return call;
  }
  return null;
}

bool get nativeLegacyTransferAvailable => _control != null;
typedef LegacyTransfer = ({String attachment, int? received, int? total});

// Only the canonical strings produced by nightly.8. Nothing here parses
// arbitrary pasted JSON or assumes the body alone established a wire kind.
final _progressId = RegExp(r'^aprog-[a-f0-9]{20}$');
final _pauseId = RegExp(r'^apause-[a-f0-9]{20}$');
final _progress = RegExp(
  r'^\{"attachmentId":"(att-[a-f0-9]{20})","received":(0|[1-9][0-9]{0,8}),"total":([1-9][0-9]{0,8})\}$',
);
final _pause = RegExp(
  r'^\{"attachmentId":"(att-[a-f0-9]{20})","paused":(?:true|false)\}$',
);

LegacyTransfer? legacyControl(String id, String body) {
  if (body.length > 128 || !id.startsWith('ap')) return null;
  final parse = _restoreCalls?.parse;
  if (parse != null) return _parseControl(parse, id, body);
  // Compatibility with images predating the strict native parser.
  if (_progressId.hasMatch(id)) {
    final match = _progress.firstMatch(body);
    if (match == null) return null;
    return (
      attachment: match[1]!,
      received: int.parse(match[2]!),
      total: int.parse(match[3]!),
    );
  }
  if (!_pauseId.hasMatch(id)) return null;
  final match = _pause.firstMatch(body);
  return match == null
      ? null
      : (attachment: match[1]!, received: null, total: null);
}

bool suppressLegacyControl(
  LegacyTransfer control, {
  required bool direct,
  required bool paired,
  required bool own,
  required bool incoming,
  required bool seen,
  required bool plain,
  required bool legacyFile,
  required bool sendingFile,
  required int blocks,
}) {
  final received = control.received;
  final total = control.total;
  if ((received == null) != (total == null)) return false;
  final native = _control;
  if (native != null) {
    final flags =
        (direct ? 1 : 0) |
        (paired ? 2 : 0) |
        (own ? 4 : 0) |
        (incoming ? 8 : 0) |
        (seen ? 16 : 0) |
        (plain ? 32 : 0) |
        (legacyFile ? 64 : 0) |
        (sendingFile ? 128 : 0) |
        (received != null ? 256 : 0);
    return native(flags, blocks, received ?? 0, total ?? 0) == 1;
  }
  if (!direct ||
      !paired ||
      own ||
      !incoming ||
      !seen ||
      !plain ||
      !legacyFile ||
      blocks <= 0) {
    return false;
  }
  return received == null ||
      (sendingFile && total == blocks && received >= 0 && received <= blocks);
}

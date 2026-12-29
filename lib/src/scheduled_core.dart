import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'feature_models.dart' show ScheduledMessage, ScheduledMessageState;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum ScheduleEvent {
  edit,
  cancel,
  manual,
  automatic,
  complete,
  fail,
  suspend,
  cleanup,
}

enum ScheduleDecision {
  skip,
  locked,
  edit,
  cancel,
  dispatch,
  sent,
  block,
  defer,
  cleanup,
  canceled,
}

typedef _ActionNative = Int32 Function(Uint8, Uint8, Uint8);
typedef _Action = int Function(int, int, int);
typedef _WindowNative = Int64 Function(Pointer<Int64>, UintPtr, Int64);
typedef _Window = int Function(Pointer<Int64>, int, int);
typedef _Calls = ({_Window window, _Action action});
typedef ScheduleWindow = ({DateTime? next, List<ScheduledMessage> due});
const _batch = 512;
const _none = 0x7fffffffffffffff;
const _invalid = -0x8000000000000000;
final _native = _load();

_Calls? _load() {
  const name = 'conest_scheduled_action_v1';
  const sweep = 'conest_scheduled_window_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name) || !library.providesSymbol(sweep)) {
      return null;
    }
    final action = library.lookupFunction<_ActionNative, _Action>(
      name,
      isLeaf: true,
    );
    final window = library.lookupFunction<_WindowNative, _Window>(
      sweep,
      isLeaf: true,
    );
    final rows = calloc<Int64>(6);
    try {
      rows.asTypedList(6).setAll(0, [0, -1, 8, -8, 4, -5]);
      if (action(0, 3, 6) != 4 ||
          action(0, 3, 7) != 0 ||
          action(3, 2, 2) != 9 ||
          action(5, 0, 0) != -1 ||
          window(rows, 3, -1) != -1 ||
          rows[0] != 1 ||
          rows[2] != 0 ||
          rows[4] != 0) {
        throw StateError('Schedule action ABI mismatch.');
      }
    } finally {
      calloc.free(rows);
    }
    return (window: window, action: action);
  }
  return null;
}

ScheduleDecision scheduledAction(
  ScheduledMessageState state,
  ScheduleEvent event, {
  bool busy = false,
  bool active = true,
  bool due = false,
}) {
  final native = _native;
  if (native != null) {
    final flags = (busy ? 1 : 0) | (active ? 2 : 0) | (due ? 4 : 0);
    return ScheduleDecision.values[native.action(
      state.index,
      event.index,
      flags,
    )];
  }
  final waiting = state == ScheduledMessageState.waiting;
  final sending = state == ScheduledMessageState.sending;
  final sent = state == ScheduledMessageState.sent;
  final canceled = state == ScheduledMessageState.canceled;
  final editable = waiting || state == ScheduledMessageState.blocked;
  return switch (event) {
    ScheduleEvent.edit =>
      editable && !busy ? ScheduleDecision.edit : ScheduleDecision.locked,
    ScheduleEvent.cancel when busy || sending => ScheduleDecision.locked,
    ScheduleEvent.cancel when !sent => ScheduleDecision.cancel,
    ScheduleEvent.manual when canceled => ScheduleDecision.canceled,
    ScheduleEvent.manual when active && !busy && editable =>
      ScheduleDecision.dispatch,
    ScheduleEvent.automatic when active && !busy && waiting && due =>
      ScheduleDecision.dispatch,
    ScheduleEvent.complete when busy && sending => ScheduleDecision.sent,
    ScheduleEvent.fail when busy && sending => ScheduleDecision.block,
    ScheduleEvent.suspend when busy && sending => ScheduleDecision.defer,
    ScheduleEvent.cleanup when sent || canceled => ScheduleDecision.cleanup,
    _ => ScheduleDecision.skip,
  };
}

/// Scan against a single clock reading. Return the earliest deadline and
/// a bounded prefix of due work in the existing durable queue order.
ScheduleWindow scheduledWindow(
  List<ScheduledMessage> entries,
  DateTime now, {
  required bool Function(String id) busy,
  int limit = 32,
}) {
  RangeError.checkValueInInterval(limit, 0, _batch);
  final due = <ScheduledMessage>[];
  if (entries.isEmpty) return (next: null, due: due);
  final native = _native;
  final at = now.microsecondsSinceEpoch;
  var next = _none;
  if (native == null) {
    for (final row in entries) {
      if (row.state != ScheduledMessageState.waiting || busy(row.id)) continue;
      final stamp = row.scheduledAtUtc.microsecondsSinceEpoch;
      if (stamp < next) next = stamp;
      if (stamp <= at && due.length < limit) due.add(row);
    }
  } else {
    final capacity = entries.length.clamp(1, _batch);
    final pairs = calloc<Int64>(capacity * 2);
    try {
      final words = pairs.asTypedList(capacity * 2);
      for (var base = 0; base < entries.length; base += capacity) {
        final count = (entries.length - base).clamp(1, capacity);
        for (var i = 0; i < count; i++) {
          final row = entries[base + i];
          words[i * 2] = row.state.index | (busy(row.id) ? 8 : 0);
          words[i * 2 + 1] = row.scheduledAtUtc.microsecondsSinceEpoch;
        }
        final stamp = native.window(pairs, count, at);
        if (stamp == _invalid) {
          throw StateError('Invalid scheduled message timestamps.');
        }
        if (stamp < next) next = stamp;
        for (var i = 0; i < count && due.length < limit; i++) {
          if (words[i * 2] == 1) due.add(entries[base + i]);
        }
      }
    } finally {
      calloc.free(pairs);
    }
  }
  return (
    next: next == _none
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(next, isUtc: true),
    due: due,
  );
}

/// The same relative path may have been stored on Windows or Unix.
bool scheduledCopyMatches(ScheduledMessage entry) {
  final id = entry.id;
  return id.isNotEmpty &&
      !id.contains(RegExp(r'[/\\:\x00]')) &&
      entry.attachmentPath?.replaceAll('\\', '/') == 'scheduled/$id.bin';
}

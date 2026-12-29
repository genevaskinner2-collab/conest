import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'group_history_event.dart' show groupEventMaxCounter;
import 'native_library.dart' show conestNativeLibraryCandidates;

const groupSyncPageSize = 32;
const groupNoticeLimit = 64;

/// An isolated latest event can follow a gap in the retained journal.
typedef GroupAuthorWindow = ({int first, int through, int newest});

typedef _Native = Int64 Function(Pointer<Uint64>, UintPtr);
typedef _Plan = int Function(Pointer<Uint64>, int);

class GroupSyncCursor {
  const GroupSyncCursor({
    required this.authorDeviceId,
    required this.afterSequence,
  });
  final String authorDeviceId;
  final int afterSequence;

  bool get valid =>
      authorDeviceId.isNotEmpty &&
      authorDeviceId.length <= 128 &&
      afterSequence >= 0 &&
      afterSequence <= groupEventMaxCounter;
}

class GroupSyncInventoryEntry {
  const GroupSyncInventoryEntry({
    required this.eventId,
    required this.authorDeviceId,
    required this.sequence,
  });
  final String eventId;
  final String authorDeviceId;
  final int sequence;
}

class GroupSyncInventory {
  GroupSyncInventory({
    required List<GroupSyncInventoryEntry> entries,
    required this.next,
  }) : entries = List.unmodifiable(entries);
  final List<GroupSyncInventoryEntry> entries;
  final GroupSyncCursor? next;

  static final _id = RegExp(r'^[0-9a-f]{64}$');
  static final _native = _load();
  static bool get isNative => _native != null;

  static bool get noticeNative => _native?.notice != null;

  static ({_Plan inventory, _Plan? notice})? _load() {
    const symbol = 'conest_group_inventory_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final plan = library.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
      final words = calloc<Uint64>(5);
      try {
        words[0] = 1 << 53;
        words[1] = 2 << 53;
        words[2] = 1;
        words[3] = words[0] + 1;
        words[4] = words[0] + 2;
        if (plan(words, 5) != 2) {
          throw StateError('Invalid group inventory plan.');
        }
        words[1] = words[3];
        if (plan(words, 5) != -1) {
          throw StateError('Invalid group inventory continuation.');
        }
      } finally {
        calloc.free(words);
      }
      const noticeSymbol = 'conest_group_notice_v1';
      final notice = library.providesSymbol(noticeSymbol)
          ? library.lookupFunction<_Native, _Plan>(noticeSymbol, isLeaf: true)
          : null;
      if (notice != null) {
        final row = calloc<Uint64>(3);
        try {
          row[0] = 4;
          row[1] = row[2] = 5;
          if (notice(row, 3) != 0) {
            throw StateError('Invalid group notice range.');
          }
          row[2] = 7;
          if (notice(row, 3) != 1) throw StateError('Missed group notice gap.');
        } finally {
          calloc.free(row);
        }
      }
      return (inventory: plan, notice: notice);
    }
    return null;
  }

  /// A later isolated event never covers a hole in the local run. Do
  /// not infer missing rows before the first retained event unless the
  /// announcement actually names one of those earlier positions.
  static bool needsPull(
    Map<String, int> advertised,
    Map<String, GroupAuthorWindow> held,
  ) {
    if (advertised.isEmpty || advertised.length > groupNoticeLimit) return true;
    final decide = _native?.notice;
    final frame = decide == null ? null : calloc<Uint64>(advertised.length * 3);
    try {
      var index = 0;
      for (final row in advertised.entries) {
        final local = held[row.key];
        final first = local?.first ?? 0;
        final through = local?.through ?? 0;
        final sequence = row.value;
        if (frame == null) {
          if (first < 1 ||
              sequence < first ||
              sequence > through ||
              through > groupEventMaxCounter) {
            return true;
          }
        } else {
          frame[index++] = first;
          frame[index++] = through;
          frame[index++] = sequence;
        }
      }
      return frame != null && decide != null && decide(frame, index) != 0;
    } finally {
      if (frame != null) calloc.free(frame);
    }
  }

  /// Bound and de-duplicate the journal lookup before requesting a page.
  Map<String, GroupSyncInventoryEntry> checkedEntries() {
    if (entries.length > groupSyncPageSize || next?.valid == false) {
      throw const FormatException('Invalid group inventory page.');
    }
    final result = <String, GroupSyncInventoryEntry>{};
    for (final row in entries) {
      if (row.eventId.length != 64 ||
          !_id.hasMatch(row.eventId) ||
          result.containsKey(row.eventId) ||
          row.authorDeviceId.isEmpty ||
          row.authorDeviceId.length > 128 ||
          row.sequence < 1 ||
          row.sequence > groupEventMaxCounter) {
        throw const FormatException('Invalid group inventory entry.');
      }
      result[row.eventId] = row;
    }
    return result;
  }

  /// Order is the journal's (author, sequence) order across authors.
  /// Filtered rows can advance a cursor past the last visible row. A
  /// continuation before that row must never be saved or fetched.
  List<String> missing(GroupSyncCursor? cursor, Set<String> retained) {
    if (cursor?.valid == false ||
        next?.valid == false ||
        entries.length > groupSyncPageSize) {
      throw const FormatException('Invalid group inventory cursor.');
    }
    final names = {
      if (cursor != null) cursor.authorDeviceId,
      if (next != null) next!.authorDeviceId,
      for (final row in entries) row.authorDeviceId,
    }.toList()..sort();
    final authors = {
      for (final (i, name) in names.indexed) name: (i + 1) << 53,
    };
    int anchor(GroupSyncCursor? value) => value == null
        ? 0
        : authors[value.authorDeviceId]! | value.afterSequence;
    final start = anchor(cursor);
    final end = anchor(next);
    final plan = _native?.inventory;
    final frame = plan == null ? null : calloc<Uint64>(3 + entries.length);
    try {
      var last = start;
      var durable = 0;
      for (final (i, row) in entries.indexed) {
        if (row.sequence < 1 ||
            row.sequence > groupEventMaxCounter ||
            row.authorDeviceId.isEmpty ||
            row.authorDeviceId.length > 128) {
          throw const FormatException('Invalid inventory position.');
        }
        final word = authors[row.authorDeviceId]! | row.sequence;
        if (frame == null) {
          if (word <= last) {
            throw const FormatException('History rows did not advance.');
          }
          last = word;
        } else {
          frame[i + 3] = word;
        }
        if (retained.contains(row.eventId)) durable |= 1 << i;
      }
      final int mask;
      if (frame != null && plan != null) {
        frame[0] = start;
        frame[1] = end;
        frame[2] = durable;
        mask = plan(frame, entries.length + 3);
      } else {
        mask = end != 0 && (end <= start || end < last)
            ? -1
            : ((1 << entries.length) - 1) & ~durable;
      }
      if (mask < 0 || mask >> entries.length != 0) {
        throw const FormatException('Invalid history inventory continuation.');
      }
      return [
        for (final (i, row) in entries.indexed)
          if (mask & (1 << i) != 0) row.eventId,
      ];
    } finally {
      if (frame != null) calloc.free(frame);
    }
  }
}

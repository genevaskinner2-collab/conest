import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

/// One verified change to a grant. Each mask uses the same signed parent
/// order. The journal keeps the actual keys, event IDs and checkpoints.
typedef GroupDepartureFacts = ({
  int parents,
  int eligible,
  int pinned,
  int projected,
  int automatic,
  int left,
  bool direct,
  bool repaired,
  bool revoked,
});

enum GroupDepartureVerdict { checkSelected, checkProvisional, deny }

typedef GroupDeparturePlan = ({
  GroupDepartureVerdict verdict,
  List<int> selected,
});

typedef _Native = Int32 Function(Pointer<Uint16>, UintPtr, Uint8);
typedef _Plan = int Function(Pointer<Uint16>, int, int);
const _width = 8;
const _maxBatch = 1024;
const GroupDeparturePlan _denied = (
  verdict: GroupDepartureVerdict.deny,
  selected: [],
);
const GroupDeparturePlan _provisional = (
  verdict: GroupDepartureVerdict.checkProvisional,
  selected: [],
);

_Plan? _load() {
  const symbol = 'conest_group_departure_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final plan = library.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
    final probe = calloc<Uint16>(_width);
    try {
      // A revoked live sibling and a projected device on separate parents.
      final words = probe.asTypedList(_width);
      words.setAll(0, const [2, 3, 2, 2, 1, 0, 4, 0]);
      if (plan(probe, _width, 3) != 2 || plan(probe, _width - 1, 3) != -1) {
        throw StateError('Group departure ABI mismatch');
      }
      words[1] = 1;
      if (plan(probe, _width, 3) != 1) {
        throw StateError('Group departure ABI mismatch');
      }
      words[1] = 3;
      words[6] = 2;
      if (plan(probe, _width, 3) != 0 || words[7] != 1) {
        throw StateError('Group departure ABI mismatch');
      }
      return plan;
    } finally {
      calloc.free(probe);
    }
  }
  return null;
}

/// Choose the checkpoints for one grant, never authorize individual events.
/// The caller still verifies each selected checkpoint against the journal.
abstract final class GroupDepartureCore {
  static final _Plan? _native = _load();
  static bool get nativeAvailable => _native != null;

  static GroupDeparturePlan plan(
    List<GroupDepartureFacts> rows, {
    required bool sibling,
    required bool suspended,
  }) {
    // Older libraries and unusually large signed histories use the original
    // rules. Never truncate a grant or split the decision at the ABI bound.
    final check = rows.isEmpty || rows.length > _maxBatch ? null : _native;
    if (check == null) {
      return compatibility(rows, sibling: sibling, suspended: suspended);
    }
    final count = rows.length * _width;
    final buffer = calloc<Uint16>(count);
    try {
      final words = buffer.asTypedList(count);
      for (final (i, row) in rows.indexed) {
        final bits =
            row.parents |
            row.eligible |
            row.pinned |
            row.projected |
            row.automatic |
            row.left;
        if (bits < 0 || bits > 0xffff) return _denied;
        final start = i * _width;
        words[start] = row.parents;
        words[start + 1] = row.eligible;
        words[start + 2] = row.pinned;
        words[start + 3] = row.projected;
        words[start + 4] = row.automatic;
        words[start + 5] = row.left;
        words[start + 6] =
            (row.direct ? 1 : 0) |
            (row.repaired ? 2 : 0) |
            (row.revoked ? 4 : 0);
      }
      final flags = (sibling ? 1 : 0) | (suspended ? 2 : 0);
      final result = check(buffer, count, flags);
      if (result == 1) return suspended ? _provisional : _denied;
      if (result != 0) return _denied;
      final selected = <int>[];
      for (var i = 0; i < rows.length; i++) {
        final bit = words[i * _width + 7];
        if (bit == 0) continue;
        if (bit != 1 || !(rows[i].direct || rows[i].repaired)) return _denied;
        selected.add(i);
      }
      if (suspended && selected.isEmpty) return _denied;
      return (verdict: GroupDepartureVerdict.checkSelected, selected: selected);
    } finally {
      calloc.free(buffer);
    }
  }

  static GroupDeparturePlan compatibility(
    List<GroupDepartureFacts> rows, {
    required bool sibling,
    required bool suspended,
  }) {
    final selected = <int>[];
    for (final (index, row) in rows.indexed) {
      final bits = row.eligible | row.pinned | row.automatic;
      if (row.parents < 1 ||
          row.parents > 16 ||
          bits < 0 ||
          bits >= (1 << row.parents) ||
          row.projected & ~row.pinned != 0 ||
          row.left & ~row.automatic != 0 ||
          (row.direct && row.repaired) ||
          (!sibling && (row.automatic != 0 || row.revoked))) {
        return _denied;
      }
      final pinned = row.pinned & row.eligible != 0;
      if (!pinned && row.automatic & row.eligible == 0) continue;
      final left = row.left & row.eligible != 0;
      if (row.direct || (pinned && !left && row.repaired)) {
        selected.add(index);
      } else if (!suspended ||
          !sibling ||
          left ||
          row.projected & row.eligible != 0 ||
          (!pinned && !row.revoked)) {
        return _denied;
      }
    }
    if (suspended && selected.isEmpty) return _provisional;
    return (verdict: GroupDepartureVerdict.checkSelected, selected: selected);
  }
}

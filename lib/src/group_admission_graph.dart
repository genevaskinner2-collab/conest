import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _NativeResolve = Int32 Function(Pointer<Uint32>, UintPtr);
typedef _Resolve = int Function(Pointer<Uint32>, int);

/// Relative to a single removal or admission. A first revocation pin is
/// distinct from the owner's answer, which must strictly follow that pin.
enum GroupGrantPhase { unrelated, uninterrupted, changedHere, afterChange }

/// Identifiers stay local. The verified insertion order numbers each
/// record after its parents, even when separate branches arrive offline.
abstract final class GroupAdmissionGraph {
  static const _batchLimit = 65536;
  static final _resolve = _load('conest_group_resolution_v1');
  static final _filter = _load('conest_group_effective_heads_v1', filter: true);
  static final _rows = _load(
    'conest_group_effective_rows_v1',
    filter: true,
    rows: true,
  );
  static final _epoch = _load('conest_group_epoch_v1', epoch: true);
  static final _missing = _load(
    'conest_group_missing_checkpoints_v1',
    checkpoints: true,
  );
  static bool get checkpointsNatively => _missing != null;
  static bool get epochsNatively => _epoch != null;
  static bool get filtersWideNatively => _rows != null;
  static bool get isNative => _resolve != null;
  static bool get filtersNatively => _filter != null;

  static _Resolve? _load(
    String symbol, {
    bool filter = false,
    bool rows = false,
    bool epoch = false,
    bool checkpoints = false,
  }) {
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_NativeResolve, _Resolve>(symbol);
      final probe = calloc<Uint32>(9);
      try {
        if (checkpoints) {
          probe.asTypedList(9).setAll(0, [2, 1, 7, 0, 0, 2, 1, 1, 0]);
          if (call(probe, 8) != -1 || call(probe, 9) != 4) {
            throw StateError('Group graph ABI mismatch for $symbol');
          }
          return call;
        }
        if (epoch) {
          final input = probe.asTypedList(9)
            ..setAll(0, [4, 1, 0, 1, 0, 65, 1, 1, 2]);
          if (call(probe, 8) != -1 ||
              call(probe, 9) != 4 ||
              input[0] != 0 ||
              input[1] != 1 ||
              input[2] != 2 ||
              input[3] != 3) {
            throw StateError('Group graph ABI mismatch for $symbol');
          }
          return call;
        }
        probe.asTypedList(9).setAll(0, [
          4,
          2,
          filter ? 97 : 33,
          1,
          33,
          1,
          1,
          0,
          0,
        ]);
        if (call(probe, 8) != -1 ||
            call(probe, 9) != (rows ? 1 : 2) ||
            (rows && probe.value != 2)) {
          throw StateError('Group graph ABI mismatch for $symbol');
        }
      } finally {
        calloc.free(probe);
      }
      return call;
    }
    return null;
  }

  /// A repair must be signed only for devices that stayed gone across
  /// all merged branches and whose departure still lacks a checkpoint.
  /// Bit 31 is reserved for reachability, even if a row has no devices.
  static Set<String>? missingCheckpoints<T extends Object>(
    Map<String, T> records,
    String head,
    Set<String> candidates, {
    required List<String> Function(T record) parents,
    required Set<String> Function(T record) active,
    required bool Function(T record, String device) hasCheckpoint,
  }) {
    if (!records.containsKey(head)) return null;
    if (candidates.isEmpty) return const {};
    final count = records.length;
    final call = count > _batchLimit ? null : _missing;
    final offsets = Uint32List(count);
    final positions = <String, int>{};
    var length = 2;
    for (final (i, entry) in records.entries.indexed) {
      final degree = parents(entry.value).length;
      if (degree > 16 || (degree == 0) != (i == 0)) return null;
      offsets[i] = length;
      positions[entry.key] = i;
      length += 3 + degree;
    }
    final buffer = call == null ? null : calloc<Uint32>(length);
    try {
      final words = buffer?.asTypedList(length) ?? Uint32List(length);
      words[0] = count;
      words[1] = positions[head]!;
      for (final (i, row) in records.values.indexed) {
        final start = offsets[i];
        final previous = parents(row);
        words[start + 2] = previous.length;
        for (final (j, id) in previous.indexed) {
          final ordinal = positions[id];
          if (ordinal == null || ordinal >= i || previous.indexOf(id) != j) {
            return null;
          }
          words[start + 3 + j] = ordinal;
        }
      }
      final missing = <String>{};
      final devices = candidates.toList(growable: false);
      for (var base = 0; base < devices.length; base += 31) {
        final end = base + 31 < devices.length ? base + 31 : devices.length;
        for (final (i, row) in records.values.indexed) {
          final held = active(row);
          var members = 0;
          var signed = 0;
          for (var j = base; j < end; j++) {
            final bit = 1 << (j - base);
            if (held.contains(devices[j])) members |= bit;
            if (hasCheckpoint(row, devices[j])) signed |= bit;
          }
          words[offsets[i]] = members;
          words[offsets[i] + 1] = signed;
        }
        final mask = call == null
            ? _compatibilityCheckpoints(words, offsets)
            : call(buffer!, length);
        if (mask < 0 || mask >> (end - base) != 0) return null;
        for (var bits = mask; bits != 0; bits &= bits - 1) {
          missing.add(devices[base + (bits & -bits).bitLength - 1]);
        }
      }
      return missing;
    } finally {
      if (buffer != null) calloc.free(buffer);
    }
  }

  static int _compatibilityCheckpoints(Uint32List words, Uint32List offsets) {
    final head = words[1];
    final covered = Uint32List(words[0])..[head] = 1 << 31;
    var missing = 0;
    for (var i = head; i >= 0; i--) {
      if (covered[i] == 0) continue;
      final start = offsets[i];
      final resolved = covered[i] | words[start] | words[start + 1];
      for (var j = 0; j < words[start + 2]; j++) {
        final parent = words[start + 3 + j];
        missing |= words[offsets[parent]] & ~resolved;
        covered[parent] |= resolved;
      }
    }
    return missing;
  }

  /// A readmission on any path interrupts a removal. A change concurrent
  /// with [origin] cannot interrupt it. Do not retain all ancestor pairs.
  static Map<String, GroupGrantPhase>? epoch<T extends Object>(
    Map<String, T> records,
    String origin,
    List<String> Function(T record) parents,
    bool Function(T record) changed,
  ) {
    if (!records.containsKey(origin)) return null;
    final count = records.length;
    final call = count > _batchLimit ? null : _epoch;
    final phases = <String, GroupGrantPhase>{};
    if (call == null) {
      for (final entry in records.entries) {
        final previous = parents(entry.value);
        if (previous.length > 16 || previous.isEmpty != phases.isEmpty) {
          return null;
        }
        var prior = GroupGrantPhase.unrelated;
        for (final (i, id) in previous.indexed) {
          final phase = phases[id];
          if (phase == null || previous.indexOf(id) != i) return null;
          if (phase.index > prior.index) prior = phase;
        }
        phases[entry.key] = entry.key == origin
            ? GroupGrantPhase.uninterrupted
            : switch (prior) {
                GroupGrantPhase.unrelated => GroupGrantPhase.unrelated,
                GroupGrantPhase.uninterrupted =>
                  changed(entry.value)
                      ? GroupGrantPhase.changedHere
                      : GroupGrantPhase.uninterrupted,
                _ => GroupGrantPhase.afterChange,
              };
      }
      return phases;
    }

    var length = 2 + count;
    for (final row in records.values) {
      final degree = parents(row).length;
      if (degree > 16) return null;
      length += degree;
    }
    final buffer = calloc<Uint32>(length);
    try {
      final words = buffer.asTypedList(length);
      words[0] = count;
      words[1] = count;
      var cursor = 2;
      final positions = <String, int>{};
      for (final entry in records.entries) {
        final previous = parents(entry.value);
        final i = positions.length;
        if (entry.key == origin) words[1] = i;
        words[cursor++] =
            previous.length | (i > words[1] && changed(entry.value) ? 64 : 0);
        for (final id in previous) {
          words[cursor++] = positions[id] ?? count;
        }
        positions[entry.key] = i;
      }
      if (call(buffer, length) != count) return null;
      for (final entry in positions.entries) {
        final phase = words[entry.value];
        if (phase >= GroupGrantPhase.values.length) return null;
        phases[entry.key] = GroupGrantPhase.values[phase];
      }
      return phases;
    } finally {
      calloc.free(buffer);
    }
  }

  /// A single maximal common ancestor can authorize a merge. Several
  /// incomparable ancestors remain ambiguous regardless of arrival order,
  /// timestamps or membership versions. At most sixteen heads are signed.
  static T? authority<T extends Object>(
    Map<String, T> records,
    List<String> heads,
    List<String> Function(T record) parents,
  ) => _walk(records, heads, parents, null)?.authority;

  /// Exclude branches containing a revoked signature after they diverged.
  /// The mask is indexed by descending import order, independent of how
  /// the caller sorted the input. Preserve the caller's order on output.
  static List<String>? effectiveHeads<T extends Object>(
    Map<String, T> records,
    List<String> heads,
    List<String> Function(T record) parents,
    bool Function(T record) revoked,
  ) => _walk(records, heads, parents, revoked)?.effective;

  static ({T? authority, List<String>? effective})? _walk<T extends Object>(
    Map<String, T> records,
    List<String> heads,
    List<String> Function(T record) parents,
    bool Function(T record)? revoked,
  ) {
    final count = records.length;
    final selected = heads.toSet();
    final wide = heads.length > 16;
    if (heads.length < 2 ||
        (wide && revoked == null) ||
        selected.length != heads.length ||
        !heads.every(records.containsKey)) {
      return null;
    }
    final ids = records.keys.toList(growable: false);
    final positions = <String, int>{};
    final call = count > _batchLimit
        ? null
        : revoked == null
        ? _resolve
        : wide
        ? _rows
        : _filter;
    var length = 2 + count;
    for (var i = 0; i < count; i++) {
      final id = ids[i];
      final previous = parents(records[id]!);
      if (previous.length > 16) return null;
      if (call == null) {
        if (previous.isEmpty != (i == 0)) return null;
        for (var j = 0; j < previous.length; j++) {
          final parent = previous[j];
          if (!positions.containsKey(parent) || previous.indexOf(parent) != j) {
            return null;
          }
        }
      }
      positions[id] = i;
      length += previous.length;
    }

    if (call == null && wide) {
      final rows = _compatibilityRows(
        records,
        ids,
        positions,
        heads,
        parents,
        revoked!,
      );
      return (authority: null, effective: rows);
    }
    final all = wide ? 0 : (1 << heads.length) - 1;
    final order = revoked == null || wide
        ? heads
        : (heads.toList()
            ..sort((a, b) => positions[b]!.compareTo(positions[a]!)));
    List<String> surviving(int mask) {
      final kept = {
        for (final (i, id) in order.indexed)
          if (mask & (1 << i) != 0) id,
      };
      return heads.where(kept.contains).toList();
    }

    if (call == null) {
      // Previous binaries and graphs beyond one FFI batch use one reach
      // mask per record. The high bit marks a dominated common ancestor.
      final masks = Uint32List(count);
      for (final (i, id) in order.indexed) {
        masks[positions[id]!] = 1 << i;
      }
      var excluded = 0;
      T? winner;
      for (var i = count - 1; i >= 0; i--) {
        var mask = masks[i];
        if (mask == 0) continue;
        final row = records[ids[i]]!;
        if (revoked != null) {
          if (mask != all && revoked(row)) excluded |= mask;
        } else if (mask == all) {
          if (winner != null) return null;
          winner = row;
          mask |= 1 << 16;
        }
        for (final parent in parents(row)) {
          masks[positions[parent]!] |= mask;
        }
      }
      return (
        authority: winner,
        effective: revoked == null
            ? null
            : surviving(excluded == all ? all : all & ~excluded),
      );
    }

    final buffer = calloc<Uint32>(length);
    try {
      final words = buffer.asTypedList(length);
      words[0] = count;
      words[1] = heads.length;
      var cursor = 2;
      for (final id in ids.reversed) {
        final row = records[id]!;
        final previous = parents(row);
        words[cursor++] =
            previous.length |
            (selected.contains(id) ? 32 : 0) |
            (revoked != null && revoked(row) ? 64 : 0);
        for (final parent in previous) {
          // A missing reference uses a deliberately out-of-range ordinal.
          // Rust checks topological order, duplicates and the single root.
          words[cursor++] = positions[parent] ?? count;
        }
      }
      final ordinal = call(buffer, length);
      if (ordinal <= 0) return null;
      if (wide) {
        if (ordinal > heads.length) return null;
        final kept = <String>{};
        for (var i = 0; i < ordinal; i++) {
          final index = words[i];
          if (index >= count ||
              !selected.contains(ids[index]) ||
              !kept.add(ids[index])) {
            return null;
          }
        }
        return (
          authority: null,
          effective: heads.where(kept.contains).toList(),
        );
      }
      if (revoked != null) {
        if (ordinal > all) return null;
        return (authority: null, effective: surviving(ordinal));
      }
      if (ordinal > count) return null;
      return (authority: records[ids[ordinal - 1]], effective: null);
    } finally {
      calloc.free(buffer);
    }
  }

  /// Legacy libraries and histories beyond the native bound use a fixed
  /// number of reach bits per record, even across many concurrent branches.
  static List<String> _compatibilityRows<T extends Object>(
    Map<String, T> records,
    List<String> ids,
    Map<String, int> positions,
    List<String> heads,
    List<String> Function(T record) parents,
    bool Function(T record) revoked,
  ) {
    final common = [
      for (var i = 1; i < ids.length; i++)
        if (revoked(records[ids[i]]!)) i,
    ];
    if (common.isEmpty) return heads.toList();
    final masks = Uint32List(ids.length);
    final excluded = Uint8List(ids.length);
    for (
      var start = 0;
      start < heads.length && common.isNotEmpty;
      start += 32
    ) {
      final size = (heads.length - start).clamp(0, 32);
      final all = (1 << size) - 1;
      masks.fillRange(0, masks.length, 0);
      for (var i = 0; i < size; i++) {
        masks[positions[heads[start + i]]!] = 1 << i;
      }
      for (var i = ids.length - 1; i >= common.first; i--) {
        final mask = masks[i];
        if (mask == 0) continue;
        for (final parent in parents(records[ids[i]]!)) {
          masks[positions[parent]!] |= mask;
        }
      }
      common.removeWhere((i) {
        if (masks[i] == all) return false;
        excluded[i] = 1;
        return true;
      });
    }
    for (var i = 1; i < ids.length; i++) {
      for (final parent in parents(records[ids[i]]!)) {
        if (excluded[positions[parent]!] != 0) {
          excluded[i] = 1;
          break;
        }
      }
    }
    final kept = heads.where((id) => excluded[positions[id]!] == 0).toList();
    return kept.isEmpty ? heads.toList() : kept;
  }
}

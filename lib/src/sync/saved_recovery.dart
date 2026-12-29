import 'dart:ffi';

import '../native_library.dart';

/// The vault owner verifies authentication, owner, lineage and every
/// cumulative prefix before classifying a slot. No file data crosses FFI.
enum SavedEvidence { missing, damaged, legacy, older, current }

enum SavedRecovery {
  lock,
  absent,
  migrate,
  intact,
  mirrorFirst,
  primaryFirst,
  verifyLocalReceipt,
}

enum SavedSupplement { none, current, older }

typedef _Resolve = int Function(int);

abstract final class SavedReplicaPlan {
  static final _native = _bind(supplement: false);
  static final _supplement = _bind(supplement: true);
  static bool get isNative => _native != null;
  static bool get supplementNative => _supplement != null;

  static _Resolve? _bind({required bool supplement}) {
    final symbol = supplement
        ? 'conest_saved_supplement_v1'
        : 'conest_saved_recovery_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<Int32 Function(Uint32), _Resolve>(
        symbol,
        isLeaf: true,
      );
      if (supplement) {
        if (call(0) != 6 ||
            call(3 << 27) != 4 ||
            call(3 << 27 | 1 << 30) != 0 ||
            call(4 << 12) != 5 ||
            call(4 << 12 | 1) != 0 ||
            call(1 << 31) != -1) {
          throw StateError('Saved supplement ABI mismatch');
        }
      } else if (call(0) != 1 ||
          call(4 | 4 << 3) != 0 ||
          call(3 | 4 << 12) != 5 ||
          call(1 << 30) != -1) {
        throw StateError('Saved recovery ABI mismatch');
      }
      return call;
    }
    return null;
  }

  /// Each of primary, mirror, floor contributes live / temporary / rollback
  /// evidence, followed by the marker from the authenticated vault.
  static SavedRecovery resolve(
    List<SavedEvidence> slots, {
    SavedSupplement supplement = SavedSupplement.none,
  }) {
    if (slots.length != 10) return SavedRecovery.lock;
    final native = supplement == SavedSupplement.none ? _native : _supplement;
    if (native == null) return _compatible(slots, supplement);
    var packed = supplement == SavedSupplement.older ? 1 : 0;
    for (var i = 9; i >= 0; i--) {
      packed = (packed << 3) | slots[i].index;
    }
    final result = native(packed);
    if (result < 0 ||
        result >= SavedRecovery.values.length ||
        (result == SavedRecovery.verifyLocalReceipt.index &&
            supplement != SavedSupplement.current)) {
      return SavedRecovery.lock;
    }
    return SavedRecovery.values[result];
  }

  // Older native libraries and installations without a native image.
  static SavedRecovery _compatible(
    List<SavedEvidence> slots,
    SavedSupplement supplement,
  ) {
    const absent = SavedEvidence.missing;
    const latest = SavedEvidence.current;
    const legacy = SavedEvidence.legacy;
    const damaged = SavedEvidence.damaged;
    if (supplement != SavedSupplement.none) {
      if (slots.contains(legacy) || slots.contains(damaged)) {
        return SavedRecovery.lock;
      }
      if (supplement == SavedSupplement.current) {
        if (slots.every((slot) => slot == absent)) {
          return SavedRecovery.verifyLocalReceipt;
        }
        return _publication(slots);
      }
    }
    if (slots.indexOf(legacy, 3) >= 0 || slots[9] == damaged) {
      return SavedRecovery.lock;
    }
    final first = slots.indexOf(latest);
    if (first < 0 || first >= 6) {
      if (first >= 6 ||
          slots.contains(damaged) ||
          slots.contains(SavedEvidence.older)) {
        return SavedRecovery.lock;
      }
      return slots.contains(legacy)
          ? SavedRecovery.migrate
          : SavedRecovery.absent;
    }
    final mirror = slots.indexOf(latest, 3);
    if (slots.indexOf(latest, 6) < 0 && !(first < 3 && mirror >= 0)) {
      final other = first < 3 ? 3 : 0;
      if (slots.contains(damaged) ||
          !slots
              .getRange(other, other + 3)
              .any((e) => e == SavedEvidence.older || e == legacy)) {
        return SavedRecovery.lock;
      }
    }
    return _publication(slots);
  }

  static SavedRecovery _publication(List<SavedEvidence> slots) {
    const latest = SavedEvidence.current;
    const absent = SavedEvidence.missing;
    for (var i = 0; i < 9; i++) {
      if (slots[i] != (i % 3 == 0 ? latest : absent)) {
        return slots[4] == latest || slots[5] == latest
            ? SavedRecovery.primaryFirst
            : SavedRecovery.mirrorFirst;
      }
    }
    return SavedRecovery.intact;
  }
}

enum SavedCreation { lock, ordinary, eligible, resume, checkPublished }

abstract final class SavedCreationPlan {
  static final _native = _bind();
  static bool get isNative => _native != null;
  static _Resolve? _bind() {
    const symbol = 'conest_saved_creation_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<Int32 Function(Uint32), _Resolve>(
        symbol,
        isLeaf: true,
      );
      if (call(1) != 2 ||
          call(5) != 1 ||
          call(33) != 3 ||
          call(35) != 0 ||
          call(60) != 4 ||
          call(128) != -1) {
        throw StateError('Saved creation ABI mismatch');
      }
      return call;
    }
    return null;
  }

  static SavedCreation resolve({
    required bool sandbox,
    required bool protected,
    required bool hasVault,
    required bool identity,
    required bool evidence,
    required bool pending,
    required bool live,
  }) {
    final native = _native;
    if (native != null) {
      final code = native(
        (sandbox ? 1 : 0) |
            (protected ? 2 : 0) |
            (hasVault ? 4 : 0) |
            (identity ? 8 : 0) |
            (evidence ? 16 : 0) |
            (pending ? 32 : 0) |
            (live ? 64 : 0),
      );
      if (code < 0 || code >= SavedCreation.values.length) {
        return SavedCreation.lock;
      }
      return SavedCreation.values[code];
    }
    if (pending) {
      if (hasVault) {
        return identity && evidence
            ? SavedCreation.checkPublished
            : SavedCreation.lock;
      }
      return sandbox && !protected && !identity && !live
          ? SavedCreation.resume
          : SavedCreation.lock;
    }
    if (identity) return SavedCreation.ordinary;
    if (protected || evidence || live) return SavedCreation.lock;
    return sandbox && !hasVault
        ? SavedCreation.eligible
        : SavedCreation.ordinary;
  }
}

typedef _CompareRevision = int Function(int, int, int, int);

/// A verified prefix still requires the vault to compare every id or
/// its committed digest. A newer witness can only raise a recovery floor.
enum SavedRevision {
  conflict,
  exact,
  prefix,
  ahead;

  static final _native = _bind();
  static bool get isNative => _native != null;

  static _CompareRevision? _bind() {
    const symbol = 'conest_saved_revision_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library
          .lookupFunction<
            Int32 Function(Int64, Int64, Int64, Int64),
            _CompareRevision
          >(symbol, isLeaf: true);
      if (call(0, 0, 2, 4) != 3 ||
          call(2, 4, 2, 4) != 1 ||
          call(2, 4, 2, 5) != 0 ||
          call(2, 4, 1, 0) != 2 ||
          call(3, 5, 1, 4) != 0 ||
          call(1, 0, 1 << 53, 2) != 0 ||
          call(2, 4, 3, 2049) != 0) {
        throw StateError('Saved revision ABI mismatch');
      }
      return call;
    }
    return null;
  }

  static SavedRevision compare(
    int generation,
    int count,
    int witnessGeneration,
    int witnessCount,
  ) {
    final native = _native;
    if (native != null) {
      final code = native(generation, count, witnessGeneration, witnessCount);
      return code >= 0 && code < values.length ? values[code] : conflict;
    }
    // Older native libraries use the same cumulative contract.
    bool valid(int g, int n) => g > 0 && g < 1 << 53 && n >= 0 && n <= 2048;
    if (!valid(witnessGeneration, witnessCount)) return conflict;
    if (generation == 0 && count == 0) return ahead;
    if (!valid(generation, count)) return conflict;
    if (generation == witnessGeneration) {
      return count == witnessCount ? exact : conflict;
    }
    if (generation < witnessGeneration) return ahead;
    return count - witnessCount >= generation - witnessGeneration
        ? prefix
        : conflict;
  }
}

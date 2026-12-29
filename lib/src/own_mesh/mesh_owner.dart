import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _NativeBudget =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Budget = int Function(int, int, int, int, int, int);
typedef _NativeOwner = Int64 Function(Int64, Int64);
typedef _Owner = int Function(int, int);

/// Per-network account slots are opaque LRU ordinals. No address, login,
/// credential or device identifier crosses the native boundary.
abstract final class MeshOwner {
  static const capacity = 16;
  static const refused = -1;
  static const reuse = 0;
  static const vacant = 1;
  static const retireBase = 2;

  static final _native = _load();
  static bool get isNative => _native != null;

  static ({_Budget budget, _Owner owner})? _load() {
    const budgetName = 'conest_mesh_budget_v1';
    const ownerName = 'conest_mesh_owner_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      final available = library.providesSymbol(budgetName);
      if (available != library.providesSymbol(ownerName)) {
        throw StateError('Incomplete mesh ownership ABI');
      }
      if (!available) return null;
      final budget = library.lookupFunction<_NativeBudget, _Budget>(
        budgetName,
        isLeaf: true,
      );
      final owner = library.lookupFunction<_NativeOwner, _Owner>(
        ownerName,
        isLeaf: true,
      );
      if (budget(16, 0, 1, 2, 4, 8) != 6 ||
          budget(16, 0, 1, 2, 4, 65528) != refused ||
          budget(0, 0, 0, 0, 0, 0) != vacant ||
          budget(1, 1, 0, 0, 0, 0) != reuse ||
          owner(31, -1) != 1 ||
          owner(31, 2) != 2 ||
          owner(23, 2) != 0 ||
          owner(31, 3) != -2) {
        throw StateError('Mesh ownership ABI mismatch');
      }
      return (budget: budget, owner: owner);
    }
    return null;
  }

  /// In a full book, protect the same account's wait and every busy
  /// candidate. A slot can only be retired in this network's own book.
  static int budget({
    required int occupied,
    required bool sameOwner,
    int outstanding = 0,
    int waiting = 0,
    int spent = 0,
    int throttled = 0,
  }) {
    final protected = outstanding | waiting | spent | throttled;
    if (occupied < 0 ||
        occupied > capacity ||
        (sameOwner && occupied == 0) ||
        protected < 0 ||
        protected >> occupied != 0) {
      throw ArgumentError('Invalid mesh budget table');
    }
    final decide = _native?.budget;
    if (decide == null) {
      // Compatibility with binaries predating the mesh planner.
      if (sameOwner) return reuse;
      if (occupied < capacity) return vacant;
      for (var i = 0; i < capacity; i++) {
        if (protected & (1 << i) == 0) return retireBase + i;
      }
      return refused;
    }
    final next = decide(
      occupied,
      sameOwner ? 1 : 0,
      outstanding,
      waiting,
      spent,
      throttled,
    );
    if (next == refused ||
        (next == reuse && sameOwner) ||
        (next == vacant && !sameOwner && occupied < capacity) ||
        (!sameOwner &&
            occupied == capacity &&
            next >= retireBase &&
            next < retireBase + capacity &&
            protected & (1 << (next - retireBase)) == 0)) {
      return next;
    }
    throw StateError('Unsafe mesh budget decision');
  }

  /// -1 means no explicit choice. 0, 1 and 2 mean off, merge and relay.
  static int mode({
    required bool currentLink,
    required bool supported,
    required bool ownerPresent,
    required bool ownerMatches,
    required bool keepLegacy,
    required int choice,
  }) {
    if (choice < -1 || choice > 2) return 0;
    final decide = _native?.owner;
    if (decide == null) {
      if (!currentLink || !supported || !ownerPresent) return 0;
      if (choice == -1) return keepLegacy ? 1 : 0;
      return ownerMatches ? choice : 0;
    }
    final flags =
        (currentLink ? 1 : 0) |
        (supported ? 2 : 0) |
        (ownerPresent ? 4 : 0) |
        (ownerMatches ? 8 : 0) |
        (keepLegacy ? 16 : 0);
    final mode = decide(flags, choice);
    if (mode < 0 || mode > 2) throw StateError('Invalid mesh owner decision');
    return mode;
  }
}

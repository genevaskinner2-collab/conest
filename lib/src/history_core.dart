import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Step = int Function(int, int, int, int, int, int, int);

enum HistoryAction {
  ignore,
  advance,
  complete,
  persistNext,
  persistLast,
  retry,
  cancel,
}

_Step? _load() {
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    // An older library has no history entry point. Never mix libraries.
    if (!library.providesSymbol('conest_history_step_v1')) return null;
    final step = library.lookupFunction<_Native, _Step>(
      'conest_history_step_v1',
      isLeaf: true,
    );
    if (step(0, 0, 0, 0, 0, 0, 0) != 1) {
      throw StateError('History ABI mismatch');
    }
    return step;
  }
  return null;
}

_Step? _loadRestore() {
  const name = 'conest_history_restore_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final step = library.lookupFunction<_Native, _Step>(name, isLeaf: true);
    if (step(1, 1, 0, 1, 1, 1, 80) != 5 ||
        step(1, 1, 0, 1, 1, 1, 16) != 0 ||
        step(1, 1, 0, 1, 1, 1, 88) != 6 ||
        step(1, 1, 0, 1, 1, 1, 126) != 6) {
      throw StateError('History restore ABI mismatch');
    }
    return step;
  }
  return null;
}

typedef _HistoryRuleNative = Int64 Function(Int64, Int64, Int64, Int64);
typedef _HistoryRule = int Function(int, int, int, int);

_HistoryRule? _loadHistoryRule(String name) {
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    return library.lookupFunction<_HistoryRuleNative, _HistoryRule>(
      name,
      isLeaf: true,
    );
  }
  return null;
}

/// Inspect row lengths before any per-message JSON decoding or imports.
/// A cursor is absent (null), validated (true), or malformed (false).
abstract final class HistoryInbound {
  static final _native = _bind();
  static bool get isNative => _native != null;
  static _HistoryRule? _bind() {
    final call = _loadHistoryRule('conest_history_inbound_v1');
    if (call == null) return null;
    if (call(0, 0, 50, 0) != 1 ||
        call(0, 0, 50, 1) != 0 ||
        call(1, 1, 50, 2) != 0 ||
        call(1, 49152, 50, 7) != 1 ||
        call(1, 49153, 50, 7) != 0 ||
        call(1, 1, 50, 4) != -1) {
      throw StateError('History inbound ABI mismatch');
    }
    return call;
  }

  static final _progress = _bindProgress();
  static bool get nativeProgress => _progress != null;
  static _HistoryRule? _bindProgress() {
    final call = _loadHistoryRule('conest_history_progress_v1');
    if (call == null) return null;
    if (call(499, 0, 0, 1) != 500 ||
        call(499, 0, 0, 0) != 499 ||
        call(499, 100, 1, 1) != 599 ||
        call(4999, 2, 1, 0) != 5000 ||
        call(-1, 0, 0, 1) != -1) {
      throw StateError('History progress ABI mismatch');
    }
    return call;
  }

  /// A producer may skip an oversized row and still move the cursor.
  static int progress(int taken, int rows, {required bool saved, required bool advances}) {
    final limit = saved ? 5000 : 500;
    if (taken < 0 || rows < 0) return limit;
    final native = _progress;
    if (native != null) {
      final result = native(taken, rows, saved ? 1 : 0, advances ? 1 : 0);
      if (result < 0 || result > limit) throw StateError('Invalid history progress');
      return result;
    }
    final cost = rows == 0 && advances ? 1 : rows;
    return taken >= limit || cost >= limit - taken ? limit : taken + cost;
  }

  static bool admits(
    List rows, {
    required int limit,
    required Object? more,
    required bool? cursor,
  }) {
    if (more is! bool) return false;
    const maxRows = 50;
    var characters = 0;
    for (var i = 0; i < rows.length && i < maxRows; i++) {
      final row = rows[i];
      if (row is! String || row.isEmpty) return false;
      characters += row.length;
    }
    final native = _native;
    if (native != null) {
      final flags =
          (more ? 1 : 0) |
          (cursor == null
              ? 0
              : cursor
              ? 6
              : 2);
      return native(rows.length, characters, limit, flags) == 1;
    }
    return limit > 0 &&
        limit <= maxRows &&
        rows.length <= limit &&
        characters <= HistoryPageBudget.maxCharacters &&
        (cursor ?? !more);
  }
}

/// A partial projection must receive a fresh envelope identity. Only
/// complete metadata may be handed to the carrier without rebuilding it.
final class HistoryMetadata {
  const HistoryMetadata._(this._bits);
  final int _bits;
  bool get complete => _bits & 4 != 0;
  bool get project => !complete && _bits > 0;
  bool get messages => _bits & 1 != 0;
  bool get saved => _bits & 2 != 0;

  static final _native = _bind();
  static bool get isNative => _native != null;
  static _HistoryRule? _bind() {
    final call = _loadHistoryRule('conest_history_metadata_v1');
    if (call == null) return null;
    if (call(1, 1, 1, 7) != 7 ||
        call(1, 1, 1, 6) != 2 ||
        call(1, 1, 1, 2) != 0 ||
        call(2, 1, 1, 7) != 3 ||
        call(1, 1, 1, 8) != -1) {
      throw StateError('History metadata ABI mismatch');
    }
    return call;
  }

  static HistoryMetadata plan({
    required int chats,
    required int saved,
    required int eligible,
    required bool messages,
    required bool notes,
    required bool digest,
  }) {
    const hold = HistoryMetadata._(0);
    final native = _native;
    if (native != null) {
      final bits = native(
        chats,
        saved,
        eligible,
        (messages ? 1 : 0) | (notes ? 2 : 0) | (digest ? 4 : 0),
      );
      if (bits < 0 || bits > 7 || bits == 4) return hold;
      return HistoryMetadata._(bits);
    }
    final limit = digest ? 256 : 32;
    if (chats < 0 ||
        chats > limit ||
        saved < 0 ||
        saved > limit ||
        eligible < 0 ||
        eligible > chats) {
      return hold;
    }
    final count = chats + saved;
    if (count < 1 || count > limit) return hold;
    final full =
        (chats == 0 || (messages && eligible == chats)) &&
        (saved == 0 || notes);
    if (!full && !digest) return hold;
    return HistoryMetadata._(
      (eligible > 0 && messages ? 1 : 0) |
          (saved > 0 && notes ? 2 : 0) |
          (full ? 4 : 0),
    );
  }
}

/// One backend per isolate. Commands carry scalars only. All I/O runs on
/// the asynchronous side of the boundary, with no native lock across await.
class HistoryCore {
  static final _Step? _native = _load();
  static bool get isNative => _native != null;
  int commands = 0;
  int prepared = 0;
  int acknowledged = 0;
  int _serial = 0;
  int get generation => _serial;
  bool canReply(int generation, int dispatch) =>
      _step(11, generation, 0, 0, dispatch) == 1;

  int _step(
    int op,
    int a,
    int b, [
    int c = 0,
    int d = 0,
    int e = 0,
    int f = 0,
  ]) {
    commands++;
    final answer = (_native ?? _legacy)(op, a, b, c, d, e, f);
    if (answer < 0) throw StateError('History command rejected');
    return answer;
  }

  int nextGeneration() => _serial = _step(1, _serial, 0);
  int admit(int active, int waiting, int count) =>
      _step(2, active, waiting, count);
  int ready(int active, int waiting) => _step(3, active, waiting);
  int waitCapacity(int total, int peer) => _step(4, total, peer);
  bool before(DateTime time, DateTime bound, int order) =>
      _step(
        5,
        time.microsecondsSinceEpoch,
        bound.microsecondsSinceEpoch,
        order,
      ) !=
      0;
  HistoryAction timeout(int generation, int tries, bool due, bool allowed) =>
      HistoryAction.values[_step(
        6,
        generation,
        tries,
        0,
        due ? 1 : 0,
        allowed ? 1 : 0,
      )];
  HistoryAction prepare({
    required int generation,
    required int tries,
    required int pending,
    required int rows,
    required int taken,
    required bool saved,
    required bool crossed,
    required bool more,
    required bool terminal,
    required bool changed,
  }) {
    prepared++;
    return HistoryAction.values[_step(
      7,
      generation,
      tries,
      pending,
      rows,
      taken,
      (saved ? 1 : 0) |
          (crossed ? 2 : 0) |
          (more ? 4 : 0) |
          (terminal ? 8 : 0) |
          (changed ? 16 : 0),
    )];
  }

  /// A whole authenticated bundle shares one writer transaction. Resolve
  /// each receipt against live state *after* the exact write succeeds.
  Future<void> commit<T>(
    Iterable<T> pages,
    Future<bool> Function() write,
    void Function(T) acknowledge,
  ) async {
    if (await write()) {
      for (final page in pages) {
        acknowledge(page);
      }
    }
  }

  HistoryAction persisted(
    int generation,
    int pending,
    int expected,
    int marker,
    bool current,
    bool last,
  ) {
    acknowledged++;
    return HistoryAction.values[_step(
      8,
      generation,
      0,
      pending,
      expected,
      marker,
      (current ? 1 : 0) | (last ? 2 : 0),
    )];
  }

  static final _restore = _loadRestore();
  static bool get restoreNative => _restore != null;

  /// A restored slot can update the local generation only after its full
  /// journal state has been admitted. Older binaries retain step 9.
  HistoryAction restore({
    required int generation,
    required int attempt,
    required int taken,
    required int sentUs,
    required int checkpointUs,
    required int nowUs,
    required bool saved,
    required bool issue,
    required bool cursor,
    required bool tagged,
    required bool current,
    required bool negotiated,
    required bool allowed,
  }) {
    final native = _restore;
    if (native == null) {
      if (generation < 1 ||
          generation > 0x1fffffffffffff ||
          attempt < 1 ||
          attempt > 3 ||
          taken < 0 ||
          taken >= (saved ? 5000 : 500) ||
          sentUs < 0 ||
          sentUs > checkpointUs ||
          checkpointUs > nowUs ||
          (issue && (attempt != 1 || !cursor || tagged)) ||
          (tagged && !negotiated)) {
        return HistoryAction.cancel;
      }
      return recover(
        generation,
        attempt,
        Duration(microseconds: nowUs - sentUs),
        current,
        allowed,
      );
    }
    commands++;
    final answer = native(
      generation,
      attempt,
      taken,
      sentUs,
      checkpointUs,
      nowUs,
      (saved ? 1 : 0) |
          (issue ? 2 : 0) |
          (cursor ? 4 : 0) |
          (tagged ? 8 : 0) |
          (current ? 16 : 0) |
          (negotiated ? 32 : 0) |
          (allowed ? 64 : 0),
    );
    if (answer != 0 && answer != 5 && answer != 6) {
      throw StateError('Invalid history restore action');
    }
    final action = HistoryAction.values[answer];
    if (action != HistoryAction.cancel && generation > _serial) {
      _serial = generation;
    }
    return action;
  }

  HistoryAction recover(
    int generation,
    int tries,
    Duration age,
    bool current,
    bool allowed,
  ) {
    if (age.isNegative) return HistoryAction.cancel;
    final action =
        HistoryAction.values[_step(
          9,
          generation,
          tries,
          0,
          age.inMilliseconds,
          current ? 1 : 0,
          allowed ? 1 : 0,
        )];
    if (action != HistoryAction.cancel && generation > _serial) {
      _serial = generation;
    }
    return action;
  }

  bool lateReply(int active, int waiting, bool first, bool eligible) =>
      _step(10, active, waiting, first ? 1 : 0, eligible ? 1 : 0) != 0;
}

// Compatibility implementation for builds without the V1 entry point.
// Only selected when loading the library. A rejected command never falls back.
int _legacy(int op, int a, int b, int c, int d, int e, int f) {
  switch (op) {
    case 1:
      return a + 1;
    case 2:
      return (256 - a - b).clamp(0, c);
    case 3:
      return (4 - a).clamp(0, b);
    case 4:
      return (64 - a).clamp(0, (8 - b).clamp(0, 8));
    case 5:
      return a < b || (a == b && c < 0) ? 1 : 0;
    case 6:
      return e == 0
          ? 6
          : d == 0
          ? 0
          : b < 3
          ? 5
          : 6;
    case 7:
      final full = e >= ((f & 1) != 0 ? 5000 : 500);
      final dirty = c != 0 || (f & 16) != 0;
      if ((f & 2) != 0 || d > 100) return full && !dirty ? 6 : 0;
      if (full || (f & 8) != 0) return dirty ? 4 : 2;
      if ((f & 4) != 0) return dirty ? 3 : 1;
      return 0;
    case 8:
      return a != d || c == 0 || c != e || (f & 1) == 0
          ? 0
          : (f & 2) != 0
          ? 2
          : 1;
    case 9:
      return a < 1 || b < 1 || b > 3 || d >= 86400000 || e == 0
          ? 6
          : f == 0
          ? 0
          : 5;
    case 10:
      return a == 0 && b == 0 && c != 0 && d != 0 ? 1 : 0;
    case 11:
      return a > 0 && a <= d ? 1 : 0;
    default:
      return -1;
  }
}

enum HistoryRowAction { stop, skip, include }

/// One page, including any delayed rebuild with a fixed wire allowance.
/// The first oversized row can move the cursor without adding a separator.
final class HistoryPageBudget {
  HistoryPageBudget({int? reservedBytes})
    : _limit = reservedBytes == null
          ? -1
          : reservedBytes < 0
          ? -2
          : reservedBytes;

  static const maxCharacters = 48 * 1024;
  static final _Step? _row = _loadRow();
  static bool get isNative => _row != null;

  final int _limit;
  int _chars = 0;
  int _payload = 0;
  int get payloadBytes => _payload;
  int get remainingCharacters => maxCharacters - _chars;

  HistoryRowAction consider({
    required int characters,
    required int quotedBytes,
    int headerBytes = 0,
    bool previouslySkipped = false,
  }) {
    final added = (_row ?? _legacyRow)(
      _chars,
      _payload,
      _limit,
      characters,
      quotedBytes,
      headerBytes,
      previouslySkipped ? 1 : 0,
    );
    if (added <= 0) return HistoryRowAction.stop;
    if (added == 1) return HistoryRowAction.skip;
    _chars += characters;
    _payload += added;
    return HistoryRowAction.include;
  }

  static _Step? _loadRow() {
    const name = 'conest_history_row_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final row = library.lookupFunction<_Native, _Step>(name, isLeaf: true);
      if (row(0, 0, -1, maxCharacters, 60000, 0, 0) != 60000 ||
          row(0, 0, -1, maxCharacters + 1, 0, 0, 0) != 1 ||
          row(1, 3, 15, 3, 5, 6, 0) != 6 ||
          row(1, 3, 15, 3, 5, 7, 0) != 0) {
        throw StateError('History row ABI mismatch');
      }
      return row;
    }
    return null;
  }

  static int _legacyRow(
    int used,
    int payload,
    int limit,
    int chars,
    int quoted,
    int header,
    int skipped,
  ) {
    if (limit < -1 || chars < 1 || quoted < 0 || header < 0) return 0;
    var charge = 0;
    if (chars > maxCharacters) {
      if (limit != -1 && skipped == 0) return 0;
    } else {
      if (chars > maxCharacters - used || quoted < 2) return 0;
      final separator = payload == 0 ? 0 : 1;
      if (quoted > 0x7fffffffffffffff - payload - separator) return 0;
      charge = quoted + separator;
    }
    if (limit != -1 && (header == 0 || payload + charge > limit - header)) {
      return 0;
    }
    return charge == 0 ? 1 : charge;
  }
}

/// A fresh authenticated catalog supplies today's subjects. A modern
/// checkpoint must match those it captured. A legacy name alone can
/// identify only Saved, already scoped to this account and profile.
enum HistoryOrigin { catalog, checkpoint, legacy }

abstract final class HistoryBacklog {
  static final _native = _bind();
  static bool get isNative => _native != null;

  static _Step? _bind() {
    const name = 'conest_history_backlog_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final call = library.lookupFunction<_Native, _Step>(name, isLeaf: true);
      if (call(4, 250, 15, 2, 0, 0, 0) != 5 ||
          call(4, 250, 15, 2, 14, 0, 1) != 12 ||
          call(4, 250, 15, 2, 14, 8, 2) != 8 ||
          call(0, 0, 1 << 31, 0, 0, 0, 0) != 1 << 31 ||
          call(5, 0, 1, 0, 0, 0, 0) != -1) {
        throw StateError('History backlog ABI mismatch');
      }
      return call;
    }
    return null;
  }

  /// Each bit is one FIFO position among up to 32 offered chat names.
  static int select({
    required int active,
    required int waiting,
    required int eligible,
    required int occupied,
    required int matching,
    required int saved,
    required HistoryOrigin origin,
  }) {
    final native = _native;
    if (native != null) {
      final result = native(
        active,
        waiting,
        eligible,
        occupied,
        matching,
        saved,
        origin.index,
      );
      return result < 0 || result & ~eligible != 0 ? 0 : result;
    }
    if (active < 0 ||
        active > 4 ||
        waiting < 0 ||
        waiting > 256 - active ||
        (eligible | occupied | matching | saved) >>> 32 != 0) {
      return 0;
    }
    final allowed = switch (origin) {
      HistoryOrigin.catalog => eligible,
      HistoryOrigin.checkpoint => eligible & matching,
      HistoryOrigin.legacy => eligible & saved,
    };
    var bits = allowed & ~occupied;
    var selected = 0;
    for (var free = 256 - active - waiting; free > 0 && bits != 0; free--) {
      selected |= bits & -bits;
      bits &= bits - 1;
    }
    return selected;
  }
}

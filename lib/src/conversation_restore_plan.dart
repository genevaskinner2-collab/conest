part of 'conversation_clock.dart';

typedef _ParseNative = Int64 Function(Pointer<Uint16>, UintPtr, UintPtr);
typedef _Parse = int Function(Pointer<Uint16>, int, int);
typedef _RestoreNative =
    Int32 Function(Pointer<Int64>, UintPtr, UintPtr, Int64, Int64, Uint8);
typedef _Restore = int Function(Pointer<Int64>, int, int, int, int, int);
typedef _RestoreCalls = ({_Parse parse, _Restore project});
const _restoreBatch = 512;
const _width = 4;
const _slot = 2;
final _restoreCalls = _loadRestore();
bool get nativeConversationRestoreAvailable => _restoreCalls != null;

_RestoreCalls? _loadRestore() {
  const control = 'conest_conversation_control_v1';
  const restore = 'conest_conversation_restore_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(control) || !library.providesSymbol(restore)) {
      return null;
    }
    final parse = library.lookupFunction<_ParseNative, _Parse>(
      control,
      isLeaf: true,
    );
    final project = library.lookupFunction<_RestoreNative, _Restore>(
      restore,
      isLeaf: true,
    );
    const id = 'aprog-0123456789abcdef0123';
    const file = 'att-0123456789abcdef0123';
    const body = '{"attachmentId":"$file","received":1,"total":2}';
    if (_parseControl(parse, id, body) !=
            (attachment: file, received: 1, total: 2) ||
        _parseControl(parse, id, '$body ') != null ||
        parse(nullptr, 0, 0) != -1) {
      throw StateError('Historical transfer parser ABI mismatch.');
    }
    final buffer = calloc<Int64>(10);
    try {
      final words = buffer.asTypedList(10);
      words.setAll(2, [0, 1, 1, 2]);
      if (project(buffer, 1, 1, 20, 10, 1) != 0 ||
          project(buffer, 1, 513, 20, 10, 0) != -1) {
        throw StateError('Historical file index ABI mismatch.');
      }
      words.setAll(2, [0, 59, 20, 2 << 32 | 1, -1, 0, 21, 0]);
      if (project(buffer, 1, 2, 20, 10, 0) != 0 ||
          words[2] != 4 ||
          words[6] != 3) {
        throw StateError('Historical repair ABI mismatch.');
      }
    } finally {
      calloc.free(buffer);
    }
    return (parse: parse, project: project);
  }
  return null;
}

LegacyTransfer? _parseControl(_Parse parse, String id, String body) {
  if ((id.length != 26 && id.length != 27) || body.length > 128) return null;
  final units = id.length + body.length;
  final buffer = malloc<Uint16>(units);
  try {
    final data = buffer.asTypedList(units);
    for (var i = 0; i < id.length; i++) {
      data[i] = id.codeUnitAt(i);
    }
    for (var i = 0; i < body.length; i++) {
      data[id.length + i] = body.codeUnitAt(i);
    }
    final result = parse(buffer, id.length, body.length);
    if (result == 0) return null;
    const start = '{"attachmentId":"';
    if (result < 0 || body.length < start.length + 24) {
      throw StateError('Invalid historical transfer result.');
    }
    final attachment = body.substring(start.length, start.length + 24);
    return (
      attachment: attachment,
      received: result == 1 ? null : result & 0xffffffff,
      total: result == 1 ? null : result >> 32,
    );
  } finally {
    malloc.free(buffer);
  }
}

typedef RestoreRowFacts = ({DateTime arrival, bool outbound, bool legacy});
typedef RestoreFileFacts = ({bool legacy, bool sending, int blocks});
typedef RestoreControlFacts = ({
  bool direct,
  bool paired,
  bool own,
  bool incoming,
  bool seen,
  bool plain,
});

int? _controlWord(LegacyTransfer? control) {
  if (control == null) return null;
  final received = control.received;
  final total = control.total;
  if (received == null) return total == null ? 1 : null;
  if (total == null ||
      total <= 0 ||
      total > 999999999 ||
      received < 0 ||
      received > 999999999) {
    return null;
  }
  return total << 32 | received;
}

/// Stage changes in a detached list. Only selected clock anomalies, old
/// visibility bits and parsed control candidates need a repair decision.
/// File IDs stay local. Anonymous slots span every page of the conversation.
void restoreConversationRows<T extends Object>(
  List<T> rows,
  List<int> positions, {
  required Map<int, LegacyTransfer>? controls,
  required List<int>? files,
  required DateTime? read,
  required DateTime now,
  required RestoreRowFacts Function(T) metadata,
  required String Function(T) fileId,
  required RestoreFileFacts Function(T) transfer,
  required RestoreControlFacts Function(T) proof,
  required void Function(int, DateTime?, bool) change,
}) {
  if (positions.isEmpty) return;
  final project = _restoreCalls?.project;
  if (project == null) {
    // Older images decide a single clock and control at a time.
    final matches = <String, T?>{};
    if (controls != null && files != null) {
      for (final i in files) {
        final file = rows[i];
        final id = fileId(file);
        matches[id] = matches.containsKey(id) ? null : file;
      }
    }
    for (final index in positions) {
      final row = rows[index];
      final meta = metadata(row);
      final control = controls?[index];
      final file = control == null ? null : matches[control.attachment];
      if (control != null &&
          file != null &&
          !meta.outbound &&
          _controlWord(control) != null) {
        final facts = transfer(file);
        final evidence = proof(row);
        if (suppressLegacyControl(
          control,
          direct: evidence.direct,
          paired: evidence.paired,
          own: evidence.own,
          incoming: evidence.incoming,
          seen: evidence.seen,
          plain: evidence.plain,
          legacyFile: facts.legacy,
          sendingFile: facts.sending,
          blocks: facts.blocks,
        )) {
          if (!meta.legacy) change(index, null, true);
          continue;
        }
      }
      final arrival = meta.outbound
          ? null
          : adjustReadClock(
              ReadClock.restoreArrival,
              read,
              meta.arrival,
              edge: now,
            );
      if (arrival != null || meta.legacy) change(index, arrival, false);
    }
    return;
  }
  final slots = <String, int>{};
  if (controls != null) {
    for (final control in controls.values) {
      slots[control.attachment] ??= slots.length;
    }
  }
  final extent = slots.length * _slot;
  final fileCount = slots.isEmpty ? 0 : files?.length ?? 0;
  final capacity = (positions.length > fileCount ? positions.length : fileCount)
      .clamp(1, _restoreBatch);
  final buffer = calloc<Int64>(extent + _width * capacity);
  try {
    final data = (buffer + extent).asTypedList(capacity * _width);
    final prior = read?.microsecondsSinceEpoch ?? _absent;
    final edge = now.microsecondsSinceEpoch;
    void submit(int count, int phase) {
      if (project(buffer, slots.length, count, prior, edge, phase) != 0) {
        throw StateError('Invalid historical repair facts.');
      }
    }

    if (slots.isNotEmpty && files != null) {
      var used = 0;
      for (final i in files) {
        final file = rows[i];
        final slot = slots[fileId(file)];
        if (slot == null) continue;
        final facts = transfer(file);
        final start = used++ * _width;
        data[start] = slot;
        data[start + 1] = facts.legacy ? 1 : 0;
        data[start + 2] = facts.sending ? 1 : 0;
        data[start + 3] = facts.blocks;
        if (used == capacity) {
          submit(used, 1);
          used = 0;
        }
      }
      if (used != 0) submit(used, 1);
    }
    DateTime? unread;
    for (var start = 0; start < positions.length; start += capacity) {
      final count = (positions.length - start).clamp(1, capacity);
      for (var i = 0; i < count; i++) {
        final index = positions[start + i];
        final row = rows[index];
        final meta = metadata(row);
        final control = controls?[index];
        final offset = i * _width;
        var flags = (meta.legacy ? 64 : 0) | (meta.outbound ? 128 : 0);
        data[offset + 2] = meta.arrival.microsecondsSinceEpoch;
        final payload = _controlWord(control);
        if (control == null || meta.outbound || payload == null) {
          data[offset] = -1;
          data[offset + 3] = 0;
        } else {
          final evidence = proof(row);
          data[offset] = slots[control.attachment]!;
          flags |=
              (evidence.direct ? 1 : 0) |
              (evidence.paired ? 2 : 0) |
              (evidence.own ? 4 : 0) |
              (evidence.incoming ? 8 : 0) |
              (evidence.seen ? 16 : 0) |
              (evidence.plain ? 32 : 0);
          data[offset + 3] = payload;
        }
        data[offset + 1] = flags;
      }
      submit(count, 0);
      for (var i = 0; i < count; i++) {
        final index = positions[start + i];
        switch (data[i * _width]) {
          case 0:
            break;
          case 1:
            change(index, null, false);
          case 2:
            change(index, now, false);
          case 3:
            unread ??= DateTime.fromMicrosecondsSinceEpoch(
              edge + 1,
              isUtc: now.isUtc,
            );
            change(index, unread, false);
          case 4:
            change(index, null, true);
          default:
            throw StateError('Invalid historical row projection.');
        }
      }
    }
  } finally {
    calloc.free(buffer);
  }
}

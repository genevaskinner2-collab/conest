import 'dart:ffi';
import 'dart:typed_data';

import 'conversation_attachment_cancel_plan.dart' show CanceledParent;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum JournalAction {
  keep,
  drop,
  migrate,
  interrupted,
  original,
  incoming,
  outgoing,
  cancel,
  fail,
}

typedef _Native = Int32 Function(Uint8, Uint64, Uint8);
typedef _Project = int Function(int, int, int);
final _native = _load();
bool get nativeConversationAttachmentJournalAvailable => _native != null;

_Project? _load() {
  const symbol = 'conest_conversation_attachment_journal_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Project>(
      symbol,
      isLeaf: true,
    );
    if (call(0, 0xc2812600110208, 7) != 0x6543210 ||
        call(1, 0x75f5, 2) != 0x87 ||
        call(1, 0x75fd, 2) != 0x81 ||
        call(0, 11, 1) != -1 ||
        call(1, 6, 1) != -1 ||
        call(0, 256, 1) != -1) {
      throw StateError('Transfer journal ABI mismatch.');
    }
    return call;
  }
  return null;
}

int journalClaim({
  required int state,
  required bool legacy,
  required bool original,
  required bool outbound,
  required bool routable,
}) {
  if (state < 0 || state > 10) {
    throw StateError('Invalid transfer state.');
  }
  return state |
      (legacy ? 16 : 0) |
      (original ? 32 : 0) |
      (outbound ? 64 : 0) |
      (routable ? 128 : 0);
}

/// One byte per transfer remains live between the initial inventory and the
/// restore pass. No paths, contact keys or message IDs cross the ABI.
final class JournalPlan {
  JournalPlan(int length, int Function(int) claim)
    : _actions = Uint8List(length) {
    if (length == 0) return;
    final project = _native;
    for (var start = 0; start < length; start += 7) {
      final count = length - start < 7 ? length - start : 7;
      var bits = 0;
      for (var i = 0; i < count; i++) {
        final row = claim(start + i);
        if (row < 0 || row > 255 || (row & 15) > 10) {
          throw StateError('Invalid journal entry.');
        }
        bits |= row << (8 * i);
      }
      final page = project != null
          ? project(0, bits, count)
          : _legacyPage(bits, count);
      if (page < 0 || page >> (4 * count) != 0) {
        throw StateError('Invalid journal page.');
      }
      for (var i = 0; i < count; i++) {
        final action = (page >> (4 * i)) & 15;
        if (action > JournalAction.outgoing.index) {
          throw StateError('Invalid journal disposition.');
        }
        _actions[start + i] = action;
        if (action == JournalAction.migrate.index) _hasLegacy = true;
      }
    }
  }

  final Uint8List _actions;
  bool _hasLegacy = false;
  bool get hasLegacy => _hasLegacy;
  JournalAction operator [](int index) => JournalAction.values[_actions[index]];
}

JournalAction settleJournal({
  required CanceledParent parent,
  required bool duplicate,
  required bool outbound,
  required bool unique,
  required bool direct,
  required bool legacy,
}) {
  final project = _native;
  if (project != null) {
    final row =
        parent.index |
        (duplicate ? 8 : 0) |
        (outbound ? 16 : 0) |
        (unique ? 32 : 0) |
        (direct ? 64 : 0) |
        (legacy ? 128 : 0);
    return JournalAction.values[project(1, row, 1)];
  }
  // Compatibility with installed libraries predating journal restoration.
  final exact = outbound
      ? parent == CanceledParent.cancelOutbound
      : parent == CanceledParent.remove || parent == CanceledParent.caption;
  if (!unique || duplicate || !direct || !exact) return JournalAction.drop;
  if (legacy) return JournalAction.cancel;
  return outbound ? JournalAction.fail : JournalAction.drop;
}

int _legacyPage(int bits, int count) {
  var encoded = 0;
  for (var i = 0; i < count; i++) {
    final byte = bits >> (8 * i);
    final state = byte & 15;
    final action = switch (state) {
      8 => JournalAction.keep,
      6 when byte & 32 != 0 => JournalAction.original,
      _ when state != 6 && byte & 16 != 0 => JournalAction.migrate,
      0 => JournalAction.interrupted,
      _ when byte & 128 == 0 => JournalAction.drop,
      _ when byte & 64 != 0 => JournalAction.outgoing,
      _ => JournalAction.incoming,
    };
    encoded |= action.index << (4 * i);
  }
  return encoded;
}

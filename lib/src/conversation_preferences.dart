import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _PrefsNative =
    Int32 Function(Uint16, Int64, Int64, Int64, Pointer<Int64>);
typedef _Prefs = int Function(int, int, int, int, Pointer<Int64>);
typedef _FolderNative = Int32 Function(Uint8, Int64, Int64, Int64, Int64);
typedef _Folder = int Function(int, int, int, int, int);
typedef _MembersNative =
    Int32 Function(
      Pointer<Uint16>,
      UintPtr,
      Pointer<Uint32>,
      UintPtr,
      Pointer<Uint32>,
    );
typedef _Members =
    int Function(Pointer<Uint16>, int, Pointer<Uint32>, int, Pointer<Uint32>);
typedef _Calls = ({_Prefs prefs, _Folder folder, _Members members});

const _missing = -0x8000000000000000;
const _maxIds = 2048;
const _maxUnits = 131072;
final _native = _load();

_Calls? _load() {
  const prefs = 'conest_chat_preferences_v1';
  const folder = 'conest_folder_action_v1';
  const members = 'conest_folder_members_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(prefs) ||
        !library.providesSymbol(folder) ||
        !library.providesSymbol(members)) {
      return null;
    }
    final calls = (
      prefs: library.lookupFunction<_PrefsNative, _Prefs>(prefs, isLeaf: true),
      folder: library.lookupFunction<_FolderNative, _Folder>(
        folder,
        isLeaf: true,
      ),
      // Membership may allocate a bounded ordered set in the core.
      members: library.lookupFunction<_MembersNative, _Members>(members),
    );
    using((arena) {
      final deadline = arena<Int64>();
      final words = arena<Uint16>(3)..asTypedList(3).setAll(0, [65, 66, 65]);
      final rows = arena<Uint32>(6)..asTypedList(3).setAll(0, [1, 2, 3]);
      if (calls.prefs(0x441, 1, _missing, 2, deadline) != 113 ||
          deadline.value != 3 ||
          calls.prefs(0, 3, 3, _missing, nullptr) != 0 ||
          calls.folder(3, 3, 0, 1, -1) != 4 ||
          calls.folder(1, 1, 1, -1, -1) != 6 ||
          calls.members(words, 3, rows, 3, rows + 3) != 2 ||
          rows[3] != 0 ||
          rows[4] != 1) {
        throw StateError('Conversation preference ABI mismatch.');
      }
    });
    return calls;
  }
  return null;
}

bool conversationMuted(bool permanent, DateTime? until, DateTime now) {
  final native = _native;
  if (native == null) return permanent || (until?.isAfter(now) ?? false);
  final flags = native.prefs(
    permanent ? 4 : 0,
    now.microsecondsSinceEpoch,
    until?.microsecondsSinceEpoch ?? _missing,
    _missing,
    nullptr,
  );
  return flags < 0 || flags & 16 != 0;
}

final class ConversationSettings {
  const ConversationSettings._(this._bits, this.until);
  final int _bits;
  final DateTime? until;
  bool get pinned => _bits & 1 != 0;
  bool get archived => _bits & 2 != 0;
  bool get permanent => _bits & 4 != 0;
  bool get mentionsOnly => _bits & 8 != 0;
  bool get dismiss => _bits & 32 != 0;
  bool get changed => _bits & 64 != 0;

  static ConversationSettings update({
    required DateTime now,
    required DateTime? previous,
    required bool wasPinned,
    required bool wasArchived,
    required bool wasPermanent,
    required bool wasMentionsOnly,
    bool? pinned,
    bool? archived,
    bool? muted,
    Duration? mutedFor,
    bool? mentionsOnly,
  }) {
    int flags(bool pin, bool archive, bool mute, bool mentions) =>
        (pin ? 1 : 0) | (archive ? 2 : 0) | (mute ? 4 : 0) | (mentions ? 8 : 0);
    final old = flags(wasPinned, wasArchived, wasPermanent, wasMentionsOnly);
    final native = _native;
    if (native != null) {
      final mask = flags(
        pinned != null,
        archived != null,
        muted != null,
        mentionsOnly != null,
      );
      final values = flags(
        pinned == true,
        archived == true,
        muted == true,
        mentionsOnly == true,
      );
      final deadline = calloc<Int64>();
      try {
        final duration = mutedFor?.inMicroseconds;
        if (duration == _missing && muted == true) {
          throw RangeError('Mute duration is out of range.');
        }
        final code = native.prefs(
          old | (mask << 4) | (values << 8),
          now.microsecondsSinceEpoch,
          previous?.microsecondsSinceEpoch ?? _missing,
          duration ?? _missing,
          deadline,
        );
        if (code < 0 || code > 127) {
          throw RangeError('Mute duration is out of range.');
        }
        return ConversationSettings._(
          code,
          deadline.value == _missing
              ? null
              : DateTime.fromMicrosecondsSinceEpoch(
                  deadline.value,
                  isUtc: true,
                ),
        );
      } finally {
        calloc.free(deadline);
      }
    }
    final permanent = muted == null ? wasPermanent : muted && mutedFor == null;
    final until = muted == null
        ? previous
        : muted && mutedFor != null
        ? now.toUtc().add(mutedFor)
        : null;
    final next = flags(
      pinned ?? wasPinned,
      archived ?? wasArchived,
      permanent,
      mentionsOnly ?? wasMentionsOnly,
    );
    final dismiss = muted == true && conversationMuted(permanent, until, now);
    return ConversationSettings._(
      next |
          (dismiss ? 32 : 0) |
          (old != next ||
                  previous?.microsecondsSinceEpoch !=
                      until?.microsecondsSinceEpoch
              ? 64
              : 0),
      until,
    );
  }
}

enum FolderEvent { create, update, delete, reorder }

enum FolderAction {
  skip,
  create,
  update,
  delete,
  reorder,
  invalidName,
  missing,
}

FolderAction folderAction(
  FolderEvent event,
  int length, {
  int index = -1,
  int destination = -1,
  String? name,
}) {
  final native = _native;
  if (native != null) {
    return FolderAction.values[native.folder(
      event.index,
      length,
      index,
      destination,
      name?.length ?? -1,
    )];
  }
  final exists = index >= 0 && index < length;
  final valid = name != null && name.isNotEmpty && name.length <= 48;
  return switch (event) {
    FolderEvent.create =>
      valid ? FolderAction.create : FolderAction.invalidName,
    FolderEvent.update when !exists => FolderAction.missing,
    FolderEvent.update =>
      name == null || valid ? FolderAction.update : FolderAction.invalidName,
    FolderEvent.delete when exists => FolderAction.delete,
    FolderEvent.reorder
        when exists &&
            destination >= 0 &&
            destination < length &&
            destination != index =>
      FolderAction.reorder,
    _ => FolderAction.skip,
  };
}

/// A folder is an immutable ordered set. The host supplies the exact Dart
/// whitespace semantics and keeps identifiers with malformed UTF-16 intact.
List<String> folderMembers(Iterable<String> values) {
  final native = _native;
  final rows = <String>[];
  Set<String>? overflow = native == null ? <String>{} : null;
  var size = 0;
  for (final value in values) {
    final id = value.trim();
    if (id.isEmpty) continue;
    if (rows.length >= _maxIds || size + id.length > _maxUnits) {
      overflow ??= rows.toSet();
    }
    if (overflow != null) {
      overflow.add(id);
    } else {
      rows.add(id);
      size += id.length;
    }
  }
  if (overflow != null) return List.unmodifiable(overflow);
  if (rows.isEmpty) return const [];
  return using((arena) {
    final text = arena<Uint16>(size);
    final offsets = arena<Uint32>(rows.length * 2);
    final output = offsets + rows.length;
    final units = text.asTypedList(size);
    var at = 0;
    try {
      for (var i = 0; i < rows.length; i++) {
        final next = at + rows[i].length;
        units.setRange(at, next, rows[i].codeUnits);
        offsets[i] = at = next;
      }
      final count = native!.members(text, size, offsets, rows.length, output);
      if (count < 1 || count > rows.length) {
        throw StateError('Invalid folder membership.');
      }
      return List<String>.unmodifiable([
        for (var i = 0; i < count; i++) rows[output[i]],
      ]);
    } finally {
      units.fillRange(0, size, 0);
    }
  });
}

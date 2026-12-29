import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'group_history_event.dart';
import 'native_library.dart' show conestNativeLibraryCandidates;

/// Reducer for events already verified against signed membership history.
/// Signature verification alone does not authorize changing someone else's
/// message. Mutations name the signed event digest, never a legacy message ID.
class GroupMessageProjection {
  const GroupMessageProjection({
    required this.original,
    required this.body,
    required this.reactions,
    this.edit,
    this.deletion,
  });

  final GroupHistoryEvent original;
  final String body;
  final Map<String, Set<String>> reactions;
  final GroupHistoryEvent? edit;
  final GroupHistoryEvent? deletion;

  bool get deleted => deletion != null;
  DateTime? get editedAt => edit == null
      ? null
      : DateTime.parse(edit!.payload['changedAt'] as String);

  /// [accountIds]: the member accounts of the group (signed, key-anchored).
  /// An edit or deletion by any device of the author's account counts, and a
  /// reaction counts once per account. An account id of a device-only member
  /// is only a name its owner chose, so it never merges devices.
  ///
  /// [accountIdsAt] judges each mutation by the accounts of the record it
  /// names (and wins over [accountIds]): an account that left the group
  /// later does not take back what its devices did while it was a member.
  static GroupMessageProjection? reduce(
    GroupHistoryEvent original,
    Iterable<GroupHistoryEvent> mutations, {
    Set<String> accountIds = const {},
    Set<String> Function(GroupHistoryEvent event)? accountIdsAt,
  }) {
    if (original.kind != GroupEventKind.message ||
        original.payload['body'] is! String) {
      return null;
    }
    final reducer = GroupMutationReducer(
      original,
      accountIdsAt: accountIdsAt ?? (_) => accountIds,
    );
    reducer.add(mutations);
    return reducer.finish();
  }

  static bool canMutate(
    GroupHistoryEvent original,
    GroupHistoryEvent event, {
    Set<String> accountIds = const {},
  }) =>
      original.kind == GroupEventKind.message &&
      isMutation(event) &&
      event.payload['targetEventId'] == original.eventId &&
      event.groupId == original.groupId &&
      _select([_change(original, event, accountIds, 1)]) == 1;

  static bool canReact(GroupHistoryEvent original, GroupHistoryEvent event) =>
      original.kind == GroupEventKind.message &&
      event.kind == GroupEventKind.reaction &&
      event.payload['targetEventId'] == original.eventId &&
      event.groupId == original.groupId &&
      event.sequence > 0 &&
      event.lamport > original.lamport;

  /// Shape checking is also used when rebuilding journal indexes. Malformed
  /// later records must not shadow a usable edit or tombstone.
  static bool isMutation(GroupHistoryEvent event) {
    final editing = event.kind == GroupEventKind.edit;
    final reacting = event.kind == GroupEventKind.reaction;
    if (!editing && !reacting && event.kind != GroupEventKind.deletion) {
      return false;
    }
    final payload = event.payload;
    final target = payload['targetEventId'];
    final changedAt = payload['changedAt'];
    if (payload.length !=
            (editing
                ? 3
                : reacting
                ? 4
                : 2) ||
        target is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(target) ||
        changedAt is! String ||
        changedAt.length > 40 ||
        !changedAt.endsWith('Z') ||
        DateTime.tryParse(changedAt) == null) {
      return false;
    }
    if (reacting) {
      final emoji = payload['emoji'];
      return emoji is String &&
          emoji.isNotEmpty &&
          emoji.length <= 32 &&
          payload['active'] is bool;
    }
    if (!editing) return true;
    final body = payload['body'];
    return body is String && body.trim().isNotEmpty;
  }
}

typedef _Reaction = (bool, String, String);

/// Fold one bounded journal page at a time. Keep only the winning rows
/// between pages, including inactive reactions that supersede older ones.
class GroupMutationReducer {
  GroupMutationReducer(this.original, {required this.accountIdsAt});

  final GroupHistoryEvent original;
  final Set<String> Function(GroupHistoryEvent event) accountIdsAt;
  final _latest = <_Reaction, GroupHistoryEvent>{};
  GroupHistoryEvent? _edit;
  GroupHistoryEvent? _deletion;

  static bool get isNative => _native != null;

  void add(Iterable<GroupHistoryEvent> mutations) {
    final rows = <GroupHistoryEvent>[];
    for (final event in mutations) {
      if (event.groupId != original.groupId ||
          event.payload['targetEventId'] != original.eventId ||
          !GroupMessageProjection.isMutation(event) ||
          (event.kind == GroupEventKind.reaction && event.sequence < 1)) {
        continue;
      }
      rows.add(event);
      if (rows.length == 32) {
        _fold(rows);
        rows.clear();
      }
    }
    if (rows.isNotEmpty) _fold(rows);
  }

  void _fold(List<GroupHistoryEvent> rows) {
    // Journal pages are already ordered. A direct replay may be reordered.
    for (var i = 1; i < rows.length; i++) {
      if (GroupHistoryEvent.compare(rows[i - 1], rows[i]) > 0) {
        rows.sort(GroupHistoryEvent.compare);
        break;
      }
    }
    final actors = <_Reaction, int>{};
    final keys = <_Reaction>[];
    final words = <int>[];
    for (final event in rows) {
      final accounts = accountIdsAt(event);
      if (event.kind == GroupEventKind.reaction) {
        final member = accounts.contains(event.authorAccountId);
        final key = (
          member,
          member ? event.authorAccountId : event.authorDeviceId,
          event.payload['emoji'] as String,
        );
        final ordinal = actors.putIfAbsent(key, () {
          keys.add(key);
          return keys.length - 1;
        });
        words.add(
          3 |
              (event.lamport > original.lamport ? _laterClock : 0) |
              (ordinal << 8),
        );
      } else {
        words.add(
          _change(
            original,
            event,
            accounts,
            event.kind == GroupEventKind.edit ? 1 : 2,
          ),
        );
      }
    }
    final mask = _select(words);
    for (var i = 0; i < rows.length; i++) {
      if (mask & (1 << i) == 0) continue;
      final event = rows[i];
      bool later(GroupHistoryEvent? earlier) =>
          earlier == null || GroupHistoryEvent.compare(event, earlier) > 0;
      if (event.kind == GroupEventKind.reaction) {
        final key = keys[words[i] >> 8];
        if (later(_latest[key])) _latest[key] = event;
      } else if (event.kind == GroupEventKind.deletion) {
        if (later(_deletion)) _deletion = event;
      } else if (later(_edit)) {
        _edit = event;
      }
    }
  }

  GroupMessageProjection finish() {
    final reactions = <String, Set<String>>{};
    for (final entry in _latest.entries) {
      final event = entry.value;
      if (event.payload['active'] == true) {
        (reactions[entry.key.$3] ??= <String>{}).add(event.authorDeviceId);
      }
    }
    return GroupMessageProjection(
      original: original,
      reactions: {
        for (final entry in reactions.entries)
          entry.key: Set<String>.unmodifiable(entry.value),
      },
      body: _deletion != null
          ? ''
          : (_edit?.payload['body'] ?? original.payload['body']) as String,
      edit: _edit,
      deletion: _deletion,
    );
  }
}

const _sameAccount = 1 << 2;
const _sameDevice = 1 << 3;
const _sameSigner = 1 << 4;
const _memberAccount = 1 << 5;
const _laterSequence = 1 << 6;
const _laterClock = 1 << 7;
const _ownDevice = _sameDevice | _sameSigner | _laterSequence;

int _change(
  GroupHistoryEvent original,
  GroupHistoryEvent event,
  Set<String> accounts,
  int kind,
) =>
    kind |
    (event.authorAccountId == original.authorAccountId ? _sameAccount : 0) |
    (event.authorDeviceId == original.authorDeviceId ? _sameDevice : 0) |
    (event.signingPublicKeyBase64 == original.signingPublicKeyBase64
        ? _sameSigner
        : 0) |
    (accounts.contains(original.authorAccountId) ? _memberAccount : 0) |
    (event.sequence > original.sequence ? _laterSequence : 0) |
    (event.lamport > original.lamport ? _laterClock : 0);

typedef _Native = Int64 Function(Pointer<Uint32>, UintPtr);
typedef _Plan = int Function(Pointer<Uint32>, int);
final _native = _load();

_Plan? _load() {
  const symbol = 'conest_group_mutations_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final plan = library.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
    final words = calloc<Uint32>(4);
    try {
      words[0] = 0x83;
      words[1] = 0xa6;
      words[2] = 0x83;
      words[3] = 0x85;
      if (plan(words, 4) != 6) throw StateError('Invalid mutation projection.');
    } finally {
      calloc.free(words);
    }
    return plan;
  }
  return null;
}

int _select(List<int> words) {
  final plan = _native;
  if (plan != null) {
    final frame = calloc<Uint32>(words.length);
    try {
      frame.asTypedList(words.length).setAll(0, words);
      final mask = plan(frame, words.length);
      if (mask < 0 || mask >> words.length != 0) {
        throw StateError('Invalid group mutation page.');
      }
      return mask;
    } finally {
      calloc.free(frame);
    }
  }
  // Compatibility with binaries predating mutation projection. Only the
  // latest qualifying change can replace the prior winner in each slot.
  var mask = 0;
  final latest = <int, int>{};
  for (final (i, word) in words.indexed) {
    if (word & _laterClock == 0) continue;
    final kind = word & 3;
    if (kind != 3 &&
        (word & _sameAccount == 0 ||
            (word & _memberAccount == 0 && word & _ownDevice != _ownDevice))) {
      continue;
    }
    final slot = kind == 3 ? 3 + (word >> 8) : kind;
    final bit = 1 << i;
    mask = (mask & ~(latest[slot] ?? 0)) | bit;
    latest[slot] = bit;
  }
  return mask;
}

import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum OfferAction {
  retire,
  duplicate,
  confirm,
  inspect,
  invalid,
  freshId,
  senderId,
  prepare,
}

typedef _Native = Int32 Function(Uint16);
typedef _Call = int Function(int);
typedef _RowNative = Int32 Function(Int32, Int32, Int32, Int32, Uint8);
typedef _Row = int Function(int, int, int, int, int);
typedef _Calls = ({_Call project, _Row place});
final _native = _load();
bool get nativeConversationOfferAvailable => _native != null;

_Calls? _load() {
  const project = 'conest_conversation_offer_v1';
  const place = 'conest_conversation_offer_row_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(project) || !library.providesSymbol(place)) {
      return null;
    }
    final calls = (
      project: library.lookupFunction<_Native, _Call>(project, isLeaf: true),
      place: library.lookupFunction<_RowNative, _Row>(place, isLeaf: true),
    );
    if (calls.project(0) != 0 ||
        calls.project(3) != 1 ||
        calls.project(965) != 2 ||
        calls.project(1) != 3 ||
        calls.place(0, 0, 0, 0, 0) != 4 ||
        calls.place(0, 0, 1, 0, 2) != 5 ||
        calls.place(0, 0, 1, 0, 0) != 6 ||
        calls.project(2501) != 7 ||
        calls.project(4096) != -1 ||
        calls.place(0, 0, 1, 0, 4) != -1) {
      throw StateError('Attachment offer ABI mismatch.');
    }
    return calls;
  }
  return null;
}

OfferAction projectOffer({
  required bool current,
  required bool active,
  required bool held,
  required bool outbound,
  required bool deleted,
  required bool canceled,
  required bool recipient,
  required bool sender,
  required bool exact,
  required bool local,
  required bool delivered,
  required bool reserved,
}) {
  final calls = _native;
  if (calls != null) {
    return OfferAction.values[calls.project(
      (current ? 1 : 0) |
          (active ? 2 : 0) |
          (held ? 4 : 0) |
          (outbound ? 8 : 0) |
          (deleted ? 16 : 0) |
          (canceled ? 32 : 0) |
          (recipient ? 64 : 0) |
          (sender ? 128 : 0) |
          (exact ? 256 : 0) |
          (local ? 512 : 0) |
          (delivered ? 1024 : 0) |
          (reserved ? 2048 : 0),
    )];
  }
  // Compatibility with libraries predating direct offer admission.
  if (!current) return OfferAction.retire;
  final matches =
      held &&
      sender &&
      recipient &&
      exact &&
      !active &&
      !outbound &&
      !deleted &&
      !canceled;
  if (reserved) {
    return matches && !local && !delivered
        ? OfferAction.prepare
        : OfferAction.retire;
  }
  if (!held && !active) return OfferAction.inspect;
  return matches && (local || delivered)
      ? OfferAction.confirm
      : OfferAction.duplicate;
}

/// Omitted optional fields have length -1 and malformed fields use -2.
OfferAction placeOffer({
  required int caption,
  required int album,
  required int parent,
  required int poster,
  required bool deleted,
  required bool occupied,
}) {
  final calls = _native;
  if (calls != null) {
    int field(int value) => value < -1 || value > 0x7fffffff ? -2 : value;
    return OfferAction.values[calls.place(
      field(caption),
      field(album),
      field(parent),
      field(poster),
      (deleted ? 1 : 0) | (occupied ? 2 : 0),
    )];
  }
  if (caption < 0 ||
      caption > 4096 ||
      album < -1 ||
      album > 160 ||
      parent < -1 ||
      parent == 0 ||
      parent > 160 ||
      poster < -1 ||
      poster > 32768) {
    return OfferAction.invalid;
  }
  if (deleted) return OfferAction.retire;
  return occupied || parent == -1 ? OfferAction.freshId : OfferAction.senderId;
}

import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

enum AttachmentAdmission { invalid, requiresDirect, admit }

typedef _Select = int Function(int);
typedef _FourFields = int Function(int, int, int, int);
typedef _Offer = int Function(int, int, int, int, int);
typedef _Progress = int Function(int, int, int, int, int, int, int);

/// Deployed v2 route negotiation and descriptor geometry. The host retains
/// peer permissions, explicit fixture authorization and key validation.
abstract final class AttachmentPolicy {
  static const _mail = 128 << 10;
  static const _iroh = 1 << 20;
  static const _lan = 4 << 20;
  static const _dayUs = Duration.microsecondsPerDay;

  static final _native = _load();
  static bool get isNative => _native != null;
  static bool get nativeProgress => _native?.progress != null;
  static bool get nativeSources => _native?.sources != null;
  static bool get nativePiece => _native?.piece != null;

  static ({
    _Select block,
    _Select window,
    _Offer offer,
    _Progress? progress,
    _FourFields? sources,
    _FourFields? piece,
  })?
  _load() {
    const blockName = 'conest_transfer_block_bytes_v1';
    const windowName = 'conest_transfer_window_v1';
    const offerName = 'conest_transfer_offer_v1';
    const progressName = 'conest_transfer_progress_v1';
    const sourcesName = 'conest_transfer_sources_v1';
    const pieceName = 'conest_transfer_piece_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(blockName) ||
          !library.providesSymbol(windowName) ||
          !library.providesSymbol(offerName)) {
        return null;
      }
      final block = library.lookupFunction<Int64 Function(Int64), _Select>(
        blockName,
        isLeaf: true,
      );
      final window = library.lookupFunction<Int64 Function(Int64), _Select>(
        windowName,
        isLeaf: true,
      );
      final offer = library
          .lookupFunction<
            Int64 Function(Int64, Int64, Int64, Int64, Int64),
            _Offer
          >(offerName, isLeaf: true);
      if (block(0) != _mail ||
          block(1) != _lan ||
          block(96) != _iroh ||
          window(_mail) != 8 ||
          window(_iroh) != 6 ||
          window(_lan) != 4 ||
          offer(1, _mail, 1, 0, 0) != 2 ||
          offer(1, _mail, 1, -_dayUs - 1, 1) != 0 ||
          offer((30 << 20) + 1, _mail, 241, 0, 0) != 1 ||
          offer(1 << 32, _lan, 1024, 0, 0) != 0) {
        throw StateError('Attachment offer ABI mismatch');
      }
      _Progress? progress;
      if (library.providesSymbol(progressName)) {
        progress = library
            .lookupFunction<
              Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64),
              _Progress
            >(progressName, isLeaf: true);
        if (progress(_mail + 9, _mail, 2, 1, 9, 0, 0) != 9 ||
            progress(_mail + 9, _mail, 2, 1, -1, 1, 9) != 9 ||
            progress(_mail + 9, _mail, 2, 2, 9, 1, 9) != -1) {
          throw StateError('Attachment progress ABI mismatch');
        }
      }
      _FourFields? sources;
      if (library.providesSymbol(sourcesName)) {
        sources = library
            .lookupFunction<
              Int64 Function(Int64, Int64, Int64, Int64),
              _FourFields
            >(sourcesName, isLeaf: true);
        if (sources(3, 5, 6, 0) != 0 ||
            sources(3, 5, 7, 0) != 1 ||
            sources(0, 0, 0, 7) != 1 ||
            sources(0, 0, 0, 8) != -1) {
          throw StateError('Attachment source ABI mismatch');
        }
      }
      _FourFields? piece;
      if (library.providesSymbol(pieceName)) {
        piece = library
            .lookupFunction<
              Int64 Function(Int64, Int64, Int64, Int64),
              _FourFields
            >(pieceName, isLeaf: true);
        if (piece(_mail + 1, _mail, 2, 1) != 17 ||
            piece(_mail + 1, _mail, 2, 0) != _mail + 16 ||
            piece(_mail + 1, _mail, 1, 0) != 0 ||
            piece(_mail + 1, _mail, 2, 2) != 0) {
          throw StateError('Attachment piece ABI mismatch');
        }
      }
      return (
        block: block,
        window: window,
        offer: offer,
        progress: progress,
        sources: sources,
        piece: piece,
      );
    }
    return null;
  }

  static int retainedPieceBytes(int size, int block, int count, int index) {
    final piece = _native?.piece;
    if (piece != null) return piece(size, block, count, index);
    if (size <= 0 ||
        size > 30 << 20 ||
        block != _mail ||
        count != (size - 1) ~/ block + 1 ||
        index < 0 ||
        index >= count) {
      return 0;
    }
    return (index == count - 1 ? size - index * block : block) + 16;
  }

  static bool hasFileSource({
    required int registered,
    required int bulk,
    required int permitted,
    required bool running,
    required bool fresh,
    required bool lanAllowed,
  }) {
    if (registered < 0 || bulk < 0 || permitted < 0) return false;
    final sources = _native?.sources;
    if (sources == null) {
      return registered & bulk & permitted != 0 ||
          running && fresh && lanAllowed;
    }
    return sources(
          registered,
          bulk,
          permitted,
          (running ? 1 : 0) | (fresh ? 2 : 0) | (lanAllowed ? 4 : 0),
        ) ==
        1;
  }

  static int blockSize({
    required bool directOnly,
    required bool lan,
    required bool online,
    required bool binaryLan,
    required bool workingLan,
    required bool iroh,
    required bool smallIroh,
  }) {
    final native = _native;
    if (native != null) {
      final bytes = native.block(
        (directOnly ? 1 : 0) |
            (lan ? 2 : 0) |
            (online ? 4 : 0) |
            (binaryLan ? 8 : 0) |
            (workingLan ? 16 : 0) |
            (iroh ? 32 : 0) |
            (smallIroh ? 64 : 0),
      );
      if (bytes != _mail && bytes != _lan && bytes != _iroh) {
        throw StateError('Invalid attachment block size');
      }
      return bytes;
    }
    if (!directOnly && !iroh && !(lan && (!online || binaryLan))) return _mail;
    return iroh && smallIroh && !(lan && (workingLan || binaryLan))
        ? _iroh
        : _lan;
  }

  static int windowFor(int bytes) {
    final window = _native?.window(bytes);
    if (window != null && window > 0 && window <= 8) return window;
    return bytes >= _lan
        ? 4
        : bytes > _mail
        ? 6
        : 8;
  }

  /// Bytes covered by an authenticated progress frame, or null to leave
  /// the last good reading and stall timer untouched. A repeated full
  /// count is a valid heartbeat while the receiver verifies its file.
  static int? reportedBytes({
    required int bytes,
    required int block,
    required int count,
    required int received,
    required int? exact,
    required int previous,
    required int previousBytes,
  }) {
    if (exact != null && exact < 0) return null;
    final progress = _native?.progress;
    if (progress != null) {
      final result = progress(
        bytes,
        block,
        count,
        received,
        exact ?? -1,
        previous,
        previousBytes,
      );
      return result >= 0 && result <= bytes ? result : null;
    }
    if (bytes <= 0 ||
        block <= 0 ||
        block > _lan ||
        count < 1 ||
        count > 16384 ||
        (bytes - 1) ~/ block + 1 != count ||
        previous < 0 ||
        previous > received ||
        received > count) {
      return null;
    }
    final tail = bytes - (count - 1) * block;
    bool valid(int n, int size) =>
        (n < count && size == n * block) ||
        (n > 0 && size == (n - 1) * block + tail);
    if (!valid(previous, previousBytes)) return null;
    final result =
        exact ??
        (previous == received
            ? previousBytes
            : received == count
            ? bytes
            : received * block);
    return result >= previousBytes && valid(received, result) ? result : null;
  }

  static AttachmentAdmission admit({
    required int bytes,
    required int block,
    required int count,
    required int ageUs,
    required bool allowOld,
    required bool fixture,
  }) {
    const invalid = AttachmentAdmission.invalid;
    final native = _native;
    if (native != null) {
      final code = native.offer(
        bytes,
        block,
        count,
        ageUs,
        (allowOld ? 1 : 0) | (fixture ? 2 : 0),
      );
      if (code < 0 || code >= AttachmentAdmission.values.length) return invalid;
      return AttachmentAdmission.values[code];
    }
    if (ageUs < -_dayUs ||
        (!allowOld && ageUs > 30 * _dayUs) ||
        bytes <= 0 ||
        (bytes > 2 << 30 &&
            !(fixture &&
                block == _lan &&
                (bytes == 4000000000 || bytes == 1 << 32))) ||
        (block != _mail && block != _iroh && block != _lan) ||
        count != (bytes + block - 1) ~/ block) {
      return invalid;
    }
    return bytes > 30 << 20 && block == _mail
        ? AttachmentAdmission.requiresDirect
        : AttachmentAdmission.admit;
  }
}

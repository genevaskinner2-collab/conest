import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _ReserveNative =
    Int64 Function(Pointer<Uint64>, UintPtr, Uint32, Uint32);
typedef _ReserveDart = int Function(Pointer<Uint64>, int, int, int);
typedef GroupSchedulePeer = ({String id, double rate, Uint64List pieces});
typedef GroupSchedulePick = ({int piece, String peer});

/// One bounded call per dense reservation window. The pointer is borrowed
/// synchronously. Only ordinals, measured rates and range masks cross it.
abstract final class GroupScheduleCore {
  static const _words = 8;
  static const _stride = _words + 2;
  static const _maxPeers = 32;
  static final _native = _load();
  static bool get isNative => _native != null;

  // Very small windows are cheaper to scan directly. The signed manifest
  // has at most 512 pieces, and ordinary groups have at most 16 members.
  static bool supports(int count, int peers) =>
      count >= 16 &&
      count <= 512 &&
      peers >= 2 &&
      peers <= _maxPeers &&
      peers * count >= 128 &&
      isNative;

  static _ReserveDart? _load() {
    const symbol = 'conest_group_schedule_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_ReserveNative, _ReserveDart>(
        symbol,
        isLeaf: true,
      );
      final fixture = calloc<Uint64>(_words + _stride);
      try {
        fixture.cast<Double>()[_words] = 1;
        fixture[_words + 2] = 3;
        if (call(fixture, _words + _stride, 2, 2) !=
            (0x4000 | (0x4001 << 15))) {
          throw StateError('Group scheduler ABI mismatch.');
        }
      } finally {
        calloc.free(fixture);
      }
      return call;
    }
    return null;
  }

  static Uint64List mask(Iterable<int> pieces) {
    final words = Uint64List(_words);
    for (final piece in pieces) {
      words[piece >> 6] |= 1 << (piece & 63);
    }
    return words;
  }

  /// Input providers are local to this reservation and can be reordered.
  /// Dart device-id order supplies the exact tie break on all platforms.
  static List<GroupSchedulePick> reserve({
    required int count,
    required int slots,
    required List<GroupSchedulePeer> providers,
    required Set<int> durable,
    required Iterable<(String, int)> active,
    required Iterable<(String, int)> blocked,
  }) {
    final native = _native;
    if (native == null ||
        !supports(count, providers.length) ||
        slots < 1 ||
        slots > 4) {
      throw StateError('Unsupported group reservation window.');
    }
    providers.sort((a, b) => a.id.compareTo(b.id));
    final length = _words + _stride * providers.length;
    final input = calloc<Uint64>(length);
    try {
      final words = input.asTypedList(length);
      final rates = input.cast<Double>();
      final offsets = <String, int>{};
      for (final (i, provider) in providers.indexed) {
        final offset = _words + i * _stride;
        offsets[provider.id] = offset;
        rates[offset] = provider.rate;
        words.setRange(offset + 2, offset + _stride, provider.pieces);
      }
      for (final piece in durable) {
        words[piece >> 6] |= 1 << (piece & 63);
      }
      for (final (id, piece) in active) {
        words[piece >> 6] |= 1 << (piece & 63);
        words[offsets[id]! + 1]++;
      }
      for (final (id, piece) in blocked) {
        final offset = offsets[id];
        if (offset != null) {
          words[offset + 2 + (piece >> 6)] &= ~(1 << (piece & 63));
        }
      }
      var bits = native(input, length, count, slots);
      if (bits < 0 || bits >> (15 * slots) != 0) {
        throw StateError('Invalid native reservation window.');
      }
      final result = <GroupSchedulePick>[];
      while (bits != 0) {
        final piece = bits & 511;
        final peer = (bits >> 9) & 31;
        final bit = 1 << (piece & 63);
        final word = piece >> 6;
        if (bits & 0x4000 == 0 ||
            piece >= count ||
            peer >= providers.length ||
            words[word] & bit != 0 ||
            words[_words + peer * _stride + 2 + word] & bit == 0) {
          throw StateError('Invalid native group range.');
        }
        words[word] |= bit;
        result.add((piece: piece, peer: providers[peer].id));
        bits >>= 15;
      }
      return result;
    } finally {
      calloc.free(input);
    }
  }
}

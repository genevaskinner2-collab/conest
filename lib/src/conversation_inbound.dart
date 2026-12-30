import 'dart:convert';
import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum EnvelopePlan { drop, lobby, link, exchange, pair, session }

typedef _Native = Uint8 Function(Int64, Int64, Uint32);
typedef _Plan = int Function(int, int, int);
final _plan = _load();
bool get nativeConversationInboundAvailable => _plan != null;

_Plan? _load() {
  const name = 'conest_conversation_inbound_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final result = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (result(1, 0, 1) != 1 ||
        result(1, 0, 2 | 8 | 16 | 512) != 2 ||
        result(1, 0, 4 | 8 | 512) != 3 ||
        result(2, 0, 8 | 32 | 1024 | 2048 | 4096) != 4 ||
        result(3, 0, 8 | 64 | 128 | 256 | 2048) != 5 ||
        result(1, 0, 2 | 8 | 512) != 0 ||
        result(1, -Duration.microsecondsPerDay - 1, 1) != 0) {
      throw StateError('Envelope validation ABI mismatch.');
    }
    return result;
  }
  return null;
}

EnvelopePlan inboundPlan({
  required int protocol,
  required int ageMicros,
  required String kind,
  required bool addressed,
  required bool linkOpen,
  required bool pairKind,
  required bool sessionKind,
  required bool sessionReady,
  required int? sessionType,
  required bool payload,
  required bool nonce,
  required bool encrypted,
  required bool mac,
}) {
  final typed = sessionType == 0 || sessionType == 1;
  final native = _plan;
  if (native != null) {
    final flags = switch (kind) {
      'lan_lobby_message' => 1,
      'account_link' => 2,
      'contact_exchange' => 4,
      _ => 0,
    };
    final index = native(
      protocol,
      ageMicros,
      flags |
          (addressed ? 8 : 0) |
          (linkOpen ? 16 : 0) |
          (pairKind ? 32 : 0) |
          (sessionKind ? 64 : 0) |
          (sessionReady ? 128 : 0) |
          (typed ? 256 : 0) |
          (payload ? 512 : 0) |
          (nonce ? 1024 : 0) |
          (encrypted ? 2048 : 0) |
          (mac ? 4096 : 0),
    );
    return EnvelopePlan.values[index];
  }
  if (ageMicros < -Duration.microsecondsPerDay ||
      ageMicros > 30 * Duration.microsecondsPerDay) {
    return EnvelopePlan.drop;
  }
  if (kind == 'lan_lobby_message') {
    return protocol == 1 ? EnvelopePlan.lobby : EnvelopePlan.drop;
  }
  if (!addressed) return EnvelopePlan.drop;
  if (protocol == 1 && payload) {
    if (kind == 'account_link' && linkOpen) return EnvelopePlan.link;
    if (kind == 'contact_exchange') return EnvelopePlan.exchange;
  }
  if (!payload && encrypted) {
    if (protocol == 2 && pairKind && nonce && mac) return EnvelopePlan.pair;
    if (protocol == 3 &&
        sessionKind &&
        sessionReady &&
        typed &&
        !nonce &&
        !mac) {
      return EnvelopePlan.session;
    }
  }
  return EnvelopePlan.drop;
}

final _nonAlphabet = RegExp(r'[^A-Za-z0-9+/_-]');

/// The SDK accepts standard and URL alphabets, plus percent-encoded padding.
/// Validate complete interior quartets without retaining decoded bytes. The
/// SDK still checks padding, partial groups and unused bits in the last one
/// or two quartets. A padded quartet can take eight input units with %3D.
int inboundBase64Bytes(String value, int limit) {
  final length = value.length;
  if (limit < 0 || length > ((limit + 2) ~/ 3) * 4 + 4) return -1;
  final tail = length > 64 ? (length - 5) & ~3 : 0;
  if (tail > 0) {
    final special = _nonAlphabet.firstMatch(value);
    if (special != null && special.start < tail) return -1;
  }
  try {
    final bytes = (tail ~/ 4) * 3 + base64.decoder.convert(value, tail).length;
    return bytes <= limit ? bytes : -1;
  } on FormatException {
    return -1;
  }
}

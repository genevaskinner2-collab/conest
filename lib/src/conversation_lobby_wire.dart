import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

const lobbyPayloadLimit = 96 * 1024;

enum LobbyPhase { prepare, send, inspect, publish }

typedef _EncodeNative =
    UintPtr Function(Pointer<Uint16>, UintPtr, Pointer<Uint8>, UintPtr);
typedef _Encode = int Function(Pointer<Uint16>, int, Pointer<Uint8>, int);
typedef _AcceptNative = Int32 Function(Uint8, Uint8, UintPtr);
typedef _Accept = int Function(int, int, int);
typedef _Lobby = ({_Encode encode, _Accept accept});
final _native = _load();

bool get nativeLobbyAvailable => _native != null;

_Lobby? _load() {
  const encode = 'conest_lobby_json_v1';
  const accept = 'conest_lobby_accept_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(encode) || !library.providesSymbol(accept)) {
      return null;
    }
    final api = (
      encode: library.lookupFunction<_EncodeNative, _Encode>(encode),
      accept: library.lookupFunction<_AcceptNative, _Accept>(
        accept,
        isLeaf: true,
      ),
    );
    const fields = ['m', 'a', 'd', '', 't', 'hello\n🪁\ud800', 'k', 's'];
    final sample = _write(api.encode, fields);
    if (sample == null ||
        utf8.decode(sample) != utf8.decode(_portable(fields)) ||
        api.accept(0, 3, 0) != 1 ||
        api.accept(1, 3, 5) != 0 ||
        api.accept(2, 31, lobbyPayloadLimit) != 1 ||
        api.accept(3, 31, 5) != 0 ||
        api.accept(3, 63, 5) != 1 ||
        api.accept(3, 63, lobbyPayloadLimit + 1) != 0 ||
        api.accept(4, 0, 0) != -1) {
      throw StateError('LAN lobby ABI mismatch.');
    }
    return api;
  }
  return null;
}

bool lobbyAccept(
  LobbyPhase phase, {
  required bool current,
  required bool enabled,
  required int bytes,
  bool local = false,
  bool fresh = false,
  bool matched = false,
  bool verified = false,
}) {
  if (bytes < 0 || bytes > 0x7fffffff) return false;
  final api = _native;
  if (api != null) {
    final bits =
        (current ? 1 : 0) |
        (enabled ? 2 : 0) |
        (local ? 4 : 0) |
        (fresh ? 8 : 0) |
        (matched ? 16 : 0) |
        (verified ? 32 : 0);
    return api.accept(phase.index, bits, bytes) == 1;
  }
  if (!current || !enabled || bytes > lobbyPayloadLimit) return false;
  if (phase == LobbyPhase.prepare) return true;
  if (!local || bytes == 0) return false;
  if (phase == LobbyPhase.send) return true;
  return fresh && matched && (phase == LobbyPhase.inspect || verified);
}

Uint8List _portable(List<String> fields) => utf8.encode(
  jsonEncode({
    'version': 1,
    'messageId': fields[0],
    'senderAccountId': fields[1],
    'senderDeviceId': fields[2],
    'senderDisplayName': fields[3],
    'createdAt': fields[4],
    'body': fields[5],
    'publicKeyBase64': fields[6],
    if (fields.length == 8) 'signatureBase64': fields[7],
  }),
);

Uint8List? _write(_Encode? native, List<String> fields) {
  var count = fields.length * 2;
  for (var i = 0; i < fields.length; i++) {
    final n = fields[i].length;
    if ((i != 3 && n == 0) || (i < 3 && n > 160)) return null;
    count += n;
    if (count > lobbyPayloadLimit) return null;
  }
  if (native == null) {
    final bytes = _portable(fields);
    return bytes.length <= lobbyPayloadLimit ? bytes : null;
  }
  final capacity = (256 + 6 * count).clamp(1, lobbyPayloadLimit);
  final input = calloc<Uint16>(count + capacity ~/ 2);
  final output = (input + count).cast<Uint8>();
  final units = input.asTypedList(count);
  try {
    var at = 0;
    for (final field in fields) {
      final n = field.length;
      units[at++] = n & 0xffff;
      units[at++] = n >> 16;
      units.setRange(at, at + n, field.codeUnits);
      at += n;
    }
    final used = native(input, count, output, capacity);
    if (used == 0 || used > capacity) return null;
    return Uint8List.fromList(output.asTypedList(used));
  } finally {
    calloc.free(input);
  }
}

/// The signed input and the complete v1 object share one ordered layout.
/// No signing secret crosses this interface.
Uint8List? lobbyJson({
  required String id,
  required String account,
  required String device,
  required String displayName,
  required DateTime created,
  required String body,
  required String publicKey,
  String? signature,
}) => _write(_native?.encode, [
  id,
  account,
  device,
  displayName,
  created.toUtc().toIso8601String(),
  body,
  publicKey,
  ?signature,
]);

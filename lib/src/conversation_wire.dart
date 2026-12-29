import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native =
    Int64 Function(Pointer<Uint16>, UintPtr, Pointer<Uint8>, UintPtr);
typedef _Encode = int Function(Pointer<Uint16>, int, Pointer<Uint8>, int);

const _maxInput = 32768;
const _maxOutput = 256 * 1024;
final _encoder = _load();

bool get nativeConversationJson => _encoder != null;

_Encode? _load() {
  const name = 'conest_conversation_json_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Encode>(name);
    const sample = 'text\n🚦\ud800"';
    final expected = jsonEncode({
      'id': 'id',
      'conversationId': 'c',
      'senderDeviceId': 'a',
      'recipientDeviceId': 'b',
      'body': sample,
      'outbound': true,
      'state': 'read',
      'createdAt': 'at',
      'senderDisplayName': null,
      'untrusted': false,
      'editedAt': null,
      'replyToMessageId': null,
      'replySnippet': null,
      'replySenderDeviceId': null,
      'replySenderDisplayName': null,
      'recipientStates': {},
    });
    final matched = _write(
      call,
      [
        17,
        'id',
        'c',
        'a',
        'b',
        sample,
        'read',
        'at',
        null,
        null,
        'private',
        ...List<String?>.filled(14, null),
        0,
        0,
        0,
      ],
      (bytes, quoted) =>
          utf8.decode(bytes) == expected &&
          quoted == utf8.encode(jsonEncode(expected)).length,
    );
    if (matched != true) throw StateError('Message JSON ABI mismatch.');
    return call;
  }
  return null;
}

/// Consume the borrowed UTF-8 bytes synchronously. Fields are strings,
/// nulls, or unsigned counts. Oversized records stay on the original codec.
T? writeConversationJson<T>(
  List<Object?> fields,
  T Function(Uint8List bytes, int quoted) consume,
) {
  final call = _encoder;
  if (call == null) return null;
  return _write(call, fields, consume);
}

T? _write<T>(
  _Encode call,
  List<Object?> fields,
  T Function(Uint8List bytes, int quoted) consume,
) {
  var count = fields.length;
  for (final value in fields) {
    if (value is String) {
      count += value.length;
    } else if (value != null &&
        (value is! int || value < 0 || value >= 65535)) {
      return null;
    }
    if (count > _maxInput) return null;
  }
  if (count == 0) return null;
  final capacity = (1024 + 8 * count).clamp(1, _maxOutput);
  final input = calloc<Uint16>(count + capacity ~/ 2);
  final output = (input + count).cast<Uint8>();
  final units = input.asTypedList(count);
  var used = capacity;
  try {
    var at = 0;
    for (final value in fields) {
      if (value is String) {
        units[at++] = value.length;
        if (value.length < 48) {
          for (var i = 0; i < value.length; i++) {
            units[at++] = value.codeUnitAt(i);
          }
        } else {
          units.setRange(at, at + value.length, value.codeUnits);
          at += value.length;
        }
      } else {
        units[at++] = value == null ? 65535 : value as int;
      }
    }
    final result = call(input, count, output, capacity);
    if (result == 0) return null;
    final length = result & 0xffffffff;
    final quoted = result >> 32;
    if (length < 2 ||
        length > capacity ||
        quoted < length + 2 ||
        quoted > 2 * length + 2) {
      throw StateError('Invalid native message JSON size.');
    }
    used = length;
    return consume(output.asTypedList(length), quoted);
  } finally {
    units.fillRange(0, count, 0);
    output.asTypedList(used).fillRange(0, used, 0);
    calloc.free(input);
  }
}

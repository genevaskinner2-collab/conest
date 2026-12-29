import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../native_library.dart';

export '../conversation_cache_plan.dart'
    show CacheRetention, cacheRetention, CacheStartup, cacheStartup;

typedef _ProbeNative =
    Int32 Function(
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint8>,
      Pointer<Int64>,
      Uint32,
      Pointer<Uint8>,
    );
typedef _Probe =
    int Function(
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      Pointer<Int64>,
      int,
      Pointer<Uint8>,
    );

/// Untrusted lengths from messages, indexed by locally derived cache keys.
/// Neither the vault nor the controller is sent to the worker.
abstract final class CacheInventory {
  static const limit = 512;
  static const _width = 64;
  static final _native = _bind();
  static bool get isNative => _native != null;

  static _Probe? _bind() {
    const symbol = 'conest_cache_inventory_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_ProbeNative, _Probe>(symbol);
      if (call(nullptr, 0, nullptr, nullptr, 0, nullptr) != -1) {
        throw StateError('Cache inventory ABI mismatch');
      }
      return call;
    }
    return null;
  }

  static Future<Uint8List> check(String root, List<(String, int)> refs) {
    if (refs.length > limit) throw RangeError.range(refs.length, 0, limit);
    if (refs.isEmpty) return Future.value(Uint8List(0));
    return Isolate.run(() => _check(root, refs), debugName: 'cache-inventory');
  }

  static final _key = RegExp(r'^[a-f0-9]{64}$');

  static Uint8List _check(String root, List<(String, int)> refs) {
    final n = refs.length;
    final out = Uint8List(n);
    final dir = utf8.encode(root);
    if (dir.isEmpty ||
        dir.length > 32768 ||
        root.contains('\x00') ||
        utf8.decode(dir) != root) {
      return out;
    }
    final probe = _native;
    if (probe == null) throw StateError('Cache inventory unavailable');
    return using((arena) {
      final directory = arena<Uint8>(dir.length);
      directory.asTypedList(dir.length).setAll(0, dir);
      final keys = arena<Uint8>(n * _width);
      final bytes = keys.asTypedList(n * _width);
      final sizes = arena<Int64>(n);
      final result = arena<Uint8>(n);
      for (var i = 0; i < n; i++) {
        final (key, size) = refs[i];
        if (key.length != _width || !_key.hasMatch(key)) {
          bytes.fillRange(i * _width, (i + 1) * _width, 0);
          sizes[i] = -1;
          continue;
        }
        bytes.setAll(i * _width, key.codeUnits);
        sizes[i] = size;
      }
      if (probe(directory, dir.length, keys, sizes, n, result) != 0) {
        throw StateError('Cache inventory rejected batch');
      }
      out.setAll(0, result.asTypedList(n));
      return out;
    });
  }
}

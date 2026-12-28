import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'storage.dart' show deleteDirectoryWithRetries;

/// A generated lab source shared by the direct and group sends of one size.
/// A step timeout stops waiting for a send, but the send may still be copying
/// its source into the private spool. Its last reader owns cleanup then.
class DebugLabPayload {
  DebugLabPayload._(this._file);

  final File _file;
  int _readers = 0;
  bool _closed = false;

  static Future<T> stage<T>(
    int size,
    Future<T> Function(DebugLabPayload) use, {
    Random? random,
  }) async {
    if (size <= 0) throw ArgumentError.value(size, 'size');
    final folder = await Directory.systemTemp.createTemp('conest-lab-');
    final name = random == null ? 'lab-cancel.bin' : 'lab-$size.bin';
    final source = DebugLabPayload._(File('${folder.path}/$name'));
    try {
      final sink = await source._file.open(mode: FileMode.write);
      try {
        final bytes = Uint8List(min(size, 1024 * 1024));
        for (var remaining = size; remaining > 0; remaining -= bytes.length) {
          final count = min(bytes.length, remaining);
          if (random != null) {
            for (var i = 0; i < count; i++) {
              bytes[i] = random.nextInt(256);
            }
          }
          await sink.writeFrom(bytes, 0, count);
        }
      } finally {
        await sink.close();
      }
      return await use(source);
    } finally {
      source._closed = true;
      if (source._readers == 0) await deleteDirectoryWithRetries(folder);
    }
  }

  Future<T> read<T>(Future<T> Function(File) consume) async {
    if (_closed) throw StateError('The lab source has been retired.');
    _readers++;
    try {
      return await consume(_file);
    } finally {
      _readers--;
      if (_closed && _readers == 0) {
        await deleteDirectoryWithRetries(_file.parent);
      }
    }
  }
}

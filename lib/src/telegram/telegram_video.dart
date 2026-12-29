import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'telegram_download.dart';
import 'telegram_native.dart';
import 'telegram_photo.dart';

typedef _Native = Int64 Function(Pointer<Uint8>, Size);
typedef _Inspect = int Function(Pointer<Uint8>, int);
typedef _Geometry = ({int seconds, int width, int height});

/// TDLib needs whole seconds and displayed geometry. Read only the local
/// file's container headers. Never initialize a decoder to submit a video.
final class TelegramVideo {
  const TelegramVideo._(this._geometry, this.streamable, this._path);
  final String _path;
  bool matches(String source) => source == _path;

  final _Geometry _geometry;
  int get seconds => _geometry.seconds;
  int get width => _geometry.width;
  int get height => _geometry.height;
  final bool streamable;

  static const _maxMovieBytes = 4 * 1024 * 1024;
  static final _inspect = _load();
  static bool get native => _inspect != null;

  static _Inspect? _load() {
    const symbol = 'conest_telegram_video_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Inspect>(symbol, isLeaf: true);
  }

  /// Reuse the bounded container inspection for the local player. The
  /// original TDLib path must still identify the same file after inspection.
  static Future<String?> download(
    String root,
    String path,
    bool Function() current,
  ) async {
    if (!current()) return null;
    final local = await TelegramDownload.localPath(root, path);
    if (local == null || !current()) return null;
    try {
      await inspect(local);
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
    if (!current() || await TelegramDownload.localPath(root, path) != local) {
      return null;
    }
    return current() ? local : null;
  }

  /// Accept an unfragmented MP4 with one enabled video track. Other
  /// containers can still be sent as ordinary documents.
  static Future<TelegramVideo> inspect(String path) async {
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException();
    }
    final file = await File(path).open();
    try {
      final length = await file.length();
      Future<Uint8List> read(int count) async {
        final bytes = await file.read(count);
        if (bytes.length != count) throw const FormatException();
        return bytes;
      }

      var count = 0;
      var offset = 0;
      var media = false;
      var brand = false;
      TelegramVideo? video;
      while (offset < length) {
        final remaining = length - offset;
        if (++count > 256 || remaining < 8) throw const FormatException();
        await file.setPosition(offset);
        final header = await read(8);
        final tag = latin1.decode(Uint8List.sublistView(header, 4, 8));
        var size = ByteData.sublistView(header).getUint32(0);
        var prefix = 8;
        if (size == 1) {
          size = ByteData.sublistView(await read(8)).getUint64(0);
          prefix = 16;
        } else if (size == 0) {
          size = remaining;
        }
        if (size < prefix || size > remaining) throw const FormatException();
        final bytes = size - prefix;
        switch (tag) {
          case 'ftyp':
            if (brand ||
                bytes < 8 ||
                bytes % 4 != 0 ||
                !const {
                  'isom',
                  'iso2',
                  'iso3',
                  'iso4',
                  'iso5',
                  'iso6',
                  'mp41',
                  'mp42',
                  'M4V ',
                  'avc1',
                }.contains(latin1.decode(await read(4)))) {
              throw const FormatException();
            }
            brand = true;
          case 'moof':
            throw const FormatException();
          case 'mdat':
            media |= bytes > 0;
          case 'moov':
            if (video != null || bytes == 0 || bytes > _maxMovieBytes) {
              throw const FormatException();
            }
            video = TelegramVideo._(_movie(await read(bytes)), !media, path);
        }
        offset += size;
      }
      if (!brand || !media || video == null || await file.length() != length) {
        throw const FormatException();
      }
      return video;
    } finally {
      await file.close();
    }
  }

  static _Geometry _movie(Uint8List bytes) {
    final inspect = _inspect;
    if (inspect == null) {
      return _LegacyMovie().read(ByteData.sublistView(bytes));
    }
    return using((arena) {
      final input = arena<Uint8>(bytes.length);
      input.asTypedList(bytes.length).setAll(0, bytes);
      final result = inspect(input, bytes.length);
      if (result <= 0) throw const FormatException();
      return (
        seconds: result >> 32,
        width: (result >> 16) & 0xffff,
        height: result & 0xffff,
      );
    });
  }
}

/// Compatibility reader for installations predating the Rust video symbol.
final class _LegacyMovie {
  int _remaining = 2048;

  Iterable<(String, ByteData)> _boxes(ByteData data) sync* {
    var at = 0;
    while (at < data.lengthInBytes) {
      final remaining = data.lengthInBytes - at;
      if (--_remaining < 0 || remaining < 8) throw const FormatException();
      final tag = latin1.decode(Uint8List.sublistView(data, at + 4, at + 8));
      var size = data.getUint32(at);
      var prefix = 8;
      if (size == 1) {
        if (remaining < 16) throw const FormatException();
        size = data.getUint64(at + 8);
        prefix = 16;
      } else if (size == 0) {
        size = remaining;
      }
      if (size < prefix || size > remaining) throw const FormatException();
      yield (tag, ByteData.sublistView(data, at + prefix, at + size));
      at += size;
    }
  }

  _Geometry read(ByteData data) {
    int? seconds;
    (int, int)? size;
    for (final (kind, body) in _boxes(data)) {
      if (kind == 'mvex') throw const FormatException();
      if (kind == 'mvhd') {
        if (seconds != null || body.lengthInBytes < 100) {
          throw const FormatException();
        }
        final version = body.getUint8(0);
        if (version > 1 || (version == 1 && body.lengthInBytes < 112)) {
          throw const FormatException();
        }
        final scale = body.getUint32(version == 0 ? 12 : 20);
        final ticks = version == 0 ? body.getUint32(16) : body.getUint64(24);
        if (scale == 0 || ticks <= 0 || (version == 0 && ticks == 0xffffffff)) {
          throw const FormatException();
        }
        seconds = (ticks - 1) ~/ scale + 1;
        if (seconds > 0x7fffffff) throw const FormatException();
      }
      if (kind == 'trak') {
        final track = _track(body);
        if (track == null) continue;
        if (size != null) throw const FormatException();
        size = track;
      }
    }
    if (seconds == null || size == null) throw const FormatException();
    return (seconds: seconds, width: size.$1, height: size.$2);
  }

  (int, int)? _track(ByteData track) {
    ByteData? header;
    int? handler;
    for (final (kind, body) in _boxes(track)) {
      if (kind == 'tkhd') {
        if (header != null) throw const FormatException();
        header = body;
      }
      if (kind == 'mdia') {
        if (handler != null) throw const FormatException();
        for (final (tag, entry) in _boxes(body)) {
          if (tag != 'hdlr') continue;
          if (handler != null || entry.lengthInBytes < 12) {
            throw const FormatException();
          }
          handler = entry.getUint32(8);
        }
        if (handler == null) throw const FormatException();
      }
    }
    if (header == null || handler == null) throw const FormatException();
    if (handler != 0x76696465) return null; // vide
    if (header.lengthInBytes < 4) throw const FormatException();
    if (header.getUint8(3) & 1 == 0) return null;
    final at = switch (header.getUint8(0)) {
      0 => 40,
      1 => 52,
      _ => throw const FormatException(),
    };
    if (header.lengthInBytes < at + 44 ||
        header.getUint32(at + 8) != 0 ||
        header.getUint32(at + 20) != 0 ||
        header.getUint32(at + 32) != 1 << 30) {
      throw const FormatException();
    }
    final width = header.getUint32(at + 36);
    final height = header.getUint32(at + 40);
    final w = width >> 16, h = height >> 16;
    if ((width | height) & 0xffff != 0 || !TelegramPhoto.dimensions(w, h)) {
      throw const FormatException();
    }
    return switch ((
      header.getInt32(at),
      header.getInt32(at + 4),
      header.getInt32(at + 12),
      header.getInt32(at + 16),
    )) {
      (65536, 0, 0, 65536) || (-65536, 0, 0, -65536) => (w, h),
      (0, 65536, -65536, 0) || (0, -65536, 65536, 0) => (h, w),
      _ => throw const FormatException(),
    };
  }
}

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'telegram_native.dart';

typedef _Native = Int32 Function(Pointer<Int64>, Size);
typedef _Select = int Function(Pointer<Int64>, int);
typedef TelegramPhotoVariant = (int, int, int, int);

/// Eligibility for TDLib photo variants. Size, width and height in a TDLib
/// update are hints. Check the actual file and descriptor before decoding.
abstract final class TelegramPhoto {
  static const variants = 16;
  static const bytes = 20 * 1024 * 1024;
  static const _edge = 16384;
  static const _pixels = 40000000;
  static final _native = _load();
  static bool get native => _native != null;

  static _Select? _load() {
    const symbol = 'conest_telegram_photo_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Select>(symbol, isLeaf: true);
  }

  static bool dimensions(int width, int height) =>
      width > 0 &&
      width <= _edge &&
      height > 0 &&
      height <= _edge &&
      width * height <= _pixels;

  static int? select(List<TelegramPhotoVariant> rows) {
    final n = rows.length;
    if (n == 0 || n > variants) return null;
    final choose = _native;
    if (choose != null) {
      return using((arena) {
        final input = arena<Int64>(4 * n);
        for (var i = 0; i < n; i++) {
          final (id, size, width, height) = rows[i];
          input[i * 4] = id;
          input[i * 4 + 1] = size;
          input[i * 4 + 2] = width;
          input[i * 4 + 3] = height;
        }
        final at = choose(input, n);
        return at >= 0 && at < n ? at : null;
      });
    }
    int? best;
    var area = -1;
    var largest = 0;
    for (var i = 0; i < n; i++) {
      final (id, size, width, height) = rows[i];
      if (id <= 0 ||
          id > 0x7fffffff ||
          size < 0 ||
          size > bytes ||
          !((width == 0 && height == 0) || dimensions(width, height))) {
        continue;
      }
      final pixels = width * height;
      if (pixels > area || pixels == area && size >= largest) {
        area = pixels;
        largest = size;
        best = i;
      }
    }
    return best;
  }

  /// Accept only a regular TDLib download inside this login's files root.
  /// A sender's filename is never the source of a local path.
  static Future<String?> localPath(String root, String path) async {
    if (!p.isAbsolute(root) ||
        !p.isAbsolute(path) ||
        !p.isWithin(p.normalize(root), p.normalize(path))) {
      return null;
    }
    try {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final directory = await Directory(root).resolveSymbolicLinks();
      final resolved = await File(path).resolveSymbolicLinks();
      if (!p.isWithin(directory, resolved)) return null;
      final info = await File(resolved).stat();
      return info.type == FileSystemEntityType.file &&
              info.size > 0 &&
              info.size <= bytes
          ? resolved
          : null;
    } on FileSystemException {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}

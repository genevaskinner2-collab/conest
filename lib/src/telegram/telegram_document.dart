import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:disk_space_2/disk_space_2.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'telegram_download.dart';
import 'telegram_native.dart';

typedef _Native =
    Uint8 Function(Pointer<Uint8>, Size, Int64, Int64, Int64, Int64);
typedef _Allow = int Function(Pointer<Uint8>, int, int, int, int, int);
typedef _SuffixNative = Uint8 Function(Pointer<Uint8>, Size);
typedef _Suffix = int Function(Pointer<Uint8>, int);

/// An Android viewer needs a temporary content URI. Keep the provider
/// separate from every TDLib account, and the sender's name out of paths.
abstract final class TelegramDocument {
  static bool _copying = false;
  static final _allow = _load();
  static bool get native => _allow != null;
  static _Allow? _load() {
    const symbol = 'conest_telegram_document_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Allow>(symbol, isLeaf: true);
  }

  static final _suffix = _loadSuffix();
  static bool get nativeSuffix => _suffix != null;

  static _Suffix? _loadSuffix() {
    const symbol = 'conest_telegram_view_suffix_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_SuffixNative, _Suffix>(symbol, isLeaf: true);
  }

  /// A desktop viewer receives the original path. Inspect its actual suffix
  /// instead of trusting an unrelated file name displayed in a message.
  static Future<Uri?> desktopUri(
    String root,
    String path,
    int expectedSize, {
    String? expectedName,
  }) async {
    if (expectedSize < 0) return null;
    final local = await TelegramDownload.localPath(root, path);
    if (local == null || p.basename(local).contains(':')) return null;
    if (!supportedName(local) ||
        expectedName != null &&
            (!supportedName(expectedName) ||
                p.extension(local).toLowerCase() !=
                    p.extension(expectedName).toLowerCase())) {
      return null;
    }
    try {
      if (expectedSize != 0 && await File(local).length() != expectedSize) {
        return null;
      }
    } on FileSystemException {
      return null;
    }
    return Uri.file(local);
  }

  static final _unsafeName = RegExp(
    r'[\/:\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]',
  );

  /// A sender's name is displayed in a handoff confirmation. Never show
  /// path separators or directional overrides as part of a trusted label.
  static bool historyName(String name) =>
      !name.contains('\\') &&
      !_unsafeName.hasMatch(name) &&
      name == name.trim() &&
      supportedName(name);

  /// The name and the desktop's actual path must each identify a supported type.
  static bool supportedName(String name) {
    final ext = p.extension(name);
    if (ext.length < 3 || ext.length > 5 || ext.codeUnits.any((c) => c > 127)) {
      return false;
    }
    final suffix = ext.substring(1).toLowerCase();
    final decide = _suffix;
    return decide == null
        ? _legacyViewSuffix(suffix)
        : using((arena) {
            final input = arena<Uint8>(suffix.length);
            input.asTypedList(suffix.length).setAll(0, suffix.codeUnits);
            return decide(input, suffix.length) == 1;
          });
  }

  static bool allow(
    String suffix,
    int bytes,
    int occupied,
    int count,
    int free,
  ) {
    if (suffix.length < 2 ||
        suffix.length > 4 ||
        suffix.codeUnits.any((c) => c > 127)) {
      return false;
    }
    final decide = _allow;
    if (decide != null) {
      return using((arena) {
        final input = arena<Uint8>(suffix.length);
        input.asTypedList(suffix.length).setAll(0, suffix.codeUnits);
        return decide(input, suffix.length, bytes, occupied, count, free) == 1;
      });
    }
    const cap = 512 << 20;
    return count >= 0 &&
        count < 8 &&
        bytes > 0 &&
        bytes <= cap &&
        occupied >= 0 &&
        occupied <= cap - bytes &&
        free >= bytes + (128 << 20) &&
        _legacyViewSuffix(suffix);
  }

  static bool _legacyViewSuffix(String suffix) {
    return const {
      'pdf',
      'txt',
      'csv',
      'rtf',
      'doc',
      'docx',
      'odt',
      'xls',
      'xlsx',
      'ods',
      'ppt',
      'pptx',
      'odp',
      'epub',
      'jpg',
      'jpeg',
      'png',
      'webp',
      'gif',
      'mp3',
      'wav',
      'ogg',
      'opus',
      'm4a',
      'flac',
      'mp4',
      'webm',
      'mov',
      'mkv',
      'zip',
      '7z',
    }.contains(suffix);
  }

  static Future<int> _free(String directory) async {
    final mib = await DiskSpace.getFreeDiskSpaceForPath(directory);
    if (mib == null || !mib.isFinite || mib <= 0) return 0;
    return (mib * 1048576).floor();
  }

  static Future<bool> open({
    required String root,
    required String path,
    required String name,
    required int expectedSize,
    required bool Function() current,
    required Future<void> Function(String token, int bytes) grant,
    Future<Directory> Function() cache = getTemporaryDirectory,
    Future<int> Function(String directory) freeBytes = _free,
  }) async {
    if (_copying || !current() || expectedSize < 0) return false;
    _copying = true;
    File? owned;
    try {
      final local = await TelegramDownload.localPath(root, path);
      if (local == null || !current()) return false;
      final source = File(local);
      final before = await source.stat();
      final bytes = before.size;
      if (expectedSize != 0 && expectedSize != bytes) return false;
      final extension = p.extension(name.isEmpty ? local : name);
      if (extension.length < 3 || extension.length > 5) return false;
      final suffix = extension.substring(1).toLowerCase();
      final base = await (await cache()).resolveSymbolicLinks();
      final area = Directory(p.join(base, 'telegram-open'));
      await area.create();
      if (await area.resolveSymbolicLinks() != area.path) return false;
      var count = 0;
      var occupied = 0;
      await for (final entry in area.list(followLinks: false)) {
        if (entry is! File || ++count >= 8) return false;
        occupied += await entry.length();
      }
      final free = await freeBytes(area.path);
      if (!current() || !allow(suffix, bytes, occupied, count, free)) {
        return false;
      }
      final random = Random.secure();
      final id = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final token = '$id.$suffix';
      final target = File(p.join(area.path, token));
      owned = await target.create(exclusive: true);
      final out = await target.open(mode: FileMode.writeOnly);
      var written = 0;
      var checkAt = 0;
      try {
        await for (final chunk in source.openRead()) {
          if (chunk.length > bytes - written) return false;
          // A route check walks nested navigators. Revalidate each MiB
          // and again immediately before handing the grant to Android.
          if (written >= checkAt) {
            if (!current()) return false;
            checkAt = written + (1 << 20);
          }
          await out.writeFrom(chunk);
          written += chunk.length;
        }
      } finally {
        await out.close();
      }
      final after = await source.stat();
      if (written != bytes ||
          after.size != bytes ||
          after.modified != before.modified ||
          await target.length() != bytes ||
          await TelegramDownload.localPath(root, path) != local ||
          !current()) {
        return false;
      }
      await grant(token, bytes);
      // The provider now owns expiry and process-restart cleanup.
      owned = null;
      return true;
    } catch (_) {
      // A platform or filesystem error can carry a private local path.
      return false;
    } finally {
      if (owned != null) {
        try {
          await owned.delete();
        } on FileSystemException {
          // Native startup cleanup also owns interrupted provisional copies.
        }
      }
      _copying = false;
    }
  }
}

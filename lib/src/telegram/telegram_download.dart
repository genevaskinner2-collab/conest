import 'dart:io';
import 'package:path/path.dart' as p;

abstract final class TelegramDownload {
  /// Accept only a regular TDLib download inside this login's files root.
  /// A sender's filename is never the source of a local path.
  static Future<String?> localPath(
    String root,
    String path, {
    int? maxBytes,
  }) async {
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
              (maxBytes == null || info.size <= maxBytes)
          ? resolved
          : null;
    } on FileSystemException {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}

import 'dart:io';

import '../external_video.dart';
import 'telegram_download.dart';

/// TDLib needs whole seconds and displayed geometry for a local video.
final class TelegramVideo {
  const TelegramVideo._(this._video);
  final ExternalVideo _video;
  bool matches(String source) => _video.matches(source);
  int get seconds => _video.seconds;
  int get width => _video.width;
  int get height => _video.height;
  bool get streamable => _video.streamable;
  static bool get native => ExternalVideo.native;
  static Future<TelegramVideo> inspect(String path) async =>
      TelegramVideo._(await ExternalVideo.inspect(path));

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
}

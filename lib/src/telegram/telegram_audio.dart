import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../external_audio.dart';
import 'telegram_download.dart';

abstract final class TelegramAudio {
  static bool get native => ExternalAudio.native;
  static bool get supported => Platform.isAndroid || Platform.isWindows;
  static int inspect(Uint8List header, int total) =>
      ExternalAudio.inspect(header, total);

  static Future<String?> localPath(String root, String path) async {
    final local = await TelegramDownload.localPath(root, path);
    if (local == null) return null;
    final expected = switch (p.extension(local).toLowerCase()) {
      '.ogg' || '.opus' => ExternalAudioFormat.ogg,
      '.wav' => ExternalAudioFormat.wave,
      '.flac' => ExternalAudioFormat.flac,
      '.mp3' => ExternalAudioFormat.mp3,
      _ => null,
    };
    if (expected == null || await ExternalAudio.formatOf(local) != expected) {
      return null;
    }
    return await TelegramDownload.localPath(root, path) == local ? local : null;
  }
}

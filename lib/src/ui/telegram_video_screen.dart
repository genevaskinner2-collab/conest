import 'dart:io';

import 'package:video_player/video_player.dart';

import '../telegram/telegram_video.dart';
import 'external_video_screen.dart';

class TelegramVideoScreen extends ExternalVideoScreen {
  const TelegramVideoScreen({
    super.key,
    required super.session,
    required super.current,
    required super.prepare,
    required Future<void> Function() presented,
    super.circular,
  }) : super(keyPrefix: 'telegram-video', presented: presented);

  static bool get supported => ExternalVideoScreen.supported;

  static Future<VideoPlayerController?> prepareLocal(
    String root,
    String path,
    bool Function() current,
  ) async {
    if (!supported) return null;
    final local = await TelegramVideo.download(root, path, current);
    if (local == null || !current()) return null;
    return VideoPlayerController.file(File(local));
  }
}

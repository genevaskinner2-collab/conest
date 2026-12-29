import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../telegram/telegram_photo.dart';
import 'external_photo.dart';

class TelegramPhotoScreen extends StatelessWidget {
  const TelegramPhotoScreen({
    super.key,
    required this.root,
    required this.path,
    required this.session,
    required this.current,
    required this.presented,
  });

  final String root;
  final String path;
  final Listenable session;
  final bool Function() current;
  final Future<void> Function() presented;

  @override
  Widget build(BuildContext context) => ExternalPhotoScreen(
    key: ObjectKey(session),
    session: session,
    current: current,
    frameKey: const ValueKey('telegram-photo-frame'),
    presented: presented,
    decode: (active) => decodeTelegramPhoto(root, path, active),
  );
}

Future<ui.Image?> decodeTelegramPhoto(
  String root,
  String path,
  bool Function() active,
) async {
  final local = await TelegramPhoto.localPath(root, path);
  if (!active()) return null;
  if (local == null) throw const FormatException();
  return decodeExternalPhoto(local, active);
}

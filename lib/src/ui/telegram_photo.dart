import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_photo.dart';
import 'route_visibility.dart';

/// Open only on an explicit tap. Decode a single bounded frame, outside the
/// shared image cache, and retire it on a route, login or content change.
class TelegramPhotoScreen extends StatefulWidget {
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
  State<TelegramPhotoScreen> createState() => _TelegramPhotoScreenState();
}

class _TelegramPhotoScreenState extends State<TelegramPhotoScreen>
    with WidgetsBindingObserver {
  bool _retired = false;
  bool _failed = false;
  ui.Image? _image;

  bool get _active => mounted && !_retired && widget.current();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_active) unawaited(_load());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!_active ||
        lifecycle != null && lifecycle != AppLifecycleState.resumed ||
        !allContainingRoutesCurrent(context)) {
      _clear();
    }
  }

  void _changed() {
    if (mounted && !_retired && !widget.current()) setState(_clear);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && !_retired && state != AppLifecycleState.resumed) {
      setState(_clear);
    }
  }

  void _clear() {
    _retired = true;
    _image?.dispose();
    _image = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.session.removeListener(_changed);
    _clear();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final image = await decodeTelegramPhoto(
        widget.root,
        widget.path,
        () => _active,
      );
      if (image == null) return;
      if (!_active) {
        image.dispose();
        return;
      }
      setState(() => _image = image);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_active && _image != null && allContainingRoutesCurrent(context)) {
          unawaited(widget.presented());
        }
      });
    } catch (_) {
      if (_active) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    return Scaffold(
      appBar: AppBar(
        leading: const CloseButton(),
        title: Text(l10n.autoMediaPhotos),
      ),
      body: Center(
        child: !_active
            ? const SizedBox.shrink()
            : _failed
            ? Text(l10n.uiCouldNotDecodeThisImage3EAA16)
            : _image == null
            ? const CircularProgressIndicator()
            : InteractiveViewer(
                maxScale: 5,
                child: SizedBox.expand(
                  child: RawImage(
                    key: const ValueKey('telegram-photo-frame'),
                    image: _image,
                    fit: BoxFit.contain,
                  ),
                ),
              ),
      ),
    );
  }
}

/// A single frame belongs to the calling route until it is disposed.
Future<ui.Image?> decodeTelegramPhoto(
  String root,
  String path,
  bool Function() active,
) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    final local = await TelegramPhoto.localPath(root, path);
    if (!active()) return null;
    if (local == null) throw const FormatException();
    buffer = await ui.ImmutableBuffer.fromFilePath(local);
    if (!active()) return null;
    if (buffer.length > TelegramPhoto.bytes) throw const FormatException();
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (!active()) return null;
    final width = descriptor.width;
    final height = descriptor.height;
    if (!TelegramPhoto.dimensions(width, height)) {
      throw const FormatException();
    }
    final scale = math.min(1.0, 2048 / math.max(width, height));
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (width * scale).round()),
      targetHeight: math.max(1, (height * scale).round()),
    );
    if (!active()) return null;
    if (codec.frameCount != 1) throw const FormatException();
    final frame = await codec.getNextFrame();
    if (!active()) {
      frame.image.dispose();
      return null;
    }
    return frame.image;
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

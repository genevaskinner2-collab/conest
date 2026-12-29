import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../external_photo.dart';
import 'route_visibility.dart';

/// Open only on an explicit tap. Decode a single bounded frame, outside the
/// shared image cache, and retire it on a route, login or content change.
class ExternalPhotoScreen extends StatefulWidget {
  const ExternalPhotoScreen({
    super.key,
    required this.decode,
    required this.frameKey,
    required this.session,
    required this.current,
    this.presented,
    this.save,
  });

  final Future<ui.Image?> Function(bool Function() active) decode;
  final Key frameKey;
  final Listenable session;
  final bool Function() current;
  final Future<void> Function()? presented;
  final Future<bool> Function(bool Function() active)? save;

  @override
  State<ExternalPhotoScreen> createState() => _ExternalPhotoScreenState();
}

class _ExternalPhotoScreenState extends State<ExternalPhotoScreen>
    with WidgetsBindingObserver {
  bool _retired = false;
  bool _failed = false;
  ui.Image? _image;
  bool _saving = false;
  bool _saved = false;
  bool _saveFailed = false;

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
      final image = await widget.decode(() => _active);
      if (image == null) return;
      if (!_active) {
        image.dispose();
        return;
      }
      setState(() => _image = image);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_active && _image != null && allContainingRoutesCurrent(context)) {
          unawaited(widget.presented?.call());
        }
      });
    } catch (_) {
      if (_active) setState(() => _failed = true);
    }
  }

  Future<void> _save() async {
    final save = widget.save;
    if (save == null ||
        _saving ||
        _saved ||
        !_active ||
        !allContainingRoutesCurrent(context)) {
      return;
    }
    setState(() {
      _saving = true;
      _saveFailed = false;
    });
    try {
      final done = await save(() => _active);
      if (_active) {
        _saved = done;
        _saveFailed = !done;
      }
    } catch (_) {
      if (_active) _saveFailed = true;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    return Scaffold(
      appBar: AppBar(
        leading: const CloseButton(),
        title: Text(l10n.autoMediaPhotos),
        actions: [
          if (_active && widget.save != null)
            IconButton(
              key: const ValueKey('external-photo-save'),
              onPressed: _saved || _saving ? null : _save,
              tooltip: l10n.uiDownloadA479C9,
              icon: _saving
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      _saved
                          ? Icons.check
                          : _saveFailed
                          ? Icons.refresh
                          : Icons.download,
                    ),
            ),
        ],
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
                    key: widget.frameKey,
                    image: _image,
                    fit: BoxFit.contain,
                  ),
                ),
              ),
      ),
    );
  }
}

// File-backed codecs may read the encoded bytes lazily. Keep their source
// alive for every frame, including an in-flight decode when a bubble retires.
final class _PhotoCodec implements ui.Codec {
  _PhotoCodec(this._codec, this._descriptor, this._buffer);

  final ui.Codec _codec;
  final ui.ImageDescriptor _descriptor;
  final ui.ImmutableBuffer _buffer;
  int _pending = 0;
  bool _closed = false;

  @override
  int get frameCount => _codec.frameCount;
  @override
  int get repetitionCount => _codec.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    if (_closed) throw StateError('Photo codec disposed');
    _pending++;
    try {
      return await _codec.getNextFrame();
    } finally {
      _pending--;
      if (_pending == 0 && _closed) _release();
    }
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    if (_pending == 0) _release();
  }

  void _release() {
    _codec.dispose();
    _descriptor.dispose();
    _buffer.dispose();
  }
}

/// Check encoded dimensions before allocating the output frame. The
/// caller owns any returned codec, including animated thumbnail streams.
Future<ui.Codec?> openExternalPhotoCodec(
  String local,
  bool Function() active, {
  required int edge,
}) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    buffer = await ui.ImmutableBuffer.fromFilePath(local);
    if (!active()) return null;
    if (buffer.length > ExternalPhoto.bytes) throw const FormatException();
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (!active()) return null;
    final width = descriptor.width;
    final height = descriptor.height;
    if (!ExternalPhoto.dimensions(width, height)) {
      throw const FormatException();
    }
    final scale = math.min(1.0, edge.clamp(1, 2048) / math.max(width, height));
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (width * scale).round()),
      targetHeight: math.max(1, (height * scale).round()),
    );
    if (!active()) return null;
    final result = _PhotoCodec(codec, descriptor, buffer);
    codec = null;
    descriptor = null;
    buffer = null;
    return result;
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

/// A single frame belongs to the calling route until it is disposed.
Future<ui.Image?> decodeExternalPhoto(
  String local,
  bool Function() active, {
  bool firstFrame = false,
}) async {
  final codec = await openExternalPhotoCodec(local, active, edge: 2048);
  if (codec == null) return null;
  try {
    if (!firstFrame && codec.frameCount != 1) throw const FormatException();
    final frame = await codec.getNextFrame();
    if (!active()) {
      frame.image.dispose();
      return null;
    }
    return frame.image;
  } finally {
    codec.dispose();
  }
}

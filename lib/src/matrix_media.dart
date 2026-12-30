import 'dart:convert';
import 'dart:io';

import 'attachment_safety.dart';
import 'external_audio.dart';
import 'external_photo.dart';
import 'external_video.dart';
import 'matrix_service.dart';
import 'matrix_timeline.dart';

/// Bind the action to the original event, including its pre-edit content.
class MatrixRoomMedia {
  MatrixRoomMedia(this.client, this.roomId, this.item)
    : _session = client.sessionIncarnation,
      _room = client.roomIncarnation(roomId),
      _revision = item.contentRevision,
      _source = item.media;

  final MatrixClientService client;
  final String roomId;
  final MatrixTimelineItem item;
  final Object? _session;
  final Object? _room;
  final int _revision;
  final Map<String, dynamic>? _source;

  bool get current =>
      _session != null &&
      identical(client.sessionIncarnation, _session) &&
      _room != null &&
      identical(client.roomIncarnation(roomId), _room) &&
      client.room(roomId)?.invited == false &&
      identical(client.loadedTimeline(roomId)?[item.eventId], item) &&
      item.kind != MatrixItemKind.redacted &&
      item.contentRevision == _revision &&
      _source != null &&
      identical(_source, item.media);

  void _check() {
    if (!current) throw StateError('Matrix attachment unavailable.');
  }

  static final _downloads = Expando<Map<(Object, String), Future<File>>>();

  String _cacheKey(bool thumbnail) => attachmentStorageKey(
    jsonEncode([
      client.userId,
      client.deviceId,
      client.session?['homeserver'],
      _source,
      if (thumbnail) 640,
    ]),
  );

  /// Never start or join a native download for an offline cache read.
  Future<File?> cachedOnly() async {
    _check();
    final key = _cacheKey(false);
    final directory = await client.mediaCacheDirectory();
    _check();
    if (directory == null) return null;
    final target = File('${directory.path}/$key');
    final type = await FileSystemEntity.type(target.path, followLinks: false);
    _check();
    return type == FileSystemEntityType.file ? target : null;
  }

  /// The SDK decrypts an encrypted original even for thumbnail requests.
  /// Share one private file between that preview, zoom and explicit save.
  Future<File> photo({bool thumbnail = false}) async {
    _check();
    final resized = thumbnail && _source!['file'] == null;
    if (item.kind != MatrixItemKind.image ||
        !resized && (item.sizeBytes ?? 0) > ExternalPhoto.bytes) {
      throw const FormatException();
    }
    final file = await _cached(resized, photoPreview: true);
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    _check();
    if (type != FileSystemEntityType.file) throw const FormatException();
    final bytes = await file.length();
    _check();
    if (bytes <= 0 || bytes > ExternalPhoto.bytes) {
      throw const FormatException();
    }
    return file;
  }

  static const videoLimit = 64 * 1024 * 1024;

  static bool canPreviewVideo(MatrixTimelineItem item) {
    final bytes = item.sizeBytes;
    final mime = item.mimeType;
    return item.kind == MatrixItemKind.video &&
        item.media != null &&
        bytes != null &&
        bytes > 0 &&
        bytes <= videoLimit &&
        (mime == null ||
            mime.length <= 128 &&
                mime.split(';').first.trim().toLowerCase() == 'video/mp4');
  }

  static const audioLimit = 32 * 1024 * 1024;

  static ExternalAudioFormat? _format(String mime) {
    if (mime.length > 128) return null;
    return switch (mime.split(';').first.trim().toLowerCase()) {
      'audio/ogg' ||
      'audio/opus' ||
      'application/ogg' => ExternalAudioFormat.ogg,
      'audio/wave' || 'audio/wav' || 'audio/x-wav' => ExternalAudioFormat.wave,
      'audio/flac' || 'audio/x-flac' => ExternalAudioFormat.flac,
      'audio/mpeg' || 'audio/mp3' => ExternalAudioFormat.mp3,
      _ => null,
    };
  }

  static bool canPreviewAudio(MatrixTimelineItem item) {
    final bytes = item.sizeBytes;
    final mime = item.mimeType;
    return item.kind == MatrixItemKind.audio &&
        item.media != null &&
        bytes != null &&
        bytes > 0 &&
        bytes <= audioLimit &&
        (mime == null || _format(mime) != null);
  }

  Future<File> video(bool Function() active) => _playback(active, audio: false);
  Future<File> audio(bool Function() active) => _playback(active, audio: true);

  /// Only user-selected, size-declared media may enter the player.
  /// The same private file can also back a separate explicit save.
  Future<File> _playback(bool Function() visible, {required bool audio}) async {
    _check();
    bool active() => visible() && client.canPlayMedia?.call() != false;
    if (!active() || !(audio ? canPreviewAudio(item) : canPreviewVideo(item))) {
      throw const FormatException();
    }
    final expected = item.sizeBytes!;
    final file = await _cached(
      false,
      playback: (audio: audio, bytes: expected),
      active: active,
    );
    if (!active() ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() != expected) {
      throw const FormatException();
    }
    _check();
    if (!active()) throw const FormatException();
    if (audio) {
      final format = await ExternalAudio.formatOf(file.path);
      final mime = item.mimeType;
      if (format == null || mime != null && format != _format(mime)) {
        throw const FormatException();
      }
    } else {
      await ExternalVideo.inspect(file.path);
    }
    if (!active() ||
        (await cachedOnly())?.path != file.path ||
        await file.length() != expected) {
      throw const FormatException();
    }
    _check();
    if (!active()) throw const FormatException();
    return file;
  }

  Future<File> cached({bool thumbnail = false}) => _cached(thumbnail);

  Future<File> _cached(
    bool thumbnail, {
    bool photoPreview = false,
    ({bool audio, int bytes})? playback,
    bool Function()? active,
  }) async {
    _check();
    final key = _cacheKey(thumbnail);
    final pending = _downloads[client] ??= {};
    final request = (_session!, key);
    final future = pending[request] ??= _fetch(
      key,
      thumbnail,
      photoPreview,
      playback,
      active,
    );
    try {
      final file = await future;
      _check();
      return file;
    } finally {
      if (identical(pending[request], future)) pending.remove(request);
    }
  }

  Future<File> _fetch(
    String key,
    bool thumbnail,
    bool photoPreview,
    ({bool audio, int bytes})? playback,
    bool Function()? active,
  ) async {
    final directory = await client.mediaCacheDirectory();
    if (directory == null) throw StateError('Matrix attachment unavailable.');
    final target = File('${directory.path}/$key');
    final type = await FileSystemEntity.type(target.path, followLinks: false);
    _check();
    if (type == FileSystemEntityType.file) return target;
    if (type != FileSystemEntityType.notFound) {
      throw const FileSystemException('Invalid Matrix media file.');
    }
    // A native request may outlive its login or timeout. Never let it write
    // directly to a public path or the cache entry of another request.
    final staging = await directory.createTemp('fetch-');
    try {
      _check();
      if (active?.call() == false) throw const FormatException();
      final file = File('${staging.path}/media');
      await client.download(
        _source!,
        file.path,
        width: thumbnail ? 640 : null,
        height: thumbnail ? 640 : null,
        photoPreview: photoPreview,
        videoPreviewBytes: playback?.audio == false ? playback?.bytes : null,
        audioPreviewBytes: playback?.audio == true ? playback?.bytes : null,
      );
      _check();
      if (playback != null && await file.length() != playback.bytes) {
        throw const FormatException();
      }
      if (photoPreview) {
        final bytes = await file.length();
        if (bytes <= 0 || bytes > ExternalPhoto.bytes) {
          throw const FormatException();
        }
      }
      await restrictFileToOwner(file);
      _check();
      return await file.rename(target.path);
    } finally {
      try {
        await staging.delete(recursive: true);
      } on FileSystemException {
        // Signing out may already have removed this login's store.
      }
    }
  }

  /// The user explicitly requested a copy. Reserve its name before writing
  /// and discard the partial copy if the event or the visible view changes.
  Future<File?> save(
    Future<Directory> Function() destination, {
    required bool Function() visible,
  }) async {
    bool allowed() => current && visible();
    if (!allowed()) return null;
    final name = item.fileName ?? item.body;
    final source = await cached();
    if (!allowed()) return null;
    final directory = await destination();
    if (!allowed()) return null;
    final target = await collisionSafeSaveTarget(directory, name);
    var complete = false;
    try {
      if (!allowed()) return null;
      final output = await target.open(mode: FileMode.write);
      try {
        await for (final chunk in source.openRead()) {
          if (!allowed()) return null;
          await output.writeFrom(chunk);
        }
        await output.flush();
      } finally {
        await output.close();
      }
      if (!allowed()) return null;
      complete = true;
      return target;
    } finally {
      if (!complete) await target.delete();
    }
  }
}

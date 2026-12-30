part of 'telegram_client.dart';

/// File state in a single non-live history window. Only the current page
/// (at most 31 messages) can present media. Keep it out of the live inbox,
/// its read cursor and relay. Only documents with two explicit save grants
/// and a fresh unprotected chat result may leave the in-app viewers.
final class TelegramHistoryMedia extends ChangeNotifier {
  TelegramHistoryMedia._(this._view);
  final TelegramMessageContext _view;
  final _files = <int, TgFile>{};
  TgMessage? _showing;
  bool _pending = false;
  bool _reported = false;
  bool get busy => _pending || _showing != null;
  TelegramClient get _client => _view.client;

  void _replace(List<TgMessage> rows) {
    final prior = _showing;
    _showing = null;
    _files.clear();
    for (final row in rows) {
      final file = row.content.file;
      if (file != null &&
          _viewer(row, true, true) &&
          TelegramPolicy.historyMedia(row, row)) {
        _files[file.id] = file;
      }
    }
    if (prior != null) notifyListeners();
  }

  void _observe(TgFile file) {
    final prior = _files[file.id];
    if (prior == null ||
        prior.path == file.path &&
            prior.downloading == file.downloading &&
            prior.size == file.size) {
      return;
    }
    _files[file.id] = file;
    if (_showing?.content.file?.id == file.id &&
        (file.path != prior.path || file.size != prior.size)) {
      _showing = null;
    }
    notifyListeners();
  }

  static bool _viewer(TgMessage row, bool video, bool audio) =>
      row.content.kind == TgContentKind.document ||
      row.content.kind == TgContentKind.photo ||
      row.content.kind == TgContentKind.voice ||
      audio && row.content.kind == TgContentKind.audio ||
      video && row.content.isVideo;

  bool _allowed(TgMessage row, bool video, bool audio) =>
      TelegramMessageContext.available(_view.chat, row) &&
      !row.content.mediaSpoiler &&
      _viewer(row, video, audio) &&
      (row.content.kind != TgContentKind.document ||
          row.saveGranted &&
              _view.chat.access(row).external &&
              TelegramDocument.historyName(row.content.file?.name ?? '')) &&
      _view.chat.access(row, videoViewer: video, audioViewer: audio).fetch;

  TgFile? fileFor(TgMessage row, {required bool video, bool audio = false}) {
    if (!_view.current ||
        !_view._rows.contains(row) ||
        !_allowed(row, video, audio)) {
      return null;
    }
    final original = row.content.file;
    if (original == null || original.id <= 0 || original.size <= 0) return null;
    final file = _files[original.id];
    return file?.size == original.size ? file : null;
  }

  /// TDLib cancels by file ID. Tapping the stop control is the only
  /// action that may cancel a transfer shared with another message.
  Future<bool> stop(
    TgMessage row,
    TgFile shown, {
    required bool Function() stillCurrent,
  }) async {
    if (busy ||
        !stillCurrent() ||
        !shown.downloading ||
        shown.downloaded ||
        !identical(fileFor(row, video: true, audio: true), shown) ||
        _client.mods.hidden(row)) {
      return false;
    }
    _pending = true;
    try {
      await _client.cancelDownload(shown);
      return true;
    } catch (_) {
      return false;
    } finally {
      _pending = false;
    }
  }

  /// Debit outstanding transfers against the same target volume. Recheck
  /// space for any Android viewing copy separately on the cache volume.
  bool _fits(StorageCapacity? storage, TgFile file, bool reserve) {
    if (storage == null) return false;
    var needed = file.size;
    for (final other in _client.activeDownloads) {
      if (other.id == file.id || other.size <= 0) return false;
      final remaining = other.size - other.downloadedBytes.clamp(0, other.size);
      if (remaining > storage.freeBytes - needed) return false;
      needed += remaining;
    }
    return storage.freeBytes - needed >= 128 << 20 &&
        storage.canAllocate(needed, reserveFraction: reserve ? 0.1 : 0);
  }

  /// A download tap cannot turn into a presentation, even if a different
  /// chat finished downloading this file while getMessage was pending.
  Future<TgMessage?> select(
    TgMessage row,
    TgFile shown, {
    required bool video,
    bool audio = false,
    StorageCapacityProvider capacity = defaultStorageCapacityProvider,
    bool reserve = true,
    required bool Function() stillCurrent,
  }) async {
    bool active() =>
        _view.current &&
        stillCurrent() &&
        identical(fileFor(row, video: video, audio: audio), shown) &&
        !_client.mods.hidden(row);
    if (busy || _client._earlierPending || shown.downloading || !active()) {
      return null;
    }
    _pending = true;
    try {
      final document = row.content.kind == TgContentKind.document;
      if (document) {
        final chat = await _client.engine.send({
          '@type': 'getChat',
          'chat_id': row.chatId,
        });
        if (!active() ||
            chat['@type'] != 'chat' ||
            tdDecimalInt(chat['id']) != row.chatId ||
            chat['has_protected_content'] != false) {
          return null;
        }
      }
      final raw = await _client.engine.send({
        '@type': 'getMessage',
        'chat_id': row.chatId,
        'message_id': row.id,
      });
      if (!active()) return null;
      final fresh = _client._historyRow(raw, row.chatId);
      if (fresh == null ||
          !_allowed(fresh, video, audio) ||
          _client.mods.hidden(fresh) ||
          !TelegramPolicy.historyMedia(row, fresh)) {
        return null;
      }
      final file = fresh.content.file!;
      if (file.path != shown.path || file.downloading) {
        _observe(file);
        return shown.path == null ? fresh : null;
      }
      if (shown.path != null) {
        _showing = fresh;
        _reported = false;
        return fresh;
      }
      if (document) {
        final storage = await capacity(_client.filesDirectory);
        if (!active() || !_fits(storage, file, reserve)) return null;
      }
      // Never restart a shared transfer with a different range.
      if (_client.files[file.id]?.downloading == true) return null;
      final answer = await _client._downloadFile(file, limit: file.size);
      if (!_view.current ||
          !stillCurrent() ||
          answer['@type'] != 'file' ||
          tdDecimalInt(answer['id']) != file.id) {
        return null;
      }
      // updateFile may have arrived first. An older response must not
      // replace newer progress or a completed download.
      if (active() && answer['local'] is Map) {
        _observe(file.withProgress(answer));
      }
      return fresh;
    } catch (_) {
      return null;
    } finally {
      _pending = false;
    }
  }

  bool presenting(TgMessage row) {
    final file = row.content.file;
    final latest = _files[file?.id];
    return identical(row, _showing) &&
        _view.current &&
        _allowed(row, true, true) &&
        file != null &&
        file.path != null &&
        file.path == latest?.path &&
        file.size == latest?.size &&
        !_client.mods.hidden(row);
  }

  Future<void> presented(TgMessage row) async {
    if (_reported ||
        row.content.kind == TgContentKind.document ||
        !presenting(row) ||
        (row.content.kind == TgContentKind.videoNote ||
                row.content.kind == TgContentKind.voice) &&
            (row.outgoing || row.content.noteOpened != false)) {
      return;
    }
    _reported = true;
    await _client._acknowledgePresentation(row);
  }

  void release(TgMessage row) {
    if (identical(_showing, row)) _showing = null;
  }
}

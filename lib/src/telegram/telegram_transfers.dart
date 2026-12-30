part of 'telegram_client.dart';

/// One TDLib login's file records. Idle snapshots may turn over freely.
/// Active transfers keep their stop controls and storage commitments.
final class _TelegramTransfers extends MapBase<int, TgFile> {
  final _active = <int, TgFile>{};
  final _idle = <int, TgFile>{};
  final _pending = <int, TgFile>{};
  final _stopping = <int, Object>{};
  bool _overflow = false;

  Iterable<TgFile> get active => _active.values;
  bool busy(int id) => _pending.containsKey(id) || _active.containsKey(id);

  bool stopping(int id) => _stopping.containsKey(id);

  Object beginStop(TgFile file) {
    if (file.id <= 0 ||
        file.id > 0x7fffffff ||
        !file.downloading ||
        file.downloaded ||
        stopping(file.id)) {
      throw StateError('Telegram transfer unavailable.');
    }
    return _stopping[file.id] = Object();
  }

  bool finishStop(int id, Object request) {
    if (!identical(_stopping[id], request)) return false;
    _stopping.remove(id);
    return true;
  }

  TgFile begin(TgFile file) {
    if (busy(file.id) ||
        _active.length + _pending.length >= TelegramPolicy.maxTransfers) {
      throw StateError('Telegram transfer unavailable.');
    }
    // A new identity for each request, even if the same message is tapped
    // again. Reserve the full file until TDLib confirms its local bytes.
    return _pending[file.id] = TgFile(id: file.id, size: file.size);
  }

  bool finish(TgFile request) {
    if (!identical(_pending[request.id], request)) return false;
    _pending.remove(request.id);
    return true;
  }

  bool fits(StorageCapacity? storage, TgFile file, bool reserve) {
    if (_overflow || storage == null) return false;
    return TelegramPolicy.downloadFits(
      file,
      [...active, ..._pending.values],
      free: storage.freeBytes,
      total: storage.totalBytes,
      reserve: reserve,
    );
  }

  @override
  TgFile? operator [](Object? key) => _active[key] ?? _idle[key];

  @override
  void operator []=(int key, TgFile value) {
    assert(value.id == key);
    // An updateFile outranks a delayed downloadFile reply, even after
    // the transfer ends and its idle snapshot leaves the cache.
    _pending.remove(key);
    _idle.remove(key);
    if (value.downloading) {
      if (_active.length == TelegramPolicy.maxTransfers &&
          !_active.containsKey(key)) {
        // More active transfers than the entire cache can represent. Do
        // not claim space from an incomplete snapshot of this login.
        _overflow = true;
        return;
      }
      _active[key] = value;
    } else {
      // A file can start again before the old stop request returns.
      _stopping.remove(key);
      _active.remove(key);
      _idle[key] = value;
    }
    if (length > TelegramPolicy.maxTransfers) _idle.remove(_idle.keys.first);
  }

  @override
  int get length => _active.length + _idle.length;
  @override
  Iterable<int> get keys => _active.keys.followedBy(_idle.keys);
  @override
  TgFile? remove(Object? key) {
    _stopping.remove(key);
    return _active.remove(key) ?? _idle.remove(key);
  }

  @override
  void clear() {
    _stopping.clear();
    _pending.clear();
    _active.clear();
    _idle.clear();
    _overflow = false;
  }
}

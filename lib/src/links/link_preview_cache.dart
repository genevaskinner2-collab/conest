/// Previews this device fetched, kept so a link is fetched once: at most
/// [LinkPreviews.maxEntries] for [LinkPreviews.maxAge], their pictures
/// within [LinkPreviews.maxImageBytes], least recently used first out. A
/// link that could not be previewed is not asked again for
/// [LinkPreviews.retryAfter]. Kept in an encrypted side file next to the
/// vault (which links came in is private).
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';

import '../conversation_preview_plan.dart';
import 'embed_fixers.dart';
import 'link_preview.dart';

export '../conversation_preview_plan.dart'
    show AttachedPreview, attachedPreview;

class LinkPreviews {
  LinkPreviews({
    required LinkPreviewFetcher fetcher,
    this.file,
    this.key,
    DateTime Function()? now,
    this.onServiceFailed,
  }) : _fetcher = fetcher,
       _now = now ?? DateTime.now;

  static const maxEntries = 200;
  static const maxAge = Duration(days: 7);
  static const maxImageBytes = 4 * 1024 * 1024;
  static const retryAfter = Duration(hours: 1);

  /// Fetches at a time, however many messages ask.
  static const maxConcurrent = 3;

  final LinkPreviewFetcher _fetcher;
  final File? file;
  final List<int>? key;
  final DateTime Function() _now;

  /// An embed-fixing service ("twitter:1") gave nothing for a link.
  final void Function(String service)? onServiceFailed;

  // Insertion order is use order: the first is the least recently used.
  final _entries = <String, LinkPreview>{};
  final _failed = <String, DateTime>{};
  final _loading = <(String, LinkPreviewProxy?), Future<LinkPreview?>>{};
  final _reported = <String, DateTime>{};
  var _running = 0;

  /// Bumped by [clear]: a fetch that started before keeps nothing.
  var _epoch = 0;
  bool _closed = false;
  final _waiting = Queue<Completer<bool>>();
  Timer? _flushTimer;
  Future<void> _writeTail = Future<void>.value();

  /// The kept preview of [url], if fresh.
  LinkPreview? cached(Uri url) {
    if (_closed) return null;
    final key = url.toString();
    final entry = _entries.remove(key);
    if (entry == null) return null;
    if (_now().difference(entry.fetchedAt) > maxAge) {
      _scheduleFlush();
      return null;
    }
    _entries[key] = entry; // most recently used
    return entry;
  }

  /// Whether [url] failed lately (not asked again yet).
  bool failedLately(Uri url) {
    final at = _failed[url.toString()];
    if (at == null) return false;
    final age = _now().difference(at);
    return !age.isNegative && age < retryAfter;
  }

  /// The preview of [url]: kept, or fetched (once, however many ask). For
  /// a link to an embed-fixing service ([fixers]), its other services and
  /// then the original are tried when it gives nothing.
  Future<LinkPreview?> preview(
    Uri url, {
    EmbedFixers? fixers,
    Set<String> failedServices = const {},
    LinkPreviewRoute? route,
    int maxImage = LinkPreviewFetcher.maxImageBytes,
  }) {
    final epoch = _epoch;
    bool current() => !_closed && epoch == _epoch && route?.current() != false;
    final proxy = route == null ? _fetcher.viaTor : route.viaTor;
    final key = url.toString();
    final lease = (key, proxy);
    final existing = _loading[lease];
    final entry = _entries[key];
    final failed = _failed[key];
    final now = _now().microsecondsSinceEpoch;
    final action = previewRequest(
      active: current(),
      age: entry == null ? null : now - entry.fetchedAt.microsecondsSinceEpoch,
      failedAge: failed == null ? null : now - failed.microsecondsSinceEpoch,
      loading: existing != null,
      outstanding: _loading.length,
    );
    switch (action) {
      case PreviewRequest.skip:
        return Future.value(null);
      case PreviewRequest.cached:
        return Future.value(cached(url));
      case PreviewRequest.join:
        return existing!;
      case PreviewRequest.start:
        break;
    }
    late final Future<LinkPreview?> job;
    job = () async {
      if (!await _slot()) return null;
      try {
        if (!current()) return null;
        final candidates = [
          url,
          ...?fixers?.alternatesFor(url, failed: failedServices),
        ];
        // Services that were down (not merely without this post): reported
        // only when another one did work, so a link to a post that does not
        // exist cannot switch them off.
        final down = <String>[];
        for (final candidate in candidates) {
          if (!current()) return null;
          LinkPreview? preview;
          var serviceDown = false;
          try {
            preview = await _fetcher.fetchFor(
              candidate,
              route: (viaTor: proxy, current: current),
              maxImage: maxImage,
              now: _now,
            );
          } on LinkPreviewException catch (error) {
            serviceDown = error.down;
          } catch (_) {
            // Anything else (a page the parser chokes on) is a failure too.
          }
          if (!current()) return null;
          if (preview != null) {
            _remember(key, preview);
            // Only another service working shows these were down: the
            // original site answering says nothing about them.
            if (fixers?.serviceOf(candidate) != null) {
              for (final service in down) {
                if (!current()) return null;
                _report(service);
              }
            }
            return current() ? preview : null;
          }
          if (serviceDown) {
            if (fixers?.serviceOf(candidate) case final service?) {
              down.add(service);
            }
          }
        }
        _failed[key] = _now().toUtc();
        if (_failed.length > maxEntries) _failed.remove(_failed.keys.first);
        return null;
      } finally {
        _release();
        if (identical(job, _loading[lease])) _loading.remove(lease);
      }
    }();
    _loading[lease] = job;
    return job;
  }

  /// At most once an hour per service.
  void _report(String service) {
    final now = _now();
    final last = _reported[service];
    if (last != null && now.difference(last) < retryAfter) return;
    _reported[service] = now;
    onServiceFailed?.call(service);
  }

  Future<bool> _slot() {
    if (_running < maxConcurrent) {
      _running++;
      return Future.value(true);
    }
    final turn = Completer<bool>();
    _waiting.add(turn);
    return turn.future;
  }

  void _release() {
    if (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete(true);
    } else {
      _running--;
    }
  }

  /// Forgets every kept preview and failure (previews were turned off),
  /// the file too.
  Future<void> clear() {
    if (_closed) return _writeTail;
    cancelRequests();
    _entries.clear();
    _failed.clear();
    _reported.clear();
    _flushTimer?.cancel();
    _flushTimer = null;
    return _writeTail = _writeTail.then((_) => _delete());
  }

  /// Queued requests have no slot to release. Running ones release only
  /// their own slot after their last asynchronous operation completes.
  void cancelRequests() {
    _epoch++;
    _loading.clear();
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete(false);
    }
  }

  Future<void> _delete() async {
    for (final path in [?file?.path, if (file != null) '${file!.path}.tmp']) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }

  void _remember(String key, LinkPreview preview) {
    _entries.remove(key);
    _entries[key] = preview;
    _failed.remove(key);
    _trim();
    _scheduleFlush();
  }

  void _trim() {
    final now = _now();
    _entries.removeWhere(
      (_, entry) => now.difference(entry.fetchedAt) > maxAge,
    );
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    var bytes = _entries.values.fold<int>(
      0,
      (sum, entry) => sum + (entry.image?.length ?? 0),
    );
    while (bytes > maxImageBytes && _entries.isNotEmpty) {
      final oldest = _entries.remove(_entries.keys.first);
      bytes -= oldest?.image?.length ?? 0;
    }
  }

  /// Reads what an earlier run kept.
  Future<void> load() async {
    final target = file;
    final secret = key;
    if (_closed || target == null || secret == null) return;
    final epoch = _epoch;
    try {
      if (!await target.exists() || _closed || epoch != _epoch) return;
      final bytes = await target.readAsBytes();
      if (_closed || epoch != _epoch) return;
      final algorithm = Chacha20.poly1305Aead();
      if (bytes.length < algorithm.nonceLength + 16) return;
      final clear = await algorithm.decrypt(
        SecretBox(
          bytes.sublist(algorithm.nonceLength, bytes.length - 16),
          nonce: bytes.sublist(0, algorithm.nonceLength),
          mac: Mac(bytes.sublist(bytes.length - 16)),
        ),
        secretKey: SecretKey(secret),
      );
      if (_closed || epoch != _epoch) return;
      final decoded = jsonDecode(utf8.decode(clear));
      if (decoded is! List) return;
      for (final item in decoded) {
        final entry = LinkPreview.fromJson(item);
        if (entry != null && item is Map && item['key'] is String) {
          _entries[item['key'] as String] = entry;
        }
      }
      _trim();
    } catch (_) {
      // Unreadable (another key, damaged): start afresh.
    }
  }

  void _scheduleFlush() {
    if (_closed || file == null) return;
    _flushTimer?.cancel();
    _flushTimer = Timer(const Duration(seconds: 5), () => unawaited(flush()));
  }

  /// Writes the kept previews now.
  Future<void> flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_closed) return _writeTail;
    return _writeTail = _writeTail.then((_) => _write());
  }

  Future<void> _write() async {
    final target = file;
    final secret = key;
    if (_closed || target == null || secret == null) return;
    try {
      final algorithm = Chacha20.poly1305Aead();
      final box = await algorithm.encrypt(
        utf8.encode(
          jsonEncode([
            for (final MapEntry(:key, :value) in _entries.entries)
              {...value.toJson(), 'key': key},
          ]),
        ),
        secretKey: SecretKey(secret),
      );
      if (_closed) return;
      final temporary = File('${target.path}.tmp');
      await temporary.writeAsBytes([
        ...box.nonce,
        ...box.cipherText,
        ...box.mac.bytes,
      ], flush: true);
      await temporary.rename(target.path);
    } catch (_) {
      // Kept in memory for this run.
    }
  }

  Future<void> get settled => _writeTail;

  void dispose() {
    if (_closed) return;
    _closed = true;
    cancelRequests();
    _entries.clear();
    _failed.clear();
    _reported.clear();
    _flushTimer?.cancel();
    _flushTimer = null;
  }
}

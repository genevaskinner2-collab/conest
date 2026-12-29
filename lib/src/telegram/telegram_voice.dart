import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';

import '../feature_models.dart';
import 'telegram_native.dart';
import 'td_engine.dart';
import 'telegram_delivery.dart';
import 'telegram_models.dart';

typedef _PackNative =
    Int32 Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size);
typedef _Pack = int Function(Pointer<Uint8>, int, Pointer<Uint8>, int);

abstract final class TelegramWaveform {
  static final _pack = _load();
  static bool get native => _pack != null;

  static _Pack? _load() {
    const symbol = 'conest_telegram_waveform_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_PackNative, _Pack>(symbol, isLeaf: true);
  }

  static String encode(List<int> levels) {
    final n = levels.length;
    if (n == 0) return '';
    if (n > 256 || levels.any((x) => x < 0 || x > 255)) {
      throw ArgumentError('Invalid recording waveform.');
    }
    final bars = min(100, n);
    final size = (bars * 5 + 7) ~/ 8;
    final pack = _pack;
    if (pack != null) {
      return using((arena) {
        final input = arena<Uint8>(n);
        input.asTypedList(n).setAll(0, levels);
        final out = arena<Uint8>(63);
        final bytes = pack(input, n, out, 63);
        if (bytes != size) throw StateError('Invalid waveform length.');
        return base64Encode(out.asTypedList(bytes));
      });
    }
    // Older native libraries use the same peak downsampling and 5-bit wire format.
    final out = List<int>.filled(size, 0);
    for (var i = 0; i < bars; i++) {
      var peak = 0;
      for (var j = i * n ~/ bars; j < (i + 1) * n ~/ bars; j++) {
        peak = max(peak, levels[j] >> 3);
      }
      final offset = i * 5 ~/ 8;
      final shift = i * 5 % 8;
      out[offset] |= (peak << shift) & 255;
      if (shift > 3) out[offset + 1] |= peak >> (8 - shift);
    }
    return base64Encode(out);
  }
}

/// One generated transfer at a time for this login. Read only the chosen
/// handle. No paths supplied by TDLib are used for file I/O.
final class TelegramGeneratedUploads {
  TelegramGeneratedUploads(this.engine);
  final TdEngine engine;
  _Upload? _active;
  int? get activeChat => _active?.chatId;
  static const _voice = 'conest-voice-';
  static const _file = 'conest-file-';
  static const _timeout = Duration(seconds: 45);

  Future<TelegramDelivery> send({
    required VoiceRecordingResult recording,
    required int chatId,
    required bool Function() current,
    int? replyTo,
  }) async {
    final meta = recording.metadata;
    final size = recording.sizeBytes;
    if (meta.codec != 'opus' ||
        meta.container != 'ogg' ||
        meta.durationMs < 1000 ||
        meta.durationMs > 600000 ||
        size < 4 ||
        size > 16 * 1024 * 1024) {
      throw ArgumentError('Invalid voice recording.');
    }
    return _generate(
      path: recording.path,
      chatId: chatId,
      name: '',
      voiceSize: size,
      current: current,
      submit: (source) async {
        final result = await engine.send({
          '@type': 'sendMessage',
          'chat_id': chatId,
          if (replyTo != null)
            'reply_to': {
              '@type': 'inputMessageReplyToMessage',
              'message_id': replyTo,
            },
          'options': {'@type': 'messageSendOptions'},
          'input_message_content': {
            '@type': 'inputMessageVoiceNote',
            'voice_note': {
              '@type': 'inputVoiceNote',
              'voice_note': source,
              'duration': (meta.durationMs + 500) ~/ 1000,
              'waveform': TelegramWaveform.encode(meta.waveform),
            },
            'caption': {'@type': 'formattedText', 'text': ''},
          },
        }, timeout: _timeout);
        final disposition = TelegramDelivery.check(chatId, result);
        if (disposition == TelegramDelivery.failed ||
            disposition == TelegramDelivery.invalid) {
          throw StateError('Telegram voice send failed.');
        }
        return disposition;
      },
    );
  }

  /// Return after generation, including any outstanding local read. The
  /// caller may then dispose of a private metadata-free copy, even on error.
  Future<void> attachment({
    required int chatId,
    required String path,
    required String name,
    required bool Function() current,
    required Future<void> Function(Map<String, Object?> source) submit,
  }) {
    if (name.trim().isEmpty ||
        name == '.' ||
        name == '..' ||
        name.length > 255 ||
        RegExp(r'[\\/:\x00-\x1f\x7f]').hasMatch(name)) {
      throw ArgumentError('Invalid Telegram filename.');
    }
    return _generate(
      chatId: chatId,
      path: path,
      name: name,
      current: current,
      submit: submit,
    );
  }

  Future<T> _generate<T>({
    required int chatId,
    required String path,
    required String name,
    int? voiceSize,
    required bool Function() current,
    required Future<T> Function(Map<String, Object?> source) submit,
  }) async {
    if (!current() || _active != null) {
      throw StateError('Telegram upload unavailable.');
    }
    final random = Random.secure();
    final nonce = base64UrlEncode(
      List.generate(18, (_) => random.nextInt(256)),
    );
    final job = _Upload(
      (voiceSize == null ? _file : _voice) + nonce,
      current,
      chatId,
    );
    _active = job;
    try {
      final file = File(path);
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          !_valid(job)) {
        throw StateError('Attachment unavailable.');
      }
      final handle = await file.open();
      job.handle = handle;
      final size = await handle.length();
      if (size <= 0 || size > 0x1fffffffffffff || !_valid(job)) {
        throw StateError('Invalid attachment.');
      }
      if (voiceSize != null) {
        if (voiceSize != size ||
            ascii.decode(await handle.read(4), allowInvalid: true) != 'OggS') {
          throw StateError('Recording changed.');
        }
        await handle.setPosition(0);
      }
      if (!_valid(job)) throw StateError('Telegram upload retired.');
      job.size = size;
      final result = await submit({
        '@type': 'inputFileGenerated',
        'original_path': name,
        'conversion': job.conversion,
        'expected_size': size,
      });
      // Bound the wait for TDLib to request the file. After that, each
      // write has its own deadline so larger documents can make progress.
      if (!await job.started.future.timeout(_timeout, onTimeout: () => false) ||
          !await job.done.future) {
        throw StateError('Telegram file generation failed.');
      }
      return result;
    } finally {
      if (identical(_active, job)) {
        _active = null;
        if (!job.stopped && !job.finishing && job.id != null) {
          job.stopped = true;
          unawaited(_finish(job.id!, false));
        }
      }
      job.cancel();
      // A file read already in flight must settle before closing the handle.
      try {
        await job.reading;
      } finally {
        await job.handle?.close();
      }
    }
  }

  bool _valid(_Upload job) =>
      identical(_active, job) && !job.done.isCompleted && job.current();

  /// Revoke immediately. A later grant must not resume a canceled send,
  /// including one waiting on a TDLib write acknowledgement.
  void checkCurrent() {
    final job = _active;
    if (job == null ||
        job.stopped ||
        job.finishing ||
        job.done.isCompleted ||
        job.current()) {
      return;
    }
    job.stopped = true;
    job.cancel();
    if (job.id != null) unawaited(_finish(job.id!, false));
  }

  void retire() {
    _active?.stopped = true;
    _active?.cancel();
    _active = null;
  }

  void observe(Map<String, dynamic> update) {
    final job = _active;
    final id = tdDecimalInt(update['generation_id']);
    if (id == null || id == 0) return;
    if (update['@type'] == 'updateFileGenerationStop') {
      if (job?.id == id && !job!.finishing) {
        job.stopped = true;
        job.cancel();
      }
      return;
    }
    final token = update['conversion'];
    if (token is! String ||
        (!token.startsWith(_voice) && !token.startsWith(_file))) {
      return;
    }
    if (job?.id == id) return;
    if (job == null ||
        job.conversion != token ||
        job.id != null ||
        job.size == 0 ||
        !_valid(job)) {
      // A restarted or retired session cannot replay a previous preview.
      unawaited(_finish(id, false));
      return;
    }
    job.id = id;
    job.started.complete(true);
    unawaited(_copy(job, id));
  }

  Future<void> _copy(_Upload job, int id) async {
    var offset = 0;
    var copied = false;
    try {
      while (offset < job.size && _valid(job)) {
        final count = min(job.size - offset, 32768);
        final pending = job.handle!.read(count);
        job.reading = pending;
        final chunk = await pending;
        job.reading = null;
        if (!_valid(job) || chunk.length != count) break;
        final reply = await engine.send({
          '@type': 'writeGeneratedFilePart',
          'generation_id': id.toString(),
          'offset': offset,
          'data': base64Encode(chunk),
        }, timeout: _timeout);
        if (reply['@type'] != 'ok') break;
        offset += count;
      }
      copied = offset == job.size && _valid(job);
    } catch (_) {
      // An interrupted read or write must never produce a partial upload.
    } finally {
      job.reading = null;
    }
    if (job.stopped) return;
    job.finishing = true;
    final acknowledged = await _finish(id, copied);
    if (!job.done.isCompleted) job.done.complete(copied && acknowledged);
  }

  Future<bool> _finish(int id, bool copied) async {
    try {
      final result = await engine.send({
        '@type': 'finishFileGeneration',
        'generation_id': id.toString(),
        if (!copied)
          'error': {
            '@type': 'error',
            'code': 400,
            'message': 'Attachment unavailable',
          },
      }, timeout: _timeout);
      return result['@type'] == 'ok';
    } catch (_) {
      return false;
    }
  }
}

final class _Upload {
  _Upload(this.conversion, this.current, this.chatId);
  final int chatId;
  final String conversion;
  final bool Function() current;
  final started = Completer<bool>();
  final done = Completer<bool>();
  int? id;
  RandomAccessFile? handle;
  Future<List<int>>? reading;
  int size = 0;
  bool stopped = false;
  bool finishing = false;
  void cancel() {
    if (!started.isCompleted) started.complete(false);
    if (!done.isCompleted) done.complete(false);
  }
}

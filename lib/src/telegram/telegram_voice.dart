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

typedef TelegramUploadInput = ({String path, String name, FileStat snapshot});

/// One generated send at a time for this login. Read only the chosen
/// handle. No paths supplied by TDLib are used for file I/O.
final class TelegramGeneratedUploads {
  TelegramGeneratedUploads(this.engine);
  final TdEngine engine;
  List<_Upload>? _active;
  int? get activeChat => _active?.first.chatId;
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
    _validateName(name);
    return _generate(
      chatId: chatId,
      path: path,
      name: name,
      current: current,
      submit: submit,
    );
  }

  static void _validateName(String name) {
    if (name.trim().isEmpty ||
        name == '.' ||
        name == '..' ||
        name.length > 255 ||
        RegExp(r'[\\/:\x00-\x1f\x7f]').hasMatch(name)) {
      throw ArgumentError('Invalid Telegram filename.');
    }
  }

  /// A bounded batch with individual, non-reusable conversion identities.
  /// No generation is accepted until every selected handle is verified.
  Future<TelegramDelivery> album({
    required List<TelegramUploadInput> files,
    required int chatId,
    required bool Function() current,
    required Future<TelegramDelivery> Function(
      List<Map<String, Object?>> sources,
    )
    submit,
  }) {
    if (files.length < 2 || files.length > 10) {
      throw ArgumentError('Invalid photo count.');
    }
    for (final file in files) {
      _validateName(file.name);
    }
    return _generateMany(
      inputs: [
        for (final file in files)
          (path: file.path, name: file.name, snapshot: file.snapshot),
      ],
      chatId: chatId,
      current: current,
      submit: submit,
      accepted: (result) =>
          result == TelegramDelivery.pending || result == TelegramDelivery.sent,
    );
  }

  Future<T> _generate<T>({
    required int chatId,
    required String path,
    required String name,
    int? voiceSize,
    required bool Function() current,
    required Future<T> Function(Map<String, Object?> source) submit,
  }) => _generateMany(
    inputs: [(path: path, name: name, snapshot: null)],
    voiceSize: voiceSize,
    chatId: chatId,
    current: current,
    submit: (sources) => submit(sources.single),
  );

  Future<T> _generateMany<T>({
    required List<({String path, String name, FileStat? snapshot})> inputs,
    required int chatId,
    int? voiceSize,
    required bool Function() current,
    required Future<T> Function(List<Map<String, Object?>> sources) submit,
    bool Function(T result)? accepted,
  }) async {
    if (!current() || _active != null) {
      throw StateError('Telegram upload unavailable.');
    }
    final random = Random.secure();
    final prefix = voiceSize == null ? _file : _voice;
    final jobs = _active = [
      for (var i = 0; i < inputs.length; i++)
        _Upload(
          prefix +
              base64UrlEncode(List.generate(18, (_) => random.nextInt(256))),
          current,
          chatId,
        ),
    ];
    try {
      final sources = <Map<String, Object?>>[];
      for (final (i, input) in inputs.indexed) {
        final job = jobs[i];
        final file = File(input.path);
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
        if (input.snapshot case final prior?) {
          final fresh = await file.stat();
          if (size != prior.size ||
              size > 10 * 1024 * 1024 ||
              fresh.type != FileSystemEntityType.file ||
              fresh.size != size ||
              fresh.modified != prior.modified ||
              fresh.changed != prior.changed) {
            throw StateError('Photo changed.');
          }
        }
        if (voiceSize != null) {
          if (voiceSize != size ||
              ascii.decode(await handle.read(4), allowInvalid: true) !=
                  'OggS') {
            throw StateError('Recording changed.');
          }
          await handle.setPosition(0);
        }
        if (!_valid(job)) throw StateError('Telegram upload retired.');
        sources.add({
          '@type': 'inputFileGenerated',
          'original_path': input.name,
          'conversion': job.conversion,
          'expected_size': size,
        });
      }
      for (final (i, job) in jobs.indexed) {
        job.size = sources[i]['expected_size'] as int;
      }
      final result = await submit(sources);
      if (accepted != null && !accepted(result)) return result;
      // A stopped or rejected slot cancels the rest immediately. TDLib
      // may schedule the files in any order.
      await Future.wait([
        for (final job in jobs) _completed(job),
      ], eagerError: true);
      return result;
    } finally {
      if (identical(_active, jobs)) {
        _active = null;
        _cancel(jobs);
      }
      // Settle all outstanding local reads before releasing owned copies.
      await Future.wait([for (final job in jobs) _close(job)]);
    }
  }

  Future<void> _completed(_Upload job) async {
    if (!await job.started.future.timeout(_timeout, onTimeout: () => false) ||
        !await job.done.future) {
      throw StateError('Telegram file generation failed.');
    }
  }

  static Future<void> _close(_Upload job) async {
    try {
      await job.reading;
    } finally {
      await job.handle?.close();
    }
  }

  bool _valid(_Upload job) =>
      _active?.contains(job) == true && !job.done.isCompleted && job.current();

  void _cancel(List<_Upload> jobs) {
    for (final job in jobs) {
      if (job.stopped || job.finishing || job.done.isCompleted) continue;
      job.stopped = true;
      job.cancel();
      if (job.id != null) unawaited(_finish(job.id!, false));
    }
  }

  /// Revoke immediately. A later grant must not resume a canceled send,
  /// including one waiting on a TDLib write acknowledgement.
  void checkCurrent() {
    final jobs = _active;
    if (jobs != null && !jobs.first.current()) _cancel(jobs);
  }

  void retire() {
    final jobs = _active;
    _active = null;
    if (jobs == null) return;
    for (final job in jobs) {
      job.stopped = true;
      job.cancel();
    }
  }

  void observe(Map<String, dynamic> update) {
    final id = tdDecimalInt(update['generation_id']);
    if (id == null || id == 0) return;
    final jobs = _active;
    final previous = jobs?.where((entry) => entry.id == id).firstOrNull;
    if (update['@type'] == 'updateFileGenerationStop') {
      if (previous != null && !previous.finishing) {
        previous.stopped = true;
        previous.cancel();
      }
      return;
    }
    final token = update['conversion'];
    if (token is! String ||
        (!token.startsWith(_voice) && !token.startsWith(_file))) {
      return;
    }
    if (previous != null) return;
    final job = jobs?.where((entry) => entry.conversion == token).singleOrNull;
    if (job == null || job.id != null || job.size == 0 || !_valid(job)) {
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

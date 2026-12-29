import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';

typedef _Native =
    Int32 Function(
      Pointer<Uint16>,
      Size,
      Pointer<Uint16>,
      Size,
      Pointer<Uint16>,
      Size,
    );
typedef _Apply =
    int Function(
      Pointer<Uint16>,
      int,
      Pointer<Uint16>,
      int,
      Pointer<Uint16>,
      int,
    );

/// Literal rule data only. The permission and custom-plugin boundaries stay
/// in TelegramMods. The original host casing preserves the deployed behavior.
final class TelegramRules {
  TelegramRules._(List<String> words, List<(String, String)> replacements)
    : _words = List.unmodifiable(words),
      _lower = [for (final word in words) word.toLowerCase()],
      _replacements = List.unmodifiable(replacements);

  static const _limit = 64 * 1024;
  static final _native = _load();
  static bool get native => _native != null;

  static _Apply? _load() {
    const symbol = 'conest_telegram_rules_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Apply>(symbol);
  }

  final List<String> _words;
  final List<String> _lower;
  final List<(String, String)> _replacements;
  late final Uint16List? _wire = _encode();

  static bool _same<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static TelegramRules prepare(
    TelegramRules? previous,
    List<String> words, [
    List<(String, String)> replacements = const [],
  ]) {
    if (previous != null &&
        _same(previous._words, words) &&
        _same(previous._replacements, replacements)) {
      return previous;
    }
    return TelegramRules._(words, replacements);
  }

  Uint16List? _encode() {
    if (_lower.length > 200 || _replacements.length > 100) return null;
    final result = <int>[_lower.length];
    bool append(String value) {
      if (value.length > 200) return false;
      result.add(value.length);
      result.addAll(value.codeUnits);
      return true;
    }

    for (final word in _lower) {
      if (word.isEmpty || !append(word)) return null;
    }
    for (final (from, to) in _replacements) {
      final folded = to.toLowerCase();
      if (from.isEmpty ||
          folded.length != to.length ||
          to.contains('Σ') ||
          !append(from) ||
          !append(to) ||
          !append(folded)) {
        return null;
      }
    }
    return result.length <= _limit ? Uint16List.fromList(result) : null;
  }

  String? apply(String text) {
    if (text.isEmpty) return _lower.contains('') ? null : text;
    final folded = text.toLowerCase();
    final transform = _replacements.isNotEmpty && folded.length == text.length;
    final native = _native;
    final wire = native == null ? null : _wire;
    if (native == null ||
        wire == null ||
        folded.length > _limit ||
        (transform && text.contains('Σ'))) {
      return _legacy(text, folded);
    }
    return using((arena) {
      final n = folded.length;
      final size = transform ? n * 2 : n;
      final input = arena<Uint16>(size);
      final raw = input.asTypedList(size);
      raw.setRange(0, n, folded.codeUnits);
      if (transform) raw.setRange(n, size, text.codeUnits);
      final program = arena<Uint16>(wire.length);
      program.asTypedList(wire.length).setAll(0, wire);
      var capacity = transform ? 4096 : 0;
      for (var attempt = 0; attempt < 2; attempt++) {
        final output = capacity == 0
            ? nullptr.cast<Uint16>()
            : arena<Uint16>(capacity);
        final length = native(input, n, program, wire.length, output, capacity);
        if (length == -3) return text;
        if (length < 0 || length > _limit || !transform) return null;
        if (length <= capacity) {
          return String.fromCharCodes(output.asTypedList(length));
        }
        capacity = length;
      }
      return null;
    });
  }

  String? _legacy(String text, String folded) {
    if (_lower.any(folded.contains)) return null;
    var current = text;
    var lower = folded;
    for (final (from, to) in _replacements) {
      if (from.isEmpty) return null;
      if (lower.length != current.length) break;
      var start = 0;
      final output = StringBuffer();
      while (true) {
        final at = lower.indexOf(from, start);
        if (at < 0) break;
        if (output.length + at - start + to.length > _limit) return null;
        output
          ..write(current.substring(start, at))
          ..write(to);
        start = at + from.length;
      }
      if (start == 0) continue;
      if (output.length + current.length - start > _limit) return null;
      output.write(current.substring(start));
      current = output.toString();
      lower = current.toLowerCase();
    }
    return current;
  }
}

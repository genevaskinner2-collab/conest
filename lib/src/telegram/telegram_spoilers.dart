import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';

typedef _Native = Int32 Function(Pointer<Uint16>, Size, Pointer<Uint32>, Size);
typedef _Merge = int Function(Pointer<Uint16>, int, Pointer<Uint32>, int);
typedef _Range = (int, int);

/// TDLib counts UTF-16 code units. Retain the original only for a deliberate
/// reveal, local filtering, or a spoiler-aware edit. The ordinary text is
/// safe for previews, search, translation, exports and relayed copies.
final class TelegramSpoilers {
  TelegramSpoilers._(this.original, this._ranges);
  final String original;
  final List<_Range> _ranges;
  static const _placeholder = '•••';
  static final _native = _load('conest_telegram_spoilers_v1');
  static final _create = _load('conest_telegram_spoiler_create_v1');
  static bool get native => _native != null;
  static bool get nativeCreate => _create != null;
  static _Merge? _load(String symbol) {
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Merge>(symbol, isLeaf: true);
  }

  static const noPreview = {'@type': 'linkPreviewOptions', 'is_disabled': true};

  /// Hidden sections must be nonempty. Optional visible sections are
  /// separated by line breaks and never share entities with hidden text.
  static TelegramSpoilers? compose(List<String> input) {
    if (input.length < 3 ||
        input.length > 17 ||
        input.length.isEven ||
        input.any((s) => s.length > 4096)) {
      return null;
    }
    final parts = [for (final part in input) part.trim()];
    final text = parts.where((s) => s.isNotEmpty).join('\n');
    if (text.isEmpty || text.length > 4096) return null;
    final native = _create;
    final ranges = <_Range>[];
    if (native != null) {
      final ok = using((arena) {
        final code = arena<Uint16>(text.length);
        code.asTypedList(text.length).setAll(0, text.codeUnits);
        final sizes = arena<Uint32>(parts.length);
        for (final (i, section) in parts.indexed) {
          sizes[i] = section.length;
        }
        final count = native(code, text.length, sizes, parts.length);
        if (count != parts.length ~/ 2) return false;
        for (var i = 0; i < count; i++) {
          ranges.add((sizes[i * 2], sizes[i * 2 + 1]));
        }
        return true;
      });
      if (!ok) return null;
    } else {
      var at = 0;
      for (final (i, part) in parts.indexed) {
        if (part.isEmpty) {
          if (i.isOdd) return null;
          continue;
        }
        for (final c in part.runes) {
          if (c < 32 && c != 10 ||
              c >= 127 && c <= 159 ||
              c >= 0x2028 && c <= 0x202e ||
              c >= 0x2066 && c <= 0x2069 ||
              c >= 0xd800 && c <= 0xdfff) {
            return null;
          }
        }
        if (at != 0) at++;
        if (i.isOdd) ranges.add((at, part.length));
        at += part.length;
      }
    }
    return TelegramSpoilers._(text, ranges);
  }

  Map<String, Object?> get formatted => {
    '@type': 'formattedText',
    'text': original,
    'entities': [
      for (final (offset, length) in _ranges)
        {
          '@type': 'textEntity',
          'offset': offset,
          'length': length,
          'type': {'@type': 'textEntityTypeSpoiler'},
        },
    ],
  };

  String get masked {
    final text = StringBuffer();
    var start = 0;
    for (final (offset, length) in _ranges) {
      text.write(original.substring(start, offset));
      text.write(_placeholder);
      start = offset + length;
    }
    text.write(original.substring(start));
    return text.toString();
  }

  static TelegramSpoilers? parse(String text, Object? entities) {
    if (text.isEmpty || entities == null) return null;
    TelegramSpoilers conceal() => TelegramSpoilers._(text, [(0, text.length)]);
    if (entities is! List || entities.length > 1024 || text.length > 20000) {
      return conceal();
    }
    final spans = <_Range>[];
    for (final entity in entities) {
      final type = entity is Map ? entity['type'] : null;
      if (entity is! Map || type is! Map || type['@type'] is! String) {
        return conceal();
      }
      if (type['@type'] != 'textEntityTypeSpoiler') continue;
      final offset = entity['offset'];
      final length = entity['length'];
      if (offset is! int ||
          length is! int ||
          offset < 0 ||
          length <= 0 ||
          offset > text.length ||
          length > text.length ||
          spans.length >= 256) {
        return conceal();
      }
      spans.add((offset, length));
    }
    if (spans.isEmpty) return null;
    final merged = _merge(text, spans);
    return merged == null ? conceal() : TelegramSpoilers._(text, merged);
  }

  static List<_Range>? _merge(String text, List<_Range> spans) {
    final native = _native;
    if (native != null) {
      return using((arena) {
        final input = arena<Uint16>(text.length);
        input.asTypedList(text.length).setAll(0, text.codeUnits);
        final ranges = arena<Uint32>(spans.length * 2);
        for (final (i, span) in spans.indexed) {
          ranges[i * 2] = span.$1;
          ranges[i * 2 + 1] = span.$2;
        }
        final count = native(input, text.length, ranges, spans.length);
        if (count < 1 || count > spans.length) return null;
        return [
          for (var i = 0; i < count; i++) (ranges[i * 2], ranges[i * 2 + 1]),
        ];
      });
    }
    bool split(int at) =>
        at > 0 &&
        at < text.length &&
        text.codeUnitAt(at - 1) & 0xfc00 == 0xd800 &&
        text.codeUnitAt(at) & 0xfc00 == 0xdc00;
    spans.sort((a, b) => a.$1.compareTo(b.$1));
    final result = <_Range>[];
    for (final (offset, length) in spans) {
      final end = offset + length;
      if (end > text.length || split(offset) || split(end)) return null;
      final prior = result.lastOrNull;
      if (prior != null && offset <= prior.$1 + prior.$2) {
        if (end > prior.$1 + prior.$2) result.last = (prior.$1, end - prior.$1);
      } else {
        result.add((offset, length));
      }
    }
    return result;
  }

  /// A malformed preview conceals the entire text when reading. That
  /// fallback is never an acknowledgement of a successful spoiler send.
  bool matchesEntities(Object? entities) {
    if (entities is! List || entities.length > 1024) return false;
    final expected = _ranges.toSet();
    for (final entity in entities) {
      final type = entity is Map ? entity['type'] : null;
      if (entity is! Map ||
          entity['@type'] != 'textEntity' ||
          type is! Map ||
          type['@type'] is! String) {
        return false;
      }
      if (type['@type'] != 'textEntityTypeSpoiler') continue;
      final offset = entity['offset'];
      final length = entity['length'];
      if (offset is! int ||
          length is! int ||
          !expected.remove((offset, length))) {
        return false;
      }
    }
    return expected.isEmpty;
  }

  bool same(TelegramSpoilers? other) {
    if (identical(this, other)) return true;
    if (other == null ||
        other.original != original ||
        other._ranges.length != _ranges.length) {
      return false;
    }
    for (var i = 0; i < _ranges.length; i++) {
      if (_ranges[i] != other._ranges[i]) return false;
    }
    return true;
  }

  /// Even sections are ordinary text. Odd sections are always hidden.
  List<String> sections() {
    final result = <String>[];
    var start = 0;
    for (final (offset, length) in _ranges) {
      result.add(original.substring(start, offset));
      result.add(original.substring(offset, offset + length));
      start = offset + length;
    }
    return result..add(original.substring(start));
  }

  TelegramSpoilerEdit? edit(List<String> sections) {
    if (sections.length != 2 * _ranges.length + 1) return null;
    final text = StringBuffer();
    final ranges = <_Range>[];
    for (final (index, part) in sections.indexed) {
      if (text.length + part.length > 4096) return null;
      if (index.isOdd && part.isNotEmpty) {
        ranges.add((text.length, part.length));
      }
      text.write(part);
    }
    final value = text.toString();
    final merged = ranges.isEmpty ? const <_Range>[] : _merge(value, ranges);
    return merged == null
        ? null
        : TelegramSpoilerEdit._(
            this,
            value,
            merged.isEmpty ? null : TelegramSpoilers._(value, merged),
          );
  }
}

final class TelegramSpoilerEdit {
  const TelegramSpoilerEdit._(this.source, this.text, this.updated);
  final TelegramSpoilers source;
  final String text;
  final TelegramSpoilers? updated;
  Map<String, Object?> get formatted =>
      updated?.formatted ??
      {'@type': 'formattedText', 'text': text, 'entities': const []};
}

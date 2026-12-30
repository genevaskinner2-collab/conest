import 'package:flutter/services.dart';

/// Match the UTF-16 limits used at submission. A new message trims each
/// section and inserts line breaks. Editing preserves the exact source.
TextInputFormatter telegramSectionLimit(
  List<String> parts,
  int index, {
  required bool composing,
}) {
  return TextInputFormatter.withFunction((before, after) {
    if (index >= parts.length) return before;
    if (after.text == before.text) return after;
    if (after.text.length > 4096) {
      return after.text.length < before.text.length ? after : before;
    }
    if (!composing && after.text.length <= before.text.length) return after;
    var used = 0;
    for (var i = 0; i < parts.length; i++) {
      final raw = i == index ? after.text : parts[i];
      final length = composing ? raw.trim().length : raw.length;
      if (length == 0) continue;
      if (composing && used > 0) used++;
      used += length;
      if (used > 4096) return before;
    }
    return after;
  });
}

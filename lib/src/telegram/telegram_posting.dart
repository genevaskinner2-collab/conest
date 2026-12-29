import 'dart:ffi';

import 'telegram_native.dart';

typedef _Native = Uint16 Function(Uint16, Uint8, Uint16, Uint8, Uint8);
typedef _Posting = int Function(int, int, int, int, int);

/// TDLib sends default chat permissions and current-account status in
/// separate objects. Recompute grants only on fresh authority.
abstract final class TelegramPosting {
  static const basic = 1;
  static const photos = 2;
  static const videos = 4;
  static const documents = 8;
  static const voice = 16;
  static const audio = 32;
  static const other = 64;
  static const reactions = 128;
  static const videoNotes = 256;
  static const polls = 512;
  static const all = 1023;

  static final _native = _load();
  static bool get native => _native != null;
  static _Posting? _load() {
    const symbol = 'conest_telegram_posting_v2';
    final library = telegramNativeLibrary;
    // Early v2 binaries only understood the nine non-poll bits.
    if (library == null ||
        !library.providesSymbol(symbol) ||
        !library.providesSymbol('conest_telegram_poll_v1')) {
      return null;
    }
    return library.lookupFunction<_Native, _Posting>(symbol, isLeaf: true);
  }

  static int mask(Object? permissions, {bool personal = false}) {
    if (permissions is! Map) return personal ? 0 : all & ~(videoNotes | polls);
    final strict = personal || permissions['@type'] == 'chatPermissions';
    bool allows(String field) =>
        strict ? permissions[field] == true : permissions[field] != false;
    return (allows('can_send_basic_messages') ? basic : 0) |
        (allows('can_send_photos') ? photos : 0) |
        (allows('can_send_videos') ? videos : 0) |
        (permissions['can_send_video_notes'] == true ? videoNotes : 0) |
        (permissions['can_send_polls'] == true ? polls : 0) |
        (allows('can_send_documents') ? documents : 0) |
        (allows('can_send_voice_notes') ? voice : 0) |
        (allows('can_send_audios') ? audio : 0) |
        (allows('can_send_other_messages') ? other : 0) |
        (allows('can_react_to_messages') ? reactions : 0);
  }

  static int decide(
    int defaults, {
    required bool channel,
    int role = 5,
    int personal = 0,
    bool publisher = false,
  }) {
    if (defaults < 0 ||
        defaults > all ||
        personal < 0 ||
        personal > all ||
        role < 0 ||
        role > 5) {
      return 0;
    }
    final decide = _native;
    if (decide != null) {
      return decide(
        defaults,
        role,
        personal,
        channel ? 1 : 0,
        publisher ? 1 : 0,
      );
    }
    final result = switch (role) {
      1 || 5 => defaults,
      2 => defaults & personal,
      3 || 4 => all,
      _ => 0,
    };
    if (channel && !(role == 4 || role == 3 && publisher)) {
      return result & defaults & reactions;
    }
    return result & basic == 0 ? result & reactions : result;
  }
}

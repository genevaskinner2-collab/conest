import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'telegram_download.dart';
import 'telegram_native.dart';

typedef _Native = Uint8 Function(Pointer<Uint8>, Size, Int64);
typedef _Inspect = int Function(Pointer<Uint8>, int, int);

/// Feed the local player only a supported stream inside this account.
/// A filename or an audio MIME declaration is insufficient.
abstract final class TelegramAudio {
  static final _inspect = _load();
  static bool get native => _inspect != null;
  static bool get supported => Platform.isAndroid || Platform.isWindows;

  static _Inspect? _load() {
    const symbol = 'conest_telegram_audio_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Inspect>(symbol, isLeaf: true);
  }

  static Future<String?> localPath(String root, String path) async {
    final local = await TelegramDownload.localPath(root, path);
    if (local == null) return null;
    final expected = switch (p.extension(local).toLowerCase()) {
      '.ogg' || '.opus' => 1,
      '.wav' => 2,
      '.flac' => 3,
      '.mp3' => 4,
      _ => 0,
    };
    if (expected == 0) return null;
    final file = await File(local).open();
    try {
      final length = await file.length();
      var remaining = length;
      var header = await file.read(min(remaining, 4096));
      if (expected == 4 && header.length >= 10 && _tag(header, 0, 'ID3')) {
        // ID3v2 uses a 28-bit syncsafe size. Seek past the tag instead of
        // allocating or parsing album artwork and text.
        if (header[3] < 2 || header[3] > 4 || header[4] == 255) return null;
        var size = 0;
        for (var i = 6; i < 10; i++) {
          if (header[i] > 127) return null;
          size = (size << 7) | header[i];
        }
        final offset =
            10 + size + (header[3] == 4 && header[5] & 16 != 0 ? 10 : 0);
        if (offset >= length) return null;
        remaining -= offset;
        await file.setPosition(offset);
        header = await file.read(min(remaining, 4096));
      }
      if (inspect(header, remaining) != expected ||
          await file.length() != length) {
        return null;
      }
    } finally {
      await file.close();
    }
    return await TelegramDownload.localPath(root, path) == local ? local : null;
  }

  static bool _tag(Uint8List header, int offset, String tag) {
    if (offset + tag.length > header.length) return false;
    for (var i = 0; i < tag.length; i++) {
      if (header[offset + i] != tag.codeUnitAt(i)) return false;
    }
    return true;
  }

  static int inspect(Uint8List header, int total) {
    if (header.length < 12 || header.length > 4096 || header.length > total) {
      return 0;
    }
    final native = _inspect;
    if (native != null) {
      return using((arena) {
        final input = arena<Uint8>(header.length);
        input.asTypedList(header.length).setAll(0, header);
        return native(input, header.length, total);
      });
    }
    final data = ByteData.sublistView(header);
    int le16(int offset) => data.getUint16(offset, Endian.little);
    int le32(int offset) => data.getUint32(offset, Endian.little);
    if (_tag(header, 0, 'OggS') &&
        header.length >= 28 &&
        header[4] == 0 &&
        header[5] == 2 &&
        header[26] > 0) {
      final at = 27 + header[26];
      final size = header[27];
      if (at + size > header.length) return 0;
      final opus =
          size >= 19 &&
          _tag(header, at, 'OpusHead') &&
          header[at + 8] == 1 &&
          header[at + 9] >= 1 &&
          header[at + 9] <= 8;
      final vorbis =
          size >= 30 &&
          _tag(header, at, '\x01vorbis\x00\x00\x00\x00') &&
          header[at + 11] >= 1 &&
          header[at + 11] <= 8;
      return opus || vorbis ? 1 : 0;
    }
    if (_tag(header, 0, 'RIFF') &&
        header.length >= 44 &&
        _tag(header, 8, 'WAVEfmt ') &&
        le32(16) >= 16 &&
        le32(16) <= 40 &&
        (le16(20) == 1 || le16(20) == 3) &&
        le16(22) >= 1 &&
        le16(22) <= 8 &&
        le32(24) >= 8000 &&
        le32(24) <= 384000 &&
        const {8, 16, 24, 32}.contains(le16(34)) &&
        le32(4) + 8 == total) {
      return 2;
    }
    if (_tag(header, 0, 'fLaC') &&
        header.length >= 42 &&
        header[4] & 127 == 0 &&
        header[5] == 0 &&
        header[6] == 0 &&
        header[7] == 34 &&
        data.getUint16(8) >= 16 &&
        (header[18] != 0 || header[19] != 0 || header[20] >= 16)) {
      return 3;
    }
    if (header[0] != 255 || header[1] & 254 != 250) return 0;
    final kbps = const [
      0,
      32,
      40,
      48,
      56,
      64,
      80,
      96,
      112,
      128,
      160,
      192,
      224,
      256,
      320,
      0,
    ][header[2] >> 4];
    final rate = const [44100, 48000, 32000, 0][(header[2] >> 2) & 3];
    if (kbps == 0 || rate == 0) return 0;
    final at = (144000 * kbps ~/ rate) + ((header[2] >> 1) & 1);
    if (header.length < at + 4 ||
        header[at] != 255 ||
        header[at + 1] & 254 != 250 ||
        header[at + 2] & 12 != header[2] & 12 ||
        header[at + 2] >> 4 == 0 ||
        header[at + 2] >> 4 > 14) {
      return 0;
    }
    return 4;
  }
}

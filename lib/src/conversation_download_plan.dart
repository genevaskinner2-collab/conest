part of 'automatic_downloads.dart';

typedef _Native =
    Int32 Function(
      Uint64,
      Int64,
      Uint8,
      Uint8,
      Uint8,
      Uint32,
      Uint32,
      Uint32,
      Uint32,
      Uint32,
    );
typedef _Call = int Function(int, int, int, int, int, int, int, int, int, int);
final _native = _load();
bool get nativeConversationDownloadAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_download_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    final audio = _mimePrefix('Audio/');
    if (call(audio, 4, 3, 0, 112, 1, 2, 3, 4, 5) != 11 ||
        call(audio, 4, 3, 0, 113, 1, 2, 3, 4, 5) != 2 ||
        call(audio, 4, 3, 0, 115, 1, 2, 3, 4, 5) != 12 ||
        call(0, 1, 4, 0, 16, 0, 0, 0, 0, 0) != -1) {
      throw StateError('Automatic download ABI mismatch.');
    }
    return call;
  }
  return null;
}

// All recognized top-level types occupy exactly six ASCII bytes including
// the slash. Never copy a descriptor, media name or payload into native memory.
int _mimePrefix(String value) {
  if (value.length < 6) return 0;
  var prefix = 0;
  for (var i = 0; i < 6; i++) {
    var byte = value.codeUnitAt(i);
    if (byte > 127) {
      // Some old descriptors contain a dotted capital I. Preserve Dart's
      // fold to ASCII in configured policies without turning the original
      // prefix into an exact lowercase legacy match.
      final folded = String.fromCharCode(byte).toLowerCase();
      if (folded.length != 1) return 0;
      final lower = folded.codeUnitAt(0);
      if (lower < 97 || lower > 122) return 0;
      byte = lower - 32;
    }
    prefix |= byte << (8 * i);
  }
  return prefix;
}

int _downloadDecision({
  required String mimeType,
  required int sizeBytes,
  required bool verifiedContact,
  AutomaticDownloads? profile,
  int preset = 3,
  int network = 0,
  bool voice = false,
  bool asFile = false,
  bool group = false,
  bool lan = false,
}) {
  if (preset < 0 || preset > 3 || network < 0 || network > 3) {
    return DownloadCategory.file.index;
  }
  final call = _native;
  if (call != null) {
    final limits = group ? profile?._groups : profile?._direct;
    final decision = call(
      _mimePrefix(mimeType),
      sizeBytes,
      preset,
      network,
      (voice ? 1 : 0) |
          (asFile ? 2 : 0) |
          (group ? 4 : 0) |
          (lan ? 8 : 0) |
          (verifiedContact ? 16 : 0) |
          (profile != null ? 32 : 0) |
          (profile?.enabled == true ? 64 : 0),
      limits?[0] ?? 0,
      limits?[1] ?? 0,
      limits?[2] ?? 0,
      limits?[3] ?? 0,
      limits?[4] ?? 0,
    );
    if (decision < 0 || decision > 12 || decision & 7 > 4) {
      throw StateError('Invalid automatic download result.');
    }
    return decision;
  }

  // Compatibility with binaries predating combined download admission.
  final type = mimeType.toLowerCase();
  final category = asFile
      ? DownloadCategory.file
      : voice
      ? DownloadCategory.voice
      : type.startsWith('image/')
      ? DownloadCategory.photo
      : type.startsWith('video/')
      ? DownloadCategory.video
      : type.startsWith('audio/')
      ? DownloadCategory.music
      : DownloadCategory.file;
  final int limit;
  if (!verifiedContact || sizeBytes <= 0) {
    return category.index;
  } else if (group && profile == null) {
    return category.index | 8;
  } else if (network == 3) {
    return category.index;
  } else if (profile != null && (network == 0 || (group && lan))) {
    limit = profile.enabled ? profile.limit(category, group: group) : 0;
  } else {
    final kind = mimeType.startsWith('image/')
        ? 0
        : mimeType.startsWith('video/')
        ? 1
        : mimeType.startsWith('audio/')
        ? 2
        : 3;
    final mib = switch ((preset, network)) {
      (0, 0) => const [2, 0, 2, 1],
      (1, 0) => const [10, 20, 10, 5],
      (1, 1) => const [2, 5, 5, 1],
      (2, 0) => const [50, 100, 50, 50],
      (2, 1) => const [10, 20, 20, 10],
      (2, 2) => const [1, 0, 0, 0],
      _ => const [0, 0, 0, 0],
    };
    limit = mib[kind] * AutomaticDownloads._mib;
  }
  return category.index | (sizeBytes <= limit ? 8 : 0);
}

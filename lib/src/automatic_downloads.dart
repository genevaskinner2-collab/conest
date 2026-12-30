import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

part 'conversation_download_plan.dart';

/// The wire descriptor distinguishes voice notes from ordinary audio. Treat
/// media explicitly sent as a document as a file, irrespective of its suffix.
enum DownloadCategory { photo, video, voice, music, file }

/// Per-device limits on automatic admission, never an exception to transport,
/// membership, trust, size or free-space restrictions. A zero limit is manual.
class AutomaticDownloads {
  const AutomaticDownloads._(this.enabled, this._direct, this._groups);

  static const _mib = 1024 * 1024;
  static const maxBytes = 2048 * _mib;

  // Android high Wi-Fi fallback. Conest receives original images rather than
  // a server-sized preview, so enforce the preset's photo byte limit too.
  static const _mobile = [1 * _mib, 15 * _mib, 512 * 1024, 3 * _mib, 3 * _mib];
  // Desktop downloads photos and ordinary files. Autoplay/streaming of
  // voice, music and video does not mean downloading the entire document.
  static const _desktop = [8 * _mib, 0, 0, 0, 8 * _mib];
  static const mobile = AutomaticDownloads._(true, _mobile, _mobile);
  static const desktop = AutomaticDownloads._(true, _desktop, _desktop);

  final bool enabled;
  final List<int> _direct;
  final List<int> _groups;

  int limit(DownloadCategory category, {required bool group}) =>
      (group ? _groups : _direct)[category.index];

  AutomaticDownloads withEnabled(bool value) =>
      AutomaticDownloads._(value, _direct, _groups);

  AutomaticDownloads withLimit(
    DownloadCategory category,
    int bytes, {
    required bool group,
  }) {
    RangeError.checkValueInInterval(bytes, 0, maxBytes, 'bytes');
    final changed = List<int>.of(group ? _groups : _direct)
      ..[category.index] = bytes;
    return AutomaticDownloads._(
      enabled,
      group ? _direct : changed,
      group ? changed : _groups,
    );
  }

  static DownloadCategory categoryFor({
    required String mimeType,
    required bool voice,
    required bool asFile,
  }) =>
      DownloadCategory.values[_downloadDecision(
            mimeType: mimeType,
            sizeBytes: 0,
            verifiedContact: false,
            voice: voice,
            asFile: asFile,
          ) &
          7];

  /// Entry point for verified offers after any transport or group protocol
  /// restrictions. [preset] and [network] are the stored model enum indices.
  static bool admit({
    required AutomaticDownloads? profile,
    required int preset,
    required int network,
    required bool verifiedContact,
    required String mimeType,
    required int sizeBytes,
    bool voice = false,
    bool asFile = false,
    bool group = false,
    bool lan = false,
  }) =>
      _downloadDecision(
            profile: profile,
            preset: preset,
            network: network,
            verifiedContact: verifiedContact,
            mimeType: mimeType,
            sizeBytes: sizeBytes,
            voice: voice,
            asFile: asFile,
            group: group,
            lan: lan,
          ) &
          8 !=
      0;

  bool allows({
    required String mimeType,
    required int sizeBytes,
    required bool group,
    required bool voice,
    bool asFile = false,
  }) => admit(
    profile: this,
    preset: 3,
    network: 0,
    verifiedContact: true,
    mimeType: mimeType,
    sizeBytes: sizeBytes,
    group: group,
    voice: voice,
    asFile: asFile,
  );

  Map<String, Object> toJson() => {
    'enabled': enabled,
    for (final group in [false, true])
      group ? 'groups' : 'direct': {
        for (final kind in DownloadCategory.values)
          kind.name: limit(kind, group: group),
      },
  };

  /// No policy field means a legacy profile. A present but malformed field
  /// must not restore more generous defaults.
  factory AutomaticDownloads.fromJson(Object? value) {
    int read(Object? limits, String name) {
      final limit = limits is Map ? limits[name] : null;
      return limit is int && limit >= 0 && limit <= maxBytes ? limit : 0;
    }

    final map = value is Map ? value : const {};
    List<int> limits(String key) => [
      for (final kind in DownloadCategory.values) read(map[key], kind.name),
    ];
    return AutomaticDownloads._(
      map['enabled'] == true,
      limits('direct'),
      limits('groups'),
    );
  }
}

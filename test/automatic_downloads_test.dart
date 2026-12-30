import 'dart:convert';
import 'dart:io';

import 'package:conest/src/automatic_downloads.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mib = 1024 * 1024;
  test('automatic download backend matches the selected image', () {
    final mode = Platform.environment['CONEST_CONVERSATION_DOWNLOAD_NATIVE'];
    if (mode != null) {
      expect(mode, anyOf('0', '1'));
      expect(nativeConversationDownloadAvailable, mode == '1');
    }
    expect(
      AutomaticDownloads.categoryFor(
        mimeType: 'VIDEO/MP4',
        voice: false,
        asFile: false,
      ),
      DownloadCategory.video,
    );
  });

  test('automatic download metadata has priority over the MIME prefix', () {
    for (final (type, voice, file, expected) in [
      ('', false, false, DownloadCategory.file),
      ('video', false, false, DownloadCategory.file),
      ('audio/', false, false, DownloadCategory.music),
      ('IMAGE/JPEG', false, false, DownloadCategory.photo),
      ('İmage/PNG', false, false, DownloadCategory.photo),
      ('Audio/ogg', false, false, DownloadCategory.music),
      ('video/ogg', true, false, DownloadCategory.voice),
      ('Audio/ogg', true, true, DownloadCategory.file),
      ('image/jpeg', false, true, DownloadCategory.file),
      ('文档/档案', false, false, DownloadCategory.file),
    ]) {
      expect(
        AutomaticDownloads.categoryFor(
          mimeType: type,
          voice: voice,
          asFile: file,
        ),
        expected,
      );
    }
  });

  test('automatic download preserves exact preset caps on every link', () {
    const caps = [
      [
        [2, 0, 2, 1],
      ],
      [
        [10, 20, 10, 5],
        [2, 5, 5, 1],
      ],
      [
        [50, 100, 50, 50],
        [10, 20, 20, 10],
        [1, 0, 0, 0],
      ],
      <List<int>>[],
    ];
    for (final preset in AutoDownloadPreset.values) {
      final matrix = caps[preset.index];
      for (final network in NetworkCostClass.values) {
        final limits = network.index < matrix.length
            ? matrix[network.index]
            : const [0, 0, 0, 0];
        for (final (type, kind) in [
          ('image/png', 0),
          ('video/mp4', 1),
          ('audio/ogg', 2),
          ('text/plain', 3),
          ('IMAGE/png', 3),
          ('İmage/png', 3),
        ]) {
          final cap = limits[kind] * mib;
          for (final size in [-1, 0, 1, cap, cap + 1, 1 << 40]) {
            for (final verified in [true, false]) {
              expect(
                preset.allows(
                  mimeType: type,
                  sizeBytes: size,
                  network: network,
                  verifiedContact: verified,
                ),
                verified && size > 0 && size <= cap,
                reason: '$preset $network $type $size $verified',
              );
            }
          }
        }
      }
    }
  });

  test('automatic download separates group LAN, Wi-Fi and mobile limits', () {
    final limits = AutomaticDownloads.desktop
        .withLimit(DownloadCategory.video, 77, group: true)
        .withLimit(DownloadCategory.video, 76, group: false);
    bool admits(
      AutomaticDownloads? profile,
      NetworkCostClass network, {
      bool group = true,
      bool lan = false,
      bool verified = true,
      AutoDownloadPreset preset = AutoDownloadPreset.custom,
    }) => AutomaticDownloads.admit(
      profile: profile,
      preset: preset.index,
      network: network.index,
      verifiedContact: verified,
      mimeType: 'video/webm',
      sizeBytes: 77,
      group: group,
      lan: lan,
    );
    expect(admits(limits, NetworkCostClass.unmetered), isTrue);
    expect(admits(limits, NetworkCostClass.unmetered, group: false), isFalse);
    expect(admits(limits, NetworkCostClass.metered), isFalse);
    expect(admits(limits, NetworkCostClass.metered, lan: true), isTrue);
    expect(
      admits(limits, NetworkCostClass.metered, lan: true, group: false),
      isFalse,
    );
    expect(admits(limits, NetworkCostClass.offline, lan: true), isFalse);
    expect(
      admits(limits, NetworkCostClass.roaming, lan: true, verified: false),
      isFalse,
    );
    expect(
      admits(
        limits,
        NetworkCostClass.metered,
        preset: AutoDownloadPreset.medium,
      ),
      isTrue,
    );
    // Older group profiles only imposed the manifest restriction.
    expect(admits(null, NetworkCostClass.offline), isTrue);
    expect(admits(null, NetworkCostClass.offline, verified: false), isFalse);
    expect(admits(null, NetworkCostClass.offline, group: false), isFalse);
    final max = AutomaticDownloads.desktop.withLimit(
      DownloadCategory.file,
      AutomaticDownloads.maxBytes,
      group: false,
    );
    expect(
      max.allows(
        mimeType: 'application/octet-stream',
        sizeBytes: 1 << 31,
        group: false,
        voice: false,
      ),
      isTrue,
    );
  });

  bool allowed(
    AutomaticDownloads policy,
    String mime,
    int size, {
    bool voice = false,
    bool asFile = false,
    bool group = false,
  }) => policy.allows(
    mimeType: mime,
    sizeBytes: size,
    group: group,
    voice: voice,
    asFile: asFile,
  );

  test(
    'mobile Wi-Fi fallback uses original byte boundaries and voice metadata',
    () {
      const policy = AutomaticDownloads.mobile;
      for (final (mime, voice, bytes) in [
        ('image/jpeg', false, mib),
        ('video/mp4', false, 15 * mib),
        ('audio/ogg', true, mib ~/ 2),
        ('audio/ogg', false, 3 * mib),
        ('application/zip', false, 3 * mib),
      ]) {
        for (final group in [true, false]) {
          expect(
            allowed(policy, mime, bytes, voice: voice, group: group),
            isTrue,
          );
          expect(
            allowed(policy, mime, bytes + 1, voice: voice, group: group),
            isFalse,
          );
        }
      }
      expect(allowed(policy, 'video/mp4', 4 * mib, asFile: true), isFalse);
    },
  );

  test('desktop auto-download is separate from media streaming', () {
    const policy = AutomaticDownloads.desktop;
    for (final type in ['image/png', 'application/pdf']) {
      expect(allowed(policy, type, 8 * mib), isTrue);
      expect(allowed(policy, type, 8 * mib + 1), isFalse);
    }
    expect(allowed(policy, 'video/mp4', 10), isFalse);
    expect(allowed(policy, 'audio/ogg', 10, voice: true), isFalse);
    expect(allowed(policy, 'audio/mpeg', 10), isFalse);
    expect(allowed(policy, 'audio/mpeg', 10, asFile: true), isTrue);
  });

  test('device-local choices survive pause, storage and unrelated edits', () {
    const original = AutomaticDownloads.mobile;
    final edited = original
        .withLimit(DownloadCategory.file, 0, group: true)
        .withLimit(DownloadCategory.file, 100 * mib, group: false)
        .withEnabled(false);
    final prefs = GlobalConnectivityPreferences(
      automaticDownloads: edited,
    ).copyWith(storageReserveEnabled: false);
    final restored = GlobalConnectivityPreferences.fromJson(
      jsonDecode(jsonEncode(prefs.toJson())) as Map<String, dynamic>,
    );
    expect(restored.automaticDownloads!.enabled, isFalse);
    expect(allowed(restored.automaticDownloads!, 'text/plain', 10), isFalse);
    final enabled = restored.automaticDownloads!.withEnabled(true);
    expect(allowed(enabled, 'text/plain', 100 * mib), isTrue);
    expect(allowed(enabled, 'text/plain', 1, group: true), isFalse);
    expect(allowed(original, 'text/plain', 1, group: true), isTrue);
    expect(allowed(original, 'text/plain', 100 * mib), isFalse);
  });

  test(
    'missing policy is legacy and malformed limits never grant permission',
    () {
      final old = GlobalConnectivityPreferences.fromJson({
        'autoDownloadPreset': 'low',
      });
      expect(old.automaticDownloads, isNull);
      expect(old.autoDownloadPreset, AutoDownloadPreset.low);
      expect(old.toJson(), isNot(contains('automaticDownloads')));
      for (final bad in [null, true, 'broken', -1, 0, 3.5, 1 << 40]) {
        final policy = AutomaticDownloads.fromJson({
          'enabled': true,
          'direct': {'file': bad},
        });
        expect(allowed(policy, 'text/plain', 1), isFalse);
        expect(allowed(policy, 'text/plain', 0), isFalse);
        expect(allowed(policy, 'text/plain', 1, group: true), isFalse);
      }
      expect(
        () => AutomaticDownloads.mobile.withLimit(
          DownloadCategory.file,
          1 << 40,
          group: true,
        ),
        throwsRangeError,
      );
    },
  );
}

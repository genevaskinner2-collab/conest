import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

enum UpdateChannel {
  stable('stable'),
  nightly('nightly'),
  debug('debug'),
  canary('canary');

  const UpdateChannel(this.label);

  final String label;

  static UpdateChannel parse(String? value) {
    return switch (value?.trim().toLowerCase()) {
      'debug' => UpdateChannel.debug,
      'canary' => UpdateChannel.canary,
      'nightly' || 'beta' => UpdateChannel.nightly,
      _ => UpdateChannel.stable,
    };
  }
}

class ConestBuildInfo {
  ConestBuildInfo({
    required this.appName,
    required this.packageName,
    required this.version,
    required this.buildNumber,
    required this.channel,
    required this.isDebugBuild,
    this.buildTag,
    this.commit,
  });

  final String appName;
  final String packageName;
  final String version;
  final String buildNumber;
  final UpdateChannel channel;
  final bool isDebugBuild;
  final String? buildTag;
  final String? commit;

  String get channelLabel => channel.label;

  /// New features that are not on nightly yet are shown only on canary
  /// builds (and debug ones). A plain read of the channel this build was
  /// compiled for: not a setting, not remote, and not the update choice.
  bool get canaryFeatures =>
      channel == UpdateChannel.canary || channel == UpdateChannel.debug;

  /// Controls shipped on the December 27 canary are part of nightly too.
  /// Following a different update channel never changes installed features.
  bool get decemberFeatures => channel == UpdateChannel.nightly || canaryFeatures;

  String get displayVersion {
    final tag = buildTag?.trim();
    if (tag != null && tag.isNotEmpty) {
      return tag;
    }
    return version;
  }

  bool get hasExactReleaseTag {
    final tag = buildTag?.trim();
    return tag != null && tag.isNotEmpty;
  }

  /// Exact compatibility token for the automatic file battle-test protocol.
  /// Release channels deliberately return null: diagnostic offers must never
  /// auto-accept on stable/nightly installations.
  String? get debugProtocolId {
    if (channel != UpdateChannel.debug) return null;
    final exact = buildTag?.trim();
    final revision = commit?.trim();
    // A generic `flutter run` version is not an exact artifact identity: two
    // different worktrees can share the same package version. Keep automatic
    // acceptance disabled unless the build pipeline supplies both tokens.
    if (exact == null ||
        exact.isEmpty ||
        revision == null ||
        revision.isEmpty) {
      return null;
    }
    return '$exact@$revision';
  }

  static Future<ConestBuildInfo> load({
    Future<PackageInfo> Function()? packageInfoLoader,
  }) async {
    final packageInfo = await (packageInfoLoader ?? PackageInfo.fromPlatform)
        .call();
    const envTag = String.fromEnvironment('CONEST_BUILD_TAG');
    const envChannel = String.fromEnvironment('CONEST_BUILD_CHANNEL');
    const envCommit = String.fromEnvironment('CONEST_BUILD_COMMIT');
    final tag = envTag.trim();
    final commit = envCommit.trim();
    return ConestBuildInfo(
      appName: packageInfo.appName,
      packageName: packageInfo.packageName,
      version: packageInfo.version,
      buildNumber: packageInfo.buildNumber,
      channel: envChannel.trim().isNotEmpty
          ? UpdateChannel.parse(envChannel)
          : (kDebugMode ? UpdateChannel.debug : UpdateChannel.stable),
      isDebugBuild: kDebugMode,
      buildTag: tag.isEmpty ? null : tag,
      commit: commit.isEmpty ? null : commit,
    );
  }
}

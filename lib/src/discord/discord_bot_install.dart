import 'discord_api.dart' show isDiscordId;

/// Evidence from a bot-only check of the selected channel. The mask must
/// reflect effective channel access, including channel overrides.
typedef DiscordBotEvidence = ({
  String applicationId,
  String channelId,
  bool isBot,
  int permissions,
});

abstract interface class DiscordBotInstallPort {
  Future<void> openInvite(Uri invite);

  /// Returns null if the user did not complete installation.
  Future<DiscordBotEvidence?> checkChannel(String channelId);
}

enum DiscordInstallState {
  preview,
  opening,
  awaitingConfirmation,
  checking,
  rejected,
  failed,
  cancelled,
  complete,
}

/// One user-initiated attempt. Opening the invite does not prove installation.
/// This flow neither accepts credentials nor enables a carrier.
final class DiscordBotInstall {
  DiscordBotInstall({
    required this.applicationId,
    required this.channelId,
    required DiscordBotInstallPort port,
  }) : _port = port {
    for (final id in [applicationId, channelId]) {
      if (!isDiscordId(id) ||
          id.startsWith('0') ||
          BigInt.parse(id).bitLength > 64) {
        throw const FormatException('Invalid Discord ID');
      }
    }
  }

  static const viewChannel = 1 << 10;
  static const sendMessages = 1 << 11;
  static const readHistory = 1 << 16;
  static const requested = viewChannel | sendMessages | readHistory;

  final String applicationId;
  final String channelId;
  final DiscordBotInstallPort _port;
  DiscordInstallState _state = DiscordInstallState.preview;
  DiscordInstallState get state => _state;

  Future<void> open() async {
    if (_state != DiscordInstallState.preview) return;
    _state = DiscordInstallState.opening;
    try {
      await _port.openInvite(
        Uri.https('discord.com', '/oauth2/authorize', {
          'client_id': applicationId,
          'scope': 'bot',
          'permissions': requested.toString(),
        }),
      );
      if (_state != DiscordInstallState.cancelled) {
        _state = DiscordInstallState.awaitingConfirmation;
      }
    } on Exception {
      if (_state != DiscordInstallState.cancelled) {
        _state = DiscordInstallState.failed;
      }
    }
  }

  /// Discard evidence if the host can no longer accept this selection.
  /// A retry must fetch fresh evidence, even for the same channel.
  Future<bool> confirm({
    bool Function()? canCommit,
    void Function()? onConfirmed,
  }) async {
    if (_state != DiscordInstallState.awaitingConfirmation) return false;
    _state = DiscordInstallState.checking;
    try {
      final result = await _port.checkChannel(channelId);
      if (_state == DiscordInstallState.cancelled) return false;
      if (result == null ||
          !result.isBot ||
          result.applicationId != applicationId ||
          result.channelId != channelId ||
          result.permissions < 0 ||
          result.permissions & requested != requested) {
        _state = DiscordInstallState.rejected;
        return false;
      }
    } on Exception {
      if (_state != DiscordInstallState.cancelled) {
        _state = DiscordInstallState.failed;
      }
      return false;
    }
    if (canCommit != null && !canCommit()) {
      _state = DiscordInstallState.awaitingConfirmation;
      return false;
    }
    _state = DiscordInstallState.complete;
    onConfirmed?.call();
    return true;
  }

  void cancel() {
    if (_state != DiscordInstallState.complete) {
      _state = DiscordInstallState.cancelled;
    }
  }
}

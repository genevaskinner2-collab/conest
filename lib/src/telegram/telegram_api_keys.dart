/// The api_id and api_hash of Conest's own registration at
/// my.telegram.org, compiled in from build-time defines (CI secrets). They
/// are empty in builds without them, and then the Telegram client is
/// hidden. Never put another app's keys here: Telegram's API terms forbid
/// it and accounts get banned for it.
class TelegramApiKeys {
  const TelegramApiKeys(this.apiId, this.apiHash);

  final int apiId;
  final String apiHash;

  /// From `--dart-define=CONEST_TELEGRAM_API_ID=...` and
  /// `CONEST_TELEGRAM_API_HASH=...`.
  static TelegramApiKeys? fromEnvironment() => TelegramApiKeys.parse(
    const String.fromEnvironment('CONEST_TELEGRAM_API_ID'),
    const String.fromEnvironment('CONEST_TELEGRAM_API_HASH'),
  );

  /// The keys, or null when either is missing or malformed.
  static TelegramApiKeys? parse(String id, String hash) {
    // TDLib accepts a positive int32. Dart also parses hexadecimal,
    // signed and larger values that cannot be used for registration.
    final decimal = id.trim();
    if (!RegExp(r'^[0-9]{1,10}$').hasMatch(decimal)) return null;
    final apiId = int.parse(decimal);
    final apiHash = hash.trim();
    if (apiId <= 0 ||
        apiId > 0x7fffffff ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(apiHash)) {
      return null;
    }
    return TelegramApiKeys(apiId, apiHash);
  }
}

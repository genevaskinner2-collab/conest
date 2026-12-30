import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../bot_carrier_session.dart';
import '../carrier.dart';
import '../limits/network_limiter.dart';
import '../transport_models.dart';
import 'telegram_bot_api.dart';

/// Telegram messages hold 4096 characters: 2800 sealed bytes are 3755
/// characters in base64, and an envelope is at most 24 frames. Bigger
/// envelopes use other routes.
const CarrierFraming telegramFraming = CarrierFraming(
  maxSealedBytes: 64 * 1024,
  chunkBytes: 2800,
);

/// The bot a user made for Conest and told Conest the token of. The token
/// is a secret kept in the vault; the username is the address contacts use.
class TelegramBotConfig {
  const TelegramBotConfig({
    required this.token,
    required this.username,
    required this.botId,
  });

  final String token;

  /// Lower case, without "@".
  final String username;
  final int botId;

  Map<String, Object?> toJson() => {
    'token': token,
    'username': username,
    'botId': botId,
  };

  static TelegramBotConfig? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final token = json['token'];
    final username = json['username'];
    final botId = json['botId'];
    if (token is! String ||
        !isValidTelegramBotToken(token) ||
        username is! String ||
        !isValidTelegramBotUsername(username) ||
        botId is! int) {
      return null;
    }
    return TelegramBotConfig(token: token, username: username, botId: botId);
  }
}

bool isValidTelegramCarrierAddress(String address) =>
    isValidTelegramBotUsername(address);

/// Checks [token] with Telegram and returns the bot it belongs to.
Future<TelegramBotConfig> checkTelegramBot(
  String token,
  TelegramNetwork network,
) async {
  final trimmed = token.trim();
  if (!isValidTelegramBotToken(trimmed)) {
    throw ArgumentError('That is not a bot token (12345:ABC...).');
  }
  final api = network.botApi(trimmed);
  try {
    final me = await api.call('getMe');
    if (me is! Map ||
        me['is_bot'] != true ||
        me['id'] is! int ||
        (me['id'] as int) <= 0 ||
        me['username'] is! String) {
      throw StateError('Telegram did not describe a bot.');
    }
    final username = (me['username'] as String).toLowerCase();
    if (!isValidTelegramBotUsername(username)) {
      throw StateError('Telegram sent an unusable bot name.');
    }
    return TelegramBotConfig(
      token: trimmed,
      username: username,
      botId: me['id'] as int,
    );
  } on TelegramBotException catch (error) {
    if (error.unauthorized) {
      throw StateError('Telegram does not accept that bot token.');
    }
    rethrow;
  } finally {
    api.close();
  }
}

enum TelegramCarrierState { stopped, connecting, connected, failed }

/// The Bot API side of the carrier. Frames go as base64 text messages from
/// the user's bot to the contact's bot (bot-to-bot messaging, Bot API 10.0,
/// which both bots must have switched on); incoming ones are fetched with
/// long polling. Only messages from bots in a private chat are read.
class TelegramCarrierChannel
    implements ManagedCarrierChannel, PeerAwareCarrierChannel {
  TelegramCarrierChannel({
    required this.config,
    TelegramBotApi? api,
    TelegramNetwork? network,
    required this.onFrame,
    this.onStatusChanged,
    this.log,
    this.pollTimeout = const Duration(seconds: 25),
    this.retryDelay = const Duration(seconds: 5),
    this.sendSpacing = const Duration(milliseconds: 1100),
    this.maxRateRetries = 3,
    this.onRateLimited,
    Future<void> Function(Duration delay)? wait,
  }) : assert((api == null) != (network == null)),
       _open = network == null
           ? (() => api!)
           : (() => network.botApi(config.token)),
       _wait = wait;

  final TelegramBotConfig config;
  final TelegramBotApi Function() _open;
  final void Function(String sender, Uint8List frame) onFrame;
  final void Function()? onStatusChanged;
  final void Function(String line)? log;
  final Duration pollTimeout;
  final Duration retryDelay;

  /// Telegram allows about one message a second into one chat.
  final Duration sendSpacing;
  final int maxRateRetries;

  /// A rate limit up to this many seconds is waited out inside the queue
  /// (the sealed envelope waits no longer than that); a longer one is
  /// refused (see [_sendOne]).
  static const int _inChannelRetryMax = 3;

  /// Told of every wait Telegram asks for (FLOOD_WAIT), so the account's
  /// limiter rests that long for every chat, not just this send.
  final void Function(Duration wait)? onRateLimited;
  final Future<void> Function(Duration delay)? _wait;

  static final int _maxFrameChars =
      (telegramFraming.chunkBytes + 16) * 4 ~/ 3 + 8;
  static final _base64Text = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');

  TelegramCarrierState _state = TelegramCarrierState.stopped;
  String? _lastError;
  final _owner = BotCarrierOwner<TelegramBotApi>();
  int _offset = 0;
  final Random _random = Random.secure();

  TelegramCarrierState get state => _state;
  String? get lastError => _lastError;

  @override
  String? get localAddress => _owner.blocked ? null : config.username;

  @override
  String get routeLabel => 'Telegram bot @${config.username}';

  void _set(TelegramCarrierState state, [String? error]) {
    if (_state == state && _lastError == error) return;
    _state = state;
    _lastError = error;
    onStatusChanged?.call();
  }

  @override
  void start() {
    _owner.start(
      service: BotService.telegram,
      id: config.botId > 0 ? config.botId.toString() : null,
      create: () => BotCarrierSession(
        api: _open(),
        label: 'Telegram',
        spacing: sendSpacing,
        wait: _wait,
      ),
      dispose: (api) => api.close(),
      connecting: () => _set(TelegramCarrierState.connecting),
      unavailable: () =>
          _set(TelegramCarrierState.failed, 'The Telegram bot is unavailable.'),
      started: (session) {
        _set(TelegramCarrierState.connecting);
        if (session.active) unawaited(_poll(session));
      },
    );
  }

  @override
  Future<void> stop() async {
    _retire(TelegramCarrierState.stopped);
  }

  void _retire(TelegramCarrierState state, [String? error]) {
    _owner.close();
    if (!_owner.busy) _set(state, error);
  }

  /// Any bot may send a first request, as on the other carriers; frames
  /// from strangers are kept apart by the carrier adapter.
  @override
  void updatePeers(Set<String> addresses) {}

  Future<void> _poll(BotCarrierSession<TelegramBotApi> session) async {
    var failures = 0;
    while (session.active) {
      try {
        final result = await session.request(
          () => session.api.call('getUpdates', {
            'offset': _offset,
            // The first call answers at once, so the state is known.
            'timeout': _state == TelegramCarrierState.connected
                ? pollTimeout.inSeconds
                : 0,
            'limit': 50,
            'allowed_updates': ['message'],
          }, pollTimeout + const Duration(seconds: 15)),
        );
        if (!session.active) return;
        if (result is! List) throw StateError('Invalid Telegram update list.');
        failures = 0;
        _set(TelegramCarrierState.connected);
        for (final update in result.take(100)) {
          if (!session.active) return;
          if (update is! Map) continue;
          final id = update['update_id'];
          if (id is! int || id < _offset || id >= 0x7fffffffffffffff) continue;
          _offset = id + 1;
          _onUpdate(update);
        }
      } on TelegramBotException catch (error) {
        if (!session.active) return;
        if (error.unauthorized) {
          _retire(
            TelegramCarrierState.failed,
            'Telegram no longer accepts the bot token.',
          );
          return;
        }
        if (error.conflict) {
          // Another program polls the same bot: it would steal updates.
          _retire(
            TelegramCarrierState.failed,
            'Another program is reading this bot. Use a bot only Conest uses.',
          );
          return;
        }
        failures++;
        _set(TelegramCarrierState.failed, _scrub(error));
        if (session.active && error.rateLimited) {
          onRateLimited?.call(Duration(seconds: error.retryAfter ?? 0));
        }
        await session.pause(
          error.retryAfter != null
              ? Duration(seconds: min(error.retryAfter!, 3600))
              : _backoff(failures),
        );
      } catch (error) {
        if (!session.active) return;
        failures++;
        _set(TelegramCarrierState.failed, _scrub(error));
        await session.pause(_backoff(failures));
      }
    }
  }

  /// An error's text without the bot token (URLs in I/O errors hold it).
  String _scrub(Object error) =>
      error.toString().replaceAll(config.token, '***');

  Duration _backoff(int failures) {
    final base = retryDelay.inMilliseconds * (1 << min(failures - 1, 5));
    return Duration(
      milliseconds: base + _random.nextInt(retryDelay.inMilliseconds + 1),
    );
  }

  void _onUpdate(Map update) {
    final message = update['message'];
    if (message is! Map) return;
    final from = message['from'];
    final chat = message['chat'];
    final text = message['text'];
    if (from is! Map || chat is! Map || text is! String) return;
    if (from['is_bot'] != true || chat['type'] != 'private') return;
    if (from['id'] == config.botId) return;
    final username = from['username'];
    if (username is! String) return;
    final sender = username.toLowerCase();
    if (!isValidTelegramBotUsername(sender)) return;
    if (text.isEmpty || text.length > _maxFrameChars) return;
    if (!_base64Text.hasMatch(text)) return;
    final Uint8List frame;
    try {
      frame = base64.decode(text);
    } on FormatException {
      return;
    }
    onFrame(sender, frame);
  }

  @override
  Future<void> sendFrame(String address, Uint8List frame) {
    final session = _owner.session;
    if (session == null) throw StateError('Telegram is not running.');
    if (!isValidTelegramBotUsername(address)) {
      throw ArgumentError('Not a Telegram bot name.');
    }
    if (address == config.username) {
      throw ArgumentError('That is this bot.');
    }
    final text = base64.encode(frame);
    return session.enqueue((sender) async {
      try {
        await _sendOne(session, address, text, sender);
      } on LimiterRefused {
        rethrow;
      } on TelegramBotException catch (error) {
        throw TelegramBotException(
          error.method,
          error.code,
          error.description.replaceAll(config.token, '***'),
          retryAfter: error.retryAfter,
        );
      } catch (error) {
        throw StateError(_scrub(error));
      }
    });
  }

  Future<void> _sendOne(
    BotCarrierSession<TelegramBotApi> session,
    String address,
    String text,
    LimiterWaitProbe? sender,
  ) async {
    for (var attempt = 0; ; attempt++) {
      try {
        await session.request(
          () => session.api.call('sendMessage', {
            'chat_id': '@$address',
            'text': text,
            'disable_notification': true,
            'protect_content': true,
          }),
        );
        return;
      } on TelegramBotException catch (error) {
        if (!session.active) rethrow;
        if (error.rateLimited) {
          onRateLimited?.call(Duration(seconds: error.retryAfter ?? 0));
        }
        // A short wait is retried here; a long one is left to the account's
        // limiter (it rests that long and the send is tried again later).
        if (error.rateLimited &&
            sender?.abandoned != true &&
            attempt < maxRateRetries &&
            (error.retryAfter ?? 1) <= _inChannelRetryMax) {
          await session.rest(Duration(seconds: min(error.retryAfter ?? 1, 30)));
          // Given up on during the rest: no further call.
          if (sender?.abandoned == true) rethrow;
          continue;
        }
        // Longer than a blip: not waited for here, where the envelope would
        // be held, already sealed, behind this queue. The account rests that
        // long (onRateLimited) and the send is refused for the registry to
        // try again, sealed afresh.
        if (error.rateLimited) {
          throw LimiterRefused(
            LimiterRefusal.wouldWait,
            retryIn: Duration(seconds: error.retryAfter ?? 1),
          );
        }
        if (error.code == 400 || error.code == 403) {
          throw StateError(
            'Telegram refused the message to @$address: ${error.description}. '
            'Both bots need bot-to-bot messaging switched on.',
          );
        }
        rethrow;
      }
    }
  }
}

/// A Telegram bot carrier adapter. Store and forward: Telegram keeps the
/// messages for a bot that is away for up to 24 hours.
CarrierTransportAdapter createTelegramCarrierAdapter({
  required CarrierSealer sealer,
  DateTime Function()? now,
}) => CarrierTransportAdapter(
  kind: TransportKind.telegram,
  sealer: sealer,
  framing: telegramFraming,
  sendAttemptTimeout: const Duration(seconds: 120),
  isValidAddress: isValidTelegramCarrierAddress,
  now: now,
);

import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/telegram/telegram_bot_api.dart';
import 'package:conest/src/telegram/telegram_carrier.dart';
import 'package:flutter_test/flutter_test.dart';

const _config = TelegramBotConfig(
  token: '100001:fixture_fixture_fixture_fixture',
  username: 'local_fixture_bot',
  botId: 100001,
);

class _HeldBot implements TelegramBotApi {
  final updates = Completer<Object?>();
  final sending = Completer<void>();
  final reply = Completer<Object?>();
  final offsets = <int>[];
  int sends = 0;
  int closes = 0;

  @override
  void close() => closes++;

  @override
  Future<Object?> call(
    String method, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (method == 'getUpdates') {
      offsets.add(parameters['offset'] as int);
      if (offsets.length == 1) return updates.future;
      return Completer<Object?>().future;
    }
    if (method != 'sendMessage') throw StateError('Unexpected operation');
    sends++;
    if (!sending.isCompleted) sending.complete();
    return reply.future;
  }
}

Map<String, Object?> _update(int id) => {
  'update_id': id,
  'message': {
    'from': {'is_bot': true, 'username': 'peer_fixture_bot', 'id': 42},
    'chat': {'type': 'private', 'id': 42},
    'text': 'AQID',
  },
};

void main() {
  late _HeldBot bot;
  late TelegramCarrierChannel channel;
  late List<Duration> limits;
  late List<String> frames;
  late Completer<void> rest;
  late Completer<void> resting;
  late bool stopAfterFirst;
  const maximum = Duration(seconds: 2);
  const limited = TelegramBotException(
    'sendMessage',
    429,
    'wait',
    retryAfter: 2,
  );

  Future<void> drain() => Future<void>.delayed(Duration.zero);
  Future<bool> send([LimiterWaitProbe? probe]) => runZoned(
    () => channel.sendFrame('peer_fixture_bot', Uint8List(3)),
    zoneValues: {LimiterWaitProbe.zoneKey: probe},
  ).then((_) => true, onError: (Object _) => false);

  setUp(() {
    bot = _HeldBot();
    limits = [];
    frames = [];
    rest = Completer<void>();
    resting = Completer<void>();
    stopAfterFirst = false;
    channel = TelegramCarrierChannel(
      config: _config,
      api: bot,
      onFrame: (sender, _) {
        frames.add(sender);
        if (stopAfterFirst) unawaited(channel.stop());
      },
      sendSpacing: Duration.zero,
      onRateLimited: limits.add,
      wait: (duration) {
        if (!resting.isCompleted) resting.complete();
        return rest.future;
      },
    )..start();
    addTearDown(() async {
      await channel.stop();
      if (!bot.updates.isCompleted) bot.updates.complete([]);
      if (!bot.reply.isCompleted) bot.reply.complete({'message_id': 1});
      if (!rest.isCompleted) rest.complete();
      await drain();
    });
  });

  test(
    'M30 stop before the send slot suppresses every queued API call',
    () async {
      final results = [send(), send(), send()];
      await channel.stop();
      bot.reply.complete({'message_id': 1});
      expect(
        await Future.wait(results).timeout(maximum),
        everyElement(isFalse),
      );
      expect(bot.sends, 0);
      await channel.stop();
      expect(bot.closes, 1);
    },
  );

  test(
    'M30 stop releases a hung bot send and its queue before any reply',
    () async {
      final first = send();
      final next = send();
      await bot.sending.future.timeout(maximum);
      await channel.stop();
      expect(await Future.wait([first, next]).timeout(maximum), [false, false]);
      bot.reply.completeError(limited);
      await drain();
      expect(limits, isEmpty);
      expect(bot.sends, 1);
    },
  );

  test(
    'M30 retiring a rate rest releases all limiter probes and cancels retries',
    () async {
      final probes = [LimiterWaitProbe(), LimiterWaitProbe()];
      final sends = [for (final probe in probes) send(probe)];
      await bot.sending.future.timeout(maximum);
      bot.reply.completeError(limited);
      await resting.future.timeout(maximum);
      await drain();
      expect(probes.map((p) => p.isWaiting), everyElement(isTrue));
      await channel.stop();
      expect(await Future.wait(sends).timeout(maximum), [false, false]);
      expect(probes.map((p) => p.isWaiting), everyElement(isFalse));
      rest.complete();
      await drain();
      expect(bot.sends, 1);
      expect(limits, [const Duration(seconds: 2)]);
    },
  );

  test(
    'M30 one frame can retire its bot before the next update in the batch',
    () async {
      stopAfterFirst = true;
      bot.updates.complete([_update(1), _update(2)]);
      await drain();
      expect(frames, ['peer_fixture_bot']);
      expect(channel.state, TelegramCarrierState.stopped);
    },
  );

  test(
    'M30 stale and malformed updates never re-enter the bot carrier',
    () async {
      bot.updates.complete([
        _update(5),
        _update(5),
        _update(4),
        {..._update(6), 'update_id': null},
        _update(6),
      ]);
      await drain();
      expect(frames, ['peer_fixture_bot', 'peer_fixture_bot']);
      expect(bot.offsets, [0, 7]);
    },
  );

  test('M30 a restart opens a new bot API and ignores old sends and polls', () async {
    final opened = <_HeldBot>[];
    final live = TelegramCarrierChannel(
      config: _config,
      network: TelegramNetwork(botApi: (token) {
        expect(token, _config.token);
        final client = _HeldBot();
        opened.add(client);
        return client;
      }),
      onFrame: (sender, _) => frames.add(sender),
      onRateLimited: limits.add,
    );
    addTearDown(live.stop);
    expect(opened, isEmpty);
    live.start();
    live.start();
    // The setup fixture still owns this bot through its injected API.
    // The network factory may open only after that exact client closes.
    expect(opened, isEmpty);
    await channel.stop();
    expect(bot.closes, 1);
    await drain();
    final first = opened.single;
    final pending = live.sendFrame('peer_fixture_bot', Uint8List(3));
    final stopped = expectLater(pending, throwsStateError);
    await first.sending.future.timeout(maximum);
    await live.stop();
    live.start();
    expect(opened, hasLength(2));
    await stopped.timeout(maximum);
    expect(first.closes, 1);
    final current = opened.last;
    first.reply.completeError(limited);
    first.updates.complete([_update(90)]);
    current.updates.complete([_update(1)]);
    current.reply.complete({'message_id': 2});
    await live.sendFrame('peer_fixture_bot', Uint8List(3)).timeout(maximum);
    await drain();
    expect(live.state, TelegramCarrierState.connected);
    expect(frames, ['peer_fixture_bot']);
    expect(current.offsets, [0, 2]);
    expect(limits, isEmpty);
    expect(first.sends, 1);
    expect(current.sends, 1);
    await live.stop();
    expect(current.closes, 1);
  });

  test('M30 a terminal polling error retires the whole send queue', () async {
    final results = [send(), send()];
    await bot.sending.future.timeout(maximum);
    bot.updates.completeError(const TelegramBotException('getUpdates', 409, 'conflict'));
    expect(await Future.wait(results).timeout(maximum), everyElement(isFalse));
    expect(channel.state, TelegramCarrierState.failed);
    expect(bot.closes, 1);
    bot.reply.completeError(limited);
    await drain();
    expect(limits, isEmpty);
    expect(bot.sends, 1);
  });

  test('M30 a full bot queue remains bounded and stop releases every slot', () async {
    final results = [for (var i = 0; i < 64; i++) send()];
    expect(() => channel.sendFrame('peer_fixture_bot', Uint8List(3)), throwsStateError);
    await bot.sending.future.timeout(maximum);
    await channel.stop();
    expect(await Future.wait(results).timeout(maximum), everyElement(isFalse));
    expect(bot.sends, 1);
  });
}

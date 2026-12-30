import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/carrier.dart';
import 'package:conest/src/discord/discord_api.dart';
import 'package:conest/src/discord/discord_carrier.dart';
import 'package:conest/src/telegram/telegram_bot_api.dart';
import 'package:conest/src/telegram/telegram_carrier.dart';
import 'package:flutter_test/flutter_test.dart';

enum _Provider { telegram, discord }

final class _Run {
  _Run(this.name);
  final String name;
  final poll = Completer<Object?>();
  int polls = 0;
  bool closing = false;
  bool closed = false;
  bool uncertain = false;
  void Function()? stopping;

  Future<Object?> request() {
    if (closing || closed) throw StateError('Closed bot');
    polls++;
    return poll.future;
  }

  void close() {
    expect(closing || closed, isFalse);
    closing = true;
    stopping?.call();
    if (uncertain) throw StateError('No close confirmation');
    closed = true;
    closing = false;
  }
}

final class _Telegram implements TelegramBotApi {
  _Telegram(this.run);
  final _Run run;

  @override
  Future<Object?> call(
    String method, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) {
    expect(method, 'getUpdates');
    return run.request();
  }

  @override
  void close() => run.close();
}

final class _Discord implements DiscordApi {
  _Discord(this.run);
  final _Run run;

  @override
  Future<Object?> call(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Duration timeout = const Duration(seconds: 30),
  }) {
    expect(method, 'GET');
    return run.request();
  }

  @override
  void close() => run.close();
}

final class _Service {
  _Service(this.provider);
  final _Provider provider;
  final opened = <_Run>[];
  Iterable<_Run> get active => opened.where((run) => !run.closed);
  Iterable<String> get names => active.map((run) => run.name);
  bool overlapped = false;
  void Function()? opening;

  ManagedCarrierChannel create(
    String name, {
    int id = 100000000000001,
    bool padded = false,
  }) {
    _Run open() {
      if (active.isNotEmpty) overlapped = true;
      final run = _Run(name);
      opened.add(run);
      opening?.call();
      return run;
    }

    void unexpected(String sender, Uint8List frame) =>
        fail('Unexpected stale delivery');
    final ManagedCarrierChannel channel = switch (provider) {
      _Provider.telegram => TelegramCarrierChannel(
        config: TelegramBotConfig(
          token: 'test-$name',
          username: '${name}_bot',
          botId: id,
        ),
        network: TelegramNetwork(botApi: (_) => _Telegram(open())),
        onFrame: unexpected,
      ),
      _Provider.discord => DiscordCarrierChannel(
        config: DiscordBotConfig(
          token: 'test-$name',
          botId: padded ? '0$id' : id.toString(),
          username: name,
          channelId: name == 'first' ? '100000000000020' : '100000000000021',
        ),
        network: DiscordNetwork(api: (_, _) => _Discord(open())),
        onFrame: unexpected,
      ),
    };
    addTearDown(channel.stop);
    return channel;
  }
}

void main() {
  for (final service in _Provider.values) {
    group('M45 local ${service.name} bot ownership', () {
      test(
        'renames and credential or room changes wait for the exact close',
        () async {
          final provider = _Service(service);
          final first = provider.create('first')..start();
          final stale = provider.opened.single;
          final second = provider.create('second', padded: true)..start();
          expect(provider.names, ['first']);
          expect(second.localAddress, isNull);
          expect(stale.polls, 1);
          expect(
            () => second.sendFrame('ignored', Uint8List(3)),
            throwsStateError,
          );
          stale.stopping = () {
            second.start();
            expect(provider.names, ['first']);
          };
          await first.stop();
          await Future<void>.delayed(Duration.zero);
          expect(provider.names, ['second']);
          expect(second.localAddress, isNotNull);
          expect(provider.overlapped, isFalse);
          stale.poll.completeError(StateError('Old poll'));
          await Future<void>.delayed(Duration.zero);
          expect(provider.names, ['second']);
          expect(provider.active.single.polls, 1);
          await second.stop();
          expect(provider.active, isEmpty);
        },
      );

      test('an invalid account cannot open a bot API or expose an address', () {
        final provider = _Service(service);
        final invalid = provider.create('invalid', id: 0)..start();
        expect(provider.opened, isEmpty);
        expect(invalid.localAddress, isNull);
      });

      test('only three waiters can follow the same local owner', () async {
        final provider = _Service(service);
        final first = provider.create('first')..start();
        final accepted = [
          for (final name in ['second', 'third', 'fourth'])
            provider.create(name)..start(),
        ];
        final full = provider.create('fifth')..start();
        await Future<void>.delayed(Duration.zero);
        expect(provider.names, ['first']);
        await first.stop();
        for (final (index, channel) in accepted.indexed) {
          await Future<void>.delayed(Duration.zero);
          expect(provider.names, [
            ['second', 'third', 'fourth'][index],
          ]);
          await channel.stop();
        }
        await Future<void>.delayed(Duration.zero);
        expect(full.localAddress, isNull);
        expect(provider.active, isEmpty);
        expect(provider.opened.length, 4);
        full.start();
        expect(provider.names, ['fifth']);
        expect(provider.overlapped, isFalse);
      });

      test(
        'withdrawn waiters and a late stop cannot reopen the next owner',
        () async {
          final provider = _Service(service);
          final first = provider.create('first')..start();
          final withdrawn = provider.create('withdrawn')..start();
          final next = provider.create('next')..start();
          await withdrawn.stop();
          final release = first.stop();
          final stopped = next.stop();
          await Future.wait([release, stopped]);
          await Future<void>.delayed(Duration.zero);
          expect(provider.active, isEmpty);
          expect(provider.opened.single.name, 'first');
          next.start();
          await first.stop();
          expect(provider.names, ['next']);
          expect(provider.overlapped, isFalse);
        },
      );

      test(
        'a stop during construction drains the returned API before handoff',
        () async {
          final provider = _Service(service);
          final first = provider.create('first');
          final second = provider.create('second');
          provider.opening = () {
            provider.opening = null;
            unawaited(first.stop());
            second.start();
          };
          first.start();
          await Future<void>.delayed(Duration.zero);
          expect(provider.names, ['second']);
          expect(provider.opened.first.closed, isTrue);
          expect(provider.opened.first.polls, 0);
          expect(provider.overlapped, isFalse);
        },
      );

      test(
        'an uncertain close blocks both the current waiter and later attempts',
        () async {
          final provider = _Service(service);
          const id = 100000000000002;
          final first = provider.create('first', id: id)..start();
          provider.opened.single.uncertain = true;
          final waiting = provider.create('second', id: id)..start();
          await expectLater(first.stop(), throwsStateError);
          final refused = provider.create('third', id: id)..start();
          await Future<void>.delayed(Duration.zero);
          expect(first.localAddress, isNull);
          expect(waiting.localAddress, isNull);
          expect(refused.localAddress, isNull);
          expect(provider.opened.single.name, 'first');
          expect(provider.overlapped, isFalse);
        },
      );
    });
  }

  test(
    'M45 provider and bot identities occupy independent local slots',
    () async {
      final a = _Service(_Provider.telegram);
      final b = _Service(_Provider.discord);
      final c = _Service(_Provider.discord);
      a.create('alice').start();
      b.create('bob').start();
      c.create('carol', id: 100000000000003).start();
      expect(a.names, ['alice']);
      expect(b.names, ['bob']);
      expect(c.names, ['carol']);
    },
  );
}

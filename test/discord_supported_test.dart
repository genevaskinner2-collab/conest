import 'package:conest/src/discord/discord_api.dart';
import 'package:conest/src/discord/discord_carrier.dart';
import 'package:conest/src/discord/discord_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_discord.dart';

void main() {
  for (final legacyEnabled in [false, true]) {
    test(
      'M31 personal sign-in stays dormant with enabled=$legacyEnabled',
      () async {
        var requests = 0;
        var reads = 0;
        final writes = <Map<String, Object?>?>[];
        final service = DiscordService(
          network: DiscordNetwork(
            api: (_, _) {
              requests++;
              throw StateError('Unexpected network request.');
            },
          ),
          readAccount: () {
            reads++;
            return {
              'enabled': legacyEnabled,
              'accepted': true,
              'token': 'offline-test-fixture-id',
            };
          },
          writeAccount: (a) async => writes.add(a),
        );
        addTearDown(service.dispose);
        expect(service.supported, isFalse);
        expect(service.enabled, isFalse);
        await service.start();
        await expectLater(
          service.enable('offline-test-fixture-id', acceptedRisk: true),
          throwsUnsupportedError,
        );
        expect(requests, 0);
        expect(reads, 0);
        expect(writes, isEmpty);
        expect(service.client, isNull);
        await service.disable();
        expect(writes, [null]);
      },
    );
  }

  test(
    'M31 default network refuses personal access before opening a client',
    () {
      expect(
        () => const DiscordNetwork().api('fixture', DiscordAuth.user),
        throwsUnsupportedError,
      );
    },
  );

  test('M31 bot setup verifies channel history without posting', () async {
    final hub = FakeDiscord();
    final bot = hub.addBot('bot');
    final id = hub.addChannel(members: [bot]);
    Future<DiscordBotConfig> check() =>
        checkDiscordBot(bot.token, id, hub.network);
    expect((await check()).botId, bot.id);
    final row = hub.post(id, bot, 'example');
    expect((await check()).channelId, id);
    for (final invalid in <Object?>[
      null,
      row,
      [row, row],
      [
        {...row, 'id': 'malformed'},
      ],
      [
        {...row, 'channel_id': hub.newId()},
      ],
    ]) {
      bot.historyReplies.add(invalid);
      await expectLater(check(), throwsStateError);
    }
    expect(bot.sent, isEmpty);
    expect(hub.calls, everyElement(startsWith('bot GET ')));
  });
}

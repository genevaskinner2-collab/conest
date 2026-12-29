import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/ui/telegram_video_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

class _Player extends VideoPlayerController {
  _Player() : super.file(File('unused.mp4'));

  int starts = 0;
  int releases = 0;
  int pauses = 0;
  Completer<void>? initializing;

  @override
  Future<void> initialize() async {
    await initializing?.future;
    if (releases != 0) return;
    value = const VideoPlayerValue(
      isInitialized: true,
      size: Size(128, 72),
      duration: Duration(seconds: 10),
    );
  }

  @override
  Future<void> play() async {
    starts++;
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    pauses++;
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> dispose() async {
    releases++;
    await super.dispose();
  }
}

void main() {
  late ValueNotifier<bool> session;
  late _Player player;
  late int opens;
  final frame = find.byKey(const ValueKey('telegram-video-frame'));
  final toggle = find.byKey(const ValueKey('telegram-video-toggle'));

  Future<void> show(
    WidgetTester tester, {
    bool held = false,
    bool circular = false,
  }) async {
    session = ValueNotifier(true);
    addTearDown(session.dispose);
    opens = 0;
    player = _Player();
    if (held) player.initializing = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TelegramVideoScreen(
          current: () => session.value,
          session: session,
          circular: circular,
          prepare: (_) async => player,
          presented: () async {
            opens++;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets(
    'M30 a video reports once on playback and retires on account change',
    (tester) async {
      await show(tester);
      expect(frame, findsOneWidget);
      expect(player.starts, 1);
      expect(opens, 0);
      player.value = player.value.copyWith(
        position: const Duration(milliseconds: 25),
      );
      await tester.pump();
      expect(opens, 1);
      await tester.tap(toggle);
      await tester.pump();
      expect(player.pauses, 1);
      await tester.tap(toggle);
      await tester.pump();
      expect(player.starts, 2);
      expect(opens, 1);
      final stale = tester.widget<IconButton>(toggle).onPressed!;
      session.value = false;
      await tester.pump();
      stale();
      await tester.pump();
      expect(player.releases, 1);
      expect(player.pauses, 1);
      expect(frame, findsNothing);
      expect(opens, 1);
    },
  );

  testWidgets('M30 video notes are clipped to a circle and retire on logout', (
    tester,
  ) async {
    await show(tester, circular: true);
    final circle = find.byKey(const ValueKey('telegram-video-note'));
    expect(find.descendant(of: circle, matching: frame), findsOneWidget);
    final size = tester.getSize(circle);
    expect(size.width, size.height);
    expect(opens, 0);
    player.value = player.value.copyWith(
      position: const Duration(milliseconds: 25),
    );
    await tester.pump();
    expect(opens, 1);
    session.value = false;
    await tester.pump();
    expect(circle, findsNothing);
    expect(player.releases, 1);
  });

  testWidgets('M30 a late decoder startup never plays a withdrawn video', (
    tester,
  ) async {
    await show(tester, held: true);
    expect(frame, findsNothing);
    session.value = false;
    await tester.pump();
    player.initializing!.complete();
    await tester.pumpAndSettle();
    expect(player.releases, 1);
    expect(player.starts, 0);
    expect(opens, 0);
  });

  testWidgets(
    'M30 covering a video releases the player without an open receipt',
    (tester) async {
      await show(tester);
      final context = tester.element(frame);
      unawaited(
        showDialog<void>(context: context, builder: (_) => const AlertDialog()),
      );
      await tester.pumpAndSettle();
      expect(player.releases, 1);
      expect(player.starts, 1);
      expect(opens, 0);
    },
  );

  testWidgets('M30 a decoder error cannot expose the path or report playback', (
    tester,
  ) async {
    await show(tester);
    player.value = VideoPlayerValue.erroneous('/private/path.mp4');
    await tester.pumpAndSettle();
    expect(player.releases, 1);
    expect(frame, findsNothing);
    expect(find.textContaining('path.mp4'), findsNothing);
    expect(opens, 0);
  });
}

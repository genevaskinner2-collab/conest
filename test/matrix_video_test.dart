import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/ui/external_video_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

class _LocalVideo extends VideoPlayerController {
  _LocalVideo({this.audio = false}) : super.file(File('synthetic'));
  final bool audio;
  int plays = 0;
  int releases = 0;

  @override
  Future<void> initialize() async {
    value = VideoPlayerValue(
      isInitialized: true,
      size: audio ? Size.zero : const Size(128, 72),
      duration: const Duration(seconds: 10),
    );
  }

  @override
  Future<void> play() async {
    plays++;
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> dispose() async {
    releases++;
    await super.dispose();
  }
}

void main() {
  testWidgets(
    'a dismissed Matrix video cannot start when its download completes',
    (tester) async {
      final session = ValueNotifier(true);
      addTearDown(session.dispose);
      final waiting = Completer<VideoPlayerController?>();
      final video = _LocalVideo();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () {
                  Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      allowSnapshotting: false,
                      builder: (_) => ExternalVideoScreen(
                        session: session,
                        current: () => session.value,
                        keyPrefix: 'matrix-video',
                        prepare: (_) => waiting.future,
                      ),
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(CloseButton), findsOneWidget);
      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
      waiting.complete(video);
      await tester.pump();
      expect(video.plays, 0);
      expect(video.releases, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('audio-only playback closes for a call and never auto-resumes', (
    tester,
  ) async {
    final owner = ValueNotifier(true);
    final idle = ValueNotifier(true);
    addTearDown(owner.dispose);
    addTearDown(idle.dispose);
    final player = _LocalVideo(audio: true);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ExternalVideoScreen(
          session: Listenable.merge([owner, idle]),
          current: () => owner.value && idle.value,
          keyPrefix: 'matrix-audio',
          audio: true,
          prepare: (_) async => player,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(player.plays, 1);
    expect(find.byType(VideoPlayer), findsNothing);
    player.value = player.value.copyWith(position: const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('0:03 / 0:10'), findsOneWidget);
    final control = find.byKey(const ValueKey('matrix-audio-toggle'));
    final stale = tester.widget<IconButton>(control).onPressed!;
    idle.value = false;
    await tester.pump();
    expect(control, findsNothing);
    expect(player.releases, 1);
    idle.value = true;
    stale();
    await tester.pump();
    expect(player.plays, 1);
    expect(player.releases, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'replacing the Matrix login retires playback before controls can act',
    (tester) async {
      final first = ValueNotifier(true);
      final second = ValueNotifier(true);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      final video = _LocalVideo();
      Future<void> show(ValueNotifier<bool> session) async {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExternalVideoScreen(
              session: session,
              current: () => session.value,
              keyPrefix: 'matrix-video',
              prepare: (_) async => video,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
      }

      await show(first);
      final control = find.byKey(const ValueKey('matrix-video-toggle'));
      expect(video.plays, 1);
      final stale = tester.widget<IconButton>(control).onPressed!;
      await show(second);
      expect(control, findsNothing);
      stale();
      await tester.pumpWidget(const SizedBox());
      expect(video.plays, 1);
      expect(video.releases, 1);
      expect(tester.takeException(), isNull);
    },
  );
}

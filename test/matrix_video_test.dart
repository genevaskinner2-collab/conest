import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/ui/external_video_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

class _LocalVideo extends VideoPlayerController {
  _LocalVideo() : super.file(File('synthetic'));
  int plays = 0;
  int releases = 0;

  @override
  Future<void> initialize() async {
    value = const VideoPlayerValue(
      isInitialized: true,
      size: Size(128, 72),
      duration: Duration(seconds: 10),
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

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/chat_day_separator.dart';
import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/ui/courier_chat.dart';
import 'package:conest/src/ui/seal_avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final phone in [true, false]) {
    testWidgets('Courier room layout and input at phone=$phone', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = phone
          ? const Size(320, 740)
          : const Size(1250, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final platform = phone ? TargetPlatform.android : TargetPlatform.linux;
      final palette = ConestPalette(
        mode: phone ? ConestThemeMode.black : ConestThemeMode.light,
      );
      final draft = TextEditingController();
      addTearDown(draft.dispose);
      final now = DateTime(2026, 12, 27, 16, 5);
      var menus = 0;
      var sends = 0;
      Widget room({bool enabled = true}) => MaterialApp(
        theme: palette.themeData(courier: true).copyWith(platform: platform),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            appBar: courierRoomHeader(
              context,
              title: 'A conversation with a long title',
              network: 'Matrix',
              seed: 'matrix:room',
              actions: [
                IconButton(onPressed: () {}, icon: const Icon(Icons.more_vert)),
              ],
            ),
            body: Column(
              children: [
                Expanded(
                  child: ListView(
                    padding: courierHistoryInsets,
                    children: [
                      CourierRoomBubble(
                        outgoing: false,
                        time: now,
                        sender: 'Mira',
                        onMenu: () => menus++,
                        child: const Text('A message'),
                      ),
                      CourierRoomBubble(
                        bubbleKey: const ValueKey('sent'),
                        outgoing: true,
                        previousTime: now,
                        time: now,
                        trailing: const [Icon(Icons.done_all, size: 14)],
                        child: const Text('An answer'),
                      ),
                    ],
                  ),
                ),
                CourierComposer(
                  controller: draft,
                  enabled: enabled,
                  onSend: () => sends++,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpWidget(room());
      expect(find.byType(ChatDaySeparator), findsOneWidget);
      expect(
        tester.widget<SealAvatar>(find.byType(SealAvatar)).seed,
        'matrix:room',
      );
      final sent = tester.widget<Container>(find.byKey(const ValueKey('sent')));
      expect((sent.decoration as BoxDecoration).color, palette.sentFill(true));
      expect(
        tester.getRect(find.text('A message')).left,
        lessThan(tester.getRect(find.text('An answer')).left),
      );
      await tester.tap(find.text('A message'));
      await tester.pump();
      expect(menus, phone ? 1 : 0);
      if (phone) {
        expect(find.byType(SelectionArea), findsNothing);
        await tester.longPress(find.text('A message'));
        await tester.pump();
        expect(menus, 2);
        expect(find.byType(SelectionArea), findsOneWidget);
      } else {
        expect(find.byType(SelectionArea), findsNWidgets(2));
      }
      await tester.enterText(find.byType(TextField), 'Draft');
      await tester.tap(find.byTooltip('Send'));
      await tester.pump();
      expect(sends, 1);
      await tester.pumpWidget(room(enabled: false));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.tap(find.byIcon(Icons.send), warnIfMissed: false);
      expect(sends, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}

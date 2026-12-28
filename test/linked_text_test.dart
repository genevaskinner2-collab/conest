import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/ui/linked_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';

List<String> links(String text) => [
  for (final link in findLinks(text)) text.substring(link.start, link.end),
];

void main() {
  group('finding links', () {
    test('links with a scheme, www and mailto', () {
      expect(links('see https://example.com/a?b=1 now'), [
        'https://example.com/a?b=1',
      ]);
      expect(links('http://x.org'), ['http://x.org']);
      expect(links('www.example.com/page'), ['www.example.com/page']);
      expect(findLinks('www.example.com').single.uri.scheme, 'https');
      expect(links('write mailto:a@b.example'), ['mailto:a@b.example']);
    });

    test('punctuation after a link stays out', () {
      expect(links('Look: https://example.com/x.'), ['https://example.com/x']);
      expect(links('(see https://example.com/x)'), ['https://example.com/x']);
      expect(links('https://en.wikipedia.org/wiki/Foo_(bar)'), [
        'https://en.wikipedia.org/wiki/Foo_(bar)',
      ]);
      expect(links('"https://example.com/q"!'), ['https://example.com/q']);
    });

    test('things that only look like links are not', () {
      expect(links('e.g. this, version 1.2.3, a.b'), isEmpty);
      expect(links('ftp://example.com and javascript:alert(1)'), isEmpty);
      expect(links('https://localhost and https://nohost.'), isEmpty);
      expect(links('xwww.example.com'), isEmpty);
    });
  });

  group('the widget', () {
    Future<List<Uri>> pump(WidgetTester tester, String text) async {
      final opened = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SelectionArea(
              child: LinkedText(text, openUrl: (uri) async => opened.add(uri)),
            ),
          ),
        ),
      );
      return opened;
    }

    Offset linkAt(WidgetTester tester, String text, String link) {
      final rect = tester.getRect(find.byType(LinkedText));
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byType(LinkedText),
          matching: find.byType(RichText),
        ),
      );
      final start = text.indexOf(link);
      final box = paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: start + 3),
          )
          .first;
      return rect.topLeft + box.toRect().center;
    }

    testWidgets('a tap on a link opens it', (tester) async {
      const text = 'go to https://example.com/page please';
      final opened = await pump(tester, text);
      await tester.tapAt(linkAt(tester, text, 'https://'));
      await tester.pump();
      expect(opened, [Uri.parse('https://example.com/page')]);
    });

    testWidgets('a lookalike address asks first', (tester) async {
      const text = 'https://аpple.com/login';
      final opened = await pump(tester, text);
      await tester.tapAt(linkAt(tester, text, 'https://'));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(find.text('Open this link?'), findsOneWidget);
      // The address as written, not percent-encoded.
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('аpple.com'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('open-lookalike-link')));
      await tester.pumpAndSettle();
      expect(opened, hasLength(1));
    });

    testWidgets('one tap opens a link at once inside a message bubble', (
      tester,
    ) async {
      // A bubble answers double taps (reply) and holds (select): a link
      // in it must not wait for them, nor need a second press.
      const text = 'see https://example.com/now';
      final opened = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              onDoubleTap: () {},
              onLongPress: () {},
              child: SelectionArea(
                child: LinkedText(
                  text,
                  openUrl: (uri) async => opened.add(uri),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tapAt(linkAt(tester, text, 'https://'));
      await tester.pump();
      expect(opened, [Uri.parse('https://example.com/now')]);
      // The bubble's double-tap wait runs out.
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('link taps never show the outer message menu', (tester) async {
      const text = 'see https://example.com/now';
      final opened = <Uri>[];
      var menus = 0;
      var holds = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GestureDetector(
              onTap: () => menus++,
              onDoubleTap: () {},
              onLongPress: () => holds++,
              child: LinkedText(text, openUrl: (uri) async => opened.add(uri)),
            ),
          ),
        ),
      );
      final location = linkAt(tester, text, 'https://');
      await tester.tapAt(location);
      await tester.pump(const Duration(milliseconds: 500));
      expect(opened, [Uri.parse('https://example.com/now')]);
      expect(menus, 0);
      await tester.longPressAt(location);
      await tester.pump(const Duration(milliseconds: 500));
      expect(holds, 1);
      expect(opened, hasLength(1));
      expect(menus, 0);
    });

    testWidgets('dragging across a link selects, it does not open', (
      tester,
    ) async {
      const text = 'see https://example.com/now and more';
      final opened = await pump(tester, text);
      final start = linkAt(tester, text, 'https://');
      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(start + const Offset(60, 0));
      await gesture.up();
      await tester.pump();
      expect(opened, isEmpty);
    });

    testWidgets('text without links is plain text', (tester) async {
      await pump(tester, 'nothing to open here');
      expect(find.text('nothing to open here'), findsOneWidget);
    });
  });
}

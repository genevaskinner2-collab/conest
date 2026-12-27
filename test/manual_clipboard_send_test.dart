import 'dart:async';

import 'package:conest/src/manual_clipboard_preview.dart';
import 'package:conest/src/manual_clipboard_send.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ClipboardTarget target(Object token, {String key = 'key'}) =>
      (session: token, accountId: 'a', deviceId: 'phone', keyFingerprint: key);

  final session = Object();
  final phone = target(session);
  ClipboardTarget? current;
  late Completer<String?> clipboard;
  late Completer<bool> queue;
  late List<(ClipboardTarget, String)> submissions;
  late ManualClipboardSend flow;
  late int reads;
  void Function()? onConfirm;

  setUp(() {
    current = phone;
    clipboard = Completer<String?>();
    queue = Completer<bool>();
    submissions = [];
    reads = 0;
    onConfirm = null;
    flow = ManualClipboardSend(
      target: phone,
      confirmedTarget: () {
        onConfirm?.call();
        return current;
      },
      readText: () {
        reads++;
        return clipboard.future;
      },
      enqueue: (to, text) {
        submissions.add((to, text));
        return queue.future;
      },
    );
  });

  Future<void> pastePreview() {
    // Create the fake read inside the widget test's clock.
    clipboard = Completer<String?>()..complete('private preview');
    return flow.paste();
  }

  Widget preview(Listenable changes) => Directionality(
    textDirection: TextDirection.ltr,
    child: ManualClipboardPreview(flow: flow, targetChanges: changes),
  );

  for (final change in ['device', 'login', 'revocation']) {
    testWidgets('clear rendered text on $change without sending', (
      tester,
    ) async {
      final changes = ValueNotifier<int>(0);
      await pastePreview();
      await tester.pumpWidget(preview(changes));
      expect(find.text('private preview'), findsOneWidget);

      current = switch (change) {
        'device' => (
          session: session,
          accountId: 'a',
          deviceId: 'tablet',
          keyFingerprint: 'other',
        ),
        'login' => target(Object()),
        _ => null,
      };
      changes.value++;
      expect(flow.state, ClipboardSendState.cancelled);
      current = phone;
      changes.value++;
      await tester.pump();
      expect(find.text('private preview'), findsNothing);
      expect(flow.preview, isNull);
      expect(reads, 1);
      expect(submissions, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      changes.value++;
      expect(tester.takeException(), isNull);
      changes.dispose();
    });
  }

  testWidgets('replacing the target source retires the old preview', (
    tester,
  ) async {
    final first = ValueNotifier<int>(0);
    final second = ValueNotifier<int>(0);
    await pastePreview();
    await tester.pumpWidget(preview(first));
    await tester.pumpWidget(preview(second));
    expect(find.text('private preview'), findsNothing);
    expect(flow.state, ClipboardSendState.cancelled);
    expect(reads, 1);
    expect(submissions, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    first.dispose();
    second.dispose();
  });

  testWidgets('dismissal clears the preview and detaches the listener', (
    tester,
  ) async {
    final changes = ValueNotifier<int>(0);
    await pastePreview();
    await tester.pumpWidget(preview(changes));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(flow.state, ClipboardSendState.cancelled);
    expect(flow.preview, isNull);
    changes.value++;
    expect(tester.takeException(), isNull);
    changes.dispose();
  });

  test('read once and queue only the confirmed preview once', () async {
    await flow.send();
    expect(reads, 0);
    final reading = flow.paste();
    await flow.paste();
    await flow.send();
    expect(reads, 1);
    expect(submissions, isEmpty);
    const text = '  line one\nline two  ';
    clipboard.complete(text);
    await reading;
    expect(flow.preview, text);
    expect(submissions, isEmpty);
    final sending = flow.send();
    await flow.send();
    flow.cancel();
    expect(flow.preview, isNull);
    expect(flow.state, ClipboardSendState.submitting);
    queue.complete(true);
    await sending;
    await flow.paste();
    await flow.send();
    expect(reads, 1);
    expect(submissions, [(phone, text)]);
    expect(flow.state, ClipboardSendState.queued);
  });

  test('no clipboard access for an unconfirmed target', () async {
    current = null;
    await flow.paste();
    expect(reads, 0);
    expect(flow.state, ClipboardSendState.targetChanged);
  });

  for (final field in ['account', 'device', 'key']) {
    for (final value in [' \t\n', 'a\ud800', '\udfffz']) {
      test('invalid $field (${value.codeUnits}) blocks paste', () async {
        final ClipboardTarget invalid = (
          session: session,
          accountId: field == 'account' ? value : phone.accountId,
          deviceId: field == 'device' ? value : phone.deviceId,
          keyFingerprint: field == 'key' ? value : phone.keyFingerprint,
        );
        final attempt = ManualClipboardSend(
          target: invalid,
          confirmedTarget: () => invalid,
          readText: () async {
            reads++;
            return 'private';
          },
          enqueue: (to, text) async {
            submissions.add((to, text));
            return true;
          },
        );
        await attempt.paste();
        await attempt.send();
        expect(reads, 0);
        expect(attempt.preview, isNull);
        expect(submissions, isEmpty);
        expect(attempt.state, ClipboardSendState.targetChanged);
      });
    }
  }

  test('dismissal ignores a late clipboard result', () async {
    final pending = flow.paste();
    flow.cancel();
    clipboard.complete('late');
    await pending;
    await flow.send();
    expect(flow.state, ClipboardSendState.cancelled);
    expect(flow.preview, isNull);
    expect(submissions, isEmpty);
  });

  test('dismissal during initial confirmation prevents reading', () async {
    onConfirm = flow.cancel;
    clipboard.complete('private');
    await flow.paste();
    expect(reads, 0);
    expect(flow.state, ClipboardSendState.cancelled);
    expect(flow.preview, isNull);
  });

  test('dismissal during confirmation cannot restore a preview', () async {
    final pending = flow.paste();
    onConfirm = flow.cancel;
    clipboard.complete('private');
    await pending;
    expect(flow.preview, isNull);
    expect(flow.state, ClipboardSendState.cancelled);
    expect(reads, 1);
  });

  test('dismissal during send confirmation prevents enqueue', () async {
    clipboard.complete('private');
    await flow.paste();
    onConfirm = flow.cancel;
    queue.complete(true);
    await flow.send();
    expect(submissions, isEmpty);
    expect(flow.preview, isNull);
    expect(flow.state, ClipboardSendState.cancelled);
  });

  test('failed confirmation before enqueue is a known refusal', () async {
    clipboard.complete('private');
    await flow.paste();
    onConfirm = () => throw StateError('session unavailable');
    await flow.send();
    expect(flow.state, ClipboardSendState.rejected);
    expect(flow.preview, isNull);
    expect(submissions, isEmpty);
  });

  test('a new session cannot inherit an outstanding read', () async {
    final pending = flow.paste();
    current = target(Object());
    clipboard.complete('private');
    await pending;
    expect(flow.state, ClipboardSendState.targetChanged);
    expect(flow.preview, isNull);
  });

  for (final replacement in <String, ClipboardTarget?>{
    'revocation': null,
    'new session': target(Object()),
    'destination switch': (
      session: session,
      accountId: 'a',
      deviceId: 'desktop',
      keyFingerprint: 'key',
    ),
    'key rotation': target(session, key: 'new'),
    'account switch': (
      session: session,
      accountId: 'b',
      deviceId: 'phone',
      keyFingerprint: 'key',
    ),
  }.entries) {
    test('hide text without sending after ${replacement.key}', () async {
      clipboard.complete('private');
      await flow.paste();
      expect(flow.preview, 'private');
      current = replacement.value;
      expect(flow.preview, isNull);
      expect(flow.state, ClipboardSendState.targetChanged);
      current = phone;
      expect(flow.preview, isNull);
      expect(reads, 1);
      expect(submissions, isEmpty);
    });

    test('discard the preview after ${replacement.key}', () async {
      clipboard.complete('private');
      await flow.paste();
      current = replacement.value;
      await flow.send();
      expect(flow.state, ClipboardSendState.targetChanged);
      expect(flow.preview, isNull);
      expect(submissions, isEmpty);
    });
  }

  test('failed preview confirmation permanently clears the text', () async {
    clipboard.complete('private');
    await flow.paste();
    onConfirm = () => throw StateError('session unavailable');
    expect(flow.preview, isNull);
    expect(flow.state, ClipboardSendState.rejected);
    onConfirm = null;
    expect(flow.preview, isNull);
    expect(submissions, isEmpty);
  });

  test('preview confirmation cannot leak text or send on dismissal', () async {
    clipboard.complete('private');
    await flow.paste();
    late String? nested;
    onConfirm = () {
      onConfirm = null;
      nested = flow.preview;
      unawaited(flow.send());
      flow.cancel();
    };
    expect(flow.preview, isNull);
    expect(nested, isNull);
    expect(flow.state, ClipboardSendState.cancelled);
    expect(reads, 1);
    expect(submissions, isEmpty);
  });

  for (final unit in [0xd800, 0xdfff]) {
    test('reject an unpaired surrogate ($unit) before preview', () async {
      clipboard.complete('a${String.fromCharCode(unit)}b');
      await flow.paste();
      expect(flow.state, ClipboardSendState.unavailable);
      expect(flow.preview, isNull);
      await flow.send();
      expect(submissions, isEmpty);
      expect(reads, 1);
    });
  }

  test('preserve emoji and a literal replacement character', () async {
    const text = '\u{1f680}\ufffd';
    clipboard.complete(text);
    await flow.paste();
    expect(flow.preview, text);
    queue.complete(true);
    await flow.send();
    expect(submissions, [(phone, text)]);
    expect(reads, 1);
  });

  test('enforce the limit in UTF-8 bytes', () async {
    clipboard.complete('é' * (ManualClipboardSend.maxBytes ~/ 2 + 1));
    await flow.paste();
    expect(flow.state, ClipboardSendState.tooLarge);
    expect(flow.preview, isNull);
  });

  test('cancel clears a preview at the byte limit', () async {
    clipboard.complete('é' * (ManualClipboardSend.maxBytes ~/ 2));
    await flow.paste();
    expect(flow.state, ClipboardSendState.preview);
    flow.cancel();
    await flow.send();
    expect(flow.preview, isNull);
    expect(submissions, isEmpty);
  });

  test('blank text cannot be submitted', () async {
    clipboard.complete('  \n ');
    await flow.paste();
    await flow.send();
    expect(flow.state, ClipboardSendState.empty);
    expect(submissions, isEmpty);
  });

  test('read errors leave no preview', () async {
    final pending = flow.paste();
    clipboard.completeError(StateError('unavailable'));
    await pending;
    expect(flow.state, ClipboardSendState.unavailable);
    expect(flow.preview, isNull);
  });

  test('explicit refusal is distinct from uncertain submission', () async {
    clipboard.complete('text');
    await flow.paste();
    queue.complete(false);
    await flow.send();
    expect(flow.state, ClipboardSendState.rejected);
  });

  test('never retry after an ambiguous queue error', () async {
    clipboard.complete('text');
    await flow.paste();
    final pending = flow.send();
    queue.completeError(StateError('lost response'));
    await pending;
    await flow.send();
    expect(flow.state, ClipboardSendState.unknown);
    expect(submissions, hasLength(1));
  });
}

import 'package:conest/src/app_locales.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:conest/src/ui/own_sync_status.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'metered history hold explains the wait and keeps usage visible',
    (tester) async {
      const status = OwnSyncStatus(
        SyncPermission(allowed: false, limit: SyncLimit.historyAccounting),
        SyncPermission(allowed: false, limit: SyncLimit.filesMetered),
        [],
        quota: (
          day: 1,
          receivedHistory: 0,
          sentHistory: 7 << 20,
          receivedFile: 0,
          sentFile: 0,
          historyLimit: null,
          fileLimit: 1024 << 20,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showOwnSyncStatus(context, status),
              child: const Text('Show'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Show'));
      await tester.pumpAndSettle();
      final strings = l10nForCode('en');
      expect(find.text(strings.devicesSyncHistoryAccounting), findsOneWidget);
      expect(find.text(strings.devicesSyncMetered), findsOneWidget);
      expect(find.text('7 MiB'), findsOneWidget);
      expect(find.text(strings.devicesSyncPauseHint), findsNothing);
      expect(
        find.text(strings.devicesSyncHistorySpeed(strings.devicesSyncSteady)),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('linked-usage-locked')), findsNothing);
    },
  );

  testWidgets('usage distinguishes directional limits and exact final bytes', (
    tester,
  ) async {
    const allowed = SyncPermission(allowed: true);
    const status = OwnSyncStatus(
      allowed,
      allowed,
      [],
      quota: (
        day: 1,
        receivedHistory: 8 << 20,
        sentHistory: (8 << 20) - 1,
        receivedFile: 1024,
        sentFile: 0,
        historyLimit: 8 << 20,
        fileLimit: 1024 << 20,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showOwnSyncStatus(context, status),
            child: const Text('Show'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();
    expect(find.text('1970-01-02 UTC'), findsOneWidget);
    expect(find.text('8 MiB / 8 MiB'), findsOneWidget);
    expect(find.text('8388607 B / 8 MiB'), findsOneWidget);
    expect(find.text('1 KiB / 1024 MiB'), findsOneWidget);
    expect(find.text('0 B / 1024 MiB'), findsOneWidget);
    expect(find.byIcon(Icons.pause_circle_outline), findsOneWidget);
    expect(find.byKey(const ValueKey('linked-usage-locked')), findsNothing);
  });

  testWidgets('scheduled history retries remain visible with no active asks', (
    tester,
  ) async {
    const allowed = SyncPermission(allowed: true);
    const status = OwnSyncStatus(allowed, allowed, [
      (name: 'Phone', queued: 0, asked: 0, deferred: 2),
      (name: 'Laptop', queued: 1, asked: 1, deferred: 0),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showOwnSyncStatus(context, status),
            child: const Text('Show'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Active history requests 0'), findsOneWidget);
    expect(find.textContaining('Active history requests 1'), findsOneWidget);
    expect(
      find.text('Chats with a history retry scheduled: 2'),
      findsOneWidget,
    );
    expect(find.textContaining('retry scheduled: 0'), findsNothing);
    expect(find.byKey(const ValueKey('linked-usage-locked')), findsOneWidget);
    expect(find.byKey(const ValueKey('linked-usage')), findsNothing);
    expect(
      find.text('An empty queue does not confirm delivery.'),
      findsOneWidget,
    );
  });

  testWidgets('status separates waiting chats and avoids partial totals', (
    tester,
  ) async {
    const allowed = SyncPermission(allowed: true);
    const status = OwnSyncStatus(
      allowed,
      allowed,
      [
        (name: 'Phone', queued: 0, asked: 4, deferred: 4),
        (name: 'Laptop', queued: 1, asked: 2, deferred: 1),
      ],
      progress: [
        (active: 0, waiting: 5, partial: false),
        (active: 1, waiting: 255, partial: true),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showOwnSyncStatus(context, status),
            child: const Text('Show'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Active history requests 0'), findsOneWidget);
    expect(find.textContaining('Active history requests 1'), findsOneWidget);
    expect(find.text('Chats waiting for history 5'), findsOneWidget);
    expect(find.textContaining('255'), findsNothing);
    expect(
      find.text('The history queue is too long to count here.'),
      findsOneWidget,
    );
  });
}

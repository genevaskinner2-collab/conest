import 'dart:async';
import 'dart:io';

import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/matrix_room_screen.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

const _room = '!media:test';
const _file = {
  'type': 'm.room.message',
  'event_id': 'document',
  'sender': '@bob:test',
  'origin_server_ts': 1,
  'content': {
    'msgtype': 'm.file',
    'body': 'notes.txt',
    'url': 'mxc://test/file',
  },
};

// Hold the actual media save before either disk or native I/O.
class _Client extends MatrixClientService {
  _Client(this.native)
    : super(
        api: native,
        store: () async => (path: '/synthetic', passphrase: 'fixture'),
        onSession: (_) async {},
      );
  final FakeMatrixNative native;
  final lookups = <Completer<Directory?>>[];
  @override
  Future<Directory?> mediaCacheDirectory() {
    final lookup = Completer<Directory?>();
    lookups.add(lookup);
    return lookup.future;
  }

  void incoming({bool gap = false}) {
    native.emit({
      'type': 'timeline',
      'roomId': _room,
      'limited': gap,
      'events': [
        if (gap)
          _file
        else
          {
            ..._file,
            'event_id': 'next',
            'origin_server_ts': 2,
            'content': {'msgtype': 'm.text', 'body': 'Next message'},
          },
      ],
    });
  }
}

Future<_Client> _show(
  WidgetTester tester, {
  String user = 'alice',
  bool image = false,
  Completer<FilePickerResult?>? picker,
}) async {
  final native = FakeMatrixNative(FakeMatrixHub())
    ..rooms = [
      {'roomId': _room, 'name': 'Room'},
    ];
  final client = _Client(native);
  addTearDown(client.dispose);
  await client.signInWithPassword(
    homeserver: 'https://matrix.test',
    user: user,
    password: 'fixture',
  );
  client.timeline(_room).appendAll([
    if (!image)
      _file
    else
      {
        ..._file,
        'content': {
          'msgtype': 'm.image',
          'body': 'Sunset at the coast',
          'filename': 'photo.png',
          'url': 'mxc://test/image',
        },
      },
  ]);
  await tester.pumpWidget(
    MaterialApp(
      home: MatrixRoomScreen(
        client: client,
        roomId: _room,
        palette: ConestPalette(),
        pickAttachment: () => picker?.future ?? Future.value(),
      ),
    ),
  );
  await tester.pump();
  return client;
}

void main() {
  final download = find.widgetWithIcon(IconButton, Icons.download);

  testWidgets('Matrix room keeps one thumbnail request as live rows move', (
    tester,
  ) async {
    final client = await _show(tester, image: true);
    expect(client.lookups, hasLength(1));
    expect(find.text('Sunset at the coast'), findsOneWidget);
    final provider = tester.widget<Image>(find.byType(Image)).image;
    client.incoming();
    await tester.pump();
    await tester.pump();
    expect(find.text('Next message'), findsOneWidget);
    expect(tester.widget<Image>(find.byType(Image)).image, same(provider));
    expect(client.lookups, hasLength(1));
    client.lookups.single.completeError(StateError('thumbnail unavailable'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Image unavailable'), findsOneWidget);
    expect(find.text('Sunset at the coast'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Matrix room does not retry failed previews on every post', (
    tester,
  ) async {
    final client = await _show(tester, image: true);
    client.lookups.single.completeError(StateError('thumbnail unavailable'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Image unavailable'), findsOneWidget);
    client.incoming();
    await tester.pump();
    await tester.pump();
    expect(find.text('Next message'), findsOneWidget);
    expect(client.lookups, hasLength(1));
    expect(find.textContaining('Image unavailable'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Matrix room download follows its event as live rows move', (
    tester,
  ) async {
    final client = await _show(tester);
    await tester.tap(download);
    await tester.pump();
    expect(client.lookups, hasLength(1));
    expect(download, findsNothing);
    client.incoming();
    await tester.pump();
    await tester.pump();
    expect(find.text('Next message'), findsOneWidget);
    expect(find.text('notes.txt'), findsOneWidget);
    expect(download, findsNothing);
    client.lookups.single.completeError(StateError('private provider details'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Download failed'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await tester.tap(download);
    await tester.pump();
    expect(client.lookups, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
    client.lookups.last.complete(null);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  for (final cover in ['picker', 'inactive', 'dialog']) {
    testWidgets(
      'Matrix room download rejects late actions and errors under $cover',
      (tester) async {
        final picker = Completer<FilePickerResult?>();
        final client = await _show(tester, picker: picker);
        final context = tester.element(download);
        final retained = tester.widget<IconButton>(download).onPressed!;
        await tester.tap(download);
        await tester.pump();
        expect(client.lookups, hasLength(1));
        switch (cover) {
          case 'picker':
            await tester.tap(find.byIcon(Icons.attach_file));
          case 'inactive':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
          case 'dialog':
            unawaited(
              showDialog<void>(
                context: context,
                builder: (_) => const AlertDialog(content: Text('Cover')),
              ),
            );
        }
        await tester.pump();
        client.lookups.single.completeError(StateError('hidden failure'));
        await tester.pump();
        await tester.pump();
        retained();
        await tester.pump();
        switch (cover) {
          case 'picker':
            picker.complete(null);
          case 'inactive':
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
          case 'dialog':
            Navigator.of(context, rootNavigator: true).pop();
        }
        await tester.pump();
        expect(client.lookups, hasLength(1));
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsNothing);
        await tester.tap(download);
        await tester.pump();
        expect(client.lookups, hasLength(2));
        await tester.pumpWidget(const SizedBox.shrink());
        client.lookups.last.complete(null);
        await tester.pump();
      },
    );
  }

  for (final change in ['account', 'gap']) {
    testWidgets(
      'Matrix room download separates identical event IDs after $change',
      (tester) async {
        final old = await _show(tester);
        final retained = tester.widget<IconButton>(download).onPressed!;
        await tester.tap(download);
        await tester.pump();
        final _Client current;
        if (change == 'account') {
          current = await _show(tester, user: 'carol');
        } else {
          old.incoming(gap: true);
          await tester.pump();
          await tester.pump();
          current = old;
        }
        expect(download, findsOneWidget);
        retained();
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(old.lookups, hasLength(1));
        old.lookups.single.completeError(StateError('previous account'));
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsNothing);
        await tester.tap(download);
        await tester.pump();
        current.lookups.last.completeError(StateError('private location'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Download failed'), findsOneWidget);
        expect(find.textContaining('private'), findsNothing);
        expect(download, findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Matrix room download does not expose a failed thumbnail path', (
    tester,
  ) async {
    final client = await _show(tester, image: true);
    client.lookups.single.completeError(StateError('private location'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Image unavailable'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

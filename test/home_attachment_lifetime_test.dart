import 'dart:async';
import 'dart:io';

import 'package:conest/main.dart' as app;
import 'package:conest/src/build_info.dart';
import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/links/link_preview_data.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/platform_bridge.dart';
import 'package:conest/src/relay_client.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/update_service.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
const _selection = [
  {'name': 'demo.txt', 'path': '/synthetic/demo.txt', 'size': 1},
];

ContactRecord _peer(String name) => ContactRecord(
  accountId: 'account-$name',
  deviceId: name,
  alias: name,
  displayName: name,
  bio: '',
  relayCapable: false,
  publicKeyBase64: 'peer-$name',
  routeHints: const [],
  safetyNumber: '1234567890123456',
  trustedAt: DateTime.utc(2025),
);

// The timeline looks up existing conversations in the vault. Load the empty
// histories without a stored identity, so no transport can be started.
class _Vault extends VaultStore {
  _Vault(Directory root)
    : super(
        vaultFileProvider: () async => File('${root.path}/vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${root.path}/key'),
        ),
      );

  @override
  Future<VaultSnapshot> load() async => VaultSnapshot.empty().copyWith(
    contacts: [_peer('First'), _peer('Second')],
    conversations: [
      for (final name in ['First', 'Second', 'local'])
        ConversationRecord(
          id: name,
          kind: ConversationKind.direct,
          peerDeviceId: name,
          messages: const [],
        ),
    ],
  );

  @override
  Future<void> save(VaultSnapshot snapshot) async {}
}

class _Bridge extends PlatformBridge {
  final shares = StreamController<void>.broadcast(sync: true);
  final taps = StreamController<String>.broadcast(sync: true);
  Future<SharedContent?>? pending;
  Future<String?>? conversation;
  final clipboard = Completer<({String path, String name, String mimeType})?>();
  bool reading = false;
  bool android = false;

  @override
  bool get runsOnAndroid => android;

  @override
  Future<({String path, String name, String mimeType})?> takeClipboardMedia() {
    reading = true;
    return clipboard.future;
  }

  @override
  Stream<void> get shareAvailableEvents => shares.stream;

  @override
  Stream<String> get notificationOpens => taps.stream;

  @override
  Future<String?> takePendingConversation() async => conversation;

  @override
  Future<SharedContent?> takePendingShare() async {
    final next = pending;
    pending = null;
    return next;
  }

  void receive(SharedContent share) {
    pending = Future.value(share);
    shares.add(null);
  }
}

class _Directory extends Fake implements Directory {
  bool deleted = false;
  @override
  String get path => '/synthetic';
  @override
  Future<Directory> createTemp([String? prefix]) async => this;
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    deleted = true;
    return this;
  }
}

class _File extends Fake implements File {
  final pending = Completer<void>();
  int reads = 0;
  bool entered = false;
  @override
  String get path => '/synthetic/incoming.txt';
  @override
  Future<int> length() async {
    reads++;
    entered = true;
    await pending.future;
    return 1;
  }

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    entered = true;
    await pending.future;
    return this;
  }
}

class _Owner extends MessengerController {
  _Owner(Directory root)
    : super(
        vaultStore: _Vault(root),
        platformBridge: _Bridge(),
        dataRoot: () async => root,
        legacyAttachmentRoot: () async => root,
        relayClient: const RelayClient(),
        enableLongPoll: false,
        enablePairingBeacon: false,
        loadNativeMatrixClient: false,
        matrixCarrierEnabled: false,
        tdEngineFactory: () => null,
      );

  @override
  Object appModeOwner = Object();

  _Bridge get bridge => platformBridge as _Bridge;
  @override
  ({ContactRecord? contact, GroupRecord? group})? chatForNotification(
    String conversationId,
  ) => (contact: contactByDeviceId(conversationId), group: null);

  @override
  Future<void> setConversationDraft(
    ConversationKind kind,
    String id,
    String text,
  ) async {}

  @override
  void dispose() {
    unawaited(bridge.shares.close());
    unawaited(bridge.taps.close());
    super.dispose();
  }

  @override
  IdentityRecord? get identity => isReady ? _local : null;

  final _local = IdentityRecord(
    accountId: 'fixture',
    deviceId: 'local',
    displayName: 'Local',
    bio: '',
    pairingNonce: 'fixture',
    pairingEpochMs: 1,
    publicKeyBase64: 'local',
    privateKeyBase64: '',
    configuredRelays: const [],
    localRelayPort: 0,
    relayModeEnabled: false,
    autoUseContactRelays: false,
    notificationsEnabled: false,
    androidBackgroundRuntimeEnabled: false,
    suppressReadReceipts: true,
    lanAddresses: const [],
    safetyNumber: '1234567890123456',
    createdAt: DateTime.utc(2025),
  );

  @override
  final contacts = [_peer('First'), _peer('Second')];

  @override
  final groups = [
    GroupRecord(
      groupId: 'room',
      title: 'Weekend plans',
      ownerDeviceId: 'First',
      adminDeviceIds: const [],
      memberDeviceIds: const ['First', 'local'],
      removedDeviceIds: const [],
      membershipVersion: 1,
      createdAt: DateTime.utc(2025),
      updatedAt: DateTime.utc(2025),
    ),
  ];

  @override
  List<GroupRecord> get visibleGroups => groups;

  void changeMembers() {
    groups[0] = groups.single.copyWith(
      memberDeviceIds: const ['First', 'local', 'Second'],
      membershipVersion: 2,
    );
    notifyListeners();
  }

  final published = <(String, bool)>[];
  Completer<void>? groupUpload;
  bool requireConsent = false;

  @override
  Future<String> publishGroupFile({
    required String groupId,
    required String path,
    required String fileName,
    required String mimeType,
    String caption = '',
    String? scheduledOperationId,
    VoiceMessageMetadata? voiceMetadata,
    bool keepMetadata = false,
    bool acceptPartialMetadata = false,
    bool randomizeFileName = true,
  }) async {
    published.add((groupId, keepMetadata));
    await groupUpload?.future;
    if (requireConsent && !keepMetadata) {
      throw FileMetadataException(fileName);
    }
    return 'sent';
  }

  @override
  ContactRecord? contactByDeviceId(String deviceId) =>
      contacts.where((peer) => peer.deviceId == deviceId).firstOrNull;

  void changeProfile() {
    appModeOwner = Object();
    notifyListeners();
  }

  void replacePeer(ContactRecord peer) {
    contacts[0] = peer;
    notifyListeners();
  }

  void removeAndRestorePeer() {
    final peer = contacts.removeAt(0);
    notifyListeners();
    contacts.insert(0, peer);
    notifyListeners();
  }

  final prepare = Completer<void>();
  final answers = <bool>[];
  final ordinary = <(ContactPairingState, String)>[];
  final scheduled = <(String, String?, String)>[];
  Completer<void>? sendGate;
  Completer<void>? scheduleGate;

  @override
  Future<void> sendMessage({
    required ContactRecord contact,
    required String body,
    ChatMessage? replyTo,
    String? outgoingMessageId,
    LinkPreview? linkPreview,
  }) async {
    ordinary.add((contact.pairingState, body));
    await sendGate?.future;
  }

  @override
  Future<ScheduledMessage> scheduleAttachment({
    required ContactRecord contact,
    required StagedAttachment source,
    required DateTime scheduledAt,
    String caption = '',
    Future<bool> Function(FileMetadataException)? confirmKeepingMetadata,
  }) async {
    if (requireConsent &&
        !await confirmKeepingMetadata!(FileMetadataException(source.fileName))) {
      throw StateError('cancelled');
    }
    return _schedule(contact.deviceId, source.id, caption, scheduledAt);
  }

  @override
  Future<ScheduledMessage> scheduleTextMessage({
    required ConversationKind kind,
    required String conversationId,
    required String body,
    required DateTime scheduledAt,
  }) => _schedule(conversationId, null, body, scheduledAt);

  Future<ScheduledMessage> _schedule(
    String id,
    String? file,
    String body,
    DateTime due,
  ) async {
    scheduled.add((id, file, body));
    await scheduleGate?.future;
    return ScheduledMessage(
      id: 'later',
      conversationId: id,
      conversationKind: ConversationKind.direct.name,
      body: body,
      scheduledAtUtc: due.toUtc(),
      createdAt: DateTime.utc(2025),
    );
  }

  @override
  Future<void> sendStagedBundle({
    required ContactRecord contact,
    String caption = '',
    Future<bool> Function(StagedAttachment, AttachmentSpoolException)?
    confirmOriginalSourceFallback,
  }) async {
    final file = stagedAttachmentsFor(contact.deviceId).single;
    await prepare.future;
    answers.add(
      await confirmOriginalSourceFallback!(
        file,
        AttachmentSpoolException('copy failed', canUseOriginal: true),
      ),
    );
  }
}

void main() {
  final attach = find.widgetWithIcon(IconButton, Icons.attach_file_outlined);
  final files = <Completer<Object?>>[];
  late _Owner owner;
  late UpdateService updates;
  late ConestThemeController theme;
  final info = ConestBuildInfo(
    appName: 'Conest',
    packageName: 'test',
    version: '1',
    buildNumber: '1',
    channel: UpdateChannel.nightly,
    isDebugBuild: false,
  );

  Future<void> home(
    WidgetTester tester, {
    Future<String?>? notification,
  }) async {
    final root = Directory.systemTemp.createTempSync('conest-picker-');
    addTearDown(() => root.delete(recursive: true));
    final controller = owner = _Owner(root);
    owner.bridge.conversation = notification;
    addTearDown(controller.dispose);
    await tester.runAsync(() => controller.initialize(requireUnlock: true));
    await tester.pumpWidget(
      MaterialApp(
        home: app.HomeScreen(
          controller: controller,
          themeController: theme,
          updateService: updates,
          buildInfo: info,
          palette: app.ConestPalette(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> select(WidgetTester tester, String name) async {
    await tester.tap(find.text(name).first);
    await tester.pumpAndSettle();
    expect(attach, findsOneWidget);
  }

  Future<void> open(WidgetTester tester, {bool narrow = false}) async {
    tester.view.physicalSize = narrow
        ? const Size(390, 844)
        : const Size(1200, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    theme = ConestThemeController.memory();
    updates = UpdateService(
      buildInfo: info,
      targetPlatform: UpdateTargetPlatform.unsupported,
      applicationSupportDirectoryProvider: () async => Directory.systemTemp,
      tempDirectoryProvider: () async => Directory.systemTemp,
      exitCallback: (_) {},
    );
    addTearDown(theme.dispose);
    addTearDown(updates.dispose);
    files.clear();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) {
      final result = Completer<Object?>();
      files.add(result);
      return result.future;
    });
    await home(tester);
    await select(tester, 'First');
  }

  Future<void> pick(WidgetTester tester) async {
    final count = files.length;
    await tester.tap(attach);
    await tester.pumpAndSettle();
    expect(files.length, count + 1);
  }

  Future<void> send(WidgetTester tester) async {
    await pick(tester);
    files.single.complete(_selection);
    await tester.pumpAndSettle();
    expect(owner.stagedAttachmentsFor('First'), hasLength(1));
    await tester.tap(find.byIcon(Icons.send_rounded));
    await tester.pumpAndSettle();
  }

  TextField field(WidgetTester tester) => tester.widget<TextField>(
    find.byWidgetPredicate(
      (w) => w is TextField && w.contentInsertionConfiguration != null,
    ),
  );

  void stage({String caption = ''}) {
    owner.stageAttachments(
      contact: owner.contacts.first,
      items: [
        StagedAttachment(
          id: 'file',
          filePath: '/synthetic/retry.txt',
          sizeBytes: 1,
          fileName: 'retry.txt',
          mimeType: 'text/plain',
          caption: caption,
        ),
      ],
    );
  }

  Future<void> chooseDate(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Chat options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Schedule message'));
    await tester.pumpAndSettle();
    Navigator.of(
      tester.element(find.byType(DatePickerDialog)),
    ).pop(DateTime.now().add(const Duration(days: 1)));
    await tester.pumpAndSettle();
    expect(find.byType(TimePickerDialog), findsOneWidget);
  }

  Future<void> chooseTime(WidgetTester tester) async {
    Navigator.of(
      tester.element(find.byType(TimePickerDialog)),
    ).pop(const TimeOfDay(hour: 12, minute: 15));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Home compose lifetime schedules the returned caption after switching',
    (tester) async {
      await open(tester);
      stage(caption: 'Original caption');
      field(tester).controller!.text = 'Unrelated next draft';
      await tester.pumpAndSettle();
      await select(tester, 'Second');
      await select(tester, 'First');
      await chooseDate(tester);
      await chooseTime(tester);
      expect(owner.scheduled, [('First', 'file', 'Original caption')]);
      expect(field(tester).controller!.text, 'Unrelated next draft');
      expect(owner.stagedAttachmentsFor('First'), isEmpty);
    },
  );

  for (final change in ['profile', 'decline', 'tray', 'draft', 'rename']) {
    testWidgets('Home compose lifetime schedule time change=$change', (
      tester,
    ) async {
      await open(tester);
      stage();
      field(tester).controller!.text = 'A caption';
      await tester.pumpAndSettle();
      await chooseDate(tester);
      final peer = owner.contacts.first;
      switch (change) {
        case 'profile':
          owner.changeProfile();
        case 'decline':
          owner.replacePeer(
            peer.copyWith(pairingState: ContactPairingState.declined),
          );
        case 'tray':
          owner.removeStaged(deviceId: 'First', stagedId: 'file');
          stage(caption: 'Replacement');
        case 'draft':
          field(tester).controller!.text = 'Changed draft';
        case 'rename':
          owner.replacePeer(peer.copyWith(alias: 'Renamed'));
      }
      await tester.pumpAndSettle();
      await chooseTime(tester);
      if (change == 'rename') {
        expect(owner.scheduled, [('First', 'file', 'A caption')]);
        expect(field(tester).controller!.text, isEmpty);
        expect(owner.stagedAttachmentsFor('First'), isEmpty);
      } else {
        expect(owner.scheduled, isEmpty);
        if (change == 'tray') {
          expect(
            owner.stagedAttachmentsFor('First').single.caption,
            'Replacement',
          );
        }
        if (change == 'draft') {
          expect(field(tester).controller!.text, 'Changed draft');
        }
      }
    });
  }

  for (final file in [true, false]) {
    testWidgets(
      'Home compose lifetime delayed schedule preserves later edits file=$file',
      (tester) async {
        await open(tester);
        owner.scheduleGate = Completer<void>();
        if (file) stage();
        final composer = field(tester).controller!;
        composer.text = 'Schedule this';
        await tester.pumpAndSettle();
        await chooseDate(tester);
        await chooseTime(tester);
        expect(owner.scheduled, [
          ('First', file ? 'file' : null, 'Schedule this'),
        ]);
        composer.text = 'Next draft';
        await select(tester, 'Second');
        field(tester).controller!.text = 'Second draft';
        owner.scheduleGate!.complete();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(field(tester).controller!.text, 'Second draft');
        await select(tester, 'First');
        expect(field(tester).controller!.text, 'Next draft');
        expect(owner.stagedAttachmentsFor('First'), isEmpty);
      },
    );
  }

  testWidgets(
    'Home compose lifetime retains an identical edit and a reused tray id',
    (tester) async {
      await open(tester);
      owner.scheduleGate = Completer<void>();
      stage();
      final composer = field(tester).controller!;
      composer.text = 'Pending';
      await tester.pumpAndSettle();
      await chooseDate(tester);
      await chooseTime(tester);
      expect(owner.scheduled, [('First', 'file', 'Pending')]);
      owner.removeStaged(deviceId: 'First', stagedId: 'file');
      stage(caption: 'New file');
      composer.clear();
      composer.text = 'Pending';
      owner.scheduleGate!.complete();
      await tester.pumpAndSettle();
      expect(composer.text, 'Pending');
      expect(owner.stagedAttachmentsFor('First').single.caption, 'New file');
    },
  );

  for (final changed in [false, true]) {
    testWidgets('Home compose lifetime group membership changed=$changed', (
      tester,
    ) async {
      await open(tester);
      await tester.tap(find.text('Weekend plans'));
      await tester.pumpAndSettle();
      field(tester).controller!.text = 'For the group';
      await tester.pumpAndSettle();
      await chooseDate(tester);
      if (changed) owner.changeMembers();
      await tester.pumpAndSettle();
      await chooseTime(tester);
      expect(owner.scheduled, [if (!changed) ('room', null, 'For the group')]);
      expect(field(tester).controller!.text, changed ? 'For the group' : '');
    });

    testWidgets('Home compose lifetime consent owner changed=$changed', (
      tester,
    ) async {
      await open(tester);
      owner.requireConsent = true;
      stage(caption: 'Try again');
      await tester.pumpAndSettle();
      await chooseDate(tester);
      await chooseTime(tester);
      final approve = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(FilledButton),
      );
      expect(approve, findsOneWidget);
      if (changed) {
        owner.changeProfile();
      } else {
        await tester.tap(approve);
      }
      await tester.pumpAndSettle();
      expect(approve, findsNothing);
      expect(owner.scheduled, [if (!changed) ('First', 'file', 'Try again')]);
    });
  }

  testWidgets(
    'Home compose lifetime menu cannot inherit a replacement profile',
    (tester) async {
      await open(tester);
      field(tester).controller!.text = 'Old draft';
      await tester.tap(find.byTooltip('Chat options'));
      await tester.pumpAndSettle();
      owner.changeProfile();
      await tester.pumpAndSettle();
      field(tester).controller!.text = 'New draft';
      await tester.tap(find.text('Schedule message'));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsNothing);
      expect(field(tester).controller!.text, 'New draft');
    },
  );

  for (final accepted in [true, false]) {
    testWidgets('Home compose lifetime picker pending to accepted=$accepted', (
      tester,
    ) async {
      await open(tester);
      final pending = owner.contacts.first.copyWith(
        pairingState: ContactPairingState.awaitingAcceptance,
        pairingRequestId: 'original',
      );
      owner.replacePeer(pending);
      await tester.pumpAndSettle();
      field(tester).controller!.text = 'For the file';
      await pick(tester);
      owner.replacePeer(
        pending.copyWith(
          pairingRequestId: accepted ? 'refreshed' : 'original',
          pairingState: accepted
              ? ContactPairingState.accepted
              : ContactPairingState.declined,
        ),
      );
      await tester.pumpAndSettle();
      files.single.complete(_selection);
      await tester.pumpAndSettle();
      expect(owner.stagedAttachmentsFor('First'), hasLength(accepted ? 1 : 0));
      expect(field(tester).controller!.text, 'For the file');
    });

    testWidgets('Home compose lifetime pending to accepted=$accepted', (
      tester,
    ) async {
      await open(tester);
      final pending = owner.contacts.first.copyWith(
        pairingState: ContactPairingState.awaitingAcceptance,
        pairingRequestId: 'request',
      );
      owner.replacePeer(pending);
      await tester.pumpAndSettle();
      expect(field(tester).enabled, isTrue);
      await tester.tap(find.byTooltip('Chat options'));
      await tester.pumpAndSettle();
      expect(find.text('Schedule message'), findsNothing);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      field(tester).controller!.text = 'Pending';
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.send_rounded));
      await tester.pumpAndSettle();
      expect(owner.ordinary, [
        (ContactPairingState.awaitingAcceptance, 'Pending'),
      ]);
      field(tester).controller!.text = 'Another draft';
      await tester.pumpAndSettle();
      owner.replacePeer(
        pending.copyWith(
          pairingState: accepted
              ? ContactPairingState.accepted
              : ContactPairingState.declined,
        ),
      );
      await tester.pumpAndSettle();
      expect(field(tester).enabled, accepted);
      expect(field(tester).controller!.text, 'Another draft');
      if (accepted) {
        await tester.tap(find.byIcon(Icons.send_rounded));
        await tester.pumpAndSettle();
        expect(owner.ordinary.last, (
          ContactPairingState.accepted,
          'Another draft',
        ));
      } else {
        expect(owner.ordinary, hasLength(1));
      }
    });
  }

  for (final sending in [false, true]) {
    testWidgets(
      'Home compose lifetime forgets removed contact sending=$sending',
      (tester) async {
        await open(tester);
        field(tester).controller!.text = 'Only for the old conversation';
        await tester.pumpAndSettle();
        if (sending) {
          owner.sendGate = Completer<void>();
          await tester.tap(find.byIcon(Icons.send_rounded));
          await tester.pumpAndSettle();
          expect(owner.ordinary, hasLength(1));
        }
        owner.removeAndRestorePeer();
        await tester.pumpAndSettle();
        owner.sendGate?.completeError(StateError('write interrupted'));
        await tester.pumpAndSettle();
        expect(field(tester).controller!.text, isEmpty);
      },
    );
  }

  const sharedFile = (
    name: 'shared.txt',
    path: '/synthetic/shared.txt',
    mimeType: 'text/plain',
  );
  final dialog = find.byType(AlertDialog);
  Finder target(String title) =>
      find.descendant(of: dialog, matching: find.text(title));

  Future<void> startPaste(WidgetTester tester) async {
    owner.bridge.android = true;
    await tester.tap(find.byWidget(field(tester)));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(owner.bridge.reading, isTrue);
  }

  testWidgets('Home native input never redirects clipboard media to a group', (
    tester,
  ) async {
    await open(tester);
    await startPaste(tester);
    await tester.tap(find.text('Weekend plans'));
    await tester.pumpAndSettle();
    owner.bridge.clipboard.complete(sharedFile);
    await tester.pumpAndSettle();
    expect(owner.published, isEmpty);
  });

  for (final switchChat in [false, true]) {
    testWidgets('Home native input delayed text paste switch=$switchChat', (
      tester,
    ) async {
      await open(tester);
      final text = Completer<Object?>();
      var requested = false;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method != 'Clipboard.getData') return null;
          requested = true;
          return text.future;
        },
      );
      await startPaste(tester);
      owner.bridge.clipboard.complete(null);
      await tester.pump();
      expect(requested, isTrue);
      if (switchChat) await select(tester, 'Second');
      text.complete({'text': 'Pasted here'});
      await tester.pumpAndSettle();
      expect(field(tester).controller!.text, switchChat ? '' : 'Pasted here');
    });
  }

  testWidgets(
    'Home native input serializes two shares without replacing edits',
    (tester) async {
      await open(tester);
      field(tester).controller!.text = 'Unrelated draft';
      owner.bridge.receive(const SharedContent(text: 'First share'));
      await tester.pumpAndSettle();
      owner.bridge.receive(const SharedContent(text: 'Second share'));
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);
      expect(owner.bridge.pending, isNull);
      await tester.tap(target('Second'));
      await tester.pumpAndSettle();
      expect(field(tester).controller!.text, 'First share');
      expect(dialog, findsOneWidget);
      await tester.tap(target('Weekend plans'));
      await tester.pumpAndSettle();
      expect(field(tester).controller!.text, 'Second share');
      await select(tester, 'First');
      expect(field(tester).controller!.text, 'Unrelated draft');
      await select(tester, 'Second');
      expect(field(tester).controller!.text, 'First share');
    },
  );

  for (final switchOwner in [false, true]) {
    testWidgets(
      'Home native input covered share waits for the same profile switched=$switchOwner',
      (tester) async {
        await open(tester);
        unawaited(
          showDialog<void>(
            context: tester.element(attach),
            builder: (_) => const AlertDialog(title: Text('Other task')),
          ),
        );
        await tester.pumpAndSettle();
        owner.bridge.receive(const SharedContent(text: 'Hidden share'));
        await tester.pumpAndSettle();
        expect(find.text('Other task'), findsOneWidget);
        expect(target('Second'), findsNothing);
        expect(owner.bridge.pending, isNull);
        if (switchOwner) owner.changeProfile();
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        if (switchOwner) {
          expect(dialog, findsNothing);
          expect(field(tester).controller!.text, isEmpty);
        } else {
          await tester.tap(target('Second'));
          await tester.pumpAndSettle();
          expect(field(tester).controller!.text, 'Hidden share');
        }
      },
    );
  }

  testWidgets('Home native input bounds drop metadata reads before staging', (
    tester,
  ) async {
    await open(tester);
    const cap = MessengerController.maxAttachmentsPerSend;
    final file = _File()..pending.complete();
    final drop = tester.widget<DropTarget>(find.byType(DropTarget)).onDragDone!;
    final batch = List.generate(
      cap * 4,
      (i) => DropItemFile('/synthetic/item-$i.txt'),
    );
    IOOverrides.runZoned(
      () => drop(
        DropDoneDetails(
          files: batch,
          localPosition: Offset.zero,
          globalPosition: Offset.zero,
        ),
      ),
      createFile: (_) => file,
    );
    await tester.pumpAndSettle();
    expect(file.reads, cap);
    final staged = owner.stagedAttachmentsFor('First');
    expect(staged, hasLength(cap));
    expect(staged.last.fileName, 'item-${cap - 1}.txt');
  });

  testWidgets('Home native input ignores pending share from old profile', (
    tester,
  ) async {
    await open(tester);
    final pending = Completer<SharedContent?>();
    owner.bridge.pending = pending.future;
    owner.bridge.shares.add(null);
    await tester.pump();
    owner.changeProfile();
    pending.complete(const SharedContent(text: 'First profile'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
  });

  testWidgets('Home native input ignores replaced share destination', (
    tester,
  ) async {
    await open(tester);
    owner.bridge.receive(const SharedContent(files: [sharedFile]));
    await tester.pumpAndSettle();
    final choose = tester
        .widget<ListTile>(
          find.ancestor(
            of: target('Weekend plans'),
            matching: find.byType(ListTile),
          ),
        )
        .onTap!;
    owner.changeMembers();
    choose();
    await tester.pumpAndSettle();
    expect(owner.published, isEmpty);
    expect(attach, findsOneWidget);
  });

  testWidgets(
    'Home native input binds broadcasts and pending taps to one owner',
    (tester) async {
      await open(tester);
      final original = owner;
      final pending = Completer<String?>();
      await home(tester, notification: pending.future);
      await home(tester);
      await select(tester, 'First');
      final composer = field(tester).controller!;
      original.bridge.taps.add('Second');
      pending.complete('Second');
      await tester.pumpAndSettle();
      expect(field(tester).controller, same(composer));
      owner.bridge.taps.add('Second');
      await tester.pumpAndSettle();
      expect(field(tester).controller, isNot(same(composer)));
      owner.bridge.receive(const SharedContent(text: 'Expected'));
      await tester.pumpAndSettle();
      await tester.tap(target('First'));
      await tester.pumpAndSettle();
      expect(field(tester).controller!.text, 'Expected');
    },
  );

  testWidgets(
    'Home native input isolates cached draft after profile replacement',
    (tester) async {
      await open(tester);
      field(tester).controller!.text = 'Existing draft';
      await select(tester, 'Second');
      await select(tester, 'First');
      expect(field(tester).controller!.text, 'Existing draft');
      owner.changeProfile();
      await tester.pumpAndSettle();
      await select(tester, 'First');
      expect(field(tester).controller!.text, isEmpty);
    },
  );

  for (final switchChat in [false, true]) {
    testWidgets(
      'Home native input preserves new edits during shared group upload switch=$switchChat',
      (tester) async {
        await open(tester);
        final pending = owner.groupUpload = Completer<void>();
        owner.bridge.receive(
          const SharedContent(
            files: [sharedFile, sharedFile],
            text: 'shared text',
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(target('Weekend plans'));
        await tester.pumpAndSettle();
        expect(owner.published, hasLength(1));
        if (switchChat) await select(tester, 'Second');
        field(tester).controller!.text = 'New edits';
        pending.complete();
        await tester.pumpAndSettle();
        expect(field(tester).controller!.text, 'New edits');
        expect(owner.published, hasLength(switchChat ? 1 : 2));
      },
    );
  }

  testWidgets(
    'Home native input never sends delayed keyboard content into a group',
    (tester) async {
      await open(tester);
      final file = _File();
      final directory = _Directory();
      IOOverrides.runZoned(
        () => field(tester).contentInsertionConfiguration!.onContentInserted(
          KeyboardInsertedContent(
            mimeType: 'image/gif',
            uri: 'content://fixture',
            data: Uint8List.fromList([1]),
          ),
        ),
        createFile: (_) => file,
        getSystemTempDirectory: () => directory,
      );
      await tester.pump();
      expect(file.entered, isTrue);
      await tester.tap(find.text('Weekend plans'));
      await tester.pumpAndSettle();
      file.pending.complete();
      await tester.pumpAndSettle();
      expect(directory.deleted, isTrue);
      expect(owner.published, isEmpty);
      expect(owner.stagedAttachmentsFor('First'), isEmpty);
    },
  );

  for (final switchChat in [false, true]) {
    testWidgets(
      'Home native input rechecks file drop after size lookup switch=$switchChat',
      (tester) async {
        await open(tester);
        final file = _File();
        final drop = tester
            .widget<DropTarget>(find.byType(DropTarget))
            .onDragDone!;
        IOOverrides.runZoned(
          () => drop(
            DropDoneDetails(
              files: [DropItemFile(file.path)],
              localPosition: Offset.zero,
              globalPosition: Offset.zero,
            ),
          ),
          createFile: (_) => file,
        );
        await tester.pump();
        expect(file.entered, isTrue);
        if (switchChat) await select(tester, 'Second');
        file.pending.complete();
        await tester.pumpAndSettle();
        expect(
          owner.stagedAttachmentsFor('First'),
          hasLength(switchChat ? 0 : 1),
        );
        expect(owner.stagedAttachmentsFor('Second'), isEmpty);
      },
    );
  }

  testWidgets('Home native input stops dropped group files on profile change', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Weekend plans'));
    await tester.pumpAndSettle();
    final pending = owner.groupUpload = Completer<void>();
    final drop = tester.widget<DropTarget>(find.byType(DropTarget)).onDragDone!;
    drop(
      DropDoneDetails(
        files: [DropItemFile(sharedFile.path), DropItemFile(sharedFile.path)],
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
      ),
    );
    await tester.pump();
    expect(owner.published, hasLength(1));
    owner.changeProfile();
    pending.complete();
    await tester.pumpAndSettle();
    expect(owner.published, hasLength(1));
  });

  Future<void> groupMenu(WidgetTester tester) async {
    await open(tester);
    await tester.tap(find.text('Weekend plans'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.attach_file_outlined));
    await tester.pumpAndSettle();
  }

  Future<void> groupPicker(WidgetTester tester, {bool schedule = false}) async {
    await groupMenu(tester);
    await tester.tap(find.text(schedule ? 'Schedule file' : 'Share file now'));
    await tester.pumpAndSettle();
    expect(files, hasLength(1));
  }

  for (final action in ['Share file now', 'Schedule file']) {
    testWidgets('Home attachment picker open menu cannot retarget $action', (
      tester,
    ) async {
      await groupMenu(tester);
      owner.changeProfile();
      await tester.pumpAndSettle();
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      expect(files, isEmpty);
    });
  }

  for (final schedule in [false, true]) {
    testWidgets(
      'Home attachment picker rejects changed group members schedule=$schedule',
      (tester) async {
        await groupPicker(tester, schedule: schedule);
        owner.changeMembers();
        files.single.complete(_selection);
        await tester.pumpAndSettle();
        expect(find.byType(DatePickerDialog), findsNothing);
        expect(owner.published, isEmpty);
      },
    );
  }

  for (final retired in [false, true]) {
    testWidgets(
      'Home attachment picker checks group owner on consent retired=$retired',
      (tester) async {
        await groupPicker(tester);
        owner.requireConsent = true;
        files.single.complete(_selection);
        await tester.pumpAndSettle();
        expect(owner.published, [('room', false)]);
        final approve = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(FilledButton),
        );
        expect(approve, findsOneWidget);
        if (retired) {
          owner.changeMembers();
          await tester.pumpAndSettle();
          expect(approve, findsNothing);
        } else {
          await tester.tap(approve);
          await tester.pumpAndSettle();
        }
        expect(owner.published, [
          ('room', false),
          if (!retired) ('room', true),
        ]);
      },
    );
  }

  testWidgets(
    'Home attachment picker stops group batch before late metadata prompt',
    (tester) async {
      await groupPicker(tester);
      owner.requireConsent = true;
      final pending = owner.groupUpload = Completer<void>();
      files.single.complete([..._selection, ..._selection]);
      await tester.pumpAndSettle();
      expect(owner.published, [('room', false)]);
      await select(tester, 'Second');
      pending.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(owner.published, [('room', false)]);
    },
  );

  testWidgets(
    'Home attachment picker ignores repeated taps and retries after cancel',
    (tester) async {
      await open(tester, narrow: true);
      final repeat = tester.widget<IconButton>(attach).onPressed!;
      repeat();
      repeat();
      await tester.pumpAndSettle();
      expect(files, hasLength(1));
      files.single.complete(null);
      await tester.pumpAndSettle();
      await pick(tester);
      owner.replacePeer(owner.contacts.first.copyWith(alias: 'Renamed'));
      files.last.complete(_selection);
      await tester.pumpAndSettle();
      expect(owner.stagedAttachmentsFor('First').single.fileName, 'demo.txt');
    },
  );

  for (final change in [
    'chat',
    'profile',
    'remove and restore',
    'signing key changed',
    'archived',
    'replacement',
    'covered',
  ]) {
    testWidgets('Home attachment picker drops selection after $change', (
      tester,
    ) async {
      await open(tester);
      await pick(tester);
      final original = owner;
      switch (change) {
        case 'chat':
          await select(tester, 'Second');
          await select(tester, 'First');
        case 'profile':
          owner.changeProfile();
        case 'remove and restore':
          owner.removeAndRestorePeer();
        case 'signing key changed':
          owner.replacePeer(
            owner.contacts.first.copyWith(
              signingPublicKeyBase64: 'replacement',
            ),
          );
        case 'archived':
          owner.replacePeer(
            owner.contacts.first.copyWith(remoteRemovedAt: DateTime.utc(2026)),
          );
        case 'replacement':
          await home(tester);
        case 'covered':
          unawaited(
            showDialog<void>(
              context: tester.element(attach),
              builder: (_) => const AlertDialog(title: Text('Other task')),
            ),
          );
          await tester.pumpAndSettle();
      }
      files.single.complete(_selection);
      await tester.pumpAndSettle();
      expect(original.stagedAttachmentsFor('First'), isEmpty);
      expect(owner.stagedAttachmentsFor('First'), isEmpty);
      expect(owner.stagedAttachmentsFor('Second'), isEmpty);
    });
  }

  testWidgets(
    'Home attachment picker rejects retained action from another chat',
    (tester) async {
      await open(tester);
      final old = tester.widget<IconButton>(attach).onPressed!;
      await select(tester, 'Second');
      old();
      await tester.pumpAndSettle();
      expect(files, isEmpty);
      await pick(tester);
      files.single.complete(_selection);
      await tester.pumpAndSettle();
      expect(owner.stagedAttachmentsFor('Second').single.fileName, 'demo.txt');
    },
  );

  testWidgets(
    'Home attachment picker older result cannot unlock newer chooser',
    (tester) async {
      await open(tester);
      await pick(tester);
      await select(tester, 'Second');
      await pick(tester);
      files.first.complete(_selection);
      await tester.pumpAndSettle();
      await tester.tap(attach);
      await tester.pumpAndSettle();
      expect(files, hasLength(2));
      expect(owner.stagedAttachmentsFor('First'), isEmpty);
      files.last.complete(_selection);
      await tester.pumpAndSettle();
      expect(owner.stagedAttachmentsFor('Second').single.fileName, 'demo.txt');
    },
  );

  testWidgets('Home attachment picker drops late picker error after close', (
    tester,
  ) async {
    await open(tester);
    await pick(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    files.single.completeError(PlatformException(code: 'fixture'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Home attachment picker rejects queued confirmation after chat switch',
    (tester) async {
      await open(tester);
      await send(tester);
      await select(tester, 'Second');
      owner.prepare.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(owner.answers, [false]);
    },
  );

  testWidgets('Home attachment picker retires covered confirmation alone', (
    tester,
  ) async {
    await open(tester);
    await send(tester);
    owner.prepare.complete();
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    final approve = tester
        .widget<FilledButton>(
          find.descendant(of: dialog, matching: find.byType(FilledButton)),
        )
        .onPressed!;
    unawaited(
      showDialog<void>(
        context: tester.element(dialog),
        builder: (_) => const AlertDialog(title: Text('Other task')),
      ),
    );
    await tester.pumpAndSettle();
    approve();
    await tester.pumpAndSettle();
    expect(find.text('Other task'), findsOneWidget);
    expect(owner.answers, isEmpty);
    owner.changeProfile();
    await tester.pumpAndSettle();
    expect(owner.answers, [false]);
    expect(find.text('Other task'), findsOneWidget);
    expect(dialog, findsOneWidget);
  });

  for (final retired in [false, true]) {
    testWidgets(
      'Home attachment picker checks prompt owner on approval retired=$retired',
      (tester) async {
        await open(tester);
        await send(tester);
        owner.prepare.complete();
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        if (retired) {
          owner.changeProfile();
          await tester.pumpAndSettle();
        }
        final approve = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(FilledButton),
        );
        if (approve.evaluate().isNotEmpty) await tester.tap(approve);
        await tester.pumpAndSettle();
        expect(owner.answers, [!retired]);
      },
    );
  }
}

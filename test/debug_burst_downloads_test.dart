import 'dart:async';
import 'dart:convert';

import 'package:conest/src/debug_auto_run.dart';
import 'package:conest/src/group_file_download.dart';
import 'package:conest/src/group_file_manifest.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

const _size = 50 << 20;
final _start = DateTime.utc(2026, 12, 1);
const _members = ['android', 'linux', 'windows'];

String _key(String device) =>
    base64Encode(List.filled(32, _members.indexOf(device) + 1));

String _invite(String id) => ContactInvite(
  version: 6,
  accountId: 'account-$id',
  deviceId: id,
  displayName: 'lab-$id',
  bio: '',
  pairingNonce: 'nonce',
  pairingEpochMs: 1,
  relayCapable: false,
  publicKeyBase64: _key(id),
  signingPublicKeyBase64: _key(id),
  irohEndpointId: 'endpoint-$id',
  signatureBase64: base64Encode(List.filled(64, 0)),
  routeHints: const [],
).encodePayload();

class _Controller extends Fake implements MessengerController {
  _Controller({String self = 'android', String owner = 'windows'}) {
    identity = IdentityRecord(
      deviceId: self,
      accountId: 'account-$self',
      displayName: 'lab-$self',
      bio: '',
      pairingNonce: 'nonce',
      pairingEpochMs: 1,
      publicKeyBase64: _key(self),
      privateKeyBase64: '',
      signingPublicKeyBase64: _key(self),
      configuredRelays: const [],
      localRelayPort: 0,
      relayModeEnabled: false,
      autoUseContactRelays: false,
      notificationsEnabled: false,
      androidBackgroundRuntimeEnabled: false,
      suppressReadReceipts: false,
      lanAddresses: const [],
      safetyNumber: '',
      createdAt: _start,
    );
    contacts = [
      for (final id in _members)
        if (id != self)
          ContactRecord(
            accountId: 'account-$id',
            deviceId: id,
            alias: id,
            displayName: 'lab-$id',
            bio: '',
            relayCapable: false,
            publicKeyBase64: _key(id),
            routeHints: const [],
            safetyNumber: '',
            trustedAt: _start,
            transportIdentityVerifiedAt: _start,
            signingPublicKeyBase64: _key(id),
          ),
    ];
    groups = [
      GroupRecord(
        groupId: 'group',
        title: 'lab-all',
        ownerDeviceId: owner,
        adminDeviceIds: const [],
        memberDeviceIds: _members,
        removedDeviceIds: const [],
        memberProfiles: [
          for (final id in _members)
            GroupMemberProfile(
              accountId: 'account-$id',
              deviceId: id,
              displayName: 'lab-$id',
              bio: '',
              relayCapable: false,
              publicKeyBase64: _key(id),
              signingPublicKeyBase64: _key(id),
              routeHints: const [],
            ),
        ],
        membershipVersion: 1,
        createdAt: _start,
        updatedAt: _start,
      ),
    ];
  }

  @override
  String? debugBuildId = 'debug-fixture';
  @override
  late final IdentityRecord identity;
  @override
  late List<ContactRecord> contacts;
  @override
  late List<GroupRecord> groups;
  final messages = <ChatMessage>[];
  final states = <String, GroupFileDownloadState>{};
  final requests = <String>[];
  int cap = 100 << 20;
  @override
  int effectiveMaxAttachmentSizeFor(ContactRecord contact) => cap;
  @override
  List<ChatMessage> messagesForGroup(String groupId) => messages;
  @override
  GroupFileDownloadState groupFileDownloadState(String eventId) =>
      states[eventId] ?? GroupFileDownloadState.waiting;
  @override
  GroupFilePreference groupFilePreference(String groupId, String eventId) =>
      GroupFilePreference(
        groupId: groupId,
        eventId: eventId,
        paused: eventId == 'paused',
        accepted: eventId == 'accepted',
      );
  @override
  Future<void> downloadGroupFile(
    String groupId,
    String eventId, {
    bool ignoreReserve = false,
  }) async {
    requests.add('$groupId/$eventId/$ignoreReserve');
  }
}

DebugBurstDownloads? _arm(
  _Controller controller, {
  TransportKind? only = TransportKind.iroh,
  String what = 'burst',
  bool strict = true,
  List<String> invites = const [],
  String group = 'lab-all',
  int bytes = _size,
}) {
  final owner =
      controller.identity.deviceId == controller.groups.single.ownerDeviceId;
  return DebugBurstDownloads.start(
    controller,
    DebugRunRequest(
      what: what,
      name: controller.identity.displayName,
      onlyTransport: only,
      existingAccountsOnly: strict,
      expectContacts: 2,
      approve: true,
      invites: invites,
      group: owner ? group : null,
      expectGroup: owner ? null : group,
      deadline: const Duration(minutes: 45),
      burstFileSizes: [bytes],
    ),
    _start,
  );
}

ChatMessage _offer(
  String id, {
  String peer = 'linux',
  String? name,
  int size = _size,
  bool old = false,
  String? author,
  String? event,
  bool claimed = false,
  bool untrusted = false,
  String mime = 'application/octet-stream',
}) => ChatMessage(
  id: id,
  conversationId: 'group',
  senderDeviceId: peer,
  recipientDeviceId: 'group',
  body: '',
  outbound: false,
  state: DeliveryState.delivered,
  untrusted: untrusted,
  createdAt: old ? _start.subtract(const Duration(seconds: 1)) : _start,
  groupHistoryAuthorDeviceId: author ?? peer,
  groupHistoryEventId: event ?? id,
  groupHistoryClaimed: claimed,
  groupFile: GroupFileManifest(
    fileName: name ?? 'lab-$size.bin',
    mimeType: mime,
    sizeBytes: size,
    fileHash: 'a' * 64,
    pieceHashes: List.filled(
      (size + GroupFileManifest.pieceSize - 1) ~/ GroupFileManifest.pieceSize,
      'b' * 64,
    ),
  ),
);

Future<void> _step(String name, Future<Object?> Function() work) async {
  await work();
}

void main() {
  test(
    'only strict Debug lab-all bursts with suitable routes can give consent',
    () {
      final c = _Controller();
      expect(_arm(c, only: null), isNotNull);
      expect(_arm(c, strict: false), isNull);
      expect(_arm(c, what: 'calls'), isNull);
      expect(_arm(c, group: 'lab-other'), isNull);
      expect(_arm(c, bytes: _size + 1), isNull);
      for (final route in TransportKind.values.where(
        (t) => t != TransportKind.iroh,
      )) {
        expect(_arm(c, only: route), isNull);
      }
      c.cap = _size - 1;
      expect(_arm(c), isNull);
      c.cap = _size;
      c.debugBuildId = null;
      expect(_arm(c), isNull);
    },
  );

  test(
    'both gate orders bind all prior invites to the signed group roster',
    () {
      for (final order in [_members, _members.reversed.toList()]) {
        for (final (index, id) in order.indexed) {
          final c = _Controller(self: id, owner: order.last);
          final invites = order.take(index).map(_invite).toList();
          expect(_arm(c, invites: invites), isNotNull);
          expect(_arm(c, invites: [...invites, 'invalid']), isNull);
          if (index == 2) {
            expect(_arm(c, invites: invites.reversed.toList()), isNull);
            expect(_arm(c, invites: [invites.first, 'invalid']), isNull);
          }
        }
      }
    },
  );

  test(
    'at most one exact fixture per peer, including repeated ticks and duplicate events',
    () async {
      final c = _Controller();
      final watcher = _arm(c)!;
      c.messages.addAll([
        _offer('one'),
        _offer('one'),
        _offer('more'),
        _offer('two', peer: 'windows'),
      ]);
      watcher.poll(_step);
      watcher.poll(_step);
      expect(c.requests, ['group/one/false', 'group/two/false']);
      expect(watcher.pending, isTrue);
      c.states['one'] = c.states['two'] = GroupFileDownloadState.complete;
      await Future<void>.delayed(Duration.zero);
      expect(watcher.pending, isFalse);
    },
  );

  test(
    'malformed, stale, untrusted and wrong-author offers cannot use the allowance',
    () {
      final c = _Controller();
      final watcher = _arm(c)!;
      c.messages.addAll([
        _offer('own', peer: 'android'),
        _offer('other', peer: 'unknown'),
        _offer('stale', old: true),
        _offer('uncertain', untrusted: true),
        _offer('different', author: 'windows'),
        _offer('wrong', event: 'else'),
        _offer('claim', claimed: true),
        _offer('too-big', size: _size + 1),
        _offer('small', size: 1024),
        _offer('mime', mime: 'text/plain'),
        _offer('name', name: 'lab-052428800.bin'),
        _offer('extra', name: 'lab-52428800.bin.bak'),
      ]);
      watcher.poll(_step);
      expect(c.requests, isEmpty);
      c.messages.add(_offer('exact'));
      watcher.poll(_step);
      expect(c.requests, ['group/exact/false']);
    },
  );

  test(
    'changed pin, paused files and existing transfers do not acquire consent',
    () {
      for (final id in [
        'changed',
        'paused',
        'accepted',
        'active',
        'finished',
      ]) {
        final c = _Controller();
        final watcher = _arm(c)!;
        if (id == 'changed') {
          c.contacts[0] = c.contacts.first.copyWith(
            signingPublicKeyBase64: 'other',
          );
        }
        c.states['active'] = GroupFileDownloadState.downloading;
        c.states['finished'] = GroupFileDownloadState.complete;
        c.messages.add(_offer(id));
        watcher.poll(_step);
        expect(c.requests, isEmpty, reason: id);
      }
    },
  );

  test(
    'defer local checking and close before invoking a queued acceptance',
    () async {
      final c = _Controller();
      final watcher = _arm(c)!;
      c.messages.add(_offer('early'));
      c.states['early'] = GroupFileDownloadState.checking;
      watcher.poll(_step);
      expect(c.requests, isEmpty);
      c.states['early'] = GroupFileDownloadState.waiting;
      final proceed = Completer<void>();
      watcher.poll((name, work) async {
        await proceed.future;
        await work();
      });
      watcher.close();
      proceed.complete();
      await Future<void>.delayed(Duration.zero);
      watcher.poll(_step);
      expect(c.requests, isEmpty);
      expect(watcher.pending, isFalse);
    },
  );
}

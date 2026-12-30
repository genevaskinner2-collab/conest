import 'dart:async';
import 'dart:collection' show ListBase, UnmodifiableListView;
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate' show ReceivePort, SendPort;
import 'dart:math';

import 'file_privacy_controller_cases.dart';
import 'bitchat_hidden_controller_cases.dart';

import 'package:crypto/crypto.dart' as hashes;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, listEquals;
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryButton, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:conest/src/isolated_lab_files.dart';
import 'package:conest/src/activity_counters.dart';
import 'package:conest/src/ui/automatic_download_settings.dart';
import 'package:conest/src/ui/localized_labels.dart' show deliveryStateLabel;
import 'package:conest/src/group_account_member.dart';
import 'support/group_accounts_fixture.dart';
import 'support/lan_size_matrix.dart';
import 'support/synthetic_opus.dart';
import 'package:conest/main.dart' as app;
import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/ui/internet_transports.dart';
import 'package:conest/src/ui/tor_carrier_panel.dart';
import 'package:conest/src/app_locales.dart';
import 'package:conest/src/ui/calls_list.dart';
import 'package:conest/main.dart' show sniffImageMimeType, buildDeltaAttachment;
import 'package:conest/src/bitchat/direct.dart';
import 'package:conest/src/bitchat/desktop_links.dart';
import 'package:conest/src/bitchat/gateway.dart';
import 'package:conest/src/bitchat/geo_relays.g.dart';
import 'package:conest/src/bitchat/mesh.dart';
import 'package:conest/src/bitchat/packet.dart';
import 'package:conest/src/bitchat_carrier.dart';
import 'package:conest/src/bitchat_chats.dart';
import 'package:conest/src/build_info.dart';
import 'package:conest/src/beam_note_picker.dart';
import 'package:conest/src/ui/beam_note_screen.dart';
import 'package:conest/src/crash_catcher.dart';
import 'package:conest/src/problem_report.dart';
import 'package:conest/src/problem_report_sources.dart';
import 'package:conest/src/carrier.dart';
import 'package:conest/src/crypto_service.dart';
import 'package:conest/src/email/mail_socket.dart';
import 'package:conest/src/email_carrier.dart'
    show EmailCarrierState, defaultChatmailDomains;
import 'package:conest/src/ui/email_carrier_panel.dart';
import 'package:conest/src/ui/group_call_screen.dart';
import 'package:conest/src/ui/nostr_carrier_panel.dart';
import 'package:conest/src/account/account_model.dart';
import 'package:conest/src/chat_day_separator.dart';
import 'package:conest/src/cold_mode.dart';
import 'package:conest/src/ui/cold_mode_ui.dart';
import 'package:conest/src/energy_policy.dart';
import 'package:conest/src/sync/sync_prefs.dart';
import 'package:conest/src/ui/devices_panel.dart';
import 'package:conest/src/connection_map.dart';
import 'package:conest/src/debug_auto_run.dart';
import 'package:conest/src/transport_exchange_test.dart';
import 'package:conest/src/ui/connections_screen.dart';
import 'package:conest/src/ui/error_history_screen.dart';
import 'package:conest/src/ui/user_mode_screen.dart';
import 'package:conest/src/ui/link_cleaning.dart';
import 'package:conest/src/limits/network_limiter.dart';
import 'package:conest/src/limits/network_budgets.dart';
import 'package:conest/src/links/link_cleaner.dart';
import 'package:conest/src/links/link_preview.dart';
import 'package:conest/src/group_file_crypto.dart';
import 'package:conest/src/group_call/group_call_media.dart';
import 'package:conest/src/group_call/group_call_crypto.dart';
import 'package:conest/src/group_call/group_call_models.dart';
import 'support/fake_call_network.dart' show FakeCallMedia;
import 'package:conest/src/group_file_download.dart';
import 'package:conest/src/group_history_event.dart';
import 'package:conest/src/group_history_journal.dart';
import 'package:conest/src/group_membership_history.dart'
    show GroupMembershipImport, GroupMembershipRecord;
import 'support/legacy_group_membership_history.dart'
    show LegacyGroupMembershipHistory, legacyShapeCheck;
import 'package:conest/src/iroh_ffi_bridge.dart';
import 'package:conest/src/net/cable_links.dart';
import 'package:conest/src/net/link_interfaces.dart';
import 'package:conest/src/net/link_table.dart';
import 'support/strict_link_fakes.dart';
import 'package:conest/src/iroh_transport.dart';
import 'package:conest/src/lan_direct.dart';
import 'package:conest/src/local_relay_node.dart';
import 'package:conest/src/matrix_carrier.dart';
import 'package:conest/src/meshcore_carrier.dart';
import 'package:conest/src/meshtastic_carrier.dart';
import 'package:conest/src/meshtastic/radio.dart';
import 'package:conest/src/radio_chats.dart';
import 'package:conest/src/matrix_client.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/circumvention/lan_beacon_codec.dart';
import 'package:conest/src/attachment_safety.dart';
import 'package:conest/src/link/link_archive.dart';
import 'package:conest/src/ui/link_archive_screen.dart';
import 'package:conest/src/link/link_choice.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/delta_chats.dart';
import 'package:conest/src/email/delta_mail.dart';
import 'package:conest/src/email/carrier_mail.dart' show maxCarrierMailBytes;
import 'package:conest/src/email/delta_content.dart';
import 'package:conest/src/email/pgp.dart';
import 'package:conest/src/content_routing.dart';
import 'package:conest/src/transfer/block_sources.dart';
import 'package:conest/src/transfer/relay_blobs.dart';
import 'package:conest/src/transfer/own_device_sync_policy.dart';
import 'package:conest/src/automatic_downloads.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/network_history.dart';
import 'package:conest/src/native_attachment_crypto.dart';
import 'package:conest/src/vault_envelope.dart';
import 'package:conest/src/nostr/event.dart';
import 'package:conest/src/nostr/relay.dart';
import 'package:conest/src/nostr_carrier.dart';
import 'package:conest/src/nostr_direct.dart';
import 'package:conest/src/nostr/nip17.dart';
import 'package:conest/src/platform_bridge.dart';
import 'package:conest/src/ratchet.dart';
import 'package:conest/src/relay_client.dart'
    show
        RelayClient,
        RelayFetchBatch,
        RelayHealthInfo,
        RelayIdentityMismatchException;
import 'package:conest/src/relay_defaults.dart';
import 'package:conest/src/reticulum/rnode_interface.dart';
import 'package:conest/src/reticulum_carrier.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/storage_capacity.dart';
import 'package:conest/src/tor_carrier.dart';
import 'package:conest/src/transport.dart';
import 'package:conest/src/ui/app_mode_selector.dart';
import 'package:conest/src/ui/matrix_home_screen.dart';
import 'package:conest/src/update_service.dart';
import 'package:conest/src/voice_call_service.dart';
import 'package:conest/src/voice_call_sound_cues.dart';
import 'package:conest/src/voice_settings.dart';
import 'package:conest/src/notification_rules.dart';
import 'package:conest/src/ui/voice_settings_panel.dart';
import 'package:conest/src/group_file_manifest.dart';

import 'support/fake_homeserver.dart';
import 'support/fake_ble_mesh.dart';
import 'support/fake_desktop_ble.dart';
import 'support/fake_mail_server.dart';
import 'support/fake_matrix_native.dart';
import 'support/fake_meshcore.dart';
import 'support/fake_meshtastic.dart';
import 'support/fake_nostr_relay.dart';
import 'support/fake_ratchet_engine.dart';
import 'support/observing_ratchet_store.dart';
import 'support/fake_rns_bus.dart';
import 'support/fake_tor.dart';
import 'support/fake_xmpp_server.dart';
import 'support/fake_telegram_bots.dart';
import 'support/fake_discord.dart';
import 'package:conest/src/discord/discord_api.dart';
import 'package:conest/src/discord/discord_carrier.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'support/fake_td_engine.dart';
import 'package:conest/src/telegram/telegram_bot_api.dart';
import 'package:conest/src/telegram/telegram_carrier.dart';
import 'package:conest/src/connection_setup.dart';
import 'package:conest/src/ui/setup_routes.dart';
import 'package:conest/src/xmpp/xmpp_servers.dart' show XmppServerEntry;
import 'package:conest/src/xmpp/xmpp_carrier.dart';
import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:conest/src/xmpp/xmpp_xml.dart';
import 'package:conest/src/ui/discord_chats_screen.dart';
import 'package:conest/src/ui/discord_client_panel.dart';
import 'package:conest/src/ui/client_only_home.dart' show TelegramHomeScreen;
import 'package:conest/src/ui/telegram_chats_screen.dart';
import 'package:conest/src/ui/telegram_client_panel.dart';
import 'package:conest/src/ui/xmpp_carrier_panel.dart';
import 'package:conest/src/ui/xmpp_chats_screen.dart';
import 'package:conest/src/ui/network_chat_sources.dart';
import 'package:conest/src/conest_theme.dart';
import 'package:conest/src/ui/seal_avatar.dart';
import 'package:conest/src/matrix_media.dart';
import 'package:conest/src/attachment_block_worker.dart';
import 'package:conest/src/verified_cache_file.dart';
import 'package:conest/src/transfer/attachment_block_header.dart';
import 'package:conest/src/transfer/file_providers/email_cleanup.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart'
    show AccountSmtp, MailSubmission, ObjectImap;
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_session.dart';

part 'forward_broker_cases.dart';
part 'm45_local_session_cases.dart';
part 'conversation_cache_controller_cases.dart';
part 'conversation_delivery_controller_cases.dart';
part 'g9_nostr_receipt_cases.dart';
part 'g9_receipt_recovery_cases.dart';
part 'g9_nostr_timeout_cases.dart';

part 'delta_controller_content_tests.dart';
part 'l10n_controller_cases.dart';
part 'm33_link_replay_cases.dart';
part 'contact_scaling_cases.dart';
part 'courier_folder_cases.dart';
part 'large_history_benchmark_cases.dart';
part 'history_recovery_resume_cases.dart';
part 'xmpp_controller_cases.dart';
part 'telegram_controller_cases.dart';
part 'provider_controller_cases.dart';
part 'matrix_cache_controller_cases.dart';
part 'retained_email_cleanup_cases.dart';
part 'discord_controller_cases.dart';
part 'cable_links_controller_cases.dart';
part 'beam_note_controller_cases.dart';
part 'group_accounts_controller_cases.dart';
part 'messenger_controller_shard_01_cases.dart';
part 'messenger_controller_shard_02_cases.dart';
part 'messenger_controller_shard_03_cases.dart';
part 'messenger_controller_shard_04_cases.dart';
part 'm29_relay_files_cases.dart';
part 'relay_poll_controller_cases.dart';
part 'transfer_poll_controller_cases.dart';
part 'messenger_controller_shard_05_cases.dart';
part 'messenger_controller_shard_06_cases.dart';
part 'messenger_controller_shard_07_cases.dart';
part 'messenger_controller_shard_08_cases.dart';
part 'messenger_controller_shard_09_cases.dart';
part 'messenger_controller_shard_10_cases.dart';
part 'm33_transfer_integrity_cases.dart';
part 'direct_attachment_lifetime_cases.dart';
part 'attachment_checkpoint_controller_cases.dart';
part 'attachment_hedge_controller_cases.dart';
part 'messenger_controller_shard_11_cases.dart';
part 'messenger_controller_shard_12_cases.dart';
part 'messenger_controller_shard_13_cases.dart';
part 'messenger_controller_shard_14_cases.dart';
part 'messenger_controller_shard_15_cases.dart';
part 'messenger_controller_shard_16_cases.dart';
part 'messenger_controller_shard_17_cases.dart';
part 'lan_group_matrix_cases.dart';

final _unreachableXmppNetwork = XmppNetwork(
  connector: (host, port, {required tls, alpn}) =>
      Future.error(const SocketException('no XMPP in tests')),
  webSocketConnector: (url) =>
      Future.error(const SocketException('no XMPP in tests')),
  webSocketLookup: null,
);

final _unreachableDiscordNetwork = FakeDiscord().network;

final _unreachableTelegramNetwork = TelegramNetwork(
  botApi: (token) => FakeTelegramBots().network.botApi(token),
);

const _fakeRelayIdentityKey = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';

Future<String> _realPrivateLanHost() async {
  final interfaces = await NetworkInterface.list(
    includeLoopback: false,
    type: InternetAddressType.any,
  );
  for (final interface in interfaces) {
    for (final address in interface.addresses) {
      if (isValidLanDirectHost(address.address)) return address.address;
    }
  }
  throw StateError('No private or link-local interface is available.');
}

/// nightly.9 in-process LAN-direct channel that bypasses real HTTP — the
/// Flutter test binding intercepts every HttpClient request and returns
/// 400, which would defeat any real-network test. This double routes
/// envelopes by a synthetic "host:port" registry so the controller-side
/// integration (hint flow + cache + fast-path) can be exercised end-to-end.
class _InProcessLanDirectChannel
    implements LanDirectChannel, BinaryLanDirectChannel {
  _InProcessLanDirectChannel({required this.host});

  static final Map<String, _InProcessLanDirectChannel> _registry = {};
  static int _nextPort = 49000;

  final String host;
  int? _port;
  Future<void> Function(RelayEnvelope envelope)? _handler;
  Future<void> Function(LanAttachmentBlock block)? _blockHandler;

  /// Number of envelopes this channel has accepted. Tests assert > 0 to
  /// confirm the fast-path actually carried traffic.
  int acceptedEnvelopes = 0;

  /// File blocks this channel has taken (binary LAN).
  int acceptedBlocks = 0;

  /// nightly.12: per-test knob. When `simulatedReachable == false`, the
  /// `probeReachable` method returns false so the controller's
  /// probe-before-demote gate triggers an actual demotion. Default true
  /// (the peer is reachable; transient PUT failures shouldn't demote).
  bool simulatedReachable = true;

  /// nightly.12: queue of PUT calls that should fail (returns false)
  /// even when the destination channel is registered. Consumed FIFO. Use
  /// to simulate a single chunk hiccup without taking the channel down.
  int transientFailureCount = 0;

  /// Receiver-side cutoff used by restart/resume tests. Once this channel
  /// has accepted the configured number of envelopes, later PUTs fail until
  /// a replacement channel is started after the simulated restart.
  int? rejectAfterAcceptedEnvelopes;

  /// Optional test barrier for proving UI/controller operations don't await
  /// a slow LAN request. Complete it to release queued PUTs.
  Completer<void>? blockPutsUntil;
  Future<bool> Function()? blockPutOverride;
  Future<void> Function(LanAttachmentBlock block)? beforeBlockPut;

  @override
  int? get localPort => _port;

  @override
  bool get isRunning => _port != null;

  @override
  set onEnvelope(Future<void> Function(RelayEnvelope envelope) handler) {
    _handler = handler;
  }

  @override
  set onAttachmentBlock(
    Future<void> Function(LanAttachmentBlock block) handler,
  ) {
    _blockHandler = handler;
  }

  @override
  Future<int?> start() async {
    if (_port != null) return _port;
    _port = _nextPort++;
    _registry['$host:$_port'] = this;
    return _port;
  }

  @override
  Future<void> stop() async {
    if (_port != null) {
      _registry.remove('$host:$_port');
      _port = null;
    }
  }

  @override
  Future<bool> probeReachable({
    required String host,
    required int port,
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    final barrier = blockPutsUntil;
    if (barrier != null) await barrier.future;
    final target = _registry['$host:$port'];
    if (target == null) return false;
    return target.simulatedReachable;
  }

  @override
  Future<bool> putEnvelope({
    required String host,
    required int port,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final target = _registry['$host:$port'];
    if (target == null) return false;
    // nightly.12: transient-failure injection — consume one slot from the
    // queue without delivering. Lets the test exercise the controller's
    // probe-before-demote gate.
    if (transientFailureCount > 0) {
      transientFailureCount--;
      return false;
    }
    final cutoff = target.rejectAfterAcceptedEnvelopes;
    if (cutoff != null && target.acceptedEnvelopes >= cutoff) {
      return false;
    }
    final handler = target._handler;
    if (handler == null) return false;
    target.acceptedEnvelopes++;
    // Roundtrip through JSON so we exercise the same serialization the
    // real HttpLanDirectChannel would use.
    final roundTripped = RelayEnvelope.fromJson(
      jsonDecode(jsonEncode(envelope.toJson())) as Map<String, dynamic>,
    );
    await handler(roundTripped);
    return true;
  }

  @override
  Future<bool> putAttachmentBlock({
    required String host,
    required int port,
    required LanAttachmentBlock block,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final before = beforeBlockPut;
    if (before != null) await before(block);
    final override = blockPutOverride;
    if (override != null) return override();
    final target = _registry['$host:$port'];
    if (target == null) return false;
    if (transientFailureCount > 0) {
      transientFailureCount--;
      return false;
    }
    final cutoff = target.rejectAfterAcceptedEnvelopes;
    if (cutoff != null && target.acceptedEnvelopes >= cutoff) return false;
    final handler = target._blockHandler;
    if (handler == null) return false;
    target.acceptedEnvelopes++;
    target.acceptedBlocks++;
    await handler(
      LanAttachmentBlock(
        attachmentId: block.attachmentId,
        index: block.index,
        hash: Uint8List.fromList(block.hash),
        ciphertext: Uint8List.fromList(block.ciphertext),
      ),
    );
    return true;
  }
}

class _MemoryVaultStore extends VaultStore {
  _MemoryVaultStore()
    : this._(Directory.systemTemp.createTempSync('conest-controller-history-'));
  _MemoryVaultStore._(Directory directory)
    : super(
        vaultFileProvider: () async => File('${directory.path}/vault'),
        keyProvider: FileVaultKeyProvider(
          fileProvider: () async => File('${directory.path}/key'),
        ),
      ) {
    addTearDown(() async {
      await closeGroupHistory();
      // Background ratchet writes (for example a reset bundle) can still be
      // landing after the controllers are disposed; let them drain.
      for (var attempt = 0; await directory.exists(); attempt++) {
        try {
          await directory.delete(recursive: true);
        } on FileSystemException {
          if (attempt >= 20) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    });
  }
  VaultSnapshot _snapshot = VaultSnapshot.empty();
  int saveCount = 0;

  /// Saves fail while this is set.
  bool failSaves = false;

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) async {
    if (!current()) throw StateError('Stale decision');
    await save(snapshot);
  }

  @override
  Future<VaultSnapshot> load() async => _snapshot;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (failSaves) throw const FileSystemException('disk full');
    saveCount++;
    _snapshot = snapshot;
  }

  @override
  Future<void> clear() async {
    await super.clear();
    _snapshot = VaultSnapshot.empty();
  }
}

class _GroupCallVaultStore extends _MemoryVaultStore {
  Future<void> Function()? beforePeerWrite;
  int committedPeerWrites = 0;
  final watchedIdentities = <String, Completer<void>>{};
  int watchedWrites = 0;

  Completer<void> watchIdentity(String identity) =>
      watchedIdentities[identity] = Completer<void>();

  @override
  Future<RatchetStore> openRatchetStore() async =>
      ObservingRatchetStore(await super.openRatchetStore(), (state) {
        committedPeerWrites++;
        final completion = watchedIdentities[state.peerIdentityKey];
        if (completion != null) {
          watchedWrites++;
          if (!completion.isCompleted) completion.complete();
        }
      }, () async => await beforePeerWrite?.call());
}

class _DelayedVaultStore extends _MemoryVaultStore {
  Completer<void>? releaseWrite;
  Completer<void>? writeStarted;

  @override
  Future<void> save(VaultSnapshot snapshot) => _afterRelease(snapshot);

  @override
  Future<void> saveContactDecision(
    VaultSnapshot snapshot,
    bool Function() current,
  ) => _afterRelease(snapshot, current: current);

  Future<void> _afterRelease(
    VaultSnapshot snapshot, {
    bool Function()? current,
  }) async {
    final barrier = releaseWrite;
    if (barrier != null) {
      releaseWrite = null;
      writeStarted?.complete();
      await barrier.future;
    }
    if (current != null && !current()) throw StateError('Stale decision');
    await super.save(snapshot);
  }
}

class _FailingVaultStore extends _MemoryVaultStore {
  bool failNextSave = false;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (failNextSave) {
      failNextSave = false;
      throw const FileSystemException('simulated vault save failure');
    }
    await super.save(snapshot);
  }
}

// Exercise the production TCP multiplexer without occupying the app's port.
class _EphemeralLocalRelayNode extends LocalRelayNode {
  @override
  Future<void> start(int port) async {
    await super.start(0);
  }
}

class _FakeLocalRelayNode extends LocalRelayNode {
  int? _currentPort;
  bool _running = false;

  @override
  bool get isRunning => _running;

  @override
  int? get port => _currentPort;

  @override
  Future<void> start(int port) async {
    _running = true;
    _currentPort = port;
  }

  @override
  Future<void> stop() async {
    _running = false;
    _currentPort = null;
  }
}

/// A local relay node whose [busy] ports are held by another app.
class _BusyPortLocalRelayNode extends _FakeLocalRelayNode {
  _BusyPortLocalRelayNode(this.busy);
  final Set<int> busy;

  @override
  Future<void> start(int port) async {
    if (busy.contains(port)) {
      throw const SocketException('Address already in use');
    }
    await super.start(port);
  }
}

/// Simulates the Android symptom where a platform-side stop call hangs.
/// `resetIdentity` must time out and proceed instead of blocking the UI.
class _HangingLocalRelayNode extends LocalRelayNode {
  bool _running = true;

  @override
  bool get isRunning => _running;

  @override
  int? get port => 0;

  @override
  Future<void> start(int port) async {}

  @override
  Future<void> stop() async {
    // Never completes — mimics a wedged native call.
    await Completer<void>().future;
    _running = false;
  }
}

class _OwnerFakeRelayClient extends _FakeRelayClient {
  /// What the relay answers about every mailbox: matches, unclaimed, other.
  String vouch = 'unclaimed';
  Completer<void>? vouchGate;
  int asked = 0;

  @override
  Future<String?> mailboxVouch({
    required String host,
    required int port,
    required String recipientDeviceId,
    required String expectedSigningKeyBase64,
    Duration timeout = const Duration(seconds: 4),
    required String expectedIdentityPublicKeyBase64,
  }) async {
    asked++;
    final answer = vouch;
    if (vouchGate != null) await vouchGate!.future;
    return answer;
  }
}

class _LeasedRow {
  _LeasedRow(this.envelope);
  final RelayEnvelope envelope;
  String? leaseId;
  DateTime? leasedAt;
}

class _FakeRelayClient extends RelayClient {
  /// Blobs this relay holds, by name; [tamperBlobs] changes what is served.
  final Map<String, Uint8List> blobs = {};
  final Map<String, String> blobSecrets = {};
  final List<String> blobDeletes = [];
  final List<int> blobDeleteBatches = [];

  /// Hashes the relay reports busy (and skips) this many times they are asked.
  final Map<String, int> blobDeleteBusyTimes = {};
  final Set<String> blobSecretsSeen = {};
  Uint8List Function(Uint8List bytes)? tamperBlobs;
  int blobGets = 0;
  Future<void> Function()? afterBlobPut;

  /// While true no blob can be read (the receiver is not there yet).
  bool holdBlobGets = false;

  /// Holds blob responses until a test has observed the advertised source.
  Future<void>? blobReadGate;

  @override
  Future<String> register({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String expectedIdentityPublicKeyBase64,
    required List<int> accountSecret,
    String? invite,
    String? password,
    bool Function()? stillAllowed,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (stillAllowed?.call() == false) {
      throw StateError('Relay registration cancelled.');
    }
    return 'v1.fake.7.1000000.${DateTime.now().millisecondsSinceEpoch + 3600000}.mac';
  }

  int? blobExpiryMs;

  @override
  Future<bool> putBlob({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String hash,
    required Uint8List bytes,
    required String secret,
    void Function(int)? onExpiry,
    Duration ttl = const Duration(hours: 24),
    Duration timeout = const Duration(seconds: 10),
    String? expectedIdentityPublicKeyBase64,
    String? ownerToken,
    bool Function()? stillAllowed,
  }) async {
    if (stillAllowed?.call() == false) {
      throw StateError('Relay transfer cancelled.');
    }
    if (blobHashOf(bytes) != hash) return false;
    blobs[hash] = bytes;
    blobSecretsSeen.add(secret);
    // As on a real relay, a blob held already keeps its secret.
    blobSecrets.putIfAbsent(hash, () => secret);
    await afterBlobPut?.call();
    final expiry = blobExpiryMs;
    if (expiry != null) onExpiry?.call(expiry);
    return true;
  }

  @override
  Future<Set<String>> deleteBlobs({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required List<String> hashes,
    Duration timeout = const Duration(seconds: 6),
    String? expectedIdentityPublicKeyBase64,
    String? ownerToken,
    bool Function()? stillAllowed,
  }) async {
    if (stillAllowed?.call() == false) {
      throw StateError('Relay transfer cancelled.');
    }
    blobDeleteBatches.add(hashes.length);
    final busy = <String>{};
    for (final hash in hashes) {
      final times = blobDeleteBusyTimes[hash] ?? 0;
      if (times > 0) {
        blobDeleteBusyTimes[hash] = times - 1;
        busy.add(hash);
        continue;
      }
      blobDeletes.add(hash);
      blobSecrets.remove(hash);
      blobs.remove(hash);
    }
    return busy;
  }

  @override
  Future<Uint8List> getBlob({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String hash,
    required int size,
    required String secret,
    Duration timeout = const Duration(seconds: 10),
    String? expectedIdentityPublicKeyBase64,
    Future<void>? cancelled,
    bool Function()? stillAllowed,
  }) async {
    if (stillAllowed?.call() == false) {
      throw StateError('Relay transfer cancelled.');
    }
    blobGets++;
    final gate = blobReadGate;
    if (gate != null) await gate;
    if (holdBlobGets) throw StateError('no blob');
    final bytes = blobs[hash];
    // A wrong secret looks like no blob, as on a real relay.
    if (bytes == null || bytes.length != size || blobSecrets[hash] != secret) {
      throw StateError('no blob');
    }
    final tamper = tamperBlobs;
    return tamper == null ? bytes : tamper(Uint8List.fromList(bytes));
  }

  @override
  Future<Set<String>> hasBlobs({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required List<String> hashes,
    required String secret,
    Duration timeout = const Duration(seconds: 6),
    String? expectedIdentityPublicKeyBase64,
    bool Function()? stillAllowed,
  }) async {
    if (stillAllowed?.call() == false) {
      throw StateError('Relay transfer cancelled.');
    }
    return hashes.where((hash) => blobSecrets[hash] == secret).toSet();
  }

  _FakeRelayClient({
    Set<String>? failingHosts,
    Set<String>? storeFailingHosts,
    Set<String>? allowedHosts,
    Set<String>? storeAllowedHosts,
    Map<String, String>? relayInstanceIds,
    bool Function(
      String host,
      int port,
      PeerRouteProtocol protocol,
      String recipientDeviceId,
      RelayEnvelope envelope,
    )?
    shouldBlackholeStore,
    this.shouldFailStore,
  }) : _healthFailingHosts = failingHosts ?? <String>{},
       _storeFailingHosts = storeFailingHosts ?? failingHosts ?? <String>{},
       _allowedHosts = allowedHosts,
       _storeAllowedHosts = storeAllowedHosts ?? allowedHosts,
       _relayInstanceIds = relayInstanceIds ?? const <String, String>{},
       _shouldBlackholeStore = shouldBlackholeStore;

  final Set<String> _healthFailingHosts;
  final Set<String> _storeFailingHosts;
  final Set<String>? _allowedHosts;
  final Set<String>? _storeAllowedHosts;
  final Map<String, String> _relayInstanceIds;
  final bool Function(
    String host,
    int port,
    PeerRouteProtocol protocol,
    String recipientDeviceId,
    RelayEnvelope envelope,
  )?
  _shouldBlackholeStore;
  // nightly.12: mutable so tests can toggle store-failure mid-run
  // (e.g. "Bob is offline, then comes back online" scenarios).
  bool Function(
    String host,
    int port,
    PeerRouteProtocol protocol,
    String recipientDeviceId,
    RelayEnvelope envelope,
  )?
  shouldFailStore;

  /// How long a store takes before it answers (a route that is slow to
  /// fail).
  Duration Function(RelayEnvelope envelope)? storeDelayFor;
  Future<void>? Function(RelayEnvelope envelope)? storeGateFor;
  void Function()? onEnqueued;
  final List<String> storeAttempts = <String>[];

  /// Strict addressing for LAN hosts (private and link-local IPv4): a store
  /// to a `host:port` that is not listed is refused (nobody is there), and
  /// a store to a listed one reaches only the device that owns it. What a
  /// store reaches nobody else: an address that belongs to someone else
  /// (a forger, a proxy) takes the envelope and keeps it. Null: as before,
  /// where every host delivers to whoever the envelope is for.
  Map<String, String>? reachableAddresses;

  /// What a proxy does with an envelope it took: hands it to [recipientId].
  void deliverDirectly(String recipientId, RelayEnvelope envelope) {
    _queues.putIfAbsent(recipientId, () => <RelayEnvelope>[]).add(envelope);
  }

  static bool _isLanHost(String host) =>
      RegExp(
        r'^(10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2\d|3[01])\.)',
      ).hasMatch(host);

  /// An error to throw for stores to [host] (a network's own error).
  Object? Function(String host)? storeErrorFor;
  final List<String> fetchAttempts = <String>[];

  /// Hosts asked with a wait (long polls).
  final List<String> waitingFetchHosts = <String>[];
  final List<String> inspectHealthAttempts = <String>[];
  final List<RelayEnvelope> storedEnvelopes = <RelayEnvelope>[];
  final Map<String, List<RelayEnvelope>> _queues =
      <String, List<RelayEnvelope>>{};

  @override
  Future<RelayFetchBatch> fetchLeasedEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    Duration leaseFor = const Duration(seconds: 60),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    leasedFetches.add((timeout, leaseFor));
    if (strictLeases) {
      return _strictLeasedBatch(recipientDeviceId, limit);
    }
    // As the real client: a reply slower than the limit is not waited for.
    if (fetchDelay > waitFor + timeout) {
      await Future<void>.delayed(waitFor + timeout);
      throw TimeoutException('Fetch timed out.', timeout);
    }
    if (fetchDelay > Duration.zero) await Future<void>.delayed(fetchDelay);
    return _plainLeasedBatch(
      host,
      port,
      protocol,
      recipientDeviceId,
      limit,
      timeout,
      waitFor,
      expectedIdentityPublicKeyBase64,
    );
  }

  /// Each leased fetch's (timeout, lease) as asked for.
  final List<(Duration, Duration)> leasedFetches = [];

  /// How long a leased fetch takes (a slow link).
  Duration fetchDelay = Duration.zero;

  Future<RelayFetchBatch> _plainLeasedBatch(
    String host,
    int port,
    PeerRouteProtocol protocol,
    String recipientDeviceId,
    int limit,
    Duration timeout,
    Duration waitFor,
    String? expectedIdentityPublicKeyBase64,
  ) async => RelayFetchBatch(
    envelopes: await (() {
      if (waitFor > Duration.zero) waitingFetchHosts.add(host);
      return fetchEnvelopes(
        host: host,
        port: port,
        protocol: protocol,
        recipientDeviceId: recipientDeviceId,
        limit: limit,
        timeout: timeout,
        waitFor: waitFor,
        expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      );
    })(),
  );

  @override
  Future<void> acknowledgeLease({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required String leaseId,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    _rows[recipientDeviceId]?.removeWhere((row) => row.leaseId == leaseId);
  }

  /// Leases as the real relay keeps them: a fetch hands out the oldest rows
  /// not under a lease and marks them; they stay until acknowledged, and
  /// come back (oldest first) when the lease runs out unacknowledged.
  bool strictLeases = false;

  /// How long a lease holds (real time, short in tests).
  Duration leaseLength = const Duration(seconds: 60);

  /// Every batch handed out under a lease, with its envelopes.
  final List<List<RelayEnvelope>> leasedBatches = [];
  final Map<String, List<_LeasedRow>> _rows = {};
  int _leaseSerial = 0;

  Future<RelayFetchBatch> _strictLeasedBatch(
    String recipientDeviceId,
    int limit,
  ) async {
    final rows = _rows.putIfAbsent(recipientDeviceId, () => []);
    final queue = _queues[recipientDeviceId] ?? <RelayEnvelope>[];
    for (final envelope in queue.toList()) {
      rows.add(_LeasedRow(envelope));
    }
    queue.clear();
    final now = DateTime.now();
    final batch = <_LeasedRow>[];
    for (final row in rows) {
      if (row.leaseId != null && now.difference(row.leasedAt!) > leaseLength) {
        row.leaseId = null;
      }
      if (row.leaseId == null && batch.length < limit) batch.add(row);
    }
    final leaseId = 'lease-${_leaseSerial++}';
    for (final row in batch) {
      row.leaseId = leaseId;
      row.leasedAt = now;
    }
    final envelopes = [for (final row in batch) row.envelope];
    leasedBatches.add(envelopes);
    return RelayFetchBatch(envelopes: envelopes, leaseId: leaseId);
  }

  // ---- nightly.9 aggressive simulator knobs ----
  //
  // These are additive — every existing knob keeps working. Tests opt in
  // by populating these fields; an empty / zero default is a no-op.

  /// Scriptable route-availability timeline. Each entry is evaluated by
  /// finding the latest entry whose [at] has elapsed since the first
  /// `storeEnvelope` call; the current state is its `(lanUp, relayUp)`.
  /// A store against a route whose kind is currently "down" throws.
  /// Default empty = both routes always up.
  final List<({Duration at, bool lanUp, bool relayUp})> routeTimeline =
      <({Duration at, bool lanUp, bool relayUp})>[];

  /// Per-envelope latency injection. Both bounds inclusive. Default zero
  /// = instant. Helps test pipelining + window behaviour under jitter.
  Duration latencyMin = Duration.zero;
  Duration latencyMax = Duration.zero;

  /// If a key matches an attachmentId, after that many chunk envelopes
  /// have flowed for the attachment the NEXT chunk store throws. Cleared
  /// after firing once so the failure is a singular blip, not permanent.
  final Map<String, int> midTransferInterruptionAt = <String, int>{};

  /// Counter of chunk envelopes per attachmentId that have flowed
  /// successfully through storeEnvelope. Used by
  /// [midTransferInterruptionAt] to decide when to fire.
  final Map<String, int> _chunkFlowCount = <String, int>{};

  /// Returns true if the host:protocol pair is currently a "LAN" route.
  /// Default heuristic: hosts that look like RFC1918 IPs OR 127.0.0.1
  /// are LAN; everything else is treated as relay.
  bool Function(String host, PeerRouteProtocol protocol) routeClassifier =
      _defaultRouteClassifier;

  static bool _defaultRouteClassifier(String host, PeerRouteProtocol protocol) {
    if (host == '127.0.0.1' ||
        host.startsWith('192.168.') ||
        host.startsWith('10.') ||
        RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(host)) {
      return true;
    }
    return false;
  }

  /// Lazy stopwatch started on the first `storeEnvelope` call so timeline
  /// entries are relative to test start, not wall clock.
  final Stopwatch _simClock = Stopwatch();
  final Random _simRandom = Random(0xC0DE);

  ({bool lanUp, bool relayUp}) _currentRouteState() {
    if (routeTimeline.isEmpty) return (lanUp: true, relayUp: true);
    var current = (lanUp: true, relayUp: true);
    final elapsed = _simClock.elapsed;
    for (final entry in routeTimeline) {
      if (entry.at <= elapsed) {
        current = (lanUp: entry.lanUp, relayUp: entry.relayUp);
      }
    }
    return current;
  }

  Future<void> _maybeApplyLatency() async {
    if (latencyMax <= Duration.zero) return;
    final spanMicros = latencyMax.inMicroseconds - latencyMin.inMicroseconds;
    final jitter = spanMicros > 0
        ? latencyMin.inMicroseconds + _simRandom.nextInt(spanMicros)
        : latencyMin.inMicroseconds;
    await Future<void>.delayed(Duration(microseconds: jitter.toInt()));
  }

  /// True if the store should fail because the requested route's kind is
  /// currently scripted as "down" in [routeTimeline].
  bool _shouldFailDueToRouteTimeline(String host, PeerRouteProtocol protocol) {
    if (routeTimeline.isEmpty) return false;
    final state = _currentRouteState();
    final isLan = routeClassifier(host, protocol);
    return isLan ? !state.lanUp : !state.relayUp;
  }

  /// True if [midTransferInterruptionAt] is armed for the envelope's
  /// attachment AND the per-attachment chunk counter has reached the
  /// threshold. Consumes the trigger so it fires exactly once.
  bool _shouldFireInterruption(RelayEnvelope envelope) {
    if (envelope.kind != 'attachment_chunk') return false;
    // The chunk envelope's payload is encrypted, so we can't read the
    // attachmentId without the crypto layer. Instead we key on the
    // message-id prefix the controller uses, which lives in cleartext
    // header fields, OR allow tests to pass the parent attachmentId via
    // a special "*" wildcard meaning "any attachment_chunk".
    final wildcard = midTransferInterruptionAt['*'];
    if (wildcard == null) return false;
    final count = _chunkFlowCount['*'] ?? 0;
    if (count + 1 >= wildcard) {
      midTransferInterruptionAt.remove('*');
      return true;
    }
    _chunkFlowCount['*'] = count + 1;
    return false;
  }

  String _key(String host, int port, PeerRouteProtocol protocol) =>
      '${protocol.name}://$host:$port';
  bool _isRouteAllowed(
    Set<String>? values,
    String host,
    int port,
    PeerRouteProtocol protocol,
  ) {
    if (values == null || values.isEmpty) {
      return true;
    }
    return _containsRoute(values, host, port, protocol);
  }

  bool _containsRoute(
    Set<String> values,
    String host,
    int port,
    PeerRouteProtocol protocol,
  ) {
    return values.contains(_key(host, port, protocol)) ||
        values.contains('$host:$port');
  }

  String _relayIdFor(String host, int port, PeerRouteProtocol protocol) {
    return _relayInstanceIds[_key(host, port, protocol)] ??
        _relayInstanceIds['$host:$port'] ??
        'fake-relay-$host:$port';
  }

  @override
  Future<bool> storeEnvelope({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    // nightly.9 simulator: start the lazy clock + apply optional latency
    // jitter + route-timeline gating before any of the static checks fire.
    if (!_simClock.isRunning) _simClock.start();
    await _maybeApplyLatency();
    if (storeGateFor?.call(envelope) case final gate?) await gate;
    if (storeDelayFor?.call(envelope) case final delay?
        when delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
    if (_shouldFailDueToRouteTimeline(host, protocol)) {
      throw StateError(
        'Simulated outage (route timeline) for ${_key(host, port, protocol)}',
      );
    }
    if (_shouldFireInterruption(envelope)) {
      throw StateError(
        'Simulated mid-transfer interruption at ${_key(host, port, protocol)}',
      );
    }
    final key = _key(host, port, protocol);
    storeAttempts.add('$host:$port');
    final addressed = reachableAddresses;
    if (addressed != null && _isLanHost(host)) {
      final owner = addressed['$host:$port'];
      if (owner == null) {
        throw StateError('Nobody answers at $host:$port');
      }
      if (owner != recipientDeviceId) {
        // Taken by someone else: kept there, never delivered.
        storedEnvelopes.add(envelope);
        return true;
      }
    }
    if (!_isRouteAllowed(_storeAllowedHosts, host, port, protocol)) {
      throw StateError('Route unavailable for $key');
    }
    if (storeErrorFor?.call(host) case final error?) throw error;
    if (_containsRoute(_storeFailingHosts, host, port, protocol)) {
      throw StateError('Route unavailable for $key');
    }
    if (shouldFailStore?.call(
          host,
          port,
          protocol,
          recipientDeviceId,
          envelope,
        ) ??
        false) {
      throw StateError('Route unavailable for $key');
    }
    if (_shouldBlackholeStore?.call(
          host,
          port,
          protocol,
          recipientDeviceId,
          envelope,
        ) ??
        false) {
      storedEnvelopes.add(envelope);
      return true;
    }
    storedEnvelopes.add(envelope);
    final queue = _queues.putIfAbsent(
      recipientDeviceId,
      () => <RelayEnvelope>[],
    );
    if (envelope.kind == 'pairing_announcement') {
      queue.removeWhere(
        (candidate) =>
            candidate.kind == 'pairing_announcement' &&
            candidate.senderDeviceId == envelope.senderDeviceId,
      );
    }
    queue.add(envelope);
    onEnqueued?.call();
    return true;
  }

  @override
  Future<List<RelayEnvelope>> fetchEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    String? expectedIdentityPublicKeyBase64,
  }) async {
    fetchAttempts.add('$host:$port');
    if (!_isRouteAllowed(_storeAllowedHosts, host, port, protocol)) {
      throw StateError('Route unavailable for ${_key(host, port, protocol)}');
    }
    final queue = _queues[recipientDeviceId] ?? <RelayEnvelope>[];
    final result = queue.take(limit).toList();
    queue.removeWhere(
      (envelope) =>
          envelope.kind != 'pairing_announcement' && result.contains(envelope),
    );
    return result;
  }

  @override
  Future<bool> health({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    return _isRouteAllowed(_allowedHosts, host, port, protocol) &&
        !_containsRoute(_healthFailingHosts, host, port, protocol);
  }

  @override
  Future<RelayHealthInfo> inspectHealth({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
    void Function(void Function())? stageHealth,
  }) async {
    inspectHealthAttempts.add('$host:$port');
    if (storeErrorFor?.call(host) case final error?) throw error;
    final ok = await health(
      host: host,
      port: port,
      protocol: protocol,
      timeout: timeout,
    );
    if (!ok) {
      throw StateError('Route unavailable for ${_key(host, port, protocol)}');
    }
    return RelayHealthInfo(
      ok: true,
      relayInstanceId: _relayIdFor(host, port, protocol),
      identityPublicKeyBase64:
          expectedIdentityPublicKeyBase64 ?? _fakeRelayIdentityKey,
      signatureVerified: true,
    );
  }
}

class _LeasedFakeRelayClient extends _FakeRelayClient {
  int acknowledgementCount = 0;
  Future<void> Function(String)? beforeDelivery;

  @override
  Future<RelayFetchBatch> fetchLeasedEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    Duration leaseFor = const Duration(seconds: 60),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    final envelopes = await fetchEnvelopes(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      limit: limit,
      timeout: timeout,
      waitFor: waitFor,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
    if (envelopes.isNotEmpty) await beforeDelivery?.call(recipientDeviceId);
    return RelayFetchBatch(
      envelopes: envelopes,
      leaseId: envelopes.isEmpty ? null : 'lease-0123456789abcdef',
    );
  }

  @override
  Future<void> acknowledgeLease({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required String leaseId,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    acknowledgementCount++;
  }
}

class _BlockingFetchRelayClient extends _FakeRelayClient {
  Completer<void>? _fetchEntered;
  Completer<void>? _releaseFetch;

  Future<void> blockNextFetch() {
    _fetchEntered = Completer<void>();
    _releaseFetch = Completer<void>();
    return _fetchEntered!.future;
  }

  void releaseBlockedFetch() {
    final release = _releaseFetch;
    if (release != null && !release.isCompleted) release.complete();
  }

  @override
  Future<List<RelayEnvelope>> fetchEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    String? expectedIdentityPublicKeyBase64,
  }) async {
    final entered = _fetchEntered;
    final release = _releaseFetch;
    if (entered != null && release != null && !entered.isCompleted) {
      entered.complete();
      await release.future;
      _fetchEntered = null;
      _releaseFetch = null;
    }
    return super.fetchEnvelopes(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      limit: limit,
      timeout: timeout,
      waitFor: waitFor,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
  }
}

ConestBuildInfo _createBuildInfo() {
  return ConestBuildInfo(
    appName: 'Conest',
    packageName: 'dev.conest.conest',
    version: '0.1.0',
    buildNumber: '1',
    channel: UpdateChannel.nightly,
    isDebugBuild: true,
  );
}

UpdateService _createUpdateService() {
  return UpdateService(
    buildInfo: _createBuildInfo(),
    targetPlatform: UpdateTargetPlatform.unsupported,
    applicationSupportDirectoryProvider: () async => Directory.systemTemp,
    tempDirectoryProvider: () async => Directory.systemTemp,
    exitCallback: (_) {},
  );
}

class _HostScopedFakeRelayClient extends RelayClient {
  final Map<String, Map<String, List<RelayEnvelope>>> _queues =
      <String, Map<String, List<RelayEnvelope>>>{};

  String _key(String host, int port, PeerRouteProtocol protocol) =>
      '${protocol.name}://$host:$port';

  @override
  Future<RelayFetchBatch> fetchLeasedEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    Duration leaseFor = const Duration(seconds: 60),
    String? expectedIdentityPublicKeyBase64,
  }) async => RelayFetchBatch(
    envelopes: await fetchEnvelopes(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      limit: limit,
      timeout: timeout,
      waitFor: waitFor,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    ),
  );

  @override
  Future<void> acknowledgeLease({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required String leaseId,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {}

  @override
  Future<bool> storeEnvelope({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    final hostQueues = _queues.putIfAbsent(
      _key(host, port, protocol),
      () => <String, List<RelayEnvelope>>{},
    );
    final queue = hostQueues.putIfAbsent(
      recipientDeviceId,
      () => <RelayEnvelope>[],
    );
    if (envelope.kind == 'pairing_announcement') {
      queue.removeWhere(
        (candidate) =>
            candidate.kind == 'pairing_announcement' &&
            candidate.senderDeviceId == envelope.senderDeviceId,
      );
    }
    queue.add(envelope);
    return true;
  }

  @override
  Future<List<RelayEnvelope>> fetchEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    String? expectedIdentityPublicKeyBase64,
  }) async {
    final queue =
        _queues[_key(host, port, protocol)]?[recipientDeviceId] ??
        <RelayEnvelope>[];
    final result = queue.take(limit).toList();
    queue.removeWhere(
      (envelope) =>
          envelope.kind != 'pairing_announcement' && result.contains(envelope),
    );
    return result;
  }

  @override
  Future<bool> health({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    return _queues.containsKey(_key(host, port, protocol));
  }

  @override
  Future<RelayHealthInfo> inspectHealth({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
    void Function(void Function())? stageHealth,
  }) async {
    final ok = await health(
      host: host,
      port: port,
      protocol: protocol,
      timeout: timeout,
    );
    if (!ok) {
      throw StateError('Route unavailable for ${_key(host, port, protocol)}');
    }
    return RelayHealthInfo(
      ok: true,
      relayInstanceId: 'fake-relay-$host:$port',
      identityPublicKeyBase64:
          expectedIdentityPublicKeyBase64 ?? _fakeRelayIdentityKey,
      signatureVerified: true,
    );
  }
}

/// The widget-test binding replaces HttpClient with a mock that answers
/// 400; the Matrix tests need real loopback HTTP to their fake homeserver.
class _RealHttpOverrides extends HttpOverrides {}

MatrixHttp _realMatrixHttp() =>
    HttpOverrides.runWithHttpOverrides(IoMatrixHttp.new, _RealHttpOverrides());

/// A temp folder that is deleted when the current test ends (after the
/// test's own tear-downs, which are registered later and run first).
Directory _tempDirRemovedAfterTest(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  try {
    addTearDown(() async {
      try {
        if (dir.existsSync()) await dir.delete(recursive: true);
      } on FileSystemException {
        // A file still open on Windows: the OS cleans temp later.
      }
    });
  } on StateError {
    // Outside a test body (no tear-down to attach to): the OS cleans temp.
  }
  return dir;
}

Future<MessengerController> _createController({
  required RelayClient relayClient,
  required String displayName,
  List<String> lanAddresses = const <String>['192.168.1.20'],
  String? internetRelayHost = 'relay.example',
  DateTime Function()? nowProvider,
  Future<SignedRelayDefaults?> Function()? signedRelayDefaultsLoader,
  VaultStore? vaultStore,
  bool createIdentity = true,
  bool interactiveStartup = false,
  bool allowBeamNotes = false,
  bool enableLongPoll = false,
  LocalRelayNode? localRelayNode,
  Future<Directory> Function()? attachmentRootProvider,
  PlatformBridge? platformBridge,
  GroupCallMediaEngine? groupCallMedia,
  LanDirectChannel? lanDirectChannel,
  StorageCapacityProvider? storageCapacityProvider,
  Future<TransportRegistry?> Function(IdentityRecord identity)?
  transportRegistryFactory,
  String? debugBuildId,
  RatchetEngine? ratchetEngine,
  bool? matrixCarrierEnabled,
  MatrixNativeApi? matrixNativeApi,
  Future<List<String>> Function()? lanAddressProvider,
  NostrSocketConnector? nostrConnector,
  MailConnector? mailConnector,
  RnsConnector? reticulumConnector,
  MeshtasticConnector? meshtasticConnector,
  MeshCoreConnector? meshCoreConnector,
  BitchatConnector? bitchatConnector,
  TorApi? torApi,
  EnergyPolicy? energyPolicy,
  bool keepErrorHistory = false,
  XmppNetwork? xmppNetwork,
  TelegramNetwork? telegramNetwork,
  DiscordNetwork? discordNetwork,
  TelegramApiKeys? telegramApiKeys,
  TdEngine? Function()? tdEngineFactory,
  Future<Directory> Function()? telegramDirectory,
  Future<Directory> Function()? dataRoot,
  Future<Directory> Function()? legacyAttachmentRoot,
  CableLinkEnvironment? cableLinkEnvironment,
}) async {
  Directory? attachmentBase;
  final controller = MessengerController(
    keepErrorHistory: keepErrorHistory,
    allowBeamNotes: allowBeamNotes,
    // No real XMPP server is ever contacted from tests.
    xmppNetwork: xmppNetwork ?? _unreachableXmppNetwork,
    // No real Telegram is ever contacted from tests (an empty hub: every
    // token is refused).
    telegramNetwork: telegramNetwork ?? _unreachableTelegramNetwork,
    discordNetwork: discordNetwork ?? _unreachableDiscordNetwork,
    // The Telegram client is off unless a test gives it keys and an engine.
    telegramApiKeys: telegramApiKeys,
    tdEngineFactory: tdEngineFactory ?? () => null,
    telegramDirectory: telegramDirectory,
    dataRoot: dataRoot,
    legacyAttachmentRoot: legacyAttachmentRoot,
    energyPolicy: energyPolicy,
    torApi: torApi,
    bitchatConnector: bitchatConnector,
    meshCoreConnector: meshCoreConnector,
    meshtasticConnector: meshtasticConnector,
    nostrConnector: nostrConnector,
    mailConnector: mailConnector,
    reticulumConnector: reticulumConnector,
    vaultStore: vaultStore ?? _MemoryVaultStore(),
    relayClient: relayClient,
    localRelayNode: localRelayNode ?? _FakeLocalRelayNode(),
    lanAddressProvider: lanAddressProvider ?? () async => lanAddresses,
    nowProvider: nowProvider,
    signedRelayDefaultsLoader: signedRelayDefaultsLoader,
    enableLongPoll: enableLongPoll,
    enablePairingBeacon: false,
    cableLinkEnvironment: cableLinkEnvironment,
    platformBridge: platformBridge,
    groupCallMedia: groupCallMedia,
    voiceCallCuePlayer: const SilentVoiceCallCuePlayer(),
    lanDirectChannel: lanDirectChannel,
    transportRegistryFactory: transportRegistryFactory,
    debugBuildId: debugBuildId,
    ratchetEngine: ratchetEngine,
    matrixCarrierEnabled: matrixCarrierEnabled,
    matrixHttpFactory: _realMatrixHttp,
    // Only an explicit fake: a native library on the test machine must not
    // turn the HTTP carrier tests into native-client tests.
    matrixNativeApi: matrixNativeApi,
    loadNativeMatrixClient: false,
    storageCapacityProvider:
        storageCapacityProvider ??
        (_) async => const StorageCapacity(
          freeBytes: 100 * 1024 * 1024 * 1024,
          totalBytes: 120 * 1024 * 1024 * 1024,
        ),
    attachmentRootProvider:
        attachmentRootProvider ??
        (dataRoot != null
            ? null
            : () async {
                // Isolated per-test tmpdir so concurrent tests don't share an
                // attachment cache and so a passed `path_provider` isn't
                // required in the test runner. One per controller, removed
                // when the test ends (31,000 were left behind once and
                // filled /tmp).
                return attachmentBase ??= _tempDirRemovedAfterTest(
                  'conest_test_attachments_',
                );
              }),
  );
  await controller.initialize(
    requireUnlock: interactiveStartup,
    deferNetwork: interactiveStartup,
  );
  if (createIdentity) {
    await controller.createIdentity(
      displayName: displayName,
      internetRelayHost: internetRelayHost,
      internetRelayPort: defaultRelayPort,
      localRelayPort: defaultRelayPort,
    );
  }
  return controller;
}

ContactInvite _bobInvite() {
  return ContactInvite(
    version: 2,
    accountId: 'acc-bob',
    deviceId: 'dev-bob',
    displayName: 'Bob',
    bio: 'test peer',
    pairingNonce: 'bob-nonce',
    pairingEpochMs: 1760000000000,
    relayCapable: true,
    publicKeyBase64: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
    routeHints: const <PeerEndpoint>[
      PeerEndpoint(
        kind: PeerRouteKind.lan,
        host: '192.168.1.25',
        port: defaultRelayPort,
      ),
      PeerEndpoint(
        kind: PeerRouteKind.relay,
        host: 'relay.example',
        port: defaultRelayPort,
      ),
    ],
  );
}

Future<void> _pairControllers(
  MessengerController first,
  MessengerController second,
) async {
  await first.addContactFromInvite(
    alias: second.identity!.displayName,
    payload: (await second.buildInvite()).encodePayload(),
    codephrase: '',
  );
  if (!second.contacts.any(
    (contact) => contact.deviceId == first.identity!.deviceId,
  )) {
    final senderDeviceId = first.identity!.deviceId;
    var request = second.pendingContactRequests
        .where((entry) => entry.senderDeviceId == senderDeviceId)
        .firstOrNull;
    for (var attempt = 0; attempt < 50 && request == null; attempt++) {
      await second.pollNow();
      request = second.pendingContactRequests
          .where((entry) => entry.senderDeviceId == senderDeviceId)
          .firstOrNull;
      if (request == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
    expect(
      request,
      isNotNull,
      reason: 'Pairing request should arrive before the helper approves it.',
    );
    await second.approvePendingContactRequest(request!.id);
  }
  for (var attempt = 0; attempt < 50; attempt++) {
    await first.pollNow();
    final contact = first.contacts
        .where((contact) => contact.deviceId == second.identity!.deviceId)
        .firstOrNull;
    if (contact?.canSendOutbound == true) break;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(
    first.contacts
        .where((contact) => contact.deviceId == second.identity!.deviceId)
        .firstOrNull
        ?.canSendOutbound,
    isTrue,
    reason: 'contact approval response did not reach the requester',
  );
  expect(
    second.contacts.any(
      (contact) => contact.deviceId == first.identity!.deviceId,
    ),
    isTrue,
  );
}

Future<TransportRegistry?> _directNativeIrohRegistry(
  IdentityRecord identity,
) async {
  final privateKey = identity.signingPrivateKeyBase64;
  final endpointId = identity.irohEndpointId;
  final bridge = FfiNativeIrohBridge.tryCreate();
  if (privateKey == null || endpointId == null || bridge == null) {
    throw StateError('The native Iroh bridge is unavailable.');
  }
  return TransportRegistry(<TransportAdapter>[
    IrohTransportAdapter(
      bridge: bridge,
      secretKeySeed: Uint8List.fromList(base64Decode(privateKey)),
      relayEnabled: false,
      expectedEndpointId: endpointId,
    ),
  ]);
}

class _InProcessIrohNetwork {
  _InProcessIrohNetwork({this.relayed = false});
  final bool relayed;
  final bridges = <String, _InProcessIrohBridge>{};
  final envelopes = <RelayEnvelope>[];
  final groupFileHeaders = <GroupFileBinaryHeader>[];
  void Function(int bytes)? onGroupFileFrame;
  bool Function((String, String) path)? dropFirstGroupProbeForTesting;

  /// 1:1 file blocks carried (binary Iroh ranges).
  int attachmentRanges = 0;
  bool refuseDatagrams = false;
  int datagramsRefused = 0;

  /// Report the direction even when a test drops an accepted stream.
  Future<void> Function(
    (String, String) path,
    IrohAttachmentRangeFrame range,
    bool dropped,
  )?
  onAttachmentRange;
  void Function(IrohAttachmentRangeFrame range, bool allowRelay)?
      onAttachmentRangeAttempt;

  /// (sender, recipient) endpoint pairs that cannot reach each other.
  final blockedPairs = <(String, String)>{};
  final blockedEnvelopePairs = <(String, String)>{};
  final heldHelloPairs = <(String, String)>{};
  final heldHellos = <(String, RelayEnvelope)>[];
  Future<bool> Function(RelayEnvelope)? holdEnvelope;

  /// Pairs whose sends are accepted and lost (a firewall dropping what
  /// arrives while the other way works).
  final droppedPairs = <(String, String)>{};

  /// Every envelope send tried over this network, delivered or not.
  final sendAttempts = <String, int>{};

  /// The direct addresses an endpoint reports about itself (its status):
  /// per endpoint, else [directAddresses].
  final directAddressesOf = <String, List<String>>{};
  List<String> directAddresses = const [];

  /// The dial hints of every envelope send: (sender, recipient, hints).
  final hintsSent = <(String, String, List<String>)>[];

  /// Hints Rust would refuse (more than 8, or not a socket address with a
  /// numeric zone at most). One of those fails the whole send there.
  final refusedHints = <String>[];

  static final _rustSocketAddress = RegExp(
    r'^(\d{1,3}(\.\d{1,3}){3}|\[[0-9a-fA-F:.]+(%\d+)?\]):\d{1,5}$',
  );

  Future<TransportRegistry?> registry(IdentityRecord identity) async {
    final bridge = _InProcessIrohBridge(this, identity.irohEndpointId!);
    bridges[bridge.endpointId] = bridge;
    return TransportRegistry([
      IrohTransportAdapter(
        bridge: bridge,
        secretKeySeed: Uint8List.fromList(
          base64Decode(identity.signingPrivateKeyBase64!),
        ),
        relayEnabled: identity.connectivity.irohRelayEnabled,
        expectedEndpointId: identity.irohEndpointId,
      ),
    ]);
  }

  void inject(
    IdentityRecord recipient,
    String senderEndpoint,
    RelayEnvelope envelope,
  ) {
    bridges[recipient.irohEndpointId]!._inbound.add(
      IrohBridgeInbound(
        senderEndpointId: senderEndpoint,
        bytes: Uint8List.fromList(utf8.encode(jsonEncode(envelope.toJson()))),
        relayed: relayed,
      ),
    );
  }
}

class _InProcessIrohBridge implements NativeIrohDatagramBridge {
  _InProcessIrohBridge(this.network, this.endpointId);
  final _InProcessIrohNetwork network;
  final String endpointId;
  final _inbound = StreamController<IrohBridgeInbound>.broadcast();
  final _datagrams = StreamController<IrohBridgeDatagram>.broadcast();
  @override
  Stream<IrohBridgeDatagram> get datagrams => _datagrams.stream;
  @override
  Stream<IrohBridgeInbound> get inbound => _inbound.stream;
  @override
  Future<IrohBridgeStatus> start({
    required Uint8List secretKeySeed,
    required bool relayEnabled,
    required List<String> relayUrls,
  }) async => IrohBridgeStatus(
    endpointId: endpointId,
    directAddresses:
        network.directAddressesOf[endpointId] ?? network.directAddresses,
    relayEnabled: relayEnabled,
  );
  @override
  Future<IrohBridgeReceipt> sendDatagram({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
  }) async {
    final recipient = network.bridges[remoteEndpointId];
    if (recipient == null ||
        (network.relayed && !allowRelay) ||
        network.blockedPairs.contains((endpointId, remoteEndpointId))) {
      throw StateError('Peer unreachable');
    }
    if (network.refuseDatagrams) {
      network.datagramsRefused++;
      return IrohBridgeReceipt(
        endpointId: remoteEndpointId,
        relayed: network.relayed,
        accepted: false,
      );
    }
    if (!network.droppedPairs.contains((endpointId, remoteEndpointId))) {
      recipient._datagrams.add(
        IrohBridgeDatagram(
          senderEndpointId: endpointId,
          bytes: Uint8List.fromList(bytes),
          relayed: network.relayed,
        ),
      );
    }
    return IrohBridgeReceipt(
      endpointId: remoteEndpointId,
      relayed: network.relayed,
      accepted: true,
    );
  }

  @override
  Future<IrohBridgeReceipt> sendEnvelope({
    required String remoteEndpointId,
    required Uint8List bytes,
    required bool allowRelay,
    List<String> directAddresses = const [],
  }) async {
    final range = decodeIrohAttachmentRangeFrame(bytes);
    final directBlock = range != null && !isGroupFileBinary(range.bytes);
    if (directBlock) network.onAttachmentRangeAttempt?.call(range, allowRelay);
    network.sendAttempts[endpointId] =
        (network.sendAttempts[endpointId] ?? 0) + 1;
    network.hintsSent.add((
      endpointId,
      remoteEndpointId,
      List.of(directAddresses),
    ));
    // As strict as Rust: one hint it cannot read fails the whole send.
    if (directAddresses.length > 8) {
      network.refusedHints.add('more than eight hints');
      throw StateError('at most eight direct Iroh address hints');
    }
    for (final hint in directAddresses) {
      if (!_InProcessIrohNetwork._rustSocketAddress.hasMatch(hint)) {
        network.refusedHints.add(hint);
        throw StateError('parse direct Iroh address hint $hint');
      }
    }
    if (!network.bridges.containsKey(endpointId)) {
      throw StateError('Sender offline');
    }
    if (network.relayed && !allowRelay) throw StateError('Relay disabled');
    final recipient = network.bridges[remoteEndpointId];
    if (recipient == null) throw StateError('Peer offline');
    if (network.blockedPairs.contains((endpointId, remoteEndpointId))) {
      throw StateError('Peer unreachable');
    }
    if (network.blockedEnvelopePairs.contains((endpointId, remoteEndpointId))) {
      throw StateError('Envelope route unreachable');
    }
    final path = (endpointId, remoteEndpointId);
    final dropped = network.droppedPairs.contains(path) ||
        (range != null &&
            !directBlock &&
            network.dropFirstGroupProbeForTesting?.call(path) == true);
    if (directBlock) {
      if (!dropped) network.attachmentRanges++;
      final hook = network.onAttachmentRange;
      if (hook != null) await hook(path, range, dropped);
    }
    if (dropped) {
      return IrohBridgeReceipt(
        endpointId: remoteEndpointId,
        relayed: network.relayed,
        accepted: true,
      );
    }
    if (range != null && !directBlock) {
      network.groupFileHeaders.add(peekGroupFileBinary(range.bytes));
      network.onGroupFileFrame?.call(range.bytes.length);
    }
    if (range == null) {
      final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final envelope = RelayEnvelope.fromJson(
        decoded['conestForwarded'] == 1
            ? decoded['envelope'] as Map<String, dynamic>
            : decoded,
      );
      network.envelopes.add(envelope);
      if (network.holdEnvelope case final hold?) {
        if (await hold(envelope)) {
          return IrohBridgeReceipt(
            endpointId: remoteEndpointId,
            relayed: network.relayed,
            accepted: true,
          );
        }
      }
      if (envelope.kind == 'ratchet_hello' &&
          network.heldHelloPairs.contains((endpointId, remoteEndpointId))) {
        network.heldHellos.add((endpointId, envelope));
        return IrohBridgeReceipt(
          endpointId: remoteEndpointId,
          relayed: network.relayed,
          accepted: true,
        );
      }
    }
    recipient._inbound.add(
      IrohBridgeInbound(
        senderEndpointId: endpointId,
        bytes: bytes,
        relayed: network.relayed,
      ),
    );
    return IrohBridgeReceipt(
      endpointId: remoteEndpointId,
      relayed: network.relayed,
      accepted: true,
    );
  }

  @override
  Future<void> close() => _inbound.close();
}

class _MutablePower implements PowerStateSource {
  _MutablePower(this.state);
  PowerState state;
  @override
  Future<PowerState> read() async => state;
}

/// A mailbox carrier for tests: takes every envelope, delivers none.
class _KeepingAdapter implements TransportAdapter {
  _KeepingAdapter({
    this.kind = TransportKind.xmpp,
    this.path = TransportPathKind.storeForward,
  });

  final stored = <String>[];

  /// False: sends fail (the account is down).
  bool accepting = true;

  @override
  final TransportKind kind;
  final TransportPathKind path;

  @override
  TransportCapabilities get capabilities => const TransportCapabilities(
    requiresPeerOnline: false,
    supportsStoreForward: true,
    duplex: false,
    requiresUserAction: false,
    supportsAttachmentStreaming: false,
    reportsPath: false,
  );

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  @override
  Stream<RouteCandidate> get pathChanges => const Stream.empty();

  @override
  Stream<TransportInboundEnvelope> get inboundEnvelopes => const Stream.empty();

  @override
  Future<List<RouteCandidate>> discoverRoutes(TransportPeer peer) async => [
    RouteCandidate(
      transport: kind,
      path: path,
      routeId: '${kind.name}:${peer.deviceId}',
      label: 'Keeper',
      trust: TransportTrustState.verifiedContact,
    ),
  ];

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    if (!accepting) throw StateError('$kind is down');
    stored.add(envelope.id);
    return DeliveryReceipt(
      state: DeliveryReceiptState.acceptedByTransport,
      route: route,
      at: DateTime.now().toUtc(),
    );
  }

  @override
  Future<DeliveryReceipt> sendAttachmentRange({
    required TransportPeer peer,
    required RouteCandidate route,
    required AttachmentRange range,
  }) => throw UnimplementedError();

  @override
  Future<void> cancel(String operationId) async {}
}

Future<void> _waitForIroh(
  bool Function() ready, {
  String reason = 'Iroh delivery did not finish',
  Duration? timeout,
}) async {
  // Real native Iroh on a shared CI runner can take several seconds per
  // dial (seen twice timing out at 5 s); the in-memory bridge cannot.
  final native = Platform.environment['CONEST_RUN_IROH_GROUP_CERT'] == '1';
  final deadline = DateTime.now().add(
    timeout ?? Duration(seconds: native ? 20 : 5),
  );
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ready(), isTrue, reason: reason);
}

const _irohOnlyConnectivity = GlobalConnectivityPreferences(
  lanEnabled: false,
  transportPolicies: {TransportKind.iroh: TransportPolicy.automatic},
  autoDownloadPreset: AutoDownloadPreset.custom,
);

// Keep this all-cases entrypoint for existing targeted commands and plain
// `flutter test`. The accelerated full-suite runner invokes the same
// registrations through the independent shard entrypoints below.
void main() {
  registerMessengerControllerShard01();
  registerMessengerControllerShard02();
  registerMessengerControllerShard03();
  registerMessengerControllerShard04();
  registerMessengerControllerShard05();
  registerMessengerControllerShard06();
  registerMessengerControllerShard07();
  registerMessengerControllerShard08();
  registerMessengerControllerShard09();
  registerMessengerControllerShard10();
  registerMessengerControllerShard11();
  registerMessengerControllerShard12();
  registerMessengerControllerShard13();
  registerMessengerControllerShard14();
  registerMessengerControllerShard15();
  registerMessengerControllerShard16();
  registerMessengerControllerShard17();
}

class _HeldGroupCloseMedia extends FakeCallMedia {
  Completer<void>? closeGate;
  @override
  Future<void> close() async {
    await closeGate?.future;
    await super.close();
  }
}

/// Native call statistics, as a device would report them.
class _StatsVoiceBridge extends _VoiceRecordingBridge {
  @override
  Map<String, Object?>? get voiceCallStats => {'received': 150, 'lost': 2};
}

class _VoiceRecordingBridge extends _RecordingPlatformBridge {
  final foreground = <String>[];

  /// The device's audio cannot be opened (as a 24-bit microphone once).
  bool openFails = false;

  /// How often call audio was opened.
  int opens = 0;

  /// Captured frames, and the device stopping (an error on them).
  final frames = StreamController<Uint8List>.broadcast();
  @override
  Stream<Uint8List> get voiceCallAudioFrames => frames.stream;
  @override
  bool get supportsVoiceCallMedia => true;
  @override
  Future<void> prepareVoiceCallMedia() async {}
  @override
  Future<bool> openVoiceCallMedia({
    required String peerDeviceId,
    required bool outgoing,
  }) async {
    if (openFails) {
      throw StateError('Unsupported microphone sample format: I24');
    }
    opens++;
    return true;
  }

  @override
  Future<void> closeVoiceCallMedia() async {}

  /// Every mute the call audio was told, in order.
  final mutes = <bool>[];
  @override
  Future<void> setVoiceCallMuted(bool muted) async => mutes.add(muted);
  @override
  Future<void> setVoiceCallNoiseSuppression(bool enabled) async {}
  @override
  Future<void> updateAndroidVoiceCallForeground({
    required bool runtimeEnabled,
    required bool callsEnabled,
    required String? peerName,
    required String callState,
    required bool incoming,
  }) async {
    foreground.add(callState);
  }
}

/// Stands in for Android: background receiving and the battery exemption.
class _AndroidBridge extends _RecordingPlatformBridge {
  bool? exempt = false;
  int exemptionRequests = 0;
  final runtime = <bool>[];

  @override
  bool get runsOnAndroid => true;
  @override
  Future<bool?> batteryOptimizationExempt() async => exempt;
  @override
  Future<bool> requestBatteryOptimizationExemption() async {
    exemptionRequests++;
    return true;
  }

  @override
  Future<void> setAndroidBackgroundRuntimeEnabled(
    bool enabled, {
    bool callsEnabled = false,
    bool persist = true,
  }) async {
    if (persist) runtime.add(enabled);
  }
}

class _RecordingPlatformBridge extends PlatformBridge {
  final List<String> dismissed = <String>[];
  final List<VoiceSettings> appliedVoice = <VoiceSettings>[];

  @override
  void applyVoiceSettings(VoiceSettings settings) {
    appliedVoice.add(settings);
    super.applyVoiceSettings(settings);
  }

  final List<_ShowCall> shown = <_ShowCall>[];
  final List<Uri> opened = <Uri>[];

  @override
  Future<void> openExternalUrl(Uri url) async => opened.add(url);

  @override
  Future<void> dismissMessageNotification({
    required String conversationId,
  }) async {
    dismissed.add(conversationId);
  }

  @override
  Future<void> showMessageNotification({
    required String title,
    required String body,
    required String conversationId,
    String? senderName,
    String? selfName,
    List<({String sender, String body, int timestampMs})> recentMessages =
        const [],
    String? replyLabel,
    String? markReadLabel,
    String? throughMessageId,
    bool silent = false,
    bool group = false,
  }) async {
    shown.add(
      _ShowCall(
        silent: silent,
        group: group,
        title: title,
        body: body,
        conversationId: conversationId,
        senderName: senderName,
        selfName: selfName,
        recentMessages: List.of(recentMessages),
        replyLabel: replyLabel,
        markReadLabel: markReadLabel,
        throughMessageId: throughMessageId,
      ),
    );
  }

  /// How often Conest said its notification actions were handled.
  int actionsDone = 0;

  @override
  Future<void> notificationActionsDone() async => actionsDone++;

  /// Notification actions, as Android would send them.
  final StreamController<NotificationAction> actions =
      StreamController<NotificationAction>.broadcast();

  /// Actions taken before Conest ran, handed over once.
  List<NotificationAction> pendingActions = [];

  @override
  Stream<NotificationAction> get notificationActions => actions.stream;

  @override
  Future<List<NotificationAction>> takePendingNotificationActions() async {
    final taken = pendingActions;
    pendingActions = [];
    return taken;
  }
}

class _ShowCall {
  _ShowCall({
    required this.title,
    required this.body,
    required this.conversationId,
    required this.senderName,
    required this.selfName,
    required this.recentMessages,
    this.replyLabel,
    this.markReadLabel,
    this.throughMessageId,
    this.silent = false,
    this.group = false,
  });
  final bool silent;
  final bool group;
  final String title;
  final String body;
  final String conversationId;
  final String? senderName;
  final String? selfName;
  final List<({String sender, String body, int timestampMs})> recentMessages;
  final String? replyLabel;
  final String? markReadLabel;
  final String? throughMessageId;
}

/// An in-memory carrier network: each joined controller gets a Nostr
/// carrier whose frames go to whichever controller owns the address.
class _FakeCarrierNetwork {
  final Map<String, CarrierTransportAdapter> _byAddress = {};
  final List<(String, String, Uint8List)> frames = [];

  /// Frames from these sender identities are kept in [held], not delivered.
  final Set<String> holdFrom = {};
  final List<(String, String, Uint8List)> held = [];

  Future<void> join(
    MessengerController controller,
    String address, {
    TransportKind kind = TransportKind.nostr,
  }) async {
    final carrier = CarrierTransportAdapter(
      kind: kind,
      sealer: controller.carrierSealer,
      framing: switch (kind) {
        TransportKind.deltaChat => CarrierFraming.email,
        TransportKind.matrix => CarrierFraming.matrix,
        _ => CarrierFraming.nostr,
      },
    )..attach(_FakeCarrierChannel(this, address));
    _byAddress[address] = carrier;
    await controller.registerCarrierTransport(carrier);
  }

  void deliver(String fromIdentity, String to, Uint8List frame) {
    frames.add((fromIdentity, to, frame));
    if (holdFrom.contains(fromIdentity)) {
      held.add((fromIdentity, to, frame));
      return;
    }
    _byAddress[to]?.receiveFrame(fromIdentity, frame);
  }
}

class _FakeCarrierChannel implements CarrierChannel {
  _FakeCarrierChannel(this._network, this.localAddress);

  final _FakeCarrierNetwork _network;

  @override
  final String localAddress;

  @override
  String get routeLabel => 'fake relays';

  @override
  Future<void> sendFrame(String address, Uint8List frame) async =>
      _network.deliver(carrierSenderIdentity(localAddress), address, frame);
}

class _HeldCarrierStop implements ManagedCarrierChannel {
  _HeldCarrierStop([this.localAddress = 'npub-old']);
  final firstStop = Completer<void>();
  final stopEntered = Completer<void>();
  void Function()? onFirstStop;
  int stops = 0;
  @override
  final String localAddress;
  @override
  String get routeLabel => 'fake';
  @override
  void start() {}
  @override
  Future<void> stop() {
    stops++;
    if (stops == 1) {
      onFirstStop?.call();
      stopEntered.complete();
      return firstStop.future;
    }
    return Future.value();
  }
  @override
  Future<void> sendFrame(String address, Uint8List frame) async {}
}

/// A device's view of a shared fake relay network: it reaches only the
/// hosts in [reachable] (all of them while that is null).
class _GatedRelayClient extends RelayClient {
  _GatedRelayClient(this.shared);

  final _FakeRelayClient shared;
  Set<String>? reachable;

  void _check(String host) {
    if (reachable != null && !reachable!.contains(host)) {
      throw SocketException('$host is not reachable from here');
    }
  }

  @override
  Future<bool> storeEnvelope({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required RelayEnvelope envelope,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    _check(host);
    return shared.storeEnvelope(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      envelope: envelope,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
  }

  @override
  Future<List<RelayEnvelope>> fetchEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    String? expectedIdentityPublicKeyBase64,
  }) async {
    _check(host);
    return shared.fetchEnvelopes(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      limit: limit,
      timeout: timeout,
      waitFor: waitFor,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
  }

  @override
  Future<RelayFetchBatch> fetchLeasedEnvelopes({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    int limit = 64,
    Duration timeout = const Duration(seconds: 4),
    Duration waitFor = Duration.zero,
    Duration leaseFor = const Duration(seconds: 60),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    _check(host);
    return shared.fetchLeasedEnvelopes(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      limit: limit,
      timeout: timeout,
      waitFor: waitFor,
      leaseFor: leaseFor,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
  }

  @override
  Future<void> acknowledgeLease({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String recipientDeviceId,
    required String leaseId,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
  }) async {
    _check(host);
    return shared.acknowledgeLease(
      host: host,
      port: port,
      protocol: protocol,
      recipientDeviceId: recipientDeviceId,
      leaseId: leaseId,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
  }

  @override
  Future<RelayHealthInfo> inspectHealth({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
    void Function(void Function())? stageHealth,
  }) async {
    _check(host);
    return shared.inspectHealth(
      stageHealth: stageHealth,
      host: host,
      port: port,
      protocol: protocol,
      timeout: timeout,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
    );
  }
}

/// The bitchat app on an iPhone: its own identity on a plain mesh node.
class _FakeBitchatPhone {
  _FakeBitchatPhone._(this.direct);

  final BitchatDirect direct;
  late final BitchatNode _node;
  final List<BitchatMessageReceived> messages = [];
  final List<BitchatReceiptReceived> receipts = [];
  final List<BitchatPublicMessage> publics = [];

  /// Events a gateway passed down to everyone nearby.
  final List<NostrEvent> carried = [];

  static bool _same(List<int> a, List<int> b) =>
      a.length == b.length &&
      Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);

  static Future<_FakeBitchatPhone> start(
    FakeBleNeighbourhood area,
    String name,
  ) async {
    final phone = _FakeBitchatPhone._(
      await BitchatDirect.create(
        nickname: 'iphone',
        noiseSeed: List.filled(32, 9),
        signingSeed: List.filled(32, 19),
      ),
    );
    phone.direct.events.listen((event) {
      switch (event) {
        case BitchatMessageReceived():
          phone.messages.add(event);
        case BitchatReceiptReceived():
          phone.receipts.add(event);
        case BitchatPeerSeen():
      }
    });
    phone._node = BitchatNode(
      links: area.node(name),
      wantsRecipient: (id) => _same(id, phone.direct.peerId),
      onPrivate: (packet, _) {
        if (!_same(packet.recipientId!, phone.direct.peerId)) {
          return BitchatPrivate.notMine;
        }
        unawaited(phone.direct.handleNoise(packet).then(phone._sendAll));
        return BitchatPrivate.accepted;
      },
      onPacket: (packet) async {
        switch (packet.type) {
          case BitchatType.announce:
            await phone.direct.handleAnnounce(packet);
          case BitchatType.noiseHandshake:
            if (_same(packet.recipientId ?? const [], phone.direct.peerId)) {
              await phone._sendAll(await phone.direct.handleNoise(packet));
            }
          case BitchatType.message:
            final message = await phone.direct.readPublic(packet);
            if (message != null) phone.publics.add(message);
          case bitchatNostrCarrierType:
            final payload = packet.expandedPayload(maxBytes: 20000);
            final carrier = payload == null
                ? null
                : BitchatNostrCarrier.decode(payload);
            if (packet.recipientId == null &&
                carrier?.direction == BitchatCarrierDirection.fromGateway) {
              final event = carrier!.event();
              if (event != null) phone.carried.add(event);
            }
        }
        return true;
      },
    );
    await phone._sendAll([await phone.direct.announce()]);
    return phone;
  }

  Future<void> _sendAll(List<BitchatPacket> packets) async {
    for (final packet in packets) {
      await _node.send(packet);
    }
  }

  /// A message in the mesh chat (announcing first, as the app does).
  Future<void> say(String text) async {
    await _sendAll([await direct.announce()]);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await _sendAll([(await direct.publicMessages(text)).single]);
  }

  /// A message in the mesh chat, without announcing again.
  Future<void> shout(String text) async =>
      _sendAll(await direct.publicMessages(text));

  /// Hands [event] for [geohash] to the gateway [gatewayId], signed as
  /// bitchat signs such deposits.
  Future<void> deposit(
    String gatewayId,
    String geohash,
    NostrEvent event,
  ) async {
    final unsigned = BitchatPacket(
      type: bitchatNostrCarrierType,
      senderId: direct.peerId,
      recipientId: Uint8List.fromList([
        for (var i = 0; i < gatewayId.length; i += 2)
          int.parse(gatewayId.substring(i, i + 2), radix: 16),
      ]),
      timestamp: DateTime.now().millisecondsSinceEpoch,
      payload: BitchatNostrCarrier(
        direction: BitchatCarrierDirection.toGateway,
        geohash: geohash,
        eventJson: Uint8List.fromList(utf8.encode(jsonEncode(event))),
      ).encode(),
    );
    final signature = await Ed25519().sign(
      unsigned.bytesToSign(),
      keyPair: await Ed25519().newKeyPairFromSeed(List.filled(32, 19)),
    );
    await _sendAll([
      unsigned.copyWith(signature: Uint8List.fromList(signature.bytes)),
    ]);
  }

  /// A private message to [peerId].
  Future<void> write(String peerId, String text) async {
    final (packets, _) = await direct.sendText(peerId, text);
    await _sendAll(packets);
  }

  Future<void> stop() => _node.stop();
}

class _RecordingPreviewFetcher extends LinkPreviewFetcher {
  final asked = <String>[];

  @override
  Future<LinkPreview?> fetch(
    Uri url, {
    int maxImage = LinkPreviewFetcher.maxImageBytes,
    DateTime Function() now = DateTime.now,
  }) async {
    asked.add(url.toString());
    return LinkPreview(url: url, fetchedAt: now().toUtc(), title: 'Fetched');
  }
}

class _RoutePreviewFetcher extends LinkPreviewFetcher {
  final routes = <({int port, String user, String password})?>[];

  @override
  Future<LinkPreview?> fetch(
    Uri url, {
    int maxImage = LinkPreviewFetcher.maxImageBytes,
    DateTime Function() now = DateTime.now,
  }) async {
    routes.add(viaTor);
    return LinkPreview(url: url, fetchedAt: now().toUtc(), title: 'T');
  }
}

DeliveryState? onPhoneState(MessengerController phone, String groupId) => phone
    .messagesForGroup(groupId)
    .where((message) => message.body == 'from phone')
    .firstOrNull
    ?.state;

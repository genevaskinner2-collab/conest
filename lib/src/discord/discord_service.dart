import 'dart:async';

import 'package:flutter/foundation.dart';

import 'discord_account.dart';
import 'discord_api.dart';
import 'discord_directory.dart';
import 'discord_oauth.dart';
import 'discord_client.dart';

/// The OAuth directory is separate from the dormant personal chat model.
/// Only an injected offline directory can supply the chat model.
class DiscordService extends ChangeNotifier {
  DiscordService({
    required this.network,
    required this.readAccount,
    required this.writeAccount,
    this.log,
    this.canConnect,
    this.readSessions,
    this.writeSessions,
  });

  final DiscordNetwork network;
  final bool Function()? canConnect;
  final Map<String, Object?>? Function()? readSessions;
  final DiscordSessionWrite? writeSessions;
  late final accounts = DiscordAccounts(
    canConnect: () => !_disposed && !supported && canConnect?.call() == true,
    changed: notifyListeners,
    store:
        readSessions != null &&
            writeSessions != null &&
            !supported &&
            DiscordDirectory.features.sessions
        ? DiscordSessionStore(read: readSessions!, write: writeSessions!)
        : null,
  );

  DiscordAccount get oauth => accounts.current;

  // A fresh profile can enter a public application ID during onboarding.
  // Keep the dormant personal mode hidden until a separate OAuth sign-in.
  bool get standaloneSupported =>
      !_disposed &&
      (supported ||
          (canConnect != null &&
              DiscordDirectory.available &&
              (accounts.signedIn ||
                  accounts.saved.isNotEmpty ||
                  readAccount() == null)));
  Object? get standaloneIncarnation =>
      client ?? (accounts.signedIn ? oauth.selection : null);
  final Map<String, Object?>? Function() readAccount;
  final Future<void> Function(Map<String, Object?>? account) writeAccount;
  final void Function(String line)? log;

  DiscordClient? _client;
  DiscordClient? _opening;
  bool _disposed = false;
  bool _saving = false;
  Object _selection = Object();

  DiscordClient? get client => _client;
  bool get supported => network.offlineProfiles.isNotEmpty;

  /// A dialog is valid for just one profile selection and account state.
  bool Function() review(String id) {
    final selection = _selection;
    final account = readAccount();
    final profile = network.offlineProfiles[id];
    return () =>
        !_disposed &&
        !_saving &&
        profile != null &&
        profile == network.offlineProfiles[id] &&
        identical(selection, _selection) &&
        identical(account, readAccount());
  }

  /// Only an accepted profile from the in-memory preview directory.
  /// Unavailable and legacy accounts never expose an identifier.
  String? get savedPreviewId {
    if (!supported) return null;
    final account = readAccount();
    final id = account?['previewProfile'];
    if (account?['enabled'] != true ||
        account?['accepted'] != true ||
        account!.containsKey('token') ||
        id is! String ||
        !network.offlineProfiles.containsKey(id)) {
      return null;
    }
    return id;
  }

  bool get enabled => savedPreviewId != null;

  /// Only an explicit selection from the offline directory may open.
  /// Never reinterpret or overwrite a legacy account as a preview.
  Future<void> enable(String id, {required bool acceptedRisk}) async {
    if (!supported) {
      throw UnsupportedError('Discord personal-account access is unavailable.');
    }
    if (!acceptedRisk) throw StateError('Review the Discord risks first.');
    if (!isDiscordId(id) || !network.offlineProfiles.containsKey(id)) {
      throw ArgumentError('Unknown preview profile.');
    }
    if (_disposed || _saving || (readAccount() != null && !enabled)) {
      throw StateError('Discord account settings changed.');
    }
    await _open(id, save: true);
  }

  Future<void> start() async {
    if (_disposed || _saving || _opening != null || _client != null) return;
    final id = savedPreviewId;
    if (id == null) return;
    try {
      await _open(id, save: false);
    } catch (error) {
      log?.call('Discord preview failed (${error.runtimeType}).');
    }
  }

  Future<void> _open(String id, {required bool save}) async {
    retireProfile();
    final selection = _selection;
    final original = readAccount();
    final candidate = DiscordClient(
      api: network.offlineProfiles[id]!.open(),
      pollInterval: network.pollInterval + const Duration(seconds: 2),
      log: log,
    );
    _opening = candidate;
    bool current() => !_disposed && identical(_selection, selection);
    try {
      notifyListeners();
      if (!current()) return;
      await candidate.start(expectedProfile: id);
      if (!current() || !identical(readAccount(), original)) return;
      if (save) {
        _saving = true;
        try {
          await writeAccount({
            'enabled': true,
            'accepted': true,
            'previewProfile': id,
          });
        } finally {
          _saving = false;
        }
      }
      if (!current() || savedPreviewId != id) return;
      _opening = null;
      _client = candidate..addListener(notifyListeners);
      notifyListeners();
    } finally {
      if (identical(_opening, candidate)) {
        _opening = null;
        candidate.dispose();
      }
    }
  }

  /// Invalidate pending selections before loading a different vault.
  void retireProfile() {
    accounts.retire();
    _selection = Object();
    final opening = _opening;
    final client = _client;
    _client = null;
    _opening = null;
    opening?.dispose();
    client?.removeListener(notifyListeners);
    client?.dispose();
  }

  Future<void> stop() async {
    if (_disposed) return;
    final changed =
        _client != null ||
        _opening != null ||
        oauth.busy ||
        accounts.signedIn ||
        oauth.error != null;
    retireProfile();
    if (changed) notifyListeners();
  }

  Future<void> disable() async {
    if (_disposed || _saving) throw StateError('Discord settings changed.');
    retireProfile();
    _saving = true;
    try {
      notifyListeners();
      await writeAccount(null);
    } finally {
      _saving = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    retireProfile();
    accounts.dispose();
    super.dispose();
  }
}

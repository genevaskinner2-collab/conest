/// Automatic tests a debug build runs when started for them (Q6), so a
/// device can be tested from a shell over adb or ssh:
///
///   conest --debug-run=routes|messages|files|interactions|all|none
///          (or contacts: remove and add back every contact this device
///          added, and every member of the group it made; or burst: 20
///          messages to every chat and group half a second apart, and
///          1, 10 and 50 MB files; or calls: the device that makes the
///          group calls each contact for a minute, then the group; the
///          others answer and join; or serve: set up and pair once, then
///          run the phases the lab writes to PATH.cmd, see [LabPhase])
///          [--debug-name=NAME]            set up storage and an identity
///          [--debug-relay=HOST:PORT]      add a relay
///          [--debug-accept-invite=CODE]   add a contact (repeatable)
///          [--debug-approve]              approve contact requests
///          [--debug-isolated-order=normal|reverse] three-device LAN lab only
///          [--debug-power=SETTING]        balanced, eco, fast, cold or
///                                         automatic, chosen as a user would
///          [--debug-serve=SECONDS]        wait this long for the others
///          [--debug-group=TITLE]          then make a group of everyone
///          [--debug-no-reserve]           files even on a nearly full disk
///          [--debug-linger=SECONDS]       stay online after the tests (until
///                                         every contact says it is done)
///          [--debug-expect-contacts=N]    stop waiting once N contacts can
///                                         be written to
///          [--debug-expect-group=TITLE]   wait (at most the serve time) to be
///                                         in that lab group, made elsewhere
///          [--debug-carriers=nostr,tor,email,bitchat,reticulum]
///                                         switch these carriers on first
///          [--debug-reticulum=HOST:PORT]  the Reticulum node to use
///          [--debug-chatmail=DOMAIN]      the chatmail server for email
///          [--debug-email=MAIL,PASSWORD,IMAP_HOST,SMTP_HOST[,chatmail]]
///                                         use this mail account instead of
///                                         signing up (a lab device's own,
///                                         kept from an earlier run)
///          [--debug-existing-accounts-only] fresh three-device gate only,
///                                         no sign-up or inline credentials
///          [--debug-existing-carriers=…]   gate's carrier list (never send
///                                         legacy auto-registration args)
///          [--debug-existing-matrix]      use a staged Matrix login too
///          [--debug-link-new]             join another lab device's account
///          [--debug-link-from=LINK_TEXT]  link that new device into this one
///          [--debug-matrix=URL,USER,PASSWORD]  sign in to Matrix (lab
///                                         accounts on a lab homeserver)
///          [--debug-only-transport=KIND]  every other transport off (LAN
///                                         too), from before pairing: adds
///                                         contacts and talks over KIND
///          [--debug-idle=SECONDS]         then stay online, idle, this long
///                                         (to measure battery and data)
///          [--debug-nostr-route-diagnostics] bounded private route trace
///          [--debug-receipt-diagnostics] bounded private receipt trace
///                                         (off by default; debug builds only)
///          [--debug-report=PATH] [--debug-wait=20] [--debug-exit]
///   adb shell am start -n dev.conest.conest.debug/dev.conest.conest.MainActivity \
///       --es conestDebugArgs "--debug-run=all --debug-name=phone --debug-approve"
///
/// This device's invite is written next to the report (PATH.invite) as soon
/// as it has an identity, so a script can hand it to the other devices
/// while this one waits. Messages and files go to every contact and to
/// every group named lab-*, then everything is written down in one JSON
/// report (with the error history) at PATH, or next to the app's files.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show mapEquals, visibleForTesting;
import 'package:path/path.dart' as p;

import 'activity_counters.dart';
import 'content_routing.dart' show fileContentClass, transportCarries;
import 'debug_file_timings.dart';
import 'debug_frame_capture.dart';
import 'debug_lab_payload.dart';
import 'debug_startup_metrics.dart';
import 'email/carrier_mail.dart' show isPlausibleMailAddress;
import 'energy_budget_setting.dart';
import 'group_call/group_call_service.dart';
import 'group_file_download.dart';
import 'group_file_manifest.dart';
import 'matrix_client.dart' show requireSecureHomeserver;
import 'messenger_controller.dart';
import 'isolated_contact_markers.dart';
import 'isolated_lab_files.dart';
import 'isolated_lab_pairing.dart';
import 'isolated_lab_timing.dart';
import 'models.dart';
import 'nostr_carrier.dart';
import 'nostr/route_diagnostics.dart';
import 'receipt_diagnostics.dart';

class _DebugStepSuperseded {
  const _DebugStepSuperseded();
}

class DebugRunRequest {
  const DebugRunRequest({
    required this.what,
    this.reportPath,
    this.exitAfter = false,
    this.wait = const Duration(seconds: 20),
    this.name,
    this.relay,
    this.invites = const [],
    this.approve = false,
    this.isolatedOrder,
    this.serve = Duration.zero,
    this.group,
    this.noReserve = false,
    this.linger = Duration.zero,
    this.idle = Duration.zero,
    this.carriers = const [],
    this.reticulum,
    this.chatmail,
    this.email,
    this.matrix,
    this.existingAccountsOnly = false,
    this.existingMatrix = false,
    this.onlyTransport,
    this.expectContacts = 0,
    this.expectGroup,
    this.burstFileSizes = const [
      1024 * 1024,
      10 * 1024 * 1024,
      50 * 1024 * 1024,
    ],
    this.callLength = const Duration(minutes: 1),
    this.linkNew = false,
    this.power,
    this.linkFrom,
    this.deadline,
    this.nostrRouteDiagnostics = false,
    this.receiptDiagnostics = false,
  });

  /// The most a run may take: when it has not finished by then, the report
  /// is written with what it has (marked `deadlineReached`), so the lab
  /// never waits for a device that hangs. Directional isolated runs retain
  /// the timeout even if the operation finishes later.
  final Duration? deadline;

  final bool nostrRouteDiagnostics;
  final bool receiptDiagnostics;
  final IsolatedLabOrder? isolatedOrder;

  bool get _isolatedLanRequest =>
      const {
        'routes',
        'messages',
        'files',
        'contacts',
        'interactions',
        'burst',
      }.contains(what) &&
      name != null &&
      onlyTransport == TransportKind.lan &&
      expectContacts == 2 &&
      !noReserve &&
      invites.isEmpty &&
      relay == null &&
      carriers.isEmpty &&
      !existingAccountsOnly &&
      !existingMatrix &&
      matrix == null &&
      !linkNew &&
      linkFrom == null;

  bool get _validOrder =>
      isolatedOrder?.accepts(name, group, expectGroup) == true &&
      _isolatedLanRequest &&
      approve &&
      receiptDiagnostics &&
      !nostrRouteDiagnostics &&
      power == EnergyBudgetSetting.balanced &&
      email == null &&
      chatmail == null &&
      reticulum == null &&
      reportPath == null &&
      deadline != null &&
      serve > Duration.zero &&
      wait > Duration.zero &&
      linger > Duration.zero;

  /// `--debug-power=balanced|eco|fast|cold|automatic`: the power setting a
  /// lab run starts with, set as the user's own choice before the identity
  /// exists. Without it the default (Automatic) applies, which is cold on a
  /// phone.
  final EnergyBudgetSetting? power;

  /// 'routes', 'messages', 'files', 'interactions', 'all', 'contacts',
  /// 'burst', 'calls', 'none' (only set up), or 'serve' (set up, then run
  /// [LabPhase]s until told to stop).
  final String what;
  final String? reportPath;
  final bool exitAfter;
  final Duration wait;

  /// Set up storage and an identity under this name, if there is none.
  final String? name;

  /// HOST:PORT of a relay to add.
  final String? relay;

  /// Invite codes of contacts to add.
  final List<String> invites;

  /// Approve contact requests (and stay reachable) while serving.
  final bool approve;

  /// How long to wait for the other devices before testing.
  final Duration serve;

  /// Make a group of every contact under this title (lab-…) after serving.
  final String? group;

  /// Turn off this (lab) identity's free-space reserve, so files can be
  /// tested on a disk that is nearly full.
  final bool noReserve;

  /// Stay online after the tests (answering the others, taking their late
  /// receipts) before the report is written.
  final Duration linger;

  /// After everything (the linger too), stay online doing nothing this
  /// long: what an idle hour costs in battery and data.
  final Duration idle;

  /// Carriers to switch on before pairing, so the invite and the contact
  /// exchange carry their addresses: some of [carrierNames].
  final List<String> carriers;

  /// HOST:PORT of the Reticulum node (rnsd) for the reticulum carrier.
  final String? reticulum;

  /// The chatmail server for the email carrier (a network may block the
  /// default one).
  final String? chatmail;

  /// MAIL,PASSWORD,IMAP_HOST,SMTP_HOST[,chatmail] of a mail account to use
  /// instead of signing up: chatmail servers limit sign-ups per address, and every
  /// fresh lab run would otherwise make new accounts. After a sign-up the
  /// account is written to `<report>.email` for the lab to keep.
  final String? email;

  /// URL,USER,PASSWORD of a lab Matrix account.
  final String? matrix;

  final bool existingAccountsOnly;
  final bool existingMatrix;

  // The standard desktop trial can share a host with another copy of Conest.
  // Select the private port before the synthetic identity starts networking.
  static const _windowsTrialPort = 17667;

  bool get windowsTransportTrial =>
      windowsTransportTrialOn(Platform.operatingSystem);

  @visibleForTesting
  bool windowsTransportTrialOn(String platform) =>
      platform == 'windows' && name == 'lab-windows' && _validAccountRun;

  @visibleForTesting
  bool acceptsWindowsTrialListeners({
    required int? port,
    required bool relayRunning,
    required bool pairingBeacon,
    required bool cableDiscovery,
    required bool notifications,
  }) =>
      port == _windowsTrialPort &&
      relayRunning ==
          (onlyTransport == null || onlyTransport == TransportKind.lan) &&
      !pairingBeacon &&
      !cableDiscovery &&
      !notifications;

  bool get _validAccountRun {
    final only = onlyTransport;
    return existingAccountsOnly &&
        const {'lab-android', 'lab-linux', 'lab-windows'}.contains(name) &&
        isolatedOrder == null &&
        !linkNew &&
        linkFrom == null &&
        chatmail == null &&
        email == null &&
        matrix == null &&
        (only == null ||
            (existingMatrix == (only == TransportKind.matrix) &&
                carriers.contains('email') ==
                    (only == TransportKind.deltaChat)));
  }

  /// The one transport left on for the whole run (pairing included).
  final TransportKind? onlyTransport;

  /// Join another lab device's account as a new device: the link text is
  /// written to `<report>.link`, for that device's [linkFrom].
  final bool linkNew;

  /// Link the new device whose link text this is into this device's
  /// account.
  ///
  /// Either side writes the code it shows to `<report>.code` and confirms
  /// only once the lab puts the other side's code in `<report>.peer-code`
  /// and the two match, as a person comparing the screens would.
  final String? linkFrom;

  /// Contacts this device waits for (at most [serve]) before testing: the
  /// wait ends as soon as that many can be written to.
  final int expectContacts;

  /// A lab group another device makes: this one waits to be in it before
  /// the group tests, or it tests a group it has not joined yet.
  final String? expectGroup;

  /// The files 'burst' sends to every chat and group, by size.
  final List<int> burstFileSizes;

  /// How long each call of a 'calls' run lasts.
  final Duration callLength;

  static const List<String> carrierNames = [
    'nostr',
    'tor',
    'email',
    'bitchat',
    'reticulum',
  ];

  /// Public Reticulum testnet node, used when none is given.
  // reticulum.betweentheborders.com:4242 closed every connection within
  // two seconds (October 17); this hub keeps them.
  static const String defaultReticulum = 'rns.beleth.net:4242';

  static const Set<String> kinds = {
    'routes',
    'messages',
    'files',
    'interactions',
    'all',
    'contacts',
    'burst',
    'calls',
    'none',
    'serve',
  };

  bool get setsUp => name != null;

  /// From command-line arguments; null when none asks for a run.
  static DebugRunRequest? fromArgs(List<String> args) {
    String? value(String name) {
      for (final arg in args) {
        if (arg.startsWith('--$name=')) return arg.substring(name.length + 3);
      }
      return null;
    }

    Duration seconds(String name, Duration fallback, int max) {
      final parsed = int.tryParse(value(name) ?? '');
      return parsed != null && parsed >= 0 && parsed <= max
          ? Duration(seconds: parsed)
          : fallback;
    }

    final what = value('debug-run');
    if (what == null || !kinds.contains(what)) return null;
    final name = value('debug-name');
    final group = value('debug-group');
    final ordered = args.any((arg) => arg.startsWith('--debug-isolated-'));
    const accountsFlag = '--debug-existing-accounts-only';
    const stagedCarriers = '--debug-existing-carriers';
    const matrixFlag = '--debug-existing-matrix';
    final existing = args.any((arg) => arg.startsWith('--debug-existing'));
    if (existing) {
      // Check the raw flags. The older parser ignores unknown arguments
      // and treats malformed credentials like a request to register.
      final seen = <String>{};
      for (final arg in args) {
        final key = arg.split('=').first;
        if (key == '--debug-accept-invite') continue;
        if (!seen.add(key) ||
            key == '--debug-carriers' ||
            key == '--debug-email' ||
            key == '--debug-matrix' ||
            key == '--debug-chatmail' ||
            arg == '--debug-only-transport' ||
            key.startsWith('--debug-link-') ||
            (key.startsWith('--debug-existing') &&
                arg != accountsFlag &&
                !(key == stagedCarriers && arg.length > key.length + 1) &&
                arg != matrixFlag)) {
          return null;
        }
      }
      if (!seen.contains(accountsFlag) || ordered) return null;
    }
    final carrierList =
        value(existing ? 'debug-existing-carriers' : 'debug-carriers') ?? '';
    final order = ordered
        ? IsolatedLabOrder.values
              .where((entry) => entry.name == value('debug-isolated-order'))
              .firstOrNull
        : null;
    final request = DebugRunRequest(
      what: what,
      isolatedOrder: order,
      nostrRouteDiagnostics: args.contains('--debug-nostr-route-diagnostics'),
      receiptDiagnostics: args.contains('--debug-receipt-diagnostics'),
      reportPath: value('debug-report'),
      exitAfter: args.contains('--debug-exit'),
      wait: seconds('debug-wait', const Duration(seconds: 20), 600),
      name: name != null && name.isNotEmpty && name.length <= 64 ? name : null,
      relay: value('debug-relay'),
      invites: [
        for (final arg in args)
          if (arg.startsWith('--debug-accept-invite='))
            arg.substring('--debug-accept-invite='.length),
      ].where((code) => code.isNotEmpty && code.length <= 16384).toList(),
      approve: args.contains('--debug-approve'),
      serve: seconds('debug-serve', Duration.zero, 3600),
      group: group != null && group.startsWith('lab-') && group.length <= 64
          ? group
          : null,
      noReserve: args.contains('--debug-no-reserve'),
      linger: seconds('debug-linger', Duration.zero, 3600),
      idle: seconds('debug-idle', Duration.zero, 4 * 3600),
      carriers: [
        for (final name in carrierList.split(','))
          if (carrierNames.contains(name.trim())) name.trim(),
      ],
      reticulum: value('debug-reticulum'),
      chatmail: value('debug-chatmail'),
      email: switch (value('debug-email')) {
        final text?
            when {4, 5}.contains(text.split(',').length) &&
                text.length <= 1024 =>
          text,
        _ => null,
      },
      matrix: value('debug-matrix'),
      existingAccountsOnly: existing,
      existingMatrix: args.contains(matrixFlag),
      onlyTransport: TransportKind.values
          .where((kind) => kind.name == value('debug-only-transport'))
          .firstOrNull,
      expectContacts: (int.tryParse(value('debug-expect-contacts') ?? '') ?? 0)
          .clamp(0, 64),
      expectGroup: switch (value('debug-expect-group')) {
        final title? when title.startsWith('lab-') && title.length <= 64 =>
          title,
        _ => null,
      },
      deadline: switch (int.tryParse(value('debug-deadline') ?? '')) {
        final seconds? when seconds >= 60 && seconds <= 6 * 3600 => Duration(
          seconds: seconds,
        ),
        _ => null,
      },
      power: EnergyBudgetSetting.values
          .where((setting) => setting.name == value('debug-power'))
          .firstOrNull,
      linkNew: args.contains('--debug-link-new'),
      linkFrom: switch (value('debug-link-from')) {
        final text? when text.isNotEmpty && text.length <= 4096 => text,
        _ => null,
      },
    );
    if (existing &&
        (!request._validAccountRun ||
            carrierList != request.carriers.join(',') ||
            request.carriers.toSet().length != request.carriers.length ||
            value('debug-only-transport') != request.onlyTransport?.name)) {
      return null;
    }
    if (ordered) {
      // Only accept the exact parsed options. The ordinary debug parser
      // ignores unknown switches and defaults malformed timings.
      if (!request._validOrder) return null;
      final expected = {
        '--debug-isolated-order=${order!.name}',
        '--debug-name=${request.name}',
        '--debug-run=$what',
        '--debug-approve',
        '--debug-receipt-diagnostics',
        '--debug-only-transport=lan',
        '--debug-power=balanced',
        '--debug-expect-contacts=2',
        '--debug-serve=${request.serve.inSeconds}',
        '--debug-linger=${request.linger.inSeconds}',
        '--debug-wait=${request.wait.inSeconds}',
        '--debug-deadline=${request.deadline!.inSeconds}',
        if (request.group != null)
          '--debug-group=lab-all'
        else
          '--debug-expect-group=lab-all',
        if (request.exitAfter) '--debug-exit',
      };
      if (args.length != expected.length ||
          !args.toSet().containsAll(expected)) {
        return null;
      }
    }
    return request;
  }

  /// From the Android intent extras: `conestDebugArgs` (space-separated,
  /// as on a command line, sent as "args:…") or `conestDebugRun` (a kind).
  static DebugRunRequest? fromExtra(String? extra) {
    if (extra == null) return null;
    if (extra.startsWith('args:')) {
      return fromArgs(
        extra.substring(5).split(' ').where((part) => part.isNotEmpty).toList(),
      );
    }
    return kinds.contains(extra.trim())
        ? DebugRunRequest(what: extra.trim())
        : null;
  }
}

typedef _LabMail = ({
  String mail,
  String password,
  String imap,
  String smtp,
  bool chatmail,
});

// The private gate adapter supplies a single JSON tuple [participant,
// mail | null, matrix | null]. Never put it in argv or beside a report
// selected by --debug-report, or include input in a failure message.
class _LabAccounts {
  const _LabAccounts(this.email, this.matrix);

  final _LabMail? email;
  final ({String server, String user, String password})? matrix;

  static const _limit = 4096;

  static Future<_LabAccounts> consume(
    DebugRunRequest request,
    Future<String> Function() defaultReportPath,
  ) async {
    try {
      final root = File(await defaultReportPath()).parent;
      if (!p.isAbsolute(root.path) ||
          p.basename(root.path) !=
              (Platform.isAndroid ? 'files' : 'conest_data') ||
          !p.equals(root.path, await root.resolveSymbolicLinks()) ||
          await FileSystemEntity.type(root.path, followLinks: false) !=
              FileSystemEntityType.directory) {
        throw const FormatException();
      }
      final file = File(p.join(root.path, 'conest-debug-accounts.json'));
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      final wantsMail = request.carriers.contains('email');
      if (type == FileSystemEntityType.notFound &&
          !wantsMail &&
          !request.existingMatrix) {
        return const _LabAccounts(null, null);
      }
      if (type != FileSystemEntityType.file) throw const FormatException();
      late final Uint8List bytes;
      try {
        final input = await file.open();
        try {
          final length = await input.length();
          if (length <= 0 || length > _limit) throw const FormatException();
          bytes = await input.read(length + 1);
          if (bytes.length != length) throw const FormatException();
        } finally {
          await input.close();
        }
      } finally {
        // Even a malformed or oversized file must not survive for a retry.
        await file.delete();
      }
      if (!wantsMail && !request.existingMatrix) throw const FormatException();
      final [name, mail, matrix] = jsonDecode(utf8.decode(bytes)) as List;
      if (name != request.name ||
          wantsMail != (mail != null) ||
          request.existingMatrix != (matrix != null)) {
        throw const FormatException();
      }
      return _LabAccounts(
        mail == null ? null : _parseMail(mail),
        matrix == null ? null : _parseMatrix(matrix, name as String),
      );
    } catch (_) {
      throw StateError('Expected a private account fixture for this lab run.');
    }
  }

  static bool _validPassword(String value) =>
      value.trim().isNotEmpty &&
      value.length <= 1024 &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);

  static final _label = RegExp(
    r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$',
  );
  static bool _validHost(String host) =>
      host.length <= 253 && host.split('.').every(_label.hasMatch);

  static _LabMail _parseMail(Object input) {
    final [
      String mail,
      String password,
      String imap,
      String smtp,
      bool chatmail,
    ] = input as List;
    if (!isPlausibleMailAddress(mail.toLowerCase()) ||
        !_validPassword(password) ||
        !_validHost(imap) ||
        !_validHost(smtp)) {
      throw const FormatException();
    }
    return (
      mail: mail,
      password: password,
      imap: imap,
      smtp: smtp,
      chatmail: chatmail,
    );
  }

  static ({String server, String user, String password}) _parseMatrix(
    Object input,
    String name,
  ) {
    final [String server, String user, String password] = input as List;
    final uri = Uri.parse(server);
    if (user != name ||
        !_validPassword(password) ||
        (uri.host != '::1' && !_validHost(uri.host)) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.port < 1 ||
        uri.port > 65535) {
      throw const FormatException();
    }
    requireSecureHomeserver(uri);
    return (server: server, user: user, password: password);
  }

  String redact(String text) {
    for (final password in [email?.password, matrix?.password]) {
      if (password != null) text = text.replaceAll(password, '[redacted]');
    }
    return text;
  }
}

/// One phase of a 'serve' run: a line `ID KIND [TRANSPORT]` the lab appends
/// to `<report>.cmd` (KIND one of the run kinds, TRANSPORT a transport kind
/// left on alone, or `all` for everything set up at the start, the default),
/// or `ID stop`. The devices stay up and paired between phases: each phase
/// switches transports at runtime, runs, and writes `<report>.ID.json`.
class LabPhase {
  const LabPhase({required this.id, required this.kind, this.only});

  final String id;

  /// A run kind, or 'stop'.
  final String kind;

  /// The one transport left on; null for all of them.
  final TransportKind? only;

  static final RegExp _id = RegExp(r'^[A-Za-z0-9_-]{1,32}$');

  /// A serve run with no new phase for this long ends by itself.
  static const Duration maximumIdle = Duration(hours: 2);

  static const Set<String> phaseKinds = {
    'routes',
    'messages',
    'files',
    'interactions',
    'all',
    'contacts',
    'burst',
    'calls',
    'stop',
  };

  /// Null for anything else (blank lines, comments, typos).
  static LabPhase? parse(String line) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2 || parts.length > 3) return null;
    final [id, kind, ...rest] = parts;
    if (!_id.hasMatch(id) || !phaseKinds.contains(kind)) return null;
    final transport = rest.firstOrNull ?? 'all';
    if (transport == 'all') return LabPhase(id: id, kind: kind);
    final only = TransportKind.values
        .where((value) => value.name == transport)
        .firstOrNull;
    return only == null ? null : LabPhase(id: id, kind: kind, only: only);
  }
}

/// After the coordinator releases the participants it waits for a report
/// from each of them, including participants whose roster checks fail.
@visibleForTesting
final class IsolatedRunOutput {
  IsolatedRunOutput(this.request, this.build);

  final DebugRunRequest request;
  final String? build;
  String? _path;
  IsolatedLabTiming? _progress;
  Future<void>? _publication;

  void granted(String path, IsolatedLabTiming progress) {
    _path = path;
    _progress = progress;
  }

  // Never compete for the same temporary file, or replace a deadline
  // snapshot with a late success.
  Future<void> publish(
    Future<void> Function() write, {
    bool deadline = false,
  }) => _publication ??= _publish(write, deadline);

  Future<void> _publish(Future<void> Function() write, bool deadline) async {
    try {
      await write();
    } catch (_) {
      await _failure(deadline);
      rethrow;
    }
  }

  Future<void> _failure(bool deadline) async {
    final path = _path;
    if (path == null) return;
    // The profile or group may no longer be trusted. Include neither
    // controller data nor the error text in this terminal failure.
    await _writeWhole(
      path,
      jsonEncode({
        'kind': request.what,
        'name': request.name,
        'build': build,
        'onlyTransport': request.onlyTransport?.name,
        'isolatedOffsetsMs': _progress!.offsetsMs,
        if (deadline) 'deadlineReached': true,
        'steps': [
          {'step': 'isolated phase', 'ok': false, 'status': 'not-completed'},
        ],
      }),
    );
  }

  Future<String> run(Future<String> Function() work) async {
    try {
      return await work();
    } catch (_) {
      if (_publication == null) await _failure(false);
      rethrow;
    } finally {
      // The desktop caller exits after this future settles. A timer may
      // already be flushing a report when the main run unwinds.
      await _publication;
    }
  }
}

/// Runs [request] on [controller] (already set up) and writes the report.
/// Returns where it was written.
Future<String> runDebugRequest(
  MessengerController controller,
  DebugRunRequest request, {
  required Future<String> Function() defaultReportPath,
  DebugStartupMetrics? startup,
}) async {
  if (request.isolatedOrder != null &&
      (!request._validOrder ||
          request.name != 'lab-${Platform.operatingSystem}' ||
          controller.hasIdentity ||
          controller.contacts.isNotEmpty ||
          controller.pendingContactRequests.isNotEmpty ||
          controller.groups.isNotEmpty)) {
    throw StateError('Expected a fresh isolated LAN participant.');
  }
  final output = request.isolatedOrder == null
      ? null
      : IsolatedRunOutput(request, controller.debugBuildId);
  Future<String> execute() => _executeDebugRequest(
    controller,
    request,
    defaultReportPath,
    output,
    startup,
  );
  return output == null ? execute() : output.run(execute);
}

Future<String> _executeDebugRequest(
  MessengerController controller,
  DebugRunRequest request,
  Future<String> Function() defaultReportPath,
  IsolatedRunOutput? output,
  DebugStartupMetrics? startup,
) async {
  final cleanup = <void Function()>[];
  final trace = request.nostrRouteDiagnostics
      ? controller.beginNostrRouteDiagnostics()
      : null;
  final receipts = request.receiptDiagnostics
      ? controller.beginReceiptDiagnostics()
      : null;
  try {
    return await _runDebugRequest(
      controller,
      request,
      defaultReportPath: defaultReportPath,
      trace: trace,
      receipts: receipts,
      cleanup: cleanup,
      output: output,
      startup: startup,
    );
  } finally {
    for (final stop in cleanup) {
      stop();
    }
    if (const bool.fromEnvironment('CONEST_ISOLATED_LAB')) {
      controller.isolatedLabFiles = null;
    }
    if (trace != null) controller.endNostrRouteDiagnostics(trace);
    if (receipts != null) controller.endReceiptDiagnostics(receipts);
  }
}

Future<String> _runDebugRequest(
  MessengerController controller,
  DebugRunRequest request, {
  required Future<String> Function() defaultReportPath,
  required NostrRouteDiagnostics? trace,
  required ReceiptDiagnostics? receipts,
  required List<void Function()> cleanup,
  required IsolatedRunOutput? output,
  required DebugStartupMetrics? startup,
}) async {
  final startedAt = DateTime.now().toUtc();
  const isolated = bool.fromEnvironment('CONEST_ISOLATED_LAB');
  var accounts = const _LabAccounts(null, null);
  if (request.existingAccountsOnly || request.existingMatrix) {
    if (isolated ||
        controller.debugBuildId == null ||
        !request._validAccountRun ||
        request.name != 'lab-${Platform.operatingSystem}') {
      throw StateError('Expected a standard debug gate participant.');
    }
    accounts = await _LabAccounts.consume(request, defaultReportPath);
    if (controller.hasIdentity ||
        controller.contacts.isNotEmpty ||
        controller.pendingContactRequests.isNotEmpty ||
        controller.groups.isNotEmpty) {
      throw StateError('Expected a fresh debug gate profile.');
    }
  }
  List<Map<String, Object?>> carrierReport() =>
      _carrierReport(controller, accounts);
  final progress = IsolatedLabTiming.start();
  IsolatedLabFiles? fixture;
  IsolatedLabPairing? pairing;
  IsolatedContactMarkers? markers;
  final order = request.isolatedOrder;
  if (isolated && (controller.hasIdentity || !request._isolatedLanRequest)) {
    throw StateError('Expected a fresh isolated LAN fixture.');
  }
  final path = request.reportPath ?? await defaultReportPath();
  if (order != null) {
    for (final suffix in ['', '.invite', '.peers', '.ready', '.go']) {
      if (await File('$path$suffix').exists()) {
        throw StateError('Expected fresh isolated run files.');
      }
    }
  }
  final steps = <Map<String, Object?>>[];
  Future<void> publish(
    Future<void> Function() write, {
    bool deadline = false,
  }) => output?.publish(write, deadline: deadline) ?? write();
  // Frame timings while the run lasts: the release gate's stutter check.
  final frameCapture = DebugFrameCapture();
  cleanup.add(frameCapture.dispose);
  // A run that hangs (a transport that never comes up, a send that never
  // ends) still leaves a report by its deadline.
  Future<void> Function()? writeDeadlineReport;
  Timer? deadlineTimer;
  DebugBurstDownloads? downloads;
  var burstExpired = false;
  var expired = false;
  final limit = request.deadline;
  final runClock = isolated && request.what == 'contacts'
      ? (Stopwatch()..start())
      : null;
  if (limit != null) {
    deadlineTimer = Timer(limit, () {
      burstExpired = true;
      downloads?.close();
      if (order != null || runClock != null) {
        expired = true;
        controller.isolatedLabFiles = null;
      }
      controller.recordError(
        'test',
        'Lab deadline reached after ${limit.inMinutes} min; writing what '
            'there is.',
      );
      unawaited(
        publish(
          () =>
              writeDeadlineReport?.call() ??
              _writeWhole(
                path,
                const JsonEncoder.withIndent('  ').convert({
                  'kind': request.what,
                  if (trace != null) 'nostrRoutes': trace.toJson(),
                  if (receipts != null) 'receiptTrace': receipts.toJson(),
                  'isolatedStorage': ?fixture?.report,
                  'isolatedPairing': ?pairing?.report,
                  'isolatedOffsetsMs': ?progress?.offsetsMs,
                  'frameCapture': frameCapture.diagnostics(),
                  'deadlineReached': true,
                  'build': controller.debugBuildId,
                  'deviceId': controller.identity?.deviceId,
                  'steps': steps,
                  'errorHistory': accounts.redact(
                    controller.exportErrorHistory(),
                  ),
                }),
              ),
          deadline: true,
        ).catchError((Object _) {}),
      );
    });
    cleanup.add(deadlineTimer.cancel);
  }
  void Function()? checkAction;
  Future<void> step(String name, Future<Object?> Function() work) async {
    try {
      if (expired) throw StateError('Isolated phase expired.');
      checkAction?.call();
      // No step waits without a bound: the run must reach its report.
      final result = await work().timeout(
        _stepLimit,
        onTimeout: () => throw TimeoutException('step took over $_stepLimit'),
      );
      steps.add({'step': name, 'ok': true, 'result': ?result});
    } on _DebugStepSuperseded {
      steps.add({'step': name, 'ok': false, 'status': 'superseded'});
    } catch (error) {
      final message = accounts.redact('$error');
      steps.add({'step': name, 'ok': false, 'error': message});
      controller.recordError('test', 'Lab step $name failed: $message');
    }
  }

  // Whenever a contact or a lab group membership comes or goes, from the
  // start to the end: how long removals and additions took to arrive here.
  final events = <Map<String, Object?>>[];
  var known = <String, String>{};
  var memberOf = <String>{};
  void observe() {
    final observedContacts = _contacts(controller);
    if (trace != null && !trace.closed) {
      for (final contact in observedContacts) {
        final address = contact.carrierAddress(TransportKind.nostr);
        final key = address == null
            ? null
            : NostrAddress.tryParse(address)?.publicKey;
        if (key != null) trace.pairing(key);
      }
    }
    final now = DateTime.now().toUtc().toIso8601String();
    final contactsNow = {
      for (final contact in observedContacts) contact.deviceId: contact.alias,
    };
    for (final MapEntry(:key, :value) in contactsNow.entries) {
      if (!known.containsKey(key)) {
        events.add({
          'at': now,
          'event': 'contact',
          'deviceId': key,
          'alias': value,
        });
      }
    }
    for (final MapEntry(:key, :value) in known.entries) {
      if (!contactsNow.containsKey(key)) {
        events.add({
          'at': now,
          'event': 'contact-gone',
          'deviceId': key,
          'alias': value,
        });
      }
    }
    known = contactsNow;
    final groupsNow = {for (final group in _labGroups(controller)) group.title};
    for (final title in groupsNow.difference(memberOf)) {
      if (title == (request.expectGroup ?? request.group)) {
        progress?.mark(IsolatedMilestone.expectedGroupVisible);
      }
      events.add({'at': now, 'event': 'member', 'group': title});
    }
    for (final title in memberOf.difference(groupsNow)) {
      events.add({'at': now, 'event': 'member-gone', 'group': title});
    }
    memberOf = groupsNow;
  }

  // Contact requests are approved all along (removed contacts come back
  // during the tests, not only while serving).
  // In an isolated build the coordinator writes both fresh peer invites
  // atomically beside each report. By default device IDs break ties.
  final peerKeys = <String>{};
  bool isolatedLan() {
    final me = controller.identity;
    if (expired ||
        me == null ||
        markers?.owns(me) == false ||
        me.connectivity.onlineEnabled ||
        me.connectivity.policyFor(TransportKind.lan) !=
            TransportPolicy.automatic ||
        controller.nativeIrohStartedForDiagnostics) {
      return false;
    }
    return order == null ||
        (me.displayName == request.name &&
            !me.connectivity.cableLinksEnabled &&
            !me.connectivity.irohRelayEnabled &&
            me.connectivity.storageReserveEnabled &&
            TransportKind.values.every(
              (kind) =>
                  kind == TransportKind.lan ||
                  me.connectivity.policyFor(kind) == TransportPolicy.disabled,
            ));
  }

  final approving = <String>{};
  Future<void> approvePending() async {
    for (final pending in controller.pendingContactRequests) {
      if (isolated) {
        if (peerKeys.isEmpty) continue;
        if (markers != null && !isolatedLan()) continue;
        if (pairing != null) {
          if (pairing.complete &&
              (request.what != 'contacts' || checkAction == null)) {
            continue;
          }
          if (!isolatedLan() || !pairing.mayApprove(pending)) continue;
        } else {
          try {
            final invite = ContactInvite.decodePayload(pending.invitePayload);
            if (!peerKeys.contains(invite.signingPublicKeyBase64)) continue;
          } on FormatException {
            continue;
          }
        }
      }
      if (!approving.add(pending.id)) continue;
      await step('approve ${pending.id}', () async {
        final result = await controller.approvePendingContactRequest(
          pending.id,
        );
        if (pairing?.complete == false) {
          pairing!.record(result, approved: pending);
        }
        return pending.id;
      });
    }
  }

  // Calls: answered and joined here, and their statistics written down
  // when each ends.
  final calls = <Map<String, Object?>>[];
  // The kind running now (a serve run's current phase).
  var running = request.what;
  String? callOpen;
  final joining = <String>{};
  final joinedAt = <String, DateTime>{};
  final joinedGroupAt = <String, DateTime>{};
  final leaving = <String>{};
  void watchCalls() {
    if (running != 'calls') return;
    final service = controller.voiceCallService;
    final active = service?.active;
    if (active != null &&
        !active.outgoing &&
        active.state == VoiceCallState.ringing &&
        request.approve) {
      unawaited(
        controller.acceptVoiceCall().catchError((Object error) {
          controller.recordError('test', 'Lab call answer failed: $error');
        }),
      );
    }
    final live = active != null && active.state != VoiceCallState.ended
        ? active.callId
        : null;
    if (callOpen != null && live != callOpen) {
      calls.add({
        'call': callOpen,
        'at': DateTime.now().toUtc().toIso8601String(),
        'stats': controller.voiceCallStats,
      });
    }
    callOpen = live;
    final rooms = controller.groupCallService?.rooms ?? const [];
    for (final room in rooms) {
      final lab = _labGroups(
        controller,
      ).any((group) => group.groupId == room.groupId);
      if (room.joined) {
        final since = joinedAt.putIfAbsent(room.callId, DateTime.now);
        if (lab) joinedGroupAt[room.groupId] = since;
        // Alone in it (the one who started it left): leave, and write down
        // what the call's audio did.
        if (room.participants.length <= 1 &&
            DateTime.now().difference(since) > const Duration(seconds: 10) &&
            leaving.add(room.callId)) {
          final service = controller.groupCallService!;
          final entry = _groupCallEntry(controller, room);
          unawaited(
            service.leave().then<void>((_) {
              calls.add(entry);
            }, onError: (Object _) {}),
          );
        }
        continue;
      }
      if (lab &&
          request.approve &&
          debugClaimGroupInvitation(
            localDeviceId: controller.identity?.deviceId,
            startedBy: room.startedBy,
            callId: room.callId,
            joinedBefore: joinedAt.containsKey(room.callId),
            leaving: room.leaving || leaving.contains(room.callId),
            attempts: joining,
          )) {
        unawaited(
          controller
              .joinOrStartGroupCall(room.groupId)
              .then<void>(
                (_) {},
                onError: (Object error) {
                  controller.recordError(
                    'test',
                    'Lab group call join failed: $error',
                  );
                },
              ),
        );
      }
    }
  }

  final ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
    observe();
    downloads?.poll(step);
    if (request.approve) unawaited(approvePending());
    watchCalls();
  });
  cleanup.add(ticker.cancel);

  // The power setting is a user choice made before anything starts, so a
  // lab run measures what it asks to (a cold phone sleeps its transports).
  if (request.power case final power?) {
    controller.initialEnergyBudget = power;
    if (controller.hasIdentity) {
      await step('power', () async {
        await controller.setEnergyBudget(power);
        return power.name;
      });
    }
  }
  final name = request.name;
  final windowsTrial = request.windowsTransportTrial;
  void checkWindowsTrial() {
    if (!windowsTrial) return;
    final me = controller.identity;
    if (!request.acceptsWindowsTrialListeners(
      port: me?.localRelayPort,
      relayRunning: controller.localRelayRunning,
      pairingBeacon: controller.pairingBeaconRunning,
      cableDiscovery: controller.cableLinks != null,
      notifications: me?.notificationsEnabled ?? true,
    )) {
      throw StateError('Windows trial listener or notification state changed.');
    }
  }

  if (name != null && !controller.hasIdentity) {
    await step('identity', () async {
      await controller.createIdentity(
        displayName: name,
        localRelayPort: windowsTrial
            ? DebugRunRequest._windowsTrialPort
            : defaultRelayPort,
      );
      if (windowsTrial) await controller.updateNotificationsEnabled(false);
      if (controller.needsUserModeChoice) {
        await controller.setUserMode(UserMode.advanced);
      }
      return controller.identity?.deviceId;
    });
  }
  // Ordinary clients recover by selecting a nearby port. Never publish or
  // configure a trial on a port other than the one the lab reserved.
  if (windowsTrial &&
      controller.identity?.localRelayPort !=
          DebugRunRequest._windowsTrialPort) {
    throw StateError('Windows trial relay port unavailable.');
  }
  // Before the invite, so it carries the relay's address (without LAN,
  // pairing has to find this device there).
  final relay = request.relay;
  if (relay != null && controller.hasIdentity) {
    await step('relay', () async {
      final at = relay.lastIndexOf(':');
      final port = int.parse(relay.substring(at + 1));
      await controller.addRelay(host: relay.substring(0, at), port: port);
      return relay;
    });
  }
  if (controller.hasIdentity) {
    for (final carrier in request.carriers) {
      // At most 90 s each: a carrier that hangs (the phone's chatmail sign-up
      // once did) must not keep the invite, and so every device, waiting.
      await step('carrier $carrier', () async {
        await Future<void>(() async {
          switch (carrier) {
            case 'nostr':
              if (!await controller.enableNostrCarrier()) {
                throw const _DebugStepSuperseded();
              }
            case 'tor':
              await controller.enableTorCarrier();
            case 'email':
              if (request.existingAccountsOnly) {
                final account = accounts.email!;
                await controller.enableOwnEmailCarrier(
                  mail: account.mail,
                  password: account.password,
                  imapHost: account.imap,
                  smtpHost: account.smtp,
                  chatmail: account.chatmail,
                );
              } else if (request.email case final account?) {
                final [mail, password, imap, smtp, ...rest] = account.split(
                  ',',
                );
                await controller.enableOwnEmailCarrier(
                  mail: mail,
                  password: password,
                  imapHost: imap,
                  smtpHost: smtp,
                  chatmail: rest.contains('chatmail'),
                );
              } else {
                await controller.enableChatmailCarrier(request.chatmail);
                // Kept by the lab for the next run (see [email]).
                if (controller.emailCarrierConfig case final config?) {
                  await _writeWhole(
                    '$path.email',
                    [
                      config.mail,
                      config.password,
                      config.imapHost,
                      config.smtpHost,
                      if (config.chatmail) 'chatmail',
                    ].join(','),
                  );
                }
              }
            case 'bitchat':
              await controller.enableBitchatCarrier();
            case 'reticulum':
              final node =
                  request.reticulum ?? DebugRunRequest.defaultReticulum;
              final at = node.lastIndexOf(':');
              await controller.enableReticulumCarrier(
                host: node.substring(0, at),
                port: int.parse(node.substring(at + 1)),
              );
          }
          // Ready (an address) before the invite is made: an invite carries
          // only the carriers that have one, and email or Tor get theirs
          // after signing up or connecting.
          final kind = switch (carrier) {
            'email' => TransportKind.deltaChat,
            _ => TransportKind.values.byName(carrier),
          };
          bool ready() => controller.carrierStatuses.any(
            (status) => status.kind == kind && status.ready,
          );
          final deadline = DateTime.now().add(const Duration(seconds: 85));
          while (!ready() && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          if (!ready()) throw StateError('$carrier did not become ready');
        }).timeout(const Duration(seconds: 90));
        return null;
      });
    }
    final matrix = switch (accounts.matrix) {
      final account? => [account.server, account.user, account.password],
      null => request.matrix?.split(','),
    };
    if (matrix != null && matrix.length == 3) {
      await step('matrix', () async {
        await controller.signInToMatrix(
          homeserver: matrix[0],
          user: matrix[1],
          password: matrix[2],
        );
        return matrix[1];
      });
    }
    if (request.what == 'calls' || request.what == 'serve') {
      // On by default; lab data kept from earlier runs may have them off.
      // Before the invite: contacts learn at pairing that calls work here.
      await step('calls on', () async {
        await controller.updateExperimentalVoiceCallsEnabled(true);
        return null;
      });
    }
    final only = request.onlyTransport;
    final me = controller.identity;
    if (only != null && me != null) {
      await step('only $only', () async {
        await controller.updateGlobalConnectivity(
          me.connectivity.copyWith(
            lanEnabled: only == TransportKind.lan,
            transportPolicies: {
              for (final kind in TransportKind.values)
                kind: kind == only
                    ? TransportPolicy.automatic
                    : TransportPolicy.disabled,
            },
          ),
        );
        return only.name;
      });
    }
    if (request.linkNew || request.linkFrom != null) {
      await step('link', () => _linkLabDevices(controller, request, path));
    }
    if (order != null && !isolatedLan()) {
      throw StateError('Expected isolated LAN before pairing.');
    }
    checkWindowsTrial();
    await step('invite', () async {
      final code = (await controller.buildInvite()).encodePayload();
      checkWindowsTrial();
      await _writeWhole('$path.invite', code);
      return code;
    });
  }
  if (request.noReserve && controller.hasIdentity) {
    await step('no-reserve', () async {
      await controller.updateStorageReserveEnabled(false);
      return null;
    });
  }
  final invitedAt = <String, DateTime>{};
  var invites = request.invites;
  if (isolated) {
    final peers = File('$path.peers');
    final clock = Stopwatch()..start();
    while (!await peers.exists() && clock.elapsed < request.serve) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (!await peers.exists() || await peers.length() > 32768) {
      throw StateError('Missing isolated peers.');
    }
    final codes = await peers.readAsLines();
    if (codes.length != 2) throw StateError('Expected two lab peers.');
    if (order != null) {
      final verified = await IsolatedLabPairing.verify(
        order,
        controller.identity!,
        codes,
      );
      if (!isolatedLan()) throw StateError('Isolated LAN required.');
      pairing = verified;
      peerKeys.addAll(verified.signingKeys);
      invites = verified.invites;
    } else {
      final selected = <String>[];
      for (final code in codes) {
        final peer = ContactInvite.decodePayload(code);
        final key = peer.signingPublicKeyBase64;
        if (key == null ||
            key == controller.identity?.signingPublicKeyBase64 ||
            !peerKeys.add(key)) {
          throw StateError('Lab peers must be distinct.');
        }
        if (peer.deviceId.compareTo(controller.identity!.deviceId) < 0) {
          selected.add(code);
        }
      }
      invites = selected;
    }
  }
  for (final (index, code) in invites.indexed) {
    invitedAt['lab-${index + 1}'] = DateTime.now().toUtc();
    if (trace != null) {
      String? key;
      try {
        final address = ContactInvite.decodePayload(
          code,
        ).carrierHints[TransportKind.nostr];
        key = address == null
            ? null
            : NostrAddress.tryParse(address)?.publicKey;
      } catch (_) {
        /* The ordinary lab step reports invalid invites. */
      }
      if (key != null) {
        trace.pairing(key, invite: index + 1);
      } else {
        trace.record(
          NostrRouteStage.invite,
          peer: 0,
          value: index + 1,
          outcome: NostrRouteOutcome.refused,
        );
      }
    }
    await step('accept-invite-$index', () async {
      if (order != null && !isolatedLan()) {
        throw StateError('Isolated LAN required.');
      }
      final result = await controller.addContactFromInvite(
        alias: 'lab-${index + 1}',
        payload: code,
        codephrase: '',
      );
      pairing?.record(result);
      return result.toString();
    });
  }
  // Waits for the other devices (and approves them) before testing, until
  // the expected contacts can all be written to. When each became ready,
  // from the start: how long adding a contact took.
  final serveUntil = DateTime.now().add(request.serve);
  final pairedAfter = <String, int>{};
  // For contacts this device asked for: from taking the invite.
  final pairedAfterInvite = <String, int>{};
  void notePaired() {
    final now = DateTime.now().toUtc();
    for (final contact in _contacts(controller)) {
      pairedAfter.putIfAbsent(
        contact.alias,
        () => now.difference(startedAt).inMilliseconds,
      );
      if (invitedAt[contact.alias] case final asked?) {
        pairedAfterInvite.putIfAbsent(
          contact.alias,
          () => now.difference(asked).inMilliseconds,
        );
      }
    }
  }

  do {
    notePaired();
    if (request.expectContacts > 0 &&
        (pairing?.complete ?? true) &&
        _contacts(controller).length >= request.expectContacts) {
      break;
    }
    if (request.approve) await approvePending();
    if (DateTime.now().isBefore(serveUntil)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  } while (DateTime.now().isBefore(serveUntil));
  notePaired();
  void checkDirection({bool group = false, bool renewed = false}) {
    final plan = pairing;
    if (plan != null &&
        (!isolatedLan() ||
            !plan.matchesPeers(
              controller.identity,
              controller.contacts,
              renewed: renewed,
            ) ||
            controller.pendingContactRequests.isNotEmpty ||
            (group && !plan.matchesGroup(controller.groups)))) {
      throw StateError('Isolated participant verification failed.');
    }
  }

  void Function()? grantStorage;
  if (isolated) {
    // All three controllers must confirm both intended peers before any
    // participant creates a group or sends test payloads.
    void checkPeers() {
      final contacts = _contacts(controller);
      final keys = contacts.map((c) => c.signingPublicKeyBase64).toSet();
      if (contacts.length != 2 ||
          !keys.containsAll(peerKeys) ||
          !isolatedLan()) {
        throw StateError('Isolated LAN pair verification failed.');
      }
      checkDirection();
    }

    checkPeers();
    if (order != null && controller.groups.isNotEmpty) {
      throw StateError('Unexpected group before isolated grant.');
    }
    progress?.mark(IsolatedMilestone.paired);
    final grant = File('$path.go');
    if (order != null && await grant.exists()) {
      throw StateError('Premature isolated group grant.');
    }
    await _writeWhole('$path.ready', 'paired');
    final wait = Stopwatch()..start();
    while (!await grant.exists() && wait.elapsed < request.serve) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (!await grant.exists() || await grant.readAsString() != 'go') {
      throw StateError('Missing isolated group grant.');
    }
    output?.granted(path, progress!);
    checkPeers();
    progress?.mark(IsolatedMilestone.granted);
    final owner = controller.identity!.deviceId;
    Map<String, String> currentPeers() {
      final identity = controller.identity;
      final plan = pairing;
      if (identity == null ||
          identity.deviceId != owner ||
          !isolatedLan() ||
          (plan != null &&
              (!plan.matchesPeers(identity, controller.contacts) ||
                  !plan.matchesGroup(controller.groups)))) {
        return const {};
      }
      return {
        for (final peer in _contacts(controller))
          peer.deviceId: peer.signingPublicKeyBase64 ?? '',
      };
    }

    void authorizeStorage() {
      fixture = IsolatedLabFiles.afterPairing(
        request.what,
        currentPeers(),
        currentPeers: currentPeers,
      );
      controller.isolatedLabFiles = fixture;
    }

    if (pairing == null) {
      authorizeStorage();
    } else {
      grantStorage = authorizeStorage;
    }
  }
  final title = request.group;
  if (title != null) {
    // Everyone this device invited, accepted, or the group misses them
    // (Android once took longer than Windows' 30 s to accept).
    final until = DateTime.now().add(const Duration(minutes: 2));
    while (_contacts(controller).length < invites.length &&
        DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }
  if (title != null &&
      !controller.visibleGroups.any((group) => group.title == title)) {
    await step('group', () async {
      final group = await controller.createGroup(
        title: title,
        members: _contacts(controller),
      );
      return group.groupId;
    });
  }
  if (request.expectGroup case final expected?) {
    await step('joined $expected', () async {
      final until = DateTime.now().add(request.serve);
      while (!_labGroups(controller).any((group) => group.title == expected) &&
          DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (!_labGroups(controller).any((group) => group.title == expected)) {
        throw StateError('not in $expected');
      }
      return DateTime.now().toUtc().difference(startedAt).inMilliseconds;
    });
  }
  if (pairing != null) {
    checkDirection();
    pairing.recordGroup(controller.groups);
    grantStorage!();
  }
  if (isolated && request.what == 'contacts') {
    markers = IsolatedContactMarkers.start(
      controller.identity,
      controller.contacts,
      peerKeys,
    );
  }
  // The tests of one kind, then the done exchange and the linger; returns
  // the carriers as they were at its start.
  Future<List<Map<String, Object?>>> runPhase(
    String what,
    String doneBody,
    List<Map<String, Object?>> contacts,
    List<Map<String, Object?>> timings,
    TransportKind? only, {
    required DateTime phaseStarted,
  }) async {
    // Contacts tests temporarily remove their peers. Keep those peers in
    // this phase's done exchange so approval survives until they return
    // or the existing linger limit expires.
    // Calls must also keep waiting for a peer who disappears mid-call.
    final contactsToFinish = what == 'contacts' || what == 'calls'
        ? {for (final contact in _contacts(controller)) contact.deviceId}
        : null;
    await Future<void>.delayed(request.wait);
    checkDirection(group: true);
    if (order != null || markers != null) {
      checkAction = () {
        // The contacts phase removes and restores these same peers and
        // group members. Check the restored roster before reporting.
        if (what == 'contacts') {
          if (!isolatedLan()) throw StateError('Isolated LAN required.');
        } else {
          checkDirection(group: true);
        }
      };
    }
    final carriersAtStart = carrierReport();
    progress?.mark(IsolatedMilestone.actionsStarted);

    if (what == 'routes' || what == 'all') {
      for (final contact in _contacts(controller)) {
        checkAction?.call();
        try {
          // Carriers (mail, Tor, Nostr) can take far longer than 15 s.
          final probes = request.wait * 3 > const Duration(seconds: 15)
              ? request.wait * 3
              : const Duration(seconds: 15);
          final report = await controller.runTransportExchangeTest(
            contact,
            probeTimeout: probes,
            remoteTimeout: probes + const Duration(seconds: 45),
          );
          contacts.add({
            'contact': contact.alias,
            'deviceId': contact.deviceId,
            'report': report.toJson(),
            'text': report.toText(),
          });
        } catch (error) {
          contacts.add({
            'contact': contact.alias,
            'deviceId': contact.deviceId,
            'error': '$error',
          });
        }
      }
    }
    // Isolated interaction runs start with empty chats. Send the same
    // fixtures as the message test so replies and reactions have targets.
    final seedMessages =
        what == 'messages' || what == 'interactions' || what == 'all';
    if (seedMessages) {
      await _sendMessages(controller, step, request.wait);
    }
    if (what == 'files' || what == 'all') {
      await _sendFiles(controller, step);
    }
    if (seedMessages || what == 'files') {
      // Time for receipts (and files) to come back.
      await Future<void>.delayed(request.wait * 3);
    }
    if (what == 'contacts') {
      await _removeAndAddBack(
        controller,
        step,
        request,
        invites,
        timings,
        authorized: markers == null
            ? null
            : (peer) => isolatedLan() && markers!.renewed(peer),
      );
    }
    if (what == 'calls' && request.group != null) {
      await _callEveryone(controller, step, request, timings);
    }
    if (what == 'burst') {
      if (!burstExpired && steps.every((s) => s['ok'] == true)) {
        downloads = DebugBurstDownloads.start(controller, request, startedAt);
        if (downloads case final active?) cleanup.add(active.close);
      }
      final files = await _burst(
        controller,
        step,
        request.burstFileSizes,
        only,
        awaitLargeFiles: downloads != null,
      );
      progress?.mark(IsolatedMilestone.burstSubmitted);
      await _untilConfirmed(controller, const Duration(minutes: 3), files);
    }
    if (what == 'interactions' || what == 'all') {
      await _interact(controller, step, request.wait);
      await Future<void>.delayed(request.wait * 2);
      // And what the others did meanwhile, so their read marks show too.
      await step('read everything', () async {
        for (final contact in _contacts(controller)) {
          await controller.markConversationRead(contact.deviceId);
        }
        for (final group in _labGroups(controller)) {
          final last = controller
              .messagesForGroup(group.groupId)
              .where((m) => !m.outbound)
              .lastOrNull;
          if (last != null) {
            await controller.markGroupReadThroughMessage(group.groupId, last);
          }
        }
        return null;
      });
    }
    // Done: say so to every contact, over the transport being tested, then
    // stay (answering, taking late receipts) until each has said so too.
    progress?.mark(IsolatedMilestone.actionsEnded);
    final completion = markers;
    if (completion == null) {
      final completingContacts = _contacts(controller);
      contactsToFinish?.addAll(
        completingContacts.map((contact) => contact.deviceId),
      );
      for (final contact in completingContacts) {
        await step('done ${contact.alias}', () async {
          await controller.sendMessage(contact: contact, body: doneBody);
          return null;
        });
      }
    }
    progress?.mark(IsolatedMilestone.lingerStarted);
    final linger = Stopwatch()..start();
    bool allDone() {
      if (what == 'calls') {
        final title = request.expectGroup;
        final group = title == null
            ? null
            : _labGroups(controller).where((g) => g.title == title).firstOrNull;
        if (title != null && group == null) return false;
        final room = group == null
            ? null
            : controller.groupCallService?.roomFor(group.groupId);
        return debugCallPeersDone(
          initialPeers: contactsToFinish!,
          currentPeers: _contacts(controller).map((c) => c.deviceId),
          expected: request.expectContacts,
          messagesFor: controller.messagesFor,
          doneBody: doneBody,
          phaseStarted: phaseStarted,
          owner: group?.ownerDeviceId,
          joinedAt: joinedGroupAt[group?.groupId],
          ownerPresent:
              room?.joined == true &&
              room!.participants.any((p) => p.deviceId == group?.ownerDeviceId),
        );
      }
      bool done(String peer) => controller
          .messagesFor(peer)
          .any((m) => !m.outbound && m.body == doneBody);
      // Late arrivals keep the old current-list behavior; only the phase's
      // established cohort is retained through a temporary removal.
      return (contactsToFinish?.every(done) ?? true) &&
          _contacts(controller).every((contact) => done(contact.deviceId));
    }

    // And until this device's own messages are confirmed: a paced carrier
    // (mail, 50 a minute) is still sending when the others say "done", and
    // stopping then counted queued messages as lost (gate, build 312).
    bool unconfirmed(DeliveryState state) =>
        state == DeliveryState.pending ||
        state == DeliveryState.local ||
        state == DeliveryState.relayed;
    bool ownPending() =>
        _contacts(controller).any(
          (contact) => controller
              .messagesFor(contact.deviceId)
              .any((m) => m.outbound && unconfirmed(m.state)),
        ) ||
        _labGroups(controller).any(
          (group) => controller
              .messagesForGroup(group.groupId)
              .any(
                (m) => m.outbound && m.recipientStates.values.any(unconfirmed),
              ),
        );
    // A peer can send its done marker before we have even seen its last
    // manifest. Keep receiving within the same linger and run deadlines.
    bool inboundPending() =>
        downloads?.pending == true ||
        isolated &&
            (what == 'burst' || what == 'files') &&
            fixture?.inboundComplete(
                  directAvailable: controller.attachmentAvailableLocally,
                  groupAvailable: (id) =>
                      controller.groupFileDownloadState(id) ==
                      GroupFileDownloadState.complete,
                ) !=
                true;
    while (!expired) {
      var remaining = request.linger - linger.elapsed;
      if (runClock != null && limit != null) {
        final available = limit - runClock.elapsed;
        if (available < remaining) remaining = available;
      }
      if (remaining <= Duration.zero) break;
      if (completion != null && completion.pending && isolatedLan()) {
        final peer = completion.take(
          controller.identity,
          controller.contacts,
          remaining: remaining,
        );
        if (peer != null) {
          await step('done ${peer.alias}', () async {
            await controller
                .sendMessage(contact: peer, body: doneBody)
                .timeout(remaining);
            return null;
          });
          continue;
        }
      }
      if (completion?.pending != true &&
          allDone() &&
          !ownPending() &&
          !inboundPending()) {
        break;
      }
      const interval = Duration(milliseconds: 500);
      await Future<void>.delayed(remaining < interval ? remaining : interval);
    }
    if (completion != null) steps.addAll(completion.missingSteps);
    progress?.mark(IsolatedMilestone.lingerEnded);
    // Still in a group call (the others left): leave it, and write down
    // what its audio did.
    if (controller.groupCallService?.active case final room?
        when room.joined && leaving.add(room.callId)) {
      await step('leave group call', () async {
        final entry = _groupCallEntry(controller, room);
        await controller.groupCallService!.leave();
        calls.add(entry);
        return null;
      });
    }
    // A moment for this device's own last receipts to arrive.
    await Future<void>.delayed(request.wait);
    return carriersAtStart;
  }

  // What happened since [from]: the whole run, or one serve phase (whose
  // chats then hold only what was sent or arrived during it).
  Map<String, Object?>? idleActivity;
  Map<String, int>? idleCpu;
  Map<String, Object?> reportFrom(
    ({DateTime at, int steps, int calls, int events}) from, {
    required String what,
    required TransportKind? only,
    required List<Map<String, Object?>> carriersAtStart,
    required List<Map<String, Object?>> contacts,
    required List<Map<String, Object?>> timings,
    String? phase,
    DateTime? idleFrom,
    bool deadlineReached = false,
  }) => {
    'kind': what,
    if (trace != null) 'nostrRoutes': trace.toJson(),
    if (receipts != null) 'receiptTrace': receipts.toJson(),
    'isolatedStorage': ?fixture?.report,
    'isolatedPairing': ?pairing?.report,
    'isolatedOffsetsMs': ?progress?.offsetsMs,
    'fileTimingSchema': 1,
    if (deadlineReached) 'deadlineReached': true,
    'phase': ?phase,
    'build': controller.debugBuildId,
    'deviceId': controller.identity?.deviceId,
    'name': controller.identity?.displayName,
    'nativeIrohStarted': controller.nativeIrohStartedForDiagnostics,
    'startedAt': from.at.toIso8601String(),
    'finishedAt': DateTime.now().toUtc().toIso8601String(),
    'steps': steps.sublist(from.steps),
    'contacts': contacts,
    'onlyTransport': only?.name,
    if (idleFrom != null)
      'idle': {
        'from': idleFrom.toIso8601String(),
        'seconds': request.idle.inSeconds,
      },
    'pairedAfterMs': pairedAfter,
    'pairedAfterInviteMs': pairedAfterInvite,
    'timings': timings,
    'calls': calls.sublist(from.calls),
    'events': events.sublist(from.events),
    // This device's relays in order, and the one it holds a waiting fetch
    // on (on battery, the only one it watches promptly).
    'relays': [
      for (final relay in controller.identity?.configuredRelays ?? const [])
        relay.label,
    ],
    'watchedRelay': controller.watchedRelay?.label,
    'carriers': {'start': carriersAtStart, 'end': carrierReport()},
    'chats': _chatReport(controller, since: phase == null ? null : from.at),
    // Frames drawn and how long the app took with incoming messages, for
    // the release gate (the app's own stutter and latency, not the network).
    'performance': {
      'frames': frameCapture.frames.toJson(),
      'frameCapture': frameCapture.diagnostics(),
      if (phase == null)
        'dartEntryToFirstRasterNotificationUs':
            ?startup?.dartEntryToFirstRasterNotificationUs,
      if (idleFrom != null) 'idleCpu': ?idleCpu,
      if (receipts != null)
        'contactExchanges': ?controller.isolatedContactTimings(receipts),
      if (receipts != null)
        'fileReturns': ?controller.isolatedFileReturns(receipts),
      'handling': controller.envelopeHandling.toJson(),
      'handlingByKind': controller.envelopeKindTimings.toJson(),
      'handlingStages': controller.envelopeStageTimings.toJson(),
      'matchedHandling': controller.envelopeStageTimings.matchedJson(),
    },
    // Timers, wakeups, sockets, rebuilds and log lines: what the app does
    // while idle (the whole run; the idle minutes alone under "idle").
    'activity': {
      ...ActivityCounters.instance.toJson(),
      'idle': ?idleActivity,
    },
    'errorHistory': accounts.redact(controller.exportErrorHistory()),
  };

  final contacts = <Map<String, Object?>>[];
  final timings = <Map<String, Object?>>[];
  List<Map<String, Object?>>? carriersAtStart;
  Future<void> incompleteContacts({bool deadlineReached = false}) =>
      _writeWhole(
        path,
        jsonEncode({
          'kind': request.what,
          'name': request.name,
          'build': controller.debugBuildId,
          'onlyTransport': request.onlyTransport?.name,
          if (deadlineReached) 'deadlineReached': true,
          'steps': [
            ...?markers?.missingSteps,
            {
              'step': 'restored contacts',
              'ok': false,
              'status': 'not-completed',
            },
          ],
        }),
      );
  Future<void> deadlineReport() => _writeWhole(
    path,
    const JsonEncoder.withIndent('  ').convert(
      reportFrom(
        (at: startedAt, steps: 0, calls: 0, events: 0),
        what: request.what,
        only: request.onlyTransport,
        carriersAtStart: carriersAtStart ?? carrierReport(),
        contacts: contacts,
        timings: timings,
        deadlineReached: true,
      ),
    ),
  );
  writeDeadlineReport = () =>
      markers?.owns(controller.identity) == false || markers?.pending == true
      ? incompleteContacts(deadlineReached: true)
      : deadlineReport();
  if (request.what == 'serve') {
    // Every transport as set up: what a phase on all of them goes back to.
    final setUp = controller.identity?.connectivity;
    final done = <String>{};
    final commands = File('$path.cmd');
    // A lab that went away (its script stopped) does not keep this device
    // running for ever.
    var idleSince = DateTime.now();
    while (DateTime.now().difference(idleSince) < LabPhase.maximumIdle) {
      List<String> lines;
      try {
        final text = commands.existsSync() ? await commands.readAsString() : '';
        // A line still being written (no newline yet) waits: "p1 messages"
        // must not run before " lan" is added to it.
        lines = text.split('\n');
        lines.removeLast();
      } catch (_) {
        lines = [];
      }
      final phase = lines
          .map(LabPhase.parse)
          .nonNulls
          .where((phase) => !done.contains(phase.id))
          .firstOrNull;
      if (phase == null) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        continue;
      }
      done.add(phase.id);
      if (phase.kind == 'stop') break;
      final from = (
        at: DateTime.now().toUtc(),
        steps: steps.length,
        calls: calls.length,
        events: events.length,
      );
      final only = phase.only;
      if (setUp != null) {
        await step('phase ${phase.id} on ${only?.name ?? 'all'}', () async {
          await controller.updateGlobalConnectivity(
            only == null
                ? setUp
                : setUp.copyWith(
                    lanEnabled: only == TransportKind.lan,
                    transportPolicies: {
                      for (final kind in TransportKind.values)
                        kind: kind == only
                            ? TransportPolicy.automatic
                            : TransportPolicy.disabled,
                    },
                  ),
          );
          return null;
        });
      }
      running = phase.kind;
      final phaseContacts = <Map<String, Object?>>[];
      final phaseTimings = <Map<String, Object?>>[];
      final carriers = await runPhase(
        phase.kind,
        '$_doneBody ${phase.id}',
        phaseContacts,
        phaseTimings,
        only,
        phaseStarted: from.at,
      );
      running = 'serve';
      observe();
      await _writeWhole(
        '$path.${phase.id}.json',
        const JsonEncoder.withIndent('  ').convert(
          reportFrom(
            from,
            what: phase.kind,
            only: only,
            phase: phase.id,
            carriersAtStart: carriers,
            contacts: phaseContacts,
            timings: phaseTimings,
          ),
        ),
      );
      controller.recordError('test', 'Lab phase ${phase.id} written');
      idleSince = DateTime.now();
    }
    // Every transport back on, as set up: kept lab data starts the next run
    // from there.
    if (setUp != null) {
      await step('transports as set up', () async {
        await controller.updateGlobalConnectivity(setUp);
        return null;
      });
    }
  } else {
    carriersAtStart = await runPhase(
      request.what,
      _doneBody,
      contacts,
      timings,
      request.onlyTransport,
      phaseStarted: startedAt,
    );
  }
  deadlineTimer?.cancel();
  downloads?.close();
  ticker.cancel();
  observe();
  // Without this run's own 250 ms ticker, which would cost what is measured.
  DateTime? idleFrom;
  if (request.idle > Duration.zero) {
    final counters = ActivityCounters.instance;
    final snapshot = counters.snapshot();
    idleFrom = snapshot.at.toUtc();
    idleCpu = await measureDebugIdle(
      request.idle,
      debugRun: controller.debugBuildId != null && ActivityCounters.enabled,
    );
    // Close the idle interval before formatting any part of the report.
    idleActivity = counters.toJson(since: snapshot);
  }
  final completion = markers;
  if (completion != null &&
      (!isolatedLan() ||
          !completion.restored(controller.identity, controller.contacts))) {
    // Keep an explicit failure even when the final roster check would
    // abort reporting. Never export chats from an unexpected profile.
    if (!expired) {
      await publish(incompleteContacts);
    }
    return path;
  }
  checkDirection(group: true, renewed: request.what == 'contacts');
  checkWindowsTrial();
  final report = reportFrom(
    (at: startedAt, steps: 0, calls: 0, events: 0),
    what: request.what,
    only: request.onlyTransport,
    carriersAtStart: carriersAtStart ?? carrierReport(),
    contacts: contacts,
    timings: timings,
    idleFrom: idleFrom,
  );
  await publish(
    () => _writeWhole(path, const JsonEncoder.withIndent('  ').convert(report)),
  );
  controller.recordError(
    'test',
    'Automatic ${request.what} run written to $path',
  );
  return path;
}

List<ContactRecord> _contacts(MessengerController controller) => [
  for (final contact in controller.contacts)
    if (contact.canSendOutbound &&
        contact.deviceId != controller.identity?.deviceId)
      contact,
];

Iterable<GroupRecord> _labGroups(MessengerController controller) =>
    controller.visibleGroups.where(
      (group) =>
          group.title.startsWith('lab-') &&
          group.hasActiveMember(controller.identity?.deviceId ?? ''),
    );

/// The longest any one step of a lab run may take.
const Duration _stepLimit = Duration(minutes: 10);

typedef _Step =
    Future<void> Function(String name, Future<Object?> Function() work);

Future<void> _sendMessages(
  MessengerController controller,
  _Step step,
  Duration wait,
) async {
  final me = controller.identity?.displayName ?? 'lab';
  for (final contact in _contacts(controller)) {
    for (var i = 1; i <= 3; i++) {
      // One at a time, each waited for (at most [wait]): the step's result
      // is how long it took to be confirmed, in ms, or null.
      await step('message ${contact.alias} $i', () async {
        final body = 'lab $i from $me to ${contact.alias}';
        final sentAt = DateTime.now();
        await controller.sendMessage(contact: contact, body: body);
        final until = sentAt.add(wait);
        while (DateTime.now().isBefore(until)) {
          final message = controller
              .messagesFor(contact.deviceId)
              .where((m) => m.outbound && m.body == body)
              .lastOrNull;
          if (message != null &&
              (message.state == DeliveryState.delivered ||
                  message.state == DeliveryState.read)) {
            return DateTime.now().difference(sentAt).inMilliseconds;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        return null;
      });
    }
  }
  for (final group in _labGroups(controller)) {
    for (var i = 1; i <= 3; i++) {
      await step('group message ${group.title} $i', () async {
        await controller.sendGroupMessage(
          groupId: group.groupId,
          body: 'lab $i from $me to ${group.title}',
        );
        return null;
      });
    }
  }
}

IsolatedLabFiles? _fixture(MessengerController controller) {
  if (!const bool.fromEnvironment('CONEST_ISOLATED_LAB')) return null;
  final grant = controller.isolatedLabFiles;
  if (grant == null || !grant.active) {
    throw StateError('Isolated phase expired.');
  }
  return grant;
}

Future<void> _sendFiles(MessengerController controller, _Step step) async {
  const sizes = [64 * 1024, 1024 * 1024, 8 * 1024 * 1024];
  final random = Random();
  Uint8List bytes(int size) {
    final result = Uint8List(size);
    for (var i = 0; i < size; i++) {
      result[i] = random.nextInt(256);
    }
    return result;
  }
  for (final contact in _contacts(controller)) {
    for (final size in sizes) {
      await step('file ${contact.alias} $size', () async {
        if (const bool.fromEnvironment('CONEST_ISOLATED_LAB')) {
          await controller.sendAttachmentSource(
            contact: contact,
            labSource: _fixture(controller),
            source: StagedAttachment(
              id: 'lab-$size',
              bytes: bytes(size),
              sizeBytes: size,
              mimeType: 'application/octet-stream',
              fileName: 'lab-$size.bin',
            ),
          );
        } else {
          await controller.sendAttachment(
            contact: contact,
            bytes: bytes(size),
            fileName: 'lab-$size.bin',
          );
        }
        return null;
      });
    }
  }
  for (final group in _labGroups(controller)) {
    for (final size in sizes) {
      await step('group file ${group.title} $size', () async {
        if (const bool.fromEnvironment('CONEST_ISOLATED_LAB')) {
          await controller.checkLabStaging('lab-$size.bin', size);
        }
        return DebugLabPayload.stage(
          size,
          (source) => source.read(
            (file) => controller.publishGroupFile(
              groupId: group.groupId,
              path: file.path,
              fileName: 'lab-$size.bin',
              mimeType: 'application/octet-stream',
              keepMetadata: true,
            ),
          ),
          random: random,
        );
      });
    }
  }
}

/// What people do with messages, in every chat and lab group: read what
/// came, reply, react, edit, delete for everyone, and cancel a file
/// transfer. Each other device's report shows whether it arrived.
Future<void> _interact(
  MessengerController controller,
  _Step step,
  Duration wait,
) async {
  final me = controller.identity?.displayName ?? 'lab';
  bool inboundLab(ChatMessage message) =>
      !message.outbound && message.body.startsWith('lab ');
  // Until [ready] holds, at most [limit].
  Future<void> until(bool Function() ready, Duration limit) async {
    final end = DateTime.now().add(limit);
    while (!ready() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  bool sent(ChatMessage? message) =>
      message != null && message.state != DeliveryState.pending;

  for (final contact in _contacts(controller)) {
    final peer = contact.deviceId;
    ChatMessage? mine(String body) => controller
        .messagesFor(peer)
        .where((m) => m.outbound && m.body == body)
        .lastOrNull;
    await step('read ${contact.alias}', () async {
      await controller.markConversationRead(peer);
      return null;
    });
    final first = controller.messagesFor(peer).where(inboundLab).firstOrNull;
    if (first != null) {
      await step('reply ${contact.alias}', () async {
        await controller.sendMessage(
          contact: contact,
          body: 'lab reply from $me',
          replyTo: first,
        );
        return null;
      });
      await step('react ${contact.alias}', () async {
        await controller.toggleMessageReaction(
          contact: contact,
          messageId: first.id,
          emoji: '👍',
        );
        return null;
      });
    }
    await step('edit ${contact.alias}', () async {
      await controller.sendMessage(
        contact: contact,
        body: 'lab edit-me from $me',
      );
      final message = mine('lab edit-me from $me')!;
      await controller.editMessage(
        contact: contact,
        messageId: message.id,
        body: 'lab edited from $me',
      );
      return null;
    });
    await step('delete ${contact.alias}', () async {
      final body = 'lab delete-me from $me';
      await controller.sendMessage(contact: contact, body: body);
      // Deleting for everyone needs it sent.
      await until(() => sent(mine(body)), wait);
      await controller.deleteMessage(
        contact: contact,
        messageId: mine(body)!.id,
      );
      return null;
    });
    await step('cancel file ${contact.alias}', () async {
      // Big enough to be still on its way a moment later, even on LAN.
      const size = 128 * 1024 * 1024;
      if (const bool.fromEnvironment('CONEST_ISOLATED_LAB')) {
        await controller.checkLabStaging(
          'lab-cancel.bin',
          size,
          cancelPeer: peer,
        );
      }
      return DebugLabPayload.stage(
        size,
        (source) => source.read((file) async {
          await controller.sendAttachmentSource(
            contact: contact,
            labSource: _fixture(controller),
            source: StagedAttachment(
              id: 'lab-cancel',
              fileName: 'lab-cancel.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: size,
              filePath: file.path,
              presentation: AttachmentPresentation.file,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 300));
          final message = controller
              .messagesFor(peer)
              .where(
                (m) => m.outbound && m.attachment?.fileName == 'lab-cancel.bin',
              )
              .last;
          await controller.cancelAttachmentById(message.attachment!.id);
          return message.state.name;
        }),
      );
    });
  }
  for (final group in _labGroups(controller)) {
    final id = group.groupId;
    ChatMessage? mine(String body) => controller
        .messagesForGroup(id)
        .where((m) => m.outbound && m.body == body)
        .lastOrNull;
    final inbound = controller.messagesForGroup(id).where(inboundLab).toList();
    await step('read ${group.title}', () async {
      if (inbound.isNotEmpty) {
        await controller.markGroupReadThroughMessage(id, inbound.last);
      }
      return inbound.length;
    });
    if (inbound.isNotEmpty) {
      await step('reply ${group.title}', () async {
        await controller.sendGroupMessage(
          groupId: id,
          body: 'lab reply from $me',
          replyTo: inbound.first,
        );
        return null;
      });
      await step('react ${group.title}', () async {
        await controller.toggleGroupReaction(
          groupId: id,
          messageId: inbound.first.id,
          emoji: '👍',
        );
        return null;
      });
    }
    await step('edit ${group.title}', () async {
      await controller.sendGroupMessage(
        groupId: id,
        body: 'lab edit-me from $me',
      );
      await controller.changeGroupMessage(
        groupId: id,
        messageId: mine('lab edit-me from $me')!.id,
        body: 'lab edited from $me',
      );
      return null;
    });
    await step('delete ${group.title}', () async {
      final body = 'lab delete-me from $me';
      await controller.sendGroupMessage(groupId: id, body: body);
      await until(() => sent(mine(body)), wait);
      await controller.changeGroupMessage(
        groupId: id,
        messageId: mine(body)!.id,
        delete: true,
      );
      return null;
    });
  }
}

/// Removes, then adds back, every contact this device added (by the invite
/// it took) and every other member of the lab group it made. The other
/// side's report shows when each change arrived ([runDebugRequest]'s
/// events); this one, how long adding back took until messages could go.
Future<void> _removeAndAddBack(
  MessengerController controller,
  _Step step,
  DebugRunRequest request,
  List<String> invites,
  List<Map<String, Object?>> timings, {
  bool Function(ContactRecord)? authorized,
}) async {
  Future<int?> until(bool Function() ready, Duration limit) async {
    final from = DateTime.now();
    final end = from.add(limit);
    while (!ready()) {
      if (!DateTime.now().isBefore(end)) return null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return DateTime.now().difference(from).inMilliseconds;
  }

  final me = controller.identity?.displayName ?? 'lab';
  for (final (index, code) in invites.indexed) {
    final alias = 'lab-${index + 1}';
    final contact = _contacts(
      controller,
    ).where((contact) => contact.alias == alias).firstOrNull;
    if (contact == null) continue;
    final peer = contact.deviceId;
    await step('remove $alias', () async {
      timings.add({
        'task': 'remove',
        'deviceId': peer,
        'at': DateTime.now().toUtc().toIso8601String(),
      });
      await controller.removeContact(peer);
      return null;
    });
    // Time for the notice to arrive before the contact is asked again.
    await Future<void>.delayed(request.wait);
    await step('add back $alias', () async {
      final askedAt = DateTime.now().toUtc();
      await controller.addContactFromInvite(
        alias: alias,
        payload: code,
        codephrase: '',
      );
      final ms = await until(
        () => _contacts(controller).any((c) => c.deviceId == peer),
        const Duration(minutes: 2),
      );
      timings.add({
        'task': 'add-back',
        'deviceId': peer,
        'at': askedAt.toIso8601String(),
        'ms': ms,
      });
      if (ms == null) throw StateError('$alias not back within 2 min');
      // And a message over the renewed contact.
      final back = _contacts(controller).firstWhere((c) => c.deviceId == peer);
      if (authorized?.call(back) == false) {
        throw StateError('Expected the verified re-added lab contact.');
      }
      final body = 'lab back from $me to $alias';
      await controller.sendMessage(contact: back, body: body);
      final delivered = await until(
        () => controller
            .messagesFor(peer)
            .any(
              (m) =>
                  m.outbound &&
                  m.body == body &&
                  (m.state == DeliveryState.delivered ||
                      m.state == DeliveryState.read),
            ),
        const Duration(minutes: 1),
      );
      timings.add({
        'task': 'message-after-add-back',
        'deviceId': peer,
        'ms': delivered,
      });
      return ms;
    });
  }
  final title = request.group;
  final group = title == null
      ? null
      : _labGroups(
          controller,
        ).where((group) => group.title == title).firstOrNull;
  if (group == null) return;
  final myId = controller.identity?.deviceId;
  for (final memberId in [...group.activeMemberDeviceIds]) {
    if (memberId == myId) continue;
    final contact = _contacts(
      controller,
    ).where((c) => c.deviceId == memberId).firstOrNull;
    if (contact == null) continue;
    await step('remove member ${contact.alias}', () async {
      timings.add({
        'task': 'remove-member',
        'deviceId': memberId,
        'group': group.title,
        'at': DateTime.now().toUtc().toIso8601String(),
      });
      await controller.removeGroupMember(
        groupId: group.groupId,
        memberDeviceId: memberId,
      );
      return null;
    });
    await Future<void>.delayed(request.wait);
    await step('add member back ${contact.alias}', () async {
      timings.add({
        'task': 'add-member',
        'deviceId': memberId,
        'group': group.title,
        'at': DateTime.now().toUtc().toIso8601String(),
      });
      await controller.addGroupMembers(
        groupId: group.groupId,
        members: [contact],
      );
      return null;
    });
  }
}

/// Calls every contact for a minute, one after another, then starts a
/// call in the lab group this device made and stays a minute: how long
/// each took to connect, and each call's audio statistics.
Future<void> _callEveryone(
  MessengerController controller,
  _Step step,
  DebugRunRequest request,
  List<Map<String, Object?>> timings,
) async {
  final length = request.callLength;
  final service = controller.voiceCallService;
  final contacts = _contacts(controller);
  if (service == null || contacts.isEmpty) {
    await step('direct call setup', () async {
      throw StateError('A voice service and lab contacts are required.');
    });
  }
  for (final contact in contacts) {
    if (service == null) break;
    await step('call ${contact.alias}', () async {
      final started = DateTime.now();
      await service.startOutgoing(contact.deviceId);
      final until = started.add(const Duration(seconds: 30));
      while (service.active?.state != VoiceCallState.connected &&
          service.active != null &&
          DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final connected = service.active?.state == VoiceCallState.connected;
      final callId = service.active?.callId;
      final connectMs = connected
          ? DateTime.now().difference(started).inMilliseconds
          : null;
      if (connected) await Future<void>.delayed(length);
      final stats = controller.voiceCallStats;
      await service.end(reason: 'Lab call over');
      timings.add({
        'task': 'call',
        'call': callId,
        'deviceId': contact.deviceId,
        'at': started.toUtc().toIso8601String(),
        'ms': connectMs,
        'stats': stats,
      });
      // The other side writes its own down, then is ready for the next.
      await Future<void>.delayed(request.wait);
      if (!connected) throw StateError('not connected within 30 s');
      return connectMs;
    });
  }
  final group = _labGroups(
    controller,
  ).where((group) => group.title == request.group).firstOrNull;
  final groupCalls = controller.groupCallService;
  if (group == null || groupCalls == null) {
    await step('group call setup', () async {
      throw StateError('A lab group and group call service are required.');
    });
    return;
  }
  await step('group call ${group.title}', () async {
    final started = DateTime.now();
    await controller.joinOrStartGroupCall(group.groupId);
    // The most members seen in it at once (did they find each other?).
    var most = 0;
    final until = DateTime.now().add(length);
    while (DateTime.now().isBefore(until)) {
      most = max(
        most,
        groupCalls.roomFor(group.groupId)?.participants.length ?? 0,
      );
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final room = groupCalls.roomFor(group.groupId);
    final stats = controller.voiceCallStats;
    await groupCalls.leave();
    timings.add({
      'task': 'group-call',
      'groupCall': room?.callId,
      'groupId': group.groupId,
      'group': group.title,
      'at': started.toUtc().toIso8601String(),
      'participants': room?.participants.length,
      'mostParticipants': most,
      'stats': stats,
      if (room != null) 'frames': _groupCallFrames(room),
    });
    if (room == null || most < contacts.length + 1) {
      throw StateError('Some expected participants never joined together.');
    }
    return room.participants.length;
  });
}

typedef _BurstPeer = ({String name, String key, String account});

/// Exercise the same explicit large-file action as the group chat tile.
/// Only the standard, fresh three-device gate arms this for its two peers.
/// Never change a download policy, bypass a reserve, or resume a paused file.
@visibleForTesting
class DebugBurstDownloads {
  DebugBurstDownloads._(
    this.controller,
    this.request,
    this.startedAt,
    this.groupId,
    this.owner,
    this._peers,
  );

  static const size = 50 * 1024 * 1024;
  final MessengerController controller;
  final DebugRunRequest request;
  final DateTime startedAt;
  final String groupId;
  final String owner;
  final Map<String, _BurstPeer> _peers;
  final _offers = <String, String>{};
  bool _closed = false;
  int _accepting = 0;

  static DebugBurstDownloads? start(
    MessengerController controller,
    DebugRunRequest request,
    DateTime startedAt,
  ) {
    if (const bool.fromEnvironment('CONEST_ISOLATED_LAB') ||
        controller.debugBuildId == null ||
        request.what != 'burst' ||
        !request._validAccountRun ||
        !request.approve ||
        request.deadline == null ||
        request.expectContacts != 2 ||
        request.burstFileSizes.where((n) => n == size).length != 1 ||
        (request.onlyTransport != null &&
            request.onlyTransport != TransportKind.iroh)) {
      return null;
    }
    final group = controller.groups.singleOrNull;
    if (group == null) return null;
    final peers = _roster(controller, group);
    if (peers == null) return null;
    final roles = IsolatedLabOrder.values
        .where((order) => order.roles.last == peers[group.ownerDeviceId]?.name)
        .firstOrNull
        ?.roles;
    if (roles == null) return null;
    final position = roles.indexOf(request.name ?? '');
    if (position != request.invites.length ||
        controller.identity?.displayName != request.name ||
        request.group != (position == 2 ? 'lab-all' : null) ||
        request.expectGroup != (position == 2 ? null : 'lab-all')) {
      return null;
    }
    for (final (index, encoded) in request.invites.indexed) {
      final invite = ContactInvite.tryDecodePayload(encoded);
      if (invite == null) return null;
      final peer = peers[invite.deviceId];
      if (peer == null ||
          peer.name != roles[index] ||
          peer.key != invite.signingPublicKeyBase64 ||
          peer.account != invite.accountId) {
        return null;
      }
    }
    return DebugBurstDownloads._(
      controller,
      request,
      startedAt,
      group.groupId,
      group.ownerDeviceId,
      peers,
    );
  }

  static Map<String, _BurstPeer>? _roster(
    MessengerController controller,
    GroupRecord group,
  ) {
    final me = controller.identity;
    final contacts = controller.contacts;
    if (me == null ||
        contacts.length != 2 ||
        group.title != 'lab-all' ||
        group.localRemovedAt != null ||
        group.activeMemberDeviceIds.length != 3) {
      return null;
    }
    final pins = <String, _BurstPeer>{
      me.deviceId: (
        name: me.displayName,
        key: me.signingPublicKeyBase64 ?? '',
        account: me.accountId,
      ),
      for (final c in contacts)
        if (c.canShareOnLink &&
            c.transportIdentityVerifiedAt != null &&
            controller.effectiveMaxAttachmentSizeFor(c) >= size)
          c.deviceId: (
            name: c.displayName,
            key: c.signingPublicKeyBase64 ?? '',
            account: c.accountId,
          ),
    };
    if (pins.length != 3 ||
        !pins.values
            .map((p) => p.name)
            .toSet()
            .containsAll(IsolatedLabOrder.normal.roles) ||
        pins.values.map((p) => p.key).toSet().length != 3 ||
        pins.values.map((p) => p.account).toSet().length != 3) {
      return null;
    }
    for (final id in group.activeMemberDeviceIds) {
      final pin = pins[id];
      final profile = group.memberProfileFor(id);
      if (pin == null ||
          pin.key.isEmpty ||
          pin.account.isEmpty ||
          profile == null ||
          profile.displayName != pin.name ||
          profile.accountId != pin.account ||
          profile.signingPublicKeyBase64 != pin.key) {
        return null;
      }
    }
    return pins;
  }

  bool get pending =>
      !_closed &&
      (_accepting != 0 ||
          _offers.length != 2 ||
          _offers.values.any(
            (id) =>
                controller.groupFileDownloadState(id) !=
                GroupFileDownloadState.complete,
          ));

  void close() => _closed = true;

  bool _current() {
    if (_closed) return false;
    final group = controller.groups.singleOrNull;
    if (group == null ||
        group.groupId != groupId ||
        group.ownerDeviceId != owner ||
        controller.identity?.displayName != request.name ||
        !mapEquals(_peers, _roster(controller, group))) {
      close();
      return false;
    }
    return true;
  }

  void poll(Future<void> Function(String, Future<Object?> Function()) step) {
    if (_closed || _offers.length == 2) return;
    for (final message in controller.messagesForGroup(groupId)) {
      final file = message.groupFile;
      if (file == null || file.sizeBytes != size) continue;
      final peer = _peers[message.senderDeviceId];
      if (peer == null ||
          peer.name == request.name ||
          message.outbound ||
          message.untrusted ||
          message.deleted ||
          message.createdAt.isBefore(startedAt) ||
          message.conversationId != groupId ||
          message.recipientDeviceId != groupId ||
          message.id.isEmpty ||
          message.groupHistoryClaimed ||
          message.groupHistoryEventId != message.id ||
          message.groupHistoryAuthorDeviceId != message.senderDeviceId ||
          file.fileName != 'lab-$size.bin' ||
          file.mimeType != 'application/octet-stream' ||
          file.caption.isNotEmpty ||
          file.voiceMetadata != null ||
          _offers.containsKey(message.senderDeviceId) ||
          _offers.containsValue(message.id)) {
        continue;
      }
      final state = controller.groupFileDownloadState(message.id);
      if (state == GroupFileDownloadState.checking) continue;
      _offers[message.senderDeviceId] = message.id;
      if (state != GroupFileDownloadState.waiting) continue;
      final preference = controller.groupFilePreference(groupId, message.id);
      if (preference.accepted || preference.paused) continue;
      if (!_current()) return;
      _accepting++;
      unawaited(
        step('accept group file ${peer.name} $size', () async {
          if (!_current()) return null;
          final latest = controller.groupFilePreference(groupId, message.id);
          if (latest.accepted || latest.paused ||
              controller.groupFileDownloadState(message.id) !=
                  GroupFileDownloadState.waiting) {
            return null;
          }
          await controller.downloadGroupFile(groupId, message.id);
          return null;
        }).whenComplete(() => _accepting--),
      );
    }
  }
}

/// Twenty messages to every chat and lab group, half a second apart (not
/// waiting for each), then a 1, a 10 and a 50 MB file to each: how long
/// each took shows in its marks ([_chatReport]).
/// A burst message is on its way once it is made; the burst does not wait
/// for a slow route to take it (a phone on a bad network once held the whole
/// run for tens of minutes, past the gate's wait for its report). The send
/// goes on, and its end is logged.
Future<void> _launched(
  MessengerController controller,
  Future<void> send,
) async {
  final finished = send.catchError((Object error) {
    controller.recordError('test', 'Lab burst send failed: $error');
  });
  await finished.timeout(const Duration(milliseconds: 500), onTimeout: () {});
}

/// Record every requested size. Only a fixed transport's hard capability
/// can rule out publication. A missing peer or a failed route still has to
/// surface in the trial, and a skip never supplies a confirmation ID.
@visibleForTesting
Future<String?> debugBurstGroupFile({
  required Future<void> Function(String, Future<Object?> Function()) step,
  required String title,
  required int size,
  required TransportKind? only,
  required Future<String> Function() publish,
}) async {
  String? publication;
  await step('burst group file $title $size', () async {
    if (only != null && !transportCarries(only, fileContentClass(size))) {
      return 'skipped: ${only.name} cannot carry group files of this size';
    }
    publication = await publish();
    return publication;
  });
  return publication;
}

Future<Set<String>> _burst(
  MessengerController controller,
  _Step step,
  List<int> sizes,
  TransportKind? only, {
  required bool awaitLargeFiles,
}) async {
  final groupFiles = <String>{};
  final me = controller.identity?.displayName ?? 'lab';
  for (var i = 1; i <= 20; i++) {
    for (final contact in _contacts(controller)) {
      await step('burst ${contact.alias} $i', () async {
        await _launched(
          controller,
          controller.sendMessage(
            contact: contact,
            body: 'lab burst $i from $me to ${contact.alias}',
          ),
        );
        return null;
      });
    }
    for (final group in _labGroups(controller)) {
      await step('burst ${group.title} $i', () async {
        await _launched(
          controller,
          controller.sendGroupMessage(
            groupId: group.groupId,
            body: 'lab burst $i from $me to ${group.title}',
          ),
        );
        return null;
      });
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  final random = Random();
  for (final size in sizes) {
    if (const bool.fromEnvironment('CONEST_ISOLATED_LAB')) {
      await controller.checkLabStaging('lab-$size.bin', size);
    }
    await DebugLabPayload.stage(size, (source) async {
      for (final contact in _contacts(controller)) {
        await step(
          'burst file ${contact.alias} $size',
          () => source.read((file) async {
            // Over what the routes in use carry (50 MB over a relay): not a
            // failure of the app, nothing to send.
            if (size > controller.effectiveMaxAttachmentSizeFor(contact)) {
              return 'skipped: over the size the routes in use carry';
            }
            await controller.sendAttachmentSource(
              contact: contact,
              labSource: _fixture(controller),
              source: StagedAttachment(
                id: 'lab-burst-$size',
                fileName: 'lab-$size.bin',
                mimeType: 'application/octet-stream',
                sizeBytes: size,
                filePath: file.path,
                presentation: AttachmentPresentation.file,
              ),
            );
            return null;
          }),
        );
      }
      for (final group in _labGroups(controller)) {
        final id = await debugBurstGroupFile(
          step: step,
          title: group.title,
          size: size,
          only: only,
          publish: () => source.read(
            (file) => controller.publishGroupFile(
              groupId: group.groupId,
              path: file.path,
              fileName: 'lab-$size.bin',
              mimeType: 'application/octet-stream',
              keepMetadata: true,
            ),
          ),
        );
        // Iroh announcements schedule a later history pull. A premature done
        // can retire the receiver before that pull. Take only successful
        // publications in this phase, with automatic or explicit acceptance.
        if (id != null &&
            (only == TransportKind.iroh &&
                    size < GroupFileManifest.onlineAutoDownloadLimit ||
                awaitLargeFiles && size == DebugBurstDownloads.size) &&
            groupFiles.length < DebugFileTimings.maxMessages) {
          groupFiles.add(id);
        }
      }
    }, random: random);
  }
  return groupFiles;
}

/// A single confirmation budget shared by the burst texts and files.
Future<void> _untilConfirmed(
  MessengerController controller,
  Duration limit,
  Set<String> groupFiles,
) async {
  bool done() =>
      !groupFiles.any(controller.debugGroupFilePending) &&
      _contacts(controller).every(
        (contact) => controller
            .messagesFor(contact.deviceId)
            .where((m) => m.outbound && m.body.startsWith('lab burst'))
            .every(
              (m) =>
                  m.state == DeliveryState.delivered ||
                  m.state == DeliveryState.read ||
                  m.state == DeliveryState.failed,
            ),
      );
  final end = DateTime.now().add(limit);
  while (!done() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

/// Each carrier's state: ready or not, and its last error.
List<Map<String, Object?>> _carrierReport(
  MessengerController controller,
  _LabAccounts accounts,
) => [
  for (final status in controller.carrierStatuses)
    {
      'kind': status.kind.name,
      'ready': status.ready,
      if (status.lastError case final error?) 'error': accounts.redact(error),
    },
  if (controller.matrixStatus case final matrix?)
    {
      'kind': 'matrix',
      'ready': matrix.signedIn && matrix.syncing,
      if (matrix.lastError case final error?) 'error': accounts.redact(error),
    },
];

/// Sent to every contact when this device's tests are over.
const String _doneBody = 'lab-done';

/// Leaving while others remain exposes an idle invitation with the same
/// call ID. The next poll must not reopen that call after taking its stats.
@visibleForTesting
bool debugClaimGroupInvitation({
  required String? localDeviceId,
  required String startedBy,
  required String callId,
  required bool joinedBefore,
  required bool leaving,
  required Set<String> attempts,
}) =>
    localDeviceId != null &&
    startedBy != localDeviceId &&
    !joinedBefore &&
    !leaving &&
    attempts.add(callId);

/// The caller signals completion only after leaving the group. The other
/// answerers send their markers before the calls start. Use local receipt
/// times for both, since a remote timestamp cannot identify this run.
@visibleForTesting
bool debugCallPeersDone({
  required Set<String> initialPeers,
  required Iterable<String> currentPeers,
  required int expected,
  required List<ChatMessage> Function(String) messagesFor,
  required String doneBody,
  required DateTime phaseStarted,
  required String? owner,
  required DateTime? joinedAt,
  required bool ownerPresent,
}) {
  final peers = currentPeers.toSet();
  if (peers.isEmpty ||
      peers.length < expected ||
      !peers.containsAll(initialPeers) ||
      ownerPresent) {
    return false;
  }
  if (owner != null &&
      (!peers.contains(owner) ||
          joinedAt == null ||
          joinedAt.isBefore(phaseStarted))) {
    return false;
  }
  return peers.every((peer) {
    final since = peer == owner ? joinedAt! : phaseStarted;
    return messagesFor(peer).any(
      (m) =>
          !m.outbound &&
          !m.deleted &&
          !m.untrusted &&
          m.senderDeviceId == peer &&
          m.body == doneBody &&
          m.receivedAt?.isBefore(since) == false,
    );
  });
}

/// Structured route timing for lab reports. Old traces have no local receipt time.
@visibleForTesting
Map<String, Object?> debugRouteTraceForTesting(RouteTrace trace, ChatMessage message) => {
  'route': trace.route.name,
  'mark': trace.mark.name,
  'ms': trace.at.difference(message.createdAt).inMilliseconds,
  if (trace.signedAt != null) 'signedReceiptAt': trace.signedAt!.toUtc().toIso8601String(),
  if (message.outbound && trace.observedAt != null)
    'senderReceiptMs': trace.observedAt!.difference(message.createdAt).inMilliseconds,
  'device': ?(trace.deviceId ?? trace.receiptDeviceId),
};

/// What came of every lab message and file, per chat.
List<Map<String, Object?>> _chatReport(
  MessengerController controller, {
  DateTime? since,
}) {
  Map<String, Object?> describe(ChatMessage message) => {
    'id': message.id,
    'outbound': message.outbound,
    'body': message.body,
    'file': message.attachment?.fileName ?? message.groupFile?.fileName,
    'state': message.state.name,
    'route': message.route?.name,
    'routes': [
      for (final trace in message.routeTrace)
        '${trace.route.name}:${trace.mark.name}',
    ],
    // When each mark came, in ms after the message was written; for one
    // that came in, when it arrived (both clocks: they are NTP-synced).
    'timeline': [
      for (final trace in message.routeTrace)
        '${trace.route.name}:${trace.mark.name}'
            '+${trace.at.difference(message.createdAt).inMilliseconds}',
    ],
    // The same, by recipient (group members), for the summary's timings.
    'traces': [
      for (final trace in message.routeTrace)
        debugRouteTraceForTesting(trace, message),
    ],
    'bytes': ?(message.attachment?.sizeBytes ?? message.groupFile?.sizeBytes),
    // A file that came in: whether all of it is here (the release gate
    // counts files that never finished).
    if (!message.outbound && message.attachment != null)
      'available': controller.attachmentAvailableLocally(
        message.attachment!.id,
      ),
    if (!message.outbound && message.groupFile != null)
      'available':
          controller.groupFileDownloadState(message.id) ==
          GroupFileDownloadState.complete,
    if (!message.outbound)
      'arrivedAt': message.arrivedAt.toUtc().toIso8601String(),
    'recipients': {
      for (final entry in message.recipientStates.entries)
        entry.key: entry.value.name,
    },
    if (message.attachment != null || message.groupFile != null) ...{
      if (message.groupFile case final manifest?) ...{
        'fileAuthorDeviceId': message.senderDeviceId,
        if (message.outbound)
          'groupFileReceipts': controller.debugGroupFileConfirmations(message.id)
        else
          'verifiedDataRoute': ?controller.debugGroupFileDataRoute(
            message.id,
            manifest.pieceHashes.length,
          ),
      },
      'fileTimingClockQuality': message.outbound
          ? 'sender-local-wall-clock'
          : 'receiver-wall-clock; sender-offset provenance unavailable',
      if (!message.outbound)
        'fileCompletionMs': controller.debugFileCompletionMs(message.id),
      if (!message.outbound)
        'fileReturnControls': ?controller.debugFileReturnControls(message),
      if (message.outbound) ...{
        'fileConfirmationExpected': message.groupFile != null
            ? message.recipientStates.length
            : 1,
        'fileConfirmationsMs': controller.debugFileConfirmationMs(message.id),
      },
    },
    if (message.isEdited) 'edited': true,
    if (message.replyToMessageId != null) 'replyTo': message.replyToMessageId,
    if (message.reactions.isNotEmpty)
      'reactions': {
        for (final entry in message.reactions.entries)
          entry.key: entry.value.length,
      },
    'at': message.createdAt.toUtc().toIso8601String(),
  };
  bool isLab(ChatMessage message) =>
      (message.body.startsWith('lab ') ||
          (message.attachment?.fileName ?? message.groupFile?.fileName ?? '')
              .startsWith('lab-')) &&
      (since == null ||
          !(message.outbound ? message.createdAt : message.arrivedAt).isBefore(
            since,
          ));
  return [
    for (final contact in _contacts(controller))
      {
        'contact': contact.alias,
        'deviceId': contact.deviceId,
        // The carriers this device knows an address of theirs on (kinds
        // only): a carrier without one cannot reach them.
        'carriers': [
          for (final kind in TransportKind.values)
            if (kind.isCarrier && contact.carrierAddress(kind) != null)
              kind.name,
        ],
        'messages': [
          for (final message in controller.messagesFor(contact.deviceId))
            if (isLab(message)) describe(message),
        ],
      },
    for (final group in _labGroups(controller))
      {
        'group': group.title,
        'groupId': group.groupId,
        'messages': [
          for (final message in controller.messagesForGroup(group.groupId))
            if (isLab(message)) describe(message),
        ],
      },
  ];
}

/// Links this device and another lab device into one account (see
/// [DebugRunRequest.linkFrom]); returns the code both showed.
Future<String> _linkLabDevices(
  MessengerController controller,
  DebugRunRequest request,
  String path,
) async {
  final deadline = DateTime.now().add(
    request.serve > Duration.zero ? request.serve : const Duration(minutes: 5),
  );
  Future<void> until(bool Function() done, String what) async {
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('Waited too long for $what.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  if (request.linkFrom case final text?) {
    await controller.startLinkFromQrCode(text);
  } else {
    await _writeWhole('$path.link', await controller.startLinkAsNewDevice());
  }
  await until(() => controller.linkCode != null, 'the code');
  final code = controller.linkCode!;
  await _writeWhole('$path.code', code);
  final peer = File('$path.peer-code');
  await until(peer.existsSync, "the other device's code");
  if ((await peer.readAsString()).trim() != code) {
    controller.cancelLink();
    throw StateError('The two devices show different codes.');
  }
  await controller.confirmLinkCode();
  await until(() => controller.linkState == LinkState.linked, 'the link');
  return code;
}

/// Whole or not at all: a script waiting for the file never reads half.
Future<void> _writeWhole(String path, String text) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  final temporary = File('$path.tmp');
  await temporary.writeAsString(text, flush: true);
  await temporary.rename(file.path);
}

/// What a group call's audio and frames did on this device, read before it
/// leaves (leaving closes the audio and the room).
Map<String, Object?> _groupCallEntry(
  MessengerController controller,
  GroupCallRoom room,
) => {
  'groupCall': room.callId,
  'group': room.groupId,
  'at': DateTime.now().toUtc().toIso8601String(),
  'stats': controller.voiceCallStats,
  'frames': _groupCallFrames(room),
};

Map<String, Object?> _groupCallFrames(GroupCallRoom room) => {
  'scope': 'audio-payloads-v1',
  'sent': Map.of(room.framesSent),
  'heard': Map.of(room.framesHeard),
  'trouble': Map.of(room.frameTrouble),
  'authorityChanges': room.authorityChanges,
  'term': room.term,
  'coordinator': room.coordinator,
};

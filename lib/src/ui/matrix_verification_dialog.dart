import '../app_locales.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import '../matrix_service.dart';
import 'route_visibility.dart';

/// Follows one interactive verification between two sessions of the same
/// Matrix account: waits for the other side, shows the seven emojis to
/// compare, and reports the result.
class MatrixVerificationDialog extends StatefulWidget {
  const MatrixVerificationDialog({
    super.key,
    required this.client,
    required this.expectedSession,
    this.ownerCurrent,
    required this.userId,
    required this.flowId,
    required this.weStarted,
    this.startDelay = const Duration(seconds: 2),
    this.otherName,
  });

  /// Set when verifying another person (their name), rather than another
  /// session of this account.
  final String? otherName;

  final MatrixClientService client;

  /// Login that started the request, captured before opening the dialog.
  final Object? expectedSession;

  /// An old client can remain signed in after its UI owner is replaced.
  final bool Function()? ownerCurrent;
  final String userId;
  final String flowId;

  /// The side that requested verification starts the emoji comparison once
  /// the other side is ready.
  final bool weStarted;

  /// How long the requesting side waits for the other to start the emoji
  /// comparison before starting it.
  final Duration startDelay;

  @override
  State<MatrixVerificationDialog> createState() =>
      _MatrixVerificationDialogState();
}

class _MatrixVerificationDialogState extends State<MatrixVerificationDialog> {
  late final MatrixVerificationDialog _flow;
  StreamSubscription<Map<String, dynamic>>? _events;
  Timer? _start;
  bool _retired = false;
  List<({String symbol, String description})> _emojis = const [];
  late String _status = 'Waiting for $_other…';

  String get _other => widget.otherName ?? 'your other session';
  bool _finished = false;
  bool _busy = false;
  bool _confirmed = false;
  bool _comparisonStarted = false;

  bool get _sameLogin =>
      _flow.expectedSession != null &&
      identical(_flow.expectedSession, _flow.client.sessionIncarnation) &&
      (_flow.ownerCurrent?.call() ?? true);
  bool get _current => mounted && !_retired && _sameLogin;

  @override
  void initState() {
    super.initState();
    _flow = widget;
    if (!_sameLogin) {
      _retired = true;
      return;
    }
    _flow.client.addListener(_changed);
    _events = _flow.client.verificationEvents.listen(_handle, onDone: _changed);
  }

  @override
  void didUpdateWidget(MatrixVerificationDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.client, _flow.client) ||
        !identical(widget.expectedSession, _flow.expectedSession) ||
        widget.userId != _flow.userId ||
        widget.flowId != _flow.flowId ||
        widget.weStarted != _flow.weStarted) {
      _retire();
    }
  }

  void _changed() {
    if (!mounted || _retired || _sameLogin) return;
    _retire();
    setState(() {});
  }

  void _handle(Map<String, dynamic> event) {
    if (!_current ||
        _finished ||
        event['type'] != 'verification' ||
        event['flowId'] != _flow.flowId ||
        (event['userId'] != null && event['userId'] != _flow.userId)) {
      return;
    }
    switch (event['state']) {
      case 'ready':
        if (_flow.weStarted && !_comparisonStarted && _start == null) {
          setState(() => _status = 'Starting emoji comparison…');
          // Element may start the comparison itself; starting at the same
          // moment makes one side give way, so leave it a moment first.
          _start = Timer(widget.startDelay, () {
            if (!_current || _comparisonStarted || _finished) return;
            unawaited(
              _flow.client
                  .startEmojiVerification(_flow.userId, _flow.flowId)
                  .catchError((Object error) {
                    if (!_comparisonStarted) _fail('$error');
                  }),
            );
          });
        }
      case 'started':
        _start?.cancel();
        _comparisonStarted = true;
      case 'emojis':
        _start?.cancel();
        _comparisonStarted = true;
        setState(() {
          _emojis = [
            for (final emoji in (event['emojis'] as List? ?? const []))
              if (emoji is Map)
                (
                  symbol: emoji['symbol'] as String? ?? '?',
                  description: emoji['description'] as String? ?? '',
                ),
          ];
          _status =
              'Do these emojis appear on the screen of $_other, in the '
              'same order?';
        });
      case 'done':
        _start?.cancel();
        setState(() {
          _finished = true;
          _emojis = const [];
          _status = widget.otherName == null
              ? 'Verified. This session can now read your encrypted '
                    'messages and is trusted by your other sessions.'
              : 'Verified. Your chats with ${widget.otherName} show as '
                    'verified, and a change of their keys will be flagged.';
        });
      case 'cancelled':
        _fail(event['reason'] as String? ?? 'Verification was cancelled.');
    }
  }

  void _fail(String reason) {
    if (!_current || _finished) return;
    _start?.cancel();
    setState(() {
      _finished = true;
      _emojis = const [];
      _status = 'Not verified: $reason';
    });
  }

  Future<void> _answer(Object comparison, {required bool match}) async {
    if (!_current ||
        _busy ||
        _confirmed ||
        _finished ||
        _emojis.isEmpty ||
        !identical(_emojis, comparison) ||
        !allContainingRoutesCurrent(context)) {
      return;
    }
    setState(() => _busy = true);
    try {
      await _flow.client.confirmVerification(
        _flow.userId,
        _flow.flowId,
        match: match,
      );
      if (!_current || _finished || !identical(_emojis, comparison)) return;
      if (!match) _fail('the emojis did not match.');
      if (match) {
        // The other side may never confirm: Cancel stays available.
        setState(() {
          _confirmed = true;
          _status = 'Waiting for $_other to confirm…';
        });
      }
    } catch (error) {
      if (identical(_emojis, comparison)) _fail('$error');
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  void _retire() {
    if (_retired) return;
    _retired = true;
    _start?.cancel();
    _flow.client.removeListener(_changed);
    unawaited(_events?.cancel());
    _emojis = const [];
    if (!_finished && _sameLogin) {
      unawaited(
        _flow.client
            .cancelVerification(_flow.userId, _flow.flowId)
            .catchError((Object _) {}),
      );
    }
  }

  @override
  void dispose() {
    _retire();
    super.dispose();
  }

  void _close() {
    if (mounted && allContainingRoutesCurrent(context)) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_current) {
      return AlertDialog(
        content: Text(l10nOf(context).uiUnavailable2C9C1F),
        actions: [
          TextButton(
            onPressed: _close,
            child: Text(l10nOf(context).actionClose),
          ),
        ],
      );
    }
    final comparison = _emojis;
    return AlertDialog(
      title: Text(
        widget.otherName == null
            ? l10nOf(context).uiVerifyThisSessionB5065C
            : l10nOf(
                context,
              ).uiVerifyValue1B6B79((widget.otherName).toString()),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_status),
          if (_emojis.isNotEmpty) ...[
            const SizedBox(height: 16),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final emoji in _emojis)
                  SizedBox(
                    width: 64,
                    child: Column(
                      children: [
                        Text(
                          emoji.symbol,
                          style: const TextStyle(fontSize: 32),
                        ),
                        Text(
                          emoji.description,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
          if (!_finished && (_emojis.isEmpty || _confirmed)) ...[
            const SizedBox(height: 16),
            const CircularProgressIndicator(),
          ],
        ],
      ),
      actions: [
        if (_emojis.isNotEmpty && !_finished && !_confirmed) ...[
          TextButton(
            onPressed: _busy ? null : () => _answer(comparison, match: false),
            child: Text(l10nOf(context).uiTheyDonTMatch27EF0C),
          ),
          FilledButton(
            onPressed: _busy ? null : () => _answer(comparison, match: true),
            child: Text(l10nOf(context).uiTheyMatch6FB8EB),
          ),
        ] else
          TextButton(
            onPressed: _close,
            child: Text(
              _finished
                  ? l10nOf(context).actionClose
                  : l10nOf(context).actionCancel,
            ),
          ),
      ],
    );
  }
}

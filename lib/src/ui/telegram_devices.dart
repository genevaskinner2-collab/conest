import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_devices.dart';
import 'route_visibility.dart';

class TelegramDevicesScreen extends StatefulWidget {
  const TelegramDevicesScreen({
    super.key,
    required this.devices,
    required this.session,
    required this.current,
  });
  final TelegramDevices devices;
  final Listenable session;
  final bool Function() current;
  @override
  State<TelegramDevicesScreen> createState() => _TelegramDevicesScreenState();
}

class _TelegramDevicesScreenState extends State<TelegramDevicesScreen> {
  List<TelegramDevice> _rows = const [];
  DialogRoute<bool>? _prompt;
  bool _busy = false;
  bool _error = false;
  bool _stale = false;
  bool get _current =>
      mounted && !_stale && widget.devices.current && widget.current();
  bool get _visible {
    final state = WidgetsBinding.instance.lifecycleState;
    return _current &&
        (state == null || state == AppLifecycleState.resumed) &&
        allContainingRoutesCurrent(context);
  }

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
    _load();
  }

  void _closePrompt() {
    final route = _prompt;
    if (route == null) return;
    _prompt = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    _closePrompt();
    super.dispose();
  }

  void _changed() {
    if (!mounted || _stale || _current) return;
    _closePrompt();
    setState(() {
      _stale = true;
      _rows = const [];
    });
  }

  Future<void> _load({TelegramDevice? confirmed}) async {
    if (!_current || _busy) return;
    setState(() {
      _busy = true;
      _error = false;
    });
    try {
      if (confirmed != null) {
        final accepted = await widget.devices.signOutConfirmed(
          confirmed,
          stillCurrent: () => _visible,
        );
        if (!mounted || !_current) return;
        if (!accepted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10nOf(context).uiUnavailable2C9C1F)),
          );
        }
      }
      final rows = await widget.devices.refresh();
      if (_current) _rows = rows;
    } catch (_) {
      if (_current) {
        _rows = const [];
        _error = true;
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _title(TelegramDevice item) =>
      item.model.isEmpty ? l10nOf(context).uiDeviceA5A74A : item.model;
  String _details(TelegramDevice item) {
    final local = MaterialLocalizations.of(context);
    final active = item.lastActive.toLocal();
    final time = local.formatTimeOfDay(TimeOfDay.fromDateTime(active));
    return [
      if (item.local) l10nOf(context).uiThisDeviceFA5A6D,
      if (item.application.isNotEmpty) item.application,
      if (item.platform.isNotEmpty) item.platform,
      '${local.formatMediumDate(active)} $time',
    ].join(' · ');
  }

  Future<void> _ask(TelegramDevice item) async {
    if (!_visible ||
        item.local ||
        !_rows.contains(item) ||
        _busy ||
        _prompt != null) {
      return;
    }
    final labels = l10nOf(context);
    void answer(BuildContext dialog, bool ok) {
      if (_current &&
          dialog.mounted &&
          _prompt?.isCurrent == true &&
          identical(ModalRoute.of(dialog), _prompt)) {
        Navigator.pop(dialog, ok);
      }
    }

    final name = _title(item);
    final details = _details(item);
    final prompt = DialogRoute<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text('Telegram · ${labels.telegramLogOut}'),
        content: Text('$name\n$details'),
        actions: [
          TextButton(
            onPressed: () => answer(context, false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          FilledButton(
            key: const ValueKey('telegram-confirm-device-logout'),
            onPressed: () => answer(context, true),
            child: Text(labels.telegramLogOut),
          ),
        ],
      ),
    );
    _prompt = prompt;
    final answerValue = await Navigator.push(context, prompt);
    if (!identical(_prompt, prompt)) return;
    _prompt = null;
    if (answerValue == true && _visible && _rows.contains(item)) {
      await _load(confirmed: item);
    }
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    return Scaffold(
      appBar: AppBar(
        title: Text('Telegram · ${labels.uiDevicesDF485C}'),
        actions: [
          IconButton(
            tooltip: labels.devicesSyncRefresh,
            icon: const Icon(Icons.refresh),
            onPressed: _busy || !_current
                ? null
                : () {
                    if (_visible) _load();
                  },
          ),
        ],
      ),
      body: !_current
          ? Center(child: Text(labels.telegramStaleTarget))
          : _busy
          ? const Center(child: CircularProgressIndicator())
          : _error
          ? Center(
              child: TextButton.icon(
                icon: const Icon(Icons.refresh),
                label: Text(labels.uiRetry9F5CD8),
                onPressed: () {
                  if (_visible) _load();
                },
              ),
            )
          : ListView.builder(
              itemCount: _rows.length,
              itemBuilder: (context, index) {
                final item = _rows[index];
                return ListTile(
                  leading: Icon(
                    item.local
                        ? Icons.verified_user_outlined
                        : Icons.devices_other_outlined,
                  ),
                  title: Text(_title(item)),
                  subtitle: Text(_details(item)),
                  trailing: item.local
                      ? null
                      : IconButton(
                          tooltip: labels.telegramLogOut,
                          icon: const Icon(Icons.logout),
                          onPressed: () => _ask(item),
                        ),
                );
              },
            ),
    );
  }
}

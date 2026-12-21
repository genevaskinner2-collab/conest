import 'dart:async';

import 'package:conest/src/matrix_service.dart';
import 'package:flutter_test/flutter_test.dart';

const _session = {'userId': '@me:example.org', 'deviceId': 'D'};
const _room = '!room:example.org';

class _Native implements MatrixNativeApi {
  final stream = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final profile = Completer<Map<String, dynamic>>();
  final forgetting = Completer<void>();
  final forgotten = Completer<void>();
  int lookups = 0;

  @override
  Stream<Map<String, dynamic>> get events => stream.stream;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    switch (op) {
      case 'restore':
        return parameters['session']! as Map<String, dynamic>;
      case 'start_sync':
      case 'rooms':
      case 'logout':
        return {};
      case 'member':
        expect(parameters, {'roomId': _room, 'userId': _session['userId']});
        lookups++;
        return profile.future;
      case 'forget':
        forgetting.complete();
        await forgotten.future;
        return {};
      default:
        throw StateError('Unexpected operation: $op');
    }
  }

  void refresh() => stream.add({
    'type': 'session',
    'session': {..._session, 'accessToken': 'refreshed'},
  });
}

void main() {
  late _Native api;
  late MatrixClientService service;
  late List<Map<String, dynamic>?> saved;

  setUp(() async {
    api = _Native();
    saved = [];
    service = MatrixClientService(
      api: api,
      store: () async => (path: 'store', passphrase: 'fixture'),
      onSession: (value) async => saved.add(value),
    );
    addTearDown(api.stream.close);
    addTearDown(service.dispose);
    await service.restore(_session);
  });

  for (final event in [
    {'type': 'session_revoked'},
    {'type': 'sync_error', 'error': 'M_UNKNOWN_TOKEN'},
  ]) {
    test('${event['type']} retires previews before cleanup finishes', () async {
      final pending = service.previewOwnProfile(_room);
      final signedOut = Completer<void>();
      service.addListener(() {
        if (service.state == MatrixClientState.signedOut) signedOut.complete();
      });
      api.stream.add(event);
      await api.forgetting.future;
      api.refresh();
      api.profile.complete({'displayName': 'Stale'});
      expect(await pending, isNull);
      expect(await service.previewOwnProfile(_room), isNull);
      expect(await service.displayName(_room, _session['userId']!), isNull);
      expect(api.lookups, 1);
      expect(saved, [_session]);

      api.forgotten.complete();
      await signedOut.future;
      api.refresh();
      expect(saved, [_session, null]);
      expect(service.session, isNull);
      expect(await service.previewOwnProfile(_room), isNull);
    });
  }

  test('a late refresh cannot replace the same user’s new device', () async {
    const next = {'userId': '@me:example.org', 'deviceId': 'NEW'};
    await service.signOut();
    await service.restore(next);
    final pending = service.previewOwnProfile(_room);
    api.refresh();
    expect(service.session, next);
    expect(saved, [_session, null, next]);
    api.profile.complete({'displayName': 'Current'});
    expect((await pending)?.displayName, 'Current');
  });

  test('a refresh needs both matching user and device IDs', () {
    for (final stale in [
      {'userId': '@other:example.org', 'deviceId': 'D'},
      {'userId': _session['userId']},
      {'deviceId': 'D'},
    ]) {
      api.stream.add({'type': 'session', 'session': stale});
      expect(service.session, _session);
      expect(saved, [_session]);
    }
  });

  test('a valid refresh keeps a pending preview usable', () async {
    final pending = service.previewOwnProfile(_room);
    api.refresh();
    api.profile.complete({'displayName': 'Me', 'avatarUrl': 'mxc://x/photo'});
    expect(await pending, (displayName: 'Me', avatarUrl: 'mxc://x/photo'));
    expect(saved.last?['accessToken'], 'refreshed');
  });

  test('a new login with the same ID cannot inherit a preview', () async {
    final pending = service.previewOwnProfile(_room);
    await service.signOut();
    await service.restore(_session);
    api.profile.complete({'displayName': 'Old'});
    expect(await pending, isNull);
    expect(service.signedIn, isTrue);
  });
}

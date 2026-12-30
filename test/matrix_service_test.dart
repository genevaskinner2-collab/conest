import 'dart:async';
import 'dart:io';

import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/matrix_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeApi implements MatrixNativeApi {
  final requests = <(String, Map<String, Object?>)>[];
  final responses = <String, List<Map<String, dynamic>>>{};
  final failures = <String, List<Object>>{};
  final gates = <String, Completer<void>>{};
  final heldRooms = <Completer<Map<String, dynamic>>>[];
  final heldPages = <Completer<Map<String, dynamic>>>[];
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  void respond(String op, Map<String, dynamic> value) =>
      responses.putIfAbsent(op, () => []).add(value);

  void emit(Map<String, dynamic> event) => _events.add(event);

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    requests.add((op, parameters));
    if (op == 'rooms' && heldRooms.isNotEmpty) {
      return heldRooms.removeAt(0).future;
    }
    if (op == 'messages' && heldPages.isNotEmpty) {
      return heldPages.removeAt(0).future;
    }
    await gates[op]?.future;
    final failure = failures[op];
    if (failure != null && failure.isNotEmpty) throw failure.removeAt(0);
    final queued = responses[op];
    if (queued != null && queued.isNotEmpty) {
      return queued.length == 1 ? queued.first : queued.removeAt(0);
    }
    return const {};
  }

  Iterable<String> get ops => requests.map((request) => request.$1);
  Map<String, Object?> last(String op) =>
      requests.lastWhere((request) => request.$1 == op).$2;
}

Map<String, dynamic> _message(String id, String body, int ts) => {
  'event_id': id,
  'type': 'm.room.message',
  'sender': '@b:x',
  'origin_server_ts': ts,
  'content': {'msgtype': 'm.text', 'body': body},
};

void main() {
  late _FakeApi api;
  late MatrixClientService service;
  final sessions = <Map<String, dynamic>?>[];
  final toDevice = <Map<String, dynamic>>[];

  setUp(() {
    api = _FakeApi();
    sessions.clear();
    toDevice.clear();
    service = MatrixClientService(
      api: api,
      store: () async => (path: '/store', passphrase: 'secret'),
      onSession: (session) async => sessions.add(session),
      onToDevice: toDevice.add,
    );
    addTearDown(service.dispose);
  });

  for (final relogin in [false, true]) {
    test('late room response after sign-out${relogin ? ' and re-login' : ''} is ignored', () async {
      api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
      api.respond('rooms', {'rooms': [{'roomId': '!new:x', 'name': 'Current'}]});
      await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
      final gate = Completer<Map<String, dynamic>>();
      api.heldRooms.add(gate);
      final old = service.refreshRooms();
      await Future<void>.delayed(Duration.zero);
      await service.signOut(force: true);
      if (relogin) {
        await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
      }
      gate.complete({'rooms': [{'roomId': '!old:x', 'name': 'Old account'}]});
      await old;
      expect(service.room('!old:x'), isNull);
      expect(service.room('!new:x') != null, relogin);
    });
  }

  const pair = {
    'roomId': '!dm:x',
    'direct': true,
    'directTargets': ['@b:x'],
    'encrypted': true,
    'members': 2,
  };

  Future<void> startPair({bool legacy = false}) async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('start_sync', legacy ? {} : {'directHandoffs': 1});
    api.respond('rooms', {'rooms': [pair]});
    api.respond('prepare_direct', {'roomId': '!dm:x'});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
  }

  test('Matrix handoff binds room and recipient with no generic fallback', () async {
    await startPair();
    api.respond('send_direct', {'eventId': r'$sent'});
    final ready = await service.prepareDirectHandoff('@b:x');
    expect(api.last('prepare_direct'), {'userId': '@b:x'});
    await ready.send('hello');
    expect(api.last('send_direct'), {
      'roomId': '!dm:x', 'userId': '@b:x', 'body': 'hello',
    });
    await expectLater(ready.send('again'), throwsStateError);
    final stale = await service.prepareDirectHandoff('@b:x');
    api.failures['send_direct'] = [StateError('membership changed')];
    await expectLater(stale.send('private'), throwsStateError);
    await expectLater(stale.send('private'), throwsStateError);
    expect(api.ops.where((op) => op == 'send_direct'), hasLength(2));
    expect(api.ops, isNot(contains('send_raw')));
    expect(api.ops, isNot(contains('send_message')));
    expect(api.ops, isNot(contains('create_dm')));
  });

  test('Matrix handoff rejects legacy routing while room chat works', () async {
    await startPair(legacy: true);
    await expectLater(service.prepareDirectHandoff('@b:x'), throwsStateError);
    expect(api.ops, isNot(contains('prepare_direct')));
    expect(api.ops, isNot(contains('create_dm')));
    api.respond('send_raw', {'eventId': r'$sent'});
    expect(await service.sendText('!dm:x', 'ordinary'), r'$sent');
  });

  test('Matrix handoff checks the refreshed pair and membership before sending', () async {
    await startPair();
    await expectLater(service.prepareDirectHandoff('@a:x'), throwsStateError);
    await expectLater(service.prepareDirectHandoff('@other:x'), throwsStateError);
    final ready = await service.prepareDirectHandoff('@b:x');
    for (final changed in [
      {'encrypted': false},
      {'direct': false},
      {'public': true},
      {'members': 3},
      {'directTargets': ['@b:x', '@c:x']},
      {'directTargets': ['@other:x']},
      {'invited': true},
    ]) {
      api.responses['rooms'] = [
        {'rooms': [{...pair, ...changed}]},
      ];
      await expectLater(service.prepareDirectHandoff('@b:x'), throwsStateError);
    }
    api.responses['rooms'] = [{'rooms': [pair]}];
    await service.refreshRooms();
    await expectLater(ready.send('after rejoin'), throwsStateError);
    final previous = await service.prepareDirectHandoff('@b:x');
    await service.signOut();
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    await expectLater(previous.send('after login'), throwsStateError);
    expect(api.ops, isNot(contains('send_direct')));
  });

  test('Matrix handoff verification remains bound to one room', () async {
    await startPair();
    api.respond('verify_user', {'flowId': 'flow'});
    expect(await service.verifyUser('@b:x', roomId: '!dm:x'), 'flow');
    expect(api.last('verify_user'), {'userId': '@b:x', 'roomId': '!dm:x'});
    await expectLater(service.verifyUser('@b:x', roomId: '!else:x'), throwsStateError);
    await expectLater(service.verifyUser('@c:x', roomId: '!dm:x'), throwsStateError);
    api.responses['rooms'] = [{'rooms': [{...pair, 'members': 3}]}];
    await service.refreshRooms();
    await expectLater(service.verifyUser('@b:x', roomId: '!dm:x'), throwsStateError);
    expect(api.ops.where((op) => op == 'verify_user'), hasLength(1));
  });

  Future<Object> historyLogin() async {
    api.respond('login_password', {
      'userId': '@a:x',
      'deviceId': 'd',
      'accessToken': 't',
    });
    api.respond('start_sync', {'recentHistory': 1});
    api.respond('rooms', {
      'rooms': [pair],
    });
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
    await Future<void>.delayed(Duration.zero);
    return service.roomIncarnation('!dm:x')!;
  }

  Map<String, dynamic> synced(List<Map<String, dynamic>> events) => {
    'roomId': '!dm:x',
    'owner': '@a:x',
    'membership': r'$join',
    'events': events,
  };

  test(
    'Matrix recent history stays separate from live rooms and disappears after a redaction',
    () async {
      final membership = await historyLogin();
      final cursor = service.hasOlder('!dm:x');
      final message = _message(r'$sent', 'private message', 1);
      api.respond('recent_history', synced([message]));
      final snapshot = await service.recentHistory('!dm:x', membership);
      expect(snapshot.messages.single.body, 'private message');
      expect(api.last('recent_history'), {'owner': '@a:x', 'roomId': '!dm:x'});
      expect(service.timeline('!dm:x').isEmpty, isTrue);
      expect(service.hasOlder('!dm:x'), cursor);
      expect(api.ops, isNot(contains('read_receipt')));
      api.emit({
        'type': 'timeline',
        'roomId': '!dm:x',
        'events': [
          {
            'event_id': r'$cut',
            'type': 'm.room.redaction',
            'redacts': r'$sent',
          },
        ],
      });
      await Future<void>.delayed(Duration.zero);
      expect(snapshot.current, isFalse);
      expect(snapshot.messages, isEmpty);
      final after = await service.recentHistory('!dm:x', membership);
      expect(after.current, isTrue);
      expect(after.messages, isEmpty);
    },
  );

  test(
    'Matrix recent history cannot replay a removed replacement or another account',
    () async {
      final membership = await historyLogin();
      final first = _message(r'$first', 'original', 1);
      final edit = {
        ..._message(r'$edit', 'edited', 2),
        'content': {
          'm.new_content': {'msgtype': 'm.text', 'body': 'replacement'},
          'm.relates_to': {'rel_type': 'm.replace', 'event_id': r'$first'},
        },
      };
      final data = synced([first, edit]);
      api.responses['recent_history'] = [
        {...data, 'owner': '@other:x'},
        {...data, 'roomId': '!other:x'},
        synced([
          {...first, 'room_id': '!other:x'},
        ]),
        data,
      ];
      for (var i = 0; i < 3; i++) {
        await expectLater(
          service.recentHistory('!dm:x', membership),
          throwsStateError,
        );
      }
      final before = await service.recentHistory('!dm:x', membership);
      expect(before.messages.single.body, 'replacement');
      api.emit({
        'type': 'timeline',
        'roomId': '!dm:x',
        'events': [
          {
            'event_id': r'$cut',
            'type': 'm.room.redaction',
            'redacts': r'$edit',
          },
        ],
      });
      await Future<void>.delayed(Duration.zero);
      expect(before.messages, isEmpty);
      final after = await service.recentHistory('!dm:x', membership);
      expect(after.messages.single.body, 'original');
      await service.signOut(force: true);
      expect(after.messages, isEmpty);
    },
  );

  test(
    'Matrix recent history discards an account switch and older libraries keep live messages',
    () async {
      final membership = await historyLogin();
      final gate = api.gates['recent_history'] = Completer<void>();
      api.respond('recent_history', synced([_message(r'$old', 'old', 1)]));
      final late = service.recentHistory('!dm:x', membership);
      await service.signOut(force: true);
      api.responses['start_sync'] = [{}];
      await startPair(legacy: true);
      gate.complete();
      await expectLater(late, throwsStateError);
      expect(service.supportsRecentHistory, isFalse);
      await expectLater(
        service.recentHistory('!dm:x', service.roomIncarnation('!dm:x')!),
        throwsStateError,
      );
      expect(api.ops.where((op) => op == 'recent_history'), hasLength(1));
      expect(service.timeline('!dm:x').isEmpty, isTrue);
    },
  );

  test(
    'Matrix recent cache removal requires the current account and reviewed room',
    () async {
      final membership = await historyLogin();
      api.respond('recent_history', synced([_message(r'$sent', 'message', 1)]));
      api.respond('clear_recent_history', {'cleared': '!dm:x'});
      final old = await service.recentHistory('!dm:x', membership);
      final current = await service.recentHistory('!dm:x', membership);
      await expectLater(old.clearCache(), throwsStateError);
      expect(api.ops, isNot(contains('clear_recent_history')));
      await current.clearCache();
      expect(current.messages, isEmpty);
      expect(api.last('clear_recent_history'), {
        'owner': '@a:x',
        'roomId': '!dm:x',
        'membership': r'$join',
      });
      await expectLater(current.clearCache(), throwsStateError);
      final stale = await service.recentHistory('!dm:x', membership);
      await service.signOut(force: true);
      await expectLater(stale.clearCache(), throwsStateError);
      expect(api.ops.where((op) => op == 'clear_recent_history'), hasLength(1));
    },
  );

  const invite = {
    'owner': '@a:x',
    'roomId': '!group:x',
    'userId': '@new:y',
    'membership': r'$join',
  };
  const reviewed = {
    ...invite,
    'history': 'shared',
    'encrypted': true,
    'prior': null,
  };
  const inviteRoom = {'roomId': '!group:x', 'encrypted': true};
  const inviteRoster = {
    ...inviteRoom,
    'owner': '@a:x',
    'membership': r'$join',
    'partial': true,
    'rows': [
      {'userId': '@b:x'},
    ],
    'known': 1,
  };
  Future<MatrixRoster> invitationRoster({bool modern = true}) async {
    api.respond('login_password', {
      'userId': '@a:x',
      'deviceId': 'd',
      'accessToken': 't',
    });
    api.respond('start_sync', {'roomMembers': 1});
    api.respond('rooms', {
      'rooms': [inviteRoom],
    });
    api.respond('room_members', {
      ...inviteRoster,
      if (modern) 'inviteMember': 1,
    });
    api.respond('review_invite', reviewed);
    api.respond('invite_member', {...invite, 'invited': true});
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
    final roster = service.openRoster(
      '!group:x',
      service.roomIncarnation('!group:x')!,
    );
    expect(roster.canInvite, isFalse);
    await roster.read();
    return roster;
  }

  test(
    'Matrix invitation requires an exact single-use review and user ID',
    () async {
      final roster = await invitationRoster();
      expect(roster.canInvite, isTrue);
      for (final id in ['@a:x', '@b:x', '#other:x', '']) {
        await expectLater(roster.reviewInvite(id), throwsStateError);
      }
      expect(api.ops, isNot(contains('review_invite')));
      final plan = await roster.reviewInvite(' @new:y ');
      expect(api.last('review_invite'), invite);
      expect(plan.encrypted, isTrue);
      expect(plan.history, 'shared');
      expect(api.ops, isNot(contains('invite_member')));
      final gate = api.gates['invite_member'] = Completer<void>();
      final sending = plan.send();
      await expectLater(plan.send(), throwsStateError);
      await expectLater(roster.reviewInvite('@new:y'), throwsStateError);
      expect(api.last('invite_member'), {...invite, 'review': reviewed});
      gate.complete();
      await sending;
      await expectLater(plan.send(), throwsStateError);
      expect(api.ops.where((op) => op == 'invite_member'), hasLength(1));
    },
  );

  test(
    'Matrix invitation rejects changed membership, target, encryption and stale confirmation',
    () async {
      final roster = await invitationRoster();
      for (final change in [
        {'owner': '@another:x'},
        {'userId': '@other:y'},
        {'roomId': '!other:x'},
        {'membership': r'$other'},
        {'history': 'unrecognized'},
        {'encrypted': false},
      ]) {
        api.responses['review_invite'] = [
          {...reviewed, ...change},
        ];
        await expectLater(roster.reviewInvite('@new:y'), throwsStateError);
      }
      api.responses['review_invite'] = [reviewed];
      final old = await roster.reviewInvite('@new:y');
      final last = await roster.reviewInvite('@new:y');
      await expectLater(old.send(), throwsStateError);
      await roster.read();
      await expectLater(last.send(), throwsStateError);
      final current = await roster.reviewInvite('@new:y');
      api.responses['rooms'] = [
        {
          'rooms': [
            {
              ...inviteRoom,
              'directTargets': ['@b:x'],
            },
          ],
        },
      ];
      await service.refreshRooms();
      expect(roster.canInvite, isFalse);
      await expectLater(current.send(), throwsStateError);
      expect(api.ops, isNot(contains('invite_member')));
    },
  );

  test(
    'Matrix invitation cannot retry an interrupted submission or survive logout',
    () async {
      final roster = await invitationRoster();
      final pending = await roster.reviewInvite('@new:y');
      api.failures['invite_member'] = [StateError('reply lost')];
      await expectLater(pending.send(), throwsStateError);
      await expectLater(pending.send(), throwsStateError);
      final gate = api.gates['review_invite'] = Completer<void>();
      final old = roster.reviewInvite('@new:y');
      await service.signOut(force: true);
      gate.complete();
      await expectLater(old, throwsStateError);
      expect(api.ops.where((op) => op == 'invite_member'), hasLength(1));
    },
  );

  test(
    'Matrix invitation stays unavailable for an older roster provider',
    () async {
      final roster = await invitationRoster(modern: false);
      expect(roster.canInvite, isFalse);
      await expectLater(roster.reviewInvite('@new:y'), throwsStateError);
      expect(api.ops, isNot(contains('review_invite')));
    },
  );

  const memberList = {
    'roomId': '!group:x',
    'owner': '@a:x',
    'membership': r'$join',
    'partial': true,
    'known': 73,
    'next': '@b:x',
    'rows': [
      {'userId': '@a:x', 'creator': true},
      {'userId': '@b:x', 'name': 'Bee', 'power': 10},
    ],
  };

  const group = {'roomId': '!group:x'};
  Future<MatrixRoster> openMembers() async {
    api.respond('login_password', {
      'userId': '@a:x',
      'deviceId': 'd',
      'accessToken': 't',
    });
    api.respond('start_sync', {'roomMembers': 1});
    api.respond('rooms', {
      'rooms': [group, pair],
    });
    api.respond('room_members', memberList);
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
    return service.openRoster('!group:x', service.roomIncarnation('!group:x')!);
  }

  test(
    'Matrix roster pages are local and bound to the reviewed membership',
    () async {
      final roster = await openMembers();
      await roster.read(query: ':x');
      expect(api.last('room_members'), {
        'owner': '@a:x',
        'roomId': '!group:x',
        'query': ':x',
      });
      expect(roster.members.first.creator, isTrue);
      expect(roster.members.last.name, 'Bee');
      expect(roster.members.last.power, 10);
      expect(roster.partial, isTrue);
      expect(roster.known, 73);
      expect(api.ops, isNot(contains('user_verified')));
      await expectLater(
        roster.checkIdentity(roster.members.first),
        throwsStateError,
      );
      final old = roster.members.last;
      api.responses['room_members'] = [
        {
          ...memberList,
          'next': null,
          'rows': [
            {'userId': '@c:x'},
          ],
        },
        {...memberList, 'membership': r'$replacement'},
        {...memberList, 'owner': '@other:x'},
        {...memberList, 'roomId': '!different:x'},
        {
          ...memberList,
          'rows': [
            {'userId': '@a:x'},
            {'userId': '@a:x'},
          ],
        },
      ];
      await roster.read(query: ':x', after: roster.next);
      expect(api.last('room_members'), {
        'owner': '@a:x',
        'roomId': '!group:x',
        'query': ':x',
        'after': '@b:x',
        'membership': r'$join',
      });
      expect(roster.members.single.userId, '@c:x');
      await expectLater(roster.checkIdentity(old), throwsStateError);
      for (var i = 0; i < 4; i++) {
        await expectLater(roster.read(), throwsStateError);
        expect(roster.members, isEmpty);
      }
      expect(api.ops, isNot(contains('create_dm')));
    },
  );

  final checkedMembers = {
    ...memberList,
    'openDirect': 1,
    'rows': [
      {'userId': '@b:x', 'memberEvent': r'$bob'},
    ],
  };
  const existingChat = {
    'owner': '@a:x',
    'roomId': '!group:x',
    'userId': '@b:x',
    'chatId': '!dm:x',
  };

  test(
    'Matrix roster shortcut checks the selected member and one existing encrypted destination',
    () async {
      final roster = await openMembers();
      api.responses['room_members'] = [memberList, checkedMembers];
      await roster.read();
      final old = roster.members.last;
      final chat = roster.privateChat(old)!;
      expect(roster.canOpen(old, chat), isFalse);
      await expectLater(roster.openDirect(old, chat), throwsStateError);
      expect(api.ops, isNot(contains('open_roster_chat')));
      await roster.read();
      final selected = roster.members.single;
      expect(roster.canOpen(selected, chat), isTrue);
      api.responses['open_roster_chat'] = [
        {...existingChat, 'userId': '@wrong:x'},
        {...existingChat, 'chatId': '!wrong:x'},
        {...existingChat, 'roomId': '!wrong:x'},
        {...existingChat, 'owner': '@other:x'},
        existingChat,
      ];
      for (var i = 0; i < 4; i++) {
        await expectLater(roster.openDirect(selected, chat), throwsStateError);
      }
      final opened = await roster.openDirect(selected, chat);
      expect(api.last('open_roster_chat'), {
        ...existingChat,
        'membership': r'$join',
        'memberEvent': r'$bob',
      });
      expect(opened.current(service), isTrue);
      expect(opened.roomId, '!dm:x');
      api.responses['rooms'] = [
        {
          'rooms': [
            group,
            {...pair, 'members': 3},
          ],
        },
        {
          'rooms': [group, pair],
        },
      ];
      await service.refreshRooms();
      expect(opened.current(service), isFalse);
      await service.signOut(force: true);
      expect(opened.current(service), isFalse);
      expect(api.ops, isNot(contains('create_dm')));
      expect(api.ops, isNot(contains('invite_member')));
    },
  );

  test(
    'Matrix roster shortcut never follows a stale room through delayed admission',
    () async {
      final roster = await openMembers();
      api.responses['room_members'] = [checkedMembers];
      await roster.read();
      final member = roster.members.single;
      final chat = roster.privateChat(member)!;
      api.respond('open_roster_chat', existingChat);
      final gate = api.gates['open_roster_chat'] = Completer<void>();
      final open = roster.openDirect(member, chat);
      api.responses['rooms'] = [
        {
          'rooms': [group],
        },
        {
          'rooms': [group, pair],
        },
      ];
      await service.refreshRooms();
      await service.refreshRooms();
      gate.complete();
      await expectLater(open, throwsStateError);
      await expectLater(roster.openDirect(member, chat), throwsStateError);
      expect(api.ops.where((op) => op == 'open_roster_chat'), hasLength(1));
      expect(api.ops, isNot(contains('create_dm')));
    },
  );

  test(
    'Matrix roster verification requires one existing encrypted chat',
    () async {
      final roster = await openMembers();
      await roster.read();
      final selected = roster.members.last;
      api.respond('user_verified', {'verified': false, 'crossSigning': true});
      api.respond('verify_user', {'flowId': 'confirmed'});
      expect((await roster.checkIdentity(selected)).crossSigning, isTrue);
      expect(api.last('user_verified'), {'userId': '@b:x'});
      final chat = roster.privateChat(selected)!;
      expect(await roster.verify(selected, chat), 'confirmed');
      expect(api.last('verify_user'), {'roomId': '!dm:x', 'userId': '@b:x'});
      api.responses['rooms'] = [
        {
          'rooms': [
            group,
            pair,
            {...pair, 'roomId': '!other:x'},
          ],
        },
        {
          'rooms': [
            group,
            {...pair, 'encrypted': false},
          ],
        },
        {
          'rooms': [group],
        },
        {
          'rooms': [group, pair],
        },
      ];
      for (var i = 0; i < 3; i++) {
        await service.refreshRooms();
        expect(roster.privateChat(selected), isNull);
        await expectLater(roster.verify(selected, chat), throwsStateError);
      }
      await service.refreshRooms();
      expect(roster.privateChat(selected), isNotNull);
      await expectLater(roster.verify(selected, chat), throwsStateError);
      expect(api.ops.where((op) => op == 'verify_user'), hasLength(1));
      expect(api.ops, isNot(contains('create_dm')));
    },
  );

  test('Matrix roster discards a late page after a room change', () async {
    final roster = await openMembers();
    final gate = api.gates['room_members'] = Completer<void>();
    final loading = roster.read();
    await expectLater(roster.read(), throwsStateError);
    api.responses['rooms'] = [
      {
        'rooms': [pair],
      },
      {
        'rooms': [group, pair],
      },
    ];
    await service.refreshRooms();
    await service.refreshRooms();
    gate.complete();
    await expectLater(loading, throwsStateError);
    expect(roster.members, isEmpty);
    await expectLater(roster.read(), throwsStateError);
    expect(api.ops.where((op) => op == 'room_members'), hasLength(1));
  });

  test('Matrix roster hides controls on an older native library', () async {
    await startPair(legacy: true);
    expect(service.supportsRoomMembers, isFalse);
    await expectLater(
      Future.sync(
        () => service.openRoster('!dm:x', service.roomIncarnation('!dm:x')!),
      ),
      throwsStateError,
    );
    expect(api.ops, isNot(contains('room_members')));
  });

  test('Matrix departure requires the same reviewed joined membership', () async {
    const answer = {
      'roomId': '!dm:x', 'owner': '@a:x', 'membership': r'$join',
      'lastMember': true, 'public': false,
    };
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('start_sync', {'reviewedLeave': 1});
    api.respond('rooms', {'rooms': [pair]});
    api.respond('review_leave', answer);
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final first = service.roomIncarnation('!dm:x')!;
    await expectLater(service.leave('!dm:x'), throwsStateError);
    expect(api.ops, isNot(contains('leave')));
    final stale = await service.reviewLeave('!dm:x', first);
    api.responses['rooms'] = [{'rooms': []}, {'rooms': [pair]}];
    await service.refreshRooms();
    await service.refreshRooms();
    await expectLater(service.leaveJoinedRoom(stale), throwsStateError);
    await expectLater(service.reviewLeave('!dm:x', first), throwsStateError);
    expect(api.ops, isNot(contains('leave_joined')));
    final membership = service.roomIncarnation('!dm:x')!;
    api.responses['review_leave'] = [{...answer, 'owner': '@b:x'}, answer];
    await expectLater(service.reviewLeave('!dm:x', membership), throwsStateError);
    final current = await service.reviewLeave('!dm:x', membership);
    expect(current.lastMember, isTrue);
    expect(current.public, isFalse);
    api.responses['rooms'] = [{'rooms': []}];
    await service.leaveJoinedRoom(current);
    await expectLater(service.leaveJoinedRoom(current), throwsStateError);
    expect(api.last('leave_joined'), {'roomId': '!dm:x', 'review': answer});
    expect(api.ops.where((op) => op == 'leave_joined'), hasLength(1));
    expect(service.room('!dm:x'), isNull);
  });

  test('Matrix departure keeps legacy decline separate from joined leave', () async {
    await startPair(legacy: true);
    expect(service.canLeaveRoom, isFalse);
    await expectLater(service.reviewLeave('!dm:x', service.roomIncarnation('!dm:x')!), throwsStateError);
    expect(api.ops, isNot(contains('review_leave')));
    api.responses['rooms'] = [
      {'rooms': [{...pair, 'invited': true}]},
      {'rooms': []},
    ];
    await service.refreshRooms();
    await service.leave('!dm:x');
    expect(api.last('leave'), {'roomId': '!dm:x'});
    expect(service.room('!dm:x'), isNull);
  });

  for (final encrypted in [true, false]) {
    test('Matrix private room reviews are consumed once, encrypted=$encrypted', () async {
      final identity = {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'};
      final details = {'owner': '@a:x', 'name': 'Room', 'invite': ['@b:x', '@c:y']};
      api.respond('login_password', identity);
      api.respond('start_sync', {'privateRooms': 1});
      api.respond('rooms', {'rooms': []});
      api.respond('review_group', details);
      api.respond('create_group', {'roomId': '!new:x'});
      await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
      final old = await service.reviewPrivateRoom('Room', '@b:x\n@c:y');
      await service.signOut();
      await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
      await expectLater(service.createPrivateRoom(old), throwsStateError);
      expect(api.ops, isNot(contains('create_group')));
      final plan = await service.reviewPrivateRoom(' Room ', '@b:x\n\n @c:y ');
      expect(api.last('review_group'), details);
      expect(plan.name, 'Room');
      expect(plan.invitees, ['@b:x', '@c:y']);
      api.responses['rooms'] = [
        {'rooms': [{'roomId': '!new:x', 'name': 'Room', 'encrypted': encrypted}]},
      ];
      final gate = api.gates['create_group'] = Completer<void>();
      final creation = service.createPrivateRoom(plan);
      await expectLater(service.createPrivateRoom(plan), throwsStateError);
      expect(api.last('create_group'), details);
      gate.complete();
      if (encrypted) {
        expect(await creation, '!new:x');
      } else {
        await expectLater(creation, throwsStateError);
      }
      await expectLater(service.createPrivateRoom(plan), throwsStateError);
      expect(api.ops.where((op) => op == 'create_group'), hasLength(1));
    });
  }

  const typingRoom = '!chat:x';
  const typingReview = {
    'owner': '@me:x',
    'roomId': typingRoom,
    'membership': r'$joined',
    'refreshAfterMs': 3200,
  };

  Future<Object> typingLogin({bool modern = true}) async {
    api.respond('login_password', {
      'userId': '@me:x',
      'deviceId': 'd',
      'accessToken': 'fixture',
    });
    api.respond('rooms', {
      'rooms': [
        {'roomId': typingRoom, 'name': 'Chat'},
      ],
    });
    api.respond('start_sync', modern ? {'shareTyping': 1} : {});
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'me',
      password: 'p',
    );
    return service.roomIncarnation(typingRoom)!;
  }

  test(
    'Matrix typing starts only on user input, coalesces, then stops behind a pending start',
    () async {
      final membership = await typingLogin();
      api.respond('review_typing', typingReview);
      final editor = await service.shareTyping(typingRoom, membership);
      expect(api.ops, isNot(contains('share_typing')));
      final gate = api.gates['share_typing'] = Completer<void>();
      api.respond('share_typing', {'typing': true});
      api.respond('share_typing', {'typing': false});
      expect(editor.edited(false), isNull);
      final first = editor.edited(true)!;
      for (var i = 0; i < 1000; i++) {
        expect(editor.edited(true), isNull);
      }
      editor.stop();
      editor.close();
      expect(api.ops.where((op) => op == 'share_typing'), hasLength(1));
      expect(api.last('share_typing'), {
        'owner': '@me:x',
        'roomId': typingRoom,
        'membership': r'$joined',
        'typing': true,
      });
      gate.complete();
      await first;
      expect(api.ops.where((op) => op == 'share_typing'), hasLength(2));
      expect(api.last('share_typing')['typing'], isFalse);
      expect(editor.edited(true), isNull);
    },
  );

  test(
    'Matrix typing stale rooms cannot restart or stop a different membership',
    () async {
      final membership = await typingLogin();
      api.respond('review_typing', {...typingReview, 'owner': '@other:x'});
      api.respond('review_typing', {...typingReview, 'roomId': '!other:x'});
      api.respond('review_typing', {...typingReview, 'refreshAfterMs': 1});
      api.respond('review_typing', typingReview);
      for (var i = 0; i < 3; i++) {
        await expectLater(
          service.shareTyping(typingRoom, membership),
          throwsStateError,
        );
      }
      final editor = await service.shareTyping(typingRoom, membership);
      api.respond('share_typing', {'typing': true});
      expect(await editor.edited(true), isTrue);
      expect(editor.edited(true), isNull);
      api.responses['rooms'] = [
        {'rooms': []},
        {
          'rooms': [
            {'roomId': typingRoom, 'name': 'Chat'},
          ],
        },
      ];
      await service.refreshRooms();
      await service.refreshRooms();
      editor.stop();
      editor.close();
      await expectLater(
        service.shareTyping(typingRoom, membership),
        throwsStateError,
      );
      expect(api.ops.where((op) => op == 'share_typing'), hasLength(1));
    },
  );

  test('Matrix typing sharing is off on older clients', () async {
    final membership = await typingLogin(modern: false);
    expect(service.supportsTypingShare, isFalse);
    await expectLater(
      service.shareTyping(typingRoom, membership),
      throwsStateError,
    );
    expect(api.ops, isNot(contains('review_typing')));
    expect(api.ops, isNot(contains('share_typing')));
  });

  test('Matrix typing snapshots expire with the room membership', () async {
    const room = '!room:x';
    final rows = [{'roomId': room, 'name': 'Room'}];
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': rows});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final notices = <List<String>>[];
    final watcher = service.typingNotifications(room, service.roomIncarnation(room)!).listen(notices.add);
    addTearDown(watcher.cancel);
    api.emit({'type': 'sync', 'typing': {'!other:x': ['@b:x']}});
    api.emit({'type': 'sync', 'typing': {room: ['@one:x']}});
    api.emit({'type': 'sync', 'typing': {room: []}});
    await Future<void>.delayed(Duration.zero);
    expect(notices, [['@one:x'], []]);
    api.responses['rooms'] = [{'rooms': []}, {'rooms': rows}];
    await service.refreshRooms();
    await service.refreshRooms();
    api.emit({'type': 'sync', 'typing': {room: ['@other:x']}});
    await Future<void>.delayed(Duration.zero);
    expect(notices, hasLength(2));
  });

  test('Matrix room priority follows native order and one membership', () async {
    const favorite = MatrixRoomPriority.favorite;
    const low = MatrixRoomPriority.low;
    const room = '!room:x';
    final rows = [
      {'roomId': room, 'name': 'Room', 'priority': 'favorite', 'alias': '#Useful:x', 'public': true},
      {'roomId': '!other:x', 'priority': 'low', 'unread': 99},
    ];
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'roomOrder': 1, 'rooms': rows});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final first = service.orderedRooms.first;
    expect(first.priority, favorite);
    expect(first.public, isTrue);
    expect(first.matches('#useful'), isTrue);
    expect(first.matches('!room:x'), isTrue);
    expect(first.matches('#other'), isFalse);
    final owner = service.roomIncarnation(room)!;
    final gate = api.gates['room_priority'] = Completer<void>();
    final update = service.setRoomPriority(room, owner, favorite, low);
    await expectLater(service.setRoomPriority(room, owner, favorite, low), throwsStateError);
    expect(api.last('room_priority'), {'roomId': room, 'expected': 'favorite', 'priority': 'low'});
    gate.complete();
    await update;
    // The local view still reflects the last SDK sync.
    expect(service.room(room)!.priority, favorite);
    api.responses['rooms'] = [
      {'roomOrder': 1, 'rooms': [{...rows.first, 'priority': 'low'}]},
      {'roomOrder': 1, 'rooms': []},
      {'roomOrder': 1, 'rooms': rows},
    ];
    await service.refreshRooms();
    expect(service.room(room)!.priority, low);
    await expectLater(service.setRoomPriority(room, owner, favorite, low), throwsStateError);
    await service.refreshRooms();
    await service.refreshRooms();
    await expectLater(service.setRoomPriority(room, owner, favorite, low), throwsStateError);
    expect(api.ops.where((op) => op == 'room_priority'), hasLength(1));
  });

  test('older room response cannot overwrite a newer refresh', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': []});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final old = Completer<Map<String, dynamic>>();
    final current = Completer<Map<String, dynamic>>();
    api.heldRooms.addAll([old, current]);
    final first = service.refreshRooms();
    final second = service.refreshRooms();
    current.complete({'rooms': [{'roomId': '!new:x', 'name': 'New'}]});
    await second;
    old.complete({'rooms': [{'roomId': '!old:x', 'name': 'Old'}]});
    await first;
    expect(service.room('!new:x'), isNotNull);
    expect(service.room('!old:x'), isNull);
  });

  const restored = <String, dynamic>{
    'userId': '@person:example.test',
    'deviceId': 'one',
    'homeserver': 'https://example.test/',
    'store': 'profile',
    'accessToken': 'initial',
  };

  const unread = {
    'roomId': '!r:x',
    'name': 'Room',
    'unread': 1,
    'members': 2,
    'direct': true,
    'directTargets': ['@b:x'],
  };
  Future<MatrixClientService> alerts(
    List<(String, bool, bool)> shown,
    List<String> removed, {
    bool modern = true,
    bool roomAlerts = false,
    bool Function()? allowed,
    Completer<void>? platform,
    Future<void> Function(Map<String, dynamic>?)? save,
  }) async {
    final client = MatrixClientService(
      api: api,
      store: () async => (path: '/store', passphrase: 'fixture'),
      onSession: save ?? (data) async => sessions.add(data),
      notificationsAllowed: allowed ?? () => true,
      showNotification: (token, silent, group) async {
        shown.add((token, silent, group));
        await platform?.future;
      },
      dismissNotification: (token) async => removed.add(token),
    );
    addTearDown(client.dispose);
    api.respond('restore', restored);
    api.respond(
      'start_sync',
      modern ? {'notifications': 1, if (roomAlerts) 'roomAlerts': 1} : {},
    );
    api.respond('rooms', {
      'rooms': [unread],
    });
    await client.restore(restored);
    return client;
  }

  Future<void> announce(
    String id, {
    bool limited = false,
    String? sender,
    int? revision,
  }) async {
    api.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'limited': limited,
      'notice': {'eventId': id, 'silent': true, 'alertRevision': ?revision},
      'events': [
        {..._message(id, 'private', 1), 'sender': ?sender},
      ],
    });
    await Future<void>.delayed(Duration.zero);
  }

  const roomAlertReview = {
    'owner': '@person:example.test',
    'roomId': '!r:x',
    'mode': 'matrix',
    'revision': 1,
    'membership': r'$joined',
  };

  test(
    'Matrix departure sync only retires alerts for departed rooms',
    () async {
      final shown = <(String, bool, bool)>[];
      final removed = <String>[];
      final client = await alerts(shown, removed);
      api.responses['rooms'] = [
        {
          'roomOrder': 1,
          'rooms': [
            {'roomId': '!other:x'},
            {...unread, 'unread': 0},
            {'roomId': '!third:x', 'unread': 9},
          ],
        },
      ];
      await client.refreshRooms();
      await client.setNotificationsEnabled(client.sessionIncarnation!, true);
      await announce(r'$new');
      final token = shown.single.$1;
      final membership = client.roomIncarnation('!r:x')!;
      api.emit({
        'type': 'sync',
        'leftRooms': ['!other:x'],
      });
      await Future<void>.delayed(Duration.zero);
      expect(removed, isEmpty);
      expect(client.roomIncarnation('!r:x'), same(membership));
      expect(client.orderedRooms.map((r) => r.roomId), ['!r:x', '!third:x']);
      api.emit({
        'type': 'sync',
        'leftRooms': ['!r:x'],
      });
      await Future<void>.delayed(Duration.zero);
      expect(removed, [token]);
      expect(client.takeNotification(token), isNull);
      expect(client.orderedRooms.single.roomId, '!third:x');
    },
  );

  test(
    'a consumed Matrix tap still checks the current room alert revision',
    () async {
      final shown = <(String, bool, bool)>[];
      final client = await alerts(shown, [], roomAlerts: true);
      await client.setNotificationsEnabled(client.sessionIncarnation!, true);
      await announce(r'$original', revision: 1);
      final opened = client.takeNotification(shown.single.$1)!;
      final item = client.timeline('!r:x')[r'$original']!;
      expect(opened.currentItem, same(item));
      api.respond('room_alerts', roomAlertReview);
      api.respond('set_room_alerts', {
        ...roomAlertReview,
        'mode': 'muted',
        'revision': 2,
      });
      final review = await client.reviewRoomAlerts(
        '!r:x',
        client.roomIncarnation('!r:x')!,
      );
      final saving = review.save(MatrixRoomAlertMode.muted);
      expect(opened.currentItem, isNull);
      await saving;
      expect(opened.currentItem, isNull);
      expect(client.timeline('!r:x')[r'$original'], same(item));
    },
  );

  test(
    'Matrix notification filters retire queued alerts before updating a room',
    () async {
      final shown = <(String, bool, bool)>[];
      final removed = <String>[];
      final client = await alerts(shown, removed, roomAlerts: true);
      final login = client.sessionIncarnation!;
      final membership = client.roomIncarnation('!r:x')!;
      await client.setNotificationsEnabled(login, true);
      await announce(r'$missing');
      expect(shown, isEmpty);
      await announce(r'$first', revision: 1);
      final token = shown.single.$1;
      api.respond('room_alerts', roomAlertReview);
      final original = await client.reviewRoomAlerts('!r:x', membership);
      final chosen = await client.reviewRoomAlerts('!r:x', membership);
      await expectLater(
        original.save(MatrixRoomAlertMode.muted),
        throwsStateError,
      );
      expect(api.ops, isNot(contains('set_room_alerts')));
      expect(chosen.mode, MatrixRoomAlertMode.matrix);
      final held = api.gates['set_room_alerts'] = Completer<void>();
      api.respond('set_room_alerts', {
        ...roomAlertReview,
        'mode': 'silent',
        'revision': 2,
      });
      final saving = chosen.save(MatrixRoomAlertMode.silent);
      await expectLater(
        chosen.save(MatrixRoomAlertMode.silent),
        throwsStateError,
      );
      await announce(r'$while', revision: 1);
      expect(shown, hasLength(1));
      expect(removed, [token]);
      expect(client.takeNotification(token), isNull);
      held.complete();
      await saving;
      expect(api.last('set_room_alerts'), {
        'owner': '@person:example.test',
        'roomId': '!r:x',
        'expected': 'matrix',
        'choice': 'silent',
        'membership': r'$joined',
        'revision': 1,
      });
      await announce(r'$queued', revision: 1);
      expect(shown, hasLength(1));
      await announce(r'$new', revision: 2);
      expect(shown, hasLength(2));
      expect(client.notificationsEnabled, isTrue);
      expect(sessions.last, {...restored, 'localAlerts': true});
    },
  );

  test(
    'Matrix notification filters cannot use a stale login or foreign reply',
    () async {
      final client = await alerts([], [], roomAlerts: true);
      final membership = client.roomIncarnation('!r:x')!;
      api.respond('room_alerts', {...roomAlertReview, 'owner': '@second:x'});
      api.respond('room_alerts', {...roomAlertReview, 'roomId': '!another:x'});
      api.respond('room_alerts', roomAlertReview);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          client.reviewRoomAlerts('!r:x', membership),
          throwsStateError,
        );
      }
      final original = await client.reviewRoomAlerts('!r:x', membership);
      await client.restore(restored);
      await expectLater(
        original.save(MatrixRoomAlertMode.muted),
        throwsStateError,
      );
      await expectLater(
        client.reviewRoomAlerts('!r:x', membership),
        throwsStateError,
      );
      expect(api.ops, isNot(contains('set_room_alerts')));
      expect(client.notificationsEnabled, isFalse);
    },
  );

  test(
    'Matrix notification filters fail closed until the stored setting is checked again',
    () async {
      final shown = <(String, bool, bool)>[];
      final client = await alerts(shown, [], roomAlerts: true);
      await client.setNotificationsEnabled(client.sessionIncarnation!, true);
      final membership = client.roomIncarnation('!r:x')!;
      api.respond('room_alerts', roomAlertReview);
      api.respond('set_room_alerts', {
        ...roomAlertReview,
        'membership': r'$changed',
        'mode': 'muted',
        'revision': 2,
      });
      final review = await client.reviewRoomAlerts('!r:x', membership);
      await expectLater(
        review.save(MatrixRoomAlertMode.muted),
        throwsStateError,
      );
      await announce(r'$uncertain', revision: 2);
      expect(shown, isEmpty);
      await client.reviewRoomAlerts('!r:x', membership);
      await announce(r'$after', revision: 1);
      expect(shown, hasLength(1));
    },
  );

  test(
    'Matrix notification filters are unavailable on previous native clients',
    () async {
      final client = await alerts([], []);
      expect(client.supportsNotifications, isTrue);
      expect(client.supportsRoomAlerts, isFalse);
      await expectLater(
        client.reviewRoomAlerts('!r:x', client.roomIncarnation('!r:x')!),
        throwsStateError,
      );
      expect(api.ops, isNot(contains('room_alerts')));
    },
  );

  test(
    'Matrix notification consent follows only the matching saved login',
    () async {
      final shown = <(String, bool, bool)>[];
      final client = await alerts(shown, []);
      final owner = client.sessionIncarnation!;
      expect(client.notificationsEnabled, isFalse);
      await announce(r'$old');
      await client.setNotificationsEnabled(owner, true);
      expect(client.notificationsEnabled, isTrue);
      api.emit({
        'type': 'session',
        'session': {...restored, 'accessToken': 'latest'},
      });
      await Future<void>.delayed(Duration.zero);
      final persisted = sessions.last!;
      expect(persisted, {
        ...restored,
        'accessToken': 'latest',
        'localAlerts': true,
      });
      await client.restore(persisted);
      expect(client.notificationsEnabled, isTrue);
      await client.setNotificationsEnabled(owner, false);
      expect(client.notificationsEnabled, isTrue);
      api.responses['restore'] = [
        {...restored, 'deviceId': 'new'},
      ];
      await client.restore(persisted);
      expect(client.notificationsEnabled, isFalse);
      expect(client.session!['localAlerts'], isNull);
      expect(shown, isEmpty);
    },
  );

  test(
    'Matrix notification opt-in waits for concurrent vault rotation',
    () async {
      final gate = Completer<void>();
      final shown = <(String, bool, bool)>[];
      final client = await alerts(
        shown,
        [],
        save: (data) async {
          if (data?['accessToken'] == 'next') await gate.future;
          sessions.add(data);
        },
      );
      api.emit({
        'type': 'session',
        'session': {...restored, 'accessToken': 'next'},
      });
      await Future<void>.delayed(Duration.zero);
      final pending = client.setNotificationsEnabled(
        client.sessionIncarnation!,
        true,
      );
      await announce(r'$early');
      expect(shown, isEmpty);
      expect(client.notificationsEnabled, isFalse);
      gate.complete();
      await pending;
      expect(client.notificationsEnabled, isTrue);
      expect(sessions.last, {
        ...restored,
        'accessToken': 'next',
        'localAlerts': true,
      });
      await announce(r'$live');
      expect(shown, hasLength(1));
    },
  );

  test(
    'Matrix notification storage failure and old SDK stay opted out',
    () async {
      final old = await alerts([], [], modern: false);
      expect(old.supportsNotifications, isFalse);
      await old.setNotificationsEnabled(old.sessionIncarnation!, true);
      expect(old.notificationsEnabled, isFalse);
      api.responses.clear();
      final client = await alerts(
        [],
        [],
        save: (data) async {
          if (data?['localAlerts'] == true) throw StateError('unavailable');
        },
      );
      await expectLater(
        client.setNotificationsEnabled(client.sessionIncarnation!, true),
        throwsStateError,
      );
      expect(client.notificationsEnabled, isFalse);
      expect(client.session, restored);
    },
  );

  test(
    'Matrix notification taps are opaque, single use and never revive read messages',
    () async {
      var allowed = false;
      final shown = <(String, bool, bool)>[];
      final removed = <String>[];
      final client = await alerts(shown, removed, allowed: () => allowed);
      final session = client.sessionIncarnation!;
      await client.setNotificationsEnabled(session, true);
      await announce(r'$front');
      allowed = true;
      await announce(r'$front');
      await announce(r'$gap', limited: true);
      await announce(r'$own', sender: client.userId);
      expect(shown, isEmpty);
      await announce(r'$live');
      final (token, silent, group) = shown.single;
      expect(token, matches(RegExp(r'^mx-notice-[a-f0-9]{32}$')));
      expect(silent, isTrue);
      expect(group, isFalse);
      allowed = false; // Returning to the foreground by tapping the alert.
      final opened = client.takeNotification(token)!;
      expect(opened.session, same(session));
      expect(opened.roomId, '!r:x');
      expect(opened.membership, same(client.roomIncarnation('!r:x')));
      expect(client.takeNotification(token), isNull);
      expect(removed, [token]);
      allowed = true;
      await announce(r'$live');
      expect(shown, hasLength(1));
      await announce(r'$read');
      final read = shown.last.$1;
      await client.markRead('!r:x', r'$read');
      expect(client.takeNotification(read), isNull);
      expect(removed, [token, read]);
    },
  );

  for (final end in [
    'removed',
    'read elsewhere',
    'replaced',
    'revoked',
    'logout',
    'hidden',
    'redacted',
  ]) {
    test(
      'Matrix notification never reappears after $end during display',
      () async {
        final shown = <(String, bool, bool)>[];
        final removed = <String>[];
        final pending = Completer<void>();
        final client = await alerts(shown, removed, platform: pending);
        await client.setNotificationsEnabled(client.sessionIncarnation!, true);
        await announce(r'$live');
        final token = shown.single.$1;
        switch (end) {
          case 'removed':
            api.responses['rooms'] = [
              {'rooms': []},
            ];
            await client.refreshRooms();
          case 'read elsewhere':
            api.responses['rooms'] = [
              {
                'rooms': [
                  {...unread, 'unread': 0},
                ],
              },
            ];
            await client.refreshRooms();
          case 'replaced':
            await client.restore(restored);
          case 'revoked':
            api.emit({'type': 'session_revoked'});
            await Future<void>.delayed(Duration.zero);
          case 'logout':
            await client.signOut();
          case 'hidden':
            client.retireNotifications();
          case 'redacted':
            api.emit({
              'type': 'timeline',
              'roomId': '!r:x',
              'events': [
                {
                  'type': 'm.room.redaction',
                  'event_id': r'$redact',
                  'redacts': r'$live',
                },
              ],
            });
            await Future<void>.delayed(Duration.zero);
        }
        expect(removed, [token]);
        expect(client.takeNotification(token), isNull);
        pending.complete();
        await Future<void>.delayed(Duration.zero);
        expect(removed, [token, token]);
        expect(client.takeNotification(token), isNull);
      },
    );
  }

  test('Matrix store rejects a malformed path before replacing an active login', () async {
    api.respond('restore', restored);
    await service.restore(restored);
    final owner = service.sessionIncarnation;
    for (final name in ['..', 'a/b', r'a\b', '/file', 1, 'a' * 256]) {
      await expectLater(
        service.restore({...restored, 'store': name}),
        throwsA(isA<FileSystemException>()),
      );
      expect(service.sessionIncarnation, same(owner));
      expect(service.session, restored);
    }
    expect(api.ops.where((op) => op == 'restore'), hasLength(1));
  });

  test('startup refresh is coalesced during the first vault write', () async {
    final gate = Completer<void>();
    final saved = <Object?>[];
    final other = MatrixClientService(
      api: api,
      store: () async => (path: '/store', passphrase: 'fixture'),
      onSession: (value) async {
        if (value == restored) await gate.future;
        saved.add(value?['accessToken']);
      },
    );
    addTearDown(other.dispose);
    api.respond('restore', restored);
    final login = other.restore(restored);
    await Future<void>.delayed(Duration.zero);
    for (final token in ['intermediate', 'latest']) {
      api.emit({
        'type': 'session',
        'session': {...restored, 'accessToken': token},
      });
    }
    await Future<void>.delayed(Duration.zero);
    expect(other.sessionIncarnation, isNull);
    expect(saved, isEmpty);
    gate.complete();
    await login;
    expect(other.signedIn, isTrue);
    expect(saved, ['initial', 'latest']);
    expect(other.session?['accessToken'], 'latest');
  });

  test('startup refresh during start_sync is kept before readiness', () async {
    final gate = api.gates['start_sync'] = Completer<void>();
    api.respond('restore', restored);
    final login = service.restore(restored);
    await Future<void>.delayed(Duration.zero);
    expect(api.ops.last, 'start_sync');
    api.emit({
      'type': 'session',
      'session': {...restored, 'accessToken': 'latest'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(service.sessionIncarnation, isNull);
    expect(sessions.last?['accessToken'], 'latest');
    gate.complete();
    await login;
    expect(service.signedIn, isTrue);
    expect(service.session?['accessToken'], 'latest');
  });

  for (final change in [
    {'homeserver': 'https://elsewhere.test/'},
    {'store': 'different'},
    {'oauthClientId': 'other'},
  ]) {
    test('refresh cannot switch ${change.keys.single} of a live login', () async {
      api.respond('restore', restored);
      await service.restore(restored);
      api.emit({
        'type': 'session',
        'session': {...restored, 'accessToken': 'wrong', ...change},
      });
      await Future<void>.delayed(Duration.zero);
      expect(service.session, restored);
      expect(sessions, [restored]);
      expect(service.sessionIncarnation, isNull);
      expect(service.state, MatrixClientState.error);
      await service.restore(restored);
      expect(service.signedIn, isTrue);
    });
  }

  test('incomplete and foreign refreshes leave the login intact', () async {
    api.respond('restore', restored);
    await service.restore(restored);
    final owner = service.sessionIncarnation;
    for (final change in [
      {'deviceId': 'another'},
      {'accessToken': ''},
    ]) {
      api.emit({
        'type': 'session',
        'session': {...restored, 'accessToken': 'wrong', ...change},
      });
    }
    await Future<void>.delayed(Duration.zero);
    expect(service.session, restored);
    expect(sessions, [restored]);
    expect(service.sessionIncarnation, same(owner));
  });

  for (final retire in ['revoked', 'replaced']) {
    test('pending startup refresh is discarded when $retire', () async {
      final gate = Completer<void>();
      final writes = <Object?>[];
      final other = MatrixClientService(
        api: api,
        store: () async => (path: '/store', passphrase: 'fixture'),
        onSession: (value) async {
          writes.add(value?['accessToken']);
          if (identical(value, restored)) await gate.future;
        },
      );
      addTearDown(other.dispose);
      api.respond('restore', restored);
      final old = other.restore(restored);
      await Future<void>.delayed(Duration.zero);
      api.emit({
        'type': 'session',
        'session': {...restored, 'accessToken': 'stale'},
      });
      await Future<void>.delayed(Duration.zero);
      expect(other.session?['accessToken'], 'stale');
      if (retire == 'revoked') {
        api.emit({'type': 'session_revoked'});
        await Future<void>.delayed(Duration.zero);
      } else {
        final next = {...restored, 'accessToken': 'next'};
        api.responses['restore'] = [next];
        await other.restore(next);
      }
      gate.complete();
      await old;
      expect(writes, ['initial', retire == 'revoked' ? null : 'next']);
      expect(other.signedIn, retire == 'replaced');
      expect(
        api.ops.where((op) => op == 'start_sync'),
        hasLength(retire == 'revoked' ? 0 : 1),
      );
    });
  }

  test('ordinary token refresh keeps the current room request valid', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': []});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final gate = Completer<Map<String, dynamic>>();
    api.heldRooms.add(gate);
    final pending = service.refreshRooms();
    api.emit({'type': 'session', 'session': {
      'userId': '@a:x', 'deviceId': 'd', 'accessToken': 'new',
    }});
    await Future<void>.delayed(Duration.zero);
    gate.complete({'rooms': [{'roomId': '!new:x', 'name': 'New'}]});
    await pending;
    expect(service.room('!new:x'), isNotNull);
  });

  test('a foreign session refresh cannot replace the current account', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': [{'roomId': '!current:x'}]});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final before = service.sessionIncarnation;
    api.emit({'type': 'session', 'session': {
      'userId': '@other:x', 'deviceId': 'd', 'accessToken': 'other',
    }});
    await Future<void>.delayed(Duration.zero);
    expect(service.userId, '@a:x');
    expect(service.sessionIncarnation, same(before));
    expect(service.room('!current:x'), isNotNull);
  });

  test('a new login never displays the previous account rooms while loading', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': [{'roomId': '!old:x'}]});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    api.responses['login_password'] = [{'userId': '@b:x', 'deviceId': 'e', 'accessToken': 'u'}];
    final gate = Completer<Map<String, dynamic>>();
    api.heldRooms.add(gate);
    final login = service.signInWithPassword(homeserver: 'https://x', user: 'b', password: 'p');
    await Future<void>.delayed(Duration.zero);
    expect(service.userId, '@b:x');
    expect(service.room('!old:x'), isNull);
    gate.complete({'rooms': [{'roomId': '!new:x'}]});
    await login;
    expect(service.room('!new:x'), isNotNull);
  });

  test('revocation retires pending room results before forget completes', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': [{'roomId': '!current:x', 'name': 'Current'}]});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final old = Completer<Map<String, dynamic>>();
    final forget = Completer<void>();
    api.heldRooms.add(old);
    api.gates['forget'] = forget;
    final pending = service.refreshRooms();
    api.emit({'type': 'session_revoked'});
    await Future<void>.delayed(Duration.zero);
    expect(api.ops, contains('forget'));
    old.complete({'rooms': [{'roomId': '!old:x', 'name': 'Old'}]});
    await pending;
    expect(service.room('!old:x'), isNull);
    forget.complete();
    await Future<void>.delayed(Duration.zero);
  });

  for (final fails in [false, true]) {
    test('revocation during start_sync cannot revive startup (failure: $fails)', () async {
      api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
      final start = Completer<void>();
      final forget = Completer<void>();
      api.gates['start_sync'] = start;
      api.gates['forget'] = forget;
      if (fails) api.failures['start_sync'] = [StateError('old start failed')];
      final login = service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
      await Future<void>.delayed(Duration.zero);
      expect(api.ops, contains('start_sync'));
      api.emit({'type': 'session_revoked'});
      await Future<void>.delayed(Duration.zero);
      expect(api.ops, contains('forget'));
      start.complete();
      await login;
      expect(service.signedIn, isFalse);
      expect(service.sessionIncarnation, isNull);
      expect(api.ops, isNot(contains('rooms')));
      forget.complete();
      await Future<void>.delayed(Duration.zero);
    });
  }

  test('late initial rooms failure cannot clobber replacement login', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    final old = Completer<Map<String, dynamic>>();
    api.heldRooms.add(old);
    final first = service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    await Future<void>.delayed(Duration.zero);
    api.responses['login_password'] = [{'userId': '@b:x', 'deviceId': 'e', 'accessToken': 'u'}];
    api.respond('rooms', {'rooms': []});
    await service.signInWithPassword(homeserver: 'https://x', user: 'b', password: 'p');
    old.completeError(StateError('old rooms failure'));
    await first;
    expect(service.signedIn, isTrue);
    expect(service.userId, '@b:x');
  });

  test('revocation while persisting startup prevents sync', () async {
    final otherApi = _FakeApi();
    final gate = Completer<void>();
    final other = MatrixClientService(
      api: otherApi,
      store: () async => (path: '/store', passphrase: 'fixture'),
      onSession: (session) async { if (session != null) await gate.future; },
    );
    addTearDown(other.dispose);
    otherApi.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    final login = other.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    await Future<void>.delayed(Duration.zero);
    otherApi.emit({'type': 'session_revoked'});
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await login;
    expect(other.signedIn, isFalse);
    expect(otherApi.ops, isNot(contains('start_sync')));
  });

  test('old preview batches do not request rooms after replacement login', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': [for (var i = 0; i < 8; i++) {'roomId': '!old$i:x'}]});
    final gate = Completer<void>();
    api.gates['messages'] = gate;
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    expect(api.requests.where((r) => r.$1 == 'messages').length, 4);
    api.responses['login_password'] = [{'userId': '@b:x', 'deviceId': 'e', 'accessToken': 'u'}];
    api.responses['rooms'] = [{'rooms': [{'roomId': '!new:x'}]}];
    await service.signInWithPassword(homeserver: 'https://x', user: 'b', password: 'p');
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    final ids = api.requests.where((r) => r.$1 == 'messages').map((r) => r.$2['roomId']);
    expect(ids.where((id) => '$id'.startsWith('!old')).length, 4);
    expect(ids, contains('!new:x'));
  });

  test('retired revocation cannot forget a replacement login after store wait', () async {
    final otherApi = _FakeApi();
    final gate = Completer<void>();
    var holdStore = false;
    final other = MatrixClientService(
      api: otherApi,
      store: () async {
        if (holdStore) await gate.future;
        return (path: '/store', passphrase: 'fixture');
      },
      onSession: (_) async {},
    );
    addTearDown(other.dispose);
    otherApi.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    otherApi.respond('rooms', {'rooms': []});
    await other.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    holdStore = true;
    otherApi.emit({'type': 'session_revoked'});
    await Future<void>.delayed(Duration.zero);
    expect(other.sessionIncarnation, isNull);
    otherApi.emit({'type': 'session', 'session': {'userId': '@wrong:x'}});
    await Future<void>.delayed(Duration.zero);
    expect(other.userId, '@a:x');
    holdStore = false;
    await other.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final replacement = other.sessionIncarnation;
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(other.sessionIncarnation, same(replacement));
    expect(other.signedIn, isTrue);
    expect(otherApi.ops, isNot(contains('forget')));
  });

  test('dispose retires a revocation before its held store returns', () async {
    final otherApi = _FakeApi();
    final gate = Completer<void>();
    var holdStore = false;
    final other = MatrixClientService(
      api: otherApi,
      store: () async {
        if (holdStore) await gate.future;
        return (path: '/store', passphrase: 'fixture');
      },
      onSession: (_) async {},
    );
    otherApi.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    otherApi.respond('rooms', {'rooms': []});
    await other.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    holdStore = true;
    otherApi.emit({'type': 'session_revoked'});
    await Future<void>.delayed(Duration.zero);
    expect(other.sessionIncarnation, isNull);
    other.dispose();
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(otherApi.ops, isNot(contains('forget')));
  });

  test('failed newest refresh cannot revive an older response', () async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('rooms', {'rooms': [{'roomId': '!current:x', 'name': 'Current'}]});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    final old = Completer<Map<String, dynamic>>();
    final newest = Completer<Map<String, dynamic>>();
    api.heldRooms.addAll([old, newest]);
    final first = service.refreshRooms();
    final second = service.refreshRooms();
    newest.completeError(StateError('offline'));
    await expectLater(second, throwsStateError);
    old.complete({'rooms': [{'roomId': '!old:x', 'name': 'Old'}]});
    await first;
    expect(service.room('!current:x'), isNotNull);
    expect(service.room('!old:x'), isNull);
  });

  test('sign-in starts sync, persists the session and lists rooms', () async {
    api
      ..respond('login_password', {
        'userId': '@a:x',
        'deviceId': 'CONEST_A',
        'accessToken': 't',
        'homeserver': 'https://x',
      })
      ..respond('rooms', {
        'rooms': [
          {'roomId': '!inv:x', 'name': 'Invite', 'invited': true, 'unread': 9},
          {'roomId': '!dm:x', 'name': 'Bob', 'direct': true, 'unread': 2},
          {'roomId': '!quiet:x', 'name': '', 'unread': 0},
        ],
      });
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
      deviceId: 'CONEST_A',
    );
    expect(api.ops.take(3), ['login_password', 'start_sync', 'rooms']);
    // Each joined room loads a short first page for its chat-list preview;
    // invites do not.
    await Future<void>.delayed(Duration.zero);
    expect(
      api.requests
          .where((request) => request.$1 == 'messages')
          .map((request) => (request.$2['roomId'], request.$2['limit'])),
      unorderedEquals([('!dm:x', 10), ('!quiet:x', 10)]),
    );
    expect(api.last('login_password'), containsPair('storePath', '/store'));
    expect(api.last('login_password'), containsPair('passphrase', 'secret'));
    expect(sessions.single?['userId'], '@a:x');
    expect(service.signedIn, isTrue);
    expect(service.rooms.map((room) => room.roomId), [
      '!dm:x',
      '!quiet:x',
      '!inv:x',
    ]);
    // An empty name falls back to the room id.
    expect(service.room('!quiet:x')!.name, '!quiet:x');
  });

  test('sync timelines append; a gap restarts the room', () async {
    api.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'events': [_message('\$1', 'one', 1)],
    });
    await Future<void>.delayed(Duration.zero);
    expect(service.timeline('!r:x').items.single.body, 'one');
    api.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'events': [_message('\$9', 'nine', 9)],
      'limited': true,
      'prevBatch': 'p8',
    });
    await Future<void>.delayed(Duration.zero);
    expect(service.timeline('!r:x').items.map((item) => item.body), ['nine']);
    api.respond('messages', {
      'events': [_message('\$8', 'eight', 8)],
      'end': 'p7',
    });
    await service.loadOlder('!r:x');
    expect(api.last('messages')['from'], 'p8');
    expect(service.timeline('!r:x').items.map((item) => item.body), [
      'eight',
      'nine',
    ]);
  });

  Future<void> startRoom() async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd'});
    api.respond('rooms', {
      'rooms': [{'roomId': '!r:x', 'name': 'Room'}],
    });
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
  }

  test('Matrix delayed recovery cannot discard a replacement timeline', () async {
    await startRoom();
    final gate = api.gates['recover'] = Completer<void>();
    final recovering = service.recover('fixture');
    await service.signOut(force: true);
    await startRoom();
    final live = service.timeline('!r:x');
    live.appendAll([_message(r'$2', 'new login', 2)]);
    gate.complete();
    await recovering;
    expect(service.loadedTimeline('!r:x'), same(live));
    expect(service.lastVisible('!r:x')!.body, 'new login');
  });

  test('Matrix late preview cannot replace the open room cursor', () async {
    final preview = Completer<Map<String, dynamic>>();
    api.heldPages.add(preview);
    await startRoom();
    expect(api.last('messages')['limit'], 10);
    final full = Completer<Map<String, dynamic>>();
    api.heldPages.add(full);
    final first = service.loadOlder('!r:x');
    final repeated = service.loadOlder('!r:x');
    full.complete({
      'events': [_message(r'$2', 'two', 2), _message(r'$1', 'one', 1)],
      'end': 'oldest',
    });
    await Future.wait([first, repeated]);
    preview.complete({'events': [_message(r'$2', 'two', 2)], 'end': 'newer'});
    await Future<void>.delayed(Duration.zero);
    await service.loadOlder('!r:x');
    expect(api.last('messages')['from'], 'oldest');
    expect(api.ops.where((op) => op == 'messages'), hasLength(3));
    expect(service.timeline('!r:x').items.map((e) => e.body), ['one', 'two']);
  });

  for (final invite in [false, true]) {
    test('Matrix rejoin discards old history and exhaustion, invite=$invite', () async {
      api.respond('messages', {'events': [_message(r'$1', 'former', 1)]});
      await startRoom();
      await Future<void>.delayed(Duration.zero);
      expect(service.hasOlder('!r:x'), isFalse);
      final previous = service.timeline('!r:x');
      api.responses['rooms'] = [{
        'rooms': [if (invite) {'roomId': '!r:x', 'invited': true}],
      }];
      await service.refreshRooms();
      expect(service.loadedTimeline('!r:x'), isNull);
      api.responses['messages'] = [{
        'events': [_message(r'$2', 'current', 2)],
        'end': 'older',
      }];
      api.responses['rooms'] = [{'rooms': [{'roomId': '!r:x'}]}];
      await service.refreshRooms();
      await Future<void>.delayed(Duration.zero);
      expect(service.hasOlder('!r:x'), isTrue);
      expect(service.timeline('!r:x'), isNot(same(previous)));
      expect(service.timeline('!r:x').items.single.body, 'current');
      expect(api.last('messages'), isNot(contains('from')));
    });
  }

  test('Matrix new membership gets a preview after the old batch finishes', () async {
    final late = Completer<Map<String, dynamic>>();
    api.heldPages.add(late);
    await startRoom();
    api.responses['rooms'] = [{'rooms': []}];
    await service.refreshRooms();
    api.responses['rooms'] = [{'rooms': [{'roomId': '!r:x'}]}];
    api.respond('messages', {'events': [_message(r'$2', 'rejoined', 2)]});
    await service.refreshRooms();
    late.complete({'events': [_message(r'$1', 'retired', 1)], 'end': 'stale'});
    await Future<void>.delayed(Duration.zero);
    expect(service.timeline('!r:x').items.single.body, 'rejoined');
    expect(api.ops.where((op) => op == 'messages'), hasLength(2));
    expect(api.last('messages'), isNot(contains('from')));
  });

  test('empty Matrix pages keep earlier messages reachable', () async {
    api
      ..respond('messages', {'events': [], 'end': 'p1'})
      ..respond('messages', {'events': [], 'end': 'p2'})
      ..respond('messages', {
        'events': [_message(r'$1', 'earlier', 1)],
      });
    await startRoom();
    await Future<void>.delayed(Duration.zero);
    expect(api.last('messages')['limit'], 10);
    expect(service.hasOlder('!r:x'), isTrue);
    expect(await service.loadOlder('!r:x'), isTrue);
    expect(api.last('messages')['from'], 'p1');
    expect(service.timeline('!r:x').isEmpty, isTrue);
    expect(await service.loadOlder('!r:x'), isFalse);
    expect(api.last('messages')['from'], 'p2');
    expect(service.timeline('!r:x').items.single.body, 'earlier');
    expect(api.ops.where((op) => op == 'messages'), hasLength(3));
  });

  test('a repeated Matrix page token stops further requests', () async {
    api.respond('messages', {'events': [], 'end': 'same'});
    await startRoom();
    await Future<void>.delayed(Duration.zero);
    expect(await service.loadOlder('!r:x'), isFalse);
    expect(api.last('messages')['from'], 'same');
    expect(service.hasOlder('!r:x'), isFalse);
    expect(await service.loadOlder('!r:x'), isFalse);
    expect(api.ops.where((op) => op == 'messages'), hasLength(2));
  });

  test('history paging stops at the start of the room', () async {
    api
      ..respond('messages', {
        'events': [_message('\$2', 'two', 2)],
        'end': 'p1',
      })
      ..respond('messages', {
        'events': [_message('\$1', 'one', 1)],
      });
    expect(await service.loadOlder('!r:x'), isTrue);
    expect(api.last('messages').containsKey('from'), isFalse);
    expect(await service.loadOlder('!r:x'), isFalse);
    expect(api.last('messages')['from'], 'p1');
    expect(service.hasOlder('!r:x'), isFalse);
    expect(await service.loadOlder('!r:x'), isFalse);
    expect(api.ops.where((op) => op == 'messages'), hasLength(2));
    expect(service.timeline('!r:x').items.map((item) => item.kind), [
      MatrixItemKind.text,
      MatrixItemKind.text,
    ]);
  });

  Future<void> startDrafts() async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('start_sync', {'messageCommands': 1, 'localDrafts': 1});
    api.respond('rooms', {'rooms': [{'roomId': '!r:x', 'name': 'Room'}]});
    api.respond('send_message', {'eventId': r'$sent'});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
  }

  test('Matrix draft reopening restores only the matching text transaction', () async {
    expect(service.openDraft('!r:x', (_) {}), isNull);
    await startDrafts();
    const revision = '12345678901234567890123456789012';
    api.respond('draft_read', {'membership': r'$join', 'revision': revision, 'body': ' hello '});
    final issues = <bool>[];
    final editor = service.openDraft('!r:x', issues.add)!;
    expect(await editor.initial, ' hello ');
    await service.prepareText('!r:x', 'hello', draft: editor).send();
    expect(api.last('send_message')['transaction'], revision);
    await service.prepareText('!r:x', 'hello', replyTo: r'$q', draft: editor).send();
    expect(api.last('send_message')['transaction'], isNot(revision));
    editor.replace('');
    await editor.flush();
    expect(api.last('draft_write'), {
      'roomId': '!r:x', 'membership': r'$join', 'expected': revision, 'body': '',
    });
    editor.close();
    expect(issues, isEmpty);
  });

  test('Matrix draft edits outrun late reads and serialize pending writes', () async {
    await startDrafts();
    const revision = '12345678901234567890123456789012';
    api.respond('draft_read', {'membership': r'$join', 'revision': revision, 'body': 'stale'});
    final read = api.gates['draft_read'] = Completer<void>();
    final editor = service.openDraft('!r:x', (_) {})!;
    editor.replace('newer');
    read.complete();
    expect(await editor.initial, isNull);
    final gate = api.gates['draft_write'] = Completer<void>();
    final first = editor.flush();
    await Future<void>.delayed(Duration.zero);
    final update = api.last('draft_write');
    expect(update['expected'], revision);
    expect(update['body'], 'newer');
    editor.replace('newest');
    editor.close();
    final reopened = service.openDraft('!r:x', (_) {})!;
    expect(api.ops.where((op) => op == 'draft_write'), hasLength(1));
    expect(api.ops.where((op) => op == 'draft_read'), hasLength(1));
    gate.complete();
    await first;
    await reopened.initial;
    expect(api.last('draft_write')['expected'], update['revision']);
    expect(api.last('draft_write')['body'], 'newest');
    expect(api.ops.where((op) => op == 'draft_write'), hasLength(2));
    reopened.close();
  });

  test('Matrix draft lost acknowledgement reconciles before the next edit', () async {
    await startDrafts();
    api.respond('draft_read', {'membership': r'$join'});
    final issues = <bool>[];
    final editor = service.openDraft('!r:x', issues.add)!;
    expect(await editor.initial, isNull);
    api.failures['draft_write'] = [StateError('acknowledgement lost')];
    editor.replace('already written');
    await editor.flush();
    final pending = api.last('draft_write');
    api.responses['draft_read'] = [{
      'membership': r'$join', 'body': pending['body'], 'revision': pending['revision'],
    }];
    editor.replace('next edit');
    await editor.flush();
    expect(api.last('draft_write')['expected'], pending['revision']);
    expect(api.last('draft_write')['body'], 'next edit');
    expect(issues, [true, false]);
    editor.close();
  });

  test('Matrix draft repeat of an acknowledged write or clear does not rewrite it', () async {
    await startDrafts();
    api.respond('draft_read', {'membership': r'$join'});
    final issues = <bool>[];
    final editor = service.openDraft('!r:x', issues.add)!;
    await editor.initial;
    for (final body in ['written', '']) {
      api.failures['draft_write'] = [StateError('acknowledgement lost')];
      editor.replace(body);
      await editor.flush();
      final pending = api.last('draft_write');
      api.responses['draft_read'] = [{
        'membership': r'$join',
        if (body.isNotEmpty) ...{'body': body, 'revision': pending['revision']},
      }];
      await editor.flush();
    }
    expect(api.ops.where((op) => op == 'draft_write'), hasLength(2));
    expect(issues, [true, false, true, false]);
    editor.close();
  });

  test('Matrix draft cannot adopt a different editor or membership after uncertain storage', () async {
    await startDrafts();
    api.respond('draft_read', {'membership': r'$join'});
    final issues = <bool>[];
    final editor = service.openDraft('!r:x', issues.add)!;
    await editor.initial;
    api.failures['draft_write'] = [StateError('interrupted')];
    editor.replace('private text');
    await editor.flush();
    final revision = api.last('draft_write')['revision'];
    editor.replace('next edit');
    for (final durable in [
      {'membership': r'$rejoin', 'revision': revision, 'body': 'private text'},
      {'membership': r'$join', 'revision': revision, 'body': 'other text'},
      {'membership': r'$join', 'revision': '11234567890123456789012345678901', 'body': 'private text'},
    ]) {
      api.responses['draft_read'] = [durable];
      await editor.flush();
    }
    expect(api.ops.where((op) => op == 'draft_write'), hasLength(1));
    expect(issues, [true]);
    editor.close();
  });

  test('Matrix draft native recovery checks the exact attempted write before reopening', () async {
    await startDrafts();
    api.respond('draft_read', {'membership': r'$join'});
    final issues = <bool>[];
    final editor = service.openDraft('!r:x', issues.add)!;
    await editor.initial;
    api.failures['draft_write'] = [StateError('write interrupted')];
    editor.replace('already written');
    await editor.flush();
    final pending = api.last('draft_write');
    api.responses['draft_read'] = [{'resolution': 'confirmed'}];
    final read = api.gates['draft_read'] = Completer<void>();
    final retry = editor.flush();
    await Future<void>.delayed(Duration.zero);
    final check = api.last('draft_read')['reconcile'];
    expect(check, {
      'membership': r'$join', 'revision': pending['revision'], 'body': 'already written',
    });
    editor.replace('while checking');
    read.complete();
    await retry;
    expect(api.last('draft_write')['expected'], pending['revision']);
    expect(api.last('draft_write')['body'], 'while checking');
    expect(issues, [true, false]);
    editor.close();
  });

  test('Matrix draft failed initial read can recover only into an empty slot', () async {
    await startDrafts();
    for (final occupied in [true, false]) {
      api.failures['draft_read'] = [StateError('busy')];
      api.responses['draft_read'] = [{
        'membership': r'$join',
        if (occupied) ...{'body': 'unseen text', 'revision': '11234567890123456789012345678901'},
      }];
      final issues = <bool>[];
      final editor = service.openDraft('!r:x', issues.add)!;
      expect(await editor.initial, isNull);
      editor.replace('typed offline');
      await editor.flush();
      expect(issues, occupied ? [true] : [true, false]);
      expect(api.ops.where((op) => op == 'draft_write'), hasLength(occupied ? 0 : 1));
      editor.close();
      await Future<void>.delayed(Duration.zero);
    }
  });

  test('Matrix draft storage failures keep local edits available for retry', () async {
    await startDrafts();
    api.respond('draft_read', {'membership': r'$join'});
    final issues = <bool>[];
    final editor = service.openDraft('!r:x', issues.add)!;
    expect(await editor.initial, isNull);
    api.failures['draft_write'] = [StateError('write interrupted')];
    editor.replace('text');
    await editor.flush();
    final before = api.last('draft_write');
    expect(issues, [true]);
    await editor.flush();
    expect(issues, [true, false]);
    expect(api.last('draft_write'), before);
    editor.replace('new session must not see this');
    await service.signOut();
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    editor.close();
    await editor.flush();
    expect(api.ops.where((op) => op == 'draft_write'), hasLength(2));
  });

  Future<void> startMessageCommands({bool threads = false}) async {
    api.respond('login_password', {'userId': '@a:x', 'deviceId': 'd', 'accessToken': 't'});
    api.respond('start_sync', {'messageCommands': 1, if (threads) 'threads': 1});
    api.respond('send_message', {'eventId': r'$sent'});
    api.respond('rooms', {'rooms': [{'roomId': '!r:x', 'name': 'Room'}]});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
  }

  MatrixTimeline loadThread() => service.timeline('!r:x')
    ..appendAll([
      _message(r'$root', 'subject', 1),
      {
        ..._message(r'$child', 'earlier', 2),
        'content': {
          'msgtype': 'm.text',
          'body': 'earlier',
          'm.relates_to': {'rel_type': 'm.thread', 'event_id': r'$root'},
        },
      },
    ]);

  test('Matrix thread retries keep their selected target and never become room sends', () async {
    await startMessageCommands(threads: true);
    final room = loadThread();
    final selected = MatrixThreadReply.select(room, room[r'$root']!)!;
    final first = service.prepareText('!r:x', 'answer', thread: selected);
    api.failures['send_message'] = [StateError('timeout')];
    await expectLater(first.send(), throwsStateError);
    final transaction = api.last('send_message')['transaction'] as String;
    final retry = service.prepareText('!r:x', 'answer', retry: first, thread: selected);
    expect(retry, same(first));
    final quote = MatrixThreadReply.select(room, room[r'$child']!)!;
    final other = service.prepareText('!r:x', 'answer', retry: first, thread: quote);
    expect(other, isNot(same(first)));
    expect(service.prepareText('!r:x', 'answer', retry: first), isNot(same(first)));
    await retry.send();
    expect(api.last('send_message'), {
      'kind': 'thread', 'roomId': '!r:x', 'body': 'answer', 'transaction': transaction,
      'root': r'$root', 'target': r'$child', 'fallback': true,
    });
    await other.send();
    expect(api.last('send_message')['transaction'], isNot(transaction));
    expect(api.last('send_message')['fallback'], isFalse);
    final pending = service.prepareText('!r:x', 'after', thread: selected);
    room.appendAll([{
      'type': 'm.room.redaction', 'event_id': r'$gone', 'redacts': r'$root',
    }]);
    await expectLater(pending.send(), throwsStateError);
    await expectLater(Future.sync(() => service.prepareText('!r:x', 'after', thread: selected)),
        throwsStateError);
    expect(api.ops.where((op) => op == 'send_message'), hasLength(3));
    expect(api.ops, isNot(contains('send_raw')));
  });

  test('Matrix thread sends refuse unsupported binaries and stale timelines', () async {
    await startMessageCommands();
    final room = loadThread();
    final selected = MatrixThreadReply.select(room, room[r'$child']!)!;
    expect(service.supportsThreads, isFalse);
    await expectLater(Future.sync(() => service.prepareText('!r:x', 'answer', thread: selected)),
        throwsStateError);
    expect(api.ops, isNot(contains('send_raw')));
    expect(api.ops, isNot(contains('send_message')));
    expect(await service.prepareText('!r:x', 'regular').send(), r'$sent');
    await service.signOut();
    api.responses['start_sync'] = [{'messageCommands': 1, 'threads': 1}];
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    expect(service.supportsThreads, isTrue);
    loadThread();
    await expectLater(Future.sync(() => service.prepareText('!r:x', 'answer', thread: selected)),
        throwsStateError);
    expect(api.ops.where((op) => op == 'send_message'), hasLength(1));
  });

  test('native composer reuses only the failed submission transaction', () async {
    await startMessageCommands();
    final first = service.prepareText('!r:x', 'hello');
    api.failures['send_message'] = [StateError('timeout')];
    await expectLater(first.send(), throwsStateError);
    final transaction = api.last('send_message')['transaction'] as String;
    expect(transaction, hasLength(32));
    final retry = service.prepareText('!r:x', 'hello', retry: first);
    expect(retry, same(first));
    expect(service.prepareText('!r:x', 'new', retry: first), isNot(same(first)));
    expect(service.prepareText('!r:x', 'hello', replyTo: r'$q', retry: first), isNot(same(first)));
    final gate = api.gates['send_message'] = Completer<void>();
    final sent = retry.send();
    await expectLater(first.send(), throwsStateError);
    expect(api.ops.where((op) => op == 'send_message'), hasLength(2));
    gate.complete();
    expect(await sent, r'$sent');
    expect(api.last('send_message'), {
      'kind': 'text', 'roomId': '!r:x', 'body': 'hello', 'transaction': transaction,
    });
    await expectLater(retry.send(), throwsStateError);
    final next = service.prepareText('!r:x', 'hello', retry: retry);
    await next.send();
    expect(api.last('send_message')['transaction'], isNot(transaction));
    expect(api.ops, isNot(contains('send_raw')));
  });

  test('reply edit and reaction use native intents when negotiated', () async {
    await startMessageCommands();
    await service.sendText('!r:x', 'hi', replyTo: r'$q');
    expect(api.last('send_message'), {
      'kind': 'reply', 'roomId': '!r:x', 'body': 'hi', 'target': r'$q',
    });
    await service.edit('!r:x', r'$q', 'fixed');
    expect(api.last('send_message'), {
      'kind': 'edit', 'roomId': '!r:x', 'body': 'fixed', 'target': r'$q',
    });
    await service.react('!r:x', r'$q', '👍');
    expect(api.last('send_message'), {
      'kind': 'reaction', 'roomId': '!r:x', 'key': '👍', 'target': r'$q',
    });
    expect(api.ops, isNot(contains('send_raw')));
  });

  test(
    'Matrix departure sync retires submissions across a fast rejoin',
    () async {
      await startMessageCommands();
      final old = service.roomIncarnation('!r:x')!;
      final queued = service.prepareText('!r:x', 'first login');
      api.emit({
        'type': 'sync',
        'rooms': ['!r:x'],
        'leftRooms': ['!r:x'],
      });
      await Future<void>.delayed(Duration.zero);
      // Rejoining can beat the coalesced refresh. Both room lists can
      // contain the exact same ID with no intermediate list showing a gap.
      await service.refreshRooms();
      await expectLater(queued.send(), throwsStateError);
      expect(api.ops, isNot(contains('send_message')));
      expect(service.roomIncarnation('!r:x'), isNot(same(old)));
      expect(await service.prepareText('!r:x', 'new login').send(), r'$sent');
    },
  );

  test(
    'Matrix departure sync rejects earlier room lists and history pages',
    () async {
      final page = Completer<Map<String, dynamic>>();
      api.heldPages.add(page);
      await startMessageCommands();
      final list = Completer<Map<String, dynamic>>();
      api.heldRooms.add(list);
      final old = service.refreshRooms();
      api.emit({
        'type': 'sync',
        'rooms': ['!r:x'],
        'leftRooms': ['!r:x'],
      });
      await Future<void>.delayed(Duration.zero);
      list.complete({
        'rooms': [
          {'roomId': '!r:x', 'name': 'Outdated'},
        ],
      });
      await old;
      page.complete({
        'events': [_message(r'$former', 'retired', 1)],
        'end': 'old',
      });
      await Future<void>.delayed(Duration.zero);
      expect(service.room('!r:x'), isNull);
      expect(service.orderedRooms, isEmpty);
      expect(service.loadedTimeline('!r:x'), isNull);
      api.respond('messages', {
        'events': [_message(r'$active', 'current', 2)],
      });
      await service.refreshRooms();
      await Future<void>.delayed(Duration.zero);
      expect(api.last('messages'), isNot(contains('from')));
      expect(service.timeline('!r:x').items.single.body, 'current');
    },
  );

  test('an old Matrix submission cannot follow a rejoin or new login', () async {
    await startMessageCommands();
    final first = service.prepareText('!r:x', 'hello');
    api.responses['rooms'] = [
      {'rooms': []},
      {'rooms': [{'roomId': '!r:x', 'name': 'Room'}]},
    ];
    await service.refreshRooms();
    await service.refreshRooms();
    await expectLater(first.send(), throwsStateError);
    final next = service.prepareText('!r:x', 'hello', retry: first);
    expect(next, isNot(same(first)));
    await service.signOut();
    api.responses['start_sync'] = [{}];
    api.respond('send_raw', {'eventId': r'$legacy'});
    await service.signInWithPassword(homeserver: 'https://x', user: 'a', password: 'p');
    await expectLater(next.send(), throwsStateError);
    expect(api.ops, isNot(contains('send_message')));
    expect(await service.prepareText('!r:x', 'hello').send(), r'$legacy');
    expect(api.last('send_raw')['content'], {'msgtype': 'm.text', 'body': 'hello'});
  });

  test('replies, edits and reactions use the Matrix relation shapes', () async {
    api.respond('send_raw', {'eventId': '\$sent'});
    await service.sendText('!r:x', 'hi', replyTo: '\$q');
    expect(api.last('send_raw'), {
      'roomId': '!r:x',
      'type': 'm.room.message',
      'content': {
        'msgtype': 'm.text',
        'body': 'hi',
        'm.relates_to': {
          'm.in_reply_to': {'event_id': '\$q'},
        },
      },
    });
    await service.edit('!r:x', '\$q', 'fixed');
    final edit = api.last('send_raw')['content'] as Map;
    expect(edit['m.new_content'], {'msgtype': 'm.text', 'body': 'fixed'});
    expect(edit['m.relates_to'], {'rel_type': 'm.replace', 'event_id': '\$q'});
    await service.react('!r:x', '\$q', '👍');
    expect(api.last('send_raw')['type'], 'm.reaction');
    expect((api.last('send_raw')['content'] as Map)['m.relates_to'], {
      'rel_type': 'm.annotation',
      'event_id': '\$q',
      'key': '👍',
    });
  });

  test('a revoked token signs the client out', () async {
    api.respond('login_password', {
      'userId': '@a:x',
      'deviceId': 'D',
      'accessToken': 't',
      'homeserver': 'https://x',
    });
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
    api.emit({
      'type': 'sync_error',
      'error': 'M_UNKNOWN_TOKEN: Invalid access token passed.',
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(service.state, MatrixClientState.signedOut);
    expect(sessions.last, isNull);
    expect(api.last('forget'), {'storePath': '/store'});
  });

  Future<void> signIn() async {
    api.respond('login_password', {
      'userId': '@a:x',
      'deviceId': 'D',
      'accessToken': 't',
      'homeserver': 'https://x',
      'store': 's1',
    });
    await service.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
  }

  test('an unreachable server keeps the session until forced', () async {
    await signIn();
    api.failures['logout'] = [Exception('connection refused')];
    await expectLater(service.signOut(), throwsException);
    expect(service.signedIn, isTrue);
    expect(sessions.last, isNotNull);
    expect(api.ops, isNot(contains('forget')));

    await service.signOut(force: true);
    expect(api.last('forget'), {'storePath': '/store'});
    expect(service.state, MatrixClientState.signedOut);
    expect(sessions.last, isNull);
  });

  test('an already revoked token signs out locally', () async {
    await signIn();
    api.failures['logout'] = [Exception('M_UNKNOWN_TOKEN: gone')];
    await service.signOut();
    expect(api.ops, contains('forget'));
    expect(service.state, MatrixClientState.signedOut);
  });

  test('a native side that never resumed is resumed to revoke', () async {
    await signIn();
    api.failures['logout'] = [Exception('not signed in to Matrix')];
    await service.signOut();
    expect(api.last('restore')['session'], containsPair('userId', '@a:x'));
    expect(api.ops.where((op) => op == 'logout'), hasLength(2));
    expect(service.state, MatrixClientState.signedOut);
  });

  test('media is cached inside the login store', () async {
    expect(await service.mediaCacheDirectory(), isNull);
    final root = await Directory.systemTemp.createTemp('conest-media-');
    addTearDown(() => root.delete(recursive: true));
    final local = MatrixClientService(
      api: api,
      store: () async => (path: root.path, passphrase: 'secret'),
      onSession: (_) async {},
    );
    addTearDown(local.dispose);
    api.respond('login_password', {
      'userId': '@a:x',
      'deviceId': 'D',
      'accessToken': 't',
      'homeserver': 'https://x',
      'store': 's1',
    });
    await local.signInWithPassword(
      homeserver: 'https://x',
      user: 'a',
      password: 'p',
    );
    final cache = await local.mediaCacheDirectory();
    expect(cache!.path, '${root.path}/s1/media-cache');
    expect(await cache.exists(), isTrue);
  });

  test('tapping your own reaction takes it back', () async {
    await signIn();
    api.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'events': [
        _message('\$m', 'hi', 1),
        {
          'event_id': '\$like',
          'type': 'm.reaction',
          'sender': '@a:x',
          'origin_server_ts': 2,
          'content': {
            'm.relates_to': {
              'rel_type': 'm.annotation',
              'event_id': '\$m',
              'key': '👍',
            },
          },
        },
      ],
    });
    await Future<void>.delayed(Duration.zero);
    await service.toggleReaction('!r:x', '\$m', '👍');
    expect(api.last('redact'), containsPair('eventId', '\$like'));
    api.respond('send_raw', {'eventId': '\$love'});
    await service.toggleReaction('!r:x', '\$m', '❤️');
    expect(api.last('send_raw')['type'], 'm.reaction');
  });

  test('a history page that races a sync gap is dropped', () async {
    api.respond('messages', {
      'events': [_message('\$1', 'old', 1)],
      'end': 'stale',
    });
    final gate = api.gates['messages'] = Completer<void>();
    final paging = service.loadOlder('!r:x');
    api.emit({
      'type': 'timeline',
      'roomId': '!r:x',
      'events': [_message('\$9', 'new', 9)],
      'limited': true,
      'prevBatch': 'p8',
    });
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await paging;
    expect(service.timeline('!r:x').items.map((item) => item.body), ['new']);
    api.gates.remove('messages');
    await service.loadOlder('!r:x');
    expect(api.last('messages')['from'], 'p8');
  });

  test('browser sign-in waits for the redirect, then finishes', () async {
    api
      ..respond('oauth_start', {'url': 'https://account.x/authorize?state=s'})
      ..respond('oauth_finish', {
        'userId': '@a:x',
        'deviceId': 'D',
        'accessToken': 't',
        'refreshToken': 'r',
        'oauthClientId': 'client-1',
        'homeserver': 'https://x',
      });
    Uri? opened;
    await service.signInWithBrowser(
      homeserver: 'https://x',
      deviceId: 'D',
      openUrl: (url) async {
        opened = url;
        // The browser follows the account server's redirect.
        final redirect = Uri.parse(
          api.last('oauth_start')['redirectUri'] as String,
        ).replace(queryParameters: {'code': 'c', 'state': 's'});
        final http = HttpClient();
        await (await http.getUrl(redirect)).close();
        http.close();
      },
    );
    expect(opened.toString(), 'https://account.x/authorize?state=s');
    expect(api.last('oauth_start'), containsPair('deviceId', 'D'));
    expect(
      Uri.parse(
        api.last('oauth_finish')['callbackUrl'] as String,
      ).queryParameters,
      {'code': 'c', 'state': 's'},
    );
    expect(sessions.single?['oauthClientId'], 'client-1');
    expect(service.signedIn, isTrue);

    // Refreshed tokens are stored; a refused refresh signs out.
    api.emit({
      'type': 'session',
      'session': {...service.session!, 'accessToken': 't2'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(sessions.last?['accessToken'], 't2');
    expect(service.session!['accessToken'], 't2');
    api.emit({'type': 'session_revoked'});
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(service.state, MatrixClientState.signedOut);
    expect(sessions.last, isNull);
  });

  test('a cancelled browser sign-in aborts the native flow', () async {
    api.respond('oauth_start', {'url': 'https://account.x/authorize'});
    final signIn = service.signInWithBrowser(
      homeserver: 'https://x',
      openUrl: (_) async => service.cancelBrowserSignIn(),
    );
    await expectLater(signIn, throwsStateError);
    expect(api.ops, contains('oauth_abort'));
    expect(api.ops, isNot(contains('oauth_finish')));
    expect(service.state, MatrixClientState.signedOut);
    expect(service.browserSignInPending, isFalse);
  });

  test('carrier to-device events are handed on; sign-out clears', () async {
    api.emit({
      'type': 'to_device',
      'event': {
        'type': 'dev.conest.carrier.v1',
        'sender': '@b:x',
        'content': {'v': 1},
      },
    });
    await Future<void>.delayed(Duration.zero);
    expect(toDevice.single['sender'], '@b:x');

    await service.signOut();
    expect(api.ops.last, 'logout');
    expect(sessions.last, isNull);
    expect(service.state, MatrixClientState.signedOut);
  });
}

import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/discord/discord_account.dart';
import 'package:conest/src/discord/discord_client.dart';
import 'package:conest/src/discord/discord_directory.dart';
import 'package:conest/src/discord/discord_oauth.dart';
import 'package:conest/src/discord/discord_service.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/ui/discord_directory_screen.dart';
import 'package:conest/src/ui/network_chat_sources.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Connection extends Fake
    implements DiscordConnection, DiscordAccessReader {
  @override
  Future<DiscordAccess> readAccess(String userId) async =>
      DiscordAccess.fromResponse(
        {
          'user': {'id': userId},
          'application': {'id': '100000000000000001', 'name': 'Viewer'},
          'scopes': ['identify', 'guilds', 'guilds.members.read'],
          'expires': '2027-01-03T00:00:00Z',
        },
        expected: userId,
        application: '100000000000000001',
        connections: false,
      );
  @override
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  }) async => DiscordDirectory.fromResponses(
    applicationId.endsWith('2')
        ? {
            'id': '43',
            'username': 'other',
            'avatar': '0123456789abcdef0123456789abcdef',
            'banner': 'a_0123456789abcdef0123456789abcdef',
          }
        : {'id': '42', 'username': 'person'},
    [
      {'id': '53', 'name': 'Acacia', 'owner': false, 'permissions': '16'},
      {
        'id': '54',
        'name': 'Maple',
        'owner': false,
        'permissions': '0',
        if (applicationId.endsWith('2'))
          'icon': 'a_0123456789abcdef0123456789abcdef',
        if (applicationId.endsWith('2'))
          'banner': '0123456789abcdef0123456789abcdef',
      },
    ],
  );
  @override
  Future<DiscordMembership> membership(String userId, String guildId) async =>
      DiscordMembership.fromResponse(
        {
          'user': {'id': userId},
          'roles': [],
          'communication_disabled_until': '2099-01-01T10:00:00Z',
          if (guildId == '53') 'flags': (1 << 3) | (1 << 7),
          if (guildId == '54') 'avatar': '0123456789abcdef0123456789abcdef',
          if (guildId == '54') 'banner': '0123456789abcdef0123456789abcdef',
        },
        expected: userId,
        guildId: guildId,
      );

  @override
  Future<List<DiscordLinkedAccount>> connections(String userId) async =>
      DiscordLinkedAccount.fromResponse([
        {
          'id': '1',
          'name': 'Private Name',
          'type': 'steam',
          'verified': true,
          'visibility': 0,
          'friend_sync': true,
          'show_activity': false,
        },
        {
          'id': '2',
          'name': 'Profile Name',
          'type': 'github',
          'verified': true,
          'visibility': 1,
          'friend_sync': false,
          'show_activity': true,
        },
      ], expected: userId);

  @override
  void close() {}
}

class _ServerList extends _Connection {
  final requests = <String>[];
  final next = Completer<DiscordDirectory>();

  @override
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  }) async => DiscordDirectory.fromResponses(
    {'id': '42', 'username': 'person'},
    [
      for (var i = 0; i < 100; i++)
        {
          'id': '${1000 + i}',
          'name': 'Community ${i.toString().padLeft(3, '0')}',
          'owner': false,
          'permissions': '0',
        },
    ],
  );

  @override
  Future<DiscordDirectory> refresh(String userId) => next.future;

  @override
  Future<DiscordMembership> membership(String userId, String guildId) {
    requests.add(guildId);
    return super.membership(userId, guildId);
  }
}

class _Channel extends _Connection
    implements DiscordChannelAccess, DiscordChannelGateway, DiscordRetryInfo {
  @override
  Duration? retryIn;
  @override
  DiscordChannelGateway get posting => this;
  final chosen = const DiscordPostTarget(
    owner: '42',
    guild: '53',
    channel: '71',
    hook: '61',
    name: 'Announcements',
  );
  int prompts = 0;
  int cancelled = 0;
  bool lateResponse = false;
  int removed = 0;
  final forgotten = <DiscordPostTarget>[];
  Completer<DiscordPostTarget>? pending;
  Completer<String>? sending;
  final posts = <String>[];
  final edits = <(String, String)>[];
  final deletions = <String>[];
  int revision = 0;
  bool postControls = false;
  @override
  bool supportsPostReactions = true;
  final checks = <DiscordPostReceipt>[];
  Completer<List<DiscordPostReaction>>? counts;
  @override
  Future<List<DiscordPostReaction>> reactions(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
  ) async {
    checks.add(original);
    if (issue case final error?) throw error;
    return await counts?.future ?? const [];
  }

  Completer<void>? editing;
  DiscordPostingError? issue;
  @override
  Future<DiscordPostTarget> choose(
    DiscordDirectory current,
    DiscordBrowser open,
  ) async {
    prompts++;
    await open(Uri.https('discord.com', '/oauth2/authorize'));
    return pending?.future ?? Future.value(chosen);
  }

  @override
  void cancelChoice() {
    cancelled++;
    if (!lateResponse) pending?.completeError(DiscordSignInError.cancelled);
  }

  @override
  Future<DiscordPostReceipt> send(
    DiscordDirectory current,
    DiscordPostTarget target,
    String text,
  ) async {
    posts.add(text);
    if (retryIn != null) throw DiscordSignInError.rateLimited;
    if (issue case final error?) throw error;
    final id = await (sending?.future ?? Future.value('${87 + posts.length}'));
    return DiscordPostReceipt(
      id,
      text,
      revision: postControls ? ++revision : null,
    );
  }

  @override
  Future<DiscordPostReceipt> editPost(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
    String text,
  ) async {
    edits.add((original.id, text));
    if (issue case final error?) throw error;
    await editing?.future;
    return DiscordPostReceipt(original.id, text, revision: ++revision);
  }

  @override
  Future<void> deletePost(
    DiscordDirectory current,
    DiscordPostTarget target,
    DiscordPostReceipt original,
  ) async {
    deletions.add(original.id);
    if (issue case final error?) throw error;
  }

  @override
  Future<void> remove(
    DiscordDirectory current,
    DiscordPostTarget target,
  ) async {
    removed++;
  }

  @override
  Future<void> forget(
    DiscordDirectory current,
    DiscordPostTarget target,
  ) async {
    forgotten.add(target);
    if (issue case final error?) throw error;
  }
}

class _Invites extends _Connection implements DiscordInviteReader {
  int requests = 0;
  bool current = true;
  @override
  Duration? inviteWindow(DiscordDirectory current) =>
      this.current ? const Duration(seconds: 20) : null;

  @override
  Future<DiscordServerInvite?> readInvite(
    DiscordDirectory current,
    DiscordInviteLink link,
  ) async {
    requests++;
    return DiscordServerInvite.read(link, {
      'code': link.code,
      'type': 0,
      'guild': {'id': '53', 'name': 'Acacia'},
      'channel': {'id': '71', 'name': 'lobby'},
      'expires_at': link.code == 'old' ? '2000-01-03T00:00:00Z' : null,
    });
  }
}

class _Checked extends _Connection implements DiscordMembershipHistory {
  int requests = 0;
  bool shown = true;
  late final sample = DiscordMembership.fromResponse(
    {
      'user': {'id': '42'},
      'roles': [],
      'nick': 'Red Maple',
    },
    expected: '42',
    guildId: '53',
  );

  @override
  DiscordMemberChecks? checkedMemberships(DiscordDirectory current) =>
      shown ? (entries: [sample], validFor: const Duration(seconds: 3)) : null;
  @override
  void clearMemberships() => shown = false;
  @override
  DiscordMembership? recentMembership(
    DiscordDirectory current,
    String guildId,
  ) => null;
  @override
  Future<DiscordMembership> membership(String userId, String guildId) {
    requests++;
    return super.membership(userId, guildId);
  }

  @override
  Future<DiscordDirectory> refresh(String userId) =>
      authorize('100000000000000001', (_) async {}, includeConnections: false);
}

class _Throttled extends _Connection implements DiscordRetryInfo {
  int calls = 0;
  @override
  Duration get retryIn => const Duration(seconds: 5);
  @override
  Future<List<DiscordLinkedAccount>> connections(String userId) async {
    if (++calls == 1) throw DiscordSignInError.rateLimited;
    return super.connections(userId);
  }
}

class _ReturningAccount extends _Connection
    implements DiscordPersistentConnection {
  @override
  Future<void> Function(DiscordSavedLogin)? onVerified;
  @override
  Future<DiscordDirectory> resume(DiscordSavedLogin saved) async {
    await onVerified?.call(saved);
    return authorize(
      saved.applicationId,
      (_) async => throw StateError('unexpected browser request'),
      includeConnections: false,
    );
  }
}

class _PendingGrant extends _Connection implements DiscordLoginContinuation {
  @override
  final pending = DiscordPendingLogin(
    '42',
    'person',
    const Duration(seconds: 6),
  );
  int requests = 0;
  bool closed = false;
  @override
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  }) async => throw DiscordSignInError.unavailable;
  @override
  Future<DiscordDirectory> complete(DiscordPendingLogin review) {
    requests++;
    return super.authorize(
      '100000000000000001',
      (_) async {},
      includeConnections: false,
    );
  }

  @override
  void close() => closed = true;
}

class _Expired extends _ReturningAccount {
  @override
  Future<DiscordDirectory> resume(DiscordSavedLogin saved) async =>
      throw DiscordSignInError.expired;
}

class _Directory extends Fake implements DiscordService {
  _Directory(
    void Function() changed, [
    DiscordSessionStore? store,
    DiscordConnection Function()? connection,
  ]) : accounts = DiscordAccounts(
         canConnect: () => true,
         changed: changed,
         store: store,
         connection:
             connection ??
             (store == null ? _Connection.new : _ReturningAccount.new),
       );
  @override
  final DiscordAccounts accounts;
  @override
  DiscordAccount get oauth => accounts.current;
  @override
  DiscordClient? get client => null;
}

class _Controller extends Fake implements MessengerController {
  _Controller([this.store, this.connection]);
  final DiscordConnection Function()? connection;
  final DiscordSessionStore? store;
  @override
  late final _Directory discord = _Directory(changes.notify, store, connection);
  final opened = <Uri>[];
  @override
  Future<void> openExternalUrl(Uri url) async => opened.add(url);
  bool hidden = false;
  @override
  Object appModeOwner = Object();
  @override
  AppMode get appMode => AppMode.discordOnly;
  final changes = _Notifications();
  @override
  bool showsChatNetwork(String network) => !hidden && network == 'discord';
  @override
  void addListener(VoidCallback listener) => changes.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      changes.removeListener(listener);
}

class _Notifications extends ChangeNotifier {
  void notify() => notifyListeners();
}

void main() {
  Finder control(String action) =>
      find.byKey(ValueKey('discord-channel-$action'));
  Future<_Controller> channelScreen(WidgetTester tester, _Channel api) async {
    final controller = _Controller(null, () => api);
    final accounts = controller.discord.accounts;
    addTearDown(accounts.dispose);
    addTearDown(controller.changes.dispose);
    final account = accounts.current;
    await account.connect(
      clientId: '100000000000000001',
      owner: account.selection,
      acceptedRisk: true,
      open: (_) async => throw StateError('unexpected login'),
    );
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Landing'))),
    );
    DiscordChatSource(
      controller,
    ).chats().single.open(tester.element(find.text('Landing')));
    await tester.pumpAndSettle();
    await tester.tap(control('posting'));
    await tester.pumpAndSettle();
    expect(api.prompts, 0);
    expect(control('text'), findsNothing);
    expect(find.textContaining('Approving creates a webhook'), findsOneWidget);
    expect(api.posts, isEmpty);
    return controller;
  }

  Future<void> tapAction(WidgetTester tester, String action) async {
    final finder = control(action);
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<_Controller> posted(WidgetTester tester, _Channel api) async {
    api.postControls = true;
    final controller = await channelScreen(tester, api);
    await tapAction(tester, 'choose');
    await tester.enterText(control('text'), 'first post');
    await tester.pump();
    await tapAction(tester, 'send');
    await tapAction(tester, 'recent');
    expect(api.posts, ['first post']);
    return controller;
  }

  testWidgets(
    'checking one webhook post shows reaction counts only on demand',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      final original = account.sentChannelPosts.single;
      await tester.enterText(control('text'), 'unsent');
      await tester.pump(const Duration(minutes: 5));
      expect(api.checks, isEmpty);
      final reply = api.counts = Completer<List<DiscordPostReaction>>();
      final refresh = tester
          .widget<TextButton>(control('reactions-88'))
          .onPressed!;
      refresh();
      refresh();
      await tester.pump();
      expect(api.checks, [original]);
      expect(tester.widget<TextButton>(control('open-88')).onPressed, isNull);
      reply.complete(const [
        (name: '👍', custom: false, count: 2),
        (name: 'wave', custom: true, count: 1),
        (name: null, custom: true, count: 3),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('👍 × 2'), findsOneWidget);
      expect(find.text(':wave: × 1'), findsOneWidget);
      expect(find.text('Custom emoji × 3'), findsOneWidget);
      expect(controller.opened, hasLength(1));
      await tapAction(tester, 'open-88');
      expect(
        controller.opened.last.toString(),
        'https://discord.com/channels/53/71/88',
      );
      expect(
        tester.widget<TextField>(control('text')).controller!.text,
        'unsent',
      );
      api.counts = null;
      await tapAction(tester, 'reactions-88');
      expect(find.text('Discord returned no reactions.'), findsOneWidget);
      expect(find.text('👍 × 2'), findsNothing);
      await tester.pump(const Duration(minutes: 5));
      expect(api.checks, [original, original]);
      expect(api.posts, ['first post']);
      expect(api.edits, isEmpty);
      expect(api.deletions, isEmpty);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'a missing webhook post retires its review and Discord link',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final open = tester.widget<TextButton>(control('open-88')).onPressed!;
      final check = tester
          .widget<TextButton>(control('reactions-88'))
          .onPressed!;
      api.issue = DiscordPostingError.postChanged;
      await tapAction(tester, 'reactions-88');
      expect(find.textContaining('That post changed'), findsOneWidget);
      expect(controller.discord.oauth.sentChannelPosts, isEmpty);
      open();
      check();
      await tester.pump();
      expect(api.checks, hasLength(1));
      expect(controller.opened, hasLength(1));
      expect(control('edit-88'), findsNothing);
      expect(api.removed, 0);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'a late reaction snapshot cannot appear after sign-out',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      final reply = api.counts = Completer<List<DiscordPostReaction>>();
      final check = tester
          .widget<TextButton>(control('reactions-88'))
          .onPressed!;
      check();
      await tester.pump();
      expect(api.checks, hasLength(1));
      await controller.discord.accounts.signOutAll(account.selection);
      await tester.pump();
      reply.complete(const [(name: '👍', custom: false, count: 3)]);
      await tester.pumpAndSettle();
      check();
      expect(find.text('👍 × 3'), findsNothing);
      expect(account.sentChannelPosts, isEmpty);
      expect(api.checks, hasLength(1));
      expect(tester.takeException(), isNull);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'older webhook clients still expose edits without a reaction check',
    (tester) async {
      final api = _Channel()..supportsPostReactions = false;
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      expect(control('reactions-88'), findsNothing);
      expect(control('edit-88'), findsOneWidget);
      expect(
        await account.readPostReactions(
          account.incarnation!,
          account.directory!,
          account.postTarget!,
          account.sentChannelPosts.single,
        ),
        isNull,
      );
      expect(api.checks, isEmpty);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'edited webhook posts keep unsent drafts and require a new confirmation to delete',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      final original = account.sentChannelPosts.single;
      await tester.enterText(control('text'), 'separate draft');
      await tester.pump();
      await tapAction(tester, 'edit-88');
      final editor = control('edit-text');
      expect(tester.widget<TextField>(editor).controller!.text, 'first post');
      final confirm = control('post-confirm');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.enterText(editor, 'revised');
      await tester.pump();
      final stale = tester.widget<FilledButton>(confirm).onPressed!;
      await tapAction(tester, 'post-cancel');
      await tapAction(tester, 'recent');
      await tapAction(tester, 'edit-88');
      await tester.enterText(editor, 'revised');
      await tester.pump();
      stale();
      expect(api.edits, isEmpty);
      final reply = api.editing = Completer<void>();
      final submit = tester.widget<FilledButton>(confirm).onPressed!;
      submit();
      submit();
      await tester.pump();
      expect(api.edits, [('88', 'revised')]);
      reply.complete();
      await tester.pumpAndSettle();
      expect(find.text('Post updated.'), findsOneWidget);
      expect(account.sentChannelPosts.single.text, 'revised');
      expect(
        tester.widget<TextField>(control('text')).controller!.text,
        'separate draft',
      );
      expect(
        await account.deleteChannelPost(
          account.incarnation!,
          account.directory!,
          account.postTarget!,
          original,
        ),
        isFalse,
      );
      await tapAction(tester, 'recent');
      await tapAction(tester, 'delete-88');
      expect(api.deletions, isEmpty);
      expect(find.text('Delete this post from Discord?'), findsOneWidget);
      await tapAction(tester, 'post-confirm');
      expect(api.deletions, ['88']);
      expect(find.text('Post deleted.'), findsOneWidget);
      expect(account.sentChannelPosts, isEmpty);
      expect(control('recent'), findsNothing);
      expect(account.postTarget, same(api.chosen));
      expect(api.removed, 0);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'webhook changes never retry on no acknowledgement and retire stale messages only',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      await tapAction(tester, 'edit-88');
      await tester.enterText(control('edit-text'), 'edit in progress');
      await tester.pump();
      api.issue = DiscordPostingError.unconfirmed;
      await tapAction(tester, 'post-confirm');
      await tester.pump(const Duration(minutes: 1));
      expect(api.edits, [('88', 'edit in progress')]);
      expect(account.sentChannelPosts.single.text, 'first post');
      expect(
        tester.widget<TextField>(control('edit-text')).controller!.text,
        'edit in progress',
      );
      api.issue = DiscordPostingError.postChanged;
      await tapAction(tester, 'post-confirm');
      expect(find.textContaining('That post changed'), findsOneWidget);
      expect(account.sentChannelPosts, isEmpty);
      expect(account.postTarget, same(api.chosen));
      expect(account.directory?.userId, '42');
      expect(control('edit-text'), findsNothing);
      expect(api.edits, hasLength(2));
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'a retained webhook delete confirmation cannot follow a login switch',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final accounts = controller.discord.accounts;
      final account = accounts.current;
      final owner = account.incarnation!;
      final destination = account.postTarget!;
      final original = account.sentChannelPosts.single;
      final directory = account.directory!;
      await tapAction(tester, 'delete-88');
      final confirm = tester
          .widget<FilledButton>(control('post-confirm'))
          .onPressed!;
      accounts.add(account.selection);
      expect(account.sentChannelPosts, isEmpty);
      accounts.select(accounts.current.selection, directory);
      confirm();
      await tester.pumpAndSettle();
      expect(
        await account.deleteChannelPost(
          owner,
          directory,
          destination,
          original,
        ),
        isFalse,
      );
      expect(api.deletions, isEmpty);
      expect(account.sentChannelPosts.single, same(original));
      expect(find.text('first post'), findsNothing);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'channel posting requires consent then a separate explicit send and removal',
    (tester) async {
      final api = _Channel();
      final controller = await channelScreen(tester, api);
      await tester.tap(control('choose'));
      await tester.pumpAndSettle();
      expect(api.prompts, 1);
      expect(controller.opened, hasLength(1));
      expect(api.posts, isEmpty);
      expect(find.text('Channel ID · 71'), findsOneWidget);
      expect(find.textContaining('webhook · Announcements'), findsOneWidget);
      expect(find.text('Acacia'), findsOneWidget);
      final field = control('text');
      final send = control('send');
      expect(tester.widget<FilledButton>(send).onPressed, isNull);
      await tester.enterText(field, '🗺' * 1001);
      await tester.pump();
      expect(tester.widget<FilledButton>(send).onPressed, isNull);
      await tester.enterText(field, 'previous text');
      await tester.pump();
      final stale = tester.widget<FilledButton>(send).onPressed!;
      await tester.enterText(field, '  hello @everyone  ');
      await tester.pump();
      stale();
      expect(api.posts, isEmpty);
      api.sending = Completer<String>();
      final submit = tester.widget<FilledButton>(send).onPressed!;
      submit();
      submit();
      await tester.pump();
      expect(api.posts, ['  hello @everyone  ']);
      api.sending!.complete('88');
      await tester.pumpAndSettle();
      expect(find.text('Discord confirmed post 88.'), findsOneWidget);
      // Older native bridges provide the message ID without edit access.
      expect(control('recent'), findsNothing);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      submit();
      expect(api.posts, hasLength(1));
      await tester.ensureVisible(control('remove'));
      await tester.tap(control('remove'));
      await tester.pumpAndSettle();
      expect(api.removed, 0);
      final remove = control('remove-confirm');
      await tester.ensureVisible(remove);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(api.removed, 1);
      expect(find.text('Webhook removed from Discord.'), findsOneWidget);
      expect(control('text'), findsNothing);
      expect(controller.discord.oauth.directory, isNotNull);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'disconnecting a channel clears local drafts and posts without deleting the webhook',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      final login = account.directory!;
      final owner = account.incarnation!;
      final post = account.sentChannelPosts.single;
      await tester.enterText(control('text'), 'private draft');
      await tester.pump();
      final send = tester.widget<FilledButton>(control('send')).onPressed!;
      await tapAction(tester, 'remove');
      final remove = tester
          .widget<FilledButton>(control('remove-confirm'))
          .onPressed!;
      await tapAction(tester, 'end-cancel');
      await tapAction(tester, 'disconnect');
      expect(find.textContaining('webhook and posts stay'), findsOneWidget);
      final first = tester
          .widget<FilledButton>(control('disconnect-confirm'))
          .onPressed!;
      await tapAction(tester, 'end-cancel');
      await tapAction(tester, 'disconnect');
      first();
      remove();
      send();
      expect(api.forgotten, isEmpty);
      expect(api.removed, 0);
      await tapAction(tester, 'disconnect-confirm');
      expect(api.forgotten, [api.chosen]);
      expect(account.directory, same(login));
      expect(account.postTarget, isNull);
      expect(account.sentChannelPosts, isEmpty);
      expect(find.textContaining('Channel disconnected.'), findsOneWidget);
      expect(find.text('private draft'), findsNothing);
      expect(api.prompts, 1);
      api.pending = Completer<DiscordPostTarget>()
        ..complete(
          const DiscordPostTarget(
            owner: '42',
            guild: '53',
            channel: '72',
            hook: '70',
            name: 'Another',
          ),
        );
      await tapAction(tester, 'choose');
      expect(find.text('Channel ID · 72'), findsOneWidget);
      expect(
        tester.widget<TextField>(control('text')).controller!.text,
        isEmpty,
      );
      expect(control('recent'), findsNothing);
      send();
      remove();
      first();
      expect(await account.removeChannel(owner, login, api.chosen), isFalse);
      expect(
        await account.disconnectChannel(owner, login, api.chosen),
        isFalse,
      );
      expect(
        await account.deleteChannelPost(owner, login, api.chosen, post),
        isFalse,
      );
      expect(api.forgotten, hasLength(1));
      expect(api.posts, ['first post']);
      expect(api.removed, 0);
      expect(api.deletions, isEmpty);
      expect(api.prompts, 2);
      expect(tester.takeException(), isNull);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'local channel disconnect preserves a provider retry deadline',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      final login = account.directory!;
      final owner = account.incarnation!;
      api.retryIn = const Duration(minutes: 2);
      await tester.enterText(control('text'), 'pending draft');
      await tester.pump();
      await tapAction(tester, 'send');
      final deadline = account.retryAt;
      expect(deadline, isNotNull);
      expect(tester.widget<TextButton>(control('remove')).onPressed, isNull);
      expect(await account.removeChannel(owner, login, api.chosen), isFalse);
      expect(
        await account.sendChannelText(owner, login, api.chosen, 'stale'),
        isNull,
      );
      expect(
        tester.widget<TextButton>(control('disconnect')).onPressed,
        isNotNull,
      );
      await tapAction(tester, 'disconnect');
      await tapAction(tester, 'disconnect-confirm');
      expect(api.forgotten, [api.chosen]);
      expect(account.directory, same(login));
      expect(account.postTarget, isNull);
      expect(account.sentChannelPosts, isEmpty);
      expect(account.retryAt, deadline);
      expect(find.text('pending draft'), findsNothing);
      expect(tester.widget<FilledButton>(control('choose')).onPressed, isNull);
      await account.chooseChannel(owner, login, Object(), (_) async {});
      expect(api.prompts, 1);
      expect(api.posts, ['first post', 'pending draft']);
      expect(api.removed, 0);
      await tester.pump(const Duration(minutes: 2, seconds: 1));
      expect(account.retryAt, isNull);
      expect(
        tester.widget<FilledButton>(control('choose')).onPressed,
        isNotNull,
      );
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'unconfirmed channel disconnection keeps the current target and draft',
    (tester) async {
      final api = _Channel();
      final controller = await posted(tester, api);
      final account = controller.discord.oauth;
      final original = account.sentChannelPosts.single;
      await tester.enterText(control('text'), 'keep this');
      await tester.pump();
      api.issue = DiscordPostingError.disconnect;
      await tapAction(tester, 'disconnect');
      await tapAction(tester, 'disconnect-confirm');
      expect(
        find.textContaining('Could not confirm disconnection'),
        findsOneWidget,
      );
      expect(account.postTarget, same(api.chosen));
      expect(account.sentChannelPosts.single, same(original));
      expect(api.removed, 0);
      expect(api.forgotten, [api.chosen]);
      expect(api.prompts, 1);
      expect(
        tester.widget<TextField>(control('text')).controller!.text,
        'keep this',
      );
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'channel consent cancellation leaves the directory signed in',
    (tester) async {
      final api = _Channel()..pending = Completer<DiscordPostTarget>();
      final controller = await channelScreen(tester, api);
      await tester.tap(control('choose'));
      await tester.pump();
      await tester.tap(control('cancel'));
      await tester.pumpAndSettle();
      expect(api.cancelled, 1);
      expect(controller.discord.oauth.directory?.userId, '42');
      expect(controller.discord.oauth.postTarget, isNull);
      expect(api.posts, isEmpty);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsOneWidget);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'a channel approval arriving after the composer closes never activates',
    (tester) async {
      final api = _Channel()
        ..lateResponse = true
        ..pending = Completer<DiscordPostTarget>();
      final controller = await channelScreen(tester, api);
      await tester.tap(control('choose'));
      await tester.pump();
      await tester.tap(find.byType(BackButton));
      await tester.pump();
      expect(api.cancelled, 1);
      api.pending!.complete(api.chosen);
      await tester.pumpAndSettle();
      final account = controller.discord.oauth;
      expect(account.directory?.userId, '42');
      expect(account.busy, isFalse);
      expect(account.postTarget, isNull);
      expect(api.forgotten, [api.chosen]);
      expect(api.posts, isEmpty);
      expect(api.removed, 0);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'unconfirmed channel posts keep drafts until a destination changes',
    (tester) async {
      final api = _Channel()..issue = DiscordPostingError.unconfirmed;
      final controller = await channelScreen(tester, api);
      await tester.tap(control('choose'));
      await tester.pumpAndSettle();
      await tester.enterText(control('text'), 'private draft');
      await tester.pump();
      await tester.tap(control('send'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Check the channel in Discord'),
        findsOneWidget,
      );
      expect(
        tester.widget<TextField>(control('text')).controller!.text,
        'private draft',
      );
      await tester.pump(const Duration(minutes: 1));
      expect(api.posts, ['private draft']);
      api.issue = DiscordPostingError.changed;
      await tester.tap(control('send'));
      await tester.pumpAndSettle();
      expect(api.posts, hasLength(2));
      expect(find.textContaining('no longer available'), findsOneWidget);
      expect(find.text('private draft'), findsNothing);
      expect(controller.discord.oauth.postTarget, isNull);
      expect(controller.discord.oauth.directory, isNotNull);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'an old channel send and removal cannot follow a parked account round trip',
    (tester) async {
      final api = _Channel();
      final controller = await channelScreen(tester, api);
      await tester.tap(control('choose'));
      await tester.pumpAndSettle();
      final accounts = controller.discord.accounts;
      final account = accounts.current;
      final owner = account.selection;
      final directory = account.directory!;
      final target = account.postTarget!;
      await tester.enterText(control('text'), 'stale');
      await tester.pump();
      final oldSend = tester.widget<FilledButton>(control('send')).onPressed!;
      await tester.tap(control('remove'));
      await tester.pumpAndSettle();
      final oldRemove = tester
          .widget<FilledButton>(control('remove-confirm'))
          .onPressed!;
      accounts.add(owner);
      accounts.select(accounts.current.selection, directory);
      oldSend();
      oldRemove();
      await tester.pumpAndSettle();
      oldSend();
      oldRemove();
      expect(
        await account.sendChannelText(owner, directory, target, 'old'),
        isNull,
      );
      expect(await account.removeChannel(owner, directory, target), isFalse);
      expect(api.removed, 0);
      expect(api.posts, isEmpty);
      expect(find.text('stale'), findsNothing);
      expect(tester.takeException(), isNull);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'changing saved Discord permissions still requires the risk acknowledgement',
    (tester) async {
      final saved = <String, Object?>{
        'version': 1,
        'accounts': [
          {
            'id': '42',
            'application': '100000000000000001',
            'username': 'person',
            'connections': false,
            'refresh': 'synthetic-grant',
          },
        ],
      };
      final controller = _Controller(
        DiscordSessionStore(
          read: () => saved,
          write: (_, _) async => throw StateError('unexpected write'),
        ),
      );
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      var reviews = 0;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: DiscordOAuthPanel(
                controller: controller,
                visible: () => true,
                review: (access) async {
                  expect(access, (
                    action: DiscordConsentAction.replace,
                    applicationId: '100000000000000001',
                    userId: '42',
                    username: 'person',
                    connections: true,
                    remember: true,
                  ));
                  reviews++;
                  return false;
                },
              ),
            ),
          ),
        ),
      );
      final panel = find.byKey(const ValueKey('discord-replace-42'));
      if (!DiscordDirectory.features.reauthorize) {
        expect(panel, findsNothing);
        expect(find.text('Resume @person'), findsOneWidget);
        return;
      }
      await tester.tap(panel);
      await tester.pumpAndSettle();
      final links = find.byKey(const ValueKey('discord-replace-links-42'));
      expect(tester.widget<CheckboxListTile>(links).value, isFalse);
      await tester.tap(links);
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(links).value, isTrue);
      final submit = find.byKey(const ValueKey('discord-replace-browser-42'));
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(reviews, 1);
      expect(accounts.current.directory, isNull);
      expect(accounts.saved.single.connections, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  testWidgets(
    'verified Discord profile waits for explicit retry and disappears at expiry',
    (tester) async {
      final api = _PendingGrant();
      final controller = _Controller(null, () => api);
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => DiscordOAuthPanel(
                  controller: controller,
                  visible: () => true,
                  review: (_) async => false,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final retry = find.byKey(const ValueKey('discord-oauth-complete'));
      expect(accounts.signedIn, isFalse);
      expect(DiscordChatSource(controller).chats(), isEmpty);
      if (!DiscordDirectory.features.completeSignIn) {
        expect(retry, findsNothing);
        return;
      }
      final stale = tester.widget<FilledButton>(retry).onPressed!;
      expect(find.text('Continue as @person'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7));
      await tester.pumpAndSettle();
      expect(retry, findsNothing);
      expect(find.text('Continue as @person'), findsNothing);
      stale();
      await tester.pumpAndSettle();
      expect(api.requests, 0);
      expect(api.closed, isTrue);
      expect(accounts.signedIn, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'a refused saved login offers reviewed browser recovery for the same account',
    (tester) async {
      final stored = <String, Object?>{
        'version': 1,
        'accounts': [
          for (final id in ['42', '43'])
            {
              'id': id,
              'application': '100000000000000001',
              'username': 'person$id',
              'connections': id == '42',
              'refresh': 'synthetic-$id',
            },
        ],
      };
      final controller = _Controller(
        DiscordSessionStore(
          read: () => stored,
          write: (_, _) async => throw StateError('unexpected write'),
        ),
        _Expired.new,
      );
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.resume(
        account.selection,
        accounts.saved.firstWhere((s) => s.userId == '42'),
        acceptedRisk: true,
      );
      final reviews = <DiscordConsentReview>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: DiscordOAuthPanel(
                controller: controller,
                visible: () => true,
                review: (intent) async {
                  reviews.add(intent);
                  return false;
                },
              ),
            ),
          ),
        ),
      );
      final entry = find.byKey(const ValueKey('discord-oauth-saved-42'));
      await tester.ensureVisible(entry);
      await tester.pumpAndSettle();
      expect(find.text('Resume @person43'), findsOneWidget);
      if (!DiscordDirectory.features.reauthorize) {
        expect(find.text('Resume @person42'), findsOneWidget);
        return;
      }
      expect(find.text('Sign in again as @person42'), findsOneWidget);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(reviews.single, (
        action: DiscordConsentAction.replace,
        applicationId: '100000000000000001',
        userId: '42',
        username: 'person42',
        connections: true,
        remember: true,
      ));
      expect(account.busy, isFalse);
      expect(account.directory, isNull);
      expect(accounts.saved.length, 2);
      expect(find.textContaining('synthetic-'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  testWidgets(
    'closing Discord removes shortcuts and keeps resume separate from local sign-out',
    (tester) async {
      Map<String, Object?>? saved = {
        'version': 1,
        'accounts': [
          {
            'id': '43',
            'application': '100000000000000002',
            'username': 'other',
            'connections': false,
            'refresh': 'synthetic-grant',
          },
        ],
      };
      var reviews = 0;
      final controller = _Controller(
        DiscordSessionStore(
          read: () => saved,
          write: (value, current) async {
            if (current()) saved = value;
          },
        ),
      );
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      await accounts.current.resume(
        accounts.current.selection,
        accounts.saved.single,
        acceptedRisk: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => DiscordOAuthPanel(
                  controller: controller,
                  review: (_) async {
                    reviews++;
                    return true;
                  },
                  visible: () => true,
                ),
              ),
            ),
          ),
        ),
      );
      final source = DiscordChatSource(controller);
      final old = source.chats().single;
      final close = find.byKey(const ValueKey('discord-oauth-close-session'));
      final stale = tester.widget<OutlinedButton>(close).onPressed!;
      await tester.ensureVisible(close);
      await tester.pumpAndSettle();
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(source.chats(), isEmpty);
      expect(saved, isNotNull);
      final resume = find.text('Resume @other');
      await tester.ensureVisible(resume);
      await tester.pumpAndSettle();
      await tester.tap(resume);
      await tester.pumpAndSettle();
      expect(reviews, 1);
      expect(source.chats(), hasLength(1));
      stale();
      old.open(tester.element(close));
      await tester.pumpAndSettle();
      expect(find.text('Maple'), findsNothing);
      final signOut = tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey('discord-oauth-sign-out')),
          )
          .onPressed!;
      source.chats().single.open(tester.element(close));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Maple'));
      await tester.pumpAndSettle();
      expect(find.text('My membership'), findsOneWidget);
      signOut();
      await tester.pumpAndSettle();
      expect(saved, isNull);
      expect(source.chats(), isEmpty);
      expect(find.text('Maple'), findsNothing);
      expect(find.text('Load server icon'), findsNothing);
      expect(find.text('This account is no longer available.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  testWidgets(
    'Discord server comparison searches old names and closes on account change',
    (tester) async {
      final saved = <String, Object?>{
        'version': 1,
        'accounts': [
          {
            'id': '42',
            'application': '100000000000000001',
            'username': 'person',
            'connections': false,
            'refresh': 'synthetic-grant',
            'offline': {
              'owner': '42',
              'savedAt': 1234567890000,
              'servers': [
                {'id': '53', 'name': 'Oak'},
                {'id': '55', 'name': 'Pine'},
              ],
            },
          },
        ],
      };
      final controller = _Controller(
        DiscordSessionStore(
          read: () => saved,
          write: (_, _) async => throw StateError('unexpected write'),
        ),
      );
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      await accounts.current.resume(
        accounts.current.selection,
        accounts.saved.single,
        acceptedRisk: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => DiscordOAuthPanel(
                  controller: controller,
                  review: (_) async => true,
                  visible: () => true,
                ),
              ),
            ),
          ),
        ),
      );
      final compare = find.byKey(const ValueKey('discord-compare-servers'));
      if (!DiscordDirectory.features.changes) {
        expect(compare, findsNothing);
        expect(find.text('View offline list'), findsOneWidget);
        return;
      }
      final stale = tester.widget<TextButton>(compare).onPressed!;
      await tester.tap(compare);
      await tester.pumpAndSettle();
      expect(find.text('Newly listed'), findsOneWidget);
      expect(find.text('Renamed from Oak'), findsOneWidget);
      expect(find.text('No longer listed'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('discord-offline-search')),
        'oak',
      );
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsOneWidget);
      expect(find.text('Pine'), findsNothing);
      accounts.add(accounts.current.selection);
      await tester.pumpAndSettle();
      stale();
      await tester.pumpAndSettle();
      expect(find.text('This offline list is unavailable.'), findsOneWidget);
      expect(find.text('Acacia'), findsNothing);
      expect(find.text('Renamed from Oak'), findsNothing);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.offline,
  );

  testWidgets(
    'Discord invite review requires separate lookup and open, and expires with the login',
    (tester) async {
      final api = _Invites();
      final controller = _Controller(null, () => api);
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      DiscordChatSource(
        controller,
      ).chats().single.open(tester.element(find.text('Landing')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('person'));
      await tester.pumpAndSettle();
      Finder key(String value) => find.byKey(ValueKey('discord-invite$value'));
      final button = key('');
      if (!DiscordDirectory.features.serverInvite) {
        expect(button, findsNothing);
        return;
      }
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      final field = key('-input');
      final open = key('-open');
      Future<void> check(String input) async {
        final count = api.requests;
        await tester.enterText(field, input);
        await tester.pumpAndSettle();
        expect(api.requests, count);
        await tester.tap(key('-review'));
        await tester.pumpAndSettle();
      }

      await check('https://discord.gg.other/abc');
      expect(api.requests, 0);
      expect(open, findsNothing);
      await check('old');
      expect(find.text('This invite has expired.'), findsOneWidget);
      expect(open, findsNothing);
      await check('https://discord.gg/Ab_3');
      expect(find.text('Channel · lobby'), findsOneWidget);
      expect(find.text('Already in your Discord server list.'), findsOneWidget);
      expect(field, findsNothing);
      expect(controller.opened, isEmpty);
      await tester.ensureVisible(open);
      await tester.pumpAndSettle();
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(
        controller.opened.single.toString(),
        'https://discord.com/invite/Ab_3',
      );
      await check('new');
      final first = tester.widget<FilledButton>(open).onPressed!;
      await tester.pump(const Duration(seconds: 21));
      await tester.pumpAndSettle();
      first();
      expect(open, findsNothing);
      await check('new');
      final second = tester.widget<FilledButton>(open).onPressed!;
      api.current = false;
      second();
      await tester.pumpAndSettle();
      expect(open, findsNothing);
      api.current = true;
      await check('new');
      final last = tester.widget<FilledButton>(open).onPressed!;
      accounts.add(account.selection);
      last();
      await tester.pumpAndSettle();
      expect(open, findsNothing);
      expect(controller.opened, hasLength(1));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'recent Discord memberships support nickname search, retire and never request an automatic refresh',
    (tester) async {
      final api = _Checked();
      final controller = _Controller(null, () => api);
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      DiscordChatSource(
        controller,
      ).chats().single.open(tester.element(find.text('Landing')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('person'));
      await tester.pumpAndSettle();
      Finder key(String value) => find.byKey(ValueKey(value));
      final button = key('discord-member-checks');
      if (!DiscordDirectory.features.memberChecks) {
        expect(button, findsNothing);
        return;
      }
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      final search = key('discord-check-search');
      await tester.enterText(search, 'other');
      await tester.pump();
      expect(find.text('No matches.'), findsOneWidget);
      await tester.enterText(search, 'red maple');
      await tester.pump();
      final row = key('discord-check-53');
      expect(row, findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.text('Nickname · Red Maple'), findsOneWidget);
      expect(api.requests, 0);
      await tester.pageBack();
      await tester.pumpAndSettle();
      final stale = tester.widget<ListTile>(row).onTap!;
      api.shown = false;
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('No recent memberships.'), findsOneWidget);
      stale();
      await tester.pumpAndSettle();
      expect(find.text('Nickname · Red Maple'), findsNothing);
      expect(api.requests, 0);
      await account.refresh(account.directory!);
      await tester.pumpAndSettle();
      expect(search, findsNothing);
      expect(find.text('person'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'Discord photos are opt-in and old controls disappear on account switch',
    (tester) async {
      final controller = _Controller();
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.connect(
        clientId: '100000000000000002',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final context = tester.element(find.text('Landing'));
      DiscordChatSource(controller).chats().single.open(context);
      await tester.pumpAndSettle();
      await tester.tap(find.text('other'));
      await tester.pumpAndSettle();
      final avatar = find.byKey(const ValueKey('discord-avatar'));
      if (!DiscordDirectory.features.pictures) {
        expect(avatar, findsNothing);
        return;
      }
      final stale = tester.widget<TextButton>(avatar).onPressed!;
      final banners = DiscordDirectory.features.nativePictures;
      expect(
        find.text('Load profile banner'),
        banners ? findsOneWidget : findsNothing,
      );
      final maple = find.text('Maple');
      await tester.ensureVisible(maple);
      await tester.pumpAndSettle();
      await tester.tap(maple);
      await tester.pumpAndSettle();
      expect(find.text('Load server icon'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('discord-avatar'), skipOffstage: false),
        findsNothing,
      );
      final icon = tester
          .widget<TextButton>(find.byKey(const ValueKey('discord-server-icon')))
          .onPressed!;
      expect(
        find.text('Load server banner'),
        banners ? findsOneWidget : findsNothing,
      );
      expect(
        find.text('Load server profile banner'),
        banners ? findsOneWidget : findsNothing,
      );
      final member = find.byKey(const ValueKey('discord-member-avatar'));
      expect(
        member,
        DiscordDirectory.features.memberAvatar ? findsOneWidget : findsNothing,
      );
      final oldPhoto = DiscordDirectory.features.memberAvatar
          ? tester.widget<TextButton>(member).onPressed
          : null;
      accounts.add(account.selection);
      stale();
      icon();
      oldPhoto?.call();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Load server icon'), findsNothing);
      expect(find.text('Load profile photo'), findsNothing);
      expect(find.text('Load server profile photo'), findsNothing);
      expect(find.text('Load server profile banner'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'Discord rate limits wake the screen once and require manual retry',
    (tester) async {
      final api = _Throttled();
      final controller = _Controller(null, () => api);
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        includeConnections: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final context = tester.element(find.text('Landing'));
      DiscordChatSource(controller).chats().single.open(context);
      await tester.pumpAndSettle();
      final links = find.byKey(const ValueKey('discord-oauth-links'));
      final stale = tester.widget<TextButton>(links).onPressed!;
      await tester.tap(links);
      await tester.pumpAndSettle();
      stale();
      await tester.pump();
      expect(api.calls, 1);
      expect(find.textContaining('Try again after'), findsOneWidget);
      final refresh = find.widgetWithIcon(IconButton, Icons.refresh);
      expect(tester.widget<IconButton>(refresh).onPressed, isNull);
      final retry = find.byKey(const ValueKey('discord-oauth-retry'));
      expect(retry, findsNothing);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(api.calls, 1);
      expect(find.textContaining('Try again after'), findsNothing);
      expect(tester.widget<IconButton>(refresh).onPressed, isNotNull);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(api.calls, 2);
      expect(find.text('Private Name'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.connections,
  );

  testWidgets(
    'Discord exported history needs an explicit folder and retires on account change',
    (tester) async {
      final controller = _Controller();
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final context = tester.element(find.text('Landing'));
      DiscordChatSource(controller).chats().single.open(context);
      await tester.pumpAndSettle();
      await tester.tap(find.text('person'));
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('discord-export'));
      if (!DiscordDirectory.features.localExport) {
        expect(button, findsNothing);
        return;
      }
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      final select = find.byKey(const ValueKey('discord-export-folder'));
      expect(select, findsOneWidget);
      expect(find.textContaining('Only messages you sent'), findsOneWidget);
      final stale = tester.widget<FilledButton>(select).onPressed!;
      accounts.add(account.selection);
      stale();
      await tester.pumpAndSettle();
      expect(select, findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  Future<_Controller> directory(WidgetTester tester, _ServerList api) async {
    final controller = _Controller(null, () => api);
    final account = controller.discord.oauth;
    addTearDown(controller.discord.accounts.dispose);
    addTearDown(controller.changes.dispose);
    await account.connect(
      clientId: '100000000000000001',
      owner: account.selection,
      acceptedRisk: true,
      open: (_) async => throw StateError('unexpected browser request'),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ListenableBuilder(
          listenable: controller,
          builder: (context, _) => discordDirectoryHome(
            controller,
            settings: () => const SizedBox.shrink(),
          )!,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets(
    'Discord server list reuses rows until the directory or controls change',
    (tester) async {
      final api = _ServerList();
      final controller = await directory(tester, api);
      final first = find.byKey(const ValueKey('1000'));
      final row = tester.widget<ListTile>(first);
      expect(row.onTap, isNotNull);
      controller.changes.notify();
      await tester.pump();
      expect(tester.widget<ListTile>(first), same(row));
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pump();
      expect(tester.widget<ListTile>(first).onTap, isNull);
      api.next.complete(
        DiscordDirectory.fromResponses(
          {'id': '42', 'username': 'person'},
          [
            {
              'id': '1000',
              'name': 'Renamed',
              'owner': false,
              'permissions': '0',
            },
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Renamed'), findsOneWidget);
      expect(tester.widget<ListTile>(first).onTap, isNotNull);
      expect(api.requests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'Discord server list restores the filtered scroll position after details',
    (tester) async {
      final api = _ServerList();
      await directory(tester, api);
      final search = find.byKey(const ValueKey('discord-oauth-search'));
      await tester.enterText(search, 'Community 0');
      await tester.pumpAndSettle();
      final target = find.byKey(const ValueKey('1045'));
      await tester.scrollUntilVisible(
        target,
        360,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final before = tester.getTopLeft(target).dy;
      final mounted = tester.element(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(api.requests, ['1045']);
      expect(find.text('My membership').hitTestable(), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(target.hitTestable(), findsOneWidget);
      expect(tester.element(target), same(mounted));
      expect(tester.getTopLeft(target).dy, closeTo(before, 1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'Discord server list ignores a row removed by search',
    (tester) async {
      final api = _ServerList();
      final controller = await directory(tester, api);
      final old = tester.widget<ListTile>(find.byKey(const ValueKey('1000')));
      final favorite = find.byKey(const ValueKey('discord-favorite-1000'));
      final stale = DiscordDirectory.features.favorites
          ? tester.widget<IconButton>(favorite).onPressed
          : null;
      await tester.enterText(
        find.byKey(const ValueKey('discord-oauth-search')),
        'Community 001',
      );
      await tester.pumpAndSettle();
      expect(find.text('Community 000'), findsNothing);
      old.onTap!();
      stale?.call();
      await tester.pumpAndSettle();
      expect(api.requests, isEmpty);
      expect(controller.discord.oauth.favorites?.ids ?? [], isEmpty);
      await tester.tap(find.byKey(const ValueKey('1001')));
      await tester.pumpAndSettle();
      expect(api.requests, ['1001']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'server sorting changes the visible order and can be combined with search',
    (tester) async {
      final controller = _Controller();
      final account = controller.discord.oauth;
      addTearDown(account.dispose);
      addTearDown(controller.changes.dispose);
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final context = tester.element(find.text('Landing'));
      DiscordChatSource(controller).chats().single.open(context);
      await tester.pumpAndSettle();
      final menu = find.byKey(const ValueKey('discord-server-options'));
      final first = find.widgetWithText(ListTile, 'Acacia');
      final last = find.widgetWithText(ListTile, 'Maple');
      expect(tester.getTopLeft(first).dy, lessThan(tester.getTopLeft(last).dy));
      if (!DiscordDirectory.features.serverQuery) {
        expect(menu, findsNothing);
        return;
      }
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<Object>, 'Newest servers'),
      );
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(last).dy, lessThan(tester.getTopLeft(first).dy));
      await tester.enterText(
        find.byKey(const ValueKey('discord-oauth-search')),
        'Acacia',
      );
      await tester.pumpAndSettle();
      expect(first, findsOneWidget);
      expect(last, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'favorite shortcuts open locally and retire on removal or account change',
    (tester) async {
      final controller = _Controller();
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      final account = accounts.current;
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final context = tester.element(find.text('Landing'));
      final source = DiscordChatSource(controller);
      source.chats().single.open(context);
      await tester.pumpAndSettle();
      final star = find.byKey(const ValueKey('discord-favorite-54'));
      if (!DiscordDirectory.features.favorites) {
        expect(star, findsNothing);
        expect(source.chats(), hasLength(1));
        return;
      }
      await tester.ensureVisible(star);
      await tester.tap(star);
      await tester.pumpAndSettle();
      expect(account.favorites!.ids, ['54']);
      final filter = find.byKey(const ValueKey('discord-oauth-favorites'));
      await tester.ensureVisible(filter);
      await tester.tap(filter);
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsNothing);
      expect(find.text('Maple'), findsOneWidget);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
      final shortcut = source.chats().last;
      expect(shortcut.matches('maple'), isTrue);
      expect(shortcut.matches('acacia'), isFalse);
      expect(shortcut.preview, 'Maple');
      expect(shortcut.unread, 0);
      shortcut.open(context);
      await tester.pumpAndSettle();
      expect(find.text('My membership'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('discord-load-membership')));
      await tester.pumpAndSettle();
      expect(find.text('My membership'), findsOneWidget);
      final guild = account.directory!.guilds.last;
      account.setFavorite(account.selection, account.favorites!, guild, false);
      await tester.pumpAndSettle();
      expect(shortcut.preview, isEmpty);
      expect(find.text('This account is no longer available.'), findsOneWidget);
      account.setFavorite(account.selection, account.favorites!, guild, true);
      expect(shortcut.matches('maple'), isFalse);
      final fresh = source.chats().last;
      expect(fresh.matches('maple'), isTrue);
      accounts.add(account.selection);
      expect(fresh.preview, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'standalone Discord opens the directory and resets search on a quick account switch',
    (tester) async {
      final controller = _Controller();
      final accounts = controller.discord.accounts;
      addTearDown(accounts.dispose);
      addTearDown(controller.changes.dispose);
      Future<void> connect(String id) => accounts.current.connect(
        clientId: id,
        owner: accounts.current.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ListenableBuilder(
            listenable: controller,
            builder: (context, _) =>
                discordDirectoryHome(
                  controller,
                  settings: () => const Text('Profile settings'),
                ) ??
                const Text('Sign in'),
          ),
        ),
      );
      expect(find.text('Sign in'), findsOneWidget);
      await connect('100000000000000001');
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsOneWidget);
      accounts.add(accounts.current.selection);
      await connect('100000000000000002');
      await tester.pumpAndSettle();
      expect(find.text('@other'), findsOneWidget);
      final field = find.byKey(const ValueKey('discord-oauth-search'));
      await tester.enterText(field, 'maple');
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('discord-home-switch')));
      await tester.pumpAndSettle();
      final first = find.byKey(const ValueKey('discord-home-account-42'));
      final stale = tester.widget<ActionChip>(first).onPressed!;
      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(find.text('@person'), findsOneWidget);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(find.text('Acacia'), findsOneWidget);
      stale();
      await tester.tap(find.byKey(const ValueKey('discord-home-settings')));
      await tester.pumpAndSettle();
      expect(find.text('Profile settings'), findsOneWidget);
      controller.appModeOwner = Object();
      controller.changes.notify();
      await tester.pumpAndSettle();
      expect(find.text('Profile settings'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'linked account filters stay separate from the shared directory search',
    (tester) async {
      final controller = _Controller();
      final account = controller.discord.oauth;
      addTearDown(account.dispose);
      addTearDown(controller.changes.dispose);
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        includeConnections: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final row = DiscordChatSource(controller).chats().single;
      row.open(tester.element(find.text('Landing')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('discord-oauth-links')));
      await tester.pumpAndSettle();
      expect(find.text('Private Name'), findsOneWidget);
      expect(find.text('Profile Name'), findsOneWidget);
      expect(row.matches('private name'), isFalse);
      if (DiscordDirectory.features.sharing) {
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-friends')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Profile Name'), findsNothing);
        await tester.tap(find.text('Private Name'));
        await tester.pumpAndSettle();
        expect(find.text('Friend sync · On'), findsOneWidget);
        expect(find.text('Activity sharing · Off'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-friends')),
        );
      } else {
        expect(
          find.byKey(const ValueKey('discord-oauth-filter-friends')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('discord-oauth-filter-activity')),
          findsNothing,
        );
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-public')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Private Name'), findsNothing);
        expect(find.text('Profile Name'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('discord-oauth-filter-public')),
        );
      }
      await tester.enterText(
        find.byKey(const ValueKey('discord-oauth-linked-search')),
        'gitHub',
      );
      await tester.pumpAndSettle();
      expect(find.text('Private Name'), findsNothing);
      expect(find.text('Profile Name'), findsOneWidget);
      final result = tester.widget<Text>(find.text('Profile Name'));
      controller.changes.notify();
      await tester.pump();
      expect(tester.widget<Text>(find.text('Profile Name')), same(result));
      await account.disconnect(account.selection);
      await tester.pumpAndSettle();
      expect(find.text('Profile Name'), findsNothing);
      expect(row.preview, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'Discord server permissions filter and details stay in the directory',
    (tester) async {
      final controller = _Controller();
      final account = controller.discord.oauth;
      addTearDown(account.dispose);
      addTearDown(controller.changes.dispose);
      await account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final row = DiscordChatSource(controller).chats().single;
      row.open(tester.element(find.text('Landing')));
      await tester.pumpAndSettle();
      final control = find.byKey(const ValueKey('discord-oauth-server-filter'));
      expect(find.text('Maple'), findsOneWidget);
      if (DiscordDirectory.features.privileges) {
        await tester.tap(control);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Manage channels'));
        await tester.pumpAndSettle();
        expect(find.text('Maple'), findsNothing);
      } else {
        expect(control, findsNothing);
      }
      await tester.tap(find.text('Acacia'));
      await tester.pumpAndSettle();
      expect(find.text('My membership'), findsOneWidget);
      if (DiscordDirectory.features.privileges) {
        expect(
          find.textContaining('Communication timeout until'),
          findsOneWidget,
        );
        expect(find.text('Manage channels'), findsOneWidget);
        expect(find.text('Ban members'), findsNothing);
      } else {
        expect(find.text('My server permissions'), findsNothing);
      }
      final onboarding = find.text('Finish onboarding in Discord.');
      if (DiscordDirectory.features.membershipStatus) {
        expect(onboarding, findsOneWidget);
        expect(find.textContaining('AutoMod blocked'), findsOneWidget);
        expect(
          find.textContaining('suspended during the timeout'),
          findsOneWidget,
        );
      } else {
        expect(onboarding, findsNothing);
      }
      expect(row.matches('manage channels'), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'a Discord directory entry can search only its active account and retires on view change',
    (tester) async {
      final controller = _Controller();
      final view = ValueNotifier(Object());
      final source = DiscordChatSource(controller, view: view);
      final account = controller.discord.oauth;
      addTearDown(account.dispose);
      addTearDown(controller.changes.dispose);
      addTearDown(view.dispose);
      Future<void> connect() => account.connect(
        clientId: '100000000000000001',
        owner: account.selection,
        acceptedRisk: true,
        open: (_) async => throw StateError('unexpected browser request'),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('Landing'))),
      );
      final context = tester.element(find.text('Landing'));
      expect(source.active, isFalse);
      await connect();
      expect(source.active, isTrue);
      final row = source.chats().single;
      expect(row.network, 'discord');
      expect(row.matches('acac'), isTrue);
      expect(row.matches('54'), isTrue);
      expect(row.matches('person'), isTrue);
      expect(row.unread, 0);
      expect(row.at, isNull);
      controller.hidden = true;
      row.open(context);
      expect(row.preview, isEmpty);
      expect(row.searchText!(), isEmpty);
      expect(Navigator.of(context).canPop(), isFalse);
      controller.hidden = false;
      row.open(context);
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsOneWidget);
      await tester.tap(find.text('person'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('User ID · 42'), findsOneWidget);
      final review = find.byKey(const ValueKey('discord-oauth-access'));
      if (DiscordDirectory.features.authorization) {
        await tester.ensureVisible(review);
        await tester.pumpAndSettle();
        expect(review.hitTestable(), findsOneWidget);
        await tester.tap(review);
        await tester.pumpAndSettle();
        expect(find.text('Viewer'), findsOneWidget);
        expect(find.text('Authorized by @person'), findsOneWidget);
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('User ID · 42'), findsOneWidget);
      } else {
        expect(review, findsNothing);
      }
      view.value = Object();
      await tester.pumpAndSettle();
      expect(find.text('Acacia'), findsNothing);
      expect(row.preview, isEmpty);
      expect(row.matches('acac'), isFalse);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
      final previous = source.chats().single;
      await account.disconnect(account.selection);
      await connect();
      final next = source.chats().single;
      expect(next.id, previous.id);
      expect(next.session, isNot(same(previous.session)));
      expect(previous.searchText!(), isEmpty);
      previous.open(context);
      expect(Navigator.of(context).canPop(), isFalse);
    },
    skip: !DiscordDirectory.available,
  );
}

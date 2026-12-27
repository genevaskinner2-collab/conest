import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/profile/profile_avatar_cache.dart';
import 'package:flutter/foundation.dart' as foundation;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

ProfileAvatarKey _key(int i) => (profileId: 'user-$i', revision: 'v1');

class _Source implements ProfileAvatarSource {
  final reads = <ProfileAvatarKey>[];
  final replies = <Future<Uint8List?> Function()>[];

  @override
  Future<Uint8List?> thumbnail(ProfileAvatarKey key, int maxBytes) {
    expect(maxBytes, ProfileAvatarCache.maxThumbnailBytes);
    reads.add(key);
    if (replies.isEmpty) fail('Unexpected read');
    return replies.removeAt(0)();
  }

  void offer(int size) => replies.add(() async => Uint8List(size));
}

void main() {
  late _Source source;
  late ProfileAvatarCache cache;

  setUp(() {
    source = _Source();
    cache = ProfileAvatarCache(source);
    addTearDown(cache.close);
  });

  test('observers cannot dispose or reopen a revoked session', () async {
    final status = cache.closed;
    final changes = <bool>[];
    void observe() => changes.add(status.value);

    status.addListener(observe);
    expect(cache.closed, same(status));
    cache.close();
    if (status is foundation.ValueNotifier<bool>) status.value = false;
    cache.close();
    status.removeListener(observe);

    expect(status, isNot(isA<foundation.ChangeNotifier>()));
    expect(changes, [true]);
    expect(status.value, isTrue);
    expect(await cache.preview(_key(1)), isNull);
    expect(source.reads, isEmpty);
  });

  testWidgets('close hides a visible avatar next frame', (tester) async {
    const gif = 'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs=';
    source.replies.add(() async => base64Decode(gif));
    final bytes = (await cache.preview(_key(1)))!;
    final image = (await tester.runAsync(() => decodeImageFromList(bytes)))!;
    addTearDown(image.dispose);

    await tester.pumpWidget(
      ValueListenableBuilder<bool>(
        valueListenable: cache.closed,
        builder: (_, closed, _) =>
            closed ? const SizedBox.shrink() : RawImage(image: image),
      ),
    );
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, same(image));

    cache.close();
    expect(cache.closed.value, isTrue);
    await tester.pump();
    expect(find.byType(RawImage), findsNothing);
    expect(source.reads, [_key(1)]);
  });

  test('retains only the requested slice and shares immutable bytes', () async {
    final buffer = Uint8List(500000);
    buffer[5] = 7;
    source.replies.add(() async => Uint8List.sublistView(buffer, 5, 6));
    final avatar = (await cache.preview(_key(1)))!;
    buffer[5] = 9;
    expect(avatar.buffer.lengthInBytes, 1);
    expect(() => avatar[0] = 3, throwsUnsupportedError);
    expect(await cache.preview(_key(1)), [7]);
    expect(source.reads, [_key(1)]);
  });

  test('new revisions and new sessions cannot reuse a stale preview', () async {
    source.offer(1);
    source.offer(2);
    expect(await cache.preview(_key(1)), hasLength(1));
    const updated = (profileId: 'user-1', revision: 'v2');
    expect(await cache.preview(updated), hasLength(2));
    cache.close();
    expect(await cache.preview(updated), isNull);
    final next = _Source()..offer(3);
    final restarted = ProfileAvatarCache(next);
    addTearDown(restarted.close);
    expect(await restarted.preview(updated), hasLength(3));
  });

  test('coalesces reads and refuses work beyond the active limit', () async {
    final pending = Completer<Uint8List?>();
    final reads = <Future<Uint8List?>>[];
    for (var i = 0; i < ProfileAvatarCache.maxConcurrent; i++) {
      source.replies.add(() => pending.future);
      reads.add(cache.preview(_key(i)));
    }
    expect(cache.preview(_key(0)), same(reads.first));
    expect(await cache.preview(_key(99)), isNull);
    pending.complete(Uint8List(1));
    await Future.wait(reads);
    source.offer(1);
    expect(await cache.preview(_key(99)), hasLength(1));
  });

  test('close releases waiters and drops late results', () async {
    final pending = Completer<Uint8List?>();
    source.replies.add(() => pending.future);
    final result = cache.preview(_key(1));
    cache.close();
    cache.close();
    expect(await result, isNull);
    pending.complete(Uint8List(1));
    await pending.future;
    expect(await cache.preview(_key(1)), isNull);
    expect(source.reads, hasLength(1));
  });

  test('close before a cache hit is delivered suppresses the image', () async {
    source.offer(1);
    expect(await cache.preview(_key(1)), hasLength(1));
    final hit = cache.preview(_key(1));
    cache.close();
    expect(await hit, isNull);
    expect(source.reads, [_key(1)]);
  });

  test('close after source completion suppresses shared delivery', () async {
    final pending = Completer<Uint8List?>();
    source.replies.add(() => pending.future);
    final first = cache.preview(_key(1));
    final second = cache.preview(_key(1));
    expect(second, same(first));
    pending.complete(Uint8List(1));
    // Let the loader run, then close before its result reaches the caller.
    scheduleMicrotask(cache.close);
    expect(await first, isNull);
    expect(await second, isNull);
    expect(source.reads, [_key(1)]);
  });

  test('a closed source fails the preview without poisoning retries', () async {
    source.replies.add(() => throw StateError('source closed'));
    expect(await cache.preview(_key(1)), isNull);
    source.offer(1);
    expect(await cache.preview(_key(1)), hasLength(1));
    expect(source.reads, [_key(1), _key(1)]);
  });

  test('late source errors after sign-out leave waiters released', () async {
    final pending = Completer<Uint8List?>();
    source.replies.add(() => pending.future);
    final first = cache.preview(_key(1));
    final second = cache.preview(_key(1));
    cache.close();
    expect(await first, isNull);
    expect(await second, isNull);
    pending.completeError(StateError('source closed'));
    await Future<void>.delayed(Duration.zero);
    expect(await cache.preview(_key(1)), isNull);
    expect(source.reads, [_key(1)]);
  });

  for (final invalid in ['a\ud800', 'b\udfff']) {
    test('rejects malformed profile ID ${invalid.codeUnitAt(1)}', () async {
      source.offer(1);
      expect(await cache.preview((profileId: invalid, revision: 'v')), isNull);
      expect(source.reads, isEmpty);
    });

    test('rejects malformed revision ${invalid.codeUnitAt(1)}', () async {
      source.offer(1);
      expect(await cache.preview((profileId: 'u', revision: invalid)), isNull);
      expect(source.reads, isEmpty);
    });
  }

  test('preserves emoji and literal replacement characters', () async {
    const key = (profileId: 'u😀', revision: 'v\ufffd');
    source.offer(1);
    expect(await cache.preview(key), isNotNull);
    expect(source.reads, [key]);
  });

  test('malformed keys never reach the provider', () async {
    for (final id in ['', 'x' * 513]) {
      expect(await cache.preview((profileId: id, revision: 'v')), isNull);
      expect(await cache.preview((profileId: 'u', revision: id)), isNull);
    }
    expect(source.reads, isEmpty);
  });

  test('invalid thumbnails and failed reads are retryable', () async {
    source.replies.add(() => throw const FormatException());
    source.replies.add(() async => null);
    source.offer(0);
    source.offer(ProfileAvatarCache.maxThumbnailBytes + 1);
    for (var i = 0; i < 4; i++) {
      expect(await cache.preview(_key(1)), isNull);
    }
    source.offer(1);
    expect(await cache.preview(_key(1)), hasLength(1));
  });

  for (final size in [1, ProfileAvatarCache.maxThumbnailBytes]) {
    test('evicts the least recently used preview at $size bytes', () async {
      final count = size == 1
          ? ProfileAvatarCache.maxEntries
          : ProfileAvatarCache.maxBytes ~/ size;
      for (var i = 0; i < count; i++) {
        source.offer(size);
        await cache.preview(_key(i));
      }
      await cache.preview(_key(0));
      source.offer(size);
      await cache.preview(_key(count));
      await cache.preview(_key(0));
      source.offer(size);
      await cache.preview(_key(1));
      expect(source.reads, hasLength(count + 2));
      expect(source.reads.last, _key(1));
    });
  }
}

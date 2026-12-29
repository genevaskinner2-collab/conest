import 'dart:io';
import 'package:path/path.dart' as p;

import '../external_attachment.dart';
import '../messenger_controller.dart';
import '../telegram/telegram_client.dart';

/// TDLib needs a generated name only for a renamed or temporary input.
Future<void> sendTelegramAttachment({
  required MessengerController controller,
  required String path,
  required String name,
  required bool Function() current,
  required Future<bool> Function(bool partial) confirm,
  required Future<void> Function(String source, String? generatedName) send,
}) =>
    ExternalAttachmentPolicy(
      clean: controller.withoutFileMetadata,
      rename: controller.outgoingFileName,
    ).send(
      path: path,
      name: name,
      current: current,
      confirm: confirm,
      upload: (source, outgoing) => send(
        source,
        source != path || outgoing != p.basename(path) ? outgoing : null,
      ),
    );

/// Stage one photo at a time through the ordinary metadata policy. Keeping
/// each scope open until the nested submission returns gives every owned
/// copy a single cleanup path, even on denial of a later photo.
Future<void> withTelegramPhotoAlbum({
  required MessengerController controller,
  required List<({String path, String name})> selected,
  required bool Function() current,
  required Future<bool> Function(String name, bool partial) consent,
  required Future<({int width, int height})?> Function(String path) dimensions,
  required Future<void> Function(List<TelegramAlbumPhoto> photos) submit,
}) async {
  if (selected.length < 2 ||
      selected.length > 10 ||
      selected.any(
        (entry) => entry.path.trim().isEmpty || entry.name.trim().isEmpty,
      ) ||
      selected.map((entry) => p.canonicalize(entry.path)).toSet().length !=
          selected.length) {
    throw ArgumentError('Invalid photo selection.');
  }
  final choice = List.of(selected, growable: false);
  final prepared = <TelegramAlbumPhoto>[];
  Future<void> stage(int index) async {
    if (!current()) return;
    if (index == choice.length) {
      await submit(List.unmodifiable(prepared));
      return;
    }
    final photo = choice[index];
    await sendTelegramAttachment(
      controller: controller,
      path: photo.path,
      name: photo.name,
      current: current,
      confirm: (partial) => consent(photo.name, partial),
      send: (source, renamed) async {
        final stat = await FileStat.stat(source);
        if (!current()) return;
        if (stat.type != FileSystemEntityType.file ||
            stat.size <= 0 ||
            stat.size > 10 * 1024 * 1024) {
          throw StateError('Invalid photo.');
        }
        final size = await dimensions(source);
        if (size == null || !current()) return;
        prepared.add((
          upload: (
            path: source,
            name: renamed ?? p.basename(source),
            snapshot: stat,
          ),
          width: size.width,
          height: size.height,
        ));
        await stage(index + 1);
      },
    );
  }

  await stage(0);
}

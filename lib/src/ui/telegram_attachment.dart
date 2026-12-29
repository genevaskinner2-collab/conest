import 'package:path/path.dart' as p;

import '../external_attachment.dart';
import '../messenger_controller.dart';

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

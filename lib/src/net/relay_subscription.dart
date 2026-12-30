import 'dart:async';

/// Open a relay push stream only while this consumer is listening. Session
/// setup can outlive the poll slot, especially across a profile switch.
Stream<T> relaySubscription<T>({
  required Future<Stream<T>?> Function(bool Function() current) open,
  required Duration heartbeat,
  required T pulse,
}) {
  late final StreamController<T> controller;
  StreamSubscription<T>? inner;
  var attaching = false;
  Timer? beat;
  bool current() => controller.hasListener && !controller.isClosed;

  void done() {
    beat?.cancel();
    if (current()) unawaited(controller.close());
  }

  controller = StreamController<T>(
    onPause: () => inner?.pause(),
    onResume: () => inner?.resume(),
    onCancel: () async {
      beat?.cancel();
      // The producer can synchronously retire this slot from onListen,
      // before listen() has returned the subscription to cancel.
      if (attaching) await Future<void>.value();
      await inner?.cancel();
    },
    onListen: () async {
      try {
        final batches = await open(current);
        if (!current()) return;
        if (batches == null) {
          done();
          return;
        }
        attaching = true;
        try {
          inner = batches.listen(
            controller.add,
            onError: controller.addError,
            onDone: done,
          );
        } finally {
          attaching = false;
        }
        if (!current()) return;
        // A pause during asynchronous setup had no inner stream to pause.
        if (controller.isPaused) inner!.pause();
        if (!current()) return;
        beat = Timer.periodic(heartbeat, (_) {
          if (current() && !controller.isPaused) controller.add(pulse);
        });
      } catch (error, stack) {
        if (current()) {
          controller.addError(error, stack);
          done();
        }
      }
    },
  );
  return controller.stream;
}

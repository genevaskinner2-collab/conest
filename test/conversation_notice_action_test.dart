import 'dart:io';
import 'package:conest/src/conversation_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('notification action uses the installed ABI when available', () {
    final expected = Platform.environment['CONEST_NOTICE_ACTION_NATIVE'];
    if (expected != null) expect(nativeNoticeActionAvailable, expected == '1');
  });
  test('only early live actions can park before opening', () {
    NoticeAction early(int queued, {bool replay = false}) => noticeAction(
      NoticeRequest.reply,
      current: false,
      preview: 0,
      queued: queued,
      opening: true,
      replay: replay,
    );
    expect(early(31), NoticeAction.queue);
    expect(early(32), NoticeAction.ignore);
    expect(early(256), NoticeAction.ignore);
    expect(early(0, replay: true), NoticeAction.ignore);
    for (final kind in NoticeRequest.values) {
      expect(
        noticeAction(
          kind,
          current: false,
          preview: 0,
          target: true,
          typed: true,
          ringing: true,
          visible: true,
        ),
        NoticeAction.ignore,
      );
    }
  });
  test(
    'a legacy reply cannot mark read or disclose text on a private failure',
    () {
      NoticeAction reply({
        bool sent = false,
        bool visible = false,
        bool bounded = false,
        bool failed = false,
        int preview = 0,
      }) => noticeAction(
        NoticeRequest.reply,
        current: true,
        typed: true,
        target: true,
        sent: sent,
        visible: visible,
        bounded: bounded,
        failed: failed,
        preview: preview,
      );
      expect(reply(), NoticeAction.reply);
      expect(reply(sent: true), NoticeAction.ignore);
      expect(reply(sent: true, visible: true), NoticeAction.mark);
      expect(
        reply(sent: true, visible: true, failed: true),
        NoticeAction.ignore,
      );
      expect(reply(bounded: true), NoticeAction.failedFull);
      expect(reply(bounded: true, visible: true), NoticeAction.reply);
      expect(reply(failed: true), NoticeAction.failedFull);
      expect(reply(failed: true, preview: 1), NoticeAction.failedSender);
      expect(reply(failed: true, preview: 2), NoticeAction.failedHidden);
    },
  );
}

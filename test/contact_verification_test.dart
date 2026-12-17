import 'package:conest/src/account/account_model.dart';
import 'package:conest/src/sync/contact_verification.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 1);
  ContactVerification mark(String id) =>
      ContactVerification(byDeviceId: id, keyHash: 'current', at: now);

  // Membership fixtures only. No signing or device communication.
  AccountDeviceList roster({
    String account = 'a',
    List<String> ids = const ['phone', 'desktop'],
    String? revoked,
  }) => AccountDeviceList(
    accountId: account,
    version: 1,
    devices: [
      for (final id in ids)
        DeviceCert(
          accountId: account,
          deviceId: id,
          encryptionKeyBase64: '',
          signingKeyBase64: '',
          name: id,
          linkedAt: now,
          signatureBase64: '',
          proofSignatureBase64: '',
        ),
    ],
    revoked: {if (revoked != null) revoked: now},
    issuedAt: now,
    signatureBase64: '',
  );

  bool counts(
    ContactVerification evidence,
    AccountDeviceList? devices, {
    String hash = 'current',
  }) => evidence.countsFor(
    accountId: 'a',
    localDeviceId: 'phone',
    currentKeyHash: hash,
    devices: devices,
  );

  test('legacy and malformed records give no evidence', () {
    expect(ContactVerification.restore(null), isEmpty);
    expect(ContactVerification.restore('bad'), isEmpty);
    final valid = mark('phone').toJson();
    expect(
      ContactVerification.restore([
        null,
        {...valid, 'by': ''},
        {...valid, 'by': 'x' * 161},
        {...valid, 'keys': 'k' * 65},
        {...valid, 'keys': ''},
        {...valid, 'at': 42},
        {...valid, 'at': 'invalid'},
        {...valid, 'at': '0' * 100},
        valid,
      ]),
      isEmpty,
    );
  });

  test('restore bounds the list and normalizes timestamps', () {
    final json = mark('desktop').toJson();
    final restored = ContactVerification.restore([
      {...json, 'at': '2026-12-01T03:00:00+03:00'},
      for (var i = 0; i < 10; i++) mark('device$i').toJson(),
    ]);
    expect(restored, hasLength(8));
    expect(restored.first.toJson(), json);
    expect(restored.last.byDeviceId, 'device6');
    expect(restored.clear, throwsUnsupportedError);
  });

  test('only a current local comparison counts without a roster', () {
    expect(counts(mark('phone'), null), isTrue);
    expect(counts(mark('phone'), null, hash: 'changed'), isFalse);
    expect(counts(mark('desktop'), null), isFalse);
  });

  test('recheck saved evidence after rotation, removal or revocation', () {
    final json = mark('desktop').toJson();
    final saved = ContactVerification.restore([json]).single;
    expect(counts(saved, roster()), isTrue);
    expect(counts(saved, roster(), hash: 'changed'), isFalse);
    expect(counts(saved, roster(ids: ['phone'])), isFalse);
    expect(counts(saved, roster(ids: ['desktop'])), isFalse);
    expect(counts(saved, roster(revoked: 'desktop')), isFalse);
    expect(counts(saved, roster(revoked: 'phone')), isFalse);
    expect(counts(mark('phone'), roster(revoked: 'phone')), isFalse);
  });

  test('a different account cannot supply the roster', () {
    final other = roster(account: 'b');
    expect(counts(mark('desktop'), other), isFalse);
    expect(counts(mark('phone'), other), isFalse);
  });
}

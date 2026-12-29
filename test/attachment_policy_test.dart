import 'dart:io';

import 'package:conest/src/transfer/attachment_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mail = 128 << 10;
  const iroh = 1 << 20;
  const lan = 4 << 20;
  const day = Duration.microsecondsPerDay;

  test(
    'file negotiation keeps all deployed route and capability combinations',
    () {
      final mode = Platform.environment['CONEST_TRANSFER_OFFER_NATIVE'];
      if (mode != null) expect(AttachmentPolicy.isNative, mode == '1');
      for (var flags = 0; flags < 128; flags++) {
        final local = flags & 2 != 0;
        final online = flags & 4 != 0;
        final binary = local && flags & 8 != 0;
        final works = local && flags & 16 != 0;
        final direct =
            flags & 1 != 0 || local && !online || binary || flags & 32 != 0;
        final small = flags & 96 == 96 && !(works || binary);
        expect(
          AttachmentPolicy.blockSize(
            directOnly: flags & 1 != 0,
            lan: local,
            online: online,
            binaryLan: flags & 8 != 0,
            workingLan: flags & 16 != 0,
            iroh: flags & 32 != 0,
            smallIroh: flags & 64 != 0,
          ),
          direct ? (small ? iroh : lan) : mail,
          reason: 'flags=$flags',
        );
      }
      expect([mail, iroh, lan].map(AttachmentPolicy.windowFor), [8, 6, 4]);
    },
  );

  test('reported progress admits sparse tails and verification heartbeats', () {
    final mode = Platform.environment['CONEST_TRANSFER_PROGRESS_NATIVE'];
    if (mode != null) expect(AttachmentPolicy.nativeProgress, mode == '1');
    for (final block in [mail, iroh, lan]) {
      final size = 3 * block + 9;
      int? report(int n, int? exact, [int old = 0, int done = 0]) =>
          AttachmentPolicy.reportedBytes(
            bytes: size,
            block: block,
            count: 4,
            received: n,
            exact: exact,
            previous: old,
            previousBytes: done,
          );
      expect(report(1, null), block);
      expect(report(1, 9), 9);
      expect(report(1, null, 1, 9), 9);
      expect(report(2, block + 9, 1, 9), block + 9);
      expect(report(1, block, 2, block + 9), isNull);
      expect(report(1, 9, 1, block), isNull);
      expect(report(1, -1), isNull);
      expect(report(1, 10), isNull);
      expect(report(3, size), isNull);
      expect(report(4, size - 1), isNull);
      expect(report(4, size, 4, size), size);
      expect(report(4, null, 4, size), size);
      expect(report(4, null, 0, 1), isNull);
      expect(report(1 << 32, null), isNull);
    }
  });

  test(
    'attachment admission separates fixture sizes and resumed timestamps',
    () {
      const invalid = AttachmentAdmission.invalid;
      const admit = AttachmentAdmission.admit;
      AttachmentAdmission check(
        int size,
        int block, {
        int? count,
        int age = 0,
        bool fixture = false,
        bool old = false,
      }) => AttachmentPolicy.admit(
        bytes: size,
        block: block,
        count: count ?? (size + block - 1) ~/ block,
        ageUs: age,
        allowOld: old,
        fixture: fixture,
      );
      expect(check(1, mail, age: -day), admit);
      expect(check(1, mail, age: -day - 1, old: true), invalid);
      expect(check(1, mail, age: 30 * day), admit);
      expect(check(1, mail, age: 30 * day + 1), invalid);
      expect(check(1, mail, age: 31 * day, old: true), admit);
      expect(check(30 << 20, mail), admit);
      expect(check((30 << 20) + 1, mail), AttachmentAdmission.requiresDirect);
      for (final block in [iroh, lan]) {
        expect(check(2 << 30, block), admit);
        expect(check((2 << 30) + 1, block, fixture: true), invalid);
        expect(check(1, block, count: 2), invalid);
      }
      for (final size in [4000000000, 1 << 32]) {
        expect(check(size, lan), invalid);
        expect(check(size, iroh, fixture: true), invalid);
        expect(check(size, lan, fixture: true), admit);
      }
      expect(check(1, 0, count: 1), invalid);
      expect(check(1, (1 << 32) + mail, count: 1), invalid);
      expect(check(1, mail, count: (1 << 32) + 1), invalid);
    },
  );
}

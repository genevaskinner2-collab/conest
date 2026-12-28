"""Synthetic archives only. Run python3 -B -m unittest tool/device_lab/test_android_snapshot.py."""
import hashlib
from io import BytesIO
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent))
import android_snapshot as snap  # noqa: E402


def member(name, data=None, mode=0o700, fmt=tarfile.USTAR_FORMAT, mtime=1):
    info = tarfile.TarInfo(name)
    info.mode = mode
    info.mtime = mtime
    info.type = tarfile.DIRTYPE if data is None else tarfile.REGTYPE
    info.size = len(data or b'')
    return info.tobuf(format=fmt) + (data or b'') + bytes(-info.size % 512)


def replace(raw, offset, data):
    header = bytearray(raw[:512])
    header[offset:offset + len(data)] = data
    header[148:156] = b' ' * 8
    header[148:156] = f'{sum(header):06o}\0 '.encode()
    return bytes(header) + raw[512:]


def archive(*entries, pad=False):
    data = b''.join(entries) + bytes(1024)
    return data + (bytes(-len(data) % 10240) if pad else b'')


def inspect(*entries):
    return snap.inspect_archive(BytesIO(archive(*entries)))


class Pipe:
    """No seek, read-ahead or unbounded reads. Force partial headers and bodies."""
    def __init__(self, data):
        self.input = BytesIO(data)

    def read(self, size):
        if not 0 < size <= snap.CHUNK:
            raise AssertionError('unbounded read')
        return self.input.read(min(size, 137))


class SnapshotTest(unittest.TestCase):
    def invalid(self, raw):
        with self.assertRaises(snap.InvalidSnapshot):
            snap.inspect_archive(BytesIO(raw))

    def test_pipe_all_roots_long_prefix_unicode_and_empty_files(self):
        deep = './files/' + 'a' * 90
        data = bytes(range(256)) * (snap.CHUNK // 256 + 1)
        raw = archive(member('.'), member('./app_flutter'), member('./cache', mode=0o2771),
                      member('./files'), member('./shared_prefs'), member('./code_cache'),
                      member(deep), member(deep + '/файл.bin', data),
                      member('./cache/empty', b''), pad=True)
        snapshot = snap.inspect_archive(Pipe(raw))
        self.assertEqual(snapshot.summary(), dict(files=2, directories=7, bytes=len(data)))
        self.assertTrue(snap.compare(snapshot, snap.inspect_archive(BytesIO(raw)))['identical'])

    def test_order_mtime_gnu_and_optional_leading_dot(self):
        left = inspect(member('./files'), member('./files/x', b'x'))
        right = inspect(member('files/x', b'x', mtime=10, fmt=tarfile.GNU_FORMAT),
                        member('files', fmt=tarfile.GNU_FORMAT))
        self.assertTrue(snap.compare(left, right)['identical'])

    def test_compare_each_field_and_same_size_hash(self):
        before = inspect(member('.', mode=0o711), member('files'), member('files/old', b''),
                         member('files/x', b'x'), member('files/y', b'y'),
                         member('files/z', b'z'), member('files/dir'))
        after = inspect(member('.'), member('files'), member('files/new', b''),
                        member('files/x', b'y'), member('files/y', b'x', mode=0o600),
                        member('files/z', b'zz'), member('files/dir', b''))
        report = snap.compare(before, after)
        self.assertFalse(report['identical'])
        self.assertEqual(report['differences'],
                         dict(missing=1, extra=1, types=1, modes=2, sizes=1, contents=3))

    def test_reject_ambiguous_names_and_unapproved_roots(self):
        for path in ('/files/foo', '././files/foo', 'files//foo', 'files/../cache',
                     'files/./foo', 'files/foo/', 'files/foo\\bar', 'files/\nfoo',
                     'files/foo\0bar', './databases/data', 'files2/x', '.', 'cache'):
            with self.subTest(path=path):
                self.invalid(archive(member('files'), member(path, b'x')))
        self.invalid(archive(member('databases')))
        self.invalid(archive(member('files'), replace(member('files/z', b'z'), 345, b'..\0')))
        self.invalid(archive(member('files'), replace(member('x', b'z'), 345, b'files\0x')))

    def test_reject_duplicate_alias_missing_ancestors_and_file_ancestors(self):
        for entries in [(), (member('.'),), (member('files'), member('./files/')),
                        (member('files'), member('files/a', b'a'), member('./files/a', b'b')),
                        (member('files'), member('files/a/b', b'b')),
                        (member('files'), member('files/a', b'a'), member('files/a/b', b'b'))]:
            self.invalid(archive(*entries))

    def test_reject_links_devices_extensions_and_nonempty_directories(self):
        item = member('files/a', b'')
        for kind in (b'1', b'2', b'3', b'4', b'6', b'7', b'L', b'K', b'S', b'x', b'g'):
            with self.subTest(kind=kind):
                self.invalid(archive(member('files'), replace(item, 156, kind)))
        self.invalid(archive(member('files'), replace(item, 157, b'other')))
        self.invalid(archive(member('files'), replace(member('files/a', b'x'), 156, b'5')))

    def test_bad_headers_and_padding(self):
        data = member('files/a', b'abc')
        for item in (b'x' + data[1:], replace(data, 124, b'-1'), replace(data, 100, b'800'),
                     replace(data, 124, b'\x80'), replace(data, 257, b'junk'),
                     data[:-1] + b'x'):
            self.invalid(archive(member('files'), item))

    def test_truncation_and_ambiguous_trailers(self):
        data = archive(member('files'), member('files/x', b'abc'))
        for size in (0, 511, 512, 520, 1024, 1026, 1029, 1535, 1536, len(data) - 1):
            with self.subTest(size=size):
                self.invalid(data[:size])
        padded = data + bytes(-len(data) % 10240)
        for raw in (data[:-1] + b'x', data + b'x', data + bytes(512),
                    padded[:-1] + b'x', padded + b'\0', data + data, padded + padded):
            self.invalid(raw)

    def test_bounds_include_headers_file_padding_and_trailer(self):
        raw = archive(member('files'), member('files/x', b'abc'))
        with patch.object(snap, 'MAX_ENTRIES', 1):
            self.invalid(raw)
        with patch.object(snap, 'MAX_BYTES', len(raw) - 1):
            self.invalid(raw)
        with patch.object(snap, 'MAX_BYTES', len(raw)):
            snap.inspect_archive(Pipe(raw))
            self.invalid(raw + bytes(-len(raw) % 10240))
        declared = replace(member('files/a', b''), 124, b'77777777777\0')
        with self.assertRaisesRegex(snap.InvalidSnapshot, 'archive too large'):
            inspect(member('files'), declared)

    def test_cli_counts_only_no_paths_file_bytes_or_digests(self):
        payload = b'fixture-body'
        raw = archive(member('files'), member('files/fixture-name', payload))
        changed = archive(member('files'), member('files/fixture-name', b'X' * len(payload)))

        def run(status, *args, data=raw):
            proc = subprocess.run([sys.executable, '-B', snap.__file__, *args],
                                  input=data, capture_output=True, timeout=5)
            self.assertEqual(proc.returncode, status)
            self.assertEqual(proc.stderr, b'')
            for token in (b'fixture-', b'files/', payload, hashlib.sha256(payload).hexdigest().encode()):
                self.assertNotIn(token, proc.stdout)
            return json.loads(proc.stdout)

        with tempfile.TemporaryDirectory() as work:
            original = Path(work) / 'fixture-private.tar'
            self.assertFalse(run(2, original)['valid'])
            original.write_bytes(raw)
            self.assertTrue(run(0, '-')['valid'])
            self.assertTrue(run(0, original, '-')['identical'])
            self.assertEqual(run(1, original, '-', data=changed)['differences']['contents'], 1)
            self.assertFalse(run(2, original, '-', data=raw[:-1])['valid'])
            self.assertFalse(run(2, '-', '-')['valid'])


if __name__ == '__main__':
    unittest.main()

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


def member(name, data=None, mode=0o700, fmt=tarfile.USTAR_FORMAT, mtime=1, uid=0, gid=0):
    info = tarfile.TarInfo(name)
    info.mode = mode
    info.uid, info.gid = uid, gid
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

    def test_group_pieces_match_across_ustar_gnu_and_path_only_pax(self):
        groups = './files/attachments/groups'
        event = groups + '/' + 'a' * 64
        directory = event + '/' + 'b' * 64

        def capture(fmt, mode=0o600):
            entries = [member(path, fmt=fmt) for path in
                       ('.', './files', './files/attachments', groups, event, directory)]
            for item in ('0.piece', '1.piece'):
                entries.append(member(directory + '/' + item, b'piece', mode=mode, fmt=fmt))
            return snap.inspect_archive(Pipe(archive(*entries)))

        original = capture(tarfile.USTAR_FORMAT)
        for fmt in (tarfile.GNU_FORMAT, tarfile.PAX_FORMAT):
            with self.subTest(fmt=fmt):
                self.assertTrue(snap.compare(original, capture(fmt))['identical'])
                changed = snap.compare(original, capture(fmt, mode=0o640))
                self.assertEqual(changed['differences']['modes'], 2)

    def test_long_name_must_not_override_a_different_entry(self):
        parent = './files/' + 'a' * 90
        name = parent + '/piece.bin'
        dirs = (member('.'), member('./files'), member(parent))
        for fmt in (tarfile.GNU_FORMAT, tarfile.PAX_FORMAT):
            raw = member(name, b'x', fmt=fmt)
            extension, file = raw[:1024], raw[1024:]
            self.assertEqual(file[:100], name.encode()[:100])
            for bad in (
                    extension, extension + raw,
                    extension + replace(file, 0, b'./cache/'),
                    extension + replace(file, 99, b'\0'),
                    extension + replace(file, 156, b'2'),
                    extension + replace(file, 156, b'1'),
                    extension + replace(file, 157, b'target'),
                    extension + replace(file, 100, b'0100000\0'),
                    extension + replace(file, 156, b'5'),
                    replace(raw, 0, b'bad'),
                    replace(raw, 100, b'0004755\0'),
                    replace(raw, 157, b'link'),
                    replace(raw, 124, b'77777777777\0'),
                    raw[:1023] + b'x' + file,
                    raw + member(name, b'x'),
                    member(parent + '/piece/../file', b'x', fmt=fmt),
                    member(parent + '/piece//file', b'x', fmt=fmt),
                    member(parent + '/piece\nfile', b'x', fmt=fmt),
                    member(parent + '/piece\\file', b'x', fmt=fmt),
                    member(parent + '/' + 'x' * snap.MAX_PATH, b'x', fmt=fmt)):
                self.invalid(archive(*dirs, bad))
            size = int(raw[124:136].strip(b'\0 '), 8)
            self.invalid(archive(*dirs, raw[:511 + size] + b'x' + raw[512 + size:]))
            self.invalid(archive(*dirs, raw[:512 + size // 2])[:-1024])

    def test_pax_requires_exactly_one_path_and_no_embedded_overrides(self):
        parent = './files/' + 'a' * 90
        raw = member(parent + '/piece', b'contents', fmt=tarfile.PAX_FORMAT)
        size = int(raw[124:136].strip(b'\0 '), 8)
        payload = raw[512:512 + size]
        for bad in (
                b'0' + payload[1:],
                payload.replace(b'path=', b'uid ='),
                payload.replace(b'path=', b'linkpath='),
                payload[:-1] + b'\n10 size=1\n',
                payload[:-1] + b'\0\n'):
            header = replace(raw[:512], 124, f'{len(bad):011o}\0'.encode())
            self.invalid(archive(member('./files'), member(parent), header,
                                 bad.ljust(512, b'\0'), raw[1024:]))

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
                         dict(missing=1, extra=1, types=1, modes=2, uids=0, gids=0, sizes=1, contents=3))

    def test_numeric_owners_survive_long_headers_and_secondary_user_ids(self):
        uid = 3010037
        prefix = './files/' + 'a' * 91 + '/'
        self.assertEqual(len(prefix), 100)

        def capture(user, group):
            return inspect(member('./files'), member(prefix),
                           member(prefix + 'test', b'abc', uid=user, gid=group, fmt=tarfile.GNU_FORMAT))
        original = capture(uid, uid)
        self.assertTrue(snap.compare(original, capture(uid, uid))['identical'])
        changed = snap.compare(original, capture(uid + 1, uid + 2))
        self.assertFalse(changed['identical'])
        self.assertEqual(changed['differences']['uids'], 1)
        self.assertEqual(changed['differences']['gids'], 1)
        for offset in (108, 116):
            for value in (b'junk', b'\xff' * 8, b'\x80' + bytes(3) + b'\xff' * 4):
                self.invalid(archive(replace(member('./files'), offset, value)))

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

    def test_fragmented_payload_cannot_hide_extra_bytes_in_file_padding(self):
        directory = member('files')
        next_entry = member('files/next', b'next')
        for size in (1, 511, 512, 513, snap.CHUNK - 1, snap.CHUNK, snap.CHUNK + 1):
            payload = b'Z' * size
            entry = member('files/body', payload)
            raw = archive(directory, entry, next_entry)
            saved = snap.inspect_archive(Pipe(raw))
            self.assertEqual(saved.summary(), dict(files=2, directories=1, bytes=size + 4))
            self.assertEqual(saved._entries[b'files/body'].digest, hashlib.sha256(payload).digest())
            padding = -size % snap.BLOCK
            if not padding:
                continue
            end = len(directory) + len(entry)
            for offset in {end - padding, end - 1}:
                with self.subTest(size=size, offset=offset):
                    # The next header and body digest still match. A stray
                    # byte identical to the last payload byte is still invalid.
                    source = Pipe(raw[:offset] + b'Z' + raw[offset + 1:])
                    with self.assertRaisesRegex(snap.InvalidSnapshot, '^nonzero file padding$'):
                        snap.inspect_archive(source)
                    self.assertEqual(source.input.tell(), end)

    def test_text_mode_transport_corruption_is_never_normalized(self):
        body = b'\x00A\nB\r\nC\rD\xff'
        directory = member('files')
        entry = member('files/body', body)
        raw = archive(directory, entry, member('files/end', b'bound'))
        saved = snap.inspect_archive(Pipe(raw))
        self.assertEqual(saved._entries[b'files/body'].digest, hashlib.sha256(body).digest())
        # A text-mode bridge expands LF even after CR. The header still
        # verifies, but bytes from the body now spill into its padding.
        source = Pipe(raw.replace(b'\n', b'\r\n'))
        with self.assertRaisesRegex(snap.InvalidSnapshot, '^nonzero file padding$'):
            snap.inspect_archive(source)
        self.assertEqual(source.input.tell(), len(directory) + len(entry))
        # CRLF can also be the original file content. It must survive intact.
        expanded = body.replace(b'\n', b'\r\n')
        other = inspect(directory, member('files/body', expanded), member('files/end', b'bound'))
        self.assertEqual(other._entries[b'files/body'].digest, hashlib.sha256(expanded).digest())
        self.assertFalse(snap.compare(saved, other)['identical'])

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
        with patch.object(snap, 'MAX_NAME_BYTES', 11):
            self.invalid(raw)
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


class RestoreStreamTest(unittest.TestCase):
    uid = 10137
    gid = 20137
    long_dir = './files/' + 'a' * 91

    def profile(self, *, change=None, payload=b'data'):
        values = {
            '.': (None, 0o700, self.uid, self.uid),
            './cache': (None, 0o2771, self.uid, self.gid),
            './code_cache': (None, 0o2771, self.uid, self.gid),
            './files': (None, 0o700, self.uid, self.uid),
            self.long_dir: (None, 0o700, self.uid, self.uid),
            self.long_dir + '/x': (payload, 0o600, self.uid, self.uid),
            './cache/x': (b'cached', 0o600, self.uid, self.gid),
        }
        if change:
            change(values)
        return archive(*(member(name, body, mode, tarfile.GNU_FORMAT, uid=uid, gid=gid)
                         for name, (body, mode, uid, gid) in values.items()), pad=True)

    def stage(self, source, target, original, live):
        return snap.copy_restore_stream(Pipe(source), target, expected=original, current=live,
                                        app_uid=self.uid, cache_gid=self.gid)

    def test_partial_writes_preserve_descendants_and_leave_anchors_alone(self):
        class ShortWriter(BytesIO):
            def write(self, data):
                if len(data) > snap.CHUNK:
                    raise AssertionError('unbounded write')
                return super().write(data[:137])

        payload = b'Z' * (snap.CHUNK + 1)
        raw = self.profile(payload=payload)
        saved = snap.inspect_archive(Pipe(raw))
        current = snap.inspect_archive(Pipe(self.profile()))
        out = ShortWriter()
        self.assertEqual(self.stage(raw, out, saved, current), saved.summary())
        self.assertTrue(out.getvalue().endswith(bytes(1024)))
        with tarfile.open(fileobj=BytesIO(out.getvalue())) as staged:
            self.assertEqual(staged.getnames(),
                             ['./files', self.long_dir, self.long_dir + '/x', './cache/x'])
            self.assertEqual(staged.extractfile(self.long_dir + '/x').read(), payload)
            self.assertEqual(staged.getmember('./cache/x').gid, self.gid)
            self.assertEqual(staged.getmember('./cache/x').mode, 0o600)

    def test_anchors_and_inherited_groups_checked_before_output(self):
        raw = self.profile()
        saved = snap.inspect_archive(Pipe(raw))
        for edit in [
                lambda rows: rows.pop('.'),
                lambda rows: rows.pop('./code_cache'),
                lambda rows: rows.update({'.': (None, 0o755, self.uid, self.uid)}),
                lambda rows: rows.update({'./cache': (None, 0o771, self.uid, self.gid)}),
                lambda rows: rows.update({'./code_cache': (None, 0o2771, self.uid, self.uid)}),
                lambda rows: rows.update({'./cache/x': (b'x', 0o600, self.uid, self.uid)}),
                lambda rows: rows.update({'./cache/x': (b'x', 0o600, self.uid + 1, self.gid)}),
                lambda rows: rows.update({'./cache/x': (b'x', 0o4600, self.uid, self.gid)})]:
            invalid = snap.inspect_archive(Pipe(self.profile(change=edit)))
            for old, live in ((saved, invalid), (invalid, saved)):
                out = BytesIO()
                with self.assertRaises(snap.InvalidSnapshot):
                    self.stage(raw, out, old, live)
                self.assertEqual(out.getvalue(), b'')
        for uid, gid in ((self.uid + 1, self.gid + 1), (self.uid, self.uid), (0, 10000)):
            with self.assertRaises(snap.InvalidSnapshot):
                snap.validate_restore_anchors(saved, app_uid=uid, cache_gid=gid)

    def test_nested_cache_setgid_directories_must_survive_in_place(self):
        def nested(rows):
            rows['./code_cache/compiled'] = (None, 0o2700, self.uid, self.gid)
            rows['./code_cache/compiled/index'] = (b'abc', 0o600, self.uid, self.gid)

        raw = self.profile(change=nested)
        saved = snap.inspect_archive(Pipe(raw))
        preserve = snap.preserved_directories(saved, app_uid=self.uid, cache_gid=self.gid)
        self.assertEqual(preserve, {b'', b'cache', b'code_cache', b'code_cache/compiled'})
        out = BytesIO()
        self.stage(raw, out, saved, saved)
        with tarfile.open(fileobj=BytesIO(out.getvalue())) as staged:
            self.assertNotIn('./code_cache/compiled', staged.getnames())
            self.assertIn('./code_cache/compiled/index', staged.getnames())
        out = BytesIO()
        with self.assertRaises(snap.InvalidSnapshot):
            self.stage(raw, out, saved, snap.inspect_archive(Pipe(self.profile())))
        self.assertEqual(out.getvalue(), b'')

    def test_api35_primary_group_cache_layout_is_exact_and_cannot_switch(self):
        def primary(rows):
            for path in ('./cache', './code_cache'):
                rows[path] = (None, 0o771, self.uid, self.uid)
            rows['./cache/x'] = (b'cached', 0o600, self.uid, self.uid)

        raw = self.profile(change=primary)
        saved = snap.inspect_archive(Pipe(raw))
        flags = dict(app_uid=self.uid, cache_gid=self.uid)
        self.assertEqual(snap.preserved_directories(saved, **flags), snap.ANCHORS)
        out = BytesIO()
        snap.copy_restore_stream(Pipe(raw), out, expected=saved, current=saved, **flags)
        with tarfile.open(fileobj=BytesIO(out.getvalue())) as staged:
            self.assertNotIn('./cache', staged.getnames())
            self.assertNotIn('./code_cache', staged.getnames())
            self.assertEqual(staged.getmember('./cache/x').gid, self.uid)

        alternate = snap.inspect_archive(Pipe(self.profile()))
        self.assertFalse(snap.compare(saved, alternate)['identical'])
        for old, live, gid in [(saved, alternate, self.uid), (alternate, saved, self.gid),
                               (saved, saved, self.gid), (alternate, alternate, self.uid)]:
            out = BytesIO()
            with self.assertRaises(snap.InvalidSnapshot):
                snap.copy_restore_stream(Pipe(raw), out, expected=old, current=live,
                                         app_uid=self.uid, cache_gid=gid)
            self.assertEqual(out.getvalue(), b'')

        for mode, group in [(0o2771, self.uid), (0o771, self.gid), (0o2771, self.gid),
                            (0o770, self.uid)]:
            def mixed(rows):
                primary(rows)
                rows['./code_cache'] = (None, mode, self.uid, group)

            trial = snap.inspect_archive(Pipe(self.profile(change=mixed)))
            for gid in (self.uid, self.gid):
                with self.assertRaises(snap.InvalidSnapshot):
                    snap.validate_restore_anchors(trial, app_uid=self.uid, cache_gid=gid)

    def test_interruption_changed_source_or_stalled_writer_never_completes(self):
        raw = self.profile()
        saved = snap.inspect_archive(Pipe(raw))
        for source in (raw[:2100], raw + b'!', self.profile(payload=b'edit'),
                       self.profile(change=lambda rows: rows.pop('./cache/x'))):
            with self.assertRaises(snap.InvalidSnapshot):
                self.stage(source, BytesIO(), saved, saved)

        class Stalled:
            def write(self, _):
                return 0

        with self.assertRaises(snap.InvalidSnapshot):
            self.stage(raw, Stalled(), saved, saved)

    def test_matching_inventory_never_authorizes_rewriting_bad_padding(self):
        payload = b'fixture-body-' + b'Z' * snap.CHUNK
        raw = self.profile(payload=payload)
        saved = snap.inspect_archive(Pipe(raw))
        end = raw.index(payload) + len(payload)
        corrupt = raw[:end] + b'Z' + raw[end + 1:]
        out = BytesIO()
        with self.assertRaisesRegex(snap.InvalidSnapshot, '^nonzero file padding$'):
            self.stage(corrupt, out, saved, saved)
        self.assertTrue(out.getvalue().endswith(payload))
        self.assertNotIn(b'./cache/x', out.getvalue())


if __name__ == '__main__':
    unittest.main()

"""Validate or compare uncompressed Android Debug snapshots without extraction.

python3 -B tool/device_lab/android_snapshot.py ORIGINAL.tar [RESTORED.tar]

Use - for one stdin stream. Exit 0 means valid or identical, 1 means different,
and 2 means invalid or unreadable. Reports contain counts only. Matching bytes
and permissions cannot establish that the restored application can open them.
"""
from dataclasses import dataclass
import hashlib
from pathlib import Path
import json
import re
import sys
from typing import BinaryIO, NamedTuple


ROOTS = {b'app_flutter', b'cache', b'code_cache', b'files', b'shared_prefs'}
MAX_BYTES = 8 * 1024**3
MAX_ENTRIES = 100_000
CHUNK = 256 * 1024
BLOCK = 512
ZERO = bytes(BLOCK)
MAX_PATH = 4095
MAX_NAME_BYTES = 32 * 1024**2
ANCHORS = frozenset((b'', b'cache', b'code_cache'))


class InvalidSnapshot(ValueError):
    """Fixed messages only. Never include a path, data or raw tool errors."""


def _check(condition, reason):
    if not condition:
        raise InvalidSnapshot(reason)


class _Reader:
    def __init__(self, stream):
        self.stream = stream
        self.consumed = 0

    def read(self, size):
        data = self.stream.read(size)
        _check(isinstance(data, bytes) and len(data) <= size, 'invalid byte stream')
        self.consumed += len(data)
        _check(self.consumed <= MAX_BYTES, 'archive too large')
        return data

    def exact(self, size):
        data = bytearray()
        while len(data) < size:
            part = self.read(size - len(data))
            _check(part, 'truncated archive')
            data.extend(part)
        return bytes(data)

    def digest(self, size, target=None):
        digest = hashlib.sha256()
        remaining = size
        while remaining:
            part = self.read(min(remaining, CHUNK))
            _check(part, 'truncated file')
            digest.update(part)
            if target is not None:
                _write(target, part)
            remaining -= len(part)
        padding = self.exact(-size % BLOCK)
        _check(not any(padding), 'nonzero file padding')
        if target is not None:
            _write(target, padding)
        return digest.digest()

    def finish(self):
        # The first zero header has already been consumed. Permit the second
        # marker alone or full zero padding to the usual 20-block tar record.
        _check(self.exact(BLOCK) == ZERO, 'missing second end marker')
        padding = -self.consumed % (20 * BLOCK)
        first = self.read(1)
        if first:
            _check(padding and first == b'\0' and not any(self.exact(padding - 1))
                   and not self.read(1), 'unexpected trailing data')


def _number(field):
    _check(re.fullmatch(rb' *[0-7]+[\x00 ]*', field), 'invalid tar number')
    return int(field.rstrip(b' \0'), 8)


def _owner(field):
    # Toybox uses positive base-256 when a secondary user's ID no longer
    # fits seven octal digits. Reject negative, reserved and overflowing IDs.
    if field[0] == 0x80:
        value = int.from_bytes(field[1:], 'big')
        _check(2**21 <= value < 2**32 - 1, 'invalid numeric owner')
        return value
    return _number(field)


def _path_field(field):
    value, _, tail = field.partition(b'\0')
    _check(not any(tail), 'ambiguous path field')
    return value


def _header(header):
    # Read physical headers directly. High-level tar iterators resolve PAX
    # paths, fold certain aliases and may stop before validating the trailer.
    _check(_number(header[148:156]) == sum(header[:148]) + 8 * 32 + sum(header[156:]),
           'invalid header checksum')
    kind = header[156:157]
    _check(kind in (b'0', b'\0', b'5', b'L', b'x') and not any(header[157:257]),
           'unsupported archive entry')
    mode, size = _number(header[100:108]), _number(header[124:136])
    uid, gid = _owner(header[108:116]), _owner(header[116:124])
    _number(header[136:148])  # mtime is retained but excluded from comparisons.
    _check(mode <= 0o7777 and (kind != b'5' or size == 0), 'invalid mode or size')
    magic = header[257:265]
    _check(magic in (b'ustar\x0000', b'ustar  \0'), 'unsupported tar format')
    prefix, name = _path_field(header[345:500]), _path_field(header[:100])
    _check(name and not (prefix and magic == b'ustar  \0'), 'invalid tar name')
    return (prefix + b'/' + name if prefix else name), mode, size, kind, uid, gid


def _path(path, directory):
    if path in (b'.', b'./'):
        _check(directory, 'invalid app directory')
        return b''
    if path.startswith(b'./'):
        path = path[2:]
    if directory and path.endswith(b'/'):
        path = path[:-1]
    parts = path.split(b'/')
    _check(not re.search(rb'[\x00-\x1f\x7f\\]', path) and
           not any(p in (b'', b'.', b'..') or len(p) > 255 for p in parts), 'ambiguous member path')
    _check(parts[0] in ROOTS and (len(parts) > 1 or directory), 'outside approved roots')
    return path


def _member(header, reader):
    physical = header
    name, mode, size, kind, uid, gid = _header(header)
    if kind in (b'L', b'x'):
        # A group piece includes two 64-byte identifiers. Accept one
        # path-only record, never a link, global header or metadata chain.
        marker = b'././@LongLink' if kind == b'L' else b'././@PaxHeader'
        _check(name == marker and not any(header[345:500]) and mode <= 0o777
               and 0 < size <= MAX_PATH + 11, 'invalid long-name header')
        payload = reader.exact(size)
        padding = reader.exact(-size % BLOCK)
        _check(not any(padding), 'nonzero file padding')
        if kind == b'L':
            _check(payload.endswith(b'\0'), 'unterminated long name')
            name = payload[:-1]
        else:
            prefix = f'{size} path='.encode()
            _check(payload.startswith(prefix) and payload.endswith(b'\n'),
                   'expected a single PAX path record')
            name = payload[len(prefix):-1]
        _check(100 < len(name) <= MAX_PATH, 'invalid long-name size')
        # The physical header must independently describe the same prefix
        # and a regular file or directory. The extension cannot override a
        # different destination, permissions or type.
        header = reader.exact(BLOCK)
        physical += payload + padding + header
        short, mode, size, kind, uid, gid = _header(header)
        _check(kind in (b'0', b'\0', b'5') and not any(header[345:500])
               and short == name[:100], 'invalid long-name placeholder')
        # A regular file's 100-byte prefix can end at a component boundary.
        _path(short, kind == b'5' or short.endswith(b'/'))
    directory = kind == b'5'
    return _path(name, directory), mode, size, directory, uid, gid, physical


class _Entry(NamedTuple):
    mode: int
    uid: int
    gid: int
    size: int
    digest: bytes | None


@dataclass(frozen=True, repr=False)
class Snapshot:
    _entries: dict
    files: int
    size: int

    def summary(self):
        return dict(files=self.files, directories=len(self._entries) - self.files, bytes=self.size)


def inspect_archive(stream: BinaryIO) -> Snapshot:
    """Consume one non-seekable tar stream. Store metadata, never file bodies."""
    return _scan(stream)


def _write(target, data):
    remaining = memoryview(data)
    while remaining:
        written = target.write(remaining)
        _check(type(written) is int and 0 < written <= len(remaining), 'invalid staging write')
        remaining = remaining[written:]


def _scan(stream, *, target=None, expected=None, preserve=()):
    reader = _Reader(stream)
    entries = {}
    files = total = name_bytes = 0
    while True:
        header = reader.exact(BLOCK)
        if header == ZERO:
            reader.finish()
            break
        _check(len(entries) < MAX_ENTRIES, 'too many entries')
        path, mode, size, directory, uid, gid, physical = _member(header, reader)
        name_bytes += len(path)
        _check(name_bytes <= MAX_NAME_BYTES, 'too much path metadata')
        _check(path not in entries, 'duplicate member')
        _check(reader.consumed + size + (-size % BLOCK) + 2 * BLOCK <= MAX_BYTES,
               'archive too large')
        if expected is not None:
            prior = expected._entries.get(path)
            _check(prior is not None and prior[:4] == (mode, uid, gid, size)
                   and (prior.digest is None) == directory, 'backup metadata changed')
            if path not in preserve:
                _write(target, physical)
        digest = None if directory else reader.digest(size, target)
        if expected is not None:
            _check(digest == prior.digest, 'backup contents changed')
        entries[path] = _Entry(mode, uid, gid, size, digest)
        total += size
        files += int(not directory)
    _check(any(root in entries for root in ROOTS), 'no app roots')
    # A missing parent makes its restored permissions unknowable. Directory
    # records may occur after their children, but must be explicit.
    for path in entries:
        parent = path.rpartition(b'/')[0]
        if parent:
            _check(parent in entries and entries[parent].digest is None, 'invalid parent directory')
    return Snapshot(entries, files, total)


def validate_restore_anchors(snapshot: Snapshot, *, app_uid: int, cache_gid: int):
    """Bind both cache directories to the same independently observed layout."""
    _check(type(app_uid) is int and 0 < app_uid < 2**31 and 10000 <= app_uid % 100000 < 20000
           and type(cache_gid) is int and cache_gid in (app_uid, app_uid + 10000),
           'invalid Android app or cache identity')
    # Some API 35 installations use the app's primary group without setgid.
    # Select once from the original profile. Never infer a new mode on restore.
    cache_mode = 0o771 if cache_gid == app_uid else 0o2771
    for path in ANCHORS:
        mode, gid = (cache_mode, cache_gid) if path else (0o700, app_uid)
        _check(snapshot._entries.get(path) == _Entry(mode, app_uid, gid, 0, None),
               'missing or mismatched Android app or cache directory')
    for path, entry in snapshot._entries.items():
        if path in ANCHORS:
            continue
        parent = snapshot._entries[path.rpartition(b'/')[0]]
        # A run-as extraction cannot chown. Only inherited groups are reproducible.
        gid = parent.gid if parent.mode & 0o2000 else app_uid
        _check(entry.uid == app_uid and entry.gid == gid, 'unrestorable app ownership')
        _check(not entry.mode & (0o5000 if entry.digest is None else 0o7000),
               'unsupported special permissions')


def preserved_directories(snapshot: Snapshot, *, app_uid: int, cache_gid: int):
    """Private adapter only. Keep these relative directory inodes (b'' is '.').

    A non-root extractor's chmod can clear inherited setgid even if the
    requested mode contains it. Retain nested cache directories as well.
    """
    validate_restore_anchors(snapshot, app_uid=app_uid, cache_gid=cache_gid)
    return ANCHORS.union(path for path, entry in snapshot._entries.items()
                         if entry.digest is None and entry.gid == cache_gid and entry.mode & 0o2000)


def copy_restore_stream(source: BinaryIO, target: BinaryIO, *,
                        expected: Snapshot, current: Snapshot, app_uid: int, cache_gid: int):
    """Stage a tar omitting Android's app and protected cache directory records.

    Use a separately digest-verified, immutable backup and a private staging
    sink, never a live extractor. Discard partial output on any failure. The
    adapter must keep preserved_directories() intact, confirm producer and
    sink completion and compare an independent full snapshot after restore.
    """
    preserve = preserved_directories(expected, app_uid=app_uid, cache_gid=cache_gid)
    validate_restore_anchors(current, app_uid=app_uid, cache_gid=cache_gid)
    _check(all(current._entries.get(path) == expected._entries[path] for path in preserve),
           'required cache directory unavailable or changed')
    observed = _scan(source, target=target, expected=expected, preserve=preserve)
    _check(observed == expected, 'backup inventory changed')
    _write(target, ZERO + ZERO)
    return observed.summary()


def compare(original: Snapshot, restored: Snapshot) -> dict:
    """Compare exact names, types, permissions, IDs, sizes and hashes in memory."""
    before, after = original._entries, restored._entries
    counts = dict(missing=0, extra=0, types=0, modes=0, uids=0, gids=0, sizes=0, contents=0)
    for name, entry in before.items():
        if name not in after:
            counts['missing'] += 1
            continue
        new = after[name]
        counts['modes'] += int(entry.mode != new.mode)
        counts['uids'] += int(entry.uid != new.uid)
        counts['gids'] += int(entry.gid != new.gid)
        if (entry.digest is None) != (new.digest is None):
            counts['types'] += 1
        else:
            counts['sizes'] += int(entry.size != new.size)
            counts['contents'] += int(entry.digest != new.digest)
    counts['extra'] = len(after) - len(before) + counts['missing']
    return dict(identical=not any(counts.values()), differences=counts,
                original=original.summary(), restored=restored.summary())


def _load(source):
    if source == '-':
        return inspect_archive(sys.stdin.buffer)
    with Path(source).open('rb') as stream:
        return inspect_archive(stream)


def main(args):
    if args in (['--help'], ['-h']):
        print(__doc__)
        return 0
    try:
        _check(len(args) in (1, 2) and args.count('-') <= 1, 'expected one or two snapshots')
        original = _load(args[0])
        if len(args) == 1:
            report = dict(valid=True, **original.summary())
        else:
            report = compare(original, _load(args[1]))
    except (InvalidSnapshot, OSError) as error:
        reason = str(error) if isinstance(error, InvalidSnapshot) else 'snapshot read failed'
        print(json.dumps(dict(valid=False, error=reason)))
        return 2
    print(json.dumps(report, sort_keys=True))
    return 0 if report.get('identical', True) else 1


if __name__ == '__main__':
    raise SystemExit(main(sys.argv[1:]))

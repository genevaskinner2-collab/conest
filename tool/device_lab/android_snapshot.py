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
from typing import BinaryIO


ROOTS = {b'app_flutter', b'cache', b'code_cache', b'files', b'shared_prefs'}
MAX_BYTES = 8 * 1024**3
MAX_ENTRIES = 100_000
CHUNK = 256 * 1024
BLOCK = 512
ZERO = bytes(BLOCK)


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

    def digest(self, size):
        digest = hashlib.sha256()
        remaining = size
        while remaining:
            part = self.read(min(remaining, CHUNK))
            _check(part, 'truncated file')
            digest.update(part)
            remaining -= len(part)
        _check(not any(self.exact(-size % BLOCK)), 'nonzero file padding')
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


def _path_field(field):
    value, _, tail = field.partition(b'\0')
    _check(not any(tail), 'ambiguous path field')
    return value


def _member(header):
    # Read physical headers directly. High-level tar iterators resolve PAX
    # paths, fold certain aliases and may stop before validating the trailer.
    _check(_number(header[148:156]) == sum(header[:148]) + 8 * 32 + sum(header[156:]),
           'invalid header checksum')
    kind = header[156:157]
    _check(kind in (b'0', b'\0', b'5') and not any(header[157:257]),
           'unsupported archive entry')
    directory = kind == b'5'
    mode, size = _number(header[100:108]), _number(header[124:136])
    _check(mode <= 0o7777 and (not directory or size == 0), 'invalid mode or size')
    magic = header[257:265]
    _check(magic in (b'ustar\x0000', b'ustar  \0'), 'unsupported tar format')
    prefix, name = _path_field(header[345:500]), _path_field(header[:100])
    _check(name and not (prefix and magic == b'ustar  \0'), 'invalid tar name')
    path = prefix + b'/' + name if prefix else name
    if path in (b'.', b'./'):
        _check(directory, 'invalid app directory')
        return b'', mode, size, directory
    if path.startswith(b'./'):
        path = path[2:]
    if directory and path.endswith(b'/'):
        path = path[:-1]
    parts = path.split(b'/')
    _check(not re.search(rb'[\x00-\x1f\x7f\\]', path) and
           not any(p in (b'', b'.', b'..') for p in parts), 'ambiguous member path')
    _check(parts[0] in ROOTS and (len(parts) > 1 or directory), 'outside approved roots')
    return path, mode, size, directory


@dataclass(frozen=True, repr=False)
class Snapshot:
    _entries: dict
    files: int
    size: int

    def summary(self):
        return dict(files=self.files, directories=len(self._entries) - self.files, bytes=self.size)


def inspect_archive(stream: BinaryIO) -> Snapshot:
    """Consume one non-seekable tar stream. Store metadata, never file bodies."""
    reader = _Reader(stream)
    entries = {}
    files = total = 0
    while True:
        header = reader.exact(BLOCK)
        if header == ZERO:
            reader.finish()
            break
        _check(len(entries) < MAX_ENTRIES, 'too many entries')
        path, mode, size, directory = _member(header)
        _check(path not in entries, 'duplicate member')
        _check(reader.consumed + size + (-size % BLOCK) + 2 * BLOCK <= MAX_BYTES,
               'archive too large')
        entries[path] = (mode, size, None if directory else reader.digest(size))
        total += size
        files += int(not directory)
    _check(any(root in entries for root in ROOTS), 'no app roots')
    # A missing parent makes its restored permissions unknowable. Directory
    # records may occur after their children, but must be explicit.
    for path in entries:
        parent = path.rpartition(b'/')[0]
        if parent:
            _check(parent in entries and entries[parent][2] is None, 'invalid parent directory')
    return Snapshot(entries, files, total)


def compare(original: Snapshot, restored: Snapshot) -> dict:
    """Compare exact names, types, permissions, sizes and file hashes in memory."""
    before, after = original._entries, restored._entries
    counts = dict(missing=0, extra=0, types=0, modes=0, sizes=0, contents=0)
    for name, (mode, size, digest) in before.items():
        if name not in after:
            counts['missing'] += 1
            continue
        new_mode, new_size, new_digest = after[name]
        counts['modes'] += int(mode != new_mode)
        if (digest is None) != (new_digest is None):
            counts['types'] += 1
        else:
            counts['sizes'] += int(size != new_size)
            counts['contents'] += int(digest != new_digest)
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

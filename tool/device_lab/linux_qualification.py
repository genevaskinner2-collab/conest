"""Read-only inventory of quiescent Linux Debug trial copies.

Only inspect copies in a dedicated, private test account. The caller must
verify the extracted package, hold an exclusive lease, and contain networking
before startup. Use umask 077 for the trial. Neither the protected archive
nor launch reports are opened here. Supply their independent evidence to
verify() using desktop_rollback's existing protocol.
"""
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import hashlib
import json
import os
import stat
import sys

if __package__:
    from . import desktop_rollback as desktop
else:
    import desktop_rollback as desktop


CHUNK = 1024**2
MAX_DEPTH = 64
MAX_DESCRIPTOR = 4096
MARKER = desktop.DESCRIPTOR.rpartition('/')[2]


def _check(condition, reason):
    if not condition:
        raise ValueError(reason)


@dataclass(frozen=True, repr=False)
class Inventory:
    bundle: desktop._Bundle
    image: tuple  # immutable package: (Entry, mode), including native dependencies
    profile_modes: tuple


def _identity(info):
    return info.st_dev, info.st_ino


def _stamp(info):
    return (_identity(info), info.st_mode, info.st_uid, info.st_gid, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns)


@contextmanager
def _open(parent, name, *, directory):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    fd = os.open(name, flags | (os.O_DIRECTORY if directory else 0), dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


@contextmanager
def _root(path):
    # O_NOFOLLOW applies only to the last component of each open.
    with ExitStack() as stack:
        parent = stack.enter_context(_open(None, '/', directory=True))
        for part in path.split('/')[1:]:
            parent = stack.enter_context(_open(parent, part, directory=True))
        yield parent


def _unique(items):
    result = dict(items)
    _check(len(result) == len(items), 'duplicate portable descriptor field')
    return result


def _file(fd, name, info):
    descriptor = name == desktop.DESCRIPTOR
    if descriptor:
        _check(0 < info.st_size <= MAX_DESCRIPTOR, 'invalid portable descriptor size')
    sha = hashlib.sha256()
    metadata = bytearray()
    remaining = info.st_size
    while remaining:
        block = os.read(fd, min(remaining, CHUNK))
        _check(block, 'short file read')
        sha.update(block)
        if descriptor:
            metadata.extend(block)
        remaining -= len(block)
    _check(not os.read(fd, 1), 'file grew during inspection')
    if descriptor:
        try:
            profile = json.loads(metadata.decode('utf-8'), object_pairs_hook=_unique)
        except (ValueError, RecursionError):
            raise ValueError('invalid portable descriptor') from None
        _check(profile == desktop.portable_descriptor() and type(profile['version']) is int
               and profile['automaticStartupChecksEnabled'] is False,
               'expected a portable key-file trial')
    else:
        profile = None
    return desktop.Entry(name, _identity(info), 'file', info.st_size,
                         sha.hexdigest(), info.st_nlink), profile


def collect(layout, root, build, *, seed=False, components=None):
    """Hash a declared trial root without following links or retaining file data.

    Pass the trusted verify_candidate component map when available. Older
    packages can have a different component set. Runner and AOT hashes are
    always required independently in build. No startup is inferred here.
    """
    _check(sys.platform == 'linux' and type(layout) is desktop.Layout
           and layout.platform == 'linux' and type(build) is desktop.Build
           and root in (layout.baseline, layout.candidate)
           and (not seed or root == layout.baseline), 'unexpected Linux trial')
    image, entries, modes, seen = {}, [], {}, set()
    total = 0
    descriptor = None
    runner, app = desktop.IMAGES['linux']

    def visit(fd, path, before, depth):
        nonlocal descriptor, total
        mode = stat.S_IMODE(before.st_mode)
        directory = stat.S_ISDIR(before.st_mode)
        protected = path == desktop.PROFILE or path.startswith(desktop.PROFILE + '/')
        _check(len(seen) < desktop.MAX_ENTRIES and depth <= MAX_DEPTH
               and len(path.encode('utf-8')) <= 1024, 'inventory limit exceeded')
        _check(path != desktop.PROFILE or directory, 'expected a profile directory')
        _check(path != desktop.DESCRIPTOR or not directory, 'expected a portable descriptor file')
        _check(before.st_uid == os.geteuid() and before.st_dev == volume
               and before.st_ino > 0 and _identity(before) not in seen,
               'unexpected owner, mount or shared object')
        seen.add(_identity(before))
        _check(not mode & 0o7022 and mode & 0o400
               and (not protected or not mode & 0o077), 'unsafe trial permissions')
        if directory or path in (runner, 'conest_updater', 'lyrebird'):
            _check(mode & 0o100, 'missing search or execute permission')
        if directory:
            entry = desktop.Entry(path, _identity(before), 'dir')

            def child(name):
                _check(desktop._parts_valid((name,), False), 'invalid entry name')
                item = name if path == '.' else path + '/' + name
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                is_dir = stat.S_ISDIR(info.st_mode)
                _check(is_dir or (stat.S_ISREG(info.st_mode) and info.st_nlink == 1),
                       'expected independent directories and ordinary files')
                with _open(fd, name, directory=is_dir) as nested:
                    _check(_stamp(os.fstat(nested)) == _stamp(info), 'entry replaced before read')
                    visit(nested, item, info, depth + 1)
                _check(_stamp(os.stat(name, dir_fd=fd, follow_symlinks=False)) == _stamp(info),
                       'entry replaced after read')

            if path == desktop.PROFILE:
                _check(mode & 0o200, 'profile is not writable')
                # Verify the explicit portable marker before any profile payload.
                child(MARKER)
                _check(descriptor is not None, 'missing portable marker')
            with os.scandir(fd) as children:
                for item in children:
                    if path == desktop.PROFILE:
                        if item.name == MARKER:
                            continue
                        _check(not seed, 'seed profile is not empty')
                    child(item.name)
        else:
            total += before.st_size
            _check(total <= desktop.MAX_BYTES, 'trial exceeds size limit')
            entry, marker = _file(fd, path, before)
            if marker is not None:
                descriptor = marker
        _check(_stamp(os.fstat(fd)) == _stamp(before), 'entry changed during read')
        if protected:
            modes[path] = mode
        else:
            image[path] = (entry, mode)
        if protected or path in ('.', runner, app):
            entries.append(entry)

    try:
        with _root(root) as fd:
            start = os.fstat(fd)
            volume = start.st_dev
            visit(fd, '.', start, 0)
        with _root(root) as reopened:
            _check(_stamp(os.fstat(reopened)) == _stamp(start), 'trial root replaced')
    except (OSError, UnicodeError):
        raise ValueError('unable to read an independent Linux trial tree') from None

    # These two FFI loaders try the executable directory before lib/.
    _check(not {'libconest_native.so', 'libtdjson.so'}.intersection(image),
           'unexpected root-level library override')
    if components is not None:
        _check(type(components) is dict and runner in components and app in components,
               'missing trusted package components')
        for path, expected in components.items():
            _check(path in image and type(expected) is dict
                   and image[path][0].kind == 'file'
                   and image[path][0].size == expected.get('bytes')
                   and image[path][0].sha256 == expected.get('sha256'),
                   'package component mismatch')
    bundle = desktop.inspect_bundle(layout, root, build, descriptor, entries, seed=seed)
    return Inventory(bundle, tuple(image[k] for k in sorted(image)), tuple(sorted(modes.items())))


def _independent(baseline, candidate):
    ids = {e.identity for e in baseline.bundle.entries}
    ids.update(e.identity for e, _ in baseline.image)
    _check(not any(e.identity in ids for e in candidate.bundle.entries)
           and not any(e.identity in ids for e, _ in candidate.image),
           'shared Linux trial object')


def verify_clone(layout, baseline, clone):
    """Check independent files, contents and profile permissions before launch."""
    desktop.verify_clone(layout, baseline.bundle, clone.bundle)
    _check(baseline.profile_modes == clone.profile_modes, 'profile permissions changed')
    _independent(baseline, clone)


def verify(layout, *, archive_before, archive_after, seed, baseline, baseline_after,
           clone, upgraded, restarted, startups):
    """Require the unchanged package and independent startup evidence together."""
    _check(seed.image == baseline.image and baseline_after == baseline
           and clone.image == upgraded.image == restarted.image, 'trial package changed')
    verify_clone(layout, baseline, clone)
    for result in (upgraded, restarted):
        _independent(baseline, result)
    return desktop.verify(layout, archive_before=archive_before, archive_after=archive_after,
                          seed=seed.bundle, baseline=baseline.bundle, baseline_after=baseline_after.bundle,
                          clone=clone.bundle, upgraded=upgraded.bundle, restarted=restarted.bundle,
                          startups=startups)

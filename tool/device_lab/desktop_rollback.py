"""Offline desktop Debug package, clone and startup evidence. No paths opened.

The collector must use an isolated test account, keep networking contained
before process start, and never run an archived image. Supply resolved paths,
complete metadata from quiescent synthetic profiles and fresh per-launch
reports. Reject symlinks, junctions and reparse points during collection,
including ancestors. An offline manifest cannot enforce those host controls.
Inspect the verified inner ZIP stream with package_inventory() before launch.
Only the portable descriptor is parsed. Never supply vault or key contents.
"""
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import hashlib
import ntpath
from pathlib import PurePosixPath, PureWindowsPath
import re
import stat
import struct
import zipfile
import zlib


PROFILE = 'conest_data'
DESCRIPTOR = PROFILE + '/conest_storage_profile.json'
VAULT = PROFILE + '/conest.vault'
KEY = PROFILE + '/conest_vault_key.json'
NAME = 'lab-upgrade'
PHASES = ('baseline', 'upgrade', 'restart')
IMAGES = {'linux': ('conest', 'lib/libapp.so'), 'windows': ('conest.exe', 'data/app.so')}
MAX_ENTRIES = 8192
MAX_BYTES = 1024**3
MAX_PACKAGE = 512 * 1024**2
MAX_MEMBER = 192 * 1024**2


def _check(condition, reason):
    if not condition:
        raise ValueError(reason)


def _digest(value):
    return type(value) is str and re.fullmatch('[a-f0-9]{64}', value) is not None


def portable_descriptor():
    """Preseed beside the disposable baseline executable to avoid device fallback."""
    return dict(version=1, mode='portable', unlockMode='keyFile', automaticStartupChecksEnabled=False)


def _parts_valid(parts, windows):
    for part in parts:
        if part in ('', '.', '..') or re.search(r'[\x00-\x1f\x7f\\]', part):
            return False
        if windows:
            reserved = (ntpath.isreserved(part) if hasattr(ntpath, 'isreserved')
                        else PureWindowsPath(part).is_reserved())
            if reserved or part.endswith((' ', '.')) or re.search(r'[<>:"|?*]', part):
                return False
    return True


def _root(text, windows):
    _check(type(text) is str and 0 < len(text) <= 1024, 'invalid root')
    path = (PureWindowsPath if windows else PurePosixPath)(text)
    _check(path.is_absolute() and str(path) == text and len(path.parts) > 1
           and (re.fullmatch(r'[A-Za-z]:', path.drive) if windows else path.anchor == '/')
           and _parts_valid(path.parts[1:], windows), 'expected a canonical resolved root')
    return path


@dataclass(frozen=True, repr=False)
class Layout:
    platform: str
    archive: str
    baseline: str
    candidate: str
    evidence: str

    @classmethod
    def create(cls, platform, archive, baseline, candidate, evidence):
        return cls(platform, archive, baseline, candidate, evidence)

    def __post_init__(self):
        _check(self.platform in IMAGES, 'unsupported desktop target')
        seen = []
        for raw in (self.archive, self.baseline, self.candidate, self.evidence):
            path = _root(raw, self.platform == 'windows')
            _check(all(not path.is_relative_to(p) and not p.is_relative_to(path) for p in seen),
                   'overlapping desktop roots')
            seen.append(path)

    def launch(self, phase):
        """Exact argv, never a shell command. Only the baseline may create an identity."""
        _check(phase in PHASES, 'unknown phase')
        path = PureWindowsPath if self.platform == 'windows' else PurePosixPath
        root = self.baseline if phase == 'baseline' else self.candidate
        executable = path(root) / IMAGES[self.platform][0]
        report = path(self.evidence) / f'{phase}.json'
        return (str(executable), '--debug-run=none', '--debug-only-transport=lan',
                '--debug-wait=0', '--debug-deadline=120', f'--debug-report={report}',
                '--debug-exit') + ((f'--debug-name={NAME}',) if phase == 'baseline' else ())


@dataclass(frozen=True, repr=False)
class Build:
    """Independent Debug package hashes of the desktop runner and Flutter AOT image."""
    protocol_id: str
    runner_sha256: str
    app_sha256: str

    def __post_init__(self):
        _check(type(self.protocol_id) is str
               and re.fullmatch(r'debug-[1-9][0-9]{0,13}-([a-f0-9]{40})@\1', self.protocol_id)
               and _digest(self.runner_sha256) and _digest(self.app_sha256), 'invalid Debug build')


@dataclass(frozen=True, repr=False)
class Entry:
    """Bundle-relative POSIX path and host volume/file ID from a no-follow inventory."""
    path: str
    identity: tuple[int, int]
    kind: str  # 'dir' or 'file'
    size: int = 0
    sha256: str | None = None
    links: int = 1


@dataclass(frozen=True, repr=False)
class _Package:
    platform: str
    build: Build
    sha256: str
    members: tuple


def _hash(stream, size):
    digest = hashlib.sha256()
    while size:
        block = stream.read(min(size, 1024**2))
        _check(type(block) is bytes and 0 < len(block) <= size, 'short package read')
        digest.update(block)
        size -= len(block)
    _check(not stream.read(1), 'unexpected package data')
    return digest.hexdigest()


def package_inventory(stream, platform, build, *, sha256):
    """Hash every member of an immutable seekable inner Debug ZIP.

    Use packages[platform]['sha256'] from independent artifact verification.
    Pass the result as components= to the platform collector for every phase.
    No extraction. Older Debug payloads may have different sidecars.
    """
    _check(platform in IMAGES and type(build) is Build and _digest(sha256),
           'invalid expected desktop package')
    try:
        size = stream.seek(0, 2)
        _check(22 <= size <= MAX_PACKAGE, 'invalid desktop package size')
        stream.seek(0)
        _check(_hash(stream, size) == sha256, 'desktop package digest mismatch')
        # Both producers emit ordinary single-disk ZIPs without a comment.
        # Bound the directory before ZipFile materializes its entry objects.
        stream.seek(-22, 2)
        magic, disk, start, n, count, length, offset, comment = struct.unpack(
            '<4s4H2IH', stream.read(22))
        _check(magic == b'PK\x05\x06' and disk == start == comment == 0
               and 0 < n == count <= MAX_ENTRIES and length <= 16 * 1024**2
               and offset + length + 22 == size, 'invalid package directory')
        with zipfile.ZipFile(stream) as archive:
            members = _members(archive, platform, count)
    except (OSError, EOFError, RuntimeError, OverflowError, UnicodeError, struct.error,
            zipfile.BadZipFile, zlib.error):
        raise ValueError('unreadable desktop package') from None
    runner, app = IMAGES[platform]
    for path, digest in ((runner, build.runner_sha256), (app, build.app_sha256)):
        _check(path in members and members[path][1] == digest, 'incorrect Debug package image')
    return _Package(platform, build, sha256, tuple(sorted(members.items())))


def _members(archive, platform, count):
    # zip -r on Linux includes directories. Windows Compress-Archive can
    # omit parents and use backslashes. Both have a fixed outer directory.
    root = f'conest-debug-{platform}-x64/'
    windows = platform == 'windows'
    members, names, explicit = {}, {}, set()
    total = 0

    def add(name, value):
        previous = names.setdefault(name.casefold(), name)
        _check(previous == name and members.setdefault(name, value) == value
               and len(members) <= MAX_ENTRIES, 'ambiguous or oversized package tree')

    directory = (0, None, False)
    add('.', directory)
    _check(len(archive.infolist()) == count, 'inconsistent package directory')
    for info in sorted(archive.infolist(), key=lambda entry: entry.header_offset):
        raw = info.orig_filename.replace('\\', '/') if windows else info.orig_filename
        is_dir = raw.endswith('/')
        parts = raw[len(root):].removesuffix('/').split('/') if raw != root else []
        _check(raw.startswith(root) and len(parts) <= 64 and _parts_valid(parts, windows)
               and (not parts or parts[0].casefold() != PROFILE)
               and ':' not in raw and not any(p.endswith((' ', '.')) for p in parts),
               'unexpected desktop package path')
        name = '/'.join(parts) or '.'
        mode = info.external_attr >> 16
        _check(name not in explicit and len(name.encode('utf-8')) <= 1024
               and stat.S_IFMT(mode) in (0, stat.S_IFDIR if is_dir else stat.S_IFREG)
               and not info.external_attr & 0x400 and not info.flag_bits & 1
               and info.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
               and (info.file_size == 0 if is_dir else info.file_size <= MAX_MEMBER),
               'unsupported desktop package entry')
        explicit.add(name)
        total += info.file_size
        _check(total <= MAX_BYTES, 'expanded package too large')
        for i in range(1, len(parts)):
            add('/'.join(parts[:i]), directory)
        with archive.open(info) as source:
            digest = _hash(source, info.file_size)
        executable = not windows and bool(mode & stat.S_IXUSR)
        add(name, directory if is_dir else (info.file_size, digest, executable))
    return members


def _check_components(platform, build, image, components):
    if type(components) is _Package:
        _check(components.platform == platform and components.build == build,
               'unexpected desktop package binding')
        actual = tuple((path, (item.size, item.sha256, platform == 'linux'
                               and item.kind == 'file' and bool(mode & stat.S_IXUSR)))
                       for path, (item, mode) in sorted(image.items()))
        _check(actual == components.members, 'desktop package inventory mismatch')
        return components.sha256
    # Legacy component maps only attest the explicitly listed files.
    runner, app = IMAGES[platform]
    _check(type(components) is dict and runner in components and app in components,
           'missing trusted package components')
    for path, expected in components.items():
        _check(path in image and type(expected) is dict and image[path][0].kind == 'file'
               and type(expected.get('bytes')) is int and image[path][0].size == expected['bytes']
               and image[path][0].sha256 == expected.get('sha256'), 'package component mismatch')
    return None


@dataclass(frozen=True, repr=False)
class _Bundle:
    root: str
    build: Build
    entries: tuple
    image_ids: tuple
    key_digest: str | None
    package_sha256: str | None = None


def inspect_bundle(layout, root, build, descriptor, entries, *, seed=False, image=None, components=None):
    """Check '.', the runner, AOT image, and all of conest_data, including dirs."""
    _check(type(build) is Build and root in (layout.baseline, layout.candidate)
           and (not seed or root == layout.baseline), 'unexpected bundle')
    _check(descriptor == portable_descriptor() and type(descriptor['version']) is int
           and descriptor['automaticStartupChecksEnabled'] is False,
           'expected a synthetic portable key-file profile')
    runner, app = IMAGES[layout.platform]
    files, names, ids = {}, set(), set()
    total = 0
    for item in entries:
        _check(len(files) < MAX_ENTRIES and type(item) is Entry, 'invalid or oversized manifest')
        name = item.path
        windows = layout.platform == 'windows'
        _check(type(name) is str and len(name) <= 1024 and
               (name == '.' or _parts_valid(name.split('/'), windows)),
               'invalid inventory path')
        folded = name.casefold() if windows else name
        _check(folded not in names and (name in ('.', runner, app, PROFILE)
                                       or name.startswith(PROFILE + '/')), 'unexpected or duplicate path')
        names.add(folded)
        identity = item.identity
        _check(type(identity) is tuple and len(identity) == 2
               and all(type(n) is int and n >= 0 for n in identity)
               and identity[1] > 0 and identity not in ids, 'missing or shared object identity')
        ids.add(identity)
        _check(type(item.size) is int and item.size >= 0
               and ((item.kind == 'dir' and item.size == 0 and item.sha256 is None)
                    or (item.kind == 'file' and _digest(item.sha256)
                        and type(item.links) is int and item.links == 1)), 'unsupported filesystem entry')
        total += item.size
        _check(total <= MAX_BYTES, 'oversized synthetic bundle')
        files[name] = item
    for name in ('.', PROFILE):
        _check(name in files and files[name].kind == 'dir', 'missing bundle or profile root')
    for name in files:
        if name.startswith(PROFILE + '/'):
            parent = name.rpartition('/')[0]
            _check(parent in files and files[parent].kind == 'dir', 'missing profile directory')
    for name in (runner, app, DESCRIPTOR) + (() if seed else (VAULT, KEY)):
        _check(name in files and files[name].size > 0, 'missing required file')
    _check(not seed or len(files) == 5, 'baseline must start with only the portable descriptor')
    _check(files[runner].sha256 == build.runner_sha256 and files[app].sha256 == build.app_sha256,
           'unexpected executable or AOT image')
    package = None
    if components is not None:
        _check(type(image) is dict and all(k in image and image[k][0] == files[k]
               for k in ('.', runner, app)), 'inconsistent desktop inventory')
        package = _check_components(layout.platform, build, image, components)
    return _Bundle(root, build, tuple(files[k] for k in sorted(files)),
                   tuple(files[k].identity for k in ('.', runner, app, PROFILE)),
                   None if seed else files[KEY].sha256, package)


def _independent(baseline, candidate):
    protected = {e.identity for e in baseline.entries}
    _check(all(e.identity not in protected for e in candidate.entries), 'clone shares filesystem objects')


def verify_clone(layout, baseline, clone, *, require_exact=False):
    """Call before opening the candidate. Release gates require exact packages."""
    if require_exact or baseline.package_sha256 is not None or clone.package_sha256 is not None:
        _check(_digest(baseline.package_sha256) and _digest(clone.package_sha256),
               'exact desktop packages required')
    _check(baseline.root == layout.baseline and clone.root == layout.candidate
           and baseline.key_digest and baseline.build.protocol_id != clone.build.protocol_id
           and baseline.build.app_sha256 != clone.build.app_sha256, 'wrong upgrade pair')
    _independent(baseline, clone)

    def content(bundle):
        return [(e.path, e.kind, e.size, e.sha256) for e in bundle.entries
                if e.path.startswith(PROFILE + '/')]

    _check(content(baseline) == content(clone), 'incomplete or changed clone')


@dataclass(frozen=True, repr=False)
class Startup:
    argv: tuple[str, ...]
    exit_code: int
    launched: datetime
    exited: datetime
    report: dict  # Synthetic report fields only. Omit invite payloads and logs.


def _startup(layout, phase, build, observation):
    _check(observation.argv == layout.launch(phase) and type(observation.exit_code) is int
           and observation.exit_code == 0, 'unexpected startup arguments or process exit')
    data = observation.report
    _check(type(data) is dict and data.get('kind') == 'none' and data.get('name') == NAME
           and data.get('build') == build.protocol_id and data.get('onlyTransport') == 'lan'
           and data.get('deadlineReached', False) is False and 'phase' not in data,
           'unexpected Debug report')
    try:
        start, end = [datetime.fromisoformat(data[key].replace('Z', '+00:00'))
                      for key in ('startedAt', 'finishedAt')]
        _check(start.tzinfo == end.tzinfo == timezone.utc
               and observation.launched <= start <= end <= observation.exited
               and end - start <= timedelta(seconds=120), 'stale or overdue report')
    except (AttributeError, KeyError, TypeError, ValueError):
        raise ValueError('invalid report timing') from None
    identity = data.get('deviceId')
    _check(type(identity) is str and re.fullmatch('dev-[a-f0-9]{20}', identity), 'missing lab identity')
    steps = data.get('steps')
    required = (['identity'] if phase == 'baseline' else []) + ['only TransportKind.lan', 'invite']
    _check(type(steps) is list and len(steps) == len(required)
           and all(type(s) is dict and s.get('step') == name and s.get('ok') is True
                   for s, name in zip(steps, required))
           and steps[-2].get('result') == 'lan'
           and (phase != 'baseline' or steps[0].get('result') == identity), 'unexpected lab steps')
    _check(all(data.get(key) == [] for key in ('calls', 'chats', 'contacts', 'events', 'timings')),
           'expected a standalone synthetic profile')
    # Matrix can be enabled in the build without a signed-in session.
    carriers = data.get('carriers')
    _check(type(carriers) is dict, 'missing carrier evidence')
    for key in ('start', 'end'):
        values = carriers.get(key)
        _check(values == [] or (values == [dict(kind='matrix', ready=False)]
                                and values[0]['ready'] is False), 'unexpected carrier activity')
    return identity


def verify(layout, *, archive_before, archive_after, seed, baseline, baseline_after,
           clone, upgraded, restarted, startups, require_exact=False):
    """Verify one baseline, upgrade and restart. Return no paths or identity data.

    Archive digests cover the preserved original executable and profile.
    Startup elapsed times include debug reporting and shutdown, not first paint.
    """
    _check(_digest(archive_before) and archive_before == archive_after, 'protected archive changed')
    _check(seed.root == layout.baseline and seed.key_digest is None
           and seed.build == baseline.build and seed.image_ids == baseline.image_ids
           and seed.package_sha256 == baseline.package_sha256
           and baseline_after == baseline, 'baseline changed')
    verify_clone(layout, baseline, clone, require_exact=require_exact)
    _independent(seed, clone)
    for result in (upgraded, restarted):
        _independent(baseline, result)
        _check(result.root == clone.root and result.build == clone.build
               and result.package_sha256 == clone.package_sha256
               and result.image_ids == clone.image_ids and result.key_digest == clone.key_digest,
               'candidate executable, profile root or key changed')
    _check(len(startups) == 3, 'missing startup evidence')
    identities = []
    previous = None
    for phase, observed in zip(PHASES, startups):
        build = baseline.build if phase == 'baseline' else clone.build
        identities.append(_startup(layout, phase, build, observed))
        _check(previous is None or previous < observed.launched, 'overlapping trials')
        previous = observed.exited
    _check(len(set(identities)) == 1, 'candidate did not reopen the synthetic identity')
    return dict(platform=layout.platform, launches=3, identityPreserved=True,
                archiveUnchanged=True, baselineUnchanged=True,
                exactPackages=baseline.package_sha256 is not None)

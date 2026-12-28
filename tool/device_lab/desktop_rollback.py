"""Offline desktop Debug clone and startup evidence. No filesystem operations.

The collector must use an isolated test account, keep networking contained
before process start, and never run an archived image. Supply resolved paths,
complete metadata from quiescent synthetic profiles and fresh per-launch
reports. Reject symlinks, junctions and reparse points during collection,
including ancestors. An offline manifest cannot enforce those host controls.
Only the portable descriptor is parsed. Never supply vault or key contents.
"""
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import ntpath
from pathlib import PurePosixPath, PureWindowsPath
import re


PROFILE = 'conest_data'
DESCRIPTOR = PROFILE + '/conest_storage_profile.json'
VAULT = PROFILE + '/conest.vault'
KEY = PROFILE + '/conest_vault_key.json'
NAME = 'lab-upgrade'
PHASES = ('baseline', 'upgrade', 'restart')
IMAGES = {'linux': ('conest', 'lib/libapp.so'), 'windows': ('conest.exe', 'data/app.so')}
MAX_ENTRIES = 8192
MAX_BYTES = 1024**3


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
class _Bundle:
    root: str
    build: Build
    entries: tuple
    image_ids: tuple
    key_digest: str | None


def inspect_bundle(layout, root, build, descriptor, entries, *, seed=False):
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
    return _Bundle(root, build, tuple(files[k] for k in sorted(files)),
                   tuple(files[k].identity for k in ('.', runner, app, PROFILE)),
                   None if seed else files[KEY].sha256)


def _independent(baseline, candidate):
    protected = {e.identity for e in baseline.entries}
    _check(all(e.identity not in protected for e in candidate.entries), 'clone shares filesystem objects')


def verify_clone(layout, baseline, clone):
    """Call before opening the candidate. A matching original stays offline."""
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
           clone, upgraded, restarted, startups):
    """Verify one baseline, upgrade and restart. Return no paths or identity data.

    Archive digests cover the preserved original executable and profile.
    Startup elapsed times include debug reporting and shutdown, not first paint.
    """
    _check(_digest(archive_before) and archive_before == archive_after, 'protected archive changed')
    _check(seed.root == layout.baseline and seed.key_digest is None
           and seed.build == baseline.build and seed.image_ids == baseline.image_ids
           and baseline_after == baseline, 'baseline changed')
    verify_clone(layout, baseline, clone)
    _independent(seed, clone)
    for result in (upgraded, restarted):
        _independent(baseline, result)
        _check(result.root == clone.root and result.build == clone.build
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
                archiveUnchanged=True, baselineUnchanged=True)

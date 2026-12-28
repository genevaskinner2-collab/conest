"""Verify private stdout from windows_qualification.ps1 without host access.

Use PORTABLE_MARKER for the disposable baseline. Pass only a declared trial
root to the collector under an exclusive lease in a private Windows account.
The adapter must first verify the package and extraction, enforce the private
ACL and network isolation, bound stdout to MAX_OUTPUT, and require exit zero.
Never send inventories to public logs. No archive or app is opened here.
"""
from dataclasses import dataclass
import hashlib
import json
import re

if __package__:
    from . import desktop_rollback as desktop
else:
    import desktop_rollback as desktop


# Same UTF-8 bytes as AppStorageProfile.save, with no trailing newline.
PORTABLE_MARKER = json.dumps(desktop.portable_descriptor(), indent=2).encode('utf-8')
MAX_OUTPUT = 16 * 1024**2
UNSUPPORTED = 0x00441440  # recall, offline, reparse, device
DIRECTORY = 0x10


@dataclass(frozen=True, repr=False)
class Inventory:
    bundle: desktop._Bundle
    image: tuple
    profile_attributes: tuple


def _check(condition, reason):
    if not condition:
        raise ValueError(reason)


def _unique(items):
    values = dict(items)
    _check(len(items) == len(values), 'duplicate inventory field')
    return values


def _entry(row):
    _check(type(row) is dict and row.keys() ==
           {'path', 'identity', 'sha256', 'size', 'attributes', 'links'}, 'invalid inventory row')
    name, raw = row['path'], row['identity']
    _check(type(name) is str and len(name) <= 1024 and
           (name == '.' or (name.count('/') < 64 and desktop._parts_valid(name.split('/'), True))),
           'invalid relative path')
    _check(type(raw) is str and re.fullmatch('[a-f0-9]{8}:[a-f0-9]{16}', raw),
           'expected NTFS volume and file index')
    identity = tuple(int(part, 16) for part in raw.split(':'))
    attrs, size, links = row['attributes'], row['size'], row['links']
    _check(type(attrs) is int and 0 < attrs < 2**32 and not attrs & UNSUPPORTED
           and type(size) is int and size >= 0 and type(links) is int and 0 < links < 2**32,
           'invalid or unsupported file metadata')
    directory = bool(attrs & DIRECTORY)
    digest = row['sha256']
    _check((directory and size == 0 and digest is None) or
           (not directory and links == 1 and desktop._digest(digest)),
           'expected independent directories and ordinary files')
    return desktop.Entry(name, identity, 'dir' if directory else 'file', size, digest, links), attrs


def collect(layout, root, build, payload, *, seed=False, components):
    """Match one collector result to a trial, build and trusted component map."""
    _check(layout.platform == 'windows' and root in (layout.baseline, layout.candidate)
           and type(seed) is bool and (not seed or root == layout.baseline), 'unexpected trial')
    _check(type(payload) is bytes and 0 < len(payload) <= MAX_OUTPUT, 'invalid inventory size')
    try:
        record = json.loads(payload.decode('utf-8'), object_pairs_hook=_unique)
    except (ValueError, RecursionError):
        raise ValueError('invalid private Windows inventory') from None
    _check(type(record) is dict and record.keys() == {'schema', 'root', 'seed', 'entries'}
           and type(record['schema']) is int and record['schema'] == 1
           and record['root'] == root and record['seed'] is seed
           and type(record['entries']) is list and len(record['entries']) <= desktop.MAX_ENTRIES,
           'mismatched or oversized inventory')
    runner, app = desktop.IMAGES['windows']
    entries, image, profile = [], {}, {}
    ids, names, dirs = set(), set(), set()
    total = 0
    for row in record['entries']:
        item, attrs = _entry(row)
        path = item.path
        _check(item.identity[1] > 0 and item.identity not in ids and path.casefold() not in names,
               'missing or shared object identity or duplicate path')
        ids.add(item.identity)
        names.add(path.casefold())
        total += item.size
        _check(total <= desktop.MAX_BYTES, 'trial exceeds size limit')
        if item.kind == 'dir':
            dirs.add(path)
        private = path == desktop.PROFILE or path.startswith(desktop.PROFILE + '/')
        if private:
            profile[path] = attrs
        else:
            image[path] = (item, attrs)
        if private or path in ('.', runner, app):
            entries.append(item)
    _check(len({volume for volume, _ in ids}) == 1 and
           all((path.rpartition('/')[0] or '.') in dirs for path in image),
           'unexpected volume or missing directory')
    marker = next((e for e in entries if e.path == desktop.DESCRIPTOR), None)
    _check(marker and marker.size == len(PORTABLE_MARKER)
           and marker.sha256 == hashlib.sha256(PORTABLE_MARKER).hexdigest(),
           'unexpected portable marker')
    _check(type(components) is dict and runner in components and app in components,
           'missing trusted package components')
    for path, expected in components.items():
        _check(path in image and type(expected) is dict and image[path][0].kind == 'file'
               and type(expected.get('bytes')) is int and image[path][0].size == expected['bytes']
               and image[path][0].sha256 == expected.get('sha256'), 'package component mismatch')
    bundle = desktop.inspect_bundle(layout, root, build, desktop.portable_descriptor(), entries, seed=seed)
    return Inventory(bundle, tuple(image[k] for k in sorted(image)), tuple(sorted(profile.items())))


def _independent(baseline, candidate):
    originals = {item.identity for item, _ in baseline.image}
    originals.update(item.identity for item in baseline.bundle.entries)
    _check(all(item.identity not in originals for item, _ in candidate.image)
           and all(item.identity not in originals for item in candidate.bundle.entries),
           'shared Windows trial object')


def verify_clone(layout, baseline, clone):
    desktop.verify_clone(layout, baseline.bundle, clone.bundle)
    _check(baseline.profile_attributes == clone.profile_attributes, 'profile attributes changed')
    _independent(baseline, clone)


def verify(layout, *, archive_before, archive_after, seed, baseline, baseline_after,
           clone, upgraded, restarted, startups):
    _check(seed.image == baseline.image and baseline_after == baseline
           and clone.image == upgraded.image == restarted.image, 'trial package changed')
    verify_clone(layout, baseline, clone)
    for result in (upgraded, restarted):
        _independent(baseline, result)
    return desktop.verify(layout, archive_before=archive_before, archive_after=archive_after,
                          seed=seed.bundle, baseline=baseline.bundle, baseline_after=baseline_after.bundle,
                          clone=clone.bundle, upgraded=upgraded.bundle, restarted=restarted.bundle,
                          startups=startups)

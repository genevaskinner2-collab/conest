"""Synthetic desktop metadata only. No paths opened and no processes started."""
from dataclasses import replace
from datetime import datetime, timezone, timedelta
import hashlib
from io import BytesIO
import unittest
from unittest.mock import patch
import zipfile

if __package__:
    from . import desktop_rollback as dr
else:
    import desktop_rollback as dr


def sha(label):
    return hashlib.sha256(label.encode()).hexdigest()


def build(run):
    head = sha(str(run))[:40]
    return dr.Build(f'debug-{run}-{head}@{head}', sha('runner'), sha(f'app-{run}'))


def package_bytes(platform, run, *, extras=(), native_mode=0o644):
    """Mirror Linux zip -r and Windows Compress-Archive directory conventions."""
    root = f'conest-debug-{platform}-x64/'
    runner, app = dr.IMAGES[platform]
    entries = [(runner, b'runner', 0o755), (app, f'app-{run}'.encode(), 0o644)]
    if platform == 'linux':
        entries[:0] = [('', b'', 0o40755), ('lib/', b'', 0o40755)]
        entries.append(('lib/libconest_native.so', b'native', native_mode))
    else:
        entries.extend([('conest_native.dll', b'native', 0), ('plugin.dll', b'plugin', 0)])
    output = BytesIO()
    with zipfile.ZipFile(output, 'w') as archive:
        for path, data, mode in entries + list(extras):
            name = root + path
            info = zipfile.ZipInfo(name if platform == 'linux' else name.replace('/', '\\'))
            info.external_attr = (mode << 16) if platform == 'linux' else 0x20
            archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)
    return output.getvalue()


def exact_package(platform, run, **args):
    raw = package_bytes(platform, run, **args)
    return dr.package_inventory(BytesIO(raw), platform, build(run),
                                sha256=hashlib.sha256(raw).hexdigest())


def roots(platform):
    return [('/lab space/' if platform == 'linux' else 'C:\\lab space\\') + n
            for n in ('archived', 'old', 'next', 'reports')]


def inventory(platform, image, *, candidate=False, seed=False):
    runner, app = dr.IMAGES[platform]
    volume = 2 if candidate else 1

    def file(name, number, digest):
        return dr.Entry(name, (volume, number), 'file', 10, digest)

    entries = [dr.Entry('.', (volume, 1), 'dir'), file(runner, 2, image.runner_sha256),
               file(app, 3, image.app_sha256), dr.Entry(dr.PROFILE, (volume, 4), 'dir'),
               file(dr.DESCRIPTOR, 5, sha('metadata'))]
    if not seed:
        entries.extend([file(dr.VAULT, 6, sha('baseline')), file(dr.KEY, 7, sha('fixture')),
                        dr.Entry(dr.PROFILE + '/nested', (volume, 8), 'dir'),
                        file(dr.PROFILE + '/nested/item', 9, sha('item'))])
    return entries


def evidence(layout, phase, image):
    start = datetime(2026, 12, 1, tzinfo=timezone.utc) + timedelta(minutes=dr.PHASES.index(phase))
    device = 'dev-' + 'd' * 20
    steps = [dict(step='only TransportKind.lan', ok=True, result='lan'), dict(step='invite', ok=True)]
    if phase == 'baseline':
        steps.insert(0, dict(step='identity', ok=True, result=device))
    report = dict(kind='none', name=dr.NAME, deviceId=device, onlyTransport='lan', build=image.protocol_id,
                  calls=[], chats=[], contacts=[], timings=[], events=[], steps=steps,
                  carriers=dict(start=[dict(kind='matrix', ready=False)], end=[]),
                  startedAt=(start + timedelta(seconds=1)).isoformat(),
                  finishedAt=(start + timedelta(seconds=2)).isoformat())
    return dr.Startup(layout.launch(phase), 0, start, start + timedelta(seconds=4), report)


def trial(platform):
    layout = dr.Layout.create(platform, *roots(platform))
    old, new = build(12), build(13)

    def capture(candidate=False, seed=False, changed=False):
        image = new if candidate else old
        entries = inventory(platform, image, candidate=candidate, seed=seed)
        if changed:
            entries[5] = replace(entries[5], sha256=sha('upgraded'), identity=(2, 10))
        return dr.inspect_bundle(layout, layout.candidate if candidate else layout.baseline, image,
                                 dr.portable_descriptor(), entries, seed=seed)

    base = capture()
    return dict(layout=layout, archive_before=sha('original'), archive_after=sha('original'),
                seed=capture(seed=True), baseline=base, baseline_after=base, clone=capture(True),
                upgraded=capture(True, changed=True), restarted=capture(True, changed=True),
                startups=[evidence(layout, p, old if p == 'baseline' else new) for p in dr.PHASES])


class DesktopTrialTest(unittest.TestCase):
    def test_partial_reports_cannot_qualify_for_release(self):
        for platform in dr.IMAGES:
            case = trial(platform)
            self.assertFalse(dr.verify(**case)['exactPackages'])
            with self.assertRaisesRegex(ValueError, 'exact desktop packages'):
                dr.verify(**case, require_exact=True)

    def test_exact_package_requires_correct_inner_payload_and_build(self):
        for platform in dr.IMAGES:
            raw = package_bytes(platform, 12)
            digest = hashlib.sha256(raw).hexdigest()
            wrapped = BytesIO()
            with zipfile.ZipFile(wrapped, 'w') as wrapper:
                wrapper.writestr('inner.zip', raw)
            with zipfile.ZipFile(wrapped) as wrapper, wrapper.open('inner.zip') as stream:
                package = dr.package_inventory(stream, platform, build(12), sha256=digest)
                self.assertEqual(package.sha256, digest)
            for body, expected, image in [(raw, sha('other'), build(12)),
                                          (raw, digest, build(13)),
                                          (raw[:-3], hashlib.sha256(raw[:-3]).hexdigest(), build(12))]:
                with self.assertRaises(ValueError):
                    dr.package_inventory(BytesIO(body), platform, image, sha256=expected)

    def test_index_member_and_expansion_bounds_include_sidecars(self):
        for key, limit in [('MAX_PACKAGE', 3), ('MAX_MEMBER', 6),
                           ('MAX_BYTES', 18), ('MAX_ENTRIES', 4)]:
            with self.subTest(key=key), patch.object(dr, key, limit), self.assertRaises(ValueError):
                exact_package('windows', 12, extras=[('other.dll', b'sidecar', 0)])

    def test_archive_rejects_profile_paths_case_collisions_and_invalid_parents(self):
        for platform in dr.IMAGES:
            runner, app = dr.IMAGES[platform]
            for path in ('conest_data/file', 'CONEST_DATA/empty', '../item', 'a:stream',
                         'dir//file', runner.upper(), runner + '/child',
                         app.split('/')[0].upper() + '/elsewhere', 'sub/' * 64 + 'file'):
                with self.subTest(path=path, platform=platform), self.assertRaises(ValueError):
                    exact_package(platform, 12, extras=[(path, b'private', 0o644)])
        with self.assertRaises(ValueError):
            exact_package('linux', 12, extras=[('link', b'other', 0o120777)])

    def test_both_targets_reopen_same_identity_with_a_changed_vault(self):
        for platform in dr.IMAGES:
            case = trial(platform)
            result = dr.verify(**case)
            self.assertTrue(result['identityPreserved'])
            self.assertNotIn('dev-', str(result))
            layout = case['layout']
            for phase in dr.PHASES:
                args = layout.launch(phase)
                self.assertIn('--debug-run=none', args)
                self.assertIn('--debug-exit', args)
                self.assertEqual('--debug-name=lab-upgrade' in args, phase == 'baseline')
                self.assertIn('lab space', args[0])
                self.assertNotIn(layout.archive, args[0])
                self.assertTrue(args[0].endswith(dr.IMAGES[platform][0]))

    def test_windows_aliases_remote_roots_and_reserved_paths(self):
        for bad in [r'C:\LAB SPACE\Old', r'C:\lab space\old\child', r'C:\lab space',
                    'C:\\lab space\\next.', r'C:\lab space\NUL.txt', r'C:\lab space\a:alternate',
                    r'\\network\share\trial', r'\\?\C:\lab', r'c:local', r'C:\a\..\b']:
            values = roots('windows')
            values[2] = bad
            with self.subTest(root=bad), self.assertRaises(ValueError):
                dr.Layout.create('windows', *values)

    def test_linux_roots_are_canonical_disjoint_and_absolute(self):
        for bad in ['/', '/lab space', '/lab space/old', '/lab space/reports/profile',
                    '/lab space/archived/sub', '/lab/../temp', '/lab//temp', 'relative', '//server/f']:
            values = roots('linux')
            values[2] = bad
            with self.subTest(root=bad), self.assertRaises(ValueError):
                dr.Layout.create('linux', *values)

    def test_setup_requires_only_the_portable_descriptor(self):
        layout = dr.Layout.create('linux', *roots('linux'))
        image = build(12)
        for changes in (dict(mode='device'), dict(unlockMode='secureStorage'),
                        dict(unlockMode='passphrase'), dict(automaticStartupChecksEnabled=True),
                        dict(version=True), dict(unexpected=True)):
            with self.assertRaises(ValueError):
                dr.inspect_bundle(layout, layout.baseline, image, dict(dr.portable_descriptor(), **changes),
                                  inventory('linux', image, seed=True), seed=True)
        with self.assertRaises(ValueError):
            dr.inspect_bundle(layout, layout.baseline, image, dr.portable_descriptor(),
                              inventory('linux', image), seed=True)

    def test_manifest_aliases_hard_links_reparse_points_and_oversize(self):
        layout = dr.Layout.create('windows', *roots('windows'))
        image = build(12)
        for change in (dict(path='conest_data/CONEST.VAULT'), dict(path='conest_data/not/there'),
                       dict(path='conest_data/..'), dict(path='conest_data/temp:stream'),
                       dict(kind='junction'), dict(kind='symlink'), dict(links=2),
                       dict(size=dr.MAX_BYTES), dict(identity=(1, 3))):
            entries = inventory('windows', image)
            entries[-1] = replace(entries[-1], **change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                dr.inspect_bundle(layout, layout.baseline, image, dr.portable_descriptor(), entries)

    def test_clone_must_be_complete_and_independent_including_nested_files(self):
        case = trial('linux')
        layout = case['layout']
        for change in (None, dict(identity=(1, 9)), dict(sha256=sha('changed')), dict(size=11)):
            entries = inventory('linux', build(13), candidate=True)
            if change is None:
                entries.pop()
            else:
                entries[-1] = replace(entries[-1], **change)
            clone = dr.inspect_bundle(layout, layout.candidate, build(13), dr.portable_descriptor(), entries)
            with self.assertRaises(ValueError):
                dr.verify_clone(layout, case['baseline'], clone)

    def test_swapped_code_or_changed_archive_and_baseline(self):
        case = trial('linux')
        layout = case['layout']
        for index in (1, 2):
            entries = inventory('linux', build(12))
            entries[index] = replace(entries[index], sha256=sha('foreign'))
            with self.assertRaises(ValueError):
                dr.inspect_bundle(layout, layout.baseline, build(12), dr.portable_descriptor(), entries)
        for change in (dict(archive_after=sha('changed')), dict(baseline_after=case['seed']),
                       dict(upgraded=case['baseline']),
                       dict(restarted=replace(case['restarted'], key_digest=sha('new key')))):
            with self.assertRaises(ValueError):
                dr.verify(**dict(case, **change))

    def test_candidate_cannot_acquire_a_baseline_file_after_launch(self):
        case = trial('windows')
        layout = case['layout']
        entries = inventory('windows', build(13), candidate=True)
        entries[6] = replace(entries[6], identity=(1, 7))
        case['restarted'] = dr.inspect_bundle(layout, layout.candidate, build(13),
                                              dr.portable_descriptor(), entries)
        with self.assertRaisesRegex(ValueError, 'shares filesystem objects'):
            dr.verify(**case)

    def test_manifest_count_stops_consuming_an_unbounded_source(self):
        image = build(12)
        layout = dr.Layout.create('linux', *roots('linux'))

        def too_many():
            yield from inventory('linux', image)
            for n in range(dr.MAX_ENTRIES):
                yield dr.Entry(f'conest_data/extra{n}', (1, 10 + n), 'dir')
            self.fail('expected a bounded reader')

        with self.assertRaisesRegex(ValueError, 'oversized'):
            dr.inspect_bundle(layout, layout.baseline, image, dr.portable_descriptor(), too_many())

    def test_launch_windows_must_be_disjoint_and_reports_cannot_exceed_deadline(self):
        case = trial('linux')
        previous, current, _ = case['startups']
        case['startups'][1] = replace(current, launched=previous.exited)
        with self.assertRaisesRegex(ValueError, 'overlapping'):
            dr.verify(**case)
        late = current.exited + timedelta(seconds=130)
        case['startups'][1] = replace(current, exited=late)
        current.report['finishedAt'] = late.isoformat()
        with self.assertRaisesRegex(ValueError, 'timing'):
            dr.verify(**case)

    def test_exit_zero_does_not_replace_fresh_complete_report_evidence(self):
        for change in (dict(deadlineReached=True), dict(kind='burst'), dict(onlyTransport=None),
                       dict(name='other'), dict(deviceId='dev-' + 'a' * 20), dict(steps=[]),
                       dict(carriers=dict(start=[], end=[dict(kind='matrix', ready=True)])),
                       dict(contacts=[{}]), dict(finishedAt='not a timestamp'), dict(build=build(12).protocol_id)):
            case = trial('windows')
            case['startups'][1].report.update(change)
            with self.assertRaises(ValueError):
                dr.verify(**case)
        for field in ('stale', 'arguments', 'exit', 'recreated', 'failed'):
            case = trial('linux')
            observations = case['startups']
            current = observations[-1]
            if field == 'stale':
                current.report.update(observations[1].report)
            if field == 'arguments':
                observations[-1] = replace(current, argv=current.argv + ('--debug-name=lab-upgrade',))
            if field == 'exit':
                observations[-1] = replace(current, exit_code=1)
            if field == 'recreated':
                current.report['steps'] = observations[0].report['steps']
            if field == 'failed':
                current.report['steps'][0]['ok'] = False
            with self.subTest(reason=field), self.assertRaises(ValueError):
                dr.verify(**case)


if __name__ == '__main__':
    unittest.main()

"""Temporary synthetic trees only. No package extraction, process or service."""
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import linux_qualification as lq
    from .test_desktop_rollback import build, evidence, exact_package, sha
else:
    import linux_qualification as lq
    from test_desktop_rollback import build, evidence, exact_package, sha

dr = lq.desktop


def put(root, path, text, mode=0o600):
    target = root / path
    target.write_text(text)
    target.chmod(mode)
    return target


@unittest.skipUnless(sys.platform == 'linux', 'Linux file descriptors required')
class LinuxQualificationTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='linux trial ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.layout = dr.Layout('linux', *(str(self.root / label) for label in
                                         ('archive', 'baseline', 'candidate', 'reports')))
        self.base, self.next = Path(self.layout.baseline), Path(self.layout.candidate)
        self.old, self.new = build(12), build(13)
        for folder, run in [(self.base, 12), (self.next, 13)]:
            (folder / 'lib').mkdir(parents=True)
            folder.chmod(0o700)
            (folder / 'lib').chmod(0o755)
            put(folder, 'conest', 'runner', 0o755)
            put(folder, 'lib/libapp.so', f'app-{run}', 0o644)
            put(folder, 'lib/libconest_native.so', 'native', 0o644)
        (self.base / dr.PROFILE).mkdir(mode=0o700)
        self.marker = put(self.base, dr.DESCRIPTOR, json.dumps(dr.portable_descriptor()))

    def capture(self, *, candidate=False, seed=False, components=None):
        if components is None and hasattr(self, 'packages'):
            components = self.packages[candidate]
        return lq.collect(self.layout, self.layout.candidate if candidate else self.layout.baseline,
                          self.new if candidate else self.old, seed=seed, components=components)

    def clone(self):
        seed = self.capture(seed=True)
        put(self.base, dr.KEY, 'fixture key')
        put(self.base, dr.VAULT, 'original')
        (self.base / dr.PROFILE / 'nested').mkdir(mode=0o700)
        put(self.base, dr.PROFILE + '/nested/item', 'bytes')
        baseline = self.capture()
        shutil.copytree(self.base / dr.PROFILE, self.next / dr.PROFILE)
        clone = self.capture(candidate=True)
        return seed, baseline, clone

    def trial(self):
        seed, baseline, clone = self.clone()
        lq.verify_clone(self.layout, baseline, clone)
        put(self.next, dr.VAULT, 'upgraded')
        return dict(layout=self.layout, archive_before=sha('archived'), archive_after=sha('archived'),
                    seed=seed, baseline=baseline, baseline_after=self.capture(),
                    clone=clone, upgraded=self.capture(candidate=True),
                    restarted=self.capture(candidate=True),
                    startups=[evidence(self.layout, phase,
                                       self.old if phase == 'baseline' else self.new)
                              for phase in dr.PHASES])

    def test_trial_evidence_and_startup_are_independent(self):
        case = self.trial()
        self.assertTrue(lq.verify(**case)['identityPreserved'])
        self.assertFalse(Path(self.layout.archive).exists())
        self.assertFalse(Path(self.layout.evidence).exists())
        for field in ('startups', 'archive_after'):
            with self.assertRaises(ValueError):
                lq.verify(**{**case, field: [] if field == 'startups' else sha('other')})

    def test_exact_package_binds_every_trial_phase(self):
        self.packages = (exact_package('linux', 12), exact_package('linux', 13))
        case = self.trial()
        lq.verify_clone(self.layout, case['baseline'], case['clone'], require_exact=True)
        self.assertTrue(lq.verify(**case, require_exact=True)['exactPackages'])
        del self.packages
        partial = self.capture(candidate=True)
        with self.assertRaises(ValueError):
            lq.verify_clone(self.layout, case['baseline'], partial)
        with self.assertRaises(ValueError):
            lq.verify(**{**case, 'restarted': partial}, require_exact=True)

    def test_unexpected_or_changed_initial_files_do_not_become_a_baseline(self):
        trusted = exact_package('linux', 12)
        self.capture(seed=True, components=trusted)
        for package in [exact_package('linux', 13), exact_package('linux', 12, native_mode=0o755),
                        exact_package('linux', 12, extras=[('missing.so', b'sidecar', 0o644)]),
                        exact_package('linux', 12, extras=[('empty/', b'', 0o40755)])]:
            with self.assertRaises(ValueError):
                self.capture(seed=True, components=package)
        injected = put(self.base, 'lib/unlisted.so', 'sidecar')
        with self.assertRaisesRegex(ValueError, 'inventory mismatch'):
            self.capture(seed=True, components=trusted)
        injected.unlink()
        put(self.base, 'lib/libconest_native.so', 'change', 0o644)
        with self.assertRaisesRegex(ValueError, 'inventory mismatch'):
            self.capture(seed=True, components=trusted)

    def test_only_declared_copy_roots_are_eligible(self):
        for other in (self.layout.archive, self.layout.evidence, str(self.root),
                      self.layout.baseline + '/.', self.layout.baseline + '/../candidate'):
            with self.assertRaises(ValueError):
                lq.collect(self.layout, other, self.old)

    def test_missing_duplicate_or_untrusted_descriptor_prevents_seed(self):
        self.marker.unlink()
        with self.assertRaises(ValueError):
            self.capture(seed=True)
        for text in ['x' * (lq.MAX_DESCRIPTOR + 1), '{', '[]',
                     json.dumps(dict(dr.portable_descriptor(), mode='device')),
                     '{"version":0,' + json.dumps(dr.portable_descriptor())[1:],
                     json.dumps(dict(dr.portable_descriptor(), version=True))]:
            put(self.base, dr.DESCRIPTOR, text)
            with self.assertRaises(ValueError):
                self.capture(seed=True)

    def test_preexisting_profile_or_other_image_cannot_seed(self):
        extra = put(self.base, dr.KEY, 'fixture key')
        with self.assertRaises(ValueError):
            self.capture(seed=True)
        extra.unlink()
        for path, expected in [('conest', 'runner'), ('lib/libapp.so', 'app-12')]:
            put(self.base, path, 'changed', 0o700)
            with self.assertRaisesRegex(ValueError, 'unexpected executable'):
                self.capture(seed=True)
            put(self.base, path, expected, 0o700)

    def test_component_sizes_and_digests_are_checked_on_disk(self):
        components = {path: {'bytes': len(body), 'sha256': sha(body)} for path, body in
                      [('conest', 'runner'), ('lib/libapp.so', 'app-12'),
                       ('lib/libconest_native.so', 'native')]}
        self.capture(seed=True, components=components)
        components['lib/libconest_native.so']['bytes'] += 1
        with self.assertRaises(ValueError):
            self.capture(seed=True, components=components)
        components['lib/libconest_native.so']['bytes'] -= 1
        put(self.base, 'lib/libconest_native.so', 'edited')
        with self.assertRaises(ValueError):
            self.capture(seed=True, components=components)

    def test_reject_ancestor_link_special_entries_and_ffi_overrides(self):
        alias = self.root / 'alias'
        alias.symlink_to(self.root, target_is_directory=True)
        layout = dr.Layout('linux', self.layout.archive, str(alias / 'baseline'),
                           self.layout.candidate, self.layout.evidence)
        with self.assertRaises(ValueError):
            lq.collect(layout, layout.baseline, self.old, seed=True)
        for name in ('libconest_native.so', 'libtdjson.so'):
            path = put(self.base, name, 'shadow')
            with self.assertRaises(ValueError):
                self.capture(seed=True)
            path.unlink()
        for operation in (lambda p: p.symlink_to(self.marker),
                          lambda p: p.hardlink_to(self.marker), os.mkfifo):
            path = self.base / 'lib' / 'fixture-private'
            operation(path)
            with self.assertRaises(ValueError) as failure:
                self.capture(seed=True)
            self.assertNotIn('fixture-private', str(failure.exception))
            self.assertNotIn(str(self.root), str(failure.exception))
            path.unlink()

    def test_mode_and_ownership_checks(self):
        for name, mode in [('conest', 0o644), ('conest', 0o4755), ('lib', 0o777),
                           (dr.PROFILE, 0o755), (dr.DESCRIPTOR, 0o644)]:
            path = self.base / name
            old = path.stat().st_mode
            path.chmod(mode)
            with self.assertRaises(ValueError):
                self.capture(seed=True)
            path.chmod(old)
        with patch.object(lq.os, 'geteuid', return_value=-1), self.assertRaises(ValueError):
            self.capture(seed=True)

    def test_clone_requires_complete_profile_and_independent_copies(self):
        _, baseline, clone = self.clone()
        lq.verify_clone(self.layout, baseline, clone)
        nested = self.next / dr.PROFILE / 'nested/item'
        nested.chmod(0o400)
        with self.assertRaises(ValueError):
            lq.verify_clone(self.layout, baseline, self.capture(candidate=True))
        nested.unlink()
        with self.assertRaises(ValueError):
            lq.verify_clone(self.layout, baseline, self.capture(candidate=True))
        nested.hardlink_to(self.base / dr.PROFILE / 'nested/item')
        with self.assertRaises(ValueError):
            self.capture(candidate=True)

    def test_image_changes_and_baseline_mutations_invalidate_evidence(self):
        case = self.trial()
        put(self.next, 'lib/libconest_native.so', 'edited')
        with self.assertRaises(ValueError):
            lq.verify(**{**case, 'restarted': self.capture(candidate=True)})
        put(self.base, dr.VAULT, 'modified')
        with self.assertRaises(ValueError):
            lq.verify(**{**case, 'baseline_after': self.capture()})

    def test_entry_size_and_depth_budgets_are_hard_limits(self):
        for module, attribute in [(dr, 'MAX_ENTRIES'), (dr, 'MAX_BYTES'), (lq, 'MAX_DEPTH')]:
            with patch.object(module, attribute, 1), self.assertRaises(ValueError):
                self.capture(seed=True)

    def test_replacement_during_quiescent_read_is_rejected(self):
        original = os.read
        changed = False

        def race(fd, size):
            nonlocal changed
            data = original(fd, size)
            if data == b'runner' and not changed:
                changed = True
                replacement = put(self.root, 'replacement', 'runner', 0o755)
                replacement.replace(self.base / 'conest')
            return data

        with patch.object(lq.os, 'read', side_effect=race), self.assertRaises(ValueError):
            self.capture(seed=True)
        self.assertTrue(changed)


if __name__ == '__main__':
    unittest.main()

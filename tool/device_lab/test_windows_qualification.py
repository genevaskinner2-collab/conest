"""Synthetic Windows snapshots only. No account data, PowerShell or processes."""
import hashlib
import json
from pathlib import Path
import re
import unittest

if __package__:
    from . import desktop_rollback as dr, windows_qualification as wq
    from .test_desktop_rollback import build, evidence, exact_package, inventory, roots, sha
else:
    import desktop_rollback as dr
    import windows_qualification as wq
    from test_desktop_rollback import build, evidence, exact_package, inventory, roots, sha


class WindowsTrialTest(unittest.TestCase):
    def setUp(self):
        self.layout = dr.Layout.create('windows', *roots('windows'))
        self.old, self.new = build(12), build(13)

    def capture(self, candidate=False, *, seed=False, change=None, encode=None):
        image = self.new if candidate else self.old
        root = self.layout.candidate if candidate else self.layout.baseline
        files = inventory('windows', image, candidate=candidate, seed=seed)
        files += [dr.Entry('data', (1, 10), 'dir'),
                  dr.Entry('conest_native.dll', (1, 11), 'file', 20, sha('native')),
                  dr.Entry('plugin.dll', (1, 12), 'file', 30, sha('plugin'))]
        rows = {}
        for file in files:
            index = file.identity[1] + (100 if candidate else 0)
            rows[file.path] = dict(path=file.path, links=1, size=file.size, sha256=file.sha256,
                                   attributes=16 if file.kind == 'dir' else 32,
                                   identity=f'f0000000:{index:016x}')
        rows[dr.DESCRIPTOR].update(size=len(wq.PORTABLE_MARKER),
                                   sha256=hashlib.sha256(wq.PORTABLE_MARKER).hexdigest())
        for path in ('conest.exe', 'conest_native.dll', 'plugin.dll'):
            rows[path]['size'] = 6
        rows['data/app.so']['size'] = len('app-' + image.protocol_id.split('-')[1])
        components = {k: dict(bytes=rows[k]['size'], sha256=rows[k]['sha256'])
                      for k in ('conest.exe', 'data/app.so', 'conest_native.dll')}
        if hasattr(self, 'packages'):
            components = self.packages[candidate]
        if change:
            change(rows)
        report = dict(schema=1, root=root, seed=seed, entries=list(rows.values()))
        payload = encode(report) if encode else json.dumps(report).encode()
        return wq.collect(self.layout, root, image, payload, seed=seed, components=components)

    def trial(self):
        def changed(rows):
            rows[dr.VAULT]['sha256'] = sha('new vault')
        base = self.capture()
        return dict(layout=self.layout, archive_before=sha('saved'), archive_after=sha('saved'),
                    seed=self.capture(seed=True), baseline=base, baseline_after=base,
                    clone=self.capture(True), upgraded=self.capture(True, change=changed),
                    restarted=self.capture(True, change=changed),
                    startups=[evidence(self.layout, phase, self.old if phase == 'baseline' else self.new)
                              for phase in dr.PHASES])

    def test_marker_matches_the_private_collector_and_dart_format(self):
        ps = Path(__file__).with_name('windows_qualification.ps1').read_text()
        self.assertIn(hashlib.sha256(wq.PORTABLE_MARKER).hexdigest(), ps)
        self.assertIn(f'info.size == {len(wq.PORTABLE_MARKER)}', ps)
        self.assertEqual(json.loads(wq.PORTABLE_MARKER), dr.portable_descriptor())
        self.assertIn(f'0x{wq.UNSUPPORTED:08X}', ps)
        self.assertIn(f'rows.Count < {dr.MAX_ENTRIES}', ps)
        self.assertIn(f'<= {dr.MAX_BYTES}', ps)
        self.assertIn(f'$bytes.Length -gt {wq.MAX_OUTPUT}', ps)

    def test_full_trial_requires_unchanged_archive_and_actual_launch_evidence(self):
        case = self.trial()
        self.assertTrue(wq.verify(**case)['identityPreserved'])
        for key, bad in [('archive_after', sha('other')), ('startups', []),
                         ('upgraded', case['baseline']), ('baseline_after', case['seed'])]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                wq.verify(**{**case, key: bad})

    def test_collector_checks_the_staged_sid_and_exact_files_before_profile_access(self):
        source = Path(__file__).with_name('windows_qualification.ps1').read_text()
        stage = Path(__file__).with_name('windows_trial_stage.ps1').read_text()
        root = re.search(r"\$Root -cnotmatch '([^']+)'", source).group(1).replace(r'\z', r'\Z')
        trial = 'D:\\private lab\\conest-trial-' + 'a' * 32
        self.assertRegex(trial, root)
        for bad in [trial + '.pending', trial + '\n', trial[:-1], trial.upper(),
                    r'D:\private lab\conest-debug-windows-x64', trial + r'\conest_data']:
            self.assertNotRegex(bad, root)
        gate = source.split('void ReadTrial(', 1)[1].split('void Descend(', 1)[0]
        checks = ['CheckPrivate(Path.GetDirectoryName(root)', 'CheckPrivate(root',
                  'Visit(exe,', 'Visit(app,', 'Visit(native,', '== trialDigest', 'Visit(root, ".", 0)']
        self.assertEqual([gate.index(item) for item in checks], sorted(gate.index(item) for item in checks))
        hashes = re.findall(r"\$nodes\['([^']+)'\]\.Hash", stage.split('$binding =', 1)[1])
        self.assertEqual(hashes, re.findall(r'Visit\(\w+, "([^"]+)", [12], true\);', gate))
        self.assertIn('identity.User.Value, root, rows[0].sha256, rows[1].sha256, rows[2].sha256, ""', gate)
        self.assertIn('String.Join("\\n", new [] { "conest-windows-trial-v1"', gate)
        self.assertIn('[ConestTrialScan]::Read($Root, $Seed.IsPresent, $TrialDigest)', source)
        self.assertNotRegex(source, r'(?i)Start-Process|Remove-Item|::Delete|FileAccess.Write')

    def test_disposable_trial_355_to_387_rechecks_the_protected_baseline_after_failure(self):
        lab = 'D:\\private lab\\'
        old, new = (lab + 'conest-trial-' + digit * 32 for digit in ('a', 'b'))
        self.layout = dr.Layout.create('windows', lab + 'archive', old, new, lab + 'evidence')
        self.old, self.new = build(355), build(387)
        self.packages = (exact_package('windows', 355), exact_package('windows', 387))
        job = self.trial()
        self.assertTrue(wq.verify(**job, require_exact=True)['identityPreserved'])
        for phase in dr.PHASES:
            argv = self.layout.launch(phase)
            self.assertEqual(argv[0], (old if phase == 'baseline' else new) + r'\conest.exe')
            self.assertIn('--debug-report=' + lab + 'evidence\\' + phase + '.json', argv)
            self.assertEqual('--debug-name=lab-upgrade' in argv, phase == 'baseline')
        # A failed upgrade produces no restart. Recovery can still collect
        # and compare the baseline, but cannot be reported as a passing trial.
        with self.assertRaisesRegex(ValueError, 'missing startup'):
            wq.verify(**{**job, 'startups': job['startups'][:1]}, require_exact=True)
        self.assertEqual(job['baseline'], self.capture())
        for change in (lambda rows: rows[dr.VAULT].update(sha256=sha('edited')),
                       lambda rows: rows[dr.KEY].update(identity='f0000000:0000000000009999'),
                       lambda rows: rows[dr.PROFILE].update(attributes=0x12)):
            after = self.capture(change=change)
            self.assertNotEqual(job['baseline'], after)
            with self.assertRaisesRegex(ValueError, 'package changed'):
                wq.verify(**{**job, 'baseline_after': after}, require_exact=True)

    def test_exact_package_requires_all_dlls_and_disallows_extra_code(self):
        self.packages = (exact_package('windows', 12), exact_package('windows', 13))
        case = self.trial()
        wq.verify_clone(self.layout, case['baseline'], case['clone'], require_exact=True)
        self.assertTrue(wq.verify(**case, require_exact=True)['exactPackages'])
        for change in (lambda rows: rows.pop('plugin.dll'),
                       lambda rows: rows['plugin.dll'].update(sha256=sha('edited')),
                       lambda rows: rows.update(other=dict(rows['plugin.dll'], path='other.dll',
                                                           identity='f0000000:0000000000000abc'))):
            with self.assertRaisesRegex(ValueError, 'inventory mismatch'):
                self.capture(True, change=change)
        del self.packages
        partial = self.capture(True)
        with self.assertRaises(ValueError):
            wq.verify_clone(self.layout, case['baseline'], partial)
        with self.assertRaises(ValueError):
            wq.verify(**{**case, 'upgraded': partial}, require_exact=True)
        with self.assertRaises(ValueError):
            wq.verify(**self.trial(), require_exact=True)

    def test_profile_and_package_aliases_include_unlisted_plugins(self):
        base = self.capture()
        for name, old in [('plugin.dll', 12), ('plugin.dll', 7), (dr.KEY, 12)]:
            def share(rows):
                rows[name]['identity'] = f'f0000000:{old:016x}'
            candidate = self.capture(True, change=share)
            with self.subTest(name=name, old=old), self.assertRaises(ValueError):
                wq.verify_clone(self.layout, base, candidate)
        changed = self.capture(True, change=lambda rows: rows['plugin.dll'].update(sha256=sha('edited')))
        with self.assertRaisesRegex(ValueError, 'package changed'):
            wq.verify(**{**self.trial(), 'restarted': changed})

    def test_fail_closed_on_unsafe_or_mismatched_metadata(self):
        for key, edit in [
                ('plugin.dll', dict(attributes=0x420)), ('data', dict(attributes=0x410)),
                ('plugin.dll', dict(attributes=0x00400020)), ('plugin.dll', dict(links=2)),
                ('plugin.dll', dict(links=True)), ('plugin.dll', dict(size=dr.MAX_BYTES)),
                ('plugin.dll', dict(identity='f0000000:0000000000000000')),
                ('plugin.dll', dict(identity='f0000000:0000000000000002')),
                ('plugin.dll', dict(identity='f0000001:000000000000000c')),
                ('plugin.dll', dict(path='CONEST.EXE')), ('plugin.dll', dict(path='x:stream')),
                ('plugin.dll', dict(path='conest_data/../other')), ('plugin.dll', dict(path='nul')),
                ('plugin.dll', dict(path='no/parent.dll')), ('plugin.dll', dict(path='x/' * 64 + 'y')),
                ('data/app.so', dict(sha256=sha('wrong'))), ('conest.exe', dict(size=11)),
                ('conest_native.dll', dict(sha256=sha('changed'))),
                (dr.DESCRIPTOR, dict(sha256=sha('unexpected marker'))),
                (dr.KEY, dict(links=2)), (dr.VAULT, dict(extra='unexpected'))]:
            with self.subTest(key=key, edit=edit), self.assertRaises(ValueError):
                self.capture(change=lambda rows: rows[key].update(edit))

    def test_invalid_private_payloads_never_echo_content(self):
        for encode in [
                lambda _: b'{"a":1,"a":"sensitive"}', lambda _: b'not JSON',
                lambda p: json.dumps(dict(p, root=self.layout.archive)).encode(),
                lambda p: json.dumps(dict(p, schema=True)).encode(),
                lambda p: json.dumps(dict(p, seed=True)).encode(),
                lambda p: json.dumps(dict(p, entries=[{}] * (dr.MAX_ENTRIES + 1))).encode(),
                lambda p: json.dumps(dict(p, unexpected='sensitive')).encode()]:
            with self.assertRaises(ValueError) as error:
                self.capture(encode=encode)
            self.assertNotIn('sensitive', str(error.exception))


if __name__ == '__main__':
    unittest.main()

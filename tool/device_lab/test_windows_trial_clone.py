"""Synthetic stage and rollback protocol. Never open a Windows trial or profile."""
import hashlib
import json
from pathlib import Path
import re
import unittest

if __package__:
    from . import desktop_rollback as dr, windows_qualification as wq
    from .test_desktop_rollback import build, exact_package
else:
    import desktop_rollback as dr
    import windows_qualification as wq
    from test_desktop_rollback import build, exact_package


STAGE = Path(__file__).with_name('windows_trial_stage.ps1').read_text()
COLLECTOR = Path(__file__).with_name('windows_qualification.ps1').read_bytes()
LAB = r'D:\private lab'
OLD, NEW = (LAB + '\\conest-trial-' + char * 32 for char in 'ab')
LAYOUT = dr.Layout.create('windows', LAB + r'\archive', OLD, NEW, LAB + r'\reports')
SID = 'S-1-5-21-1-2-3-1001'


def sha(data):
    return hashlib.sha256(data).hexdigest()


def binding(root, package):
    components = dict(package.members)
    values = ['conest-windows-trial-v1', SID, root,
              *(components[k][1] for k in ('conest.exe', 'data/app.so', 'conest_native.dll')), '']
    return sha('\n'.join(values).encode())


def synthetic(package, root, offset):
    payload = {dr.PROFILE: None, dr.DESCRIPTOR: wq.PORTABLE_MARKER, dr.VAULT: b'synthetic vault',
               dr.KEY: b'synthetic fixture', dr.PROFILE + '/nested': None,
               dr.PROFILE + '/nested/empty': b'', dr.PROFILE + '/nested/a b': b'fixture'}
    members = [(name, size, digest) for name, (size, digest, _) in package.members]
    members += [(name, len(data) if data else 0, sha(data) if data is not None else None)
                for name, data in payload.items()]
    rows = [dict(path=name, size=size, sha256=digest, attributes=16 if digest is None else 32,
                 identity=f'11111111:{offset+i:016x}', links=1)
            for i, (name, size, digest) in enumerate(members)]
    return dict(schema=1, seed=False, root=root, entries=rows)


class WindowsTrialCloneTest(unittest.TestCase):
    def setUp(self):
        self.old = exact_package('windows', 355)
        self.new = exact_package('windows', 387, extras=[('tdjson.dll', b'new component', 0)])
        self.original = json.dumps(synthetic(self.old, OLD, 1)).encode()
        self.plan = dict(schema=2, labRoot=LAB, trialRoot=NEW, sid=SID, zipPath=LAB + r'\inner.zip',
                         sha256=self.new.sha256, members=self.new.members,
                         collectorSha256=sha(COLLECTOR), baselineTrialDigest=binding(OLD, self.old),
                         baselineInventoryPath=LAB + r'\inventory.json', baselineInventorySha256=sha(self.original))
        self.base = wq.collect(LAYOUT, OLD, build(355), self.original, components=self.old)

    def verify_copy(self, change=None):
        target = synthetic(self.new, NEW, 1000)
        if change:
            change({r['path']: r for r in target['entries']})
        copy = wq.collect(LAYOUT, NEW, build(387), json.dumps(target).encode(), components=self.new)
        wq.verify_clone(LAYOUT, self.base, copy, require_exact=True)
        return copy

    def test_exact_clone_keeps_profile_content_and_new_package_with_distinct_file_ids(self):
        copy = self.verify_copy()
        self.assertEqual(copy.bundle.key_digest, self.base.bundle.key_digest)
        self.assertEqual(copy.bundle.package_sha256, self.plan['sha256'])
        self.assertNotEqual(binding(NEW, self.new), self.plan['baselineTrialDigest'])
        self.assertEqual(sha(self.original), self.plan['baselineInventorySha256'])
        self.assertEqual(set(re.findall(r'\$plan\.(\w+)', STAGE)), set(self.plan))
        self.assertNotIn('synthetic vault', json.dumps(self.plan))
        self.assertNotIn('synthetic fixture', json.dumps(self.plan))

    def test_stale_modified_shared_and_unexpected_profile_entries_fail_verification(self):
        original = {r['path']: r for r in json.loads(self.original)['entries']}
        for change in (lambda rows: rows[dr.KEY].update(sha256=sha(b'other')),
                       lambda rows: rows[dr.VAULT].update(identity=original[dr.VAULT]['identity']),
                       lambda rows: rows[dr.KEY].update(links=2),
                       lambda rows: rows[dr.PROFILE].update(attributes=0x410),
                       lambda rows: rows[dr.PROFILE + '/nested/empty'].update(attributes=0x22),
                       lambda rows: rows[dr.PROFILE + '/nested/a b'].update(path=dr.PROFILE + '/unexpected'),
                       lambda rows: rows[dr.DESCRIPTOR].update(size=0)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.verify_copy(change)

    def test_approval_is_checked_before_any_writes_and_baseline_locks_span_promotion(self):
        setup = STAGE.split('function Invoke-Stage {', 1)[1]
        checks = ['Assert-ExactArchive', '$baseline = Read-Clone', 'Pin-Profile',
                  'Write-Trial', 'foreach ($lock in $holds)']
        self.assertEqual([setup.index(k) for k in checks], sorted(setup.index(k) for k in checks))
        self.assertLess(STAGE.index('Open-VerifiedInput $collector $plan.collectorSha256'),
                        STAGE.index('& $collector -LoadCollector'))
        self.assertIn('Open-VerifiedInput $plan.baselineInventoryPath $plan.baselineInventorySha256 16777216', STAGE)
        for check in ('[IO.Path]::GetDirectoryName($source.root) -cne $lab',
                      '$source.root -ieq $trial', '$source.seed -isnot [bool]', '$source.seed -or',
                      "$approved['data/app.so'].sha256 -ceq $nodes['data/app.so'].Hash",
                      dr.KEY, dr.VAULT, 'conest_data/conest-debug-accounts.json',
                      'Assert-Baseline', '$holds.Add([ConestTrialScan]::Hold($src',
                      '$pinned.Contains([IO.Path]::GetDirectoryName($src))',
                      '$count -gt 8192', '$bytes -gt 1073741824'):
            self.assertIn(check, STAGE)
        source = COLLECTOR.decode()
        self.assertIn('if ($LoadCollector) { return }', source)
        self.assertIn('identity == info.Id', source)
        self.assertIn('info.links == 1 && info.sizeHi == 0 && info.size == bytes', source)

    def test_copy_only_creates_new_paths_and_rechecks_bytes_before_promotion(self):
        copy = STAGE.split('function Copy-Profile {', 1)[1].split('function Write-Trial', 1)[0]
        checks = ['Hold($pending', 'CreateDirectory($dst', 'Hold($dst', 'OpenRead($item.Source)',
                  'Get-FileHash -InputStream $src', "$dst, 'CreateNew', 'ReadWrite', 'None'",
                  '$src.CopyTo($copy, 65536)', '$copy.Flush($true)', 'Get-FileHash -InputStream $copy',
                  'GetAttributes($dst)', 'Assert-Baseline', 'foreach ($lock in $locks)']
        self.assertEqual([copy.index(k) for k in checks], sorted(copy.index(k) for k in checks))
        self.assertNotRegex(copy, r'(?i)SetAttributes|Remove-Item|Move-Item|Copy-Item|Delete|::Move')
        write = STAGE.split('function Write-Trial {', 1)[1].split('function Write-Marker', 1)[0]
        self.assertLess(write.index('Copy-Profile'), write.index('Move($pending, $trial)'))
        self.assertIn('Write-Marker $profileRoot', write)


if __name__ == '__main__':
    unittest.main()

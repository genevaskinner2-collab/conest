"""Synthetic ZIP, stage-plan and portable collector compatibility. No Windows host."""
import hashlib
from io import BytesIO
import json
from pathlib import Path
import re
import struct
import unittest
import zipfile

if __package__:
    from . import desktop_rollback as desktop, windows_qualification as windows
    from .test_desktop_rollback import build, package_bytes
else:
    import desktop_rollback as desktop
    import windows_qualification as windows
    from test_desktop_rollback import build, package_bytes


SCRIPT = Path(__file__).with_name('windows_trial_stage.ps1').read_text()
ROOT = r'D:\private-lab'
TRIAL = ROOT + '\\conest-trial-' + 'a' * 32


def digest(data):
    return hashlib.sha256(data).hexdigest()


def marker():
    lines = SCRIPT.split('$marker = @(', 1)[1].split(') -join "`n"', 1)[0]
    return '\n'.join(re.findall(r"^\s*'([^']*)',?$", lines, re.MULTILINE)).encode()


class WindowsTrialStageTest(unittest.TestCase):
    def setUp(self):
        self.raw = package_bytes('windows', 12, extras=[
            ('data/flutter_assets/asset.txt', b'fixture', 0), ('empty/', b'', 0)])
        self.package = desktop.package_inventory(BytesIO(self.raw), 'windows', build(12),
                                                 sha256=digest(self.raw))
        self.plan = dict(schema=1, sid='S-1-5-21-1-2-3-1001', labRoot=ROOT, trialRoot=TRIAL,
                         zipPath=ROOT + r'\inner.zip', sha256=self.package.sha256,
                         members=self.package.members)

    def test_exact_members_and_marker_feed_the_real_seed_verifier(self):
        plan = json.loads(json.dumps(self.plan))
        self.assertEqual(marker(), windows.PORTABLE_MARKER)
        components = dict(plan['members'])
        for name in ('.', 'data', 'data/flutter_assets', 'empty'):
            self.assertEqual(components[name], [0, None, False])
        self.assertIn('plugin.dll', components)
        layout = desktop.Layout.create('windows', ROOT + r'\archive', TRIAL,
                                       ROOT + r'\candidate', ROOT + r'\evidence')
        components[desktop.PROFILE] = [0, None, False]
        components[desktop.DESCRIPTOR] = [len(marker()), digest(marker()), False]
        rows = [dict(path=name, identity=f'01020304:{i:016x}', links=1, size=size, sha256=sha,
                     attributes=16 if sha is None else 32)
                for i, (name, (size, sha, _)) in enumerate(components.items(), 1)]

        def collect():
            report = dict(schema=1, root=TRIAL, seed=True, entries=rows)
            return windows.collect(layout, TRIAL, build(12), json.dumps(report).encode(),
                                   seed=True, components=self.package)

        seed = collect()
        self.assertEqual(len(seed.image), len(self.package.members))
        rows[:] = [row for row in rows if row['path'] != 'plugin.dll']
        with self.assertRaisesRegex(ValueError, 'inventory mismatch'):
            collect()

    def test_windows_zip_headers_match_reader_offsets_and_directory_conventions(self):
        offsets = re.findall(r'BitConverter\]::ToUInt(16|32)\(\$header, (\d+)\)', SCRIPT)
        self.assertEqual(set(offsets), {(str(n), str(i)) for n, i in
                         [(32, 0), (16, 8), (16, 10), (16, 28), (32, 38), (16, 34),
                          (32, 42), (16, 30), (16, 32)]})
        count, length, offset = struct.unpack_from('<HII', self.raw, len(self.raw) - 12)
        with zipfile.ZipFile(BytesIO(self.raw)) as archive:
            self.assertEqual(count, len(archive.infolist()))
            end = offset + length
            for entry in archive.infolist():
                header = self.raw[offset:offset + 46]
                def word(i):
                    return int.from_bytes(header[i:i + 2], 'little')
                self.assertEqual(header[:4], b'PK\x01\x02')
                self.assertEqual((word(8), word(10)), (entry.flag_bits, entry.compress_type))
                self.assertEqual(int.from_bytes(header[38:42], 'little'), entry.external_attr)
                self.assertEqual(int.from_bytes(header[42:46], 'little'), entry.header_offset)
                offset += 46
                name = self.raw[offset:offset + word(28)].decode('cp437')
                self.assertEqual(name, entry.orig_filename)
                self.assertTrue(name.startswith('conest-debug-windows-x64\\'))
                offset += word(28) + word(30) + word(32)
            self.assertEqual(offset, end)
            self.assertEqual(end + 22, len(self.raw))

    def test_rejects_reserved_or_ambiguous_names_without_a_destination(self):
        patterns = [re.compile(p, re.IGNORECASE) for p in re.findall(r"\$part -match '([^']+)'", SCRIPT)]
        self.assertEqual(len(patterns), 2)
        for part in ('..', '.', 'a:b', 'file.', 'file ', 'nul.txt', 'COM1', 'lpt².doc',
                     'conout$', 'aux .bin', 'a*', 'a\\b', 'a\x00c'):
            self.assertTrue(any(pattern.search(part) for pattern in patterns), part)
        for part in ('data', 'assets', 'file name', 'conest_native.dll', 'auxiliary'):
            self.assertFalse(any(pattern.search(part) for pattern in patterns), part)
        for extra in ('../escape', 'conest_data/old', 'Data/app.so', 'PLUGIN.DLL'):
            raw = package_bytes('windows', 12, extras=[(extra, b'extra', 0)])
            with self.assertRaises(ValueError):
                desktop.package_inventory(BytesIO(raw), 'windows', build(12), sha256=digest(raw))

    def test_plan_and_archive_are_pinned_before_private_staging(self):
        for limit in (desktop.MAX_ENTRIES, desktop.MAX_MEMBER, desktop.MAX_BYTES, desktop.MAX_PACKAGE):
            self.assertIn(str(limit), SCRIPT)
        self.assertNotRegex(SCRIPT, r'(?i)Expand-Archive|Remove-Item|::Delete|Start-Process|ScheduledTask')
        self.assertNotIn('[IO.FileMode]::Create,', SCRIPT)
        self.assertEqual(SCRIPT.count('[IO.FileMode]::CreateNew'), 2)
        run = SCRIPT.split('function Invoke-Stage {', 1)[1]
        operations = ['Open-VerifiedInput $PlanPath $PlanSha256', '$plan.sid -cne $sid',
                      'Assert-PrivateDirectory $lab', 'Read-Members', 'Open-VerifiedInput $plan.zipPath',
                      'Read-CentralDirectory $stream', 'Assert-ExactArchive', 'Write-Trial',
                      'conest-windows-trial-v1']
        self.assertEqual([run.index(s) for s in operations], sorted(run.index(s) for s in operations))
        self.assertIn('Copy-Member $node $null', SCRIPT)
        self.assertIn('$acl.SetAccessRuleProtection($true, $false)', SCRIPT)
        self.assertIn('[IO.Directory]::Move($pending, $trial)', SCRIPT)
        self.assertIn('StringComparer]::OrdinalIgnoreCase', SCRIPT)


if __name__ == '__main__':
    unittest.main()

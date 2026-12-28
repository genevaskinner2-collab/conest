import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import offline_native as native


class ProvenanceTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.file = Path(temporary.name) / 'artifact'
        self.file.write_bytes(b'current')

    def test_artifact_and_build_mismatch(self):
        inputs = {'head': 'a', 'files': {'Cargo.lock': 'abc'}, 'flags': {}, 'rustc': '1'}
        proof = dict(inputs=inputs, stamp=native.identity(inputs),
                     path=str(self.file), sha256=native.digest(self.file))
        with patch.object(native, 'source', return_value=inputs) as source:
            native.verify('.', 'a', proof)
            for key in inputs:
                source.return_value = {**inputs, key: 'other'}
                with self.assertRaisesRegex(ValueError, 'input'):
                    native.verify('.', 'a', proof)
            source.return_value = inputs
            self.file.write_bytes(b'older')
            with self.assertRaisesRegex(ValueError, 'library'):
                native.verify('.', 'a', proof)

    def test_native_selection(self):
        paths = ['other', native.HISTORY, *native.NATIVE_TESTS, 'iroh']
        full = native.partition(paths, 'full', 'iroh')
        self.assertEqual(full['ordinary'], ['other'])
        self.assertCountEqual(full['native'], paths[1:])
        self.assertEqual(native.phase_environment('native', full['native']),
                         {**dict.fromkeys(native.BACKENDS.values(), '1'),
                          'CONEST_CONTACT_LINK_NATIVE': '1',
                          'CONEST_CONTACT_HELD_NATIVE': '1',
                          'CONEST_CONTACT_SPACE_NATIVE': '1',
                          'CONEST_CONTACT_ADMISSION_NATIVE': '1',
                          'CONEST_CONTACT_ROSTER_NATIVE': '1',
                          'CONEST_HISTORY_DIGEST_NATIVE': '1',
                          'CONEST_SYNC_PACING_NATIVE': '1',
                          'CONEST_REQUIRE_ATTACHMENT_OWNED_OUTPUT': '1'})
        self.assertEqual(native.phase_environment('native', ['test/contact_core_test.dart']),
                         {'CONEST_CONTACT_NATIVE': '1', 'CONEST_CONTACT_LINK_NATIVE': '1',
                          'CONEST_CONTACT_HELD_NATIVE': '1',
                          'CONEST_CONTACT_SPACE_NATIVE': '1',
                          'CONEST_CONTACT_ADMISSION_NATIVE': '1',
                          'CONEST_CONTACT_ROSTER_NATIVE': '1'})
        self.assertIn('test/attachment_block_protocol_test.dart', full['native'])
        for phase in ('legacy', 'fallback', 'ordinary'):
            self.assertEqual(native.phase_environment(phase, paths), {})
        self.assertEqual(native.phase_environment('native', [native.HISTORY]), {})
        for omitted in native.NATIVE_TESTS:
            with self.assertRaises(ValueError):
                native.partition([p for p in paths if p != omitted], 'full', 'iroh')
        with self.assertRaises(ValueError):
            native.partition(paths + [native.HISTORY], 'full', 'iroh')
        for mode in ('native', 'fallback', 'legacy'):
            self.assertEqual(native.partition(paths, mode, 'iroh'), {mode: [native.HISTORY]})
        with self.assertRaises(ValueError):
            native.partition(paths[2:], 'full', 'iroh')

    def test_missing_skipped_or_failed_proof(self):
        start = dict(type='testStart', test=dict(name=native.PROBE, id=1))
        done = dict(type='testDone', testID=1, skipped=False, hidden=False, result='success')
        for change in ({'skipped': True}, {'result': 'failure'}, {'testID': 2}, {}):
            self.file.write_text(json.dumps(start) + '\n' + json.dumps({**done, **change}))
            if change:
                with self.assertRaisesRegex(ValueError, 'no successful'):
                    native.check_probe(self.file)
            else:
                with self.assertRaisesRegex(ValueError, 'no successful'):
                    native.check_probe(self.file)
                execution = dict(type='testStart', test=dict(name='suite ' + native.EXECUTION, id=2))
                self.file.write_text('\n'.join(map(json.dumps, [
                    start, done, execution, {**done, 'testID': 2},
                ])))
                native.check_probe(self.file)

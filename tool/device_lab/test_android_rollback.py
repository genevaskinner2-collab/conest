"""In-memory adapter only. No shell, external files, live apps or devices."""
from contextlib import contextmanager
from dataclasses import replace
import hashlib
from io import BytesIO
import tarfile
import unittest
from unittest.mock import patch

if __package__:
    from . import android_rollback as rb
else:
    import android_rollback as rb


def sha(data):
    return hashlib.sha256(data).hexdigest()


ORIGINAL, PROPOSED = sha(b'original'), sha(b'proposed')
SIGNER, PROFILE = sha(b'signer'), sha(b'profile')
PRIVATE = 'private-fixture'


def comparison():
    meta = dict(package=rb.upgrade.PACKAGE, debuggable=True, arm64=True,
                versionCode=16, versionCodeMajor=0, revisionCode=1, minSdk=24,
                signerSha256=SIGNER)
    with patch.object(rb.upgrade, '_inspect', side_effect=[
            dict(meta, sha256=ORIGINAL), dict(meta, sha256=PROPOSED)]):
        return rb.upgrade.compare(None, None, ORIGINAL, PROPOSED)


def plan(report=None, **changes):
    args = dict(original_sha256=ORIGINAL, proposed_sha256=PROPOSED, user_id=0,
                profile_id=PROFILE)
    args.update(changes)
    return rb.Plan.from_report(comparison() if report is None else report, **args)


def profile(body=b'first', mode=0o600, root=True, mtime=1, name=PRIVATE):
    out = BytesIO()
    with tarfile.open(fileobj=out, mode='w', format=tarfile.USTAR_FORMAT) as tar:
        for directory in (['.', './files'] if root else ['./files']):
            entry = tarfile.TarInfo(directory)
            entry.type = tarfile.DIRTYPE
            entry.mode = 0o700
            entry.mtime = mtime
            tar.addfile(entry)
        entry = tarfile.TarInfo('./files/' + name)
        entry.size = len(body)
        entry.mode = mode
        entry.mtime = mtime
        tar.addfile(entry, BytesIO(body))
    return out.getvalue()


class Fake:
    def __init__(self):
        self.current = rb.State(PROFILE, (0,), 0, rb.upgrade.PACKAGE, ORIGINAL, SIGNER,
                                16, 1, False, True)
        self.live = profile()
        self.kept = None
        self.actions = []
        self.after_read = None

    def state(self):
        return self.current

    def backup(self):
        self.kept = self.live
        self.actions.append('backup')
        return sha(self.kept)

    def open_backup(self, digest):
        return BytesIO(self.kept)

    @contextmanager
    def snapshot(self):
        with BytesIO(self.live) as stream:
            yield stream
        if self.after_read:
            self.after_read()

    def replace_apk(self, digest):
        self.actions.append('original' if digest == ORIGINAL else 'candidate')
        self.current = replace(self.current, apk_sha256=digest)
        return True

    def restore_data(self, digest):
        self.actions.append('restore')
        if digest != sha(self.kept):
            raise ValueError(PRIVATE)
        self.live = self.kept
        return True

    def quiesce(self):
        self.actions.append('stop')
        self.current = replace(self.current, active=False)
        return True


class RollbackTest(unittest.TestCase):
    def setUp(self):
        self.plan = plan()
        self.a = Fake()

    def trial(self):
        return rb.trial(self.plan, self.a)

    def test_exact_apk_bindings_and_both_directions_even_if_flags_stale(self):
        for key, value in [('original_sha256', PROPOSED), ('proposed_sha256', ORIGINAL),
                           ('user_id', False), ('profile_id', '/not/a/path')]:
            with self.assertRaises(rb.RollbackError):
                plan(**{key: value})
        for key, value in [('package', 'dev.conest.conest'), ('debuggable', 1), ('arm64', False),
                           ('versionCode', 15), ('versionCode', 17), ('revisionCode', 0),
                           ('versionCodeMajor', 1), ('minSdk', 25), ('signerSha256', PROFILE),
                           ('sha256', SIGNER)]:
            report = comparison()
            report['proposed'][key] = value
            with self.subTest(key=key, value=value), self.assertRaises(rb.RollbackError):
                plan(report)
        for key in ('upgrade', 'restore'):
            report = comparison()
            report[key]['possible'] = False
            with self.assertRaises(rb.RollbackError):
                plan(report)
        with self.assertRaises(rb.RollbackError):
            plan({})

    def test_approval_and_installation_must_match_before_backup(self):
        original = self.a.current
        for changes in (dict(profile_id=SIGNER), dict(users=(0, 10)), dict(users=(False,)),
                        dict(current_user=10), dict(active=True), dict(active=None),
                        dict(package='dev.conest.conest.debug.transportlab'),
                        dict(dedicated=False), dict(apk_sha256=PROPOSED), dict(version_code=17),
                        dict(revision_code=0), dict(signer_sha256=PROFILE)):
            self.a.current = replace(original, **changes)
            with self.subTest(changes=list(changes)), self.assertRaises(rb.RollbackError), self.trial():
                self.fail('unexpected trial')
        self.assertEqual(self.a.actions, [])

    def test_backup_must_be_whole_and_match_inactive_profile(self):
        for data in (profile(root=False), profile()[:800], profile(mode=0o644),
                     profile(b'other'), profile(name='moved')):
            self.a.kept = data
            with patch.object(self.a, 'backup', return_value=sha(data)):
                with self.assertRaises(rb.RollbackError), self.trial():
                    self.fail('unexpected trial')
        with patch.object(self.a, 'backup', return_value=ORIGINAL):
            with self.assertRaises(rb.RollbackError), self.trial():
                self.fail('unexpected trial')
        self.assertEqual(self.a.actions, [])

    def test_stream_exit_errors_are_private_and_stop_mutation(self):
        def fail():
            raise OSError(PRIVATE)

        self.a.after_read = fail
        with self.assertRaises(rb.RollbackError) as raised, self.trial():
            self.fail('unexpected trial')
        self.assertNotIn(PRIVATE, str(raised.exception))
        self.assertEqual(self.a.actions, ['backup'])

    def test_state_change_after_capture_stops_before_replacement(self):
        self.a.after_read = lambda: setattr(self.a, 'current', replace(self.a.current, active=True))
        with self.assertRaises(rb.RollbackError), self.trial():
            self.fail('unexpected trial')
        self.assertEqual(self.a.actions, ['backup'])

    def test_backup_swap_during_live_capture_blocks_initial_upgrade(self):
        self.a.after_read = lambda: setattr(self.a, 'kept', profile(mtime=3))
        with self.assertRaisesRegex(rb.RollbackError, 'backup digest mismatch'), self.trial():
            self.fail('unexpected trial')
        self.assertEqual(self.a.actions, ['backup'])

    def test_cancellation_restores_same_size_changes_before_propagating(self):
        with self.assertRaises(KeyboardInterrupt), self.trial() as digest:
            self.assertEqual(digest, sha(profile()))
            self.a.current = replace(self.a.current, active=True)
            self.a.live = profile(b'other')
            raise KeyboardInterrupt
        self.assertEqual(self.a.actions, ['backup', 'candidate', 'stop', 'original', 'restore'])
        self.assertEqual(self.a.live, self.a.kept)
        self.assertEqual(self.a.current.apk_sha256, ORIGINAL)
        self.assertFalse(self.a.current.active)

    def test_matching_profile_needs_no_write_or_repeated_install(self):
        with self.trial() as digest:
            self.a.live = profile(mtime=2)
        report = rb.recover(self.plan, self.a, digest)
        self.assertEqual(self.a.actions, ['backup', 'candidate', 'original'])
        self.assertEqual(report, dict(directories=2, files=1, bytes=5))

    def test_ambiguous_installer_failure_rolls_back_once(self):
        original = self.a.replace_apk

        def interrupted(digest):
            original(digest)
            if digest == PROPOSED:
                raise RuntimeError(PRIVATE)
            return True

        self.a.replace_apk = interrupted
        with self.assertRaises(rb.RollbackError) as raised, self.trial():
            self.fail('unexpected trial')
        self.assertNotIn(PRIVATE, str(raised.exception))
        self.assertEqual(self.a.actions, ['backup', 'candidate', 'original'])

    def test_installer_success_is_not_proof_of_replacement(self):
        with patch.object(self.a, 'replace_apk', return_value=True):
            with self.assertRaisesRegex(rb.RollbackError, 'unexpected installed APK'), self.trial():
                self.fail('unexpected trial')
        self.assertEqual(self.a.actions, ['backup'])
        self.assertEqual(self.a.live, self.a.kept)

    def test_profile_restore_needs_original_apk_observed_after_replacement(self):
        install = self.a.replace_apk
        self.a.replace_apk = lambda digest: digest == ORIGINAL or install(digest)
        with self.assertRaisesRegex(rb.RollbackError, 'unexpected installed APK'), self.trial():
            self.a.live = profile(b'other')
        self.assertEqual(self.a.actions, ['backup', 'candidate'])
        self.assertEqual(self.a.live, profile(b'other'))

    def test_paths_and_other_unbound_inputs_are_rejected_before_callbacks(self):
        with patch.object(self.a, 'state', side_effect=AssertionError) as state:
            for value in (None, '', '/path', 'command --flag', b'a' * 64):
                with self.assertRaisesRegex(rb.RollbackError, 'invalid recovery binding'):
                    rb.recover(self.plan, self.a, value)
            state.assert_not_called()

    def test_backup_change_during_reinstallation_blocks_profile_write(self):
        install = self.a.replace_apk

        def altered(digest):
            if digest == ORIGINAL:
                self.a.kept = profile(mtime=2)
            return install(digest)

        self.a.replace_apk = altered
        with self.assertRaisesRegex(rb.RollbackError, 'backup digest mismatch'), self.trial():
            self.a.live = profile(b'other')
        self.assertEqual(self.a.actions, ['backup', 'candidate', 'original'])
        self.assertEqual(self.a.live, profile(b'other'))

    def test_foreign_profile_or_unverified_apk_never_receives_recovery(self):
        for changes in (dict(current_user=2), dict(apk_sha256=PROFILE),
                        dict(signer_sha256=PROFILE), dict(users=(0, 1))):
            self.a = Fake()
            with self.assertRaises(rb.RollbackError), self.trial():
                self.a.current = replace(self.a.current, **changes)
            self.assertEqual(self.a.actions, ['backup', 'candidate'])
            self.assertIsNotNone(self.a.kept)

    def test_changed_archive_blocks_recovery_even_with_same_logical_contents(self):
        with self.assertRaisesRegex(rb.RollbackError, 'backup digest mismatch'), self.trial():
            self.a.kept = profile(mtime=3)
        self.assertEqual(self.a.actions, ['backup', 'candidate'])

    def test_unconfirmed_stop_cannot_proceed(self):
        for stopped in (False, True):
            self.a = Fake()
            with patch.object(self.a, 'quiesce', return_value=stopped):
                with self.assertRaises(rb.RollbackError), self.trial():
                    self.a.current = replace(self.a.current, active=True)
            self.assertEqual(self.a.actions, ['backup', 'candidate'])

    def test_mismatch_and_interrupted_restore_keep_retryable_checkpoint(self):
        for result in (False, True):
            self.a = Fake()
            with patch.object(self.a, 'restore_data', return_value=result):
                with self.assertRaises(rb.RollbackError), self.trial() as digest:
                    self.a.live = profile(mode=0o640)
            self.assertEqual(sha(self.a.kept), digest)
            self.assertEqual(self.a.current.apk_sha256, ORIGINAL)
            rb.recover(self.plan, self.a, digest)
            self.assertEqual(self.a.live, profile())
            self.assertEqual(self.a.actions, ['backup', 'candidate', 'original', 'restore'])


if __name__ == '__main__':
    unittest.main()

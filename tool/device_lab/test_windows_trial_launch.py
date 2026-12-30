"""Synthetic exact Windows upgrade protocol. No host, executable or profile access."""
from dataclasses import replace
from datetime import datetime
import json
from pathlib import Path
import re
import unittest

if __package__:
    from . import desktop_rollback as dr, windows_qualification as wq
    from .test_desktop_rollback import build, evidence, exact_package
    from .test_windows_trial_clone import COLLECTOR, LAB, NEW, OLD, SID, binding, sha, synthetic
else:
    import desktop_rollback as dr
    import windows_qualification as wq
    from test_desktop_rollback import build, evidence, exact_package
    from test_windows_trial_clone import COLLECTOR, LAB, NEW, OLD, SID, binding, sha, synthetic


SCRIPT = Path(__file__).with_name('windows_trial_launch.ps1').read_bytes()
SOURCE = SCRIPT.decode('ascii')
EVIDENCE = LAB + '\\conest-evidence-' + 'e' * 32
LAYOUT = dr.Layout.create('windows', LAB + r'\archive', OLD, NEW, EVIDENCE)


def encoded(value):
    return json.dumps(value, separators=(',', ':')).encode()


def body(name):
    return SOURCE.split('function ' + name, 1)[1].split('\nfunction ', 1)[0]


def example():
    """Private adapter inputs. All hashes and identities are synthetic."""
    old = exact_package('windows', 355)
    new = exact_package('windows', 387, extras=[('tdjson.dll', b'new component', 0)])
    original = synthetic(old, OLD, 1)
    seed = dict(original, seed=True, entries=[row for row in original['entries']
                if not row['path'].startswith(dr.PROFILE + '/') or row['path'] == dr.DESCRIPTOR])
    clone = synthetic(new, NEW, 1000)
    upgraded = synthetic(new, NEW, 1000)
    next(row for row in upgraded['entries'] if row['path'] == dr.VAULT)['sha256'] = sha(b'migrated')
    cases = []
    previous = None
    for phase, package, before, after in zip(dr.PHASES, (old, new, new),
                                             (seed, clone, upgraded), (original, upgraded, upgraded)):
        initial = phase == 'baseline'
        root = before['root']
        stage = dict(schema=1 if initial else 2, sid=SID, labRoot=LAB, trialRoot=root,
                     zipPath=LAB + ('\\old.zip' if initial else '\\next.zip'),
                     sha256=package.sha256, members=package.members)
        if not initial:
            stage.update(collectorSha256=sha(COLLECTOR), baselineTrialDigest=binding(OLD, old),
                         baselineInventoryPath=EVIDENCE + r'\baseline.inventory.json',
                         baselineInventorySha256=sha(encoded(original)))
        observed = evidence(LAYOUT, phase, package.build)
        report = observed.report
        report['steps'][-1]['result'] = 'synthetic invite'
        report['errorHistory'] = 'private diagnostics'
        for key in ('startedAt', 'finishedAt'):
            report[key] = report[key].replace('+00:00', 'Z')
        plan = dict(schema=1, phase=phase, labRoot=LAB, trialRoot=root, evidenceRoot=EVIDENCE,
                    sid=SID, sessionId=4, trialDigest=binding(root, package), build=package.build.protocol_id,
                    deviceId=None if initial else report['deviceId'], argv=list(LAYOUT.launch(phase)),
                    launcherSha256=sha(SCRIPT), collectorSha256=sha(COLLECTOR),
                    packageSha256=package.sha256, previousReceiptSha256=previous,
                    stagePlanPath=LAB + ('\\seed.json' if initial else '\\clone.json'),
                    stagePlanSha256=sha(encoded(stage)), inventorySha256=sha(encoded(before)),
                    inventoryPath=(EVIDENCE + r'\upgrade.inventory.json' if phase == 'restart'
                                   else LAB + '\\' + phase + '.capture.json'))
        receipt = {k: v for k, v in plan.items() if k not in
                   ('labRoot', 'deviceId', 'evidenceRoot', 'stagePlanPath', 'inventoryPath')}
        receipt.update(processId=123, processes=2, exitCode=0, planSha256=sha(encoded(plan)),
                       launched=observed.launched.isoformat().replace('+00:00', 'Z'),
                       exited=observed.exited.isoformat().replace('+00:00', 'Z'),
                       reportSha256=sha(encoded(report)), postInventorySha256=sha(encoded(after)),
                       containmentSha256=sha(phase.encode()))
        previous = sha(encoded(receipt))
        cases.append((package, plan, stage, receipt, report, before, after))
    return cases


class WindowsLaunchTest(unittest.TestCase):
    def assert_order(self, source, *labels):
        positions = [source.index(label) for label in labels]
        self.assertEqual(positions, sorted(positions))

    def test_exact_capture_and_receipt_chain_feed_qualification(self):
        launches, captures = [], []
        previous = None
        for package, plan, stage, receipt, report, before, after in example():
            phase = plan['phase']
            fields = set(re.findall(r'(\w+)=', body('Start-Trial').split('return @{')[1]))
            fields.update(re.findall(r"\$receipt\['(\w+)'\] =", SOURCE))
            self.assertEqual(fields, set(receipt))
            self.assertEqual(set(re.findall(r'\$plan\.(\w+)', SOURCE)) | {'schema', 'argv'}, set(plan))
            self.assertEqual(sha(encoded(plan)), receipt['planSha256'])
            self.assertEqual(sha(encoded(report)), receipt['reportSha256'])
            self.assertEqual(sha(encoded(stage)), receipt['stagePlanSha256'])
            self.assertEqual(sha(encoded(before)), receipt['inventorySha256'])
            self.assertEqual(sha(encoded(after)), receipt['postInventorySha256'])
            self.assertEqual(sha(encoded(previous)) if previous else None, plan['previousReceiptSha256'])
            self.assertEqual(receipt['packageSha256'], package.sha256)
            self.assertNotIn('private diagnostics', str(receipt))
            self.assertNotIn('synthetic invite', str(receipt))
            if phase == 'upgrade':
                self.assertEqual(stage['baselineInventorySha256'], previous['postInventorySha256'])
                self.assertEqual(stage['baselineTrialDigest'], previous['trialDigest'])
            if phase == 'restart':
                self.assertEqual(previous['postInventorySha256'], receipt['inventorySha256'])
                self.assertEqual(previous['trialDigest'], receipt['trialDigest'])
                self.assertEqual(previous['stagePlanSha256'], receipt['stagePlanSha256'])
            previous = receipt
            for sample in before, after:
                captures.append(wq.collect(LAYOUT, plan['trialRoot'], package.build, encoded(sample),
                                           seed=sample['seed'], components=package))
            if phase == 'upgrade':
                wq.verify_clone(LAYOUT, captures[1], captures[2], require_exact=True)
            data = dict(report)
            data.pop('errorHistory')
            data['steps'][-1].pop('result')
            launches.append(dr.Startup(tuple(receipt['argv']), receipt['exitCode'],
                                       datetime.fromisoformat(receipt['launched'].replace('Z', '+00:00')),
                                       datetime.fromisoformat(receipt['exited'].replace('Z', '+00:00')), data))
        seed, base, clone, upgraded, restart_input, restarted = captures
        self.assertEqual(restart_input, upgraded)
        case = dict(layout=LAYOUT, archive_before=sha(b'archive'), archive_after=sha(b'archive'),
                    seed=seed, baseline=base, baseline_after=base, clone=clone, upgraded=upgraded,
                    restarted=restarted, startups=launches, require_exact=True)
        self.assertTrue(wq.verify(**case)['exactPackages'])
        wrong = replace(launches[2], report=dict(launches[2].report, deviceId='dev-' + 'e' * 20))
        for key, changed in [('archive_after', sha(b'changed')), ('baseline_after', clone),
                             ('startups', [*launches[:2], wrong]),
                             ('startups', launches[:1]), ('startups', [launches[0]] * 3)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                wq.verify(**{**case, key: changed})

    def test_reports_require_unchanged_identity_fresh_timing_and_exact_arguments(self):
        for package, plan, _, _, _, _, _ in example():
            phase = plan['phase']
            run = evidence(LAYOUT, phase, package.build)
            self.assertEqual(tuple(plan['argv']), run.argv)
            for arg in run.argv[1:]:
                self.assertIn(arg if not arg.startswith('--debug-report=') else '--debug-report=$ReportPath',
                              body('Assert-Arguments'))
            self.assertEqual('--debug-name=lab-upgrade' in run.argv, phase == 'baseline')
            for bad in (replace(run, launched=run.exited), replace(run, exit_code=1),
                        replace(run, argv=run.argv + ('--debug-approve',)),
                        replace(run, report=dict(run.report, build=build(12).protocol_id)),
                        replace(run, report=dict(run.report, deadlineReached=True)),
                        replace(run, report=dict(run.report, contacts=[{}])),
                        replace(run, report=dict(run.report, steps=run.report['steps'][:-1]))):
                with self.subTest(phase=phase), self.assertRaises(ValueError):
                    dr._startup(LAYOUT, phase, package.build, bad)
        check = body('Assert-ReportData')
        for field in ('deviceId', 'onlyTransport', 'startedAt', 'finishedAt', 'carriers',
                      'calls', 'chats', 'contacts', 'events', 'timings', 'steps', 'deadlineReached'):
            self.assertIn(field, check)
        self.assertIn('$data.deviceId -cne $plan.deviceId', check)
        self.assertIn('$written -lt (Get-Utc $Observation.launched)', SOURCE)
        self.assertIn("Open-Pinned ($ReportPath + '.invite')", SOURCE)

    def test_all_approvals_and_exact_files_are_checked_before_launch(self):
        run = body('Invoke-Launch')
        self.assert_order(run, 'Open-Pinned $PlanPath $PlanSha256', 'Open-Pinned $ContainmentPath',
                          'Assert-Containment', 'Assert-Desktop', 'Assert-Arguments',
                          'Open-Pinned $PSCommandPath', 'Open-Pinned $collector', '& $collector -LoadCollector',
                          'Assert-Private $evidence', 'Assert-Evidence $false', 'Open-Pinned $plan.stagePlanPath',
                          '$stage.sha256 -cne $plan.packageSha256', 'Assert-Previous', 'Read-Capture',
                          'Lock-Image', 'Write-NewFile $attempt', 'Assert-Evidence $false -Claimed',
                          'Start-Trial $argv', 'Assert-Report', 'Save-Capture', 'Assert-Evidence $true',
                          "Write-NewFile ($receiptPath + '.tmp')", '[IO.File]::Move')
        self.assertIn('$run -ne 355', run)
        self.assertIn('$run -le 355', run)
        self.assert_order(body('Lock-Image'), 'Assert-Current', 'Assert-Package', 'Assert-Independent',
                          'ConestTrialScan]::Hold', 'Assert-Private')
        self.assertEqual(body('Lock-Image').count('Assert-Current'), 2)
        for label in ('Open-Pinned $path $digest', '$prior.postInventorySha256 -cne $plan.inventorySha256',
                      '$prior.postInventorySha256 -cne $stage.baselineInventorySha256',
                      '$prior.stagePlanSha256 -cne $plan.stagePlanSha256', '$prior.previousReceiptSha256',
                      'Assert-Arguments $prior', 'Open-Pinned $path $prior.reportSha256', 'Assert-Report $prior'):
            self.assertIn(label, body('Assert-Previous'))
        self.assertIn('Assert-Current $baseline', body('Save-Capture'))
        self.assertIn('[IO.FileMode]::CreateNew', body('Write-NewFile'))
        self.assertNotIn('[IO.FileMode]::Create,', SOURCE)
        self.assertNotRegex(SOURCE, r'(?i)Remove-Item|::Delete\(|Stop-Process|ScheduledTask|netsh|Set-Net')

    def test_no_app_before_independent_grant_and_atomic_job_assignment(self):
        lease = body('Assert-Containment')
        for field in ('networkIsolated', 'descendantsIsolated', 'dedicatedDesktop'):
            self.assertIn(f'$proof.{field} -isnot [bool] -or !$proof.{field}', lease)
        for field in ('observedAtUtc', 'expiresAtUtc', 'sessionId', 'sid', 'planSha256'):
            self.assertIn('$proof.' + field, lease)
        self.assertIn('$now.AddSeconds(195)', lease)
        self.assert_order(body('Start-Trial'), "GetProcessesByName('conest')", 'Assert-Desktop',
                          'Assert-Containment', '[ConestTrialJob]::Run')
        self.assertNotIn('Start-Process', SOURCE)
        self.assertNotIn('.Kill()', SOURCE)
        self.assertIn('KillOnClose = 0x2000', SOURCE)
        self.assertIn('expectedSession, milliseconds, 0)', SOURCE)
        self.assert_order(SOURCE.split('static Result RunChecked(', 1)[1],
                          'CreateJobObject(zero, null)', 'SetInformationJobObject(job',
                          'new IntPtr(0x20002)', 'new IntPtr(0x2000d)', 'started = CreateProcess',
                          'Suspended | Unicode | Extended | NoWindow', 'IsProcessInJob(child.Process',
                          'ProcessIdToSessionId(child.Id', 'ImageMatches(child.Process', 'ResumeThread(child.Thread)',
                          'WaitForSingleObject(child.Process', 'code == expectedExit', 'Drain(job, 2000)',
                          'complete = true', 'if (started && !complete)', 'TerminateJobObject(job',
                          'Drain(job, 5000)', 'CloseHandle(job)')
        self.assertIn('foreach ($lock in $locks)', SOURCE)
        self.assertIn('if ($run.Processes -ne ($control.Processes + 1))', SOURCE)
        self.assertIn('if ($timedOut -ne $run.Processes)', SOURCE)
        self.assert_order(SOURCE.split('static Result RunChecked(', 1)[1], 'if (wait == 0x102)',
                          'throw expired', 'TerminateJobObject(job', 'uint total = Drain(job, 5000)',
                          'expired.Processes = total')
        self.assertLessEqual(len(SCRIPT), 65536)


if __name__ == '__main__':
    unittest.main()

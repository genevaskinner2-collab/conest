"""Offline strict runner probes with a simulated monotonic clock and no hardware."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

if __package__:
    from .test_nightly_evidence import BUILD, scenario
else:
    from test_nightly_evidence import BUILD, scenario


LAB = Path(__file__).with_name('lab.sh').resolve()
SOURCE = LAB.read_text()


def shell_function(name):
    start = SOURCE.index(name + '() {')
    return SOURCE[start:SOURCE.index('\n}\n', start) + 3]


CLOCK = r"""
now=100
strict_now() { strict_time=$now; }
sleep() { now=$((now + $1)); }
EXISTING_ACCOUNTS_ONLY=1
"""
REPORTS = shell_function('strict_reports') + '\nout=. ORDER=normal RUN=burst ONLY= DEADLINE=2700 IDLE=0\n'


class LabDeadlinesTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def invoke(self, script, **settings):
        return subprocess.run(['bash', '-c', 'set -euo pipefail\n' + script, str(LAB)],
                              cwd=self.root, timeout=5, capture_output=True, text=True,
                              env=dict(PATH=os.environ['PATH'], **settings))

    def test_strict_budget_covers_idle_and_cannot_exceed_task_lifetime(self):
        script = shell_function('strict_now') + shell_function('strict_budget') + 'strict_budget\necho "$strict_seconds"'
        env = dict(WAIT='20', LINGER='600', IDLE='3600', DEADLINE='2700')
        good = self.invoke(script, **env)
        self.assertEqual(good.returncode, 0, good.stderr)
        self.assertEqual(int(good.stdout), 7020)
        for override in [dict(MAX_RUN='6299'), dict(MAX_RUN='7201'), dict(DEADLINE='59'), dict(IDLE='4400'),
                         dict(LINGER='3601'), dict(WAIT='060'), dict(WAIT='601'),
                         dict(MAX_RUN='x+1'), dict(DEADLINE='9999999999999999999999')]:
            with self.subTest(override=override):
                self.assertNotEqual(self.invoke(script, **{**env, **override}).returncode, 0)

    def test_slow_probes_consume_the_deadline_and_late_success_does_not_count(self):
        script = CLOCK + shell_function('wait_for') + r"""
timeout() {
  [[ "$1 $2" == '-k 2' ]] || return 33
  echo "$3" >> allowances
  now=$((now + $3))
  return "$PROBE_STATUS"
}
strict_until=137
if wait_for 'the Android invite' 'unused' 300; then exit 90; fi
echo "$now"
"""
        result = self.invoke(script, PROBE_STATUS='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), '137')
        self.assertEqual((self.root / 'allowances').read_text().split(), ['30', '5'])
        late = self.invoke(script.replace('strict_until=137', 'strict_until=103'), PROBE_STATUS='0')
        self.assertEqual(late.returncode, 0)
        self.assertEqual(late.stdout.strip(), '103')

    def test_linux_cannot_restart_a_full_wait_after_invite_setup(self):
        start = SOURCE.index('if [ -n "$linux_pid" ]; then', SOURCE.index('# --- Reports'))
        wait = SOURCE[start:SOURCE.index('strict_probe() {', start)]
        script = CLOCK + r"""
strict_until=107 linux_pid=fake LINGER=180 IDLE=0
kill() { [[ "$*" == '-0 fake' ]] || exit 99; }
trap 'echo "$now"' EXIT
""" + wait
        result = self.invoke(script)
        self.assertEqual(result.returncode, 1)
        self.assertIn('timed out', result.stderr)
        self.assertEqual(result.stdout.strip(), '107')

    def test_missing_peer_cannot_starve_the_other_report_or_extend_the_deadline(self):
        # The real bounded child shell calls these exported stubs exclusively.
        script = CLOCK + shell_function('strict_probe') + shell_function('strict_collect') + r"""
strict_until=103 out=. win_report=fixture android_report=fixture PACKAGE=fixture
win() { [[ $SKIP != windows ]] || return 1; if [[ $1 == type* ]]; then echo ready; [[ $SKIP != read ]]; fi; }
strict_adb() { [[ $SKIP != android ]] || return 1; if [[ $1 == exec-out ]]; then echo ready; fi; }
export -f win strict_adb
trap 'echo "$now"' EXIT
strict_collect
"""
        for missing, captured in [('windows', 'android'), ('android', 'windows'),
                                  ('read', 'android'), ('', 'android')]:
            with self.subTest(missing=missing):
                result = self.invoke(script, SKIP=missing)
                self.assertEqual(result.returncode, int(bool(missing)), result.stderr)
                self.assertEqual(result.stdout.strip(), '103' if missing in ('windows', 'android') else '100')
                report = self.root / (captured + '.json')
                self.assertEqual(report.read_text(), 'ready\n')
                report.unlink()

    def test_accepts_actual_gate_report_shapes_and_rejects_bad_reports_privately(self):
        for label in ('all-normal-burst', 'all-reverse-burst', 'iroh-normal-burst', 'all-normal-calls'):
            with self.subTest(label=label):
                for device, report in scenario(label, 0).items():
                    report.setdefault('calls', [])
                    report.setdefault('timings', [])
                    (self.root / (device + '.json')).write_text(json.dumps(report))
                route, order, kind = label.split('-')
                script = REPORTS + f'ONLY={route} ORDER={order} RUN={kind}\nstrict_reports\n'
                good = self.invoke(script, CONEST_GATE_BUILD=BUILD)
                self.assertEqual(good.returncode, 0, good.stderr)
        path = self.root / 'android.json'
        original = json.loads(path.read_text())
        for raw in ('', '{invalid SENSITIVE', '{"a":1,"a":2}',
                    *[json.dumps(dict(original, **change)) for change in
                      [dict(deadlineReached=True), dict(name='SENSITIVE'), dict(calls=[]),
                       dict(build='other'), dict(finishedAt=original['startedAt']), dict(phase='old')]]):
            path.write_text(raw)
            result = self.invoke(script, CONEST_GATE_BUILD=BUILD)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('SENSITIVE', result.stdout + result.stderr)
        path.unlink()
        self.assertNotEqual(self.invoke(script, CONEST_GATE_BUILD=BUILD).returncode, 0)


if __name__ == '__main__':
    unittest.main()

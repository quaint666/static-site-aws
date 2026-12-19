"""scripts/shift.sh and lib.sh's live_page, run against stand-ins for aws, curl and terraform."""

import json
import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

# The stand-ins record each call. What aws answers comes from files in $FAKE.
AWS = r"""#!/usr/bin/env bash
echo "aws $*" >>"$FAKE/calls"
case "$1 $2" in
  "lambda get-alias")
    if [[ $* == *RoutingConfig* ]]; then echo None; else cat "$FAKE/live"; fi ;;
  "deploy create-deployment")
    if [[ -e $FAKE/refuse ]]; then echo "DeploymentLimitExceededException" >&2; exit 254; fi
    echo d-TEST ;;
  "cloudwatch describe-alarms")
    head -n1 "$FAKE/alarms" 2>/dev/null || true; if [[ -e $FAKE/alarms ]] && (($(wc -l <"$FAKE/alarms") > 1)); then sed -i 1d "$FAKE/alarms"; fi ;;
  "deploy list-deployments") cat "$FAKE/running" 2>/dev/null || true ;;
  "deploy get-deployment")
    if [[ $* == *errorInformation* ]]; then echo "ALARM_ACTIVE resume-staging-errors"; exit; fi
    head -n1 "$FAKE/statuses"; if (($(wc -l <"$FAKE/statuses") > 1)); then sed -i 1d "$FAKE/statuses"; fi ;;
  "cloudfront get-distribution") cat "$FAKE/origin" ;;
esac
"""
CURL = '#!/usr/bin/env bash\necho "curl $*" >>"$FAKE/calls"\n'
TERRAFORM = '#!/usr/bin/env bash\n[[ -e $FAKE/distribution ]] && cat "$FAKE/distribution" || { echo "Warning: No outputs found"; }\n'


class FakeCloud(unittest.TestCase):
    def setUp(self):
        self.fake = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.fake)
        for name, body in (("aws", AWS), ("curl", CURL), ("terraform", TERRAFORM)):
            path = self.fake / name
            path.write_text(body)
            path.chmod(0o755)
        self.env = dict(os.environ, FAKE=str(self.fake), PATH=f"{self.fake}:{os.environ['PATH']}",
                        API_URL="https://api.example", PROBE_PAUSE="0", AWS_REGION="x")

    def put(self, name, text):
        (self.fake / name).write_text(text)

    def calls(self, start=""):
        lines = (self.fake / "calls").read_text().splitlines() if (self.fake / "calls").exists() else []
        return [line for line in lines if line.startswith(start)]


class ShiftTest(FakeCloud):
    def shift(self, *args, live="3", statuses="InProgress\nSucceeded\n"):
        self.put("live", live + "\n")
        self.put("statuses", statuses)
        return subprocess.run([ROOT / "scripts" / "shift.sh", "staging", *args],
                              env=self.env, capture_output=True, text=True, timeout=60)

    def created(self):
        (call,) = self.calls("aws deploy create-deployment")
        return call

    def test_a_version_that_is_already_live_is_left_alone(self):
        result = self.shift("3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("aws deploy"), [])

    def test_shifts_from_the_live_version_and_sends_probes_while_it_runs(self):
        result = self.shift("4")
        self.assertEqual(result.returncode, 0, result.stderr)
        call = self.created()
        self.assertIn("--deployment-group-name resume-staging", call)
        revision = json.loads(call.split("--revision ")[1].split(" --query")[0])
        properties = json.loads(revision["appSpecContent"]["content"])["Resources"][0]["counter"]["Properties"]
        self.assertEqual(properties, {"Name": "resume-staging-counter", "Alias": "live",
                                      "CurrentVersion": "3", "TargetVersion": "4"})
        self.assertNotIn("AllAtOnce", call)
        probes = self.calls("curl")
        self.assertTrue(probes)
        self.assertIn("x-probe: 1", probes[0])
        self.assertIn("https://api.example/visit", probes[0])

    def test_waits_for_the_alarms_to_clear_before_starting(self):
        self.put("alarms", "resume-staging-errors\nresume-staging-errors\n\n")
        result = self.shift("4")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls("aws ")
        asked = [i for i, c in enumerate(calls) if c.startswith("aws cloudwatch describe-alarms")]
        create = next(i for i, c in enumerate(calls) if c.startswith("aws deploy create-deployment"))
        self.assertEqual(len([i for i in asked if i < create]), 3)
        for name in ("errors", "server-errors", "slow"):
            self.assertIn(f"resume-staging-{name}", calls[asked[0]])

    def test_gives_up_when_the_alarms_stay_on(self):
        self.put("alarms", "resume-staging-errors\n")
        self.env["ALARM_WAIT"] = "1"
        result = self.shift("4")
        self.assertEqual(result.returncode, 1)
        self.assertIn("resume-staging-errors", result.stderr)
        self.assertIn("emergency", result.stderr)
        self.assertEqual(self.calls("aws deploy create-deployment"), [])

    def test_emergency_does_not_wait_for_alarms(self):
        self.put("alarms", "resume-staging-errors\n")
        result = self.shift("4", "--emergency")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("aws cloudwatch"), [])

    def test_a_rollback_fails_the_run_and_says_why(self):
        result = self.shift("4", statuses="InProgress\nStopped\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("ALARM_ACTIVE resume-staging-errors", result.stderr)
        self.assertIn("version 3 is live", result.stderr)

    def test_a_deployment_already_running_is_named(self):
        self.put("refuse", "")
        self.put("running", "d-OTHER\n")
        result = self.shift("4")
        self.assertEqual(result.returncode, 1)
        self.assertIn("d-OTHER", result.stderr)

    def test_emergency_uses_the_group_without_alarms(self):
        result = self.shift("4", "--emergency")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--deployment-group-name resume-staging-emergency", self.created())
        self.assertNotIn("override-alarm", self.created())  # that would need the right to change the group
        self.assertEqual(self.calls("aws deploy stop-deployment"), [])

    def test_emergency_stops_a_running_canary_first(self):
        self.put("running", "d-OTHER\n")
        result = self.shift("4", "--emergency")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls("aws deploy")
        stop = next(i for i, c in enumerate(calls) if c.startswith("aws deploy stop-deployment --deployment-id d-OTHER"))
        create = next(i for i, c in enumerate(calls) if c.startswith("aws deploy create-deployment"))
        self.assertLess(stop, create)

    def test_a_cancelled_run_stops_its_deployment(self):
        self.put("live", "3\n")
        self.put("statuses", "InProgress\n")
        self.env["PROBE_PAUSE"] = "0.05"
        run = subprocess.Popen([ROOT / "scripts" / "shift.sh", "staging", "4"], env=self.env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        self.addCleanup(run.kill)
        deadline = time.monotonic() + 20
        while not self.calls("curl") and time.monotonic() < deadline:
            time.sleep(0.05)
        os.killpg(run.pid, signal.SIGINT)  # what cancelling a GitHub run sends
        self.assertNotEqual(run.wait(timeout=20), 0)
        (stop,) = self.calls("aws deploy stop-deployment")
        self.assertIn("d-TEST --auto-rollback-enabled", stop)


class LivePageTest(FakeCloud):
    def live_page(self):
        result = subprocess.run(["bash", "-c", "set -euo pipefail; source scripts/lib.sh; live_page newbuild"],
                                cwd=ROOT, env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_is_the_folder_the_distribution_points_at(self):
        self.put("distribution", "E2ABC")
        self.put("origin", "/oldbuild\n")
        self.assertEqual(self.live_page(), "oldbuild")

    def test_is_the_new_build_when_there_is_no_distribution_yet(self):
        self.assertEqual(self.live_page(), "newbuild")


if __name__ == "__main__":
    unittest.main()

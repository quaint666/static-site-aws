"""scripts/shift.sh and lib.sh's live_page, run against stand-ins for aws, curl and terraform."""

import json
import os
import shutil
import subprocess
import tempfile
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
  "deploy list-deployments") echo d-OTHER ;;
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

    def test_a_rollback_fails_the_run_and_says_why(self):
        result = self.shift("4", statuses="InProgress\nStopped\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("ALARM_ACTIVE resume-staging-errors", result.stderr)
        self.assertIn("version 3 is live", result.stderr)

    def test_a_deployment_already_running_is_named(self):
        self.put("refuse", "")
        result = self.shift("4")
        self.assertEqual(result.returncode, 1)
        self.assertIn("d-OTHER", result.stderr)

    def test_emergency_is_all_at_once_with_alarms_off(self):
        result = self.shift("4", "--emergency")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("CodeDeployDefault.LambdaAllAtOnce", self.created())
        self.assertIn("--override-alarm-configuration enabled=false", self.created())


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

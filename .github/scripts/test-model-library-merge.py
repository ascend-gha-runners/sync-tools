#!/usr/bin/env python3
"""Run the workflow's merge shell with mocked GitHub responses (no network)."""
import os
from pathlib import Path
import subprocess
import textwrap
import unittest


WORKFLOW = Path(__file__).resolve().parents[1] / "workflows/model-library.yml"
STEP = WORKFLOW.read_text(encoding="utf-8").split(
    "      - name: Squash-merge when checks are green\n", 1
)[1]
SCRIPT = textwrap.dedent(STEP.split("        run: |\n", 1)[1]).replace(
    'merge_when_ready "$PR" 900', 'merge_when_ready "$PR" 15'
)
MOCKS = r'''
sleep() { :; }
gh() {
  case "$1" in
    api)
      case "$2" in
        */check-runs*)
          [ "$TEST_API_ERROR" = 0 ] || return 1
          printf '%s\n' "$TEST_CHECKS" ;;
        */pulls/*)
          printf 'false\topen\t%s\t%s\n' "$TEST_SHA" "$TEST_STATE" ;;
        *) return 99 ;;
      esac ;;
    pr)
      printf 'MERGE_CALL:%s\n' "$*"
      return 0 ;;
    *) return 99 ;;
  esac
}
'''


class MergeWorkflowTest(unittest.TestCase):
    def run_merge(self, state="unstable", extra="", api_error=False):
        checks = "plan\tcompleted\tsuccess\nledger\tcompleted\tsuccess\n"
        checks += "aiframe <- requests.json#1\tcompleted\tsuccess\n"
        checks += "merge\tin_progress\t\n" + extra
        env = dict(os.environ, REPO="example/repo", PR="177", TEST_SHA="abc123",
                   TEST_STATE=state, TEST_CHECKS=checks,
                   TEST_API_ERROR=str(int(api_error)))
        return subprocess.run(
            [os.environ.get("BASH", "bash"), "--noprofile", "--norc", "-s"],
            input=MOCKS + SCRIPT, text=True, capture_output=True, env=env,
            encoding="utf-8", timeout=20,
        )

    def test_unstable_with_only_own_pending_check_merges(self):
        result = self.run_merge()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("--squash --match-head-commit abc123", result.stdout)
        self.assertNotIn("--admin", result.stdout)

    def test_existing_mergeable_states(self):
        for state in ("clean", "behind", "has_hooks"):
            with self.subTest(state=state):
                self.assertEqual(self.run_merge(state).returncode, 0)

    def test_failed_external_check_blocks_merge(self):
        self.assert_blocked(self.run_merge(extra="lint\tcompleted\tfailure\n"))

    def test_pending_external_check_blocks_merge(self):
        self.assert_blocked(self.run_merge(extra="lint\tin_progress\t\n"))

    def test_conflict_or_policy_block_does_not_merge(self):
        for state in ("dirty", "blocked", "unknown"):
            with self.subTest(state=state):
                self.assert_blocked(self.run_merge(state))

    def test_check_api_failure_does_not_merge(self):
        self.assert_blocked(self.run_merge("clean", api_error=True))

    def assert_blocked(self, result):
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MERGE_CALL:", result.stdout)


if __name__ == "__main__":
    unittest.main()

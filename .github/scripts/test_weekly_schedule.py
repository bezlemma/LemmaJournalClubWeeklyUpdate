import datetime as dt
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("guard", Path(__file__).with_name("weekly_schedule.py"))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class ScheduleTests(unittest.TestCase):
    now = dt.datetime(2026, 12, 8, 2, tzinfo=dt.timezone.utc)

    def run_case(self, status="success", date="2026-12-07T14:00:00Z", job="collect", outcome="success", event="schedule"):
        runs = [{"id": 1, "conclusion": status, "head_branch": "main", "event": "schedule", "created_at": date}]
        return guard.needs_run(event, self.now, runs, lambda _: [{"name": job, "conclusion": outcome}], "collect")

    def test_completed_issue_skips_backup(self):
        self.assertFalse(self.run_case())

    def test_failed_or_skipped_run_retries(self):
        self.assertTrue(self.run_case(status="failure"))
        self.assertTrue(self.run_case(outcome="skipped"))
        self.assertTrue(self.run_case(job="schedule-check"))

    def test_previous_week_does_not_suppress_new_issue(self):
        self.assertTrue(self.run_case(date="2026-12-01T03:00:00Z"))

    def test_manual_rerun_is_always_available(self):
        self.assertTrue(self.run_case(event="workflow_dispatch"))

    def test_delayed_tuesday_keeps_monday_window(self):
        self.assertEqual(str(guard.week_start(self.now)), "2026-12-07")


if __name__ == "__main__":
    unittest.main()

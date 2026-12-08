"""Avoid regenerating a completed weekly issue when a backup schedule fires."""
import datetime as dt
import json
import os
from pathlib import Path
import urllib.parse
import urllib.request


def week_start(now):
    day = now.astimezone(dt.timezone.utc).date()
    return day - dt.timedelta(days=day.weekday())


def needs_run(event, now, runs, jobs, required_job):
    if event != "schedule":
        return True
    start = week_start(now).isoformat() + "T00:00:00Z"
    for run in runs:
        if (run.get("conclusion") != "success"
                or run.get("head_branch") != "main"
                or run.get("event") not in ("schedule", "workflow_dispatch")
                or run["created_at"] < start):
            continue
        # A skipped backup check or email-only run is not a completed issue.
        if any(job["name"] == required_job and job["conclusion"] == "success"
               for job in jobs(run["id"])):
            return False
    return True


def main():
    event = os.environ["GITHUB_EVENT_NAME"]
    now = dt.datetime.now(dt.timezone.utc)
    repo = os.environ["GITHUB_REPOSITORY"]
    workflow = os.environ["WEEKLY_WORKFLOW"]
    base = os.environ.get("GITHUB_API_URL", "https://api.github.com")

    def get(path):
        request = urllib.request.Request(base + "/repos/" + repo + "/" + path,
            headers={"Authorization": "Bearer " + os.environ["GH_TOKEN"],
                     "Accept": "application/vnd.github+json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)

    runs = []
    if event == "schedule":
        query = urllib.parse.urlencode({"branch": "main", "status": "success",
            "created": ">=" + week_start(now).isoformat(), "per_page": 100})
        page = 1
        while True:
            batch = get(f"actions/workflows/{workflow}/runs?{query}&page={page}")["workflow_runs"]
            runs.extend(batch)
            if len(batch) < 100:
                break
            page += 1

    due = needs_run(event, now, runs,
        lambda run_id: get(f"actions/runs/{run_id}/jobs?per_page=100")["jobs"],
        os.environ["WEEKLY_JOB"])
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        output.write("due=" + str(due).lower() + "\n")
        output.write("as_of=" + week_start(now).isoformat() + "\n")
    print("Weekly publication is due." if due else "This week's publication already completed; skipping backup run.")


if __name__ == "__main__":
    main()

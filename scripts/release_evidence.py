#!/usr/bin/env python3
"""Validate required GitHub check runs for the exact commits in a release range."""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

CHECKS = {
    "verify": ("verify",),
    "server": ("server",),
    "web": ("web",),
    "container": ("container image build",),
    "android": ("android (28)", "android (33)", "android (35)"),
}


def check_runs(repository: str, sha: str) -> list[dict]:
    result = subprocess.run(
        ["gh", "api", "--paginate", "--slurp",
         f"repos/{repository}/commits/{sha}/check-runs?per_page=100"],
        capture_output=True,
        text=True,
        check=False,
        env=os.environ,
    )
    if result.returncode != 0:
        raise RuntimeError(f"check-run lookup failed for {sha}: {result.stderr.strip()}")
    pages = json.loads(result.stdout)
    return [run for page in pages for run in page.get("check_runs", [])]


def latest_runs(runs: list[dict]) -> dict[str, dict]:
    latest: dict[str, dict] = {}
    for run in runs:
        name = run.get("name", "")
        if name not in latest or int(run.get("id", 0)) > int(latest[name].get("id", 0)):
            latest[name] = run
    return latest


def failures_for(runs: dict[str, dict], names: tuple[str, ...], sha: str) -> list[str]:
    failures = []
    for name in names:
        run = runs.get(name)
        if not run:
            failures.append(f"{name} @ {sha}: missing")
        elif run.get("status") != "completed" or run.get("conclusion") != "success":
            failures.append(f"{name} @ {sha}: {run.get('status')}/{run.get('conclusion')}")
    return failures


def validate(repository: str, required: dict[str, str]) -> tuple[list[str], bool]:
    failures: list[str] = []
    by_commit: dict[str, list[str]] = {}
    invalid = False
    for job, sha in required.items():
        names = CHECKS.get(job)
        if not names:
            invalid = True
            failures.append(f"unknown required job: {job}")
            continue
        by_commit.setdefault(sha, []).extend(names)

    cache: dict[str, dict[str, dict]] = {}
    for sha, names in by_commit.items():
        try:
            runs = latest_runs(check_runs(repository, sha))
            cache[sha] = runs
            failures.extend(failures_for(runs, tuple(dict.fromkeys(names)), sha))
        except (RuntimeError, ValueError) as exc:
            failures.append(str(exc))

    if not failures:
        return [], False

    # A full successful CI run on the release commit is stronger evidence than
    # the component-scoped historical mapping. It also keeps older releases
    # auditable when the current scope skipped heavy jobs for a metadata commit.
    head = required.get("verify")
    if not invalid and head:
        try:
            if head not in cache:
                cache[head] = latest_runs(check_runs(repository, head))
            all_names = tuple(dict.fromkeys(name for names in CHECKS.values() for name in names))
            if not failures_for(cache[head], all_names, head):
                return [], True
        except (RuntimeError, ValueError):
            pass
    return failures, False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scope-file", required=True)
    parser.add_argument("--repository", default=os.environ.get("GITHUB_REPOSITORY", ""))
    args = parser.parse_args()
    if not args.repository:
        parser.error("repository is required")
    try:
        scope = json.loads(Path(args.scope_file).read_text())
        required = scope["required"]
        if not isinstance(required, dict) or not required:
            raise ValueError("empty release scope")
    except (OSError, ValueError, KeyError) as exc:
        print(f"invalid release scope: {exc}", file=sys.stderr)
        return 2
    failures, used_full_head = validate(args.repository, required)
    if failures:
        print("Required CI checks have not passed:", file=sys.stderr)
        for failure in failures:
            print(f"- {failure}", file=sys.stderr)
        return 1
    if used_full_head:
        print("Release evidence passed via full successful CI on the release commit")
    else:
        print(f"Release evidence passed for {len(required)} required job group(s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

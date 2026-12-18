#!/usr/bin/env python3
"""Map a release range to the CI evidence required since the previous release.

The prepare job runs this before building anything. Metadata-only commits keep
the required evidence on the commits that actually changed each component.
When the previous published release or ancestry cannot be established, every
job is required on the release commit itself.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from change_scope import plan_for_files

JOB_KEYS = ("verify", "server", "web", "container", "android")


def run_git(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", *args], text=True, capture_output=True, check=False)


def resolve(ref: str) -> str | None:
    if not ref:
        return None
    result = run_git("rev-parse", "--verify", f"{ref}^{{commit}}")
    return result.stdout.strip() if result.returncode == 0 else None


def changed_files_for_commit(commit: str) -> list[str] | None:
    parents = run_git("rev-list", "--parents", "-n", "1", commit).stdout.split()
    if len(parents) <= 1:
        result = run_git("diff-tree", "--root", "--no-commit-id", "--name-only", "-r", "-z", commit)
    else:
        result = run_git("diff", "--name-only", "-z", parents[1], commit)
    if result.returncode != 0:
        return None
    return [item for item in result.stdout.split("\0") if item]


def full_evidence(head: str) -> dict[str, str]:
    return {job: head for job in JOB_KEYS}


def release_evidence(head: str, previous: str) -> tuple[dict[str, str], str]:
    head_sha = resolve(head)
    if not head_sha:
        raise ValueError(f"release commit is not resolvable: {head}")
    previous_sha = resolve(previous) if previous else None
    if not previous_sha:
        return full_evidence(head_sha), "no previous published release"
    if run_git("merge-base", "--is-ancestor", previous_sha, head_sha).returncode != 0:
        return full_evidence(head_sha), "previous release is not an ancestor of the release commit"

    commits = run_git("rev-list", "--reverse", f"{previous_sha}..{head_sha}")
    if commits.returncode != 0:
        return full_evidence(head_sha), "release history could not be read"
    latest: dict[str, str] = {}
    for commit in [item for item in commits.stdout.split() if item]:
        files = changed_files_for_commit(commit)
        if files is None:
            return full_evidence(head_sha), f"could not inspect commit {commit}"
        plan = plan_for_files(files)
        for job in ("server", "web", "container", "android"):
            if plan[job]:
                latest[job] = commit
    required = {"verify": head_sha, **latest}
    return required, previous_sha


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--previous", default="")
    args = parser.parse_args()
    try:
        required, detail = release_evidence(args.head, args.previous)
    except ValueError as exc:
        print(json.dumps({"error": str(exc), "required": full_evidence(args.head)}))
        return 2
    print(json.dumps({"required": required, "previous": detail}, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

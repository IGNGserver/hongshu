#!/usr/bin/env python3
"""Resolve the trusted CI scope for one pull request or main push."""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from change_scope import all_jobs_plan, changed_files, metadata_only_plan, plan_for_files


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("pull_request", "push", "full"), required=True)
    parser.add_argument("--base", default="")
    parser.add_argument("--head", default="")
    args = parser.parse_args()

    files = changed_files(args.mode, args.base, args.head)
    if files is None:
        plan = all_jobs_plan()
    elif not files:
        plan = metadata_only_plan()
    else:
        plan = plan_for_files(files)
    for key in ("full", "server", "web", "container", "android"):
        print(f"{key}={'true' if plan[key] else 'false'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Fail-closed change classification shared by CI and release evidence checks.

Only repository-relative POSIX paths are accepted. Anything not deliberately
classified as metadata, server, web, android, or container is a full-scope
change. Shared contracts, database migrations, scripts, and workflow changes
also force the full validation set.
"""
from __future__ import annotations

import subprocess
from pathlib import Path
from typing import Iterable

JOB_KEYS = ("server", "web", "container", "android")
METADATA_PATHS = {
    "VERSION",
    "README.md",
    "AGENTS.md",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "LICENSE",
    ".gitignore",
    ".gitattributes",
    ".editorconfig",
    "compose.yml",
    "compose.external.yml",
    "compose.external-backup.yml",
    ".env.example",
}
FULL_PREFIXES = ("protocol/", "db/", "scripts/", ".github/")


def classify_path(path: str) -> str:
    path = path.strip()
    if path.startswith("./"):
        path = path[2:]
    if not path:
        return "full"
    if path in METADATA_PATHS:
        return "metadata"
    if path.startswith("docs/") or path.startswith("website/"):
        return "metadata"
    if path.startswith("android/"):
        return "android"
    if path.startswith("server/"):
        return "server"
    if path.startswith("web/"):
        return "web"
    if path in {"Dockerfile", ".dockerignore"}:
        return "container"
    if path.startswith(FULL_PREFIXES):
        return "full"
    return "full"


def plan_for_files(files: Iterable[str]) -> dict[str, bool]:
    categories = {classify_path(path) for path in files}
    if "full" in categories:
        return {"full": True, "server": True, "web": True, "container": True, "android": True}
    # Browser smoke validates the server together with the Web build, and the
    # container contains both. A Web-only change therefore revalidates both.
    server = "server" in categories or "web" in categories
    web = "web" in categories
    container = "container" in categories or "server" in categories or "web" in categories
    android = "android" in categories
    return {
        "full": False,
        "server": server,
        "web": web,
        "container": container,
        "android": android,
    }


def all_jobs_plan() -> dict[str, bool]:
    return {"full": True, "server": True, "web": True, "container": True, "android": True}


def metadata_only_plan() -> dict[str, bool]:
    return {"full": False, "server": False, "web": False, "container": False, "android": False}


def git(args: list[str], *, root: Path | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args],
        cwd=root,
        text=True,
        capture_output=True,
        check=False,
    )


def _resolve_commit(ref: str, root: Path | None = None) -> str | None:
    if not ref or not ref.strip("0"):
        return None
    result = git(["rev-parse", "--verify", f"{ref}^{{commit}}"], root=root)
    return result.stdout.strip() if result.returncode == 0 else None


def changed_files(mode: str, base: str, head: str, *, root: Path | None = None) -> list[str] | None:
    """Return changed paths, or None when the range is not trusted."""
    if mode == "full":
        return None
    head_sha = _resolve_commit(head, root)
    if not head_sha:
        return None
    if mode == "pull_request":
        base_sha = _resolve_commit(base, root)
        if not base_sha:
            return None
        merged = git(["merge-base", base_sha, head_sha], root=root)
        if merged.returncode != 0:
            return None
        diff_base = merged.stdout.strip()
    elif mode == "push":
        base_sha = _resolve_commit(base, root)
        if not base_sha:
            return None
        ancestry = git(["merge-base", "--is-ancestor", base_sha, head_sha], root=root)
        if ancestry.returncode != 0:
            return None
        diff_base = base_sha
    else:
        return None

    diff = git(["diff", "--name-only", "-z", diff_base, head_sha], root=root)
    if diff.returncode != 0:
        return None
    return [item for item in diff.stdout.split("\0") if item]

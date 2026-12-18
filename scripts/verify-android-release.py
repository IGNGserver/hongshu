#!/usr/bin/env python3
"""Verify the signed APK's package identity, version, and release certificate."""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path

PACKAGE = "io.hongshu.app"
VERSION_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-(alpha|beta|rc)\.([1-9]\d*))?$"
)
BADGING_RE = re.compile(
    r"^package: name='([^']+)' versionCode='([0-9]+)' versionName='([^']+)'",
    re.MULTILINE,
)
CERT_RE = re.compile(r"^Signer #\d+ certificate SHA-256 digest: ([0-9a-fA-F]{64})$", re.MULTILINE)


def expected_version_code(version: str) -> int:
    match = VERSION_RE.fullmatch(version)
    if not match:
        raise ValueError(f"invalid version {version!r}")
    major, minor, patch, channel, iteration = match.groups()
    major, minor, patch = int(major), int(minor), int(patch)
    if minor >= 100 or patch >= 100:
        raise ValueError("minor and patch must stay below 100 for Android versionCode")
    if channel is None:
        channel_code = 9999
    else:
        number = int(iteration)
        if not 1 <= number <= 2999:
            raise ValueError("prerelease iteration exceeds Android versionCode range")
        channel_code = number + {"alpha": 0, "beta": 3000, "rc": 6000}[channel]
    code = major * 100_000_000 + minor * 1_000_000 + patch * 10_000 + channel_code
    if not 1 <= code <= 2_100_000_000:
        raise ValueError("versionCode exceeds Android range")
    return code


def parse_badging(output: str) -> tuple[str, int, str]:
    match = BADGING_RE.search(output)
    if not match:
        raise ValueError("aapt did not report package, versionCode, and versionName")
    return match.group(1), int(match.group(2)), match.group(3)


def parse_certificate(output: str) -> str:
    matches = CERT_RE.findall(output)
    if len(matches) != 1:
        raise ValueError("apksigner did not report exactly one signer certificate SHA-256 digest")
    return matches[0].lower()


def run_tool(command: list[str]) -> str:
    result = subprocess.run(
        command,
        cwd=tempfile.gettempdir(),
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise ValueError(f"{Path(command[0]).name} failed: {result.stderr.strip()}")
    return result.stdout


def validate(apk: Path, version: str, cert_sha256: str, apksigner: str, aapt: str) -> None:
    if not apk.is_file() or apk.stat().st_size == 0:
        raise ValueError(f"APK is missing or empty: {apk}")
    expected = expected_version_code(version)
    cert = cert_sha256.strip().lower()
    if not re.fullmatch(r"[0-9a-f]{64}", cert):
        raise ValueError("expected signing certificate must be a 64-character SHA-256 hex digest")
    badging = run_tool([aapt, "dump", "badging", str(apk)])
    package, version_code, version_name = parse_badging(badging)
    if package != PACKAGE:
        raise ValueError(f"unexpected package {package!r}, expected {PACKAGE!r}")
    if version_name != version:
        raise ValueError(f"APK versionName {version_name!r} does not match {version!r}")
    if version_code != expected:
        raise ValueError(f"APK versionCode {version_code} does not match expected {expected}")
    cert_output = run_tool([apksigner, "verify", "--print-certs", str(apk)])
    actual = parse_certificate(cert_output)
    if actual != cert:
        raise ValueError(f"APK signer {actual} does not match expected release certificate {cert}")
    print(f"APK verified: {package} {version_name} ({version_code}) signer {actual}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk", required=True, type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--cert", required=True)
    parser.add_argument("--apksigner", required=True)
    parser.add_argument("--aapt", required=True)
    args = parser.parse_args()
    try:
        validate(args.apk, args.version, args.cert, args.apksigner, args.aapt)
    except ValueError as exc:
        print(f"APK verification failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Prepare a self-contained Xcode project and check the device archive."""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def version_settings(version: str) -> dict[str, str]:
    """Keep the complete prerelease label; order builds like Android."""
    match = re.fullmatch(
        r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
        r"(?:-(alpha|beta|rc)\.([1-9][0-9]*))?", version
    )
    if not match:
        raise ValueError("invalid Hongshu version")
    major, minor, patch = map(int, match.groups()[:3])
    stage, iteration = match.groups()[3:]
    channel = 9999
    if stage:
        if not 1 <= int(iteration) <= 2999:
            raise ValueError("prerelease iteration outside 1..2999")
        channel = {"alpha": 0, "beta": 3000, "rc": 6000}[stage] + int(iteration)
    build = major * 100_000_000 + minor * 1_000_000 + patch * 10_000 + channel
    if minor >= 100 or patch >= 100 or build > 2_100_000_000:
        raise ValueError("version outside Hongshu build number range")
    return {
        "HONGSHU_VERSION": version,
        "MARKETING_VERSION": version.split("-")[0],
        "CURRENT_PROJECT_VERSION": str(build),
    }


def prepare(work: Path, version: str) -> None:
    if work.resolve().is_relative_to(ROOT):
        raise ValueError("use a clean build directory outside the repository")
    settings = version_settings(version)
    destination = work / "ios"
    destination.mkdir(parents=True)  # Never reuse previous fixture data or signing settings.
    for name in ("Hongshu", "HongshuTests", "HongshuUITests", "Hongshu.xcodeproj"):
        shutil.copytree(ROOT / "ios" / name, destination / name,
                        ignore=shutil.ignore_patterns("xcuserdata", "Loopback.json", ".DS_Store"))
    for name in ("App.plist", "Project.xcconfig"):
        shutil.copyfile(ROOT / "ios" / name, destination / name)
    # From iOS 17 onward, ATS also checks explicit IP addresses. Only the
    # Debug simulator target consumes this exception for the disposable Hub.
    debug = plistlib.loads((destination / "App.plist").read_bytes())
    debug["NSAppTransportSecurity"] = {
        "NSExceptionDomains": {"127.0.0.1": {"NSExceptionAllowsInsecureHTTPLoads": True}}
    }
    (destination / "Simulator.plist").write_bytes(plistlib.dumps(debug))
    (destination / "Version.xcconfig").write_text(
        "".join(f"{key} = {value}\n" for key, value in settings.items()), encoding="utf-8"
    )


def simulator_pair(devices: dict, sdk: str) -> tuple[str, str, str]:
    """Select both families on the same available 27 runtime, no newer than the SDK."""
    versions = {}
    for runtime, entries in devices.items():
        version = re.fullmatch(r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-(27-\d+(?:-\d+)?)", runtime)
        if version:
            versions[tuple(map(int, version[1].split("-")))] = (runtime, entries)
    for version, (runtime, entries) in sorted(versions.items(), reverse=True):
        if version[:2] > tuple(map(int, sdk.split(".")[:2])):
            continue
        available = {d["name"]: d["deviceTypeIdentifier"] for d in entries if d.get("isAvailable")}
        phones = sorted(n for n in available if n.startswith("iPhone"))
        pads = sorted(n for n in available if n.startswith("iPad"))
        if phones and pads:
            phone = next((p for p in phones if re.fullmatch(r"iPhone \d+", p)), phones[0])
            pad = next((p for p in pads if "13-inch" in p), pads[0])
            print(f"iOS {'.'.join(map(str, version))} • {phone} • {pad}", file=sys.stderr)
            return runtime, available[phone], available[pad]
    raise ValueError("need an available iPhone and iPad on an iOS 27 runtime")


def verify_app(app: Path, version: str) -> None:
    settings = version_settings(version)
    info = plistlib.loads((app / "Info.plist").read_bytes())
    expected = {
        "HongshuVersion": version,
        "CFBundleVersion": settings["CURRENT_PROJECT_VERSION"],
        "CFBundleShortVersionString": settings["MARKETING_VERSION"],
        "CFBundleIdentifier": "com.igng.hongshu.ios",
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "Hongshu",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "DTPlatformName": "iphoneos",
        "UIDeviceFamily": [1, 2],
        "MinimumOSVersion": "17.0",
        "UIBackgroundModes": ["fetch"],
        "BGTaskSchedulerPermittedIdentifiers": ["com.igng.hongshu.ios.refresh"],
    }
    for key, value in expected.items():
        if info.get(key) != value:
            raise ValueError(f"unexpected or missing {key}")
    if not re.fullmatch(r"iphoneos27(?:\.\d+)+", info.get("DTSDKName", "")):
        raise ValueError("expected iOS 27 device SDK")
    for key in ("NSLocalNetworkUsageDescription", "NSFaceIDUsageDescription",
                "UILaunchScreen", "CFBundleIcons"):
        if not info.get(key):
            raise ValueError(f"missing {key}")
    if not info["UIApplicationSceneManifest"].get("UIApplicationSupportsMultipleScenes"):
        raise ValueError("multiple windows are required")
    if info.get("UIRequiresFullScreen") or info.get("UIDesignRequiresCompatibility"):
        raise ValueError("full-screen or legacy UI override")
    if "NSAppTransportSecurity" in info or "NSContactsUsageDescription" in info:
        raise ValueError("unexpected network exceptions or contact access")
    if [entry["CFBundleURLSchemes"] for entry in info["CFBundleURLTypes"]] != [["hongshu"]]:
        raise ValueError("unexpected URL schemes")
    for name in ("PrivacyInfo.xcprivacy", "Assets.car", "en.lproj/InfoPlist.strings",
                 "zh-Hans.lproj/InfoPlist.strings"):
        if not (app / name).is_file():
            raise ValueError(f"missing {name}")
    if plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes()).get("NSPrivacyTracking") is not False:
        raise ValueError("unexpected tracking policy")
    for child in app.rglob("*"):
        if child.name in {"Loopback.json", "PlugIns", "embedded.mobileprovision", "_CodeSignature"} or (
            child.suffix in {".appex", ".xctest", ".entitlements", ".app"}
        ):
            raise ValueError(f"unexpected bundle content: {child.name}")
    binary = app / "Hongshu"
    if not os.access(binary, os.X_OK):
        raise ValueError("missing app executable")
    data = binary.read_bytes()
    for marker in (b"HONGSHU_UI_PASSWORD", b"HONGSHU_UI_PORT", b"Loopback.json", b"127.0.0.1"):
        if marker in data:
            raise ValueError("test-only input in release binary")
    arches = subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).split()
    commands = subprocess.check_output(["xcrun", "vtool", "-show-build", binary], text=True)
    if arches != ["arm64"] or not re.search(r"^\s*platform\s+IOS\s*$", commands, re.MULTILINE):
        raise ValueError("expected arm64 Mach-O built for iOS devices")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("prepare", "devices", "verify"))
    parser.add_argument("argument", help="work directory, simulator SDK version or archived .app")
    args = parser.parse_args()
    version = (ROOT / "VERSION").read_text().strip()
    if args.operation == "prepare":
        prepare(Path(args.argument), version)
    elif args.operation == "devices":
        print(*simulator_pair(json.load(sys.stdin)["devices"], args.argument))
    else:
        verify_app(Path(args.argument), version)

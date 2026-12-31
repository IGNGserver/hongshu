import importlib.util
import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import change_scope


def run_script(script, *args, cwd=None, env=None):
    return subprocess.run(
        [sys.executable, str(script), *args],
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


def git(cwd, *args):
    return subprocess.run(
        ["git", *args],
        cwd=cwd,
        capture_output=True,
        text=True,
        check=True,
    )


def init_repo(root):
    git(root, "init", "-b", "main")
    git(root, "config", "user.email", "synthetic@example.invalid")
    git(root, "config", "user.name", "Synthetic")
    (root / "VERSION").write_text("0.2.0-alpha.1\n")
    git(root, "add", "-A")
    git(root, "commit", "-m", "initial")
    return git(root, "rev-parse", "HEAD").stdout.strip()


def commit(root, *paths):
    for path in paths:
        file = root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(f"{path}\n")
    git(root, "add", "-A")
    git(root, "commit", "-m", f"change {paths}")
    return git(root, "rev-parse", "HEAD").stdout.strip()


class ChangeScopeTests(unittest.TestCase):
    def test_component_mapping(self):
        self.assertEqual(
            change_scope.plan_for_files(["VERSION", "docs/releases/v1.md", "website/site/index.html"]),
            {"full": False, "server": False, "web": False, "container": False, "android": False, "ios": False},
        )
        self.assertEqual(
            change_scope.plan_for_files(["server/main.go"]),
            {"full": False, "server": True, "web": False, "container": True, "android": False, "ios": False},
        )
        self.assertEqual(
            change_scope.plan_for_files(["web/app.js"]),
            {"full": False, "server": True, "web": True, "container": True, "android": False, "ios": False},
        )
        self.assertEqual(
            change_scope.plan_for_files(["android/app/MainActivity.kt"]),
            {"full": False, "server": False, "web": False, "container": False, "android": True, "ios": False},
        )
        for path in ("protocol/error-codes.v1.json", "db/migrations/001.sql", "scripts/x.py", ".github/workflows/ci.yml", "unknown.txt"):
            with self.subTest(path=path):
                self.assertEqual(change_scope.all_jobs_plan(), change_scope.plan_for_files([path]))

    def test_ios_scope_and_release_isolation(self):
        metadata = change_scope.metadata_only_plan()
        self.assertEqual(metadata, change_scope.plan_for_files([]))
        self.assertEqual(metadata, change_scope.plan_for_files(["ios/README.md", "VERSION"]))
        for path in ("ios/Hongshu/App.swift", "ios/HongshuTests/T.swift", "ios/App.plist",
                     "ios/Project.xcconfig", "ios/ci.sh", "ios/tools/fixture.py"):
            with self.subTest(path=path):
                self.assertEqual({**metadata, "ios": True}, change_scope.plan_for_files([path]))
        self.assertEqual({**metadata, "ios": True, "android": True},
                         change_scope.plan_for_files(["ios/ci.sh", "android/app/build.gradle.kts"]))
        with tempfile.TemporaryDirectory(prefix="hongshu-ios-scope-") as tmp:
            root = pathlib.Path(tmp)
            base = init_repo(root)
            head = commit(root, "ios/Hongshu/App.swift")
            for ancestor, tip, expected in (
                (base, base, metadata),
                (base, head, {**metadata, "ios": True}),
                ("0" * 40, head, change_scope.all_jobs_plan()),
            ):
                result = run_script(ROOT / "scripts/ci-scope.py", "--mode", "pull_request",
                                    "--base", ancestor, "--head", tip, cwd=root)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual({key: str(value).lower() for key, value in expected.items()},
                                 dict(line.split("=", 1) for line in result.stdout.splitlines()))
            result = run_script(ROOT / "scripts/release_scope.py", "--head", head, "--previous", base, cwd=root)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual({"verify": head}, json.loads(result.stdout)["required"])

    def test_ci_scope_uses_trusted_range_and_falls_back_to_full(self):
        with tempfile.TemporaryDirectory(prefix="hongshu-scope-") as tmp:
            root = pathlib.Path(tmp)
            init_repo(root)
            base = git(root, "rev-parse", "HEAD").stdout.strip()
            (root / "docs").mkdir()
            (root / "docs/readme.md").write_text("docs\n")
            head = commit(root, "docs/readme.md")
            result = run_script(ROOT / "scripts/ci-scope.py", "--mode", "pull_request", "--base", base, "--head", head, cwd=root)
            self.assertEqual(0, result.returncode, result.stderr)
            values = dict(line.split("=", 1) for line in result.stdout.splitlines())
            self.assertEqual({key: "false" for key in ("full", "server", "web", "container", "android", "ios")}, values)

            unknown = commit(root, "unknown/new.txt")
            result = run_script(ROOT / "scripts/ci-scope.py", "--mode", "pull_request", "--base", base, "--head", unknown, cwd=root)
            self.assertEqual(0, result.returncode, result.stderr)
            values = dict(line.split("=", 1) for line in result.stdout.splitlines())
            self.assertEqual({key: "true" for key in values}, values)

            result = run_script(ROOT / "scripts/ci-scope.py", "--mode", "push", "--base", "0" * 40, "--head", unknown, cwd=root)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertIn("full=true", result.stdout.splitlines())

    def test_metadata_only_commit_keeps_component_evidence_on_earlier_commit(self):
        with tempfile.TemporaryDirectory(prefix="hongshu-release-scope-") as tmp:
            root = pathlib.Path(tmp)
            init_repo(root)
            server = commit(root, "server/main.go")
            web = commit(root, "web/app.js")
            head = commit(root, "docs/releases/v1.md")
            result = run_script(ROOT / "scripts/release_scope.py", "--head", head, "--previous", server, cwd=root)
            self.assertEqual(0, result.returncode, result.stderr)
            required = json.loads(result.stdout)["required"]
            self.assertEqual(head, required["verify"])
            self.assertEqual(web, required["server"])
            self.assertEqual(web, required["web"])
            self.assertEqual(web, required["container"])
            self.assertNotIn("android", required)

    def test_no_previous_release_or_unknown_change_requires_full_evidence(self):
        with tempfile.TemporaryDirectory(prefix="hongshu-release-full-") as tmp:
            root = pathlib.Path(tmp)
            init_repo(root)
            head = commit(root, "server/main.go")
            result = run_script(ROOT / "scripts/release_scope.py", "--head", head, "--previous", "", cwd=root)
            self.assertEqual(0, result.returncode, result.stderr)
            required = json.loads(result.stdout)["required"]
            self.assertEqual({"verify", "server", "web", "container", "android"}, set(required))
            self.assertTrue(all(value == head for value in required.values()))

            unknown = commit(root, "unknown/new.txt")
            result = run_script(ROOT / "scripts/release_scope.py", "--head", unknown, "--previous", head, cwd=root)
            self.assertEqual(0, result.returncode, result.stderr)
            required = json.loads(result.stdout)["required"]
            self.assertTrue(all(value == unknown for value in required.values()))


class ReleaseEvidenceTests(unittest.TestCase):
    def fake_gh(self, directory, checks):
        path = directory / "gh"
        path.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "sha = sys.argv[-1].split('/commits/')[1].split('/')[0]\n"
            "data = json.load(open(os.environ['MOCK_CHECKS']))\n"
            "print(json.dumps([{'check_runs': data.get(sha, [])}]))\n"
        )
        path.chmod(0o700)
        state = directory / "checks.json"
        state.write_text(json.dumps(checks))
        return state

    def run_evidence(self, scope, checks):
        with tempfile.TemporaryDirectory(prefix="hongshu-evidence-") as tmp:
            root = pathlib.Path(tmp)
            tools = root / "bin"
            tools.mkdir()
            state = self.fake_gh(tools, checks)
            scope_file = root / "scope.json"
            scope_file.write_text(json.dumps({"required": scope}))
            env = dict(os.environ, PATH=str(tools) + ":" + os.environ["PATH"], MOCK_CHECKS=str(state))
            return run_script(ROOT / "scripts/release_evidence.py", "--scope-file", str(scope_file),
                              "--repository", "example/repo", env=env)

    def test_required_checks_must_be_completed_success(self):
        sha = "a" * 40
        good = self.run_evidence({"verify": sha}, {sha: [
            {"id": 1, "name": "verify", "status": "completed", "conclusion": "success"},
        ]})
        self.assertEqual(0, good.returncode, good.stderr)
        missing = self.run_evidence({"verify": sha}, {sha: []})
        self.assertNotEqual(0, missing.returncode)
        pending = self.run_evidence({"verify": sha}, {sha: [
            {"id": 1, "name": "verify", "status": "in_progress", "conclusion": None},
        ]})
        self.assertNotEqual(0, pending.returncode)

    def test_latest_check_run_wins(self):
        sha = "b" * 40
        result = self.run_evidence({"server": sha}, {sha: [
            {"id": 1, "name": "server", "status": "completed", "conclusion": "failure"},
            {"id": 2, "name": "server", "status": "completed", "conclusion": "success"},
        ]})
        self.assertEqual(0, result.returncode, result.stderr)

    def test_full_success_on_release_commit_is_stronger_evidence(self):
        head = "c" * 40
        prior = "d" * 40
        all_checks = [
            {"id": index, "name": name, "status": "completed", "conclusion": "success"}
            for index, name in enumerate(
                ["verify", "server", "web", "container image build",
                 "android (28)", "android (33)", "android (35)"], 1
            )
        ]
        failed_prior = [{"id": 1, "name": "android (28)", "status": "completed", "conclusion": "failure"}]
        result = self.run_evidence({"verify": head, "android": prior}, {head: all_checks, prior: failed_prior})
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("full successful CI", result.stdout)

        failed_head = [dict(item) for item in all_checks]
        failed_head[0]["conclusion"] = "failure"
        result = self.run_evidence({"verify": head, "android": prior}, {head: failed_head, prior: failed_prior})
        self.assertNotEqual(0, result.returncode)


class AndroidVerificationTests(unittest.TestCase):
    CERT = "edf9327e8c9819704c3f869ef6941b7c52d17b1f84bc10c59868e06dab1315f9"

    def load_module(self):
        spec = importlib.util.spec_from_file_location("android_verify", ROOT / "scripts/verify-android-release.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_version_code_formula(self):
        module = self.load_module()
        self.assertEqual(2000029, module.expected_version_code("0.2.0-alpha.29"))
        self.assertEqual(2003001, module.expected_version_code("0.2.0-beta.1"))
        self.assertEqual(2006001, module.expected_version_code("0.2.0-rc.1"))
        self.assertEqual(200009999, module.expected_version_code("2.0.0"))
        with self.assertRaises(ValueError):
            module.expected_version_code("0.100.0-alpha.1")

    def run_verify(self, cert=None, version="0.2.0-alpha.29"):
        with tempfile.TemporaryDirectory(prefix="hongshu-apk-") as tmp:
            root = pathlib.Path(tmp)
            tools = root / "bin"
            tools.mkdir()
            apksigner = tools / "apksigner"
            apksigner.write_text(
                "#!/usr/bin/env python3\n"
                f"print('Number of signers: 1')\n"
                f"print('Signer #1 certificate SHA-256 digest: {(cert or self.CERT)}')\n"
            )
            aapt = tools / "aapt"
            aapt.write_text(
                "#!/usr/bin/env python3\n"
                "print(\"package: name='io.hongshu.app' versionCode='2000029' versionName='0.2.0-alpha.29' platformBuildVersionName='15'\")\n"
            )
            for tool in (apksigner, aapt):
                tool.chmod(0o700)
            apk = root / "hongshu-android-v0.2.0-alpha.29.apk"
            apk.write_bytes(b"not-a-real-apk")
            env = dict(os.environ, PATH=str(tools) + ":" + os.environ["PATH"])
            return run_script(
                ROOT / "scripts/verify-android-release.py",
                "--apk", str(apk), "--version", version, "--cert", self.CERT,
                "--apksigner", str(apksigner), "--aapt", str(aapt), env=env,
            )

    def test_apk_identity_and_certificate_are_checked(self):
        self.assertEqual(0, self.run_verify().returncode)
        self.assertNotEqual(0, self.run_verify(cert="0" * 64).returncode)
        self.assertNotEqual(0, self.run_verify(version="0.2.0-alpha.30").returncode)

    def test_release_certificate_pin_is_public_sha256(self):
        value = (ROOT / "android/release-signing-cert.sha256").read_text().strip()
        self.assertEqual(self.CERT, value)
        self.assertRegex(value, r"^[0-9a-f]{64}$")


class InstrumentationScriptTests(unittest.TestCase):
    def test_script_requires_successful_nonempty_instrumentation(self):
        with tempfile.TemporaryDirectory(prefix="hongshu-adb-") as tmp:
            root = pathlib.Path(tmp)
            tools = root / "bin"
            tools.mkdir()
            adb = tools / "adb"
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import os, sys\n"
                "args = sys.argv[1:]\n"
                "if args[:1] == ['wait-for-device']:\n"
                "    raise SystemExit(0)\n"
                "if args[:1] == ['install']:\n"
                "    raise SystemExit(0)\n"
                "if args[:1] == ['shell'] and 'instrument' in args:\n"
                "    print(os.environ.get('MOCK_ADB_OUTPUT', 'OK (3 tests)'))\n"
                "    raise SystemExit(0)\n"
                "raise SystemExit(2)\n"
            )
            adb.chmod(0o700)
            apk_dir = root / "apks"
            apk_dir.mkdir()
            (apk_dir / "app-debug.apk").write_text("app")
            (apk_dir / "app-debug-androidTest.apk").write_text("test")
            env = dict(os.environ, PATH=str(tools) + ":" + os.environ["PATH"],
                       ANDROID_TEST_APK_DIR=str(apk_dir))
            script = ROOT / "scripts/android-instrument.sh"
            success = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
            self.assertEqual(0, success.returncode, success.stderr)
            failure_env = dict(env, MOCK_ADB_OUTPUT="FAILURES!!!\nTests run: 3, Failures: 1")
            failure = subprocess.run(["bash", str(script)], env=failure_env, capture_output=True, text=True)
            self.assertNotEqual(0, failure.returncode)
            zero_env = dict(env, MOCK_ADB_OUTPUT="OK (0 tests)")
            zero = subprocess.run(["bash", str(script)], env=zero_env, capture_output=True, text=True)
            self.assertNotEqual(0, zero.returncode)
            (apk_dir / "app-debug-androidTest.apk").unlink()
            missing = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
            self.assertNotEqual(0, missing.returncode)


class IOSVerificationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = ROOT / "ios/tools/project.py"
        spec = importlib.util.spec_from_file_location("ios_project", path)
        cls.ios = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.ios)

    def test_versions_match_android_order_and_reject_invalid_inputs(self):
        android = AndroidVerificationTests().load_module()
        current = (ROOT / "VERSION").read_text().strip()
        versions = ["0.2.0-alpha.30", "0.2.0-alpha.2999", "0.2.0-beta.1", "0.2.0-rc.1",
                    "0.2.0", "0.2.1-alpha.1", "1.0.0"]
        for version in [*versions, current]:
            parsed = self.ios.version_settings(version)
            code = int(parsed["CURRENT_PROJECT_VERSION"])
            self.assertEqual(android.expected_version_code(version), code)
            self.assertEqual(version, parsed["HONGSHU_VERSION"])
            self.assertEqual(version.split("-")[0], parsed["MARKETING_VERSION"])
        codes = [int(self.ios.version_settings(v)["CURRENT_PROJECT_VERSION"]) for v in versions]
        self.assertEqual(sorted(set(codes)), codes)
        self.assertEqual(codes[0], 2_000_030)
        for version in ("1.0.0-alpha.0", "1.0.0-rc.3000", "1.0.0-rev.2", "1.100.0",
                        "21.0.0", "0.1.0-rc.1\nEVIL = 1", "01.0.0", "1.2"):
            with self.subTest(version=version), self.assertRaises(ValueError):
                self.ios.version_settings(version)

    def test_ios_fixture_is_ready_before_tests_and_propagates_their_exit_status(self):
        probe = """
import http.client, json, pathlib, sys
configs = [pathlib.Path(sys.argv[1]) / name / 'Loopback.json'
           for name in ('HongshuTests', 'HongshuUITests')]
for path in configs:
    assert path.stat().st_mode & 0o777 == 0o600
    config = json.loads(path.read_text())
    connection = http.client.HTTPConnection('127.0.0.1', config['port'], timeout=5)
    connection.request('GET', '/healthz')
    assert json.loads(connection.getresponse().read()) == {'status': 'ok'}
    connection.close()
action = sys.argv[-1]
if action != 'build-for-testing':
    assert action == 'test-without-building'
    selectors = [arg for arg in sys.argv[4:] if arg.startswith('-only-testing:')]
    assert len(selectors) == 1
    action = selectors[0].split(':')[1]
record = pathlib.Path(sys.argv[1]) / 'steps'
with record.open('a') as log:
    print(action, file=log)
sys.exit(int(sys.argv[2]) if action == sys.argv[3] else 0)
"""
        with tempfile.TemporaryDirectory(prefix="hongshu-ios-fixture-") as tmp:
            root = pathlib.Path(tmp)
            for name in ("HongshuTests", "HongshuUITests"):
                (root / name).mkdir()
            steps = ["build-for-testing", "HongshuTests", "HongshuUITests"]
            for status, fail_at in ((65, steps[0]), (66, steps[1]), (67, steps[2]), (0, "")):
                record = root / "steps"
                record.write_text("")
                result = subprocess.run([sys.executable, ROOT / "ios/tools/fixture.py",
                                         root, root / "sim", sys.executable, "-c", probe,
                                         root, str(status), fail_at], capture_output=True, text=True, timeout=30)
                self.assertEqual(status, result.returncode, result.stderr)
                expected = steps[:steps.index(fail_at) + 1] if fail_at else steps
                self.assertEqual(expected, record.read_text().splitlines())
                self.assertFalse(list(root.rglob("Loopback.json")))

    def test_prepare_keeps_tests_and_ats_out_of_device_build(self):
        with tempfile.TemporaryDirectory(prefix="hongshu-ios-project-") as tmp:
            work = pathlib.Path(tmp)
            self.ios.prepare(work, "0.2.0-alpha.30")
            project = work / "ios"
            self.assertIn("CURRENT_PROJECT_VERSION = 2000030", (project / "Version.xcconfig").read_text())
            self.assertFalse(list(project.rglob("Loopback.json")))
            settings = (project / "Project.xcconfig").read_text()
            for setting in ("SWIFT_VERSION = 6.0", "SWIFT_STRICT_CONCURRENCY = complete",
                            "TARGETED_DEVICE_FAMILY = 1,2", "IPHONEOS_DEPLOYMENT_TARGET = 17.0"):
                self.assertIn(setting, settings)
            build = (project / "Hongshu.xcodeproj/project.pbxproj").read_text()
            self.assertNotIn("CODE_SIGN_ENTITLEMENTS", build + settings)
            self.assertEqual(1, build.count("Simulator.plist"))
            self.assertIn('"INFOPLIST_FILE[sdk=iphonesimulator*]" = Simulator.plist', build)
            scheme = ET.parse(project / "Hongshu.xcodeproj/xcshareddata/xcschemes/Hongshu.xcscheme")
            tests = scheme.findall(".//TestableReference[@skipped='NO']/BuildableReference")
            self.assertEqual({"HongshuTests", "HongshuUITests"}, {v.get("BlueprintName") for v in tests})
            for ref in scheme.findall(".//BuildableReference"):
                self.assertIn(ref.get("BlueprintIdentifier") + " = {", build)
            release = plistlib.loads((project / "App.plist").read_bytes())
            simulator = plistlib.loads((project / "Simulator.plist").read_bytes())
            self.assertNotIn("NSAppTransportSecurity", release)
            ats = simulator.pop("NSAppTransportSecurity")
            self.assertEqual({"NSExceptionDomains": {"127.0.0.1": {"NSExceptionAllowsInsecureHTTPLoads": True}}}, ats)
            self.assertEqual(release, simulator)
            self.assertTrue(release["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"])
            self.assertEqual(["fetch"], release["UIBackgroundModes"])
            self.assertEqual(["$(PRODUCT_BUNDLE_IDENTIFIER).refresh"], release["BGTaskSchedulerPermittedIdentifiers"])
            self.assertNotIn("UIDesignRequiresCompatibility", release)
            self.assertNotIn("UIRequiresFullScreen", release)
            self.assertIn("ios", (ROOT / ".dockerignore").read_text().splitlines())

    def test_device_archive_rejects_simulator_policy_and_test_data(self):
        version = "0.2.0-alpha.30"
        with tempfile.TemporaryDirectory(prefix="hongshu-ios-archive-") as tmp:
            app = pathlib.Path(tmp) / "Hongshu.app"
            app.mkdir()
            for locale in ("en", "zh-Hans"):
                (app / f"{locale}.lproj").mkdir()
                (app / f"{locale}.lproj/InfoPlist.strings").touch()
            (app / "PrivacyInfo.xcprivacy").write_bytes((ROOT / "ios/Hongshu/PrivacyInfo.xcprivacy").read_bytes())
            (app / "Assets.car").touch()
            binary = app / "Hongshu"
            binary.write_bytes(b"synthetic executable")
            binary.chmod(0o700)
            info = plistlib.loads((ROOT / "ios/App.plist").read_bytes())
            info.update(HongshuVersion=version, CFBundleVersion="2000030", CFBundleShortVersionString="0.2.0",
                        CFBundleIdentifier="com.igng.hongshu.ios", CFBundlePackageType="APPL",
                        CFBundleExecutable="Hongshu", CFBundleIcons={"CFBundlePrimaryIcon": {}},
                        DTSDKName="iphoneos27.1", DTPlatformName="iphoneos", CFBundleSupportedPlatforms=["iPhoneOS"],
                        UIDeviceFamily=[1, 2], MinimumOSVersion="17.0",
                        BGTaskSchedulerPermittedIdentifiers=["com.igng.hongshu.ios.refresh"])
            plist = app / "Info.plist"
            plist.write_bytes(plistlib.dumps(info))
            with mock.patch.object(subprocess, "check_output", side_effect=["arm64", "  platform IOS\n"]):
                self.ios.verify_app(app, version)
            with mock.patch.object(subprocess, "check_output", side_effect=["arm64", "  platform IOSSIMULATOR\n"]):
                with self.assertRaises(ValueError):
                    self.ios.verify_app(app, version)
            for change in ({"UIDeviceFamily": [1]}, {"DTSDKName": "iphoneos26.4"},
                           {"NSAppTransportSecurity": {}}, {"CFBundleVersion": "1"},
                           {"UIBackgroundModes": ["fetch", "remote-notification"]}):
                with self.subTest(change=change), self.assertRaises(ValueError):
                    plist.write_bytes(plistlib.dumps({**info, **change}))
                    self.ios.verify_app(app, version)
            plist.write_bytes(plistlib.dumps(info))
            for name in ("Loopback.json", "Widget.appex", "embedded.mobileprovision"):
                (app / name).touch()
                with self.subTest(name=name), self.assertRaises(ValueError):
                    self.ios.verify_app(app, version)
                (app / name).unlink()
            binary.write_bytes(b"HONGSHU_UI_PASSWORD")
            with self.assertRaises(ValueError):
                self.ios.verify_app(app, version)

    def test_both_families_must_be_available_on_27(self):
        def entry(name, ok=True):
            return {"name": name, "deviceTypeIdentifier": name, "isAvailable": ok}

        def runtime(version):
            return "com.apple.CoreSimulator.SimRuntime.iOS-" + version

        devices = {
            runtime("26-9"): [entry("iPhone 17"), entry("iPad Pro")],
            runtime("27-0"): [entry("iPhone 17"), entry("iPad Pro", False)],
            runtime("27-2"): [entry("iPhone 18"), entry("iPad Air")],
        }
        with self.assertRaises(ValueError):
            self.ios.simulator_pair(devices, "27.1")
        self.assertEqual((runtime("27-2"), "iPhone 18", "iPad Air"),
                         self.ios.simulator_pair(devices, "27.2"))

    def test_selected_ios_failure_or_skip_blocks_verify(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertIn("needs: [linux-route, scope, ios]\n    if: always()", ci)
        self.assertIn("if: needs.scope.outputs.ios == 'true'", ci)
        self.assertIn("pve1-macos26", ci)
        self.assertIn("name: hongshu-ios-unsigned", ci)
        self.assertNotIn("hongshu-ios-unsigned", (ROOT / ".github/workflows/release.yml").read_text())
        check = ci.split("- name: Require the iOS result when selected", 1)[1].split("run: |", 1)[1].split("\n\n", 1)[0]
        for scope, selected, result, allowed in (
            ("success", "true", "success", True), ("success", "false", "skipped", True),
            ("success", "true", "skipped", False), ("success", "true", "failure", False),
            ("success", "true", "cancelled", False), ("failure", "false", "skipped", False),
            ("success", "", "skipped", False),
        ):
            with self.subTest(scope=scope, selected=selected, result=result):
                status = subprocess.run(["bash", "-euc", check], capture_output=True,
                                        env=dict(os.environ, SCOPE_RESULT=scope,
                                                 IOS_SELECTED=selected, IOS_RESULT=result))
                self.assertEqual(allowed, status.returncode == 0, status.stderr)


class WorkflowContractTests(unittest.TestCase):
    def test_parallel_release_and_website_boundaries(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        release = (ROOT / ".github/workflows/release.yml").read_text()
        website = (ROOT / ".github/workflows/website.yml").read_text()
        feed = (ROOT / ".github/workflows/update-feed.yml").read_text()
        self.assertIn("android-build:", ci)
        self.assertIn("android-test-apks", ci)
        self.assertIn("android-instrument.sh", ci)
        self.assertNotIn("connectedDebugAndroidTest", ci)
        self.assertIn("if: needs.scope.outputs.android == 'true'", ci)
        for job in ("server-web:", "android:", "ios:", "image:", "publish:"):
            self.assertIn(job, release)
        self.assertIn("needs: [linux-route, prepare, server-web, android, ios, image]", release)
        self.assertIn("TRIVY_PLATFORM: linux/amd64", release)
        self.assertIn("TRIVY_PLATFORM: linux/arm64", release)
        self.assertIn("verify-android-release.py", release)
        self.assertIn("release-signing-cert.sha256", release)
        self.assertIn("Verify repository contract and whitespace", release)
        self.assertIn("RELEASE_IMAGE_DIGEST", (ROOT / "scripts/publish-release.sh").read_text())
        self.assertNotIn("docker buildx build --load", release)
        self.assertNotIn("Trigger website deploy", release)
        self.assertNotIn("release-published", release)
        self.assertIn("workflow_run:", website)
        resolve = website.split("- name: Resolve deployment source", 1)[1]
        resolve = resolve.split("- name: Check out deployment source", 1)[0]
        self.assertIn("working-directory: .", resolve)
        self.assertIn("run-id: ${{ github.event.workflow_run.id }}", website)
        self.assertIn("DEPLOY_TAG", website)
        self.assertNotIn("repository_dispatch", website)
        self.assertNotIn("Website", feed)


if __name__ == "__main__":
    unittest.main()

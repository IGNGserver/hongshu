import importlib.util
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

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
            {"full": False, "server": False, "web": False, "container": False, "android": False},
        )
        self.assertEqual(
            change_scope.plan_for_files(["server/main.go"]),
            {"full": False, "server": True, "web": False, "container": True, "android": False},
        )
        self.assertEqual(
            change_scope.plan_for_files(["web/app.js"]),
            {"full": False, "server": True, "web": True, "container": True, "android": False},
        )
        self.assertEqual(
            change_scope.plan_for_files(["android/app/MainActivity.kt"]),
            {"full": False, "server": False, "web": False, "container": False, "android": True},
        )
        for path in ("protocol/error-codes.v1.json", "db/migrations/001.sql", "scripts/x.py", ".github/workflows/ci.yml", "unknown.txt"):
            with self.subTest(path=path):
                self.assertTrue(change_scope.plan_for_files([path])["full"])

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
            self.assertEqual({key: "false" for key in ("full", "server", "web", "container", "android")}, values)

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
            apk = root / "Hongshu-Android-0.2.0-alpha.29.apk"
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
        for job in ("server-web:", "android:", "image:", "publish:"):
            self.assertIn(job, release)
        self.assertIn("needs: [prepare, server-web, android, image]", release)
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

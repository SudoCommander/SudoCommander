"""Exercise the real release scripts with failed external steps, without signing
credentials, disk images, Xcode builds or network access. All effects are confined
to a fresh temporary directory; BASH_ENV replaces only external tool execution.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
TEST_ID = "A" * 40


class ReleaseScriptTests(unittest.TestCase):
    def run_script(self, script, fail_step="", public=False, env_overrides=None):
        with tempfile.TemporaryDirectory(prefix="release-script-test-") as directory:
            workspace = Path(directory)
            (workspace / ".git").mkdir()
            shutil.copy2(ROOT / script, workspace / script)
            (workspace / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/signing.sh", workspace / "scripts/signing.sh")
            app = workspace / "dist/SudoCommander.app/Contents/MacOS"
            app.mkdir(parents=True)
            (app / "SudoCommander").touch()
            archive = workspace / "dist/private-tests/keep.txt"
            archive.parent.mkdir()
            archive.write_text("keep")
            log = workspace / "commands.log"
            log.touch()
            environment = dict(os.environ)
            environment.update(
                BASH_ENV=str(ROOT / "scripts/tests/release_tool_stubs.sh"),
                TEST_COMMAND_LOG=str(log),
                FAIL_STEP=fail_step,
                TEST_SIGNING_ID="",
                PUBLIC_RELEASE="1" if public else "0",
                DEVELOPER_ID_APPLICATION="test-only-identity" if public else "",
                NOTARY_KEYCHAIN_PROFILE="test-only-profile" if public else "",
            )
            environment.update(env_overrides or {})
            result = subprocess.run(
                ["/bin/bash", str(workspace / script)], cwd=workspace,
                env=environment, capture_output=True, text=True, timeout=10,
            )
            name = "build_status.txt" if script == "build_release_app.sh" else "dmg_status.txt"
            status_path = workspace / "dist" / name
            status = status_path.read_text().strip() if status_path.exists() else ""
            if (env_overrides or {}).get("TEST_SIGNING_ID"):
                self.assertTrue(archive.exists(), "A test build discarded earlier private builds")
            return result, status, log.read_text()

    def assert_failed(self, script, step, public=False):
        result, status, commands = self.run_script(script, step, public)
        self.assertNotEqual(result.returncode, 0, f"{script} accepted failed {step}: {commands}")
        self.assertTrue(status.startswith("FAILED:"), status)
        return commands

    def test_app_copy_failure_stops_before_signing(self):
        commands = self.assert_failed("build_release_app.sh", "copy")
        self.assertNotIn("--sign", commands)

    def test_dmg_copy_failure_stops_before_image_creation(self):
        commands = self.assert_failed("build_dmg.sh", "copy")
        self.assertNotIn("hdiutil create", commands)

    def test_dmg_applications_link_failure_stops_before_image_creation(self):
        commands = self.assert_failed("build_dmg.sh", "link")
        self.assertNotIn("hdiutil create", commands)

    def test_dmg_invalid_staged_signature_stops_before_image_creation(self):
        commands = self.assert_failed("build_dmg.sh", "verify")
        self.assertNotIn("hdiutil create", commands)

    def test_staple_failure_cannot_be_overridden_by_online_gatekeeper_success(self):
        commands = self.assert_failed("build_dmg.sh", "staple", public=True)
        self.assertNotIn("spctl", commands)

    def test_staple_validation_failure_is_fatal(self):
        commands = self.assert_failed("build_dmg.sh", "validate:SudoCommander.dmg", public=True)
        self.assertNotIn("spctl", commands)

    def test_public_dmg_refuses_an_app_without_its_own_ticket(self):
        commands = self.assert_failed("build_dmg.sh", "validate:SudoCommander.app", public=True)
        self.assertNotIn("hdiutil create", commands)
        self.assertNotIn("notarytool", commands)

    def test_public_app_is_notarized_and_stapled_after_signing(self):
        result, status, commands = self.run_script("build_release_app.sh", public=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(status, "OK")
        steps = ["--sign test-only-identity", "ditto -c -k --keepParent",
                 "xcrun notarytool submit", "xcrun stapler staple",
                 "xcrun stapler validate", "spctl --assess --type execute"]
        positions = [commands.find(step) for step in steps]
        self.assertNotIn(-1, positions, commands)
        self.assertEqual(positions, sorted(positions), commands)

    def test_debug_map_is_stripped_before_signing(self):
        for public in (False, True):
            with self.subTest(public=public):
                result, status, commands = self.run_script("build_release_app.sh", public=public)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(status, "OK")
                strip, sign = commands.find("strip -S "), commands.find("--sign")
                self.assertNotEqual(strip, -1, commands)
                self.assertLess(strip, sign, commands)

    def test_app_with_a_build_machine_path_is_refused_before_notarization(self):
        for public in (False, True):
            with self.subTest(public=public):
                result, status, commands = self.run_script(
                    "build_release_app.sh", "localpath", public=public)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(status, "FAILED:local-path-in-app")
                self.assertNotIn("notarytool", commands)

    def test_public_app_requires_its_dsym(self):
        result, status, commands = self.run_script("build_release_app.sh", "nodsym", public=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(status, "FAILED:dsym-missing")
        self.assertNotIn("--sign", commands)

    def test_private_app_builds_without_a_dsym(self):
        result, status, _ = self.run_script("build_release_app.sh", "nodsym")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(status, "OK")

    def test_public_app_requires_a_notary_profile_before_signing(self):
        result, status, commands = self.run_script(
            "build_release_app.sh", public=True,
            env_overrides={"NOTARY_KEYCHAIN_PROFILE": ""})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(status, "FAILED:notary-profile-missing")
        self.assertNotIn("--sign", commands)
        self.assertNotIn("notarytool", commands)

    def test_rejected_app_notarization_with_zero_exit_is_fatal(self):
        commands = self.assert_failed("build_release_app.sh", "rejected", public=True)
        self.assertNotIn("xcrun stapler", commands)

    def test_app_staple_failure_is_fatal(self):
        commands = self.assert_failed("build_release_app.sh", "staple", public=True)
        self.assertNotIn("spctl", commands)

    def test_private_app_build_skips_notarization(self):
        result, status, commands = self.run_script("build_release_app.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(status, "OK")
        self.assertNotIn("notarytool", commands)
        self.assertNotIn("stapler", commands)

    def test_rejected_notarization_with_zero_exit_is_fatal(self):
        commands = self.assert_failed("build_dmg.sh", "rejected", public=True)
        after_submission = commands.split("xcrun notarytool submit", 1)[1]
        self.assertNotIn("xcrun stapler", after_submission)

    def test_private_builds_report_success_when_all_steps_succeed(self):
        for script in ("build_release_app.sh", "build_dmg.sh"):
            with self.subTest(script=script):
                result, status, _ = self.run_script(script)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(status, "OK")

    def test_test_build_uses_local_developer_id_for_app_and_image(self):
        for script in ("build_release_app.sh", "build_dmg.sh"):
            with self.subTest(script=script):
                result, status, commands = self.run_script(script, env_overrides={"TEST_SIGNING_ID": TEST_ID})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(status, "OK")
                self.assertIn("--sign " + TEST_ID, commands)
                self.assertIn("--timestamp", commands)
                self.assertIn("certificate leaf", commands.split("--sign " + TEST_ID)[1])
                for step in ("notarytool", "stapler", "spctl"):
                    self.assertNotIn(step, commands)

    def test_pinned_identity_is_required_and_cannot_downgrade(self):
        for script in ("build_release_app.sh", "build_dmg.sh"):
            for step in ("git-error", "missing-identity", "sign", "verify", "requirement", "invalid-pin"):
                with self.subTest(script=script, step=step):
                    pin = "-" if step == "invalid-pin" else TEST_ID
                    result, status, commands = self.run_script(script, step, env_overrides={"TEST_SIGNING_ID": pin})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertTrue(status.startswith("FAILED:"), status)
                    self.assertNotIn("--sign -", commands)
                    self.assertNotIn("notarytool", commands)

    def test_private_pin_does_not_authorize_public_distribution(self):
        for script in ("build_release_app.sh", "build_dmg.sh"):
            result, status, commands = self.run_script(script, public=True, env_overrides={
                "TEST_SIGNING_ID": TEST_ID, "DEVELOPER_ID_APPLICATION": ""})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(status, "FAILED:developer-id-missing")
            self.assertNotIn("--sign", commands)
            self.assertNotIn("notarytool", commands)

    def test_unconfigured_private_build_stays_local(self):
        result, status, commands = self.run_script("build_release_app.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--sign -", commands)
        self.assertNotIn("find-identity", commands)
        self.assertEqual(status, "OK")

    def test_public_packaging_requires_every_successful_verification(self):
        result, status, commands = self.run_script("build_dmg.sh", public=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(status, "OK")
        self.assertIn("xcrun stapler staple", commands)
        self.assertIn("xcrun stapler validate", commands)
        self.assertIn("spctl", commands)

    def test_app_signing_includes_finder_automation_entitlements(self):
        for public in (False, True):
            with self.subTest(public=public):
                result, status, commands = self.run_script("build_release_app.sh", public=public)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(status, "OK")
                self.assertIn("--entitlements ", commands)
                self.assertIn("/SudoCommander/SudoCommander.entitlements", commands)


if __name__ == "__main__":
    unittest.main()

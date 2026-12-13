"""Safe contract tests for the administrator-installed macOS package builder."""

import hashlib
import importlib.util
import pathlib
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest import mock


REPOSITORY = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPOSITORY / "scripts" / "build_macos_pkg.py"
SPEC = importlib.util.spec_from_file_location("build_macos_pkg", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
PKG = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PKG)

TEST_TEAM = "A1B2C3D4E5"


class MacOSPackageContractsTest(unittest.TestCase):
    def test_payload_permission_normalization_makes_bundle_content_readable(self):
        with tempfile.TemporaryDirectory(prefix="marten-pkg-permissions-test-") as temp_dir:
            payload = pathlib.Path(temp_dir) / "payload"
            contents = payload / "Applications" / "Marten.app" / "Contents"
            resources = contents / "Resources"
            executable = contents / "MacOS" / "MartenTunHelper"
            info_plist = contents / "Info.plist"
            data_file = resources / "configuration.json"
            resources.mkdir(parents=True)
            executable.parent.mkdir()
            info_plist.write_bytes(b"fixture plist")
            executable.write_bytes(b"fixture executable")
            data_file.write_bytes(b"fixture data")

            resources.chmod(0o700)
            info_plist.chmod(0o600)
            executable.chmod(0o700)
            data_file.chmod(0o600)

            PKG.normalize_payload_permissions(payload)

            expected_modes = {
                resources: 0o755,
                info_plist: 0o644,
                executable: 0o755,
                data_file: 0o644,
            }
            for path, expected in expected_modes.items():
                with self.subTest(path=path.relative_to(payload)):
                    self.assertEqual(stat.S_IMODE(path.stat().st_mode), expected)

    def test_launch_daemon_isolated_helper_contract(self):
        expected_helper_dir = "/Library/PrivilegedHelperTools/app.marten.client.vpn-helper"
        expected_label = "app.marten.client.vpn-helper"
        daemon = PKG.daemon_plist()

        self.assertEqual(PKG.HELPER_DIR, expected_helper_dir)
        self.assertEqual(daemon["Label"], expected_label)
        self.assertEqual(daemon["MachServices"], {expected_label: True})
        self.assertEqual(daemon["AssociatedBundleIdentifiers"], ["app.marten.client"])
        self.assertEqual(daemon["UserName"], "root")
        self.assertEqual(
            daemon["ProgramArguments"],
            [f"{expected_helper_dir}/Contents/MacOS/MartenTunHelper"],
            "the daemon must launch only its dedicated helper with no arbitrary arguments",
        )
        executable = daemon["ProgramArguments"][0]
        self.assertNotIn("Marten.app", executable)
        self.assertNotIn("marten-core", executable)
        self.assertNotIn("/Applications/", executable)

    def test_install_scripts_require_root_system_volume_and_harden_paths(self):
        guard = '[[ "$(/usr/bin/id -u)" == 0 && "${3:-}" == / ]] ||'
        safety_contracts = (
            '[[ ! -L "$path" ]] || fail',
            'stat -f %u "$path"',
            'stat -f %Lp "$path"',
            '(( (8#$mode & 8#022) == 0 )) || fail',
            'ls -lde "$path"',
            'Unexpected ACL',
        )

        for name, script in (("preinstall", PKG.preinstall()), ("postinstall", PKG.postinstall({}, TEST_TEAM))):
            with self.subTest(script=name):
                self.assertTrue(script.startswith("#!/bin/bash\nset -euo pipefail"))
                self.assertIn(guard, script)
                for contract in safety_contracts:
                    self.assertIn(contract, script)
                for protected_path in (
                    "/Library",
                    "/Library/PrivilegedHelperTools",
                    "/Library/LaunchDaemons",
                ):
                    self.assertIn(f"protected {protected_path}", script)

    def test_preinstall_migrates_only_the_two_marten_jobs(self):
        script = PKG.preinstall()
        match = re.search(r"for service in ([^;]+); do", script)
        self.assertIsNotNone(match, "preinstall must use a bounded service-name list")
        self.assertEqual(
            match.group(1).split(),
            ["app.marten.client.tun-helper", "app.marten.client.vpn-helper"],
        )
        self.assertIn('/bin/launchctl print "system/$service"', script)
        self.assertIn('/bin/launchctl bootout "system/$service"', script)
        self.assertNotIn("launchctl bootout system", script)
        self.assertNotIn("launchctl disable", script)
        self.assertNotIn("killall", script)

    def test_installer_scripts_leave_user_data_and_other_vpns_alone(self):
        scripts = PKG.preinstall() + "\n" + PKG.postinstall({}, TEST_TEAM)
        executable_lines = [
            line.strip()
            for line in scripts.splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        ]

        forbidden_commands = re.compile(r"(?:^|/)(?:rm|mv|defaults|security|networksetup|scutil)\b")
        self.assertFalse(
            [line for line in executable_lines if forbidden_commands.search(line)],
            "installer scripts must not edit user profiles, Keychain, or VPN settings",
        )
        launchctl_lines = [line for line in executable_lines if "launchctl" in line]
        self.assertTrue(launchctl_lines)
        for line in launchctl_lines:
            self.assertNotIn("*", line)
            self.assertNotIn("app.other", line)
        self.assertIn("User profiles, preferences, Keychain and other VPNs are deliberately untouched.", scripts)

    def test_installed_helper_probe_is_pinned_status_only_and_bounded(self):
        probe = (REPOSITORY / "macos" / "Tests" / "MartenInstalledHelperProbe.swift").read_text()
        self.assertIn("machServiceName: martenTunService", probe)
        self.assertIn(
            "guard let martenHelperRequirement = martenHelperRequirement else {",
            probe,
            "the probe must fail closed when it cannot derive its own signing team",
        )
        self.assertLess(
            probe.index("guard let martenHelperRequirement = martenHelperRequirement else {"),
            probe.index("let connection = NSXPCConnection("),
            "the probe must derive its code-signing requirement before connecting",
        )
        self.assertIn('print("helper_status=unavailable")', probe)
        self.assertIn("Darwin.exit(1)", probe)
        self.assertIn("connection.setCodeSigningRequirement(martenHelperRequirement)", probe)
        self.assertEqual(len(re.findall(r"\bhelper\.status\s*\{", probe)), 1)
        self.assertIn("signal.wait(timeout: .now() + 4)", probe)
        self.assertIn("installed.protocolVersion == martenTunProtocolVersion", probe)
        self.assertIn("installed.build == expectedBuild", probe)
        for forbidden in (
            "openTun",
            "closeTun",
            "reclaimOrphanedTun",
            "MartenRouteProof",
            "URLSession",
            "NWConnection",
        ):
            self.assertNotIn(forbidden, probe)

    def test_build_stages_pinned_helper_payload_and_checks_hashes_before_helper_execution(self):
        with tempfile.TemporaryDirectory(prefix="marten-pkg-test-") as temp_dir:
            root = pathlib.Path(temp_dir)
            app = root / "Marten.app"
            contents = app / "Contents"
            executable = contents / "MacOS" / "MartenTunHelper"
            library = contents / "Frameworks" / "marten-tun-helper.dylib"
            executable.parent.mkdir(parents=True)
            library.parent.mkdir(parents=True)
            executable.write_bytes(b"fixture signed helper executable")
            library.write_bytes(b"fixture signed helper library")
            (contents / "Info.plist").write_bytes(
                plistlib.dumps(
                    {
                        "CFBundleIdentifier": "app.marten.client",
                        "CFBundleVersion": "925",
                        "CFBundleShortVersionString": "0.9.3",
                    }
                )
            )
            output = root / "dist" / "Marten.pkg"
            captured = {}
            commands = []

            def fake_run(command, check=False, **_kwargs):
                command = [str(part) for part in command]
                commands.append(command)
                if command[0] in ("codesign", "/usr/bin/codesign") and "-dv" in command:
                    team_output = f"Executable={app}/Contents/MacOS/Marten\nTeamIdentifier={TEST_TEAM}\n"
                    return subprocess.CompletedProcess(command, 0, stdout=team_output, stderr=team_output)
                if command[0] == "cp":
                    shutil.copytree(command[2], command[3], symlinks=True, copy_function=shutil.copy2)
                elif command[0] == "pkgbuild":
                    payload = pathlib.Path(command[command.index("--root") + 1])
                    scripts_dir = pathlib.Path(command[command.index("--scripts") + 1])
                    helper = payload / PKG.HELPER_DIR.lstrip("/")
                    daemon_path = payload / "Library" / "LaunchDaemons" / f"{PKG.SERVICE}.plist"
                    helper_executable = helper / "Contents" / "MacOS" / "MartenTunHelper"
                    helper_library = helper / "Contents" / "Frameworks" / "marten-tun-helper.dylib"
                    daemon_bytes = daemon_path.read_bytes()
                    captured.update(
                        payload=payload,
                        helper=helper,
                        helper_executable_bytes=helper_executable.read_bytes(),
                        helper_library_bytes=helper_library.read_bytes(),
                        helper_info_present=(helper / "Contents" / "Info.plist").exists(),
                        daemon_bytes=daemon_bytes,
                        daemon_path=daemon_path,
                        daemon=plistlib.loads(daemon_bytes),
                        preinstall=(scripts_dir / "preinstall").read_text(),
                        postinstall=(scripts_dir / "postinstall").read_text(),
                        components=plistlib.loads((payload.parent / "components.plist").read_bytes()),
                    )
                elif command[0] == "productbuild":
                    distribution = pathlib.Path(command[command.index("--distribution") + 1])
                    captured["distribution"] = distribution.read_text()
                    pathlib.Path(command[-1]).write_bytes(b"fake package output")
                return subprocess.CompletedProcess(command, 0)

            with mock.patch.object(PKG.subprocess, "run", side_effect=fake_run):
                result = PKG.build(app, output)

            self.assertEqual(result, output.absolute())
            self.assertEqual(output.read_bytes(), b"fake package output")
            expected_helper = pathlib.Path("Library") / "PrivilegedHelperTools" / "app.marten.client.vpn-helper"
            self.assertEqual(captured["helper"].relative_to(captured["payload"]), expected_helper)
            self.assertEqual(captured["helper_executable_bytes"], b"fixture signed helper executable")
            self.assertEqual(captured["helper_library_bytes"], b"fixture signed helper library")
            self.assertFalse(captured["helper_info_present"])
            self.assertEqual(captured["daemon"]["Label"], PKG.SERVICE)
            self.assertEqual(
                captured["components"][0]["RootRelativeBundlePath"],
                "Applications/Marten.app",
            )

            postinstall = captured["postinstall"]
            payload_paths = (
                f"{PKG.HELPER_DIR}/Contents/MacOS/MartenTunHelper",
                f"{PKG.HELPER_DIR}/Contents/Frameworks/marten-tun-helper.dylib",
                f"/Library/LaunchDaemons/{PKG.SERVICE}.plist",
            )
            staged_files = {
                payload_paths[0]: captured["helper_executable_bytes"],
                payload_paths[1]: captured["helper_library_bytes"],
                payload_paths[2]: captured["daemon_bytes"],
            }
            for installed_path, staged_file in staged_files.items():
                digest = hashlib.sha256(staged_file).hexdigest()
                expected_check = (
                    f'''[[ "$(/usr/bin/shasum -a 256 '{installed_path}' | /usr/bin/cut -d ' ' -f 1)" == '{digest}' ]] '''
                    '|| fail "Helper payload mismatch."'
                )
                self.assertIn(expected_check, postinstall)

            helper_run = postinstall.index(f"'{PKG.HELPER_DIR}/Contents/MacOS/MartenTunHelper' --installation-check")
            hash_check_positions = [postinstall.index(f"shasum -a 256 '{path}'") for path in payload_paths]
            self.assertTrue(all(position < helper_run for position in hash_check_positions))
            self.assertLess(postinstall.index("codesign --verify --strict"), helper_run)
            signing_team_command = next(command for command in commands if "-dv" in command)
            self.assertEqual(signing_team_command[:3], ["/usr/bin/codesign", "-dv", "--verbose=4"])
            app_verification = next(command for command in commands if "--deep" in command)
            self.assertLess(commands.index(signing_team_command), commands.index(app_verification))
            app_requirement = app_verification[app_verification.index("-R") + 1]
            self.assertTrue(app_requirement.startswith("=anchor apple generic and identifier \"app.marten.client\""))
            self.assertIn(f'certificate leaf[subject.OU] = "{TEST_TEAM}"', app_requirement)
            self.assertIn(
                f"codesign --verify --strict -R '=anchor apple generic and identifier \"app.marten.client.tun-helper\"",
                postinstall,
            )
            self.assertEqual(
                postinstall.count(f'certificate leaf[subject.OU] = "{TEST_TEAM}"'),
                2,
                "the executable and library must both be pinned to the inferred app team",
            )
            self.assertLess(helper_run, postinstall.index(f"/bin/launchctl bootstrap system /Library/LaunchDaemons/{PKG.SERVICE}.plist"))
            self.assertNotIn("Marten.app/Contents/MacOS", postinstall)

            self.assertIn('<must-close><app id="app.marten.client"/></must-close>', captured["distribution"])
            self.assertNotIn("https://", captured["distribution"])
            self.assertIn("--deep", app_verification)
            copy_command = next(command for command in commands if command[0] == "cp")
            self.assertIn("-cR", copy_command)
            chmod_calls = [command for command in commands if command[0] == "chmod"]
            self.assertEqual(len(chmod_calls), 2)
            self.assertEqual(chmod_calls[0][1:], ["-RN", str(captured["payload"])])
            self.assertEqual(chmod_calls[1][1:], ["-R", "a+rX,go-w", str(captured["payload"])])

    def test_build_rejects_non_marten_app_before_running_commands(self):
        with tempfile.TemporaryDirectory(prefix="marten-pkg-test-") as temp_dir:
            root = pathlib.Path(temp_dir)
            wrong_app = root / "Other.app"
            wrong_app.mkdir()
            with mock.patch.object(PKG.subprocess, "run") as run:
                with self.assertRaisesRegex(ValueError, "Expected a signed Marten.app"):
                    PKG.build(wrong_app, root / "Marten.pkg")
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()

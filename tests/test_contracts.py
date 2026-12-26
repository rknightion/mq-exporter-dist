import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "build"))
import build


class Contracts(unittest.TestCase):
    def test_linux_build_image_matches_recorded_input(self):
        dockerfile = (ROOT / "build/linux.Dockerfile").read_text()
        image = next(
            line.split()[1] for line in dockerfile.splitlines() if line.startswith("FROM ")
        )
        inputs = json.loads((ROOT / "build/inputs.json").read_text())
        self.assertEqual(image, inputs["linux_image"], "linux_image must match linux.Dockerfile")

    def test_linux_rpm_pins_match_recorded_inputs(self):
        dockerfile = (ROOT / "build/linux.Dockerfile").read_text()
        inputs = json.loads((ROOT / "build/inputs.json").read_text())
        for package, key in (
            ("gcc", "linux_gcc"),
            ("binutils", "linux_binutils"),
            ("glibc-devel", "linux_glibc_devel"),
        ):
            pin = f"{package}-{inputs[key]}"
            self.assertIn(pin, dockerfile, f"{key} must match linux.Dockerfile")

    def test_download_uses_bounded_retries_and_keeps_tls_verification(self):
        data = b"synthetic input"
        sha = hashlib.sha256(data).hexdigest()
        url = "https://example.com/input.zip"

        def fake_curl(args, **kwargs):
            Path(args[args.index("-o") + 1]).write_bytes(data)

        with tempfile.TemporaryDirectory() as tmp:
            for platform in ("posix", "nt"):
                with self.subTest(platform=platform):
                    target = Path(tmp) / f"{platform}.zip"
                    with (
                        patch.object(build, "os", SimpleNamespace(name=platform, environ={})),
                        patch.object(build.subprocess, "run", side_effect=fake_curl) as curl,
                    ):
                        build.download(url, target, sha)
                    curl.assert_called_once()
                    call = curl.call_args
                    assert call is not None
                    args = call.args[0]
                    self.assertEqual(args[0], "curl")
                    for flag in ("--connect-timeout", "--retry", "--retry-delay"):
                        self.assertIn(flag, args)
                        self.assertGreater(int(args[args.index(flag) + 1]), 0)
                    self.assertIn("--retry-all-errors", args)
                    self.assertEqual("--ssl-revoke-best-effort" in args, platform == "nt")
                    self.assertNotIn("--insecure", args)
                    self.assertNotIn("--ssl-no-revoke", args)
                    self.assertEqual(args[-3:], ["-o", str(target), url])
                    self.assertEqual(target.read_bytes(), data)

    def test_download_failure_names_input_and_suggests_rerunning_job(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(
                build.subprocess, "run", side_effect=subprocess.CalledProcessError(35, ["curl"])
            ),
            self.assertRaisesRegex(RuntimeError, r"fixture\.zip.*re-run the failed job"),
        ):
            build.download("https://example.com/fixture.zip", Path(tmp) / "fixture.zip", "")

    def test_bash_syntax(self):
        subprocess.run(["bash", "-n", str(ROOT / "install/install.sh")], check=True)

    def test_system_tool_environment_is_local(self):
        function = next(
            line
            for line in (ROOT / "install/install.sh").read_text().splitlines()
            if line.startswith("system_tool()")
        )
        result = subprocess.check_output(
            [
                "bash",
                "-c",
                function
                + '\nexport LD_LIBRARY_PATH=/opt/mqm/lib64\nsystem_tool bash -c \'printf "%s\\n" "$LD_LIBRARY_PATH"\'\nprintf "%s\\n" "$LD_LIBRARY_PATH"',
            ],
            text=True,
        )
        self.assertEqual(result.splitlines(), ["/usr/lib64:/lib64", "/opt/mqm/lib64"])

    def test_loader_cache_is_overridden_when_environment_empty(self):
        function = next(
            line
            for line in (ROOT / "install/install.sh").read_text().splitlines()
            if line.startswith("system_tool()")
        )
        result = subprocess.check_output(
            [
                "bash",
                "-c",
                function
                + '\nunset LD_LIBRARY_PATH\nsystem_tool bash -c \'printf "%s" "$LD_LIBRARY_PATH"\'',
            ],
            text=True,
        )
        self.assertEqual(result, "/usr/lib64:/lib64")

    def test_invalid_instance_explains_that_it_is_a_local_label(self):
        result = subprocess.run(
            [
                "bash",
                str(ROOT / "install/install.sh"),
                "--version",
                "v6.0.0",
                "--instance",
                "QM1",
                "--qmgr",
                "QM1",
                "--service-user",
                "mqmon",
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("local lowercase service label", result.stderr)
        self.assertIn("not an MQ identifier", result.stderr)
        self.assertIn("--instance qm1", result.stderr)

    def test_uninstall_cli_contracts(self):
        installer = str(ROOT / "install/install.sh")
        help_result = subprocess.run(
            ["bash", installer, "--help"],
            check=True,
            capture_output=True,
            text=True,
        )
        for flag in ("--uninstall", "--purge", "--dry-run"):
            self.assertIn(flag, help_result.stdout)

        cases = [
            (["--uninstall"], "--instance required"),
            (["--uninstall", "--instance", "QM1"], "local lowercase service label"),
            (["--purge", "--instance", "qm1"], "--purge requires --uninstall"),
            (["--dry-run", "--instance", "qm1"], "--dry-run requires --uninstall"),
            (["--uninstall", "--instance", "qm1", "--version", "v6.0.0"], "cannot be used"),
            (["--uninstall", "--instance", "qm1", "--qmgr", "QM1"], "cannot be used"),
            (["--uninstall", "--instance", "qm1", "--service-user", "mqmon"], "cannot be used"),
            (["--uninstall", "--instance", "qm1", "--port", "9157"], "cannot be used"),
            (["--uninstall", "--instance", "qm1", "--exporter", "otel"], "cannot be used"),
            (["--uninstall", "--instance", "qm1", "--custom"], "cannot be used"),
            (["--uninstall", "--instance", "qm1", "--list-qmgrs"], "cannot be used"),
            (["--uninstall", "--instance", "qm1", "--preflight-only"], "cannot be used"),
        ]
        for args, expected in cases:
            with self.subTest(args=args):
                result = subprocess.run(
                    ["bash", installer, *args],
                    check=False,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stderr)

    def test_build_scripts_compile(self):
        for path in (ROOT / "build").glob("*.py"):
            compile(path.read_text(), str(path), "exec")

    def test_native_release_notes_disclaim_rpms_and_point_to_rpm_release(self):
        notes = (ROOT / "build/candidate-notes.md").read_text(encoding="utf-8")
        self.assertRegex(
            notes.lower(),
            r"\b(?:carries no|no)\s+rpm\s+(?:files|packages)\b",
            "native release notes must state that the archive release carries no RPM files",
        )
        self.assertRegex(
            notes,
            r"https://github\.com/rknightion/mq-exporter-dist/releases/tag/v\d+\.\d+\.\d+|docs/rpm\.md|https://rknightion\.github\.io/mq-exporter-dist/rpm/",
            "native release notes must point operators to the separate RPM release or RPM guide",
        )


if __name__ == "__main__":
    unittest.main()

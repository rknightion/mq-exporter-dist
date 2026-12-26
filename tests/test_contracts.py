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

    def test_systemd_execstart_lines_handles_spaced_and_multiline_dropins(self):
        lines = (ROOT / "install/install.sh").read_text().splitlines()
        start = next(
            i for i, line in enumerate(lines) if line.startswith("systemd_execstart_lines()")
        )
        end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
        fn = "\n".join(lines[start : end + 1])

        cases = [
            (
                "spaced reset and override",
                "[Service]\nExecStart =\nExecStart = /usr/bin/sleep 3600\n",
                ["", "/usr/bin/sleep 3600"],
            ),
            (
                "tabs and trailing spaces",
                "[Service]\n\tExecStart\t=\t/usr/bin/sleep 3600  \n",
                ["/usr/bin/sleep 3600"],
            ),
            (
                "multiline ExecStart with comment inside continuation",
                "[Service]\nExecStart = \\\n# comment\n  /usr/bin/sleep 3600\n",
                ["/usr/bin/sleep 3600"],
            ),
            (
                "comments, blanks, and non-ExecStart keys ignored",
                (
                    "[Service]\n\n# ExecStart = /usr/bin/sleep 3600\n; ExecStart=/usr/bin/true\n"
                    "ExecStartPre = /bin/true\nExecStartPost = /bin/true\n"
                    "Description = continued \\\n  ExecStart = /usr/bin/sleep 3600\n"
                ),
                [],
            ),
            (
                "CRLF without trailing newline",
                "[Service]\r\nExecStart = /usr/bin/sleep 3600",
                ["/usr/bin/sleep 3600"],
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            for name, content, expected in cases:
                with self.subTest(name=name):
                    conf = Path(tmp) / "override.conf"
                    conf.write_bytes(content.encode("utf-8"))
                    out = subprocess.check_output(
                        [
                            "bash",
                            "-c",
                            fn
                            + '\nout=$(systemd_execstart_lines "$1" && printf x); printf "%s" "${out%x}"',
                            "bash",
                            str(conf),
                        ],
                        text=True,
                    )
                    actual = out.splitlines() if out else []
                    self.assertEqual(actual, expected)

    @staticmethod
    def _extract_install_functions(*names: str) -> str:
        lines = (ROOT / "install/install.sh").read_text().splitlines()
        blocks = []
        for name in names:
            start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}()"))
            if "{" in lines[start] and lines[start].rstrip().endswith("}"):
                blocks.append(lines[start])
            else:
                end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
                blocks.append("\n".join(lines[start : end + 1]))
        return "\n".join(blocks)

    def test_systemd_dropin_dirs_matches_systemd_unit_hierarchy(self):
        fn = self._extract_install_functions("systemd_dropin_dirs")
        cases = [
            (
                "mq-exporter-qm1.service",
                [
                    "service.d",
                    "mq-.service.d",
                    "mq-exporter-.service.d",
                    "mq-exporter-qm1.service.d",
                ],
            ),
            (
                "mq-exporter-my-qm-1.service",
                [
                    "service.d",
                    "mq-.service.d",
                    "mq-exporter-.service.d",
                    "mq-exporter-my-.service.d",
                    "mq-exporter-my-qm-.service.d",
                    "mq-exporter-my-qm-1.service.d",
                ],
            ),
            (
                f"foo-bar{'@'}baz.service",
                [
                    "service.d",
                    "foo-.service.d",
                    f"foo-bar{'@'}.service.d",
                    f"foo-bar{'@'}baz.service.d",
                ],
            ),
            (
                f"foo{'@'}bar.service",
                ["service.d", f"foo{'@'}.service.d", f"foo{'@'}bar.service.d"],
            ),
            (
                "foo@.service",
                ["service.d", "foo@.service.d"],
            ),
        ]
        for unit, expected in cases:
            with self.subTest(unit=unit):
                out = subprocess.check_output(
                    ["bash", "-c", fn + '\nsystemd_dropin_dirs "$1"', "bash", unit],
                    text=True,
                )
                self.assertEqual(out.splitlines(), expected)

    def test_systemd_check_dropins_rejects_inherited_and_respects_masking(self):
        fns = self._extract_install_functions(
            "die",
            "systemd_execstart_lines",
            "systemd_dropin_dirs",
            "systemd_check_dropins",
        )

        def run_check(root, unit="mq-exporter-qm1.service"):
            return subprocess.run(
                [
                    "bash",
                    "-euo",
                    "pipefail",
                    "-c",
                    fns + '\nsystemd_check_dropins "$1" "$2"',
                    "bash",
                    unit,
                    str(root),
                ],
                check=False,
                capture_output=True,
                text=True,
            )

        # Non-ExecStart drop-ins across all hierarchy levels are allowed.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel in (
                "etc/systemd/system/service.d",
                "run/systemd/system/mq-.service.d",
                "usr/local/lib/systemd/system/mq-exporter-.service.d",
                "usr/lib/systemd/system/mq-exporter-qm1.service.d",
            ):
                d = root / rel
                d.mkdir(parents=True)
                (d / "10-env.conf").write_text("[Service]\nEnvironment=FOO=bar\n")
            res = run_check(root)
            self.assertEqual(res.returncode, 0, res.stderr)

        # ExecStart overrides in any search directory or inherited drop-in level fail.
        reject_paths = [
            ("mq-exporter-qm1.service", "etc/systemd/system/service.d/override.conf"),
            ("mq-exporter-qm1.service", "etc/systemd/system/mq-.service.d/override.conf"),
            ("mq-exporter-qm1.service", "etc/systemd/system/mq-exporter-.service.d/override.conf"),
            ("mq-exporter-qm1.service", "run/systemd/system/mq-exporter-.service.d/override.conf"),
            (
                "mq-exporter-qm1.service",
                "usr/local/lib/systemd/system/mq-exporter-.service.d/override.conf",
            ),
            (
                "mq-exporter-qm1.service",
                "usr/lib/systemd/system/mq-exporter-.service.d/override.conf",
            ),
            ("mq-exporter-qm1.service", "lib/systemd/system/mq-exporter-.service.d/override.conf"),
            (f"foo-bar{'@'}baz.service", "etc/systemd/system/foo-.service.d/override.conf"),
            (f"foo-bar{'@'}baz.service", "etc/systemd/system/foo-bar@.service.d/override.conf"),
        ]
        for unit, rel_conf in reject_paths:
            with self.subTest(unit=unit, rel_conf=rel_conf), tempfile.TemporaryDirectory() as tmp:
                conf = Path(tmp) / rel_conf
                conf.parent.mkdir(parents=True)
                conf.write_text("[Service]\nExecStart =\nExecStart = /usr/bin/sleep 3600\n")
                res = run_check(tmp, unit)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("ExecStart drop-in", res.stderr)
                self.assertIn(str(conf), res.stderr)

        # Masking with /dev/null or overriding the same relative drop-in shadows lower search dirs.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            lower = root / "usr/lib/systemd/system/mq-exporter-.service.d/override.conf"
            lower.parent.mkdir(parents=True)
            lower.write_text("[Service]\nExecStart=/usr/bin/sleep 3600\n")
            higher = root / "etc/systemd/system/mq-exporter-.service.d/override.conf"
            higher.parent.mkdir(parents=True)
            higher.symlink_to("/dev/null")
            self.assertEqual(run_check(root).returncode, 0)

            higher.unlink()
            higher.write_text("[Service]\nMemoryMax=512M\n")
            self.assertEqual(run_check(root).returncode, 0)

            # A different drop-in filename in the lower search directory is not shadowed.
            (lower.parent / "20-exec.conf").write_text("[Service]\nExecStart=/usr/bin/true\n")
            res = run_check(root)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("ExecStart drop-in", res.stderr)

        # Broken symlinks in inherited drop-in directories fail closed.
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "etc/systemd/system/mq-exporter-.service.d/broken.conf"
            conf.parent.mkdir(parents=True)
            conf.symlink_to("/nonexistent/target")
            res = run_check(tmp)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("unit drop-in unreadable", res.stderr)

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

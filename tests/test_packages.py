"""Package separation is a public download/install contract."""

import hashlib
import json
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "build"))
import revise_archive

import build

# The 11-member Linux layout: the 9 payload/installer files every Linux
# archive has always had, plus update.sh and known-releases.json (S2).
LINUX_MEMBER_COUNT = 11


def _read_member(payload, name):
    stream = payload.extractfile(name)
    if stream is None:
        raise AssertionError(f"expected a regular archive member: {name}")
    with stream:
        return stream.read()


def _synthetic_root(tmp):
    """A synthetic packaging root: real install/ scripts (for install.sh's own
    --verify-archive checks), a minimal upstream tree, and a placeholder
    known-releases.json so package() has something to embed."""
    root = Path(tmp)
    (root / "LICENSE").write_text("synthetic license")
    shutil.copytree(ROOT / "install", root / "install")
    (root / "build").mkdir(parents=True)
    (root / "build/known-releases.json").write_text("[]\n")
    source = root / "upstream"
    (source / "vendor").mkdir(parents=True)
    (source / "LICENSE").write_text("synthetic upstream license")
    (source / "vendor/modules.txt").write_text("# github.com/ibm-messaging/mq-golang/v5 v5.5.4\n")
    output = root / "output"
    output.mkdir()
    for name in ("mq_prometheus", "mq_otel", "mq_prometheus_custom", "mq-dist", "mq-config-check"):
        (output / name).write_bytes(b"synthetic binary")
    return root, source, output


def _windows_inputs(root, output):
    for name in ("mq_prometheus", "mq_otel", "mq-dist", "mq-config-check", "mq-service"):
        (output / (name + ".exe")).write_bytes(b"synthetic binary")
    (root / "cc").mkdir()
    (root / "cc/COPYING.txt").write_text("synthetic toolchain license")
    (root / "service/vendor").mkdir(parents=True)
    (root / "service/vendor/modules.txt").write_text("")


class Packages(unittest.TestCase):
    def test_separate_payload_and_installer_defaults(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, source, output = _synthetic_root(tmp)
            for exporter, other in (("prometheus", "otel"), ("otel", "prometheus")):
                with patch.object(build, "ROOT", root):
                    archive = build.package(
                        source, output, "v0.1.0-rc.9", "linux-amd64", "a" * 40, {}, exporter
                    )
                with tarfile.open(archive) as payload:
                    names = payload.getnames()
                    self.assertIn("mq_" + exporter, names)
                    self.assertNotIn("mq_" + other, names)
                    self.assertIn("update.sh", names)
                    self.assertEqual(
                        _read_member(payload, "update.sh"),
                        (root / "install/update.sh").read_bytes(),
                    )
                    self.assertEqual(payload.getmember("update.sh").mode, 0o755)
                    self.assertIn("known-releases.json", names)
                    self.assertEqual(len(names), LINUX_MEMBER_COUNT)
                    self.assertEqual(sorted(names), sorted(set(names)))
                    installer = _read_member(payload, "install.sh").decode()
                    self.assertIn("exporter=" + exporter + " # package default", installer)
                    metadata = json.loads(_read_member(payload, "build-metadata.json"))
                    self.assertEqual(metadata["exporter"], exporter)
                    self.assertEqual(metadata["variant"], "native")
                    self.assertEqual(metadata["track"], "native")
                    self.assertNotIn("patches", metadata)
                for requested, success in ((exporter, True), (other, False)):
                    # Give the wrong selector a matching checksum filename too;
                    # rejection must check the payload, not just its filename.
                    prefix = "mq-exporter-dist" if requested == "prometheus" else "mq-otel-dist"
                    sums = root / "SHA256SUMS"
                    sums.write_text(
                        hashlib.sha256(archive.read_bytes()).hexdigest()
                        + "  "
                        + prefix
                        + "-v0.1.0-rc.9-linux-amd64.tar.gz\n"
                    )
                    result = subprocess.run(
                        [
                            "bash",
                            str(ROOT / "install/install.sh"),
                            "--verify-archive",
                            str(archive),
                            str(sums),
                            "v0.1.0-rc.9",
                            requested,
                        ],
                        capture_output=True,
                        check=False,
                    )
                    self.assertEqual(result.returncode == 0, success, result.stderr.decode())
                archive.unlink()

    def test_linux_archive_copies_updater_verbatim(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, source, output = _synthetic_root(tmp)
            updater = b"#!/bin/sh\n# exporter=prometheus # package default\r\n"
            (root / "install/update.sh").write_bytes(updater)
            with patch.object(build, "ROOT", root):
                archive = build.package(
                    source, output, "v0.1.0-rc.9", "linux-amd64", "a" * 40, {}, "otel"
                )
            with tarfile.open(archive) as payload:
                self.assertEqual(_read_member(payload, "update.sh"), updater)
                self.assertEqual(payload.getmember("update.sh").mode, 0o755)

    def test_linux_archive_requires_updater(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, source, output = _synthetic_root(tmp)
            (root / "install/update.sh").unlink()
            with (
                patch.object(build, "ROOT", root),
                self.assertRaisesRegex(RuntimeError, r"install/update\.sh is missing"),
            ):
                build.package(source, output, "v0.1.0-rc.9", "linux-amd64", "a" * 40, {})

    def test_windows_archive_does_not_gain_update_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, source, output = _synthetic_root(tmp)
            _windows_inputs(root, output)
            with patch.object(build, "ROOT", root):
                archive = build.package(
                    source, output, "v0.1.0-rc.9", "windows-amd64", "a" * 40, {}, "prometheus"
                )
            with zipfile.ZipFile(archive) as payload:
                names = payload.namelist()
                self.assertNotIn("update.sh", names)
                self.assertNotIn("known-releases.json", names)

    def test_windows_archive_installer_help(self):
        shell = "powershell.exe" if sys.platform == "win32" else "pwsh"
        with tempfile.TemporaryDirectory() as tmp:
            root, source, output = _synthetic_root(tmp)
            _windows_inputs(root, output)
            for exporter in ("prometheus", "otel"):
                with self.subTest(exporter=exporter), patch.object(build, "ROOT", root):
                    archive = build.package(
                        source, output, "v0.1.0-rc.9", "windows-amd64", "a" * 40, {}, exporter
                    )
                    with zipfile.ZipFile(archive) as payload:
                        installer = payload.extract("install.ps1", root / exporter)
                    result = subprocess.run(
                        [
                            shell,
                            "-NoProfile",
                            "-NonInteractive",
                            "-File",
                            str(ROOT / "tests/windows-installer-help.ps1"),
                            installer,
                            exporter,
                        ],
                        capture_output=True,
                        check=False,
                        timeout=30,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))

    def test_revision_and_build_write_identical_archives_for_identical_payloads(self):
        source_version, version = "v0.1.0-rc.8", "v0.1.0-rc.9"
        commit = "a" * 40
        for platform, exporter in (("linux-amd64", "otel"), ("windows-amd64", "prometheus")):
            with self.subTest(platform=platform), tempfile.TemporaryDirectory() as tmp:
                root, source, output = _synthetic_root(tmp)
                installer = root / "install/install.sh"
                current_installer = installer.read_bytes()
                if platform == "linux-amd64":
                    installer.write_bytes(b"#!/bin/sh\n# Previous installer\n")
                else:
                    _windows_inputs(root, output)
                with patch.object(build, "ROOT", root):
                    original = build.package(
                        source, output, source_version, platform, commit, {}, exporter
                    )
                    original_bytes = original.read_bytes()
                    checksum = hashlib.sha256(original_bytes).hexdigest()
                    installer.write_bytes(current_installer)

                    # Give the fresh build the same provenance that a revision adds.
                    # Both entry points still assemble and write the actual payload.
                    def dumps(obj, checksum=checksum, **kwargs):
                        if "distribution_version" in obj:
                            obj = {
                                **obj,
                                "repackaged_from": {
                                    "release": source_version,
                                    "archive_sha256": checksum,
                                },
                            }
                        return json.dumps(obj, **kwargs)

                    with patch.object(build, "json", SimpleNamespace(dumps=dumps)):
                        fresh = build.package(
                            source, output, version, platform, commit, {}, exporter
                        )
                fresh_bytes = fresh.read_bytes()
                fresh.unlink()
                sidecars = {}
                for suffix in (".sha256", ".metadata.json", ".sbom.cdx.json"):
                    path = fresh.with_name(fresh.name + suffix)
                    sidecars[path] = path.read_text()
                    path.unlink()

                accepted = json.loads(
                    original.with_name(original.name + ".metadata.json").read_bytes()
                )["payload_sha256"]
                (root / "build/known-releases.json").write_text(
                    json.dumps(
                        [
                            {
                                "tag": source_version,
                                "platform": platform,
                                "exporter": exporter,
                                "payload_sha256": accepted,
                            }
                        ]
                    )
                )
                downloads = {
                    (source_version, "SHA256SUMS"): f"{checksum}  {original.name}\n".encode(),
                    (source_version, original.name): original_bytes,
                }
                with (
                    patch.object(revise_archive, "ROOT", root),
                    patch.object(
                        revise_archive,
                        "download",
                        side_effect=lambda *key, downloads=downloads: downloads[key],
                    ),
                    patch.object(
                        revise_archive.subprocess, "check_output", side_effect=[b"", commit]
                    ),
                ):
                    revise_archive.revise(version, source_version, platform, exporter)
                self.assertEqual(fresh.read_bytes(), fresh_bytes)
                for path, expected in sidecars.items():
                    self.assertEqual(path.read_text(), expected)

    def test_custom_variant_gets_the_custom_binary_prefix_and_metadata(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, source, output = _synthetic_root(tmp)
            patches = [{"name": "qdepthhi.patch", "sha256": "d" * 64}]
            with patch.object(build, "ROOT", root):
                archive = build.package(
                    source,
                    output,
                    "v6.0.0-custom-1",
                    "linux-amd64",
                    "a" * 40,
                    {},
                    "prometheus",
                    "custom",
                    patches,
                )
            self.assertEqual(
                archive.name, "mq-exporter-dist-custom-v6.0.0-custom-1-linux-amd64.tar.gz"
            )
            with tarfile.open(archive) as payload:
                names = payload.getnames()
                self.assertIn("mq_prometheus_custom", names)
                self.assertNotIn("mq_prometheus", names)
                self.assertEqual(len(names), LINUX_MEMBER_COUNT)
                metadata = json.loads(_read_member(payload, "build-metadata.json"))
                self.assertEqual(metadata["variant"], "custom")
                self.assertEqual(metadata["track"], "custom")
                self.assertEqual(metadata["upstream_tag"], build.PINS["upstream_tag"])
                self.assertEqual(metadata["upstream_commit"], build.PINS["upstream_commit"])
                self.assertEqual(metadata["patches"], patches)
                sbom = json.loads(_read_member(payload, "sbom.cdx.json"))
                mq_golang = next(
                    c
                    for c in sbom["components"]
                    if c["name"] == "github.com/ibm-messaging/mq-golang/v5"
                )
                self.assertEqual(
                    mq_golang["pedigree"]["patches"],
                    [{"type": "unofficial", "diff": {"url": "qdepthhi.patch"}}],
                )


if __name__ == "__main__":
    unittest.main()

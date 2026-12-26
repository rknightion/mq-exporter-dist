"""Revise distribution packaging while retaining an accepted release's executables."""

import argparse
import hashlib
import io
import json
import re
import subprocess
import tarfile
import zipfile
from pathlib import Path

import archives
import versions

ROOT = Path(__file__).resolve().parents[1]
RELEASES = "https://github.com/rknightion/mq-exporter-dist/releases/download"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def download(version, name):
    result = subprocess.run(
        [
            "curl",
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--retry",
            "3",
            "--max-time",
            "900",
            f"{RELEASES}/{version}/{name}",
        ],
        check=True,
        stdout=subprocess.PIPE,
    )
    return result.stdout


def members(archive, platform):
    payload = {}
    if platform == "windows-amd64":
        with zipfile.ZipFile(io.BytesIO(archive)) as source:
            for entry in source.infolist():
                if (
                    entry.is_dir()
                    or entry.filename in payload
                    or "/" in entry.filename
                    or "\\" in entry.filename
                ):
                    raise ValueError("unsafe or duplicate source archive member")
                payload[entry.filename] = source.read(entry)
    else:
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as source:
            for entry in source:
                if (
                    not entry.isfile()
                    or entry.name in payload
                    or "/" in entry.name
                    or "\\" in entry.name
                ):
                    raise ValueError("unsafe or duplicate source archive member")
                stream = source.extractfile(entry)
                if stream is None:
                    raise ValueError("unsafe or duplicate source archive member")
                with stream:
                    payload[entry.name] = stream.read()
    return payload


def revise(version, source_version, platform, exporter):
    target_version = versions.parse(version)
    base_version = versions.parse(source_version)
    if (
        target_version.track != base_version.track
        or target_version.upstream_tag != base_version.upstream_tag
    ):
        raise ValueError("source and target must share the upstream version and track")
    if target_version.track == "custom" and (platform != "linux-amd64" or exporter != "prometheus"):
        raise ValueError("custom releases support Linux Prometheus only")
    if source_version == version:
        raise ValueError("source and target releases must differ")
    if subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT).strip():
        raise ValueError("commit and review distribution changes before revising release bytes")
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    source_name = archives.archive_name(source_version, platform, exporter, base_version.track)
    target_name = archives.archive_name(version, platform, exporter, target_version.track)
    sums = download(source_version, "SHA256SUMS").decode().splitlines()
    expected = [
        line.split()[0]
        for line in sums
        if len(line.split()) == 2 and line.split()[1] == source_name
    ]
    if len(expected) != 1 or not re.fullmatch(r"[0-9a-f]{64}", expected[0]):
        raise ValueError("source archive checksum missing or duplicated")
    source_archive = download(source_version, source_name)
    if digest(source_archive) != expected[0]:
        raise ValueError("source archive checksum mismatch")
    payload = members(source_archive, platform)
    metadata = json.loads(payload["build-metadata.json"])
    if (
        metadata["distribution_version"],
        metadata["platform"],
        metadata["exporter"],
        metadata["track"],
    ) != (source_version, platform, exporter, target_version.track):
        raise ValueError("source archive metadata mismatch")
    actual = {name: digest(data) for name, data in payload.items() if name != "build-metadata.json"}
    known = json.loads((ROOT / "build" / "known-releases.json").read_text())
    accepted = [
        item
        for item in known
        if item["tag"] == source_version
        and item["platform"] == platform
        and item["exporter"] == exporter
    ]
    if (
        actual != metadata["payload_sha256"]
        or len(accepted) != 1
        or actual != accepted[0]["payload_sha256"]
    ):
        raise ValueError("source payload differs from the accepted release inventory")
    if platform == "linux-amd64":
        installer = (ROOT / "install" / "install.sh").read_text()
        payload["install.sh"] = installer.replace(
            "exporter=prometheus # package default", f"exporter={exporter} # package default"
        ).encode()
    sbom = json.loads(payload["sbom.cdx.json"])
    sbom["metadata"]["component"]["version"] = version
    payload["sbom.cdx.json"] = json.dumps(sbom, indent=2, sort_keys=True).encode()
    metadata["distribution_version"] = version
    metadata["distribution_commit"] = commit
    metadata["repackaged_from"] = {"release": source_version, "archive_sha256": expected[0]}
    metadata["payload_sha256"] = {
        name: digest(data) for name, data in payload.items() if name != "build-metadata.json"
    }
    changed = {name for name in actual if actual[name] != metadata["payload_sha256"][name]}
    allowed = {"install.sh", "sbom.cdx.json"} if platform == "linux-amd64" else {"sbom.cdx.json"}
    if changed != allowed:
        raise ValueError("unexpected source payload change: " + ", ".join(sorted(changed)))
    payload["build-metadata.json"] = json.dumps(metadata, indent=2, sort_keys=True).encode()
    output = ROOT / "dist"
    output.mkdir(exist_ok=True)
    target = output / target_name
    if target.exists():
        raise ValueError("target archive already exists")
    archives.write_archive(
        target, payload, platform, archives.exporter_binary(exporter, target_version.track)
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("version")
    parser.add_argument("source_version")
    parser.add_argument("platform", choices=("linux-amd64", "windows-amd64"))
    parser.add_argument("exporter", choices=("prometheus", "otel"))
    arguments = parser.parse_args()
    revise(arguments.version, arguments.source_version, arguments.platform, arguments.exporter)


if __name__ == "__main__":
    main()

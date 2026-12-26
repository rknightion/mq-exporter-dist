"""Names and deterministic output for fresh and revised release archives."""

import gzip
import hashlib
import io
import tarfile
import zipfile


def product_name(exporter, track):
    name = "mq-otel-dist" if exporter == "otel" else "mq-exporter-dist"
    return name + "-custom" if track == "custom" else name


def exporter_binary(exporter, track):
    return "mq_prometheus_custom" if track == "custom" else "mq_" + exporter


def archive_name(version, platform, exporter, track):
    extension = ".zip" if platform == "windows-amd64" else ".tar.gz"
    return f"{product_name(exporter, track)}-{version}-{platform}{extension}"


def write_archive(target, payload, platform, binary):
    """Write a selected payload and its release sidecars to an unused path."""
    if platform == "windows-amd64":
        with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
            for name, data in sorted(payload.items()):
                entry = zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0))
                entry.external_attr = 0o100644 << 16
                entry.compress_type = zipfile.ZIP_DEFLATED
                archive.writestr(entry, data)
    else:
        executables = {
            binary,
            "mq-config-check",
            "mq-dist",
            "install.sh",
            "diagnose.sh",
            "update.sh",
        }
        with (
            target.open("wb") as f,
            gzip.GzipFile(filename="", mode="wb", fileobj=f, mtime=0) as compressed,
            tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive,
        ):
            for name, data in sorted(payload.items()):
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                entry.mode = 0o755 if name in executables else 0o644
                archive.addfile(entry, io.BytesIO(data))

    with target.open("rb") as f:
        sha = hashlib.file_digest(f, "sha256").hexdigest()
    target.with_name(target.name + ".sha256").write_bytes(f"{sha}  {target.name}\n".encode("ascii"))
    target.with_name(target.name + ".metadata.json").write_bytes(payload["build-metadata.json"])
    target.with_name(target.name + ".sbom.cdx.json").write_bytes(payload["sbom.cdx.json"])
    print(f"{target.name} sha256={sha}")

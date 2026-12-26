# IBM MQ exporters

> [!WARNING]
> Community-contributed software, provided **AS IS, without warranty of any kind**.
> This project is not affiliated with, endorsed by, sponsored by or supported by
> IBM or Grafana Labs.

Precompiled Prometheus (`mq_prometheus`) and OpenTelemetry (`mq_otel`) packages
and installers for [IBM's MQ exporters](https://github.com/ibm-messaging/mq-metric-samples),
targeting Linux (`tar.gz` and signed RPMs) and Windows. Install an exporter on a
server with an existing IBM MQ runtime - no Go toolchain, Git, compiler, MQ SDK
headers or access to Go module registries is needed on the target server.

![IBM MQ exporters deployment architecture showing an existing IBM MQ runtime dynamically loaded by mq_prometheus for Prometheus or Grafana Alloy scraping and by mq_otel for OTLP push on Linux and Windows hosts](site/assets/architecture.svg)

## Choose your exporter

| Feature | Prometheus | OpenTelemetry |
|---|---|---|
| Collector | `mq_prometheus` | `mq_otel` |
| Delivery | Prometheus or Grafana Alloy scrapes an HTTP `/metrics` endpoint | Pushes metrics to an OTLP/gRPC or OTLP/HTTP receiver |
| Archive prefix | `mq-exporter-dist` (`tar.gz`, ZIP) | `mq-otel-dist` (`tar.gz`, ZIP) |
| Signed RPM | `mq-prometheus` | `mq-otel` |
| Custom track | Optional Linux [QDEPTHHI build](docs/custom.md) | Upstream-native only |
| Get started | [Prometheus guide](docs/prometheus.md) | [OpenTelemetry guide](docs/otel.md) |

Each download contains one exporter and its installation tools. You do not need
both packages. Both use unchanged IBM upstream source at `v6.0.0`; distribution
versions are separate from IBM's exporter version. The optional
[custom build](docs/custom.md) adds one reviewed patch on a separate release track.

## Install

**Platform support remains provisional.** Current releases are
[v6.0.0-2](https://github.com/rknightion/mq-exporter-dist/releases/tag/v6.0.0-2), with
separate Prometheus and OpenTelemetry packages for Linux and Windows, and
[v6.0.0-custom-3](https://github.com/rknightion/mq-exporter-dist/releases/tag/v6.0.0-custom-3),
a Linux Prometheus build that adds a per-queue [QDEPTHHI gauge](docs/custom.md).
Signed [v6.0.0 RPMs](https://github.com/rknightion/mq-exporter-dist/releases/tag/v6.0.0) remain current; newer archive revisions carry no RPM files.

### Quick start on Linux

Download `install.sh` from a reviewed repository revision or verified release
archive, then install a Prometheus instance against a local queue manager `QM1`
using a dedicated `mqmon` service account:

```bash
sudo bash install.sh --version v6.0.0-2 \
  --instance qm1 --qmgr QM1 --service-user mqmon --port 9157
/opt/mq-exporter/qm1/mq-dist health --qmgr QM1 --url http://127.0.0.1:9157/metrics
```

Expect `connected:true,status:2` in the health output, then confirm queue metrics
in your monitoring backend.

### Installation guides

1. Check the [platform requirements](docs/compatibility.md) and your installed MQ runtime.
2. Follow the [Linux guide](docs/linux.md) (including [offline installation](docs/linux.md#install-offline)), the [RPM guide](docs/rpm.md) or the [Windows guide](docs/windows.md).
3. Check the MQ connection and expected queues using the [Prometheus guide](docs/prometheus.md) or [OpenTelemetry guide](docs/otel.md).

Installers support online and offline installation. They preserve existing
configuration by default and do not create MQ objects or change MQ permissions,
MAXHANDS, firewall rules or TLS policy. On Linux, `update.sh` updates every
managed instance on a host in one run, with a snapshot and automatic rollback
per instance, and `update.sh --custom` / `--native` switches instances between builds.

## Requirements

Initial targets are Linux x86-64 on RHEL 8.10 / glibc 2.28 and RHEL 9.x /
glibc 2.34, with IBM MQ 9.3.0 or newer; and Windows Server 2019 amd64.
Live MQ 9.3.0.35 lifecycle checks passed in the disposable lab; exact 9.3.0.27
server local-bindings acceptance remains outstanding. See the
[compatibility matrix](docs/compatibility.md).

Target servers need an existing licensed 64-bit IBM MQ installation and a
dedicated service account with the required MQ permissions. The executables
dynamically load IBM MQ libraries. MQ libraries and glibc are not bundled.

Build machines need Git, Go, uv, just, shellcheck and PowerShell, plus Docker
for Linux builds. The project locks its Python 3.15 tools with uv. Windows
builds acquire a pinned C toolchain. These are **build-machine requirements only**.
Source pins and build commands are in the repository's
[maintainer guide](https://github.com/rknightion/mq-exporter-dist/blob/main/docs/maintaining.md).

[Read the documentation](https://rknightion.github.io/mq-exporter-dist/) ·
[Download releases](https://github.com/rknightion/mq-exporter-dist/releases) ·
[Contribute](https://github.com/rknightion/mq-exporter-dist/blob/main/CONTRIBUTING.md) ·
[Report a vulnerability](SECURITY.md)

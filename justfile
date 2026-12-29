set shell := ["bash", "-euo", "pipefail", "-c"]

# renovate: datasource=golang-version depName=go
go_version := "1.27.5"
python_version := trim(read(".python-version"))

# renovate: datasource=rpm depName=rpm-build
rpm_build_version := "4.14.3-36.el8_10"

# renovate: datasource=rpm depName=rpm-sign
rpm_sign_version := "v4.16.1.3-45.el9_9"
# renovate: datasource=rpm depName=createrepo_c
createrepo_version := "0.20.1-4.el9"

# List supported tasks.
default:
    @just --list

# Verify developer prerequisites without installing software.
setup:
    go version
    uv --version
    uv python find {{ python_version }}
    pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
    shellcheck --version

# Warm the pinned developer toolchain and locked docs tools for Cursor Cloud.
[script('bash')]
cloud-bootstrap:
    set -euo pipefail
    bin="$PWD/.work/cursor-tools/bin"
    mkdir -p "$bin"
    go_root="$(GOTOOLCHAIN=go{{ go_version }} go env GOROOT)"
    ln -sfn "$go_root/bin/go" "$bin/go"
    ln -sfn "$go_root/bin/gofmt" "$bin/gofmt"
    uv python install --no-bin {{ python_version }}
    python="$(uv python find --managed-python {{ python_version }})"
    ln -sfn "$python" "$bin/python3"
    ln -sfn "$python" "$bin/python{{ python_version }}"
    export PATH="$bin:$PATH" GOTOOLCHAIN=local
    just setup </dev/null
    just docs-install </dev/null
    go build -o /dev/null ./...
    go test -c -o /dev/null ./...
    GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -o /dev/null ./cmd/... ./internal/...

# Format Go, Python and the task interface.
[group('check')]
fmt:
    gofmt -w cmd internal build/*.go.txt tests/*.go.txt
    uv run --locked ruff format .
    just --fmt

# Check source formatting.
[group('check')]
fmt-check:
    test -z "$(gofmt -l cmd internal build/*.go.txt tests/*.go.txt)"
    uv run --locked ruff format --check .
    just --fmt --check

# Lint Go, Python and shell sources and parse PowerShell scripts.
[group('check')]
lint:
    GOTOOLCHAIN=local go vet ./...
    GOOS=windows GOARCH=amd64 CGO_ENABLED=0 GOTOOLCHAIN=local go vet ./cmd/... ./internal/...
    shellcheck install/*.sh tests/*.sh
    uv run --locked python -m json.tool build/known-releases.json > /dev/null
    uv run --locked ruff check .
    pwsh -NoProfile -File tests/parse-powershell.ps1

# Type-check Python utilities and tests, including the docs helper.
[group('check')]
typecheck:
    uv run --locked --group docs --no-build ty check

# Run focused distribution regressions.
[group('check')]
test:
    GOTOOLCHAIN=local go test ./...
    uv run --locked python -m unittest discover -s tests -p 'test_*.py'
    pwsh -NoProfile -NonInteractive -File tests/installer-preflight.ps1

# Check Get-Help and exporter defaults in both Windows ZIPs without running the installer.
[group('check')]
test-windows-installer-help:
    uv run --locked python -m unittest discover -s tests -p test_packages.py -k test_windows_archive_installer_help

# Run the pre-commit gate.
[group('check')]
check: fmt-check lint typecheck test docs-build

# Exercise the multi-instance updater with a built Linux Prometheus archive (requires Docker and a prior build-linux).
[group('check')]
test-linux-update archive:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p .work
    work=$(mktemp -d "$PWD/.work/update-test-XXXXXXXX")
    mkdir "$work/fake" "$work/sdk"
    cp tests/fake-exporter.go.txt "$work/fake/main.go"
    (cd "$work/fake" && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 GOTOOLCHAIN=local go build -trimpath -o "$work/fake-exporter" main.go)
    (cd "$work/fake" && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 GOTOOLCHAIN=local go build -trimpath -ldflags '-X main.unhealthyPorts=9159' -o "$work/fake-exporter-bad" main.go)
    tar -xzf .work/downloads/mq-linux.tar.gz -C "$work/sdk"
    docker run --rm --platform linux/amd64 -v "$PWD:/project:ro" -v "$(realpath {{ quote(archive) }}):/input/archive.tar.gz:ro" \
      -v "$work:/fixtures:ro" -v "$work/sdk:/sdk-input:ro" mq-exporter-dist-builder:local \
      bash /project/tests/linux-update.sh /input/archive.tar.gz /fixtures/fake-exporter /fixtures/fake-exporter-bad

# Build pinned Linux candidate archives (requires Docker).
[group('build')]
build-linux version exporter="prometheus":
    uv run --locked python build/build.py linux {{ quote(version) }} --exporter {{ quote(exporter) }}

# Build pinned Windows candidate archives on Windows.
[group('build')]
build-windows version exporter="prometheus":
    uv run --locked python build/build.py windows {{ quote(version) }} --exporter {{ quote(exporter) }}

# Package verified Linux archive bytes as an unsigned candidate RPM (requires Docker).
[group('build')]
build-rpm archive checksums:
    uv run --locked python build/rpm.py {{ quote(archive) }} {{ quote(checksums) }}

# Check RPM transactions in EL8/EL9 userspaces (requires Docker; not native SELinux).
[group('check')]
test-rpm packages:
    uv run --locked python build/rpm_validate.py {{ quote(packages) }}

# Build the pinned signing tools without secrets (requires Docker).
[group('build')]
build-rpm-signer:
    docker build --platform linux/amd64 --build-arg RPM_SIGN_VERSION={{ trim_start_match(rpm_sign_version, "v") }} --build-arg CREATEREPO_VERSION={{ createrepo_version }} -f build/rpm-sign.Dockerfile -t mq-dist-rpm-sign build

# Verify the exact successful source run before granting signing access.
[group('release')]
rpm-sign-preflight run:
    uv run --locked --no-build python build/rpm_sign.py preflight {{ quote(run) }}

# Sign candidate copies with the dedicated subkey (requires Docker and secret environment).
[group('release')]
sign-rpm packages output:
    uv run --locked --no-build python build/rpm_sign.py sign {{ quote(packages) }} {{ quote(output) }}

# Verify signed candidate trust in EL8/EL9 containers (requires Docker).
[group('check')]
test-signed-rpm packages:
    uv run --locked python build/rpm_validate.py --signed {{ quote(packages) }}

# Inspect public source and release payloads before upload.
[group('check')]
public-check:
    uv run --locked python build/public_check.py

# Assemble the exact archives' release checksum index.
[group('release')]
release-index:
    uv run --locked python build/release_index.py

# Revise an accepted archive without recompiling its exporter or helpers.
[group('release')]
revise-archive version source_version platform exporter:
    uv run --locked python build/revise_archive.py {{ quote(version) }} {{ quote(source_version) }} {{ quote(platform) }} {{ quote(exporter) }}

# Export the CI tool versions from this task interface.
[group('gen')]
ci-tool-versions:
    @printf 'go=%s\npython=%s\ndocs-python=%s\n' '{{ go_version }}' '{{ python_version }}' '{{ python_version }}'

# Publish verified release bytes without rebuilding; rc versions remain prereleases and custom releases never become "latest".
[group('release')]
publish version sha: publish-check
    #!/usr/bin/env bash
    set -euo pipefail
    version={{ quote(version) }}
    sha={{ quote(sha) }}
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]]
    output=$(uv run --locked python -c 'import sys; sys.path.insert(0, "build"); import versions; v = versions.parse(sys.argv[1]); print(v.track, "true" if v.prerelease else "false")' "$version")
    read -r track prerelease <<<"$output"
    args=(--target "$sha" --title "$version" --notes-file build/candidate-notes.md)
    if [[ "$track" == custom ]]; then
      args=(--target "$sha" --title "$version" --notes-file build/custom-notes.md --latest=false)
    fi
    if [[ "$prerelease" == true ]]; then args+=(--prerelease); fi
    gh release create "$version" dist/* "${args[@]}"

# Check SDK integrity records against the pinned build inputs.
[group('release')]
publish-check:
    uv run --locked python build/publish_check.py

# Probe Server 2019 Hyper-V containers on a disposable Windows host (requires Docker).
[group('check')]
windows2019-probe:
    powershell.exe -NoLogo -NoProfile -NonInteractive -File tests/windows2019-probe.ps1

# Exercise real systemd only on a prepared, authorized disposable native VM.
[group('check')]
native-linux-install-cycle:
    bash tests/linux-native-install.sh

# Exercise real SCM only on a prepared, authorized disposable Server 2019 VM.
[group('check')]
native-windows-install-cycle:
    powershell.exe -NoLogo -NoProfile -NonInteractive -File tests/windows2019-install.ps1

# Refresh the project lock after editing documentation dependency pins.
[group('gen')]
docs-lock:
    uv lock

# Install locked documentation tools from wheels only.
[group('dev')]
docs-install:
    uv sync --locked --group docs --no-build

# Build and privacy-check the static documentation with strict link validation.
[group('build')]
docs-build:
    uv run --locked --group docs --no-build python build/docs.py

# GitHub issues and the rknightion Project; maintainers only (needs the tracker tools and credentials)
[group('tracker')]
[positional-arguments]
tracker *args:
    #!/usr/bin/env bash
    set -euo pipefail
    export TRACKER_REPO=rknightion/mq-exporter-dist TRACKER_PROJECT_OWNER=rknightion TRACKER_PROJECT=7
    export TRACKER_ISSUE_IDENTITY=app TRACKER_PROJECT_IDENTITY=user
    exec tracker-with-token "$@"

# print the issue a legacy board id (MQ-1) became
[group('tracker')]
issue id:
    TRACKER_REPO=rknightion/mq-exporter-dist tracker legacy {{ quote(id) }}

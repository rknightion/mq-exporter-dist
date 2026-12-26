#!/usr/bin/env bash
# Runs only inside a disposable EL8 container; no host service changes.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
dnf -q -y install shadow-utils util-linux >/dev/null
useradd --system mqmon
# Copy the read-only runner-owned input into this disposable container. Never
# chown the host bind mount or weaken the installer's ownership validation.
mkdir /opt/mqm
cp -R /sdk-input/. /opt/mqm/
chown -R root:root /opt/mqm
chmod go-w /opt/mqm
mv /usr/bin/systemctl /usr/bin/systemctl.container-original
cp /project/tests/mock-systemctl.sh /usr/bin/systemctl
chmod 755 /usr/bin/systemctl
archive=$1
version=$2
exporter=${3:-prometheus}
installer=/tmp/package-install.sh
tar -xOzf "$archive" install.sh > "$installer"
binary=mq_$exporter
[[ $(basename "$archive") != mq-exporter-dist-custom-* ]] || binary=mq_prometheus_custom
extra=(--exporter "$exporter")
if [[ $exporter == otel ]]; then extra+=(--otlp-endpoint https://otel.example.com:4318); fi
args=(--version "$version" --archive "$archive" --checksums "$archive.sha256" --service-user mqmon --no-start "${extra[@]}")
mv /opt/mqm/bin/dspmqver /opt/mqm/bin/dspmqver.original
cat > /opt/mqm/bin/dspmqver <<'EOF'
#!/bin/sh
printf 'Version: %s\n' "$(cat /tmp/test-mq-version)"
printf 'synthetic runtime probe environment value\n' >&2
EOF
chmod 755 /opt/mqm/bin/dspmqver
printf '9.2.0.99\n' > /tmp/test-mq-version
if bash "$installer" "${args[@]}" --instance qm1 --qmgr QM1 --preflight-only > /tmp/runtime-version.log 2>&1; then
  printf 'MQ 9.2 runtime was accepted\n' >&2; exit 1
fi
awk '/MQ 9.3.0 or newer required/ {found=1} END {exit !found}' /tmp/runtime-version.log
grep -Eq 'MQ 9\.3\.0 or newer required.*9\.2\.0\.99' /tmp/runtime-version.log || { printf 'Runtime version diagnostic omitted the detected version\n' >&2; exit 1; }
if grep -Fq 'synthetic runtime probe environment value' /tmp/runtime-version.log; then
  printf 'Runtime version diagnostic exposed raw probe stderr\n' >&2; exit 1
fi
printf '9.3.0.35\n' > /tmp/test-mq-version
bash "$installer" "${args[@]}" --instance qm1 --qmgr QM1 --preflight-only
bash "$installer" "${args[@]}" --instance qm1 --qmgr QM1
old=$(sha256sum "/opt/mq-exporter/qm1/$binary")
expect_failure() { if "$@" >/tmp/expected-failure.log 2>&1; then printf 'Expected failure was accepted\n' >&2; exit 1; fi; }
expect_failure bash "$installer" "${args[@]}" --instance qm1 --qmgr QM2
grep -Eq 'instance identity differs.*\bqmgr\b' /tmp/expected-failure.log || { printf 'Identity diagnostic omitted the differing field\n' >&2; exit 1; }
if grep -Eq '\bQM[12]\b' /tmp/expected-failure.log; then
  printf 'Identity diagnostic exposed a field value\n' >&2; exit 1
fi
if [[ $exporter == prometheus ]]; then
  expect_failure bash "$installer" "${args[@]}" --instance qm2 --qmgr QM2
  grep -Eq 'port already reserved by another instance.*\bqm1\b' /tmp/expected-failure.log || { printf 'Port clash diagnostic omitted the owning instance\n' >&2; exit 1; }
  expect_failure bash "$installer" "${args[@]}" --instance qm2 --qmgr QM2 --port 65536
else
  expect_failure bash "$installer" "${args[@]}" --instance qm1 --qmgr QM1 --otlp-endpoint https://other.example.com:4318
  grep -Eq 'instance identity differs.*\bendpoint\b' /tmp/expected-failure.log
  if grep -Fq 'other.example.com' /tmp/expected-failure.log; then
    printf 'Identity diagnostic exposed the endpoint value\n' >&2; exit 1
  fi
fi
expect_failure bash "$installer" "${args[@]}" --instance qm1 --qmgr QM1 --queues ', ,'
[[ $(sha256sum "/opt/mq-exporter/qm1/$binary") == "$old" ]]
bash "$installer" "${args[@]}" --instance qm2 --qmgr QM2 --port 9158
[[ -f /opt/mq-exporter/qm2/config.json ]]
bash "$installer" "${args[@]}" --instance qm1 --qmgr QM1
compgen -G "/opt/mq-exporter/qm1/$binary.bak-*" >/dev/null
mkdir '/tmp/payload with spaces'
tar -xzf "$archive" -C '/tmp/payload with spaces'
cp '/tmp/payload with spaces/mq-dist' "/tmp/payload with spaces/$binary"
name=$(basename "$archive")
(cd '/tmp/payload with spaces'; tar -czf "/tmp/$name" -- *)
(cd /tmp; sha256sum "$name" > smoke.SHA256SUMS)
expect_failure bash "$installer" --version "$version" --archive "/tmp/$name" --checksums /tmp/smoke.SHA256SUMS --service-user mqmon --instance qm1 --qmgr QM1 "${extra[@]}"
[[ $(sha256sum "/opt/mq-exporter/qm1/$binary") == "$old" ]]
# A valid ELF linked to a synthetic library outside the loader's search path
# passes archive/binary inspection, then fails before its main function runs.
printf 'int fixture(void) { return 0; }\n' | gcc -x c - -fPIC -shared -o /tmp/libmq_installer_fixture.so
printf 'int fixture(void); int main(void) { return fixture(); }\n' |
  gcc -x c - -x none -L/tmp -lmq_installer_fixture -o "/tmp/payload with spaces/$binary"
(cd '/tmp/payload with spaces'; tar -czf "/tmp/$name" -- *)
(cd /tmp; sha256sum "$name" > smoke.SHA256SUMS)
expect_failure bash "$installer" --version "$version" --archive "/tmp/$name" --checksums /tmp/smoke.SHA256SUMS --service-user mqmon --instance qm1 --qmgr QM1 "${extra[@]}"
grep -Fq 'exporter load/smoke check failed' /tmp/expected-failure.log
grep -Fq 'libmq_installer_fixture.so' /tmp/expected-failure.log || { printf 'Loader failure omitted the missing shared library\n' >&2; exit 1; }
printf x > /opt/mqm/lib64/libmq_installer_fixture.so
expect_failure bash "$installer" --version "$version" --archive "/tmp/$name" --checksums /tmp/smoke.SHA256SUMS --service-user mqmon --instance qm1 --qmgr QM1 "${extra[@]}"
rm /opt/mqm/lib64/libmq_installer_fixture.so
grep -Fq 'libmq_installer_fixture.so: file too short' /tmp/expected-failure.log
if grep -Fq '/opt/mqm/lib64/libmq_installer_fixture.so' /tmp/expected-failure.log; then
  printf 'Loader diagnostic exposed the loader search path\n' >&2; exit 1
fi
[[ $(sha256sum "/opt/mq-exporter/qm1/$binary") == "$old" ]]
bash "$installer" "${args[@]}" --root '/opt/mq exporter' --instance qm3 --qmgr QM3 --port 9159

# Reject unmanaged, RPM-conflict, and ExecStart-overridden units without changes.
cat > /etc/systemd/system/mq-exporter-unmanaged.service <<'EOF'
[Service]
ExecStart=/usr/libexec/mq-prometheus/mq_prometheus -f /etc/mq-prometheus/qm1.json
EOF
expect_failure bash "$installer" --uninstall --instance unmanaged
[[ -f /etc/systemd/system/mq-exporter-unmanaged.service ]]
rm -f /etc/systemd/system/mq-exporter-unmanaged.service

mkdir -p /usr/lib/systemd/system
: > /usr/lib/systemd/system/mq-exporter-rpmconflict.service
expect_failure bash "$installer" --uninstall --instance rpmconflict
[[ -e /usr/lib/systemd/system/mq-exporter-rpmconflict.service ]]
rm -f /usr/lib/systemd/system/mq-exporter-rpmconflict.service

mkdir -p /etc/systemd/system/mq-exporter-qm2.service.d
printf '[Service]\nExecStart=/usr/bin/true\n' > /etc/systemd/system/mq-exporter-qm2.service.d/override.conf
expect_failure bash "$installer" --uninstall --instance qm2
[[ -f /etc/systemd/system/mq-exporter-qm2.service && -f /opt/mq-exporter/qm2/identity ]]
printf '[Service]\nExecStart =\nExecStart = /usr/bin/sleep 3600\n' > /etc/systemd/system/mq-exporter-qm2.service.d/override.conf
expect_failure bash "$installer" --uninstall --instance qm2 --dry-run
[[ -f /etc/systemd/system/mq-exporter-qm2.service && -f /opt/mq-exporter/qm2/identity ]]
rm -rf /etc/systemd/system/mq-exporter-qm2.service.d

mkdir -p /etc/systemd/system/mq-exporter-.service.d
printf '[Service]\nExecStart =\nExecStart = /usr/bin/sleep 3600\n' > /etc/systemd/system/mq-exporter-.service.d/override.conf
expect_failure bash "$installer" --uninstall --instance qm2
[[ -f /etc/systemd/system/mq-exporter-qm2.service && -f /opt/mq-exporter/qm2/identity ]]
expect_failure bash "$installer" --uninstall --instance qm2 --dry-run
[[ -f /etc/systemd/system/mq-exporter-qm2.service && -f /opt/mq-exporter/qm2/identity ]]
rm -rf /etc/systemd/system/mq-exporter-.service.d

mkdir -p /etc/systemd/system/service.d
printf '[Service]\nExecStart=/usr/bin/sleep 3600\n' > /etc/systemd/system/service.d/override.conf
expect_failure bash "$installer" --uninstall --instance qm2
[[ -f /etc/systemd/system/mq-exporter-qm2.service && -f /opt/mq-exporter/qm2/identity ]]
expect_failure bash "$installer" --uninstall --instance qm2 --dry-run
[[ -f /etc/systemd/system/mq-exporter-qm2.service && -f /opt/mq-exporter/qm2/identity ]]
rm -rf /etc/systemd/system/service.d

# Dry-run previews removals and preserves everything on disk.
bash "$installer" --uninstall --instance qm1 --dry-run > /tmp/uninstall-dry-run.log
grep -Fq 'Dry run: no changes made.' /tmp/uninstall-dry-run.log
grep -Fq 'Would stop, disable and remove unit: /etc/systemd/system/mq-exporter-qm1.service' /tmp/uninstall-dry-run.log
grep -Fq 'Would preserve: /opt/mq-exporter/qm1/config.json' /tmp/uninstall-dry-run.log
[[ -f /etc/systemd/system/mq-exporter-qm1.service && -f /opt/mq-exporter/qm1/identity && -f /opt/mq-exporter/qm1/port ]]
[[ $(sha256sum "/opt/mq-exporter/qm1/$binary") == "$old" ]]

# Default uninstall removes unit/binaries/state, keeps config, and frees the port.
bash "$installer" --uninstall --instance qm2
[[ ! -e /etc/systemd/system/mq-exporter-qm2.service ]]
[[ ! -e /opt/mq-exporter/qm2/identity && ! -e /opt/mq-exporter/qm2/port && ! -e /opt/mq-exporter/qm2/variant && ! -e /opt/mq-exporter/qm2/release ]]
[[ ! -e "/opt/mq-exporter/qm2/$binary" && ! -e /opt/mq-exporter/qm2/mq-dist && ! -e /opt/mq-exporter/qm2/mq-config-check ]]
[[ -f /opt/mq-exporter/qm2/config.json ]]
bash "$installer" "${args[@]}" --instance qm4 --qmgr QM4 --port 9158

# Purge removes config, backups, and the empty instance directory.
bash "$installer" --uninstall --instance qm4 --purge
[[ ! -e /etc/systemd/system/mq-exporter-qm4.service && ! -e /opt/mq-exporter/qm4 ]]

# Uninstall must succeed even when the IBM MQ runtime is already absent.
mv /opt/mqm /opt/mqm.removed
bash "$installer" --uninstall --instance qm1
[[ ! -e /etc/systemd/system/mq-exporter-qm1.service && ! -e /opt/mq-exporter/qm1/port && ! -e /opt/mq-exporter/qm1/identity ]]
[[ -f /opt/mq-exporter/qm1/config.json ]]
compgen -G "/opt/mq-exporter/qm1/$binary.bak-*" >/dev/null
bash "$installer" --uninstall --root '/opt/mq exporter' --instance qm3 --purge
[[ ! -e '/opt/mq exporter/qm3' ]]
mv /opt/mqm.removed /opt/mqm
printf 'Linux installer integration: PASS; service commands mocked, no live MQ\n'

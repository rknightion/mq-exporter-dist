#!/usr/bin/env bash
# RHEL 8.10 / 9.x x86-64. Installs release bytes, never compiles or changes MQ.
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# Explicitly precede the loader cache, even when inherited LD_LIBRARY_PATH is empty.
# Do not change LD_PRELOAD or system loader configuration / monitoring injection.
system_tool() { LD_LIBRARY_PATH=/usr/lib64:/lib64 "$@"; }
selinux_active() { [[ -e /sys/fs/selinux/enforce ]]; }
restore_labels() {
  selinux_active || return 0
  # No recursion, forced contexts, custom policy or changes to IBM's runtime.
  system_tool restorecon -- "$@" || die 'SELinux label restoration failed; service not restarted'
}
# IBM's native RPM installation owns its top-level directory as mqm (mode 0555).
# Only that exact runtime directory may use this owner; ancestors and our own
# installation tree still require root. Mode checks below apply to both owners.
trusted_directory_owner() {
  local path=$1 owner=$2 mq_root=$3 mq_uid
  [[ $owner == 0 ]] && return 0
  [[ -n $mq_root && $path == "$mq_root" ]] || return 1
  mq_uid=$(id -u mqm 2>/dev/null) || return 1
  [[ $owner == "$mq_uid" ]]
}
exporter=prometheus # package default
version_pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(custom-)?[1-9][0-9]*)?(-rc\.[1-9][0-9]*)?$'
# Track follows the version: vX.Y.Z-custom-N is the QDEPTHHI-enhanced build.
version_track() { [[ $1 == *-custom-* ]] && printf custom || printf native; }
# Newest stable (non-rc) tag of a track from tag names on stdin. Distribution
# ordering, not SemVer: vX.Y.Z < vX.Y.Z-1 < vX.Y.Z-2 < vX.Y.(Z+1).
pick_latest() {
  local track=$1 tag best='' best_key='' key rev upstream a b c
  while IFS= read -r tag; do
    [[ $tag =~ $version_pattern && $tag != *-rc.* && $(version_track "$tag") == "$track" ]] || continue
    rev=0; [[ $tag =~ -([1-9][0-9]*)$ ]] && rev=${BASH_REMATCH[1]}
    upstream=${tag#v}; upstream=${upstream%%-*}
    IFS=. read -r a b c <<< "$upstream"
    key=$(printf '%09d%09d%09d%09d' "$a" "$b" "$c" "$rev")
    if [[ -z $best || $key > $best_key ]]; then best=$tag best_key=$key; fi
  done
  [[ -n $best ]] || return 1
  printf '%s\n' "$best"
}
# Published, non-prerelease release tags, newest pages first; drafts are never listed.
release_tags() {
  local page body
  for page in 1 2 3 4 5 6 7 8 9 10; do
    body=$(system_tool curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 60 \
      -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/rknightion/mq-exporter-dist/releases?per_page=100&page=$page") || return 1
    # Targets have no JSON parser. tag_name precedes prerelease in each release object and
    # nested objects carry neither key; a misparse fails closed or picks a tag that must
    # still match the grammar and pass checksum verification.
    awk '/^ *"tag_name": *"/ {t=$0; sub(/^ *"tag_name": *"/, "", t); sub(/".*/, "", t)} /^ *"prerelease": *false/ && t != "" {print t; t=""} /^ *"prerelease": *true/ {t=""}' <<< "$body"
    grep -q '"tag_name"' <<< "$body" || break
  done
}
latest_release() {
  local tags
  tags=$(release_tags) || die 'cannot list releases; pass --version'
  pick_latest "$1" <<< "$tags" || die "no published $1 release found; pass --version"
}
select_exporter() {
  case "$exporter:$variant" in
    prometheus:native) binary=mq_prometheus; prefix='mq-exporter-dist';;
    prometheus:custom) binary=mq_prometheus_custom; prefix='mq-exporter-dist-custom';;
    otel:native) binary=mq_otel; prefix='mq-otel-dist';;
    otel:custom) die 'the custom variant is only available for the Prometheus exporter';;
    *) die 'exporter must be prometheus or otel';;
  esac
}
verify_archive() (
  local archive=$1 checksums=$2 version=$3 scratch asset expected actual
  [[ $version =~ $version_pattern ]] || die 'invalid version'
  [[ -f $archive && -f $checksums ]] || die 'archive and checksum file required'
  asset=$prefix-$version-linux-amd64.tar.gz
  expected=$(awk -v n="$asset" '$2==n {print $1}' "$checksums")
  [[ $expected =~ ^[a-fA-F0-9]{64}$ ]] || die 'checksum missing or duplicated'
  expected=$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')
  if command -v sha256sum >/dev/null; then actual=$(sha256sum "$archive"); else actual=$(shasum -a 256 "$archive"); fi
  [[ ${actual%% *} == "$expected" ]] || die 'archive checksum mismatch'
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/mq-exporter-verify.XXXXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  tar -tzf "$archive" > "$scratch/names"
  tar -tvzf "$archive" > "$scratch/types"
  [[ $(wc -l < "$scratch/names") -eq 11 ]] || die 'unexpected archive file count'
  [[ $(sort -u "$scratch/names" | wc -l) -eq 11 ]] || die 'duplicate archive entries'
  while IFS= read -r name; do
    case "$name" in "$binary"|mq-config-check|mq-dist|install.sh|update.sh|diagnose.sh|LICENSE|THIRD-PARTY-NOTICES.txt|build-metadata.json|known-releases.json|sbom.cdx.json) ;; *) die 'unexpected archive path';; esac
  done < "$scratch/names"
  while IFS= read -r entry; do [[ ${entry:0:1} == - ]] || die 'archive links and special files forbidden'; done < "$scratch/types"
)
if [[ ${1:-} == --pick-latest ]]; then
  (($#==2)) || die '--pick-latest native|custom (tag names on stdin)'
  pick_latest "$2"; exit
fi
if [[ ${1:-} == --verify-archive ]]; then
  (($#==4 || $#==5)) || die '--verify-archive ARCHIVE CHECKSUMS VERSION [prometheus|otel]'
  exporter=${5:-$exporter}; variant=$(version_track "$4"); select_exporter
  verify_archive "$2" "$3" "$4"
  printf 'Archive integrity and layout: PASS (no executable run)\n'
  exit 0
fi
usage() {
  printf '%s\n' 'install.sh --version vX.Y.Z[-rc.N] --instance qm1 --qmgr QM1 --service-user mqmon' \
    '  install.sh --uninstall --instance qm1 [--root /opt/mq-exporter] [--purge] [--dry-run]' \
    '  --instance is a local lowercase service label, not an MQ identifier (for example qm1)' \
    '  [--archive FILE --checksums FILE] [--mq-path /opt/mqm] [--root /opt/mq-exporter]' \
    '  [--port 9157] [--queues APP.*,!SYSTEM.*,!AMQ.*] [--channels *]' \
    '  [--exporter prometheus|otel] [--otlp-endpoint https://otel.example.com:4318] [--otlp-insecure]' \
    '  [--mode bindings|client --channel NAME --conn-name mq.example.com(1414)]' \
    '  [--ccdt URL] [--user MQUSER --password-file FILE]' \
    '  [--custom | --native | --variant native|custom] [--change-variant] [--allow-downgrade]' \
    '  [--replace-config] [--repoint] [--no-start] [--preflight-only] [--list-qmgrs]' \
    '  vX.Y.Z-N installs the upstream-native build; vX.Y.Z-custom-N the QDEPTHHI-enhanced build.' \
    '  Without --version, the newest published release of the chosen variant is downloaded.'
}
validate_path() {
  local p=$1 option=$2 mq_owner_path=${3:-} ancestor perm
  [[ $p == /* && $p != / && $p != *..* && $p =~ ^[a-zA-Z0-9/\ ._()-]+$ ]] || die "unsafe installation path ($option)"
  case "$p" in /home/*|/root/*|/tmp/*|/var/tmp/*) die "path is hidden by service sandbox: $p";; esac
  [[ $(realpath -m "$p") == "$p" ]] || die "noncanonical or symlinked path: $p"
  ancestor=$p
  while [[ $ancestor != / ]]; do
    if [[ -e $ancestor ]]; then
      trusted_directory_owner "$ancestor" "$(stat -c %u "$ancestor")" "$mq_owner_path" || die "installation ancestors must be root-owned (MQ runtime may be mqm-owned): $ancestor"
      perm=$(stat -c %a "$ancestor"); (( (8#$perm & 0022) == 0 )) || die "installation ancestor is group/world writable: $ancestor"
    fi
    ancestor=$(dirname "$ancestor")
  done
}
acquire_host_lock() {
  local host_lock=/run/lock/mq-exporter.lock
  [[ -d /run/lock && ! -L /run/lock ]] || mkdir -m 755 /run/lock
  [[ ! -L $host_lock ]] || die 'host lock must not be a symlink'
  if [[ ${MQ_EXPORTER_LOCK_FD:-} == 8 && -e /proc/self/fd/8 ]]; then
    [[ $(stat -L -c %d:%i /proc/self/fd/8) == $(stat -c %d:%i "$host_lock") ]] || die 'inherited lock descriptor is not the host lock'
  else
    exec 8>"$host_lock"
  fi
  flock -n 8 || die 'another installer or updater is active'
}
systemd_execstart_lines() {
  local file=$1 line trimmed logical='' in_cont=0 val
  local exec_re='^ExecStart[[:space:]]*=(.*)$'
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    trimmed=${line#"${line%%[![:space:]]*}"}
    if [[ -z $trimmed || $trimmed == \#* || $trimmed == \;* ]]; then
      continue
    fi
    if ((in_cont)); then
      logical+=" $trimmed"
    else
      logical=$trimmed
    fi
    if [[ $line == *\\ ]]; then
      logical=${logical%\\}
      in_cont=1
      continue
    fi
    in_cont=0
    if [[ $logical =~ $exec_re ]]; then
      val=${BASH_REMATCH[1]}
      val=${val#"${val%%[![:space:]]*}"}
      val=${val%"${val##*[![:space:]]}"}
      printf '%s\n' "$val"
    fi
    logical=''
  done < "$file"
  if ((in_cont)) && [[ $logical =~ $exec_re ]]; then
    val=${BASH_REMATCH[1]}
    val=${val#"${val%%[![:space:]]*}"}
    val=${val%"${val##*[![:space:]]}"}
    printf '%s\n' "$val"
  fi
}
systemd_dropin_dirs() {
  local unit=$1 type stem base rest part prefix='' dir seen=$'\n'
  local -a dirs=()
  [[ $unit == *.* ]] || return 1
  type=${unit##*.}
  stem=${unit%.*}
  dirs+=("$type.d")
  seen+=$type.d$'\n'
  if [[ $stem == *@* ]]; then
    base=${stem%%@*}
  else
    base=$stem
  fi
  rest=$base
  while [[ $rest == *-* ]]; do
    part=${rest%%-*}
    prefix+=$part-
    rest=${rest#*-}
    dir=$prefix.$type.d
    if [[ $seen != *$'\n'"$dir"$'\n'* ]]; then
      dirs+=("$dir")
      seen+=$dir$'\n'
    fi
  done
  if [[ $stem == *@* && $stem != "$base@" ]]; then
    dir=$base@.$type.d
    if [[ $seen != *$'\n'"$dir"$'\n'* ]]; then
      dirs+=("$dir")
      seen+=$dir$'\n'
    fi
  fi
  dir=$unit.d
  if [[ $seen != *$'\n'"$dir"$'\n'* ]]; then
    dirs+=("$dir")
  fi
  printf '%s\n' "${dirs[@]}"
}
systemd_check_dropins() {
  local unit=$1 root_prefix=${2:-}
  local had_nullglob=0 search_dir rel_dirs_out rel_dir conf dropin_exec key seen=$'\n'
  local -a rel_dirs=()
  root_prefix=${root_prefix%/}
  rel_dirs_out=$(systemd_dropin_dirs "$unit") || return 1
  while IFS= read -r rel_dir; do
    [[ -n $rel_dir ]] && rel_dirs+=("$rel_dir")
  done <<< "$rel_dirs_out"
  shopt -q nullglob && had_nullglob=1
  shopt -s nullglob
  for search_dir in \
    "$root_prefix/etc/systemd/system" \
    "$root_prefix/run/systemd/system" \
    "$root_prefix/usr/local/lib/systemd/system" \
    "$root_prefix/usr/lib/systemd/system" \
    "$root_prefix/lib/systemd/system"; do
    for rel_dir in "${rel_dirs[@]}"; do
      for conf in "$search_dir/$rel_dir"/*.conf; do
        key=$rel_dir/${conf##*/}
        if [[ $seen == *$'\n'"$key"$'\n'* ]]; then
          continue
        fi
        seen+=$key$'\n'
        if [[ -L $conf && $(realpath "$conf" 2>/dev/null || true) == /dev/null ]]; then
          continue
        fi
        if [[ ! -f $conf || ! -r $conf ]]; then
          ((had_nullglob)) || shopt -u nullglob
          die "unit drop-in unreadable: $conf"
        fi
        dropin_exec=$(systemd_execstart_lines "$conf" && printf x)
        if [[ $dropin_exec != x ]]; then
          ((had_nullglob)) || shopt -u nullglob
          die "unit has an ExecStart drop-in; not managed solely by this installer: $conf"
        fi
      done
    done
  done
  ((had_nullglob)) || shopt -u nullglob
}
uninstall_instance() {
  local dest unit unit_path perm dir unit_exec exec_count=0 exec_line=''
  local exec_pattern='^"([^"]+)/(mq_prometheus|mq_prometheus_custom|mq_otel)" -f "([^"]+)/config\.json"$'
  local -a id_fields=() remove_files=() preserve_files=() unexpected_files=()
  local host_lock=/run/lock/mq-exporter.lock has_unit=0 f base dropin_dir=''
  [[ -n $instance ]] || die '--instance required with --uninstall'
  [[ $instance =~ ^[a-z][a-z0-9-]{0,39}$ ]] || die 'instance must be a local lowercase service label, not an MQ identifier; use --instance qm1 (letters, digits and hyphens; maximum 40 characters)'
  [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'Linux x86-64 required'
  ((EUID==0)) || die 'run uninstallation as root'
  command -v systemctl >/dev/null || die 'systemd required'
  command -v flock >/dev/null || die 'flock required'
  validate_path "$root" --root
  dest=$root/$instance
  unit=mq-exporter-$instance.service
  unit_path=/etc/systemd/system/$unit
  [[ $(realpath -m "$dest") == "$dest" ]] || die "symlinked instance directory: $dest"
  [[ ! -L $dest ]] || die "symlinked instance directory: $dest"
  if [[ -e $dest ]]; then
    [[ -d $dest && $(stat -c %u "$dest") == 0 ]] || die "instance directory must be root-owned: $dest"
    perm=$(stat -c %a "$dest"); (( (8#$perm & 0022) == 0 )) || die "instance directory must not be group/world writable: $dest"
  fi
  if ((dry_run)); then
    if [[ -e $host_lock ]]; then
      [[ ! -L $host_lock ]] || die 'host lock must not be a symlink'
      exec 8<"$host_lock"
      flock -n 8 || die 'another installer or updater is active'
    fi
    if [[ -e $root/.install.lock ]]; then
      [[ ! -L $root/.install.lock ]] || die 'install lock must not be a symlink'
      exec 9<"$root/.install.lock"
      flock -n 9 || die 'another installer is active'
    fi
  else
    acquire_host_lock
    if [[ -d $root ]]; then
      [[ ! -L $root/.install.lock ]] || die 'install lock must not be a symlink'
      exec 9>"$root/.install.lock"
      flock -n 9 || die 'another installer is active'
    fi
  fi
  for dir in /run/systemd/system /usr/local/lib/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
    if [[ -e $dir/$unit || -L $dir/$unit ]]; then
      die "unit exists outside installer directory: $dir/$unit"
    fi
  done
  if [[ -e $unit_path || -L $unit_path ]]; then
    has_unit=1
    [[ -f $unit_path && ! -L $unit_path && $(stat -c %u "$unit_path") == 0 ]] || die "unit file rejected: $unit_path"
    perm=$(stat -c %a "$unit_path"); (( (8#$perm & 0022) == 0 )) || die "unit file is group/world writable: $unit_path"
    [[ $(realpath -m "$unit_path") == "$unit_path" ]] || die "noncanonical unit path: $unit_path"
    [[ -e $dest/identity ]] || die "unit exists outside this installer: $unit_path"
    unit_exec=$(systemd_execstart_lines "$unit_path" && printf x)
    unit_exec=${unit_exec%x}
    if [[ -n $unit_exec ]]; then
      unit_exec=${unit_exec%$'\n'}
      if [[ $unit_exec == *$'\n'* ]]; then
        die "unit does not have exactly one ExecStart: $unit_path"
      fi
      exec_line=$unit_exec
      exec_count=1
    fi
    ((exec_count == 1)) || die "unit does not have exactly one ExecStart: $unit_path"
    if [[ ! $exec_line =~ $exec_pattern ]] ||
       [[ ${BASH_REMATCH[1]} != "$dest" || ${BASH_REMATCH[3]} != "$dest" ]]; then
      die "unit is not managed for instance directory $dest: $unit_path"
    fi
    systemd_check_dropins "$unit"
  elif [[ ! -e $dest/identity && ! -L $dest/identity ]]; then
    die "instance $instance is not managed or not installed under $root"
  fi
  [[ -f $dest/identity && ! -L $dest/identity && $(stat -c %u "$dest/identity") == 0 ]] || die "identity record rejected: $dest/identity"
  perm=$(stat -c %a "$dest/identity"); (( (8#$perm & 0022) == 0 )) || die "identity record is group/world writable: $dest/identity"
  mapfile -t id_fields < "$dest/identity"
  ((${#id_fields[@]} >= 8)) || die "identity record incomplete: $dest/identity"
  for base in mq_prometheus mq_prometheus_custom mq_otel mq-config-check mq-dist identity port variant release; do
    f=$dest/$base
    if [[ -e $f || -L $f ]]; then
      [[ -f $f && ! -L $f ]] || die "expected regular file: $f"
      remove_files+=("$f")
    fi
  done
  shopt -s nullglob
  for f in "$dest/config.json" "$dest"/*.bak-*; do
    [[ -e $f || -L $f ]] || continue
    [[ -f $f && ! -L $f ]] || die "expected regular file: $f"
    if ((purge)); then remove_files+=("$f"); else preserve_files+=("$f"); fi
  done
  if ((purge)) && [[ -d $dest ]]; then
    for f in "$dest"/* "$dest"/.[!.]* "$dest"/..?*; do
      [[ -e $f || -L $f ]] || continue
      base=${f##*/}
      case "$base" in
        mq_prometheus|mq_prometheus_custom|mq_otel|mq-config-check|mq-dist|identity|port|variant|release|config.json|*.bak-*) ;;
        *) unexpected_files+=("$f");;
      esac
    done
  fi
  shopt -u nullglob
  if [[ -d /etc/systemd/system/$unit.d ]]; then dropin_dir=/etc/systemd/system/$unit.d; fi
  if ((dry_run)); then
    if ((has_unit)); then printf 'Would stop, disable and remove unit: %s\n' "$unit_path"; fi
    for f in "${remove_files[@]}"; do printf 'Would remove: %s\n' "$f"; done
    for f in "${preserve_files[@]}"; do printf 'Would preserve: %s\n' "$f"; done
    if ((purge)) && [[ -d $dest ]]; then
      if ((${#unexpected_files[@]} == 0)); then printf 'Would remove empty directory: %s\n' "$dest"
      else printf 'Would preserve non-empty directory (unexpected files remain): %s\n' "$dest"; fi
    fi
    if [[ -n $dropin_dir ]]; then printf 'Note: unit drop-in directory preserved: %s\n' "$dropin_dir"; fi
    printf 'Dry run: no changes made.\n'
    return 0
  fi
  if ((has_unit)); then
    systemctl stop "$unit"
    systemctl disable "$unit" >/dev/null 2>&1 || true
    rm -f -- "$unit_path"
    systemctl daemon-reload
    systemctl reset-failed "$unit" 2>/dev/null || true
  fi
  for f in "${remove_files[@]}"; do rm -f -- "$f"; done
  if ((purge)) && [[ -d $dest ]]; then
    if ! rmdir -- "$dest" 2>/dev/null; then
      printf 'Preserved non-empty directory (unexpected files remain): %s\n' "$dest"
    fi
  fi
  if [[ -n $dropin_dir ]]; then printf 'Note: unit drop-in directory preserved: %s\n' "$dropin_dir"; fi
  if ((purge)); then
    printf 'Uninstalled and purged instance %s.\n' "$instance"
  else
    printf 'Uninstalled instance %s (configuration preserved in %s).\n' "$instance" "$dest"
  fi
}
version='' instance='' qmgr='' account='' archive='' checksums='' mq=/opt/mqm root=/opt/mq-exporter
port=9157 queues='APP.*,!SYSTEM.*,!AMQ.*' channels='*' mode=bindings channel='' conn='' ccdt='' user='' password=''
replace=0 repoint=0 start=1 list=0
endpoint='' insecure=0 variant='' change_variant=0 allow_downgrade=0 preflight_only=0
uninstall=0 purge=0 dry_run=0 install_only_flags=()
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0;;
    --uninstall) uninstall=1; shift; continue;;
    --purge) purge=1; shift; continue;;
    --dry-run) dry_run=1; shift; continue;;
    --replace-config) replace=1; install_only_flags+=("$1"); shift; continue;;
    --repoint) repoint=1; install_only_flags+=("$1"); shift; continue;;
    --no-start) start=0; install_only_flags+=("$1"); shift; continue;;
    --list-qmgrs) list=1; install_only_flags+=("$1"); shift; continue;;
    --otlp-insecure) insecure=1; install_only_flags+=("$1"); shift; continue;;
    --change-variant) change_variant=1; install_only_flags+=("$1"); shift; continue;;
    --allow-downgrade) allow_downgrade=1; install_only_flags+=("$1"); shift; continue;;
    --preflight-only) preflight_only=1; install_only_flags+=("$1"); shift; continue;;
    --custom|--native)
      [[ -z $variant || $variant == "${1#--}" ]] || die 'choose one of --custom and --native'
      variant=${1#--}; install_only_flags+=("$1"); shift; continue;;
  esac
  (($# >= 2)) || die 'option requires a value'
  case "$1" in
    --version) version=$2; install_only_flags+=("$1");;
    --instance) instance=$2;;
    --qmgr) qmgr=$2; install_only_flags+=("$1");;
    --service-user) account=$2; install_only_flags+=("$1");;
    --archive) archive=$2; install_only_flags+=("$1");;
    --checksums) checksums=$2; install_only_flags+=("$1");;
    --mq-path) mq=$2; install_only_flags+=("$1");;
    --root) root=$2;;
    --port) port=$2; install_only_flags+=("$1");;
    --queues) queues=$2; install_only_flags+=("$1");;
    --channels) channels=$2; install_only_flags+=("$1");;
    --mode) mode=$2; install_only_flags+=("$1");;
    --exporter) exporter=$2; install_only_flags+=("$1");;
    --otlp-endpoint) endpoint=$2; install_only_flags+=("$1");;
    --variant) [[ -z $variant || $variant == "$2" ]] || die 'conflicting variant options'; variant=$2; install_only_flags+=("$1");;
    --channel) channel=$2; install_only_flags+=("$1");;
    --conn-name) conn=$2; install_only_flags+=("$1");;
    --ccdt) ccdt=$2; install_only_flags+=("$1");;
    --user) user=$2; install_only_flags+=("$1");;
    --password-file) password=$2; install_only_flags+=("$1");;
    *) die 'unknown option';;
  esac
  shift 2
done
if ((uninstall)); then
  ((${#install_only_flags[@]} == 0)) || die "options cannot be used with --uninstall: ${install_only_flags[*]}"
  uninstall_instance
  exit 0
fi
((!purge)) || die '--purge requires --uninstall'
((!dry_run)) || die '--dry-run requires --uninstall'
if ((list)); then exec "$mq/bin/dspmq" -o installation; fi
if [[ -z $version ]]; then
  [[ -z $archive ]] || die 'offline installation requires an explicit --version'
  version=$(latest_release "${variant:-native}")
  printf 'Latest published %s release: %s\n' "${variant:-native}" "$version"
fi
[[ $version =~ $version_pattern ]] || die 'invalid version'
track=$(version_track "$version")
[[ -z $variant || $variant == "$track" ]] || die "variant $variant does not match version $version; use a vX.Y.Z-custom-N version for the custom variant"
variant=$track
select_exporter
if [[ $exporter == otel ]]; then
  [[ -n $endpoint ]] || die 'OTLP endpoint required'
  port=0
elif [[ -n $endpoint || $insecure == 1 ]]; then die 'OTLP settings require otel exporter'; fi
[[ $instance =~ ^[a-z][a-z0-9-]{0,39}$ ]] || die 'instance must be a local lowercase service label, not an MQ identifier; use --instance qm1 (letters, digits and hyphens; maximum 40 characters)'
[[ $account =~ ^[a-z_][a-z0-9_-]*$ ]] || die 'existing service account required'
[[ $qmgr =~ ^[A-Za-z0-9._/%]{1,48}$ ]] || die 'invalid queue manager'
if [[ $exporter == prometheus ]]; then
  if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || ((port>65535)); then die 'port must be 1..65535'; fi
fi
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'Linux x86-64 required'
glibc=$(system_tool getconf GNU_LIBC_VERSION)
if [[ $glibc != 'glibc 2.28' && $glibc != 'glibc 2.34' ]]; then
  [[ $glibc =~ ^glibc\ [0-9]{1,3}\.[0-9]{1,3}$ ]] || glibc=unknown
  die "initial targets require glibc 2.28 or 2.34; detected: $glibc"
fi
((EUID==0)) || die 'run installation as root'
id "$account" >/dev/null 2>&1 || die 'service account does not exist'
if selinux_active; then
  command -v restorecon >/dev/null || die 'SELinux requires restorecon (policycoreutils)'
fi
[[ $(id -u "$account") != 0 ]] || die 'service account must not be root'
validate_path "$root" --root
validate_path "$mq" --mq-path "$mq"
[[ -r $mq/lib64/libmqm_r.so ]] || die "existing 64-bit MQ runtime missing: $mq/lib64/libmqm_r.so"
mqversion=$(env LD_LIBRARY_PATH="$mq/lib64:/usr/lib64:/lib64" "$mq/bin/dspmqver" -f 2 2>/dev/null) || die "MQ runtime version unavailable: $mq/bin/dspmqver"
mqversion=$(awk '$1=="Version:" {print $2}' <<< "$mqversion")
if [[ ! $mqversion =~ ^(9\.([3-9]|[1-9][0-9]+)|[1-9][0-9]+\.[0-9]+)\.[0-9]+(\.[0-9]+)?$ ]]; then
  [[ $mqversion =~ ^[0-9]{1,9}(\.[0-9]{1,9}){1,3}$ ]] || mqversion=unknown
  die "MQ 9.3.0 or newer required; detected: $mqversion ($mq/bin/dspmqver)"
fi
command -v systemctl >/dev/null || die 'systemd required'
command -v runuser >/dev/null || die 'runuser required'
if [[ -n $password ]]; then
  case "$password" in /home/*|/root/*|/tmp/*|/var/tmp/*) die 'password path is hidden by service sandbox';; esac
  [[ -f $password && ! -L $password ]] || die 'password file missing or symlinked'
  perm=$(stat -c %a "$password"); (( (8#$perm & 0077) == 0 )) || die 'password file must be owner-only'
  runuser -u "$account" -- test -r "$password" || die 'service cannot read password file'
fi
dest=$root/$instance
unit=mq-exporter-$instance.service
[[ $(realpath -m "$dest") == "$dest" ]] || die "symlinked instance directory: $dest"
if [[ -e $dest ]]; then
  [[ -d $dest && $(stat -c %u "$dest") == 0 ]] || die "instance directory must be root-owned: $dest"
  perm=$(stat -c %a "$dest"); (( (8#$perm & 0022) == 0 )) || die "instance directory must not be group/world writable: $dest"
fi
[[ ! -e /etc/systemd/system/$unit || -f $dest/identity ]] || die "unit exists outside this installer: /etc/systemd/system/$unit"
port_owner() {
  local dir=${1%/port} owner
  owner=${dir##*/}
  [[ $owner =~ ^[a-z][a-z0-9-]{0,39}$ ]] || owner=unknown
  printf '%s' "$owner"
}
if [[ -d $root && $exporter == prometheus ]]; then
  for p in "$root"/*/port; do
    [[ -f $p && $p != "$dest/port" ]] || continue
    [[ $(<"$p") != "$port" ]] || die "port already reserved by another instance: $(port_owner "$p")"
  done
fi
scratch=$(mktemp -d /var/tmp/mq-exporter-install.XXXXXXXX)
# Only the uniquely created directory belongs to this invocation.
trap 'rm -rf -- "$scratch"' EXIT
asset=$prefix-$version-linux-amd64.tar.gz
if [[ -z $archive ]]; then
  [[ -z $checksums ]] || die 'checksums requires archive'
  base=https://github.com/rknightion/mq-exporter-dist/releases/download/$version
  system_tool curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 600 "$base/$asset" -o "$scratch/$asset"
  system_tool curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 120 "$base/SHA256SUMS" -o "$scratch/SHA256SUMS"
  archive=$scratch/$asset; checksums=$scratch/SHA256SUMS
fi
if [[ $archive != "$scratch/$asset" ]]; then
  cp -- "$archive" "$scratch/$asset"
  archive=$scratch/$asset
fi
verify_archive "$archive" "$checksums" "$version"
mkdir "$scratch/payload"
tar -xzf "$archive" --no-same-owner --no-same-permissions -C "$scratch/payload"
helper=$scratch/payload/mq-dist
chmod 755 "$helper" "$scratch/payload/$binary" "$scratch/payload/mq-config-check"
"$helper" inspect "$scratch/payload/$binary"
"$helper" metadata "$scratch/payload/build-metadata.json" "$version" linux-amd64
extra=()
if [[ $exporter == otel ]]; then extra=(--exporter otel --otlp-endpoint "$endpoint" "--otlp-insecure=$([[ $insecure == 1 ]] && printf true || printf false)"); fi
"$helper" config "${extra[@]}" --qmgr "$qmgr" --port "$port" --queues "$queues" --channels "$channels" --mode "$mode" --channel "$channel" --conn-name "$conn" --ccdt "$ccdt" --user "$user" --password-file "$password" > "$scratch/config.json"
for value in "$qmgr" "$port" "$account" "$mq" "$mode" "$channel" "$conn" "$ccdt"; do
  [[ $value != *$'\n'* && $value != *$'\r'* ]] || die 'control character in identity'
  printf '%s\n' "$value"
done > "$scratch/identity"
# Keep the legacy Prometheus identity byte-for-byte compatible.
if [[ $exporter == otel ]]; then printf '%s\n' otel "$endpoint" "$insecure" >> "$scratch/identity"; fi
identity_changes() {
  # The identity is positional; report only the names, never the stored values.
  local fields=(qmgr port account mq mode channel connName ccdt exporter endpoint insecure)
  local installed=() candidate=() changed=() i
  if ! mapfile -t -n "${#fields[@]}" installed 2>/dev/null < "$dest/identity"; then
    printf 'unreadable identity record'; return
  fi
  mapfile -t candidate < "$scratch/identity"
  for i in "${!fields[@]}"; do
    if [[ ${installed[i]+x}${installed[i]-} != "${candidate[i]+x}${candidate[i]-}" ]]; then changed+=("${fields[i]}"); fi
  done
  printf '%s' "${changed[*]:-record format}"
}
if [[ -e $dest/identity ]] && ! cmp -s "$dest/identity" "$scratch/identity"; then
  ((repoint && replace)) || die "instance identity differs; explicit --repoint --replace-config required; differing fields: $(identity_changes)"
fi
config=$scratch/config.json
if [[ -e $dest/config.json && $replace == 0 ]]; then config=$dest/config.json; fi
"$helper" same-identity "$scratch/config.json" "$config"
loader_stderr_tail() {
  local file=$1 line detail LC_ALL=C
  local library_error='^error while loading shared libraries: ([^[:cntrl:]]*/)?([A-Za-z0-9_.+-]{1,128}\.so(\.[A-Za-z0-9_.+-]{1,32})?: (cannot open shared object file: (No such file or directory|Permission denied)|wrong ELF class: ELFCLASS(32|64)|invalid ELF header|file too short))$'
  local symbol_error='^symbol lookup error: [^[:cntrl:]]+: (undefined symbol: [A-Za-z_][A-Za-z0-9_]{0,127})$'
  local version_error="^[^[:cntrl:]]+: (version \`[A-Za-z][A-Za-z0-9_.]{0,63}' not found)$"
  # Keep only recognised loader diagnostics, not application logs, paths from
  # stderr, or loader tracing (which can include environment values).
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == "$file: "* ]] || continue
    detail=${line#"$file: "}
    if [[ $detail =~ $library_error ]]; then
      printf 'error while loading shared libraries: %s\n' "${BASH_REMATCH[2]}"
    elif [[ $detail =~ $symbol_error || ( $detail == *" (required by $file)" && ${detail%" (required by $file)"} =~ $version_error ) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
    fi
  done < "$scratch/loader.stderr" | tail -n 4
}
smoke_binary=$scratch/payload/$binary
# The pipeline drains stderr but retains only its last 4 KiB in private scratch.
if ! { env LC_ALL=C LD_BIND_NOW=1 LD_LIBRARY_PATH="$mq/lib64:/usr/lib64:/lib64" timeout 20 "$smoke_binary" --help >/dev/null; } |& tail -c 4096 > "$scratch/loader.stderr"; then
  detail=$(loader_stderr_tail "$smoke_binary")
  die "exporter load/smoke check failed ($smoke_binary; MQ runtime: $mq)${detail:+; loader stderr: $detail}"
fi
# The reader must run as the intended service user, with no inherited MQ overrides.
chmod 755 "$scratch" "$scratch/payload"
chown "$account" "$scratch/config.json"; chmod 600 "$scratch/config.json"
runuser -u "$account" -- env -i PATH=/usr/bin:/bin LD_BIND_NOW=1 LD_LIBRARY_PATH="$mq/lib64:/usr/lib64:/lib64" timeout 20 "$scratch/payload/mq-config-check" -f "$config" || die 'upstream configuration validation failed'
# Installs without a variant record predate the custom track and are native.
check_release() {
  local current_variant=native current_version=''
  if [[ -e $dest/variant ]]; then
    [[ -f $dest/variant && ! -L $dest/variant ]] || die 'variant record must be a regular file'
    current_variant=$(<"$dest/variant")
  fi
  if [[ -e $dest/release ]]; then
    [[ -f $dest/release && ! -L $dest/release ]] || die 'release record must be a regular file'
    current_version=$(head -n 1 "$dest/release")
  fi
  if [[ -e $dest/identity && $current_variant != "$variant" ]] && ((!change_variant)); then
    die "instance runs the $current_variant variant; explicit --change-variant required"
  fi
  if [[ -n $current_version && $current_variant == "$variant" ]]; then
    [[ $current_version =~ $version_pattern ]] || die 'recorded release version is invalid'
    if [[ $("$helper" version compare "$current_version" "$version") == 1 ]] && ((!allow_downgrade)); then
      die "instance has $current_version; explicit --allow-downgrade required"
    fi
  fi
}
check_release
if ((preflight_only)); then
  # Port and identity are rechecked under the lock during the real run.
  printf 'Preflight %s %s instance %s: PASS (no changes made)\n' "$version" "$variant" "$instance"
  exit 0
fi
# One host-wide lock covers installers and the multi-instance updater. An updater
# passes its locked descriptor as fd 8; flock on a shared description succeeds.
acquire_host_lock
mkdir -p "$dest"
chmod 755 "$root" "$dest"
exec 9>"$root/.install.lock"
flock -n 9 || die 'another installer is active'
# Recheck reservations after obtaining the install lock.
for p in "$root"/*/port; do
  [[ -f $p && $p != "$dest/port" ]] || continue
  [[ $exporter == otel || $(<"$p") != "$port" ]] || die "port reserved by another instance: $(port_owner "$p")"
done
if [[ -e $dest/identity ]] && ! cmp -s "$dest/identity" "$scratch/identity"; then
  ((repoint && replace)) || die "instance changed during preflight; differing fields: $(identity_changes)"
fi
check_release
for name in "$binary" mq-config-check mq-dist; do "$helper" replace "$scratch/payload/$name" "$dest/$name"; done
if [[ ! -e $dest/config.json || $replace == 1 ]]; then
  "$helper" replace "$scratch/config.json" "$dest/config.json"
  chown "$account" "$dest/config.json"; chmod 600 "$dest/config.json"
fi
"$helper" replace "$scratch/identity" "$dest/identity"
printf '%s\n' "$port" > "$scratch/port"
"$helper" replace "$scratch/port" "$dest/port"
printf '%s\n' "$variant" > "$scratch/variant"
"$helper" replace "$scratch/variant" "$dest/variant"
sum=$(sha256sum "$dest/$binary")
printf '%s\n' "$version" "$exporter" "$variant" "$binary" "${sum%% *}" > "$scratch/release"
"$helper" replace "$scratch/release" "$dest/release"
cat > "$scratch/$unit" <<EOF
[Unit]
Description=IBM MQ exporter instance $instance (community distribution)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=$account
ExecStart="$dest/$binary" -f "$dest/config.json"
Environment="LD_LIBRARY_PATH=$mq/lib64:/usr/lib64:/lib64"
Restart=on-failure
RestartSec=15s
UMask=0077
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=-/var/mqm
ProtectHome=true
# MQ local bindings may require the host IPC namespace and shared /tmp.
PrivateTmp=false
# EL8 systemd uses the host IPC namespace by default.

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$scratch/$unit"
systemd-analyze verify "$scratch/$unit" || die 'unit validation failed'
"$helper" replace "$scratch/$unit" "/etc/systemd/system/$unit"
restore_labels "$root" "$dest" "$dest/$binary" "$dest/mq-config-check" "$dest/mq-dist" "$dest/config.json" "$dest/identity" "$dest/port" "$dest/variant" "$dest/release" "/etc/systemd/system/$unit"
systemctl daemon-reload
systemctl enable "$unit"
if ((start)); then systemctl restart "$unit"; fi
printf 'Installed %s (%s variant), instance %s. Connection and queue coverage are not yet verified.\n' "$version" "$variant" "$instance"
if [[ $exporter == prometheus ]]; then
  printf 'Check: "%s/mq-dist" health --qmgr "%s" --url "http://127.0.0.1:%s/metrics"\n' "$dest" "$qmgr" "$port"
else printf 'Verify queue-manager attributes and queue metrics at your OTLP receiver; no HTTP health listener is provided.\n'; fi

#!/usr/bin/env bash
# Exercises docker-compose-cold-migration.sh without a Docker daemon.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=${ROOT}/docker-compose-cold-migration.sh
FAKE_BIN=${ROOT}/tests/fake-bin
PATH_SYSTEM=/usr/sbin:/usr/bin:/sbin:/bin

CASE=
WORK=
STATE=
LOG=
OUT=
ERR=
DEST=
LISTENER=
FAKE_HEALTH=healthy
MIGRATE_MATCH=
MIGRATE_SSH_TARGET=
MIGRATE_DEST_PROJECT=
MIGRATE_HEALTH_TIMEOUT=12
RC=0

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  if [[ -n "${OUT:-}" && -f "$OUT" ]]; then
    printf '%s\n' '--- stdout ---' >&2
    cat "$OUT" >&2
  fi
  if [[ -n "${ERR:-}" && -f "$ERR" ]]; then
    printf '%s\n' '--- stderr ---' >&2
    cat "$ERR" >&2
  fi
  if [[ -n "${LOG:-}" && -f "$LOG" ]]; then
    printf '%s\n' '--- docker log ---' >&2
    cat "$LOG" >&2 || true
  fi
  exit 1
}

cleanup() {
  if [[ -n "${LISTENER:-}" ]]; then
    kill "$LISTENER" >/dev/null 2>&1 || true
    wait "$LISTENER" >/dev/null 2>&1 || true
    LISTENER=
  fi
  if [[ -n "${CASE:-}" ]]; then
    sudo rm -rf /var/backups/docker-compose-migration-"${CASE}"-* >/dev/null 2>&1 || true
    sudo rm -f /var/lock/docker-compose-migration-"${CASE}".lock >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

new_case() {
  cleanup
  CASE=$1
  WORK=$(mktemp -d)
  STATE=${WORK}/state
  LOG=${WORK}/docker.log
  OUT=${WORK}/out
  ERR=${WORK}/err
  DEST=${WORK}/dest
  FAKE_HEALTH=healthy
  FAKE_STATE_SEQ=
  MIGRATE_MATCH=
  MIGRATE_SSH_TARGET=
  MIGRATE_DEST_PROJECT=$DEST
  MIGRATE_HEALTH_TIMEOUT=12
  mkdir -p "$STATE/source" "$DEST"
  touch "$LOG"
  chmod 666 "$LOG"
}

write_compose() {
  local dir=$1
  mkdir -p "$dir"
  cat >"${dir}/compose.yaml" <<'EOF'
services:
  web:
    image: nginx:1.25
    env_file: .env
EOF
}

add_image() {
  local ref=$1 id=$2 size=${3:-1000} key
  key=$(printf '%s' "$ref" | tr '/:' '__')
  mkdir -p "${STATE}/source/images/${key}"
  printf '%s\n' "$id" >"${STATE}/source/images/${key}/id"
  printf '%s\n' "$size" >"${STATE}/source/images/${key}/size"
}

add_container() {
  local name=$1 project=$2 workdir=$3 config=$4 image=$5 image_id=$6 service=$7 depends=$8
  local env_files=${9:-<no value>}
  local dir="${STATE}/source/containers/${name}"
  mkdir -p "$dir"
  printf '%s\n' "$project" >"${dir}/project"
  printf '%s\n' "$workdir" >"${dir}/workdir"
  printf '%s\n' "$config" >"${dir}/config_files"
  printf '%s\n' "$env_files" >"${dir}/env_files"
  printf '%s\n' "$service" >"${dir}/service"
  printf '%s\n' "$depends" >"${dir}/depends"
  printf '%s\n' "$image" >"${dir}/image"
  printf '%s\n' "$image_id" >"${dir}/image_id"
  printf 'yes\n' >"${dir}/running"
  printf 'Up 3 hours\n' >"${dir}/psstatus"
  : >"${dir}/mounts"
  : >"${dir}/networks"
  : >"${dir}/ports"
  printf 'created|none|0|0\n' >"${dir}/state"
}

add_mount() {
  printf '%s\x1f%s\x1f%s\x1f%s\n' "$2" "$3" "$4" "$5" >>"${STATE}/source/containers/$1/mounts"
}

add_network_link() {
  printf '%s\n' "$2" >>"${STATE}/source/containers/$1/networks"
}

add_network() {
  local name=$1 label=$2 driver=$3 options=$4
  local dir="${STATE}/source/networks/${name}"
  mkdir -p "$dir"
  printf '%s\n' "$label" >"${dir}/project"
  printf '%s\n' "$driver" >"${dir}/driver"
  printf '%s\n' "$options" >"${dir}/options"
  printf 'false\n' >"${dir}/internal"
  printf 'false\n' >"${dir}/attachable"
  : >"${dir}/ipam"
}

add_volume() {
  local name=$1 mp=$2
  mkdir -p "${STATE}/source/volumes/${name}" "$mp"
  printf 'local\n' >"${STATE}/source/volumes/${name}/driver"
  printf 'null\n' >"${STATE}/source/volumes/${name}/options"
  printf '%s\n' "$mp" >"${STATE}/source/volumes/${name}/mountpoint"
}

run_script() {
  set +e
  # Redirects stay with this user so the logs can be read after sudo returns.
  # shellcheck disable=SC2024
  sudo env \
    PATH="${FAKE_BIN}:${PATH_SYSTEM}" \
    FAKE_DOCKER_STATE="$STATE" \
    FAKE_DOCKER_LOG="$LOG" \
    FAKE_HEALTH="$FAKE_HEALTH" \
    FAKE_STATE_SEQ="${FAKE_STATE_SEQ:-}" \
    MIGRATE_MATCH="$MIGRATE_MATCH" \
    MIGRATE_SSH_TARGET="$MIGRATE_SSH_TARGET" \
    MIGRATE_SSH_PORT=22 \
    MIGRATE_DEST_PROJECT="$MIGRATE_DEST_PROJECT" \
    MIGRATE_HEALTH_TIMEOUT="$MIGRATE_HEALTH_TIMEOUT" \
    MIGRATE_ASSUME_YES=YES \
    bash "$SCRIPT" "$@" </dev/null >"$OUT" 2>"$ERR"
  RC=$?
  set -e
}

assert_rc() {
  [[ "$RC" == "$1" ]] || fail "${CASE}: exit ${RC}, expected ${1}"
}

assert_no_stop() {
  if grep -F ' stop' "$LOG" >/dev/null; then
    fail "${CASE}: containers were stopped"
  fi
}

stage_dir() {
  sudo find /var/backups -maxdepth 1 -type d -name "docker-compose-migration-${CASE}-*" | head -1
}

unit_parser_and_classify() {
  local tmp rc out
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/proj/data" "${tmp}/outside"
  printf 'TOKEN=abc\n' >"${tmp}/proj/.env"
  printf 'a=1\n' >"${tmp}/proj/a.env"
  printf 'b=2\n' >"${tmp}/proj/b.env"
  printf 'out=1\n' >"${tmp}/outside/file"
  cat >"${tmp}/proj/compose.yaml" <<'EOF'
services:
  web:
    env_file: .env
    env_file:
      - ./a.env
      - path: ./b.env
        required: true
EOF
  mapfile -t found < <(
    bash -c 'source "$1"; parse_env_files "$2" | LC_ALL=C sort' bash "$SCRIPT" "${tmp}/proj/compose.yaml"
  )
  [[ "${#found[@]}" -eq 3 ]] || fail "parser found ${#found[@]} env files, expected 3"
  [[ "${found[0]}" == "$(readlink -f "${tmp}/proj/.env")" ]] || fail "parser missed .env"
  [[ "${found[1]}" == "$(readlink -f "${tmp}/proj/a.env")" ]] || fail "parser missed a.env"
  [[ "${found[2]}" == "$(readlink -f "${tmp}/proj/b.env")" ]] || fail "parser missed b.env"

  printf 'env_file: missing.env\n' >"${tmp}/proj/missing.yaml"
  set +e
  bash -c 'source "$1"; parse_env_files "$2"' bash "$SCRIPT" "${tmp}/proj/missing.yaml" >/dev/null 2>"${tmp}/miss.err"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || fail "parser accepted a missing env file"
  grep -q 'Environment file not found' "${tmp}/miss.err" || fail "parser missing-file message"

  out=$(bash -c 'source "$1"; classify_bind "$2" "$3"' bash "$SCRIPT" "${tmp}/proj/data" "${tmp}/proj")
  [[ "$out" == $'project\tdata' ]] || fail "classify project bind: ${out}"
  out=$(bash -c 'source "$1"; classify_bind "$2" "$3"' bash "$SCRIPT" "${tmp}/outside/file" "${tmp}/proj")
  [[ "$out" == "$(printf 'absolute\t%s' "$(readlink -f "${tmp}/outside/file")")" ]] || fail "classify absolute bind: ${out}"

  set +e
  bash -c 'source "$1"; classify_bind /proc/self "$2"' bash "$SCRIPT" "${tmp}/proj" >/dev/null 2>"${tmp}/proc.err"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || fail "classify allowed /proc"
  grep -q 'Refusing to migrate bind mount' "${tmp}/proc.err" || fail "proc refusal message"

  mkdir -p "${tmp}/tree/nested"
  set +e
  bash -c 'source "$1"; assert_no_bind_overlap "$2" "$3"' bash "$SCRIPT" "${tmp}/tree" "${tmp}/tree/nested" >/dev/null 2>"${tmp}/over.err"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || fail "overlap was allowed"
  grep -q 'Overlapping bind mounts' "${tmp}/over.err" || fail "overlap message"
  rm -rf "$tmp"
}

unit_windows_paths() {
  local out
  out=$(bash -c 'source "$1"; HOST_OS=windows; translate_mount_source "$2"' bash "$SCRIPT" '/run/desktop/mnt/host/c/Users/a')
  [[ "$out" == /c/Users/a ]] || fail "docker desktop mount: ${out}"
  out=$(bash -c 'source "$1"; HOST_OS=windows; translate_mount_source "$2"' bash "$SCRIPT" 'C:\Users\a')
  [[ "$out" == /c/Users/a ]] || fail "drive path: ${out}"
  out=$(bash -c 'source "$1"; HOST_OS=linux; translate_mount_source "$2"' bash "$SCRIPT" '/var/lib/data')
  [[ "$out" == /var/lib/data ]] || fail "linux path was rewritten: ${out}"
  bash -c 'source "$1"; valid_dest_path "$2"' bash "$SCRIPT" /opt/docker-migrations/app || fail "unix dest rejected"
  bash -c 'source "$1"; valid_dest_path "$2"' bash "$SCRIPT" 'C:/docker-migrations/app' || fail "windows dest rejected"
  if bash -c 'source "$1"; valid_dest_path "$2"' bash "$SCRIPT" relative; then
    fail "relative dest accepted"
  fi
}

build_happy() {
  local proj=${WORK}/proj mp=${WORK}/vol port=$1
  write_compose "$proj"
  printf 'TOKEN=abc\n' >"${proj}/.env"
  mkdir -p "${proj}/data"
  printf 'payload-1\n' >"${proj}/data/payload.txt"
  mkdir -p "$mp"
  printf 'db-seed\n' >"${mp}/db.txt"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "${mp}/db.sock"
  add_image nginx:1.25 sha256:abc 4096
  local env_file
  env_file=$(readlink -f "${proj}/.env")
  add_container "${CASE}-web" "$CASE" "$proj" "${proj}/compose.yaml" nginx:1.25 sha256:abc web 'db:service_started:false' "$env_file"
  add_container "${CASE}-db" "$CASE" "$proj" "${proj}/compose.yaml" nginx:1.25 sha256:abc db '<no value>' "$env_file"
  add_mount "${CASE}-web" bind "${proj}/data" /usr/share/nginx/html ""
  add_mount "${CASE}-db" volume "$mp" /var/lib/postgresql/data "${CASE}_data"
  add_volume "${CASE}_data" "$mp"
  add_network "${CASE}_default" "$CASE" bridge '{}'
  add_network proxy '<no value>' bridge null
  add_network_link "${CASE}-web" "${CASE}_default"
  add_network_link "${CASE}-web" proxy
  add_network_link "${CASE}-db" "${CASE}_default"
  printf '80/tcp\t0.0.0.0\t%s\n' "$port" >"${STATE}/source/containers/${CASE}-web/ports"
  MIGRATE_MATCH=$CASE
  MIGRATE_SSH_TARGET=root@127.0.0.1
}

start_listener() {
  local portfile=${WORK}/port
  python3 - "$portfile" <<'PY' &
import socket, sys
path = sys.argv[1]
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
with open(path, "w", encoding="ascii") as handle:
    handle.write(str(server.getsockname()[1]))
server.listen(16)
while True:
    client, _addr = server.accept()
    try:
        client.recv(128)
        client.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    except OSError:
        pass
    finally:
        client.close()
PY
  LISTENER=$!
  local _try
  for _try in $(seq 1 50); do
    [[ -s "$portfile" ]] && break
    sleep 0.05
  done
  [[ -s "$portfile" ]] || fail "listener did not start"
}

echo "bash -n and shellcheck"
bash -n "$SCRIPT"
bash -n "${FAKE_BIN}/docker"
bash -n "${FAKE_BIN}/ssh"
bash -n "${FAKE_BIN}/rsync"
shellcheck "$SCRIPT" "${FAKE_BIN}/docker" "${FAKE_BIN}/ssh" "${FAKE_BIN}/rsync" "$0"

echo "help and non-root"
help_out=$(bash "$SCRIPT" --help)
grep -q 'Docker Compose cold migration' <<<"$help_out" || fail "help text"
grep -q -- '--verbose' <<<"$help_out" || fail "help missing verbose"
grep -q 'Windows' <<<"$help_out" || fail "help missing Windows"
if [[ "$(id -u)" -eq 0 ]]; then
  echo "already root; skipping identity checks"
else
  set +e
  bash "$SCRIPT" </dev/null >"${TMPDIR:-/tmp}/mig-nonroot.out" 2>"${TMPDIR:-/tmp}/mig-nonroot.err"
  rc=$?
  set -e
  [[ "$rc" -eq 1 ]] || fail "non-root exit ${rc}"
  grep -q 'Run as root on the source server.' "${TMPDIR:-/tmp}/mig-nonroot.err" || fail "non-root message"
  set +e
  bash "$SCRIPT" --verbose </dev/null >"${TMPDIR:-/tmp}/mig-verbose-nonroot.out" 2>"${TMPDIR:-/tmp}/mig-verbose-nonroot.err"
  rc=$?
  set -e
  [[ "$rc" -eq 1 ]] || fail "verbose non-root exit ${rc}"
  grep -q 'Run as root on the source server.' "${TMPDIR:-/tmp}/mig-verbose-nonroot.err" || fail "verbose non-root message"
  grep -q 'Verbose tracing enabled.' "${TMPDIR:-/tmp}/mig-verbose-nonroot.out" || fail "verbose flag was ignored"
  set +e
  MIGRATE_VERBOSE=YES bash "$SCRIPT" </dev/null >"${TMPDIR:-/tmp}/mig-verbose-env.out" 2>"${TMPDIR:-/tmp}/mig-verbose-env.err"
  rc=$?
  set -e
  [[ "$rc" -eq 1 ]] || fail "MIGRATE_VERBOSE non-root exit ${rc}"
  grep -q 'Verbose tracing enabled.' "${TMPDIR:-/tmp}/mig-verbose-env.out" || fail "MIGRATE_VERBOSE was ignored"
fi
set +e
MIGRATE_VERBOSE=maybe bash "$SCRIPT" </dev/null >"${TMPDIR:-/tmp}/mig-verbose-bad.out" 2>"${TMPDIR:-/tmp}/mig-verbose-bad.err"
rc=$?
set -e
[[ "$rc" -eq 1 ]] || fail "bad MIGRATE_VERBOSE exit ${rc}"
grep -q 'MIGRATE_VERBOSE must be 1 or YES.' "${TMPDIR:-/tmp}/mig-verbose-bad.err" || fail "bad MIGRATE_VERBOSE message"
set +e
bash "$SCRIPT" --nope </dev/null >"${TMPDIR:-/tmp}/mig-bad-flag.out" 2>"${TMPDIR:-/tmp}/mig-bad-flag.err"
rc=$?
set -e
[[ "$rc" -eq 1 ]] || fail "unknown flag exit ${rc}"
grep -q 'Unexpected arguments' "${TMPDIR:-/tmp}/mig-bad-flag.err" || fail "unknown flag message"

unit_destination_permission() {
  local tmp parent err rc
  if [[ $(id -u) -eq 0 ]]; then
    echo "already root; skipping destination permission check"
    return
  fi
  tmp=$(mktemp -d)
  parent=${tmp}/locked
  err=${tmp}/err
  mkdir -p "$parent"
  chmod a-w "$parent"
  set +e
  bash -c 'source "$1"; emit_destination_writable_check' bash "$SCRIPT" \
    | DEST="${parent}/motorsiot" bash -s >"${tmp}/out" 2>"$err"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || fail "unwritable parent was accepted"
  grep -q 'not writable by this user' "$err" || fail "unwritable parent message"
  [[ ! -e "${parent}/motorsiot" ]] || fail "unwritable parent created the project directory"
  chmod u+w "$parent"
  mkdir -p "${parent}/owned"
  chmod a-w "${parent}/owned"
  set +e
  bash -c 'source "$1"; emit_destination_writable_check' bash "$SCRIPT" \
    | DEST="${parent}/owned" bash -s >"${tmp}/out" 2>"$err"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || fail "unwritable destination was accepted"
  grep -q 'Destination directory is not writable' "$err" || fail "unwritable destination message"
  chmod u+w "${parent}/owned"
  set +e
  bash -c 'source "$1"; emit_destination_writable_check' bash "$SCRIPT" \
    | DEST="${parent}/motorsiot" bash -s >"${tmp}/out" 2>"$err"
  rc=$?
  set -e
  [[ "$rc" -eq 0 ]] || fail "writable parent was refused: $(cat "$err")"
  set +e
  bash -c 'source "$1"; emit_destination_writable_check' bash "$SCRIPT" \
    | DEST="${parent}/nested/motorsiot" bash -s >"${tmp}/out" 2>"$err"
  rc=$?
  set -e
  [[ "$rc" -eq 0 ]] || fail "missing parent under a writable directory was refused: $(cat "$err")"
  [[ -d "${parent}/nested" ]] || fail "missing parent was not created"
  touch "${parent}/not-a-directory"
  set +e
  bash -c 'source "$1"; emit_destination_writable_check' bash "$SCRIPT" \
    | DEST="${parent}/not-a-directory/project" bash -s >"${tmp}/out" 2>"$err"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || fail "file used as a parent directory was accepted"
  grep -q 'Cannot create' "$err" || fail "file parent message"
  rm -rf "$tmp"
}

echo "unit: parser, bind classification, overlap"
unit_parser_and_classify
unit_windows_paths
echo "unit: destination directory permissions"
unit_destination_permission

sudo -n true

echo "multiple Compose projects are planned, then stop nothing when discovery fails"
new_case migmulti
mkdir -p "${STATE}/source/containers/app-one" "${STATE}/source/containers/app-two"
printf 'one\n' >"${STATE}/source/containers/app-one/project"
printf 'two\n' >"${STATE}/source/containers/app-two/project"
MIGRATE_MATCH=app
run_script
assert_rc 1
grep -q 'multiple Compose projects' "$OUT" || fail "multiple-project message"
grep -q 'Each project will be migrated in full' "$OUT" || fail "multiple-project plan"
assert_no_stop

echo "anonymous volume stops nothing"
new_case miganon
proj=${WORK}/proj
write_compose "$proj"
add_image nginx:1.25 sha256:abc
add_container anonweb miganon "$proj" "${proj}/compose.yaml" nginx:1.25 sha256:abc web '<no value>'
add_mount anonweb volume "${WORK}/vol" /var/lib/data ""
MIGRATE_MATCH=anonweb
run_script
assert_rc 1
grep -q 'Anonymous volume' "$ERR" || fail "anonymous volume message"
assert_no_stop

echo "overlapping binds stop nothing"
new_case migover
proj=${WORK}/proj
mkdir -p "${WORK}/tree/nested"
write_compose "$proj"
add_image nginx:1.25 sha256:abc
add_container box migover "$proj" "${proj}/compose.yaml" nginx:1.25 sha256:abc web '<no value>'
add_mount box bind "${WORK}/tree" /a ""
add_mount box bind "${WORK}/tree/nested" /b ""
MIGRATE_MATCH=box
run_script
assert_rc 1
grep -q 'Overlapping bind mounts' "$ERR" || fail "overlap message"
assert_no_stop

echo "moved image tag stops nothing"
new_case migtags
proj=${WORK}/proj
write_compose "$proj"
add_image nginx:1.25 sha256:tag
add_container box migtags "$proj" "${proj}/compose.yaml" nginx:1.25 sha256:container web '<no value>'
MIGRATE_MATCH=box
run_script
assert_rc 1
grep -q 'not running the current' "$ERR" || fail "tag mismatch message"
assert_no_stop

echo "destination the SSH user cannot create stops nothing"
new_case migdest
proj=${WORK}/proj
write_compose "$proj"
printf 'TOKEN=abc\n' >"${proj}/.env"
add_image nginx:1.25 sha256:abc
add_container box migdest "$proj" "${proj}/compose.yaml" nginx:1.25 sha256:abc web '<no value>' "$(readlink -f "${proj}/.env")"
MIGRATE_MATCH=box
MIGRATE_SSH_TARGET=root@127.0.0.1
touch "${WORK}/not-a-directory"
MIGRATE_DEST_PROJECT="${WORK}/not-a-directory/project"
run_script
assert_rc 1
grep -q 'Cannot create' "$ERR" || fail "destination create message"
grep -q 'Destination preflight failed' "$ERR" || fail "preflight failure was not reported"
assert_no_stop

echo "custom external network must already exist"
new_case mignet
proj=${WORK}/proj
write_compose "$proj"
printf 'TOKEN=abc\n' >"${proj}/.env"
add_image nginx:1.25 sha256:abc
add_container box mignet "$proj" "${proj}/compose.yaml" nginx:1.25 sha256:abc web '<no value>' "$(readlink -f "${proj}/.env")"
add_network macvlan0 '<no value>' macvlan '{}'
add_network_link box macvlan0
MIGRATE_MATCH=box
MIGRATE_SSH_TARGET=root@127.0.0.1
run_script
assert_rc 1
grep -q 'Create external network macvlan0' "$ERR" || fail "custom network message"
assert_no_stop

echo "happy path migrates, verifies, and keeps the backup"
new_case mighappy
  start_listener
  port=$(cat "${WORK}/port")
  build_happy "$port"
run_script --verbose
assert_rc 0
grep -q 'VERIFY_OK' "$OUT" || fail "missing VERIFY_OK"
grep -q 'depends_on=db:service_started:false' "$OUT" || fail "dependencies were not shown"
grep -q 'Server A backup is preserved' "$OUT" || fail "backup retention was not reported"
grep -F ' stop' "$LOG" >/dev/null || fail "project was not stopped"
grep -F -- '--pull never' "$LOG" >/dev/null || fail "compose up did not disable pulls"
grep -F -- '--no-build' "$LOG" >/dev/null || fail "compose up did not disable builds"
grep -F 'compose.yaml' "$LOG" >/dev/null || fail "compose file was not passed"
stage=$(stage_dir)
[[ -n "$stage" ]] || fail "source backup directory missing"
# shellcheck disable=SC2024
sudo tar -tzf "${stage}/project/project-files.tar.gz" >"${WORK}/project-list"
if grep -q payload "${WORK}/project-list"; then
  fail "project archive included bind data"
fi
grep -q '\.env' "${WORK}/project-list" || fail "project archive missing .env"
bind_index=$(sudo awk -F '\t' '$2 == "project" { print $1; exit }' "${stage}/BINDS.tsv")
[[ -n "$bind_index" ]] || fail "bind index missing"
# shellcheck disable=SC2024
sudo tar -tzf "${stage}/binds/bind-${bind_index}.tar.gz" >"${WORK}/bind-list"
grep -q payload "${WORK}/bind-list" || fail "bind archive missing payload"
sudo grep -q 'TOKEN=abc' "${DEST}/.env" || fail "destination .env"
sudo grep -q 'payload-1' "${DEST}/data/payload.txt" || fail "destination bind data"
mp=$(sudo cat "${STATE}/dest/volumes/${CASE}_data/mountpoint")
sudo grep -q 'db-seed' "${mp}/db.txt" || fail "volume data was not restored"
sudo test -d "${STATE}/dest/networks/proxy" || fail "plain external network was not created"
[[ $(sudo cat "${STATE}/source/containers/${CASE}-web/running") == no ]] || fail "source container still running"
if grep -q '^ERROR:' "$ERR"; then
  fail "happy path reported an error"
fi
grep -q '] + docker ' "$ERR" || fail "verbose did not trace docker"
grep -q '] + ssh ' "$ERR" || fail "verbose did not trace ssh"
grep -q '] + rsync ' "$ERR" || fail "verbose did not trace rsync"
grep -q '] + tar ' "$ERR" || fail "verbose did not trace tar"
grep -q '\[remote\] + ' "$ERR" || fail "verbose did not trace the remote restore"
grep -q 'Verbose tracing enabled.' "$OUT" || fail "verbose banner missing"

echo "a container that exits as it starts is given the timeout to come back"
new_case migrecover
  start_listener
  port=$(cat "${WORK}/port")
  build_happy "$port"
FAKE_STATE_SEQ='exited|none|1|1,running|healthy|0|0'
run_script
assert_rc 0
grep -q 'VERIFY_OK' "$OUT" || fail "did not wait for the container to start"
grep -q 'waiting' "$OUT" || fail "startup exit was not retried"

echo "a service that was running does not pass when it exits 0"
new_case migdead
  start_listener
  port=$(cat "${WORK}/port")
  build_happy "$port"
FAKE_STATE_SEQ='exited|none|0|0'
run_script
assert_rc 2
grep -q 'VERIFY_FAILED' "$OUT" || fail "exited service was accepted"
if grep -q 'oneshot-ok' "$OUT"; then
  fail "running service was treated as a one-shot"
fi

echo "unhealthy destination fails verification and keeps the backup"
new_case migunhealthy
  start_listener
  port=$(cat "${WORK}/port")
  build_happy "$port"
FAKE_HEALTH=unhealthy
run_script
assert_rc 2
grep -q 'VERIFY_FAILED' "$OUT" || fail "missing VERIFY_FAILED"
stage=$(stage_dir)
[[ -n "$stage" ]] || fail "backup removed after failed verification"
sudo test -f "${stage}/MANIFEST.txt" || fail "manifest missing after failed verification"
[[ $(sudo cat "${STATE}/source/containers/${CASE}-web/running") == no ]] || fail "source was not stopped before failed verification"
sudo test -f "${DEST}/.env" || fail "destination project was not restored before verification"
if grep -q '] + ' "$ERR"; then
  fail "quiet run traced commands"
fi

cleanup
echo "All tests passed."

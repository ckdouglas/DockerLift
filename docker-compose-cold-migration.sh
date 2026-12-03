#!/usr/bin/env bash
# Cold-migrate one Docker Compose project from this host (Server A) to another
# host (Server B).
#
#   1. Ask for a container name or keyword.
#   2. Search running and stopped containers on Server A.
#   3. Show the matches.
#   4. Identify every matched Compose project and its service dependencies.
#      A keyword that matches more than one project migrates each project.
#   5. Discover containers, named volumes, bind mounts, networks,
#      Compose files, environment files, and images.
#   6. Stop only that Compose project.
#   7. Back up its configuration and data.
#   8. Transfer the backup to Server B over SSH.
#   9. Restore volumes, bind mounts, and configuration.
#  10. Recreate the containers with the loaded images (no pull, no rebuild).
#  11. Verify health checks and TCP connectivity to published ports.
#  12. Keep the Server A backup until you delete it yourself.
#
# Server A is left stopped, not deleted. On Linux, run this as root.
# On Windows, run it from Git Bash; Docker Desktop does not need an
# Administrator shell. Server A and Server B can each be either system.
# Unattended overrides: MIGRATE_MATCH, MIGRATE_SSH_TARGET, MIGRATE_SSH_PORT,
# MIGRATE_DEST_PROJECT, MIGRATE_HEALTH_TIMEOUT, MIGRATE_ASSUME_YES=YES,
# MIGRATE_VERBOSE=1.
set -Eeuo pipefail

HEALTH_TIMEOUT_DEFAULT=90
HOST_OS=linux
BACKUP_ROOT=/var/backups
LOCK_DIR=/var/lock
TAR_EXTRA=(--numeric-owner)
# 0 until --verbose or MIGRATE_VERBOSE turns command tracing on.
VERBOSE=0
# Traces use fd 3 so they stay visible when a command's own stderr is captured.
exec 3>&2

# Projects that finished migrating in this run. Later failures name them.
COMPLETED_PROJECTS=()

die() {
  printf 'ERROR: %s\n' "$*" >&2
  if ((${#COMPLETED_PROJECTS[@]} > 0)); then
    printf 'These projects were already migrated and left stopped on Server A:\n' >&2
    printf '  %s\n' "${COMPLETED_PROJECTS[@]}" >&2
  fi
  exit 1
}

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

# trace COMMAND ARGS...
# Prints the command to the original stderr when verbose mode is on.
trace() {
  ((VERBOSE)) || return 0
  local arg
  printf '[%s] +' "$(date '+%F %T')" >&3
  for arg in "$@"; do
    printf ' %q' "$arg" >&3
  done
  printf '\n' >&3
}

# Installed only after the real binaries have been found, and only in verbose mode.
install_verbose_wrappers() {
  docker() {
    trace docker "$@"
    command docker "$@"
  }
  ssh() {
    trace ssh "$@"
    command ssh "$@"
  }
  rsync() {
    trace rsync "$@"
    command rsync "$@"
  }
  tar() {
    trace tar "$@"
    command tar "$@"
  }
}

need() {
  command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"
}

q() {
  printf '%q' "$1"
}

blank_label() {
  [[ -z "${1:-}" || "$1" == "<no value>" ]]
}

human_bytes() {
  awk -v b="$1" 'BEGIN {
    split("B KB MB GB TB PB", u, " ")
    i = 1
    while (b >= 1024 && i < 6) { b /= 1024; i++ }
    printf "%.1f %s", b, u[i]
  }'
}

emit_kv() {
  local key=$1 item
  shift
  for item in "$@"; do
    printf '%s=%s\n' "$key" "$item"
  done
}

confirm() {
  local prompt=$1 answer
  if [[ "${MIGRATE_ASSUME_YES:-}" == YES ]]; then
    log "MIGRATE_ASSUME_YES=YES, skipping confirmation: ${prompt}"
    return 0
  fi
  [[ -t 0 ]] || die "No terminal available for confirmation. Set MIGRATE_ASSUME_YES=YES to run unattended."
  read -r -p "${prompt} [type YES to continue]: " answer
  [[ "$answer" == YES ]] || die "Cancelled."
}

usage() {
  cat <<'EOF'
Docker Compose cold migration

Usage: docker-compose-cold-migration.sh [--verbose]

Run it on Linux as root, or on Windows from Git Bash. The script asks for a
container keyword, migrates every matching Compose project to Server B, and
checks that each project is actually up. A keyword that matches more than one
project migrates each of those projects, one at a time. Server B can be Linux
or Windows. On Linux, Server B can be root, or a user in the docker group.
A non-root user's backup is ~/docker-compose-migration and the default project
directory is ~/docker-migrations/<project>. That directory must be empty and
writable by the SSH user. A path outside that user's home, such as
/opt/<project>, must already exist and be owned by that user. This is checked
before Server A is stopped. Absolute bind mounts are restored through Docker.

Server A is stopped and left in place. The backup is kept until you delete it.
On Linux it is under /var/backups when Server A is root. On Windows it is under
ProgramData.

Options:
  -v, --verbose   Print each docker, ssh, rsync, and tar command, and trace
                  the commands that run on Server B
  -h, --help      Show this help

Environment overrides (optional):
  MIGRATE_MATCH            Container keyword
  MIGRATE_SSH_TARGET       user@host for Server B
  MIGRATE_SSH_PORT         SSH port (default 22)
  MIGRATE_DEST_PROJECT     Project path on Server B (Linux absolute path, or a Windows drive path)
  MIGRATE_HEALTH_TIMEOUT   Seconds to wait for health and open ports (default 90)
  MIGRATE_ASSUME_YES=YES   Skip the YES confirmation
  MIGRATE_VERBOSE=1        Same as --verbose (YES is also accepted)
EOF
}

# classify_bind SOURCE WORKDIR
# Prints one of:
#   skip
#   project<TAB>relative-path
#   absolute<TAB>absolute-path
classify_bind() {
  local source=$1 workdir=$2
  local resolved workdir_real
  [[ -e "$source" ]] || die "Missing bind source '${source}'."
  [[ "$source" == /* ]] || die "Bind source '${source}' is not absolute."
  resolved=$(readlink -f "$source")
  workdir_real=$(readlink -f "$workdir")
  [[ "$resolved" != / ]] || die "Refusing to migrate a bind mount of '/'."
  case "$resolved" in
    *$'\n'* | *$'\t'* | *'*'* | *'?'* | *'['*)
      die "Bind path contains unsupported characters: ${resolved}"
      ;;
  esac
  case "$resolved" in
    /var/run/docker.sock | /run/docker.sock)
      printf 'skip\n'
      return 0
      ;;
    /proc | /proc/* | /sys | /sys/* | /dev | /dev/* | /var/lib/docker | /var/lib/docker/*)
      die "Refusing to migrate bind mount '${resolved}'."
      ;;
  esac
  if [[ "$resolved" == "$workdir_real" ]]; then
    printf 'skip\n'
    return 0
  fi
  if [[ "$workdir_real" == "$resolved"/* ]]; then
    die "Bind mount '${resolved}' contains the project directory. Manual review required."
  fi
  if [[ "$resolved" == "$workdir_real"/* ]]; then
    printf 'project\t%s\n' "${resolved#"${workdir_real}/"}"
    return 0
  fi
  printf 'absolute\t%s\n' "$resolved"
}

assert_no_bind_overlap() {
  local a b
  for a in "$@"; do
    for b in "$@"; do
      [[ "$a" == "$b" ]] && continue
      if [[ "$b" == "$a"/* ]]; then
        die "Overlapping bind mounts '${a}' and '${b}'. Manual review required."
      fi
    done
  done
}

# parse_env_files COMPOSE_FILE
# Prints absolute paths of env files referenced by a narrow env_file scan.
parse_env_files() {
  local file=$1
  local base line content indent rest val item resolved
  local in_list=0 list_indent=0
  base=$(dirname "$file")
  [[ -f "$file" ]] || die "Compose file not found: ${file}"
  while IFS= read -r line || [[ -n "$line" ]]; do
    content=${line%%#*}
    [[ "$content" =~ [^[:space:]] ]] || continue
    indent=${content%%[![:space:]]*}
    rest=${content#"${indent}"}
    if ((in_list)) && ((${#indent} <= list_indent)); then
      in_list=0
    fi
    if ((in_list)); then
      [[ "$rest" == -* ]] || continue
      item=${rest#-}
      item=${item#"${item%%[![:space:]]*}"}
      item=${item%"${item##*[![:space:]]}"}
      if [[ "$item" == path:* ]]; then
        item=${item#path:}
        item=${item#"${item%%[![:space:]]*}"}
        item=${item%%[[:space:]]*}
      else
        item=${item%%[[:space:]]*}
      fi
      item=${item#\"}
      item=${item%\"}
      item=${item#\'}
      item=${item%\'}
      [[ -n "$item" ]] || continue
      if [[ "$item" == /* ]]; then
        resolved=$item
      else
        resolved=${base}/${item}
      fi
      if [[ ! -f "$resolved" ]]; then
        printf 'Environment file not found: %s\n' "$resolved" >&2
        return 1
      fi
      readlink -f "$resolved"
      continue
    fi
    if [[ "$rest" =~ ^env_file:[[:space:]]*(.*)$ ]]; then
      val=${BASH_REMATCH[1]}
      val=${val%"${val##*[![:space:]]}"}
      if [[ -z "$val" || "$val" == "|" || "$val" == ">" || "$val" == "|-" || "$val" == ">-" ]]; then
        in_list=1
        list_indent=${#indent}
        continue
      fi
      val=${val%%[[:space:]]*}
      val=${val#\"}
      val=${val%\"}
      val=${val#\'}
      val=${val%\'}
      if [[ "$val" == /* ]]; then
        resolved=$val
      else
        resolved=${base}/${val}
      fi
      if [[ ! -f "$resolved" ]]; then
        printf 'Environment file not found: %s\n' "$resolved" >&2
        return 1
      fi
      readlink -f "$resolved"
    fi
  done <"$file"
}

assert_archive_members_safe() {
  local archive=$1 member list flags
  [[ "$archive" == *.gz ]] && flags=(-tzf) || flags=(-tf)
  list=$(mktemp)
  tar "${flags[@]}" "$archive" >"$list"
  local unsafe=
  while IFS= read -r member || [[ -n "$member" ]]; do
    [[ -n "$member" ]] || continue
    if [[ "$member" == /* || "$member" == "." || "$member" =~ (^|/)\.\.(/|$) ]]; then
      unsafe=$member
      break
    fi
  done <"$list"
  rm -f "$list"
  [[ -z "$unsafe" ]] || die "Unsafe path '${unsafe}' in ${archive}"
}

run_tar() {
  local archive=$1
  shift
  local err rc
  err=$(mktemp)
  set +e
  tar "${TAR_EXTRA[@]}" "$@" 2>"$err"
  rc=$?
  set -e
  if ((rc > 1)); then
    cat "$err" >&2
    rm -f "$err"
    die "tar failed with exit ${rc} for ${archive}"
  fi
  if ((rc == 1)) && [[ -s "$err" ]]; then
    log "tar warnings for $(basename "$archive") (sockets are skipped):"
    cat "$err" >&2
  fi
  rm -f "$err"
  [[ -s "$archive" ]] || die "tar produced an empty archive: ${archive}"
  assert_archive_members_safe "$archive"
}

remote() {
  # Arguments are expanded here, then parsed again by the remote shell.
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$@"
}

print_rollback() {
  local rel
  printf '  docker compose --project-directory %q -p %q' "$WORKDIR_REAL" "$PROJECT"
  for rel in "${REL_CONFIGS[@]}"; do
    printf ' -f %q' "${WORKDIR_REAL}/${rel}"
  done
  printf ' start\n'
}

on_err() {
  local rc=$1
  trap - ERR
  set +u
  printf 'ERROR: command failed (exit %s): %s\n' "$rc" "$BASH_COMMAND" >&2
  if [[ "${STOPPED:-0}" == 1 ]]; then
    printf 'The source Compose project may be stopped and was not deleted.\n' >&2
  fi
  if [[ -n "${STAGE:-}" && -d "${STAGE}" ]]; then
    printf 'Source backup kept: %s\n' "$STAGE" >&2
  fi
  if ((${#COMPLETED_PROJECTS[@]} > 0)); then
    printf 'These projects were already migrated and left stopped on Server A:\n' >&2
    printf '  %s\n' "${COMPLETED_PROJECTS[@]}" >&2
  fi
  if [[ -n "${WORKDIR_REAL:-}" && -n "${PROJECT:-}" && ${#REL_CONFIGS[@]} -gt 0 ]]; then
    printf 'Rollback:\n' >&2
    print_rollback >&2 || true
  fi
  exit "$rc"
}

check_compose() {
  local ver major minor
  ver=$(docker compose version --short) || die "Docker Compose plugin is required."
  # 2.13 introduced `up --pull`. Later majors (including the 5.x plugin) stay valid.
  [[ "$ver" =~ ^([0-9]+)\.([0-9]+) ]] || die "Docker Compose v2.13 or newer is required (found: ${ver})."
  major=${BASH_REMATCH[1]}
  minor=${BASH_REMATCH[2]}
  if ((major < 2 || (major == 2 && minor < 13))); then
    die "Docker Compose v2.13 or newer is required (found: ${ver})."
  fi
  docker compose up --help | grep -q -- '--pull' || die "Docker Compose does not support 'up --pull'."
}

compose_invoke() {
  local sub=$1
  shift
  docker compose --project-directory "$WORKDIR_REAL" -p "$PROJECT" "${COMPOSE_FILE_ARGS[@]}" "$sub" "$@"
}

path_in_compose_files() {
  local needle=$1 f
  for f in "${CONFIG_REAL[@]}"; do
    if grep -F -- "$needle" "$f" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

require_same_layout_or_absolute() {
  local kind=$1 path=$2
  [[ "$DEST_PROJECT" == "$WORKDIR_REAL" || "$DEST_PROJECT" == "$WORKDIR" ]] && return 0
  if ! path_in_compose_files "$path"; then
    die "${kind} '${path}' is outside the project and is not written as an absolute path in the Compose files. Refusing to place the project at '${DEST_PROJECT}' because a relative path would point somewhere else. Use destination '${WORKDIR_REAL}', or change the Compose file to an absolute path."
  fi
}

# Drop discovered resources so the next Compose project starts empty.
reset_project_state() {
  local key
  STOPPED=0
  STAGE=
  WORKDIR=
  WORKDIR_REAL=
  DEST_PROJECT=
  REMOTE_STAGE=
  CONFIG_FILES=
  ENV_LABEL=
  REL_CONFIGS=()
  VOLUME_LIST=()
  BIND_PROJECT_REL=()
  BIND_ABSOLUTE=()
  BIND_RESOLVED=()
  ENV_INSIDE=()
  ENV_OUTSIDE=()
  IMAGE_LIST=()
  NET_REQUIRED=()
  NET_PLAIN=()
  NET_NAMES=()
  PROJECT_CONTAINERS=()
  MUST_RUN=()
  COMPOSE_FILE_ARGS=()
  CONFIG_REAL=()
  for key in "${!VOLUME_MP[@]}"; do unset "VOLUME_MP[$key]"; done
  for key in "${!IMAGE_ID[@]}"; do unset "IMAGE_ID[$key]"; done
  for key in "${!SERVICE_OF[@]}"; do unset "SERVICE_OF[$key]"; done
  for key in "${!DEPENDS_OF[@]}"; do unset "DEPENDS_OF[$key]"; done
  for key in "${!ENV_SEEN[@]}"; do unset "ENV_SEEN[$key]"; done
  for key in "${!NET_DRIVER[@]}"; do unset "NET_DRIVER[$key]"; done
  for key in "${!NET_KIND[@]}"; do unset "NET_KIND[$key]"; done
  for key in "${!NET_INTERNAL[@]}"; do unset "NET_INTERNAL[$key]"; done
  for key in "${!NET_ATTACHABLE[@]}"; do unset "NET_ATTACHABLE[$key]"; done
  for key in "${!NET_SUBNET[@]}"; do unset "NET_SUBNET[$key]"; done
  for key in "${!NET_GATEWAY[@]}"; do unset "NET_GATEWAY[$key]"; done
}

df_avail() {
  if df -B1 --output=avail "$1" >/dev/null 2>&1; then
    df -B1 --output=avail "$1" | awk 'NR==2 { print $1 }'
  else
    df -k "$1" | awk 'NR==2 { print $4 * 1024 }'
  fi
}

dir_bytes() {
  local out
  if out=$(du -sb "$1" 2>/dev/null); then
    awk '{ print $1 }' <<<"$out"
  else
    du -sk "$1" | awk '{ print $1 * 1024 }'
  fi
}

# Docker Desktop reports Linux-VM paths for files that live on the Windows drive.
translate_mount_source() {
  local p=$1 drive rest win
  if [[ "${HOST_OS:-linux}" != windows ]]; then
    printf '%s\n' "$p"
    return
  fi
  case "$p" in
    /run/desktop/mnt/host/[a-zA-Z] | /run/desktop/mnt/host/[a-zA-Z]/*)
      drive=${p#/run/desktop/mnt/host/}
      drive=$(printf '%s' "${drive:0:1}" | tr '[:upper:]' '[:lower:]')
      rest=${p#/run/desktop/mnt/host/?}
      rest=${rest#/}
      p=$(printf '/%s/%s' "$drive" "$rest")
      ;;
    [A-Za-z]:\\* | [A-Za-z]:/*)
      if command -v cygpath >/dev/null 2>&1; then
        p=$(cygpath -u "$p")
      else
        drive=$(printf '%s' "${p:0:1}" | tr '[:upper:]' '[:lower:]')
        rest=${p:2}
        rest=${rest//\\//}
        p=$(printf '/%s%s' "$drive" "$rest")
      fi
      ;;
  esac
  # Git Bash mounts some folders twice, such as /tmp and /c/Users/.../Temp.
  # Round-trip through a Windows path so both names become the same path.
  if command -v cygpath >/dev/null 2>&1; then
    win=$(cygpath -w "$p" 2>/dev/null) && p=$(cygpath -u "$win")
  fi
  printf '%s\n' "$p"
}

docker_host_path() {
  if [[ "${HOST_OS:-linux}" == windows ]] && command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s\n' "$1"
  fi
}

normalize_dest_path() {
  local p=$1
  p=${p//\\//}
  p=${p%/}
  printf '%s\n' "$p"
}

valid_dest_path() {
  local p=$1 part body
  local -a parts=()
  [[ "$p" != *//* ]] || return 1
  if [[ "$p" =~ ^[A-Za-z]:/.+ ]]; then
    body=${p:2}
    body=${body#/}
  elif [[ "$p" == /* && "$p" != / ]]; then
    body=${p#/}
  else
    return 1
  fi
  [[ "$body" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  IFS='/' read -r -a parts <<<"$body"
  for part in "${parts[@]}"; do
    [[ -n "$part" && "$part" != . && "$part" != .. ]] || return 1
  done
}

# A local image that contains tar. Docker Desktop volume data is not a host directory.
volume_helper_image() {
  local img
  local -a candidates=()
  if ((${#IMAGE_LIST[@]} > 0)); then
    candidates+=("${IMAGE_LIST[@]}")
  fi
  candidates+=(busybox alpine)
  for img in "${candidates[@]}"; do
    docker image inspect "$img" >/dev/null 2>&1 || continue
    if docker run --rm --entrypoint tar "$img" --version >/dev/null 2>&1; then
      printf '%s\n' "$img"
      return 0
    fi
  done
  return 1
}

volume_disk_bytes() {
  local volume=$1 mp=$2 helper bytes
  if [[ -n "$mp" && -d "$mp" ]]; then
    dir_bytes "$mp"
    return
  fi
  helper=$(volume_helper_image) || die "Volume '${volume}' is not visible on this host (${mp:-no mountpoint}). On Docker Desktop, keep a local image that contains tar, such as busybox or alpine. This script does not pull images."
  bytes=$(docker run --rm --entrypoint du -v "${volume}:/volume:ro" "$helper" -sk /volume | awk '{ print $1 * 1024 }')
  printf '%s\n' "$bytes"
}

copy_volume_out() {
  local volume=$1 archive=$2 mp=$3 helper bind_dir
  if [[ -n "$mp" && -d "$mp" ]]; then
    run_tar "$archive" -czpf "$archive" -C "$mp" .
    return
  fi
  helper=$(volume_helper_image) || die "Volume '${volume}' is not visible on this host (${mp:-no mountpoint}). On Docker Desktop, keep a local image that contains tar, such as busybox or alpine. This script does not pull images."
  bind_dir=$(docker_host_path "$(dirname "$archive")")
  docker run --rm --entrypoint tar \
    -v "${volume}:/volume:ro" \
    -v "${bind_dir}:/backup" \
    "$helper" -C /volume -czf "/backup/$(basename "$archive")" .
}

configure_source() {
  local name
  name=$(uname -s)
  case "$name" in
    Linux) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *) die "Unsupported operating system '${name}'. Run this on Linux or Windows Git Bash." ;;
  esac
  if [[ "$HOST_OS" == linux ]]; then
    BACKUP_ROOT=/var/backups
    LOCK_DIR=/var/lock
    [[ "$EUID" -eq 0 ]] || die "Run as root on the source server."
    mkdir -p /var/backups /run/lock
    if [[ ! -d /var/lock ]]; then
      mkdir -p /var/lock || die "Could not create /var/lock."
    fi
  else
    if [[ -n "${PROGRAMDATA:-}" ]] && command -v cygpath >/dev/null 2>&1; then
      BACKUP_ROOT="$(cygpath -u "$PROGRAMDATA")/docker-compose-migration"
    else
      BACKUP_ROOT=/c/ProgramData/docker-compose-migration
    fi
    LOCK_DIR="${BACKUP_ROOT}/locks"
    if ! mkdir -p "$BACKUP_ROOT" "$LOCK_DIR" 2>/dev/null; then
      BACKUP_ROOT="${HOME}/docker-compose-migration"
      LOCK_DIR="${BACKUP_ROOT}/locks"
      mkdir -p "$BACKUP_ROOT" "$LOCK_DIR" || die "Could not create backup directory '${BACKUP_ROOT}'."
    fi
  fi
}

accept_tar() {
  local ver help
  # Read the whole help text. A pipe into grep -q closes early and, with
  # pipefail, turns a successful match into a SIGPIPE failure.
  ver=$(tar --version 2>&1 || true)
  ver=${ver%%$'\n'*}
  if [[ "$HOST_OS" == linux ]]; then
    grep -q 'GNU tar' <<<"$ver" || die "GNU tar is required on the source."
  else
    grep -Eq 'GNU tar|bsdtar' <<<"$ver" || die "GNU tar or bsdtar is required on the source."
  fi
  TAR_EXTRA=(--numeric-owner)
  help=$(tar --help 2>&1 || true)
  if grep -q -- '--sparse' <<<"$help"; then
    TAR_EXTRA+=(--sparse)
  fi
}

acquire_migration_lock() {
  local lock="${LOCK_DIR}/docker-compose-migration-${PROJECT}.lock"
  mkdir -p "$LOCK_DIR"
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$lock"
    flock -n 9 || die "Another migration of project '${PROJECT}' is already running."
  else
    mkdir "$lock.d" 2>/dev/null || die "Another migration of project '${PROJECT}' is already running."
  fi
}

probe_destination() {
  local line
  line=$(remote bash -s <<'EOF'
case $(uname -s) in
  Linux)
    if [[ $(id -u) -eq 0 ]]; then
      printf 'linux\t/var/backups\t/opt/docker-migrations\t0\n'
    else
      printf 'linux\t%s\t%s\t%s\n' "${HOME}/docker-compose-migration" "${HOME}/docker-migrations" "$(id -u)"
    fi
    ;;
  MINGW*|MSYS*|CYGWIN*)
    printf 'windows\t%s\tC:/docker-migrations\t0\n' "${PROGRAMDATA:-/c/ProgramData}/docker-compose-migration"
    ;;
  *) echo "Destination OS is not supported: $(uname -s)" >&2; exit 1 ;;
esac
EOF
) || die "Could not detect the destination operating system. SSH to Server B must accept a key with no password prompt."
  IFS=$'\t' read -r DEST_OS DEST_BACKUP_ROOT DEST_DEFAULT_ROOT DEST_UID <<<"$line"
  [[ -n "${DEST_OS:-}" && -n "${DEST_BACKUP_ROOT:-}" && -n "${DEST_DEFAULT_ROOT:-}" && "${DEST_UID:-}" =~ ^[0-9]+$ ]] || \
    die "Could not detect the destination operating system."
  case "$DEST_OS" in
    linux | windows) ;;
    *) die "Could not detect the destination operating system." ;;
  esac
}

# Printed into a script that runs on Server B. Its shell variables must stay literal.
# shellcheck disable=SC2016
write_remote_stage_setup() {
  echo 'set -euo pipefail'
  if ((VERBOSE)); then
    echo 'PS4="[remote] + "'
    echo 'set -x'
  fi
  echo 'stage=$1'
  echo 'DEST=$2'
  echo 'mkdir -p "$stage" || { echo "Cannot create destination backup directory ${stage}." >&2; exit 1; }'
  emit_destination_writable_check
  echo 'mkdir -p "$DEST" || { echo "Cannot create ${DEST}. Create it and change its owner to this user, or choose a directory this user can write." >&2; exit 1; }'
}

# Printed into a script that runs on Server B. DEST must already be set there.
# shellcheck disable=SC2016
emit_destination_writable_check() {
  cat <<'EOF'
dest_parent=$(dirname "$DEST")
if [[ -d "$DEST" ]]; then
  if [[ ! -w "$DEST" || ! -x "$DEST" ]]; then
    echo "Destination directory is not writable by this user: ${DEST}. Change its owner, or choose a directory this user can write." >&2
    exit 1
  fi
elif [[ ! -e "$DEST" ]]; then
  if [[ ! -d "$dest_parent" ]]; then
    mkdir -p "$dest_parent" || {
      echo "Cannot create ${DEST}. Create that directory and change its owner to this user, or choose a directory this user can write." >&2
      exit 1
    }
  fi
  if [[ ! -w "$dest_parent" || ! -x "$dest_parent" ]]; then
    echo "Cannot create ${DEST}. ${dest_parent} is not writable by this user. Create ${DEST} and change its owner to this user, or choose a directory this user can write." >&2
    exit 1
  fi
fi
EOF
}

# The generated file is a script for Server B. Its shell variables must stay literal.
# shellcheck disable=SC2016
write_destination_preflight() {
  local pf=$1
  local volume name driver
  {
    echo 'set -Eeuo pipefail'
    if ((VERBOSE)); then
      echo 'PS4="[remote] + "'
      echo 'set -x'
    fi
    echo 'if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then echo "Destination bash 4.4 or newer is required." >&2; exit 1; fi'
    echo 'for c in docker tar gzip sha256sum awk grep find mkdir timeout df; do command -v "$c" >/dev/null 2>&1 || { echo "Destination is missing command: $c" >&2; exit 1; }; done'
    echo 'case $(uname -s) in'
    echo '  Linux)'
    echo '    tar --version | head -1 | grep -q "GNU tar" || { echo "GNU tar is required on the destination." >&2; exit 1; }'
    printf '    BACKUP_ROOT=%q\n' "$DEST_BACKUP_ROOT"
    echo '    ;;'
    echo '  MINGW*|MSYS*|CYGWIN*)'
    echo '    tar --version | head -1 | grep -Eq "GNU tar|bsdtar" || { echo "GNU tar or bsdtar is required on the destination." >&2; exit 1; }'
    echo '    BACKUP_ROOT="${PROGRAMDATA:-/c/ProgramData}/docker-compose-migration"'
    echo '    ;;'
    echo '  *) echo "Destination OS is not supported: $(uname -s)" >&2; exit 1 ;;'
    echo 'esac'
    echo 'mkdir -p "$BACKUP_ROOT" || { echo "Cannot create destination backup directory ${BACKUP_ROOT}." >&2; exit 1; }'
    echo 'docker info >/dev/null || { echo "Destination user cannot run Docker. Add this user to the docker group, then open a new SSH session so the group applies." >&2; exit 1; }'
    echo 'ver=$(docker compose version --short)'
    echo '[[ "$ver" =~ ^([0-9]+)\.([0-9]+) ]] || { echo "Destination Docker Compose v2.13+ is required (found: $ver)." >&2; exit 1; }'
    echo 'major=${BASH_REMATCH[1]}'
    echo 'minor=${BASH_REMATCH[2]}'
    echo 'if ((major < 2 || (major == 2 && minor < 13))); then echo "Destination Docker Compose v2.13+ is required (found: $ver)." >&2; exit 1; fi'
    echo 'docker compose up --help | grep -q -- "--pull" || { echo "Destination Compose does not support up --pull." >&2; exit 1; }'
    printf 'DEST=%q\n' "$DEST_PROJECT"
    printf 'PROJECT=%q\n' "$PROJECT"
    emit_destination_writable_check
    cat <<'EOF'
refuse_existing_dir() {
  local path=$1 label=$2 blocked
  [[ -e "$path" ]] || return 0
  if [[ ! -d "$path" ]]; then
    echo "${label} already exists: ${path}" >&2
    exit 1
  fi
  if [[ ! -r "$path" || ! -x "$path" ]]; then
    echo "Cannot inspect ${label}: ${path}. This user cannot list it." >&2
    exit 1
  fi
  blocked=$(find "$path" -mindepth 1 -maxdepth 1 -print -quit)
  if [[ -n "$blocked" ]]; then
    echo "${label} is not empty: ${path} contains ${blocked}. Move that aside or choose an empty directory." >&2
    exit 1
  fi
}
refuse_existing_dir "$DEST" "Destination project directory"
if docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}' | grep -q .; then
  echo "A Compose project named '${PROJECT}' already exists on the destination." >&2
  exit 1
fi
EOF
    for volume in "${VOLUME_LIST[@]}"; do
      printf 'if docker volume inspect %q >/dev/null 2>&1; then echo "Volume already exists on the destination: %s" >&2; exit 1; fi\n' "$volume" "$volume"
    done
    for name in "${ENV_OUTSIDE[@]}"; do
      printf 'if [[ -e %q ]]; then echo "Destination path already exists: %s" >&2; exit 1; fi\n' "$name" "$name"
    done
    for name in "${BIND_ABSOLUTE[@]}"; do
      printf 'refuse_existing_dir %q %q\n' "$name" "Destination bind path"
    done
    for name in "${NET_REQUIRED[@]}"; do
      printf 'docker network inspect %q >/dev/null 2>&1 || { echo "Create external network %s on the destination before migrating." >&2; exit 1; }\n' "$name" "$name"
    done
    for name in "${NET_PLAIN[@]}"; do
      driver=${NET_DRIVER[$name]}
      printf 'if docker network inspect %q >/dev/null 2>&1; then got=$(docker network inspect -f %q %q); [[ "$got" == %q ]] || { echo "Network %s exists on the destination with driver $got, expected %s." >&2; exit 1; }; fi\n' \
        "$name" '{{.Driver}}' "$name" "$driver" "$name" "$driver"
    done
    printf 'ARCHIVE_BYTES=%s\n' "$TOTAL_BYTES"
    printf 'DEST_BYTES=%s\n' "$DEST_BYTES"
    printf 'DOCKER_BYTES=%s\n' "$DOCKER_BYTES"
    cat <<'EOF'
declare -A NEED=() AVAIL=()
add_need() {
  local path=$1 bytes=$2 exist line fs avail
  exist=$path
  while [[ ! -e "$exist" ]]; do
    exist=$(dirname "$exist")
  done
  if df -B1 --output=source,avail "$exist" >/dev/null 2>&1; then
    line=$(df -B1 --output=source,avail "$exist" | awk 'NR==2 { print $1, $2 }')
  else
    line=$(df -k "$exist" | awk 'NR==2 { print $1, $4 * 1024 }')
  fi
  fs=${line%% *}
  avail=${line##* }
  NEED[$fs]=$(( ${NEED[$fs]:-0} + bytes ))
  AVAIL[$fs]=$avail
}
add_need "$BACKUP_ROOT" "$ARCHIVE_BYTES"
add_need "$DEST" "$DEST_BYTES"
add_need "$(docker info -f '{{.DockerRootDir}}')" "$DOCKER_BYTES"
for fs in "${!NEED[@]}"; do
  if (( AVAIL[$fs] < NEED[$fs] )); then
    echo "Not enough free space on destination filesystem ${fs} (need ${NEED[$fs]} bytes, have ${AVAIL[$fs]})." >&2
    exit 1
  fi
done
EOF
  } >"$pf"
}

restore_on_destination() {
  remote bash -s -- "$REMOTE_STAGE" "$DEST_PROJECT" "$PROJECT" "$HEALTH_TIMEOUT" "$VERBOSE" <<'REMOTE_SCRIPT'
set -Eeuo pipefail
STAGE=$1
DEST=$2
PROJECT=$3
TIMEOUT=$4
VERBOSE=${5:-0}
if [[ "$VERBOSE" == 1 ]]; then
  PS4='[remote] + '
  set -x
fi
cd "$STAGE"
if [[ "$VERBOSE" == 1 ]]; then
  sha256sum -c SHA256SUMS
else
  sha256sum -c --quiet SHA256SUMS
fi
tar_owner=()
if [[ $(id -u) -eq 0 ]]; then
  help=$(tar --help 2>&1 || true)
  if grep -q numeric-owner <<<"$help"; then
    tar_owner=(--numeric-owner)
  fi
fi
tar_helper_image() {
  local img
  local -a imgs=()
  if mapfile -t imgs < <(docker image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null); then
    :
  fi
  imgs+=(busybox alpine)
  for img in "${imgs[@]}"; do
    [[ -n "$img" && "$img" != "<none>:<none>" ]] || continue
    docker image inspect "$img" >/dev/null 2>&1 || continue
    if docker run --rm --entrypoint tar "$img" --version >/dev/null 2>&1; then
      printf '%s\n' "$img"
      return 0
    fi
  done
  return 1
}
backup_mount() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$PWD"
  else
    printf '%s\n' "$PWD"
  fi
}
restore_host_archive() {
  local archive=$1 helper bind
  if [[ $(id -u) -eq 0 ]]; then
    tar "${tar_owner[@]}" -C / -xzpf "$archive"
    return
  fi
  [[ $(uname -s) == Linux ]] || { echo "Restoring ${archive} onto an absolute path requires root on this destination." >&2; exit 1; }
  helper=$(tar_helper_image) || { echo "No local image contains tar. Keep busybox or alpine on Server B. This script does not pull images." >&2; exit 1; }
  bind=$(backup_mount)
  # The Docker daemon writes the host path as root and keeps archived owners.
  docker run --rm --entrypoint tar \
    -v /:/host \
    -v "${bind}:/backup:ro" \
    "$helper" -C /host -xzpf "/backup/${archive}"
}
restore_volume_archive() {
  local volume=$1 archive=$2 mountpoint helper bind
  mountpoint=$(docker volume inspect -f '{{.Mountpoint}}' "$volume")
  # A normal user cannot write Docker's volume directory. Root inside a
  # container can, and it keeps the archived file owners.
  if [[ $(id -u) -eq 0 && -n "$mountpoint" && -d "$mountpoint" ]]; then
    tar "${tar_owner[@]}" -C "$mountpoint" -xzpf "$archive"
    return
  fi
  helper=$(tar_helper_image) || { echo "Volume '${volume}' is not on a host directory, and no local image contains tar. Keep busybox or alpine locally. This script does not pull images." >&2; exit 1; }
  bind=$(backup_mount)
  docker run --rm --entrypoint tar \
    -v "${volume}:/volume" \
    -v "${bind}:/backup:ro" \
    "$helper" -C /volume -xzf "/backup/${archive}"
}

assert_safe() {
  local archive=$1 member list
  local -a flags
  [[ "$archive" == *.gz ]] && flags=(-tzf) || flags=(-tf)
  list=$(mktemp)
  tar "${flags[@]}" "$archive" >"$list"
  local unsafe=
  while IFS= read -r member || [[ -n "$member" ]]; do
    [[ -n "$member" ]] || continue
    if [[ "$member" == /* || "$member" == "." || "$member" =~ (^|/)\.\.(/|$) ]]; then
      unsafe=$member
      break
    fi
  done <"$list"
  rm -f "$list"
  if [[ -n "$unsafe" ]]; then
    echo "Unsafe path '${unsafe}' in ${archive}" >&2
    exit 1
  fi
}

if [[ -s NETWORKS.tsv ]]; then
  while IFS=$'\t' read -r name driver internal attachable subnet gateway || [[ -n "${name:-}" ]]; do
    [[ -n "${name:-}" ]] || continue
    if docker network inspect "$name" >/dev/null 2>&1; then
      continue
    fi
    args=(docker network create --driver "$driver")
    [[ "$internal" == true ]] && args+=(--internal)
    [[ "$attachable" == true ]] && args+=(--attachable)
    [[ -n "$subnet" ]] && args+=(--subnet "$subnet")
    [[ -n "$gateway" ]] && args+=(--gateway "$gateway")
    args+=("$name")
    if [[ "$VERBOSE" == 1 ]]; then
      "${args[@]}"
    else
      "${args[@]}" >/dev/null
    fi
  done <NETWORKS.tsv
fi

if [[ -s NETWORKS_REQUIRED.txt ]]; then
  while IFS= read -r name || [[ -n "${name:-}" ]]; do
    [[ -n "${name:-}" ]] || continue
    docker network inspect "$name" >/dev/null 2>&1 || {
      echo "External network '${name}' disappeared on the destination." >&2
      exit 1
    }
  done <NETWORKS_REQUIRED.txt
fi

mkdir -p "$DEST"
assert_safe project/project-files.tar.gz
tar "${tar_owner[@]}" -C "$DEST" -xzpf project/project-files.tar.gz

if [[ -f images/project-images.tar ]]; then
  docker load -i images/project-images.tar
fi

if [[ -s VOLUMES.tsv ]]; then
  while IFS=$'\t' read -r index volume || [[ -n "${index:-}" ]]; do
    [[ -n "${index:-}" ]] || continue
    if docker volume inspect "$volume" >/dev/null 2>&1; then
      echo "Volume '${volume}' already exists on the destination." >&2
      exit 1
    fi
    if [[ "$VERBOSE" == 1 ]]; then
      docker volume create "$volume"
    else
      docker volume create "$volume" >/dev/null
    fi
    assert_safe "volumes/volume-${index}.tar.gz"
    restore_volume_archive "$volume" "volumes/volume-${index}.tar.gz"
  done <VOLUMES.tsv
fi

if [[ -s BINDS.tsv ]]; then
  while IFS=$'\t' read -r index kind bindpath || [[ -n "${index:-}" ]]; do
    [[ -n "${index:-}" ]] || continue
    assert_safe "binds/bind-${index}.tar.gz"
    case "$kind" in
      project)
        tar "${tar_owner[@]}" -C "$DEST" -xzpf "binds/bind-${index}.tar.gz"
        ;;
      absolute)
        if [[ $(id -u) -eq 0 ]]; then
          mkdir -p "$(dirname "$bindpath")"
        fi
        restore_host_archive "binds/bind-${index}.tar.gz"
        ;;
      *)
        echo "Unknown bind kind '${kind}'." >&2
        exit 1
        ;;
    esac
  done <BINDS.tsv
fi

if [[ -s ENVFILES.tsv ]]; then
  while IFS=$'\t' read -r index envpath || [[ -n "${index:-}" ]]; do
    [[ -n "${index:-}" ]] || continue
    assert_safe "env/env-${index}.tar.gz"
    if [[ $(id -u) -eq 0 ]]; then
      mkdir -p "$(dirname "$envpath")"
    fi
    restore_host_archive "env/env-${index}.tar.gz"
  done <ENVFILES.tsv
fi

compose_args=()
while IFS= read -r file || [[ -n "${file:-}" ]]; do
  [[ -n "${file:-}" ]] || continue
  [[ -f "${DEST}/${file}" ]] || { echo "Compose file missing on the destination: ${DEST}/${file}" >&2; exit 1; }
  compose_args+=(-f "${DEST}/${file}")
done <COMPOSE_FILES.txt
((${#compose_args[@]} > 0)) || { echo "No Compose files recorded in the backup." >&2; exit 1; }

echo "Recreating Compose project ${PROJECT}..."
docker compose --project-directory "$DEST" -p "$PROJECT" "${compose_args[@]}" up -d --pull never --no-build
docker compose --project-directory "$DEST" -p "$PROJECT" "${compose_args[@]}" ps

echo
echo "Verifying container health and application connectivity (timeout ${TIMEOUT}s)..."
deadline=$((SECONDS + TIMEOUT))
# After the first clean sample, keep watching so a process that exits as it starts is not accepted.
stable_for=10
if ((TIMEOUT < stable_for)); then
  stable_for=$TIMEOUT
fi
stable_since=-1
result=pending
report=()
while ((SECONDS <= deadline)); do
  pending=0
  report=()
  final=0
  if ((SECONDS + 2 > deadline)); then
    final=1
  fi
  mapfile -t names < <(docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}' | LC_ALL=C sort)
  ((${#names[@]} > 0)) || { echo "No containers exist for project ${PROJECT} after recreate." >&2; exit 1; }
  for container in "${names[@]}"; do
    state=$(docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.ExitCode}}|{{.RestartCount}}' "$container")
    IFS='|' read -r status health exitcode restarts <<<"$state"
    line="${container} status=${status} health=${health} exit=${exitcode} restarts=${restarts}"
    must_run=0
    if [[ -f MUST_RUN.txt ]] && grep -Fxq -- "$container" MUST_RUN.txt; then
      must_run=1
    fi
    ready=0
    # Exit 0 is a finished one-shot only when that container was already stopped on Server A.
    if [[ "$must_run" == 0 && "$status" == exited && "$exitcode" == 0 ]]; then
      line+=" oneshot-ok"
      ready=1
    elif [[ "$status" == running && ( "$health" == healthy || "$health" == none ) ]]; then
      port_ok=1
      port_any=0
      while IFS=$'\t' read -r cport hostip hostport || [[ -n "${cport:-}" ]]; do
        [[ -n "${cport:-}" ]] || continue
        port_any=1
        proto=${cport#*/}
        if [[ "$proto" != tcp ]]; then
          line+=" ${cport}=skipped"
          continue
        fi
        target=127.0.0.1
        case "$hostip" in
          "" | 0.0.0.0 | ::) target=127.0.0.1 ;;
          *) target=$hostip ;;
        esac
        if timeout 2 bash -c "echo >/dev/tcp/${target}/${hostport}" >/dev/null 2>&1; then
          line+=" ${cport}@${target}:${hostport}=OK"
        else
          port_ok=0
          line+=" ${cport}@${target}:${hostport}=CLOSED"
        fi
      done < <(docker inspect -f '{{range $p, $conf := .NetworkSettings.Ports}}{{range $conf}}{{$p}}{{"\t"}}{{.HostIp}}{{"\t"}}{{.HostPort}}{{println}}{{end}}{{end}}' "$container")
      if ((port_ok == 1)); then
        ready=1
        if ((port_any == 0)); then
          line+=" no-published-ports"
        fi
      fi
    fi
    if ((ready == 0)); then
      pending=1
      if ((final == 1)); then
        line+=" FAIL"
      else
        line+=" waiting"
      fi
    fi
    report+=("$line")
  done
  printf '  %s\n' "${report[@]}"
  if ((pending == 0)); then
    if ((stable_since < 0)); then
      stable_since=$SECONDS
    fi
    # Pass once the project has stayed up, or the timeout expires while it is up.
    if ((SECONDS - stable_since >= stable_for || final == 1)); then
      result=ok
      break
    fi
  else
    stable_since=-1
    if ((final == 1)); then
      result=fail
      break
    fi
  fi
  sleep 2
done
if [[ "$result" != ok ]]; then
  echo "VERIFY_FAILED"
  exit 2
fi
echo "VERIFY_OK"
REMOTE_SCRIPT
}

main() {
  local c MATCH p wd cf envf svc dep img running_id ref_id run_state
  local type source destination volume_name driver opts mp
  local f f_real rel class classified net label ipam_line
  local subnet gateway internal attachable options ncount
  local project_bytes volume_bytes external_bind_bytes env_bytes image_bytes
  local src_avail pf rc
  local -a CONFIG_ARRAY CONFIG_REAL tar_args still_running=() rsync_opts=()
  local env_tmp env_err inside

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h | --help)
        usage
        exit 0
        ;;
      -v | --verbose)
        VERBOSE=1
        ;;
      *)
        die "Unexpected arguments. Run with --help."
        ;;
    esac
    shift
  done
  case ${MIGRATE_VERBOSE:-} in
    "" | 0 | NO | no) ;;
    1 | YES | yes) VERBOSE=1 ;;
    *) die "MIGRATE_VERBOSE must be 1 or YES." ;;
  esac
  if ((VERBOSE)); then
    log "Verbose tracing enabled."
  fi

  ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))) || die "bash 4.4 or newer is required."

  STOPPED=0
  STAGE=
  PROJECT=
  WORKDIR=
  WORKDIR_REAL=
  DEST_PROJECT=
  SSH_TARGET=
  SSH_PORT=
  REMOTE_STAGE=
  HEALTH_TIMEOUT=${MIGRATE_HEALTH_TIMEOUT:-$HEALTH_TIMEOUT_DEFAULT}
  REL_CONFIGS=()
  VOLUME_LIST=()
  BIND_PROJECT_REL=()
  BIND_ABSOLUTE=()
  BIND_RESOLVED=()
  ENV_INSIDE=()
  ENV_OUTSIDE=()
  IMAGE_LIST=()
  NET_REQUIRED=()
  NET_PLAIN=()
  PROJECT_CONTAINERS=()
  MUST_RUN=()
  COMPOSE_FILE_ARGS=()
  declare -A MATCH_PROJECTS=()
  declare -A VOLUME_MP=()
  declare -A IMAGE_ID=()
  declare -A SERVICE_OF=()
  declare -A DEPENDS_OF=()
  declare -A ENV_SEEN=()
  declare -A NET_DRIVER=()
  declare -A NET_KIND=()
  declare -A NET_INTERNAL=()
  declare -A NET_ATTACHABLE=()
  declare -A NET_SUBNET=()
  declare -A NET_GATEWAY=()
  declare -a NET_NAMES=()

  trap 'on_err $?' ERR
  umask 077

  configure_source
  local -a tools=(docker ssh tar gzip sha256sum awk grep find du df xargs hostname readlink basename dirname mktemp timeout id sort)
  if [[ "$HOST_OS" == linux ]]; then
    tools+=(flock)
  fi
  for c in "${tools[@]}"; do
    need "$c"
  done
  if ((VERBOSE)); then
    install_verbose_wrappers
  fi
  accept_tar
  docker info >/dev/null 2>&1 || die "Docker is not running."
  check_compose
  [[ "$HEALTH_TIMEOUT" =~ ^[0-9]+$ ]] || die "MIGRATE_HEALTH_TIMEOUT must be a number of seconds."
  ((HEALTH_TIMEOUT >= 1 && HEALTH_TIMEOUT <= 3600)) || die "MIGRATE_HEALTH_TIMEOUT must be between 1 and 3600."

  echo "=============================================="
  echo "       DOCKER COMPOSE COLD MIGRATION"
  echo "=============================================="
  echo "This migrates one Compose project from Server A (this host) to Server B."
  echo "Server A is stopped and kept for rollback. The backup is not deleted."
  echo

  log "1. Container keyword"
  if [[ -n "${MIGRATE_MATCH:-}" ]]; then
    MATCH=$MIGRATE_MATCH
  else
    read -r -p "Container name or matching keyword: " MATCH
  fi
  [[ -n "$MATCH" ]] || die "A search term is required."

  log "2. Searching running and stopped containers"
  mapfile -t MATCHES < <(docker ps -a --format '{{.Names}}' | grep -iF -- "$MATCH" || true)
  ((${#MATCHES[@]} > 0)) || die "No containers matched '${MATCH}'."

  echo
  echo "3. Matching containers:"
  printf '  %s\n' "${MATCHES[@]}"

  for c in "${MATCHES[@]}"; do
    p=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project" }}' "$c")
    if blank_label "$p"; then
      die "Matched container '${c}' is not managed by Docker Compose. Use a narrower Compose-managed match."
    fi
    MATCH_PROJECTS["$p"]=1
  done
  mapfile -t PROJECTS < <(printf '%s\n' "${!MATCH_PROJECTS[@]}" | LC_ALL=C sort)
  for PROJECT in "${PROJECTS[@]}"; do
    [[ "$PROJECT" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "Unusual Compose project name '${PROJECT}'. Manual review required."
  done
  if ((${#PROJECTS[@]} > 1)); then
    echo
    echo "The keyword matched containers from multiple Compose projects:"
    printf '  %s\n' "${PROJECTS[@]}"
    echo "Each project will be migrated in full, one at a time, in the order above."
    echo "Containers in those projects are included even when the keyword did not match their names."
    echo "Server B is asked once. Each project then asks for its own directory and a separate YES."
    if [[ -n "${MIGRATE_DEST_PROJECT:-}" ]]; then
      die "MIGRATE_DEST_PROJECT applies to one project. Unset it so each project is placed in its own directory."
    fi
  fi

  project_index=0
  MIGRATED_NOTES=()
  for PROJECT in "${PROJECTS[@]}"; do
    project_index=$((project_index + 1))
    reset_project_state
    if ((${#PROJECTS[@]} > 1)); then
      echo
      log "Compose project ${project_index} of ${#PROJECTS[@]}: ${PROJECT}"
    fi

  log "4. Identifying Compose project and dependencies"
  mapfile -t PROJECT_CONTAINERS < <(
    docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}' | LC_ALL=C sort
  )
  ((${#PROJECT_CONTAINERS[@]} > 0)) || die "No containers found for project '${PROJECT}'."
  FIRST=${PROJECT_CONTAINERS[0]}
  WORKDIR=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$FIRST")
  CONFIG_FILES=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' "$FIRST")
  ENV_LABEL=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.environment_file" }}' "$FIRST")
  [[ -n "$WORKDIR" && "$WORKDIR" != "<no value>" ]] || die "Could not identify the Compose working directory."
  [[ -n "$CONFIG_FILES" && "$CONFIG_FILES" != "<no value>" ]] || die "Could not identify Compose configuration files."

  for c in "${PROJECT_CONTAINERS[@]}"; do
    p=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project" }}' "$c")
    wd=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$c")
    cf=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' "$c")
    envf=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.environment_file" }}' "$c")
    [[ "$p" == "$PROJECT" && "$wd" == "$WORKDIR" && "$cf" == "$CONFIG_FILES" && "$envf" == "$ENV_LABEL" ]] || \
      die "Inconsistent Compose metadata found on '${c}'. Manual review required."
    svc=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.service" }}' "$c")
    dep=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.depends_on" }}' "$c")
    blank_label "$svc" && svc=
    blank_label "$dep" && dep=
    SERVICE_OF["$c"]=$svc
    DEPENDS_OF["$c"]=${dep:-none}
    run_state=$(docker inspect -f '{{.State.Status}}' "$c")
    case "$run_state" in
      running | restarting) MUST_RUN+=("$c") ;;
    esac
  done
  WORKDIR=$(translate_mount_source "$WORKDIR")
  [[ -d "$WORKDIR" ]] || die "Could not identify the Compose working directory."
  WORKDIR_REAL=$(readlink -f "$WORKDIR")

  IFS=',' read -r -a CONFIG_ARRAY <<<"$CONFIG_FILES"
  REL_CONFIGS=()
  CONFIG_REAL=()
  COMPOSE_FILE_ARGS=()
  for f in "${CONFIG_ARRAY[@]}"; do
    f=$(translate_mount_source "$f")
    [[ -f "$f" ]] || die "Compose file not found: ${f}"
    f_real=$(readlink -f "$f")
    [[ "$f_real" == "$WORKDIR_REAL"/* ]] || die "Compose file '${f}' is outside '${WORKDIR}'. Move it inside the project directory or adapt the migration."
    rel=${f_real#"${WORKDIR_REAL}/"}
    case "$rel" in
      /* | .. | ../* | */.. | */../* | *'*'* | *'?'* | *'['*)
        die "Unsafe Compose file path '${f}'."
        ;;
    esac
    REL_CONFIGS+=("$rel")
    CONFIG_REAL+=("$f_real")
    COMPOSE_FILE_ARGS+=(-f "$f_real")
  done
  ((${#REL_CONFIGS[@]} > 0)) || die "No Compose files found."

  log "5. Discovering project resources"
  for c in "${PROJECT_CONTAINERS[@]}"; do
    while IFS=$'\x1f' read -r type source destination volume_name || [[ -n "${type:-}" ]]; do
      [[ -n "${type:-}" ]] || continue
      case "$type" in
        volume)
          [[ -n "$volume_name" ]] || die "Anonymous volume on '${c}' (${destination}). Manual review required."
          [[ "$volume_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "Volume name '${volume_name}' has unsupported characters."
          driver=$(docker volume inspect -f '{{.Driver}}' "$volume_name")
          [[ "$driver" == local ]] || die "Volume '${volume_name}' uses driver '${driver}'. Only the local driver is supported."
          opts=$(docker volume inspect -f '{{json .Options}}' "$volume_name")
          [[ "$opts" == null || "$opts" == "{}" ]] || die "Volume '${volume_name}' has local driver options (${opts}). Manual review required."
          mp=$(docker volume inspect -f '{{.Mountpoint}}' "$volume_name")
          if [[ "$HOST_OS" == linux && ! -d "$mp" ]]; then
            die "Volume mountpoint unavailable for '${volume_name}': ${mp}"
          fi
          VOLUME_MP["$volume_name"]=$mp
          ;;
        bind)
          source=$(translate_mount_source "$source")
          classified=$(classify_bind "$source" "$WORKDIR_REAL")
          class=${classified%%$'\t'*}
          rel=${classified#*$'\t'}
          case "$class" in
            skip) log "Skipping bind mount '${source}' on ${c}." ;;
            project)
              BIND_PROJECT_REL+=("$rel")
              BIND_RESOLVED+=("$(readlink -f "$source")")
              ;;
            absolute)
              BIND_ABSOLUTE+=("$rel")
              BIND_RESOLVED+=("$rel")
              ;;
            *) die "Internal error classifying bind '${source}'." ;;
          esac
          ;;
        tmpfs)
          log "Skipping tmpfs mount on ${c} (${destination}). Compose will recreate it."
          ;;
        *)
          die "Unsupported mount type '${type}' on '${c}'."
          ;;
      esac
    done < <(docker inspect -f '{{range .Mounts}}{{.Type}}{{"\x1f"}}{{.Source}}{{"\x1f"}}{{.Destination}}{{"\x1f"}}{{.Name}}{{println}}{{end}}' "$c")

    img=$(docker inspect -f '{{.Config.Image}}' "$c")
    [[ -n "$img" ]] || die "Container '${c}' has no image reference."
    running_id=$(docker inspect -f '{{.Image}}' "$c")
    ref_id=$(docker image inspect -f '{{.Id}}' "$img") || die "Image '${img}' for container '${c}' is not present locally."
    [[ "$running_id" == "$ref_id" ]] || die "Container '${c}' is not running the current '${img}' image (container ${running_id}, tag ${ref_id}). Retag the image or migrate it manually."
    IMAGE_ID["$img"]=$ref_id
  done

  if ((${#BIND_RESOLVED[@]} > 0)); then
    assert_no_bind_overlap "${BIND_RESOLVED[@]}"
  fi
  if ((${#VOLUME_MP[@]} > 0)); then
    mapfile -t VOLUME_LIST < <(printf '%s\n' "${!VOLUME_MP[@]}" | LC_ALL=C sort)
  fi
  if ((${#BIND_PROJECT_REL[@]} > 0)); then
    mapfile -t BIND_PROJECT_REL < <(printf '%s\n' "${BIND_PROJECT_REL[@]}" | LC_ALL=C sort -u)
  fi
  if ((${#BIND_ABSOLUTE[@]} > 0)); then
    mapfile -t BIND_ABSOLUTE < <(printf '%s\n' "${BIND_ABSOLUTE[@]}" | LC_ALL=C sort -u)
  fi
  if ((${#IMAGE_ID[@]} > 0)); then
    mapfile -t IMAGE_LIST < <(printf '%s\n' "${!IMAGE_ID[@]}" | LC_ALL=C sort)
  fi

  if [[ -f "${WORKDIR_REAL}/.env" ]]; then
    ENV_SEEN["$(readlink -f "${WORKDIR_REAL}/.env")"]=1
  fi
  if ! blank_label "$ENV_LABEL"; then
    IFS=',' read -r -a env_parts <<<"$ENV_LABEL"
    for f in "${env_parts[@]}"; do
      f=$(translate_mount_source "$f")
      [[ -f "$f" ]] || die "Compose environment file from container metadata was not found: ${f}"
      ENV_SEEN["$(readlink -f "$f")"]=1
    done
  fi
  for f in "${CONFIG_REAL[@]}"; do
    env_tmp=$(mktemp)
    env_err=$(mktemp)
    if ! parse_env_files "$f" >"$env_tmp" 2>"$env_err"; then
      cat "$env_err" >&2
      rm -f "$env_tmp" "$env_err"
      die "Could not read environment files referenced by ${f}."
    fi
    rm -f "$env_err"
    while IFS= read -r source || [[ -n "${source:-}" ]]; do
      [[ -n "${source:-}" ]] || continue
      ENV_SEEN["$source"]=1
    done <"$env_tmp"
    rm -f "$env_tmp"
  done
  for source in "${!ENV_SEEN[@]}"; do
    if [[ "$source" == "$WORKDIR_REAL"/* ]]; then
      ENV_INSIDE+=("$source")
    else
      case "$source" in
        *$'\n'* | *$'\t'* | *'*'* | *'?'* | *'['*)
          die "Environment file path contains unsupported characters: ${source}"
          ;;
      esac
      ENV_OUTSIDE+=("$source")
    fi
  done
  if ((${#ENV_INSIDE[@]} > 0)); then
    mapfile -t ENV_INSIDE < <(printf '%s\n' "${ENV_INSIDE[@]}" | LC_ALL=C sort -u)
  fi
  if ((${#ENV_OUTSIDE[@]} > 0)); then
    mapfile -t ENV_OUTSIDE < <(printf '%s\n' "${ENV_OUTSIDE[@]}" | LC_ALL=C sort -u)
  fi

  for c in "${PROJECT_CONTAINERS[@]}"; do
    while IFS= read -r net || [[ -n "${net:-}" ]]; do
      [[ -n "${net:-}" ]] || continue
      [[ -n "${NET_KIND[$net]:-}" ]] && continue
      case "$net" in
        bridge | host | none)
          NET_KIND["$net"]=builtin
          NET_NAMES+=("$net")
          continue
          ;;
      esac
      [[ "$net" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "Network name '${net}' has unsupported characters."
      label=$(docker network inspect -f '{{ index .Labels "com.docker.compose.project" }}' "$net")
      driver=$(docker network inspect -f '{{.Driver}}' "$net")
      options=$(docker network inspect -f '{{json .Options}}' "$net")
      internal=$(docker network inspect -f '{{.Internal}}' "$net")
      attachable=$(docker network inspect -f '{{.Attachable}}' "$net")
      mapfile -t ipam < <(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{"\t"}}{{.Gateway}}{{println}}{{end}}' "$net")
      subnet=
      gateway=
      ncount=0
      for ipam_line in "${ipam[@]}"; do
        [[ -n "$ipam_line" ]] || continue
        ncount=$((ncount + 1))
        subnet=${ipam_line%%$'\t'*}
        gateway=${ipam_line#*$'\t'}
        [[ "$gateway" == "$ipam_line" ]] && gateway=
      done
      NET_DRIVER["$net"]=$driver
      NET_INTERNAL["$net"]=$internal
      NET_ATTACHABLE["$net"]=$attachable
      NET_SUBNET["$net"]=$subnet
      NET_GATEWAY["$net"]=$gateway
      if [[ "$label" == "$PROJECT" ]]; then
        NET_KIND["$net"]=compose
      elif [[ "$driver" == bridge && ( "$options" == null || "$options" == "{}" ) && "$ncount" -le 1 ]]; then
        NET_KIND["$net"]=external-plain
        NET_PLAIN+=("$net")
      else
        NET_KIND["$net"]=external-custom
        NET_REQUIRED+=("$net")
      fi
      NET_NAMES+=("$net")
    done < <(docker inspect -f '{{range $name, $conf := .NetworkSettings.Networks}}{{$name}}{{println}}{{end}}' "$c")
  done

  echo
  echo "Compose project:     ${PROJECT}"
  echo "Working directory:   ${WORKDIR_REAL}"
  echo "Compose files:"
  printf '  %s\n' "${REL_CONFIGS[@]}"
  echo "Environment files:"
  if ((${#ENV_INSIDE[@]} + ${#ENV_OUTSIDE[@]} == 0)); then
    echo "  (none)"
  else
    printf '  %s\n' "${ENV_INSIDE[@]}" "${ENV_OUTSIDE[@]}"
  fi
  echo "Containers and dependencies:"
  for c in "${PROJECT_CONTAINERS[@]}"; do
    printf '  %s  service=%s  depends_on=%s\n' "$c" "${SERVICE_OF[$c]}" "${DEPENDS_OF[$c]}"
  done
  docker ps -a --filter "label=com.docker.compose.project=${PROJECT}" \
    --format '  {{.Names}}  |  {{.Image}}  |  {{.Status}}  |  {{.Ports}}'
  echo "Named volumes:"
  if ((${#VOLUME_LIST[@]} == 0)); then
    echo "  (none)"
  else
    for volume_name in "${VOLUME_LIST[@]}"; do
      printf '  %s  ->  %s\n' "$volume_name" "${VOLUME_MP[$volume_name]}"
    done
  fi
  echo "Bind mounts:"
  if ((${#BIND_PROJECT_REL[@]} + ${#BIND_ABSOLUTE[@]} == 0)); then
    echo "  (none)"
  fi
  for rel in "${BIND_PROJECT_REL[@]}"; do
    printf '  %s/%s  (moves with the project directory)\n' "$WORKDIR_REAL" "$rel"
  done
  for source in "${BIND_ABSOLUTE[@]}"; do
    printf '  %s  (restored to the same absolute path)\n' "$source"
  done
  echo "Networks:"
  if ((${#NET_NAMES[@]} == 0)); then
    echo "  (none)"
  else
    for net in "${NET_NAMES[@]}"; do
      printf '  %s  (%s)\n' "$net" "${NET_KIND[$net]}"
    done
  fi
  echo "Images:"
  for img in "${IMAGE_LIST[@]}"; do
    printf '  %s  %s\n' "$img" "${IMAGE_ID[$img]}"
  done

  compose_invoke config >/dev/null

  echo
  if [[ -n "${SSH_TARGET:-}" ]]; then
    log "Using Server B ${SSH_TARGET} port ${SSH_PORT}."
  elif [[ -n "${MIGRATE_SSH_TARGET:-}" ]]; then
    SSH_TARGET=$MIGRATE_SSH_TARGET
  else
    read -r -p "Destination SSH target (Server B, e.g. root@192.0.2.20): " SSH_TARGET
  fi
  [[ "$SSH_TARGET" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.:-]+$ ]] || die "Invalid SSH target."
  if [[ -z "${SSH_PORT:-}" ]]; then
    if [[ -v MIGRATE_SSH_PORT ]]; then
      SSH_PORT=${MIGRATE_SSH_PORT:-22}
    elif [[ -n "${MIGRATE_SSH_TARGET:-}" ]]; then
      SSH_PORT=22
    else
      read -r -p "Destination SSH port [22]: " SSH_PORT
      SSH_PORT=${SSH_PORT:-22}
    fi
  fi
  [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || die "Invalid SSH port."
  ((SSH_PORT >= 1 && SSH_PORT <= 65535)) || die "Invalid SSH port."
  SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -p "$SSH_PORT")
  probe_destination
  if [[ "$DEST_OS" == linux && "$DEST_UID" != 0 ]]; then
    log "Server B user is uid ${DEST_UID}, not root."
    log "Backup directory: ${DEST_BACKUP_ROOT}"
    log "Default project directory: ${DEST_DEFAULT_ROOT}/${PROJECT}"
    if ((${#BIND_ABSOLUTE[@]} > 0)); then
      log "Absolute bind mounts are restored through Docker:"
      printf '  %s\n' "${BIND_ABSOLUTE[@]}"
    fi
    if ((${#ENV_OUTSIDE[@]} > 0)); then
      log "Environment files outside the project are restored through Docker:"
      printf '  %s\n' "${ENV_OUTSIDE[@]}"
    fi
  fi
  if [[ -n "${MIGRATE_DEST_PROJECT:-}" ]]; then
    DEST_PROJECT=$MIGRATE_DEST_PROJECT
  elif [[ -n "${MIGRATE_SSH_TARGET:-}" ]]; then
    DEST_PROJECT="${DEST_DEFAULT_ROOT}/${PROJECT}"
  else
    read -r -p "Destination project directory [${DEST_DEFAULT_ROOT}/${PROJECT}]: " DEST_PROJECT
    DEST_PROJECT=${DEST_PROJECT:-"${DEST_DEFAULT_ROOT}/${PROJECT}"}
  fi
  DEST_PROJECT=$(normalize_dest_path "$DEST_PROJECT")
  valid_dest_path "$DEST_PROJECT" || die "Destination path must be an absolute Linux path or a Windows drive path, without '.' or '..' segments."

  for source in "${BIND_ABSOLUTE[@]}"; do
    require_same_layout_or_absolute "Bind mount" "$source"
  done
  for source in "${ENV_OUTSIDE[@]}"; do
    require_same_layout_or_absolute "Environment file" "$source"
  done

  log "Measuring data to migrate..."
  project_bytes=$(dir_bytes "$WORKDIR_REAL")
  volume_bytes=0
  for volume_name in "${VOLUME_LIST[@]}"; do
    volume_bytes=$((volume_bytes + $(volume_disk_bytes "$volume_name" "${VOLUME_MP[$volume_name]}")))
  done
  external_bind_bytes=0
  for source in "${BIND_ABSOLUTE[@]}"; do
    external_bind_bytes=$((external_bind_bytes + $(dir_bytes "$source")))
  done
  env_bytes=0
  for source in "${ENV_OUTSIDE[@]}"; do
    env_bytes=$((env_bytes + $(dir_bytes "$source")))
  done
  image_bytes=0
  for img in "${IMAGE_LIST[@]}"; do
    image_bytes=$((image_bytes + $(docker image inspect -f '{{.Size}}' "$img")))
  done
  TOTAL_BYTES=$((project_bytes + volume_bytes + external_bind_bytes + env_bytes + image_bytes))
  DEST_BYTES=$((project_bytes + external_bind_bytes + env_bytes))
  DOCKER_BYTES=$((volume_bytes + image_bytes))
  src_avail=$(df_avail "$BACKUP_ROOT")
  ((src_avail >= TOTAL_BYTES)) || die "Not enough free space on ${BACKUP_ROOT} (need ${TOTAL_BYTES} bytes, have ${src_avail})."

  echo
  echo "Approximate size:    $(human_bytes "$TOTAL_BYTES")"
  echo "  project and binds: $(human_bytes "$project_bytes")"
  echo "  named volumes:     $(human_bytes "$volume_bytes")"
  echo "  external binds:    $(human_bytes "$external_bind_bytes")"
  echo "  external env files:$(human_bytes "$env_bytes")"
  echo "  images:            $(human_bytes "$image_bytes")"
  echo "Free space on ${BACKUP_ROOT}: $(human_bytes "$src_avail")"

  log "Checking Server B..."
  pf=$(mktemp)
  write_destination_preflight "$pf"
  if ! remote bash -s <"$pf"; then
    rm -f "$pf"
    die "Destination preflight failed."
  fi
  rm -f "$pf"

  echo
  confirm "STOP Compose project '${PROJECT}' on Server A and migrate it to ${SSH_TARGET}:${DEST_PROJECT}?"

  acquire_migration_lock

  STAMP=$(date +%Y%m%d-%H%M%S-%N)
  STAGE="${BACKUP_ROOT}/docker-compose-migration-${PROJECT}-${STAMP}"
  REMOTE_STAGE="${DEST_BACKUP_ROOT}/$(basename "$STAGE")"
  mkdir -p "$STAGE"/{project,volumes,binds,images,env}

  log "6. Stopping only Compose project ${PROJECT}"
  STOPPED=1
  compose_invoke stop
  mapfile -t still_running < <(docker ps --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Names}}')
  if ((${#still_running[@]} > 0)); then
    if ((VERBOSE)); then
      docker stop "${still_running[@]}"
    else
      docker stop "${still_running[@]}" >/dev/null
    fi
  fi

  log "7. Backing up configuration and data"
  tar_args=(-czpf "${STAGE}/project/project-files.tar.gz")
  for rel in "${BIND_PROJECT_REL[@]}"; do
    tar_args+=(--exclude="./${rel}" --exclude="./${rel}/*")
  done
  tar_args+=(-C "$WORKDIR_REAL" .)
  run_tar "${STAGE}/project/project-files.tar.gz" "${tar_args[@]}"

  : >"${STAGE}/VOLUMES.tsv"
  i=0
  for volume_name in "${VOLUME_LIST[@]}"; do
    i=$((i + 1))
    mp=$(docker volume inspect -f '{{.Mountpoint}}' "$volume_name")
    copy_volume_out "$volume_name" "${STAGE}/volumes/volume-${i}.tar.gz" "$mp"
    printf '%s\t%s\n' "$i" "$volume_name" >>"${STAGE}/VOLUMES.tsv"
  done

  : >"${STAGE}/BINDS.tsv"
  for rel in "${BIND_PROJECT_REL[@]}"; do
    i=$((i + 1))
    run_tar "${STAGE}/binds/bind-${i}.tar.gz" -czpf "${STAGE}/binds/bind-${i}.tar.gz" -C "$WORKDIR_REAL" "$rel"
    printf '%s\tproject\t%s\n' "$i" "$rel" >>"${STAGE}/BINDS.tsv"
  done
  for source in "${BIND_ABSOLUTE[@]}"; do
    i=$((i + 1))
    rel=${source#/}
    run_tar "${STAGE}/binds/bind-${i}.tar.gz" -czpf "${STAGE}/binds/bind-${i}.tar.gz" -C / "$rel"
    printf '%s\tabsolute\t%s\n' "$i" "$source" >>"${STAGE}/BINDS.tsv"
  done

  : >"${STAGE}/ENVFILES.tsv"
  for source in "${ENV_OUTSIDE[@]}"; do
    inside=0
    for rel in "${BIND_ABSOLUTE[@]}"; do
      [[ "$source" == "$rel" || "$source" == "$rel"/* ]] && inside=1
    done
    for rel in "${BIND_PROJECT_REL[@]}"; do
      [[ "$source" == "${WORKDIR_REAL}/${rel}" || "$source" == "${WORKDIR_REAL}/${rel}"/* ]] && inside=1
    done
    ((inside == 0)) || continue
    i=$((i + 1))
    rel=${source#/}
    run_tar "${STAGE}/env/env-${i}.tar.gz" -czpf "${STAGE}/env/env-${i}.tar.gz" -C / "$rel"
    printf '%s\t%s\n' "$i" "$source" >>"${STAGE}/ENVFILES.tsv"
  done

  : >"${STAGE}/NETWORKS.tsv"
  : >"${STAGE}/NETWORKS_REQUIRED.txt"
  for net in "${NET_PLAIN[@]}"; do
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$net" "${NET_DRIVER[$net]}" "${NET_INTERNAL[$net]}" "${NET_ATTACHABLE[$net]}" \
      "${NET_SUBNET[$net]}" "${NET_GATEWAY[$net]}" >>"${STAGE}/NETWORKS.tsv"
  done
  if ((${#NET_REQUIRED[@]} > 0)); then
    printf '%s\n' "${NET_REQUIRED[@]}" >>"${STAGE}/NETWORKS_REQUIRED.txt"
  fi
  printf '%s\n' "${REL_CONFIGS[@]}" >"${STAGE}/COMPOSE_FILES.txt"
  if ((${#MUST_RUN[@]} > 0)); then
    printf '%s\n' "${MUST_RUN[@]}" >"${STAGE}/MUST_RUN.txt"
  else
    : >"${STAGE}/MUST_RUN.txt"
  fi

  if ((${#IMAGE_LIST[@]} > 0)); then
    docker save -o "${STAGE}/images/project-images.tar" "${IMAGE_LIST[@]}"
    assert_archive_members_safe "${STAGE}/images/project-images.tar"
  fi

  {
    echo "created=$(date -Is)"
    echo "source_host=$(hostname -f 2>/dev/null || hostname)"
    echo "compose_project=${PROJECT}"
    echo "source_workdir=${WORKDIR_REAL}"
    echo "destination=${SSH_TARGET}:${DEST_PROJECT}"
    echo "health_timeout=${HEALTH_TIMEOUT}"
    echo "total_bytes=${TOTAL_BYTES}"
    emit_kv container "${PROJECT_CONTAINERS[@]}"
    emit_kv volume "${VOLUME_LIST[@]}"
    emit_kv bind "${BIND_PROJECT_REL[@]}" "${BIND_ABSOLUTE[@]}"
    emit_kv env "${ENV_INSIDE[@]}" "${ENV_OUTSIDE[@]}"
    emit_kv network "${NET_NAMES[@]}"
    emit_kv image "${IMAGE_LIST[@]}"
  } >"${STAGE}/MANIFEST.txt"

  log "Generating checksums..."
  (
    cd "$STAGE"
    find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  ) >"${STAGE}/SHA256SUMS"
  if ((VERBOSE)); then
    (cd "$STAGE" && sha256sum -c SHA256SUMS)
  else
    (cd "$STAGE" && sha256sum -c --quiet SHA256SUMS)
  fi
  log "Local checksums verified."

  log "8. Transferring backup to ${SSH_TARGET}:${REMOTE_STAGE}"
  write_remote_stage_setup | remote bash -s -- "$REMOTE_STAGE" "$DEST_PROJECT"
  if type -P rsync >/dev/null 2>&1; then
    rsync_opts=(-aH --numeric-ids)
    if ((VERBOSE)); then
      if command rsync --help 2>&1 | grep -q progress2; then
        rsync_opts+=("--info=progress2,stats2")
      else
        rsync_opts+=(-v --stats)
      fi
    fi
    rsync "${rsync_opts[@]}" \
      -e "ssh -p ${SSH_PORT} -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=4" \
      "${STAGE}/" "${SSH_TARGET}:${REMOTE_STAGE}/"
  else
    log "rsync is not installed; copying the backup with tar over SSH."
    tar -C "$STAGE" -czf - . | remote "tar -C $(q "$REMOTE_STAGE") -xzf -"
  fi

  log "9. Restoring data on Server B and 10. recreating containers"
  # Verification exits 2 on purpose. Leave the ERR trap off so that status
  # is handled here instead of as a crashed ssh command.
  trap - ERR
  set +e
  restore_on_destination
  rc=$?
  set -e
  trap 'on_err $?' ERR
  echo
  if ((rc == 2)); then
    echo "VERIFY_FAILED"
    echo "Restore finished, but health or application connectivity checks failed."
    echo "Source backup kept: ${STAGE}"
    echo "Destination staging kept: ${SSH_TARGET}:${REMOTE_STAGE}"
    echo "Source project '${PROJECT}' is stopped and was not deleted."
    echo "Rollback:"
    print_rollback
    if ((${#COMPLETED_PROJECTS[@]} > 0)); then
      echo "These projects were already migrated and left stopped on Server A:"
      printf '  %s\n' "${COMPLETED_PROJECTS[@]}"
    fi
    echo "The backup is kept until you delete it."
    exit 2
  fi
  if ((rc != 0)); then
    die "Restore on Server B failed (exit ${rc}). Source backup kept: ${STAGE}"
  fi

  echo
  log "11. Verification passed (VERIFY_OK)."
  echo
  echo "12. Server A backup is preserved until you delete it."
  echo "Source project:      ${PROJECT} (stopped, not deleted)"
  echo "Source backup:       ${STAGE}"
  echo "Destination project: ${SSH_TARGET}:${DEST_PROJECT}"
  echo "Destination staging: ${SSH_TARGET}:${REMOTE_STAGE}"
  echo
  echo "Rollback:"
  print_rollback
  echo
  echo "IMPORTANT:"
  echo "1. Test the application on Server B, including database-backed functions."
  echo "2. Verify DNS, firewall, reverse-proxy settings, and external dependencies."
  echo "3. Do not start Server A again until you mean to roll back or have cut over."
  echo "4. This script does not delete source containers, source volumes, or either backup."
    COMPLETED_PROJECTS+=("$PROJECT")
    MIGRATED_NOTES+=("${PROJECT}  backup ${STAGE}  ->  ${SSH_TARGET}:${DEST_PROJECT}")
  done
  if ((${#PROJECTS[@]} > 1)); then
    echo
    echo "Migrated ${#PROJECTS[@]} Compose projects. Each source project is stopped and was not deleted."
    printf '  %s\n' "${MIGRATED_NOTES[@]}"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi

#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: iimani
# License: MIT | https://github.com/community-scripts/DevScripts/raw/main/LICENSE

# Updates the app in one Proxmox VE LXC, checks that it still answers, and
# restores the backup taken just before if it does not. Run it on the node that
# hosts the LXC; --help has the options and the config file format.
#
#   bash -c "$(curl -fsSL .../tools/pve/lxc-safe-update.sh)"
#   bash -c "$(curl -fsSL .../tools/pve/lxc-safe-update.sh)" -- --dry-run 115
#
# A rollback is a forced "pct restore" over the LXC.

set -uo pipefail

EX_OK=0           # updated and healthy
EX_USAGE=2        # bad command line
EX_REFUSED=10     # nothing changed: refused, or the pre-check failed
EX_SKIPPED=11     # nothing changed: the app's update declined to run
EX_PRECHECK=12    # backup taken, but the app did not come back; not updated
EX_BACKUP=20      # backup failed; not updated
EX_ROLLED_BACK=30 # update failed, backup restored, app healthy
EX_UNHEALTHY=31   # update failed, backup restored, app still not healthy
EX_ROLLBACK_FAILED=40
EX_INTERRUPTED=130 # interrupted before the update; nothing updated

RAW_BASE="https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct"
DEFAULT_CONFIG=/etc/lxc-safe-update/checks.conf

# Overridable for the tests.
LOG_ROOT="${LSU_LOG_DIR:-/var/log/lxc-safe-update}"
LOCK_DIR="${LSU_LOCK_DIR:-/run/lock}"
VZDUMP_CONF="${LSU_VZDUMP_CONF:-/etc/vzdump.conf}"

STORAGE=""
CONFIG=""
UPDATE_TIMEOUT=1800
HEALTH_TIMEOUT=300
DRY_RUN=0
VMID=""

RUN_DIR=""
LOG=""
INTERRUPTED=0
TERMINATED=0
CHILD_PID=""
FORWARD_INT=0

CHECK_KIND="" # http | https | tcp | unit
CHECK_PORT=""
CHECK_PATH=""
CHECK_STATUS="" # required HTTP status; empty means "anything below 500"
CHECK_TEXT=""
CHECK_UNIT=""
CHECK_SOURCE=""
BASELINE=""

OSTYPE_CT=""
SLUG=""
APP_SCRIPT=""
BACKUP_VOLID=""
ROOT_STORAGE=""
ROOT_VOLUME=""
HWADDR=""
NET_NAME=eth0
UNPRIVILEGED=0
RAISED=0
OLD_CORES=""
OLD_MEMORY=""

YW=$'\033[33m'
RD=$'\033[01;31m'
GN=$'\033[1;92m'
CL=$'\033[m'

header_info() {
  [[ -t 1 ]] || return 0
  clear
  cat <<"EOF"
    __   _  ________   _____       ____        __  __          __      __
   / /  | |/ / ____/  / ___/____ _/ __/__     / / / /___  ____/ /___ _/ /____
  / /   |   / /       \__ \/ __ `/ /_/ _ \   / / / / __ \/ __  / __ `/ __/ _ \
 / /___/   / /___    ___/ / /_/ / __/  __/  / /_/ / /_/ / /_/ / /_/ / /_/  __/
/_____/_/|_\____/   /____/\__,_/_/  \___/   \____/ .___/\__,_/\__,_/\__/\___/
                                                /_/

EOF
}

usage() {
  cat <<USAGE
Usage: lxc-safe-update.sh [options] [vmid]

Run as root on the Proxmox VE node that hosts the LXC. One LXC per run. On a
terminal, a missing VMID or backup storage is asked for.

  --dry-run              detect and run the pre-check, change nothing
  --storage NAME         backup storage; required without a terminal
  --config FILE          checks and never-automatic list
                         (default: $DEFAULT_CONFIG)
  --update-timeout SEC   default 1800
  --health-timeout SEC   default 300
  -h, --help

With bash -c "\$(curl ...)", write -- before the options. A failed download
there runs nothing and exits 0, so for unattended use download the file first.

Config file (optional). One health check per VMID, which then replaces
auto-detection, and a list of LXCs this script must never touch:
  never <vmid>...
  <vmid> http|https :PORT[/path] [status=NNN] [text=expected text]
  <vmid> tcp :PORT
  <vmid> unit <service name>
for example:
  never 100 101
  115 http :8989/ping

A rollback does not bring back files on bind or device mounts, or data the app
keeps elsewhere (external database, network share).

The backup is kept, but it is an ordinary backup of the LXC: a later backup or
prune job may remove it. Protect it to keep it.

Ctrl-C during the update or its health check rolls back; earlier it stops with
nothing updated; during a rollback it is ignored. A lost SSH session does not
stop the run. SIGTERM during or after the update, or a node that is shutting
down, starts no restore and prints the manual command (exit 40).

Exit codes:
  0 updated            10 refused / pre-check failed   11 update declined itself
  12 app not back after the backup                     20 backup failed
  30 rolled back       31 rolled back, still unhealthy 40 ROLLBACK FAILED
  130 interrupted or cancelled before the update       2 bad command line

Logs: /var/log/lxc-safe-update/<vmid>-<time>-<pid>/
USAGE
}

# ---------------------------------------------------------------- output ----

# The terminal may be gone (lost SSH session), so a failed write is ignored.
say() {
  printf '%s%s%s\n' "${SAY_COLOR:-}" "$*" "${SAY_COLOR:+$CL}" 2>/dev/null
  [[ -n "$LOG" ]] && printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"
  return 0
}

finish() { # code message
  local SAY_COLOR=""
  if [[ -t 1 ]]; then
    case "$1" in
    "$EX_OK") SAY_COLOR=$GN ;;
    "$EX_ROLLED_BACK" | "$EX_UNHEALTHY" | "$EX_ROLLBACK_FAILED") SAY_COLOR=$RD ;;
    *) SAY_COLOR=$YW ;;
    esac
  fi
  say "RESULT: $2 (vmid $VMID, exit $1${RUN_DIR:+, logs in $RUN_DIR})"
  exit "$1"
}

refuse() { finish "$EX_REFUSED" "NOTHING CHANGED - $*"; }

# --------------------------------------------------------------- signals ----

# shellcheck disable=SC2329 # called by the trap
on_interrupt() { # [TERM]
  INTERRUPTED=1
  [[ "${1:-}" == TERM ]] && TERMINATED=1
  if ((FORWARD_INT)) && [[ -n "$CHILD_PID" ]]; then
    kill -TERM "$CHILD_PID" 2>/dev/null
  fi
}

# Run a command in its own session, so that Ctrl-C and a dropped SSH session do
# not reach it. Ignored signals survive exec, down into the LXC (this shell
# ignores HUP and PIPE, and bash ignores INT and QUIT in a background job), so
# they are put back to their defaults. With FORWARD_INT=1 an interrupt is passed on as SIGTERM; with 0
# the command always runs to its end.
shielded() { # outfile command...
  local out=$1 rc
  shift
  setsid -w env --default-signal=HUP,INT,QUIT,PIPE "$@" </dev/null >>"$out" 2>&1 9>&- &
  CHILD_PID=$!
  # An interrupt that arrived before there was a child to pass it to.
  ((FORWARD_INT && INTERRUPTED)) && kill -TERM "$CHILD_PID" 2>/dev/null
  while :; do
    wait "$CHILD_PID"
    rc=$?
    kill -0 "$CHILD_PID" 2>/dev/null || break
  done
  # A trapped signal can make wait report the signal instead of the child.
  wait "$CHILD_PID" 2>/dev/null
  rc=$?
  CHILD_PID=""
  return "$rc"
}

abort_if_interrupted() {
  ((INTERRUPTED)) || return 0
  finish "$EX_INTERRUPTED" "NOTHING UPDATED - interrupted"
}

# ----------------------------------------------------------- pct helpers ----

ct_exec() { timeout 30 pct exec "$VMID" -- "$@" </dev/null 2>/dev/null; }

ct_config() { pct config "$VMID" 2>/dev/null; }

conf_get() { # config-text key
  sed -n "s/^$2: //p" <<<"$1" | head -n1
}

ct_status() { pct status "$VMID" 2>/dev/null | awk '{print $2}'; }

ensure_running() {
  [[ "$(ct_status)" == running ]] && return 0
  say "LXC $VMID is not running, starting it"
  shielded "$RUN_DIR/pct.log" pct start "$VMID"
  [[ "$(ct_status)" == running ]]
}

ct_ip() {
  ct_exec ip -4 -o addr show dev "$NET_NAME" |
    sed -n 's/.* inet \([0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\)\/.*/\1/p' |
    head -n1
}

# ------------------------------------------------------------- preflight ----

# Sets ROOT_STORAGE and friends, or prints why this LXC cannot be restored
# without losing data. Run before the backup and again before a restore.
volume_guard() { # config-text
  local conf=$1 line key value volume part parts backup storage
  value=$(conf_get "$conf" rootfs)
  volume=${value%%,*}
  volume=${volume#volume=}
  if [[ ! "$volume" =~ ^[A-Za-z0-9._-]+:[^[:space:]]+$ ]]; then
    echo "cannot read the storage of rootfs ('$value')"
    return 1
  fi
  ROOT_VOLUME=$volume
  ROOT_STORAGE=${volume%%:*}

  while IFS= read -r line; do
    key=${line%%:*}
    value=${line#*: }
    if [[ "$key" =~ ^unused[0-9]+$ ]]; then
      echo "$key ($value) is an unused disk: it is not backed up and a forced restore deletes it"
      return 1
    fi
    [[ "$key" =~ ^mp[0-9]+$ ]] || continue
    volume=${value%%,*}
    volume=${volume#volume=}
    if [[ "$volume" == /* ]]; then
      echo "WARN $key is a bind/device mount ($volume): files on it are NOT backed up or rolled back" >&2
      continue
    fi
    backup=0
    IFS=, read -r -a parts <<<"$value"
    for part in "${parts[@]}"; do
      [[ "$part" == backup=1 ]] && backup=1
    done
    if ((! backup)); then
      echo "$key ($volume) is not included in backups (no backup=1): a forced restore would destroy it"
      return 1
    fi
    storage=${volume%%:*}
    if [[ "$storage" != "$ROOT_STORAGE" ]]; then
      echo "$key is on storage '$storage' but rootfs is on '$ROOT_STORAGE': a restore would move it"
      return 1
    fi
  done <<<"$conf"
  return 0
}

# Prints why a forced restore is not safe, beyond the disks.
state_guard() { # config-text
  local snaps pending
  [[ -z "$(conf_get "$1" lock)" ]] || {
    echo "$VMID is locked ($(conf_get "$1" lock))"
    return 1
  }
  [[ "$(conf_get "$1" protection)" != 1 ]] || {
    echo "$VMID has protection enabled: Proxmox would refuse to restore over it"
    return 1
  }
  # A forced restore deletes the volumes, and their snapshots with them.
  snaps=$(pct listsnapshot "$VMID" 2>/dev/null) || {
    echo "cannot list the snapshots of $VMID"
    return 1
  }
  # shellcheck disable=SC2001
  snaps=$(sed 's/^[ `>-]*//' <<<"$snaps" | awk 'NF && $1 != "current" {print $1}')
  [[ -z "$snaps" ]] || {
    echo "$VMID has snapshots ($(tr '\n' ' ' <<<"$snaps")): a restore would delete them"
    return 1
  }
  pending=$(pct pending "$VMID" 2>/dev/null) || {
    echo "cannot read pending changes of $VMID"
    return 1
  }
  ! grep -Eq '^(new|del) ' <<<"$pending" || {
    echo "$VMID has pending config changes; reboot the LXC first"
    return 1
  }
}

# config lines:  never <vmid>...
#                <vmid> http|https :PORT[/path] [status=NNN] [text=...]
#                <vmid> tcp :PORT
#                <vmid> unit NAME
read_config() {
  local file=$CONFIG line n=0 first kind target rest
  if [[ -z "$file" ]]; then
    file=$DEFAULT_CONFIG
    if [[ ! -e "$file" ]]; then
      say "No config file at $file: auto-detection only, and no never-automatic list"
      return 0
    fi
  fi
  [[ -f "$file" && -r "$file" ]] || refuse "cannot read config file $file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    read -r first kind target rest <<<"$line"
    if [[ "$first" == never ]]; then
      local id
      for id in $kind $target $rest; do
        [[ "$id" == \#* ]] && break
        [[ "$id" =~ ^[0-9]+$ ]] || refuse "$file line $n: '$id' is not a VMID"
        [[ "$id" == "$VMID" ]] && refuse "LXC $VMID is on the never-automatic list ($file)"
      done
      continue
    fi
    [[ "$first" =~ ^[0-9]+$ ]] || refuse "$file line $n: expected a VMID or 'never'"
    [[ "$first" == "$VMID" ]] || continue
    [[ -z "$CHECK_KIND" ]] || refuse "$file line $n: second entry for $VMID"
    CHECK_SOURCE="config $file line $n"
    case "$kind" in
    http | https | tcp)
      [[ "$target" =~ ^:([0-9]{1,5})(/[^[:space:]]*)?$ ]] || refuse "$file line $n: bad target '$target'"
      CHECK_PORT=$((10#${BASH_REMATCH[1]}))
      CHECK_PATH=${BASH_REMATCH[2]:-/}
      ((CHECK_PORT >= 1 && CHECK_PORT <= 65535)) || refuse "$file line $n: bad port"
      if [[ "$kind" == tcp ]]; then
        [[ -z "$rest" && "$CHECK_PATH" == / ]] || refuse "$file line $n: tcp takes only a port"
      else
        CHECK_STATUS=200
        if [[ "$rest" =~ ^status=([1-4][0-9][0-9])([[:space:]]+(.*))?$ ]]; then
          CHECK_STATUS=${BASH_REMATCH[1]}
          rest=${BASH_REMATCH[3]}
        fi
        if [[ "$rest" == text=?* ]]; then
          CHECK_TEXT=${rest#text=}
        elif [[ -n "$rest" ]]; then
          refuse "$file line $n: unknown option '$rest'"
        fi
      fi
      ;;
    unit)
      [[ "$target" =~ ^[A-Za-z0-9@_.-]+$ && "$target" != -* && -z "$rest" ]] ||
        refuse "$file line $n: bad unit name"
      CHECK_UNIT=$target
      ;;
    *) refuse "$file line $n: unknown check type '$kind'" ;;
    esac
    CHECK_KIND=$kind
  done <"$file"
}

preflight() {
  local conf why
  [[ "$(id -u)" == 0 ]] || refuse "must run as root"
  command -v pveversion >/dev/null 2>&1 || refuse "this is not a Proxmox VE node"
  [[ -n "$(ct_status)" ]] || refuse "LXC $VMID does not exist on this node"

  local lock=$LOCK_DIR/lxc-safe-update-$VMID.lock
  (umask 077 && : >>"$lock") || refuse "cannot create the lock file"
  exec 9>>"$lock" || refuse "cannot open the lock file"
  flock -n 9 || refuse "another lxc-safe-update run is active for $VMID"

  read_config

  [[ "$(ct_status)" == running ]] || refuse "LXC $VMID is not running"
  conf=$(ct_config)
  [[ -n "$conf" ]] || refuse "cannot read the config of $VMID"
  [[ "$(conf_get "$conf" template)" != 1 ]] || refuse "$VMID is a template"
  why=$(volume_guard "$conf" 2>"$RUN_DIR/warnings") || refuse "$why"
  volume_guard "$conf" >/dev/null 2>&1 # again, outside the subshell, to set variables
  while IFS= read -r why; do say "$why"; done <"$RUN_DIR/warnings"

  why=$(state_guard "$conf") || refuse "$why"

  if [[ -r "$VZDUMP_CONF" ]] && grep -Eq '^[[:space:]]*exclude-path[[:space:]]*:' "$VZDUMP_CONF"; then
    refuse "$VZDUMP_CONF sets exclude-path: excluded files would be lost by a restore"
  fi

  ct_exec test -x /usr/bin/update || refuse "$VMID has no /usr/bin/update"

  pvesm status --storage "$STORAGE" --content backup 2>/dev/null |
    awk -v s="$STORAGE" '$1 == s && $3 == "active" {found = 1} END {exit !found}' ||
    refuse "backup storage '$STORAGE' is not available"

  OSTYPE_CT=$(conf_get "$conf" ostype)
  UNPRIVILEGED=0
  [[ "$(conf_get "$conf" unprivileged)" == 1 ]] && UNPRIVILEGED=1
  local net0
  net0=$(conf_get "$conf" net0)
  HWADDR=$(sed -n 's/.*hwaddr=\([0-9A-Fa-f:]*\).*/\1/p' <<<"$net0")
  NET_NAME=$(sed -n 's/^\(.*,\)\{0,1\}name=\([A-Za-z0-9._-]*\).*/\2/p' <<<"$net0")
  NET_NAME=${NET_NAME:-eth0}
  # The MAC is how a rollback knows it is still the same LXC.
  [[ -n "$HWADDR" ]] || refuse "$VMID has no net0 MAC address"
}

# ---------------------------------------------------------- health check ----

describe_check() {
  case "$CHECK_KIND" in
  http | https)
    # shellcheck disable=SC2016 # literal quotes around the text
    echo "$CHECK_KIND on port $CHECK_PORT, path $CHECK_PATH${CHECK_STATUS:+, status $CHECK_STATUS}${CHECK_TEXT:+, text '$CHECK_TEXT'}"
    ;;
  tcp) echo "tcp connect to port $CHECK_PORT" ;;
  unit) echo "service '$CHECK_UNIT' is active" ;;
  esac
}

# Prints the signature of a good answer ("200 ", "302 /login", "open",
# "active"), or returns 1.
probe() {
  local ip out code location body=$RUN_DIR/body
  case "$CHECK_KIND" in
  unit)
    if [[ "$OSTYPE_CT" == alpine ]]; then
      ct_exec rc-service "$CHECK_UNIT" status >/dev/null || return 1
    else
      [[ "$(ct_exec systemctl is-active "$CHECK_UNIT")" == active ]] || return 1
    fi
    echo active
    return 0
    ;;
  esac
  ip=$(ct_ip)
  [[ -n "$ip" ]] || return 1
  if [[ "$CHECK_KIND" == tcp ]]; then
    # shellcheck disable=SC2016 # expanded by the inner bash
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$ip" "$CHECK_PORT" 2>/dev/null || return 1
    echo open
    return 0
  fi
  : >"$body"
  out=$(curl -ks -g --noproxy '*' --connect-timeout 5 --max-time 8 --max-filesize 5242880 \
    -o "$body" -w '%{http_code} %{redirect_url}' \
    "$CHECK_KIND://$ip:$CHECK_PORT$CHECK_PATH" 2>/dev/null) || return 1
  code=${out%% *}
  location=${out#* }
  [[ "$code" != 5* ]] || : >"$RUN_DIR/saw5xx"
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]] || return 1
  [[ -z "$CHECK_STATUS" || "$code" == "$CHECK_STATUS" ]] || return 1
  [[ -z "$CHECK_TEXT" ]] || grep -qF -- "$CHECK_TEXT" "$body" || return 1
  location=$(sed -e 's|^[A-Za-z][A-Za-z0-9+.-]*://[^/]*||' -e 's|[?#].*||' <<<"$location")
  echo "$code $location"
}

# An app that answered 5xx is broken now. A connect or service check would call
# that healthy, so nothing weaker is tried.
saw_5xx() { [[ -e "$RUN_DIR/saw5xx" ]]; }

# Three tries over about 15 s; two of them must agree.
take_baseline() {
  local i sig seen=()
  BASELINE=""
  for i in 1 2 3; do
    ((i == 1)) || sleep 7
    abort_if_interrupted
    sig=$(probe) || continue
    local s
    for s in "${seen[@]:-}"; do
      [[ "$s" == "$sig" ]] && BASELINE=$sig
    done
    seen+=("$sig")
  done
  [[ -n "$BASELINE" ]]
}

# Every 5 s until the health timeout; 3 answers in a row must match BASELINE.
wait_healthy() {
  local good=0 tries=0 max=$((HEALTH_TIMEOUT / 5 + 1)) start=$SECONDS sig last=""
  while ((tries < max && SECONDS - start <= HEALTH_TIMEOUT)); do
    ((tries == 0)) || sleep 5
    ((INTERRUPTED == 0 || ROLLING_BACK)) || return 1
    tries=$((tries + 1))
    if sig=$(probe) && [[ "$sig" == "$BASELINE" ]]; then
      good=$((good + 1))
      ((good < 3)) || return 0
    else
      good=0
      last=${sig:-no good answer}
    fi
  done
  say "Health check did not pass: last answer '${last:-none}', expected '$BASELINE'"
  return 1
}

# Slug from the text of /usr/bin/update (same patterns as update-apps.sh).
detect_slug() {
  local text slug
  text=$(ct_exec cat /usr/bin/update | head -c 65536 | tr -d '\0\r')
  slug=$(sed -n "s/^[[:space:]]*export[[:space:]]\{1,\}UPDATE_SCRIPT_NAME=[\"']\{0,1\}\([^\"'[:space:]]*\).*/\1/p" <<<"$text" | head -n1)
  [[ -n "$slug" ]] ||
    slug=$(sed -n "s/^[[:space:]]*export[[:space:]]\{1,\}SCRIPT_SLUG=[\"']\{0,1\}\([^\"'[:space:]]*\).*/\1/p" <<<"$text" | head -n1)
  [[ -n "$slug" ]] ||
    slug=$(grep -o '/ct/[^/"'\'' ]*\.sh' <<<"$text" | head -n1 | sed 's|^/ct/||; s|\.sh$||')
  [[ "$slug" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ && "$slug" != *..* ]] || return 1
  echo "$slug"
}

# The downloaded script is only ever read as text.
fetch_app_script() {
  local c
  SLUG=$(detect_slug) || {
    SLUG=""
    return 1
  }
  # shellcheck disable=SC2001
  for c in "$SLUG" "${SLUG#alpine-}" "$(sed 's/-v[0-9]*$//' <<<"$SLUG")"; do
    [[ -n "$c" ]] || continue
    APP_SCRIPT=$(curl -fsSL --max-time 15 --max-filesize 1048576 "$RAW_BASE/$c.sh" 2>/dev/null | tr -d '\0\r')
    if [[ -n "$APP_SCRIPT" ]]; then
      SLUG=$c
      return 0
    fi
  done
  return 1
}

# Prints "scheme port path" from the address line at the end of a ct script.
script_address() {
  local line scheme port path
  local re='\$\{BGN\}((https?)://)?\$\{IP\}(:([0-9]{1,5}))?(/[A-Za-z0-9._~/-]*)?(\$\{CL\}|")'
  while IFS= read -r line; do
    [[ "$line" =~ $re ]] || continue
    scheme=${BASH_REMATCH[2]}
    port=${BASH_REMATCH[4]}
    path=${BASH_REMATCH[5]:-/}
    if [[ -z "$port" ]]; then
      case "$scheme" in
      http) port=80 ;;
      https) port=443 ;;
      *) continue ;;
      esac
    fi
    port=$((10#$port))
    ((port >= 1 && port <= 65535)) || continue
    echo "${scheme:-tcp} $port $path"
    return 0
  done <<<"$APP_SCRIPT"
  return 1
}

use_address() { # scheme port path
  CHECK_KIND=$1 CHECK_PORT=$2 CHECK_PATH=$3 CHECK_STATUS="" CHECK_TEXT=""
}

# http or https on one port: the preferred scheme wins unless it does not answer,
# or answers with an error while the other one does not (TLS-only apps answer
# 400 to plain http).
try_web() { # preferred-scheme port path
  local first=$1 other=https got=""
  [[ "$first" == https ]] && other=http
  use_address "$first" "$2" "$3"
  take_baseline && got=$BASELINE
  [[ -n "$got" && "$got" != 4* ]] && return 0
  use_address "$other" "$2" "$3"
  if take_baseline && [[ -z "$got" || "$BASELINE" != 4* ]]; then
    return 0
  fi
  [[ -n "$got" ]] || return 1
  use_address "$first" "$2" "$3"
  BASELINE=$got
}

listening_ports() {
  local out
  out=$(ct_exec ss -Hltn) || out=$(ct_exec netstat -ltn) || return 1
  awk '{
    addr = ($1 == "LISTEN") ? $4 : ($1 ~ /^tcp/ ? $4 : "")
    if (addr == "") next
    port = addr; sub(/.*:/, "", port)
    host = addr; sub(/:[^:]*$/, "", host)
    if (host ~ /^127\./ || host ~ /^\[?::1\]?/ || host ~ /%lo$/ || host ~ /^\[?::ffff:127\./) next
    if (port == 22 || port == 25 || port == 111 || port == 5355 || port !~ /^[0-9]+$/) next
    print port
  }' <<<"$out" | sort -nu | head -n 20
}

detect_by_ports() { # have_script_address
  local ports port scheme
  ports=$(listening_ports) || return 1
  for port in $ports; do
    for scheme in http https; do
      use_address "$scheme" "$port" /
      abort_if_interrupted
      probe >/dev/null || continue
      if try_web "$scheme" "$port" / && ! saw_5xx; then
        CHECK_SOURCE="port $port listening inside the LXC"
        return 0
      fi
    done
  done
  saw_5xx && return 1
  for port in $ports; do
    # Next to an app whose own address is silent, a database port says nothing.
    case "$port" in
    3306 | 5432 | 6379 | 27017) (($1)) && continue ;;
    esac
    use_address tcp "$port" /
    if take_baseline; then
      CHECK_SOURCE="port $port listening inside the LXC (connect only)"
      return 0
    fi
  done
  return 1
}

detect_check() {
  local addr scheme port path have_address=0 unit
  if [[ -n "$CHECK_KIND" ]]; then # from the config: it wins, with no fallback
    take_baseline
    return
  fi
  if fetch_app_script && addr=$(script_address); then
    have_address=1
    read -r scheme port path <<<"$addr"
    CHECK_SOURCE="address in community-scripts ct/$SLUG.sh"
    if [[ "$scheme" == tcp ]]; then
      use_address tcp "$port" /
      take_baseline && return 0
    else
      try_web "$scheme" "$port" "$path" && return 0
    fi
    if saw_5xx; then
      CHECK_SOURCE="ct/$SLUG.sh port $port answers 5xx"
      CHECK_KIND=""
      return 1
    fi
    say "Nothing good at the address from ct/$SLUG.sh ($scheme port $port), looking at listening ports"
  fi
  detect_by_ports "$have_address" && return 0
  if saw_5xx; then
    CHECK_SOURCE="a port in the LXC answers 5xx"
    CHECK_KIND=""
    return 1
  fi
  if [[ -n "$SLUG" ]]; then
    for unit in "$SLUG" "${SLUG#alpine-}"; do
      CHECK_KIND=unit CHECK_UNIT=$unit CHECK_STATUS="" CHECK_TEXT=""
      if take_baseline; then
        CHECK_SOURCE="service named after the app slug '$SLUG'"
        return 0
      fi
    done
  fi
  CHECK_KIND=""
  return 1
}

# A community-scripts update downloads its script first. If the LXC cannot, the
# update would fail and cost a needless rollback.
check_update_source() {
  local text
  text=$(ct_exec cat /usr/bin/update)
  [[ "$text" == *community-scripts* ]] || return 0
  [[ -n "$SLUG" ]] || fetch_app_script || refuse "cannot find the community-scripts script of this LXC"
  ct_exec curl -fsSL --max-time 15 -o /dev/null "$RAW_BASE/$SLUG.sh" ||
    refuse "the LXC cannot download $RAW_BASE/$SLUG.sh"
}

# ---------------------------------------------------------------- backup ----

list_backups() {
  pvesm list "$STORAGE" --content backup --vmid "$VMID" 2>/dev/null | awk 'NR > 1 {print $1}'
}

# The volume ID of the archive THIS vzdump run wrote, confirmed on the storage.
# Never "the newest one".
backup_volid_from_log() { # logfile before-list
  local target name volid
  target=$(sed -n "s/.*creating \(vzdump\|Proxmox Backup Server\) archive '\(.*\)'.*/\2/p" "$1")
  [[ -n "$target" && "$target" != *$'\n'* ]] || return 1
  if [[ "$target" == /* ]]; then
    name=${target##*/}
    [[ "$name" == "vzdump-lxc-$VMID-"* ]] || return 1
  else
    name=$target
    [[ "$name" == "ct/$VMID/"* ]] || return 1
  fi
  volid="$STORAGE:backup/$name"
  grep -qxF -- "$volid" <<<"$2" && return 1 # existed before this run
  grep -qxF -- "$volid" <<<"$(list_backups)" || return 1
  echo "$volid"
}

do_backup() {
  local before rc=0 log=$RUN_DIR/vzdump.log
  before=$(list_backups)
  say "Backing up $VMID to '$STORAGE' (stop mode, the LXC is down while it runs)"
  FORWARD_INT=1
  shielded "$log" vzdump "$VMID" --mode stop --storage "$STORAGE" --compress zstd --remove 0 --stdexcludes 0 \
    --notes-template "{{guestname}} - lxc-safe-update before update ${RUN_DIR##*/}" || rc=$?
  FORWARD_INT=0
  if ((rc == 0)) && ! BACKUP_VOLID=$(backup_volid_from_log "$log" "$before"); then
    say "vzdump reported success, but its archive cannot be identified on '$STORAGE'"
    rc=1
  fi
  if ((rc != 0 || INTERRUPTED)); then
    trap '' INT TERM QUIT
    ensure_running || say "WARNING: LXC $VMID is not running. Check it: pct start $VMID"
    ((INTERRUPTED)) && finish "$EX_INTERRUPTED" "NOTHING UPDATED - interrupted during the backup"
    finish "$EX_BACKUP" "BACKUP FAILED, nothing updated - see $log"
  fi
  say "Backup: $BACKUP_VOLID"
}

# ---------------------------------------------------------------- update ----

script_default() { # var_cpu | var_ram
  sed -n "s/^$1=\"\${$1:-\([0-9]\{1,6\}\)}\".*/\1/p" <<<"$APP_SCRIPT" | head -n1
}

# The app scripts refuse to update in an LXC smaller than they were built with,
# so lend it that much for the update, as update-apps.sh does.
raise_resources() {
  local conf cores memory want_cores want_memory args=()
  [[ -n "$APP_SCRIPT" ]] || fetch_app_script || return 0
  conf=$(ct_config)
  cores=$(conf_get "$conf" cores)
  memory=$(conf_get "$conf" memory)
  want_cores=$(script_default var_cpu)
  want_memory=$(script_default var_ram)
  if [[ -n "$cores" && -n "$want_cores" ]] && ((10#$want_cores > cores && 10#$want_cores <= $(nproc))); then
    args+=(--cores "$((10#$want_cores))")
    OLD_CORES=$cores
  fi
  if [[ -n "$memory" && -n "$want_memory" ]] && ((10#$want_memory > memory && 10#$want_memory <= 65536)); then
    args+=(--memory "$((10#$want_memory))")
    OLD_MEMORY=$memory
  fi
  ((${#args[@]})) || return 0
  say "Raising resources for the update: ${args[*]}"
  if shielded "$RUN_DIR/pct.log" pct set "$VMID" "${args[@]}"; then
    RAISED=1
  else
    say "WARNING: could not raise the resources, continuing"
  fi
}

restore_resources() {
  local args=()
  ((RAISED)) || return 0
  [[ -n "$OLD_CORES" ]] && args+=(--cores "$OLD_CORES")
  [[ -n "$OLD_MEMORY" ]] && args+=(--memory "$OLD_MEMORY")
  say "Putting the resources back: ${args[*]}"
  if shielded "$RUN_DIR/pct.log" pct set "$VMID" "${args[@]}"; then
    RAISED=0
  else
    say "WARNING: put them back by hand: pct set $VMID ${args[*]}"
  fi
}

run_update() {
  local shell=bash
  [[ "$OSTYPE_CT" == alpine ]] && shell=ash
  # A no-op 'clear' keeps update scripts from failing without a terminal.
  # shellcheck disable=SC2016 # expanded inside the LXC
  local cmd='mkdir -p /tmp/.nc; printf "#!/bin/sh\n:\n" > /tmp/.nc/clear; chmod +x /tmp/.nc/clear; export PATH=/tmp/.nc:$PATH TERM=dumb PHS_SILENT=1; update'
  say "Running update (timeout ${UPDATE_TIMEOUT}s, output in $RUN_DIR/update.log)"
  say "Ctrl-C from here on rolls back to the backup"
  FORWARD_INT=1
  local rc=0
  shielded "$RUN_DIR/update.log" timeout -k 30 "$UPDATE_TIMEOUT" \
    pct exec "$VMID" -- "$shell" -c "$cmd" || rc=$?
  FORWARD_INT=0
  return "$rc"
}

# -------------------------------------------------------------- rollback ----

restore_command() {
  echo "pct restore $VMID '$BACKUP_VOLID' --force 1 --storage $ROOT_STORAGE --unprivileged $UNPRIVILEGED"
}

rollback_failed() {
  say "!!! ROLLBACK FAILED: $*"
  say "!!! Restore by hand on this node:"
  say "!!!   pct unlock $VMID        (only if the LXC is locked)"
  say "!!!   pct stop $VMID          (only if it is running)"
  say "!!!   $(restore_command)"
  say "!!!   pct start $VMID"
  say "!!!   (if the LXC no longer exists, only the restore and start lines apply)"
  say "!!! Backup volume: $BACKUP_VOLID"
  ((RAISED)) && say "!!! CPU/RAM were raised for the update; if you do not restore: cores ${OLD_CORES:-unchanged}, memory ${OLD_MEMORY:-unchanged}"
  finish "$EX_ROLLBACK_FAILED" "ROLLBACK FAILED - backup $BACKUP_VOLID"
}

save_journal() {
  if [[ "$OSTYPE_CT" == alpine ]]; then
    ct_exec tail -n 500 /var/log/messages >"$RUN_DIR/journal.log"
  else
    ct_exec journalctl -n 500 --no-pager >"$RUN_DIR/journal.log"
  fi
  return 0
}

rollback() { # reason
  local conf why i
  # From here the LXC is being replaced: nothing may stop us half way.
  ROLLING_BACK=1
  trap '' INT TERM QUIT
  say "ROLLING BACK: $1"
  say "If this run dies, restore by hand with: $(restore_command)"
  save_journal

  # A restore destroys the old disks before it unpacks the archive. Do not start
  # one that may be killed.
  ((TERMINATED == 0)) || rollback_failed "got SIGTERM; not starting a restore (LXC left as it is)"
  [[ "$(systemctl is-system-running 2>/dev/null)" != stopping ]] ||
    rollback_failed "the node is shutting down; not starting a restore (LXC left as it is)"

  # Everything that could make the restore wrong is checked before stopping.
  grep -qxF -- "$BACKUP_VOLID" <<<"$(list_backups)" ||
    rollback_failed "the backup $BACKUP_VOLID is not listed on '$STORAGE' (LXC left as it is)"
  conf=$(ct_config)
  [[ -n "$conf" ]] || rollback_failed "cannot read the config of $VMID"
  [[ "$(sed -n 's/.*hwaddr=\([0-9A-Fa-f:]*\).*/\1/p' <<<"$(conf_get "$conf" net0)")" == "$HWADDR" &&
    "$(conf_get "$conf" rootfs)" == "$ROOT_VOLUME"[,]* ]] ||
    rollback_failed "$VMID is not the LXC that was backed up (MAC or rootfs differs); not touching it"
  why=$(volume_guard "$conf" 2>/dev/null) || rollback_failed "disks changed during the run: $why"
  why=$(state_guard "$conf") || rollback_failed "changed during the run, LXC left as it is: $why"

  if [[ "$(ct_status)" != stopped ]]; then
    shielded "$RUN_DIR/pct.log" pct stop "$VMID"
    for ((i = 0; i < 60; i++)); do
      [[ "$(ct_status)" == stopped ]] && break
      sleep 2
    done
  fi
  [[ "$(ct_status)" == stopped ]] || rollback_failed "$VMID did not stop"

  say "Restoring $BACKUP_VOLID over $VMID"
  # Never --unique: the MAC must stay, the address is tied to it.
  shielded "$RUN_DIR/restore.log" pct restore "$VMID" "$BACKUP_VOLID" --force 1 \
    --storage "$ROOT_STORAGE" --unprivileged "$UNPRIVILEGED" ||
    rollback_failed "pct restore failed, see $RUN_DIR/restore.log"
  RAISED=0 # the config is the backed-up one again

  shielded "$RUN_DIR/pct.log" pct start "$VMID" ||
    finish "$EX_UNHEALTHY" "ROLLED BACK but the LXC did not start - backup $BACKUP_VOLID"
  if wait_healthy; then
    finish "$EX_ROLLED_BACK" "ROLLED BACK - $1; restored $BACKUP_VOLID, app healthy"
  fi
  finish "$EX_UNHEALTHY" "ROLLED BACK but the app is NOT healthy - restored $BACKUP_VOLID"
}

# ----------------------------------------------------------- interactive ----

BACKTITLE="Proxmox VE Helper Scripts"
TITLE="LXC Safe Update"
ASKED=0

on_terminal() { [[ -t 0 && -t 1 ]]; }

cancelled() {
  echo "NOTHING CHANGED - cancelled"
  exit "$EX_INTERRUPTED"
}

choose() { # prompt tag item...
  whiptail --backtitle "$BACKTITLE" --title "$TITLE" --menu "$1" 20 70 12 "${@:2}" 3>&1 1>&2 2>&3
}

# Only ever called on a terminal (parse_args refuses otherwise).
ask_missing() {
  local id status rest type items=()
  [[ -z "$VMID" || -z "$STORAGE" ]] || return 0
  if [[ "$(id -u)" != 0 ]] || ! command -v pveversion >/dev/null 2>&1; then
    echo "NOTHING CHANGED - run this as root on a Proxmox VE node" >&2
    exit "$EX_REFUSED"
  fi
  ASKED=1
  if [[ -z "$VMID" ]]; then
    while read -r id status rest; do
      [[ "$status" == running ]] && items+=("$id" "${rest##* }")
    done < <(pct list 2>/dev/null)
    ((${#items[@]})) || {
      echo "NOTHING CHANGED - no running LXC on this node" >&2
      exit "$EX_REFUSED"
    }
    VMID=$(choose "Select the LXC to update:" "${items[@]}") || cancelled
    [[ -n "$VMID" ]] || cancelled
  fi
  if [[ -z "$STORAGE" ]]; then
    items=()
    while read -r id type status rest; do
      [[ "$status" == active ]] && items+=("$id" "$type")
    done < <(pvesm status --content backup 2>/dev/null)
    ((${#items[@]})) || {
      echo "NOTHING CHANGED - no active storage supports backups" >&2
      exit "$EX_REFUSED"
    }
    STORAGE=$(choose "Select the backup storage:" "${items[@]}") || cancelled
    [[ -n "$STORAGE" ]] || cancelled
  fi
}

confirm_run() {
  ((ASKED && ! DRY_RUN)) || return 0
  whiptail --backtitle "$BACKTITLE" --title "$TITLE" --defaultno --yesno \
    "Update the app in LXC $VMID?\n\nIt is backed up to '$STORAGE' first and is down while the backup runs. If the update or the health check fails, that backup is restored over the LXC." 14 70 ||
    cancelled
}

# ------------------------------------------------------------------ main ----

ROLLING_BACK=0

parse_args() {
  while (($#)); do
    case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --storage | --config | --update-timeout | --health-timeout)
      (($# >= 2)) || {
        usage >&2
        exit "$EX_USAGE"
      }
      case "$1" in
      --storage)
        STORAGE=$2
        [[ -n "$STORAGE" ]] || {
          usage >&2
          exit "$EX_USAGE"
        }
        ;;
      --config) CONFIG=$2 ;;
      --update-timeout) UPDATE_TIMEOUT=$2 ;;
      --health-timeout) HEALTH_TIMEOUT=$2 ;;
      esac
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      usage >&2
      exit "$EX_USAGE"
      ;;
    *)
      [[ -z "$VMID" && -n "$1" ]] || {
        usage >&2
        exit "$EX_USAGE"
      }
      VMID=$1
      ;;
    esac
    shift
  done
  if [[ -z "$VMID" || -z "$STORAGE" ]] && ! on_terminal; then
    echo "a VMID and --storage NAME are required without a terminal" >&2
    usage >&2
    exit "$EX_USAGE"
  fi
  [[ (-z "$VMID" || "$VMID" =~ ^[1-9][0-9]{2,8}$) &&
    (-z "$STORAGE" || "$STORAGE" =~ ^[A-Za-z][A-Za-z0-9._-]*$) &&
    "$UPDATE_TIMEOUT" =~ ^[1-9][0-9]{0,5}$ &&
    "$HEALTH_TIMEOUT" =~ ^[1-9][0-9]{0,5}$ ]] || {
      usage >&2
      exit "$EX_USAGE"
    }
  ((HEALTH_TIMEOUT >= 15)) || {
    echo "--health-timeout must be at least 15" >&2
    exit "$EX_USAGE"
  }
}

main() {
  # bash -c "$(curl ...)" --dry-run 115 takes --dry-run as $0 and would run for real.
  [[ "$0" != --?* ]] || {
    echo "NOTHING CHANGED - write -- before the options: bash -c \"\$(curl ...)\" -- $0 ..." >&2
    exit "$EX_USAGE"
  }
  parse_args "$@"
  # Every Proxmox command inherits this. With a stricter one, vzdump's
  # unprivileged tar cannot enter its tmpdir, and pct restore and update would
  # create files nobody else can read. Privacy is set on the run directory.
  umask 022
  header_info
  if on_terminal; then
    ask_missing
    confirm_run
  fi
  trap '' HUP PIPE # a lost SSH session does not stop the run
  trap on_interrupt INT QUIT
  trap 'on_interrupt TERM' TERM

  RUN_DIR="$LOG_ROOT/$VMID-$(date +%Y%m%d-%H%M%S)-$$"
  if ! mkdir -p "$LOG_ROOT" || ! mkdir -m 700 "$RUN_DIR"; then
    echo "cannot create $RUN_DIR" >&2
    exit "$EX_REFUSED"
  fi
  LOG=$RUN_DIR/run.log
  say "lxc-safe-update $VMID$( ((DRY_RUN)) && echo ' (dry run)')"

  preflight
  abort_if_interrupted

  if ! detect_check; then
    abort_if_interrupted
    refuse "no working health check found${CHECK_SOURCE:+ ($CHECK_SOURCE)}. Add a line for $VMID to ${CONFIG:-$DEFAULT_CONFIG}"
  fi
  say "Health check: $(describe_check)  [from: $CHECK_SOURCE]"
  say "Baseline: '$BASELINE'"
  check_update_source

  if ((DRY_RUN)); then
    say "Would back up $VMID to '$STORAGE' (vzdump, stop mode)"
    say "Would run 'update' in the LXC, then check health for up to ${HEALTH_TIMEOUT}s"
    say "Would restore that backup over $VMID if the update or the check failed"
    finish "$EX_OK" "DRY RUN - nothing changed"
  fi
  abort_if_interrupted

  do_backup

  say "Waiting for the app to match its baseline again"
  if ! ensure_running || ! wait_healthy; then
    abort_if_interrupted
    finish "$EX_PRECHECK" "NOT UPDATED - the app did not come back after the backup ($BACKUP_VOLID)"
  fi
  abort_if_interrupted

  raise_resources
  if ((INTERRUPTED)); then # nothing may come between this and run_update
    restore_resources
    abort_if_interrupted
  fi

  local rc=0
  run_update || rc=$?

  ((INTERRUPTED)) && rollback "interrupted during the update"
  case "$rc" in
  0) ;;
  75 | 113 | 114)
    local why="it needs an interactive run"
    ((rc == 113)) && why="the LXC has too little CPU or RAM"
    ((rc == 114)) && why="the disk of the LXC is too full"
    restore_resources
    if ensure_running && wait_healthy; then
      finish "$EX_SKIPPED" "NOTHING CHANGED - update declined (exit $rc): $why"
    fi
    # The update changed nothing, so an interrupt is no reason to restore.
    ((INTERRUPTED)) &&
      finish "$EX_SKIPPED" "NOTHING CHANGED - update declined (exit $rc); health NOT verified, interrupted"
    rollback "update declined (exit $rc, $why) and the app is not healthy"
    ;;
  124 | 137) rollback "update timed out after ${UPDATE_TIMEOUT}s" ;;
  *) rollback "update exited $rc" ;;
  esac

  restore_resources
  say "Checking health"
  if ! wait_healthy; then
    ((INTERRUPTED)) && rollback "interrupted during the health check"
    rollback "the app is not healthy after the update"
  fi
  ct_exec test -e /var/run/reboot-required && say "NOTE: the LXC says it needs a reboot"
  finish "$EX_OK" "UPDATED - healthy; the backup $BACKUP_VOLID is kept"
}

main "$@"

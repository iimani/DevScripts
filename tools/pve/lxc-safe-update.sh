#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: iimani
# License: MIT | https://github.com/community-scripts/DevScripts/raw/main/LICENSE

# Updates the app in one Proxmox VE LXC, checks that it still answers, and
# restores the backup taken just before if it does not. Run it on the node that
# hosts the LXC; --help has the options and the config file format. It can also
# install itself as a cron schedule for several LXCs.
#
#   bash -c "$(curl -fsSL .../tools/pve/lxc-safe-update.sh)"
#   bash -c "$(curl -fsSL .../tools/pve/lxc-safe-update.sh)" -- --dry-run 115
#
# A rollback is a forced "pct restore" over the LXC. The backups it makes are
# protected, so no prune job counts them, and it removes its own old ones.

set -uo pipefail

EX_OK=0           # updated and healthy
EX_SCHEDULE=1     # scheduled run: an LXC failed, was refused or was rolled back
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
SCHEDULE_CONF="${LSU_SCHEDULE_CONF:-/etc/lxc-safe-update/schedule.conf}"
CRON_FILE="${LSU_CRON_FILE:-/etc/cron.d/lxc-safe-update}"
INSTALL_PATH="${LSU_INSTALL_PATH:-/usr/local/sbin/lxc-safe-update}"
JOBS_CFG="${LSU_JOBS_CFG:-/etc/pve/jobs.cfg}"
LXC_CONF_DIR="${LSU_LXC_CONF_DIR:-/etc/pve/lxc}"
TEMPLATE_DIR="${LSU_TEMPLATE_DIR:-/etc/pve/notification-templates/default}"
VENDOR_TEMPLATES="${LSU_VENDOR_TEMPLATES:-/usr/share/pve-manager/templates/default}"
LOCK_WAIT="${LSU_LOCK_WAIT:-7200}" # how long a scheduled run waits for a manual one

SELF=${BASH_SOURCE[0]:-} # empty under bash -c
BACKUP_MARK="lxc-safe-update before update"
# Second line of the copy a schedule runs; only a file with it is replaced or removed unasked.
INSTALL_MARK="# lxc-safe-update: installed by --install-schedule"
DAY_NAMES=(mon tue wed thu fri sat sun)

STORAGE=""
CONFIG=""
UPDATE_TIMEOUT=1800
HEALTH_TIMEOUT=300
DRY_RUN=0
VMID=""
VMIDS=()
MODE="" # empty (one LXC, now) | scheduled | install | remove | show
KEEP=2
PROTECT=0
DAYS=""
RUN_AT=""
NOTIFY_SUCCESS=0
STOP=0

JOURNAL=0 # 1 once a real run of one LXC has begun: finish then logs its result
CT_NAME=""
REASON="" # for the journal, where the RESULT line does not say why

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
terminal, a missing VMID or backup storage is asked for; with neither, a menu
also offers to set up, show or remove a schedule.

  --dry-run              detect and run the pre-check, change nothing
  --storage NAME         backup storage; required without a terminal
  --config FILE          checks and never-automatic list
                         (default: $DEFAULT_CONFIG)
  --update-timeout SEC   default 1800
  --health-timeout SEC   default 300
  --keep N               backups of this tool to keep per LXC, default 2
  -h, --help

Schedule:
  --install-schedule --storage NAME --days LIST --time HH:MM vmid...
                         LIST is like mon,thu or daily. Also takes --keep,
                         --config, both timeouts and --notify-success. On a
                         terminal, without these, it asks. Replaces a schedule.
                         Copies this script to /usr/local/sbin/lxc-safe-update
                         (LSU_INSTALL_PATH). Another file there is kept unless
                         you confirm on a terminal.
  --show-schedule
  --remove-schedule      logs are kept
  --scheduled            what cron calls: update the scheduled LXCs in turn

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

Backups are made protected, so prune jobs and storage retention neither remove
them nor count them. After a run that ends updated, declined or rolled back to a
healthy app, older backups this tool made of that LXC are removed, down to
--keep. Backups made by anything else are never touched. To keep one of this
tool's backups for good, change its notes. A storage type that cannot protect
backups is used as before (unprotected, nothing removed), but not on a schedule.

A scheduled run sends one Proxmox notification when an LXC was rolled back,
failed, was refused or declined (--notify-success: always), or mails root if
that is not possible. LXCs on the never list are skipped without one.

From PVE 8.1 the backups are made so that vzdump itself reports only failures,
by mail to root (or the mailto of /etc/vzdump.conf), not to notification
targets. Before 8.1 it notifies as configured.

Ctrl-C during the update or its health check rolls back; earlier it stops with
nothing updated; during a rollback it is ignored. A lost SSH session does not
stop the run. SIGTERM during or after the update, or a node that is shutting
down, starts no restore and prints the manual command (exit 40).

Exit codes:
  0 updated            10 refused / pre-check failed   11 update declined itself
  1 scheduled run: an LXC failed, was refused or was rolled back
  12 app not back after the backup                     20 backup failed
  30 rolled back       31 rolled back, still unhealthy 40 ROLLBACK FAILED
  130 interrupted or cancelled before the update       2 bad command line

Logs: /var/log/lxc-safe-update/<vmid>-<time>-<pid>/
      /var/log/lxc-safe-update/scheduled-<time>-<pid>.log and cron.log

The main lines also go to the system journal: journalctl -t lxc-safe-update
There is one result=... line per LXC, the start of each update and of each
scheduled run, and schedule changes. A dry run is not logged.
USAGE
}

# ---------------------------------------------------------------- output ----

# The terminal may be gone (lost SSH session), so a failed write is ignored.
say() {
  printf '%s%s%s\n' "${SAY_COLOR:-}" "$*" "${SAY_COLOR:+$CL}" 2>/dev/null
  [[ -n "$LOG" ]] && printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"
  return 0
}

# ---------------------------------------------------------------- journal ----

# One line to the system journal. The files keep the details, so a missing,
# failing or hanging logger is ignored.
journal() { # priority message
  local line=${2//[[:cntrl:]]/ }
  { timeout -k 1 5 logger -t lxc-safe-update -p "user.$1" -- "$line" </dev/null >/dev/null 2>&1 7>&- 8>&- 9>&-; } 2>/dev/null
  return 0
}

# The hostname from the config file: no pct call, which is slow on a busy node.
ct_name() { # vmid
  local name
  name=$(sed -n '/^\[/q; s/^hostname: //p' "$LXC_CONF_DIR/$1.conf" 2>/dev/null | head -n1)
  name=${name//[^A-Za-z0-9._-]/_}
  echo "${name:0:64}"
}

# The one result line of an LXC.
journal_result() { # code vmid name reason log
  local result priority=err reason=${4//[[:cntrl:]]/ }
  case "$1" in
  "$EX_OK") result=updated priority=info ;;
  "$EX_SKIPPED") result=declined priority=warning ;;
  "$EX_REFUSED") result=refused priority=warning ;;
  "$EX_INTERRUPTED") result=interrupted priority=warning ;;
  "$EX_BACKUP") result="backup-failed" ;;
  "$EX_PRECHECK") result=not-back-after-backup ;;
  "$EX_ROLLED_BACK") result=rolled-back ;;
  "$EX_UNHEALTHY") result=rolled-back-unhealthy ;;
  "$EX_ROLLBACK_FAILED") result=rollback-failed ;;
  *) result=failed ;;
  esac
  reason=${reason//\"/\'}
  reason=${reason//\\//}
  journal "$priority" "result=$result vmid=$2 name=${3:--} exit=$1 reason=\"${reason:0:300}\" log=$5"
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
  case "$1" in
  "$EX_OK" | "$EX_SKIPPED" | "$EX_ROLLED_BACK") prune_own_backups ;;
  esac
  ((JOURNAL)) && journal_result "$1" "$VMID" "$CT_NAME" "${REASON:-$2}" "$LOG"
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
  # The lock descriptors must not live on in what a started LXC leaves running.
  setsid -w env --default-signal=HUP,INT,QUIT,PIPE "$@" </dev/null >>"$out" 2>&1 7>&- 8>&- 9>&- &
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

flag_guard() { # config-text
  [[ -z "$(conf_get "$1" lock)" ]] || {
    echo "$VMID is locked ($(conf_get "$1" lock))"
    return 1
  }
  [[ "$(conf_get "$1" protection)" != 1 ]] || {
    echo "$VMID has protection enabled: Proxmox would refuse to restore over it"
    return 1
  }
}

# Prints why a forced restore is not safe, beyond the disks.
state_guard() { # config-text
  local snaps pending
  flag_guard "$1" || return 1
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

can_protect() { # storage type
  [[ "$1" =~ ^(dir|nfs|cifs|cephfs|btrfs|glusterfs|pbs)$ ]]
}

excludes_paths() {
  [[ -r "$VZDUMP_CONF" ]] && grep -Eq '^[[:space:]]*exclude-path[[:space:]]*:' "$VZDUMP_CONF"
}

mac_of() { sed -n 's/.*hwaddr=\([0-9A-Fa-f:]*\).*/\1/p' <<<"$1"; }

# Refuses an LXC that could not be updated and restored safely.
check_lxc() {
  local conf why
  read_config

  [[ "$(ct_status)" == running ]] || refuse "LXC $VMID is not running"
  conf=$(ct_config)
  [[ -n "$conf" ]] || refuse "cannot read the config of $VMID"
  [[ "$(conf_get "$conf" template)" != 1 ]] || refuse "$VMID is a template"
  why=$(volume_guard "$conf" 2>"$RUN_DIR/warnings") || refuse "$why"
  volume_guard "$conf" >/dev/null 2>&1 # again, outside the subshell, to set variables
  while IFS= read -r why; do say "$why"; done <"$RUN_DIR/warnings"

  why=$(state_guard "$conf") || refuse "$why"

  if excludes_paths; then
    refuse "$VZDUMP_CONF sets exclude-path: excluded files would be lost by a restore"
  fi

  ct_exec test -x /usr/bin/update || refuse "$VMID has no /usr/bin/update"

  OSTYPE_CT=$(conf_get "$conf" ostype)
  UNPRIVILEGED=0
  [[ "$(conf_get "$conf" unprivileged)" == 1 ]] && UNPRIVILEGED=1
  local net0
  net0=$(conf_get "$conf" net0)
  HWADDR=$(mac_of "$net0")
  NET_NAME=$(sed -n 's/^\(.*,\)\{0,1\}name=\([A-Za-z0-9._-]*\).*/\2/p' <<<"$net0")
  NET_NAME=${NET_NAME:-eth0}
  # The MAC is how a rollback knows it is still the same LXC.
  [[ -n "$HWADDR" ]] || refuse "$VMID has no net0 MAC address"
}

storage_type() { # prints the type of an active backup storage
  pvesm status --storage "$1" --content backup 2>/dev/null |
    awk -v s="$1" '$1 == s && $3 == "active" {print $2; exit}'
}

preflight() {
  local type
  [[ "$(id -u)" == 0 ]] || refuse "must run as root"
  command -v pveversion >/dev/null 2>&1 || refuse "this is not a Proxmox VE node"
  [[ -n "$(ct_status)" ]] || refuse "LXC $VMID does not exist on this node"

  local lock=$LOCK_DIR/lxc-safe-update-$VMID.lock
  (umask 077 && : >>"$lock") || refuse "cannot create the lock file"
  exec 9>>"$lock" || refuse "cannot open the lock file"
  flock -n 9 || refuse "another lxc-safe-update run is active for $VMID"
  # Manual runs share this lock; a scheduled run holds it alone, for its LXCs too.
  if [[ -z "${LSU_IN_SCHEDULE:-}" ]]; then
    lock=$LOCK_DIR/lxc-safe-update.lock
    (umask 077 && : >>"$lock") || refuse "cannot create the lock file"
    exec 8>>"$lock" || refuse "cannot open the lock file"
    flock -s -n 8 || refuse "a scheduled lxc-safe-update run is active"
  fi

  say "Pre-checking $VMID..."
  check_lxc

  type=$(storage_type "$STORAGE")
  [[ -n "$type" ]] || refuse "backup storage '$STORAGE' is not available"
  if can_protect "$type"; then
    PROTECT=1
  elif [[ -n "${LSU_IN_SCHEDULE:-}" ]]; then
    refuse "storage '$STORAGE' ($type) cannot protect backups, so retention could remove other backups"
  else
    say "WARNING: storage '$STORAGE' ($type) cannot protect backups: this one counts in its retention"
  fi
}

# The refusals of check_lxc for a schedule's LXC list and setup. Every pct call
# takes seconds on a busy node, so this reads the config file and uses
# lxc-attach. The run itself still does check_lxc.
quick_check() { # vmid status
  local VMID=$1 LOG="" CHECK_KIND="" file=$LXC_CONF_DIR/$1.conf conf why snaps
  read_config
  [[ -n "$2" ]] || refuse "it does not exist on this node"
  [[ "$2" == running ]] || refuse "LXC $VMID is not running"
  [[ -r "$file" ]] || refuse "cannot read the config of $VMID"
  conf=$(sed '/^\[/,$d' "$file") # what follows is snapshots and pending changes
  [[ "$(conf_get "$conf" template)" != 1 ]] || refuse "$VMID is a template"
  why=$(volume_guard "$conf" 2>/dev/null) || refuse "$why"
  why=$(flag_guard "$conf") || refuse "$why"
  snaps=$(sed -n 's/^\[\([^]:]*\)\]$/\1/p' "$file" | tr '\n' ' ')
  [[ -z "$snaps" ]] || refuse "$VMID has snapshots ($snaps): a restore would delete them"
  ! sed -n '/^\[pve:pending\]$/,/^\[/{/^[a-z]/p}' "$file" | grep -q . ||
    refuse "$VMID has pending config changes; reboot the LXC first"
  ! excludes_paths || refuse "$VZDUMP_CONF sets exclude-path: excluded files would be lost by a restore"
  [[ -n "$(mac_of "$(conf_get "$conf" net0)")" ]] || refuse "$VMID has no net0 MAC address"
  timeout 10 lxc-attach -n "$VMID" -- test -x /usr/bin/update </dev/null >/dev/null 2>&1 ||
    refuse "$VMID has no /usr/bin/update"
}

# Prints why an LXC would be refused; nothing if it would not.
why_refused() { # vmid status
  local out
  if ! out=$(quick_check "$1" "$2" 2>&1); then
    sed -n 's/^RESULT: NOTHING CHANGED - \(.*\) (vmid .*/\1/p' <<<"$out"
  fi
}

# One line that each step overwrites on a terminal; progress_end keeps the last.
progress() {
  if [[ -t 2 ]]; then printf '\r\033[K%s' "$*" >&2; else echo "$*" >&2; fi
}

progress_end() { [[ ! -t 2 ]] || echo >&2; }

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
  local text url out code why rc=0
  text=$(ct_exec cat /usr/bin/update)
  [[ "$text" == *community-scripts* ]] || return 0
  say "Checking that $VMID can download its update..."
  [[ -n "$SLUG" ]] || fetch_app_script || [[ -n "$SLUG" ]] ||
    refuse "cannot find the community-scripts script of this LXC"
  url=$RAW_BASE/$SLUG.sh
  # Not ct_exec: curl's own error message is wanted.
  out=$(timeout 30 pct exec "$VMID" -- curl -sSL --max-time 15 -o /dev/null -w '\n%{http_code}' "$url" </dev/null 2>&1) || rc=$?
  code=${out##*$'\n'}
  ((rc == 0)) && [[ "$code" == 2?? ]] && return 0
  [[ "$code" != 404 ]] ||
    refuse "no community-scripts script named $SLUG (HTTP 404): this LXC was not installed by community-scripts or the app was renamed or removed; its update command cannot work"
  why="HTTP $code"
  ((rc == 0)) || why=$(grep -m1 '^curl:' <<<"$out" || echo "exit $rc")
  refuse "network problem: the LXC cannot download $url ($why)"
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

# vzdump mails or notifies for every backup, successful ones too. These options
# (PVE 8.1 on) leave it to report failures only, by mail. There is no per-call
# way to keep its notification targets for failures and drop the successes.
quiet_vzdump() { # sets QUIET
  QUIET=()
  [[ "$(pveversion 2>/dev/null)" =~ ^pve-manager/([0-9]+)\.([0-9]+) ]] || return 0
  ((BASH_REMATCH[1] > 8 || (BASH_REMATCH[1] == 8 && BASH_REMATCH[2] >= 1))) || return 0
  QUIET=(--notification-mode legacy-sendmail --mailnotification failure)
  # Without an address this mode sends nothing, not even failures.
  grep -Eqs '^[[:space:]]*mailto[[:space:]]*:' "$VZDUMP_CONF" || QUIET+=(--mailto root)
}

do_backup() {
  local before rc=0 log=$RUN_DIR/vzdump.log
  before=$(list_backups)
  say "Backing up $VMID to '$STORAGE' (stop mode, the LXC is down while it runs)"
  local protect=()
  ((PROTECT)) && protect=(--protected 1)
  quiet_vzdump
  FORWARD_INT=1
  shielded "$log" vzdump "$VMID" --mode stop --storage "$STORAGE" --compress zstd --remove 0 --stdexcludes 0 \
    --notes-template "{{guestname}} - $BACKUP_MARK ${RUN_DIR##*/}" "${protect[@]}" "${QUIET[@]}" || rc=$?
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

# Removes this tool's older backups of this LXC, down to KEEP. They are found by
# the notes it gave them; the one of this run always stays.
prune_own_backups() {
  local json old volid api
  [[ -n "$BACKUP_VOLID" ]] && ((PROTECT)) || return 0
  api=/nodes/localhost/storage/$STORAGE/content
  if ! json=$(pvesh get "$api" --content backup --vmid "$VMID" --output-format json 2>>"$LOG") ||
    ! old=$(perl -MJSON::PP -e '
      my ($vmid, $keep, $current, $mark) = @ARGV;
      my $list = decode_json(do { local $/; <STDIN> });
      my @own = grep {
        ($_->{vmid} // "") eq $vmid && ($_->{notes} // "") =~ / - \Q$mark\E \Q$vmid\E-\d{8}-\d{6}-\d+\s*\z/
      } @$list;
      my $left = $keep - 1;
      for (sort { $b->{ctime} <=> $a->{ctime} } @own) {
        next if $_->{volid} eq $current;
        if ($left > 0) { $left--; next }
        print "$_->{volid}\n";
      }' "$VMID" "$KEEP" "$BACKUP_VOLID" "$BACKUP_MARK" <<<"$json" 2>>"$LOG"); then
    say "WARNING: cannot list the backups on '$STORAGE'; old ones of this tool were not removed"
    return 0
  fi
  while IFS= read -r volid; do
    [[ -n "$volid" ]] || continue
    if pvesh set "$api/$volid" --protected 0 >>"$LOG" 2>&1 && pvesm free "$volid" >>"$LOG" 2>&1; then
      say "Removed an older backup of this tool: $volid"
    else
      pvesh set "$api/$volid" --protected 1 >>"$LOG" 2>&1
      say "WARNING: could not remove the older backup $volid"
    fi
  done <<<"$old"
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
  REASON=${REASON:+$REASON; }$*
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
  REASON=$1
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
    REASON="$1; the LXC did not start after the restore" finish "$EX_UNHEALTHY" "ROLLED BACK but the LXC did not start - backup $BACKUP_VOLID"
  if wait_healthy; then
    finish "$EX_ROLLED_BACK" "ROLLED BACK - $1; restored $BACKUP_VOLID, app healthy"
  fi
  REASON="$1; the app is not healthy after the restore"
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

# Enter does not tick, so an OK with nothing ticked asks again; Cancel and Esc fail.
checklist() { # prompt height width rows item...
  local picked note=""
  while :; do
    picked=$(whiptail --backtitle "$BACKTITLE" --title "$TITLE" --separate-output --checklist \
      "$1"$'\n'"Space to tick, Enter for OK$note" "${@:2}" 3>&1 1>&2 2>&3) || return 1
    [[ -z "$picked" ]] || break
    note=$'\n'"Tick at least one with Space, then OK"
  done
  printf '%s\n' "$picked"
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
    echo "Reading the LXC list..." >&2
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
    echo "Reading the backup storages..." >&2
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
    "Update the app in LXC $VMID?\n\nIt is backed up to '$STORAGE' first and is down while the backup runs. If the update or the health check fails, that backup is restored over the LXC.\n\nThis tool's older backups of it are removed, keeping $KEEP." 16 70 ||
    cancelled
}

# -------------------------------------------------------------- schedule ----

require_node() {
  if [[ "$(id -u)" != 0 ]] || ! command -v pveversion >/dev/null 2>&1; then
    echo "NOTHING CHANGED - run this as root on a Proxmox VE node" >&2
    exit "$EX_REFUSED"
  fi
}

# Minutes since Monday 00:00 (local time) at which this node's enabled vzdump
# jobs start, one per line. A schedule that cannot be read gives a line
# "!schedule: reason" and status 1; the others are still printed.
backup_starts() {
  local schedule after json starts now i err why rc=0
  [[ -e "$JOBS_CFG" ]] || return 0
  [[ -r "$JOBS_CFG" ]] || {
    echo "!all: cannot read $JOBS_CFG"
    return 1
  }
  err=$(mktemp) || return 1
  now=$(date +%s)
  while IFS= read -r schedule; do
    after=$now why=""
    # 100 events a call (the API's limit), until a week is covered.
    # More than 1000 starts a week leaves no clear time anyway.
    for ((i = 0; i < 10; i++)); do
      json=$(pvesh get /cluster/jobs/schedule-analyze --schedule "$schedule" \
        --starttime "$after" --iterations 100 --output-format json 2>"$err" </dev/null) || {
        why="pvesh: $(grep -m1 . "$err" || echo "exit status only")"
        break
      }
      starts=$(perl -MJSON::PP -e '
        my $last = 0;
        for (@{ decode_json(do { local $/; <STDIN> }) }) {
          my (undef, $min, $hour, undef, undef, undef, $wday) = localtime($_->{timestamp});
          print(((($wday + 6) % 7) * 1440 + $hour * 60 + $min), "\n");
          $last = $_->{timestamp};
        }
        print "last $last\n";' <<<"$json" 2>"$err") || {
        why="unreadable answer: $(grep -m1 . "$err")"
        break
      }
      after=$(sed -n 's/^last //p' <<<"$starts")
      grep -v '^last ' <<<"$starts"
      ((after > 0 && after < now + 604800)) || break
    done
    [[ -z "$why" ]] || {
      echo "!'$schedule': $why"
      rc=1
    }
  done < <(awk -v node="$(hostname -s 2>/dev/null)" '
    function flush() { if (job && on && schedule != "" && (only == "" || only == node)) print schedule }
    /^[^ \t]/ { flush(); job = ($1 == "vzdump:"); on = 1; schedule = ""; only = "" }
    /^[ \t]+schedule[ \t]/ { sub(/^[ \t]+schedule[ \t]+/, ""); schedule = $0 }
    /^[ \t]+enabled[ \t]+0/ { on = 0 }
    /^[ \t]+node[ \t]/ { only = $2 }
    END { flush() }' "$JOBS_CFG" | sort -u)
  rm -f "$err"
  return "$rc"
}

# Sets STARTS, once per run: each pvesh call takes a second or so.
load_backup_starts() {
  [[ -z "${STARTS_RC:-}" ]] || return "$STARTS_RC"
  echo "Reading backup job times..." >&2
  STARTS_RC=0
  STARTS=$(backup_starts) || STARTS_RC=1
  STARTS_FAILED=$(sed -n 's/^!//p' <<<"$STARTS")
  STARTS=$(grep -v '^!' <<<"$STARTS")
  return "$STARTS_RC"
}

day_index() { # name
  local i
  for i in "${!DAY_NAMES[@]}"; do
    [[ "${DAY_NAMES[i]}" != "$1" ]] || {
      echo "$i"
      return 0
    }
  done
  return 1
}

hhmm() { printf '%02d:%02d' $(($1 / 60 % 24)) $(($1 % 60)); }

# Prints the first chosen day whose run would start less than two hours after a
# backup job does. $1 minute of the day, $2 days "mon,thu", $3 backup_starts.
conflict() {
  local day start at diff
  for day in ${2//,/ }; do
    at=$(($(day_index "$day") * 1440 + $1))
    for start in $3; do
      diff=$(((at - start + 10080) % 10080))
      ((diff < 120)) || continue
      echo "$day $(hhmm "$1") is $diff minutes after a backup job starting ${DAY_NAMES[start / 1440]} $(hhmm $((start % 1440)))"
      return 0
    done
  done
  return 1
}

# The first time from $1 on, in 15 minute steps, clear of every backup job.
free_time() { # minute days starts
  local i at
  for ((i = 0; i < 96; i++)); do
    at=$((($1 + i * 15) % 1440))
    conflict "$at" "$2" "$3" >/dev/null || {
      hhmm "$at"
      return 0
    }
  done
  return 1
}

minutes() { # HH:MM
  echo $((10#${1%:*} * 60 + 10#${1#*:}))
}

# Sets DAYS to a clean list in week order, or fails.
clean_days() { # "mon,thu" | daily
  local list=${1,,} day out=""
  [[ "$list" != daily ]] || list=mon,tue,wed,thu,fri,sat,sun
  for day in ${list//,/ }; do day_index "$day" >/dev/null || return 1; done
  for day in "${DAY_NAMES[@]}"; do
    [[ ",$list," != *",$day,"* ]] || out+=${out:+,}$day
  done
  [[ -n "$out" ]] && DAYS=$out
}

valid_time() { [[ "$1" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]]; }

check_time_against_backups() {
  local why other
  if ! load_backup_starts; then
    while IFS= read -r why; do
      echo "WARNING: could not read the backup job times of schedule $why"
    done <<<"${STARTS_FAILED:-all: no temporary file}"
    echo "WARNING: check that $RUN_AT is clear of those jobs"
  fi
  why=$(conflict "$(minutes "$RUN_AT")" "$DAYS" "$STARTS") || return 0
  other=$(free_time "$(minutes "$RUN_AT")" "$DAYS" "$STARTS") || other=""
  echo "WARNING: $why.${other:+ A clear time: $other}"
}

write_templates() {
  mkdir -p "$TEMPLATE_DIR" 2>/dev/null || return 1
  # shellcheck disable=SC2016 # handlebars, not shell
  [[ -s "$TEMPLATE_DIR/lxc-safe-update-subject.txt.hbs" ]] ||
    echo '{{subject}}' >"$TEMPLATE_DIR/lxc-safe-update-subject.txt.hbs" || return 1
  [[ -s "$TEMPLATE_DIR/lxc-safe-update-body.txt.hbs" ]] ||
    echo '{{body}}' >"$TEMPLATE_DIR/lxc-safe-update-body.txt.hbs"
}

# Through the Proxmox notification system (PVE 8.1+), else mail to root. Never
# fails, and runs only after every LXC is done.
notify() { # severity subject body
  local api=inline mail
  # PVE 8.2 replaced inline title and body by named template files.
  if [[ -d "$VENDOR_TEMPLATES" ]] && write_templates; then
    api=named
  fi
  # shellcheck disable=SC2016 # perl, not shell
  if timeout 60 perl -e '
    use strict;
    use warnings;
    require PVE::Notify;
    eval { require PVE::Cluster; PVE::Cluster::cfs_update() };
    my ($api, $severity, $subject, $body) = @ARGV;
    my $data = eval { PVE::Notify::common_template_data() } || {};
    $data->{subject} = $subject;
    $data->{body} = $body;
    my $fields = { type => "lxc-safe-update" };
    $fields->{hostname} = $data->{hostname} if defined $data->{hostname};
    my @what = $api eq "named" ? ("lxc-safe-update") : ("{{subject}}", "{{body}}");
    PVE::Notify::notify($severity, @what, $data, $fields);
  ' "$api" "$1" "$2" "$3" >>"$LOG" 2>&1 7>&- 8>&-; then
    say "Notification sent"
    return 0
  fi
  mail=$(command -v sendmail || command -v proxmox-mail-forward)
  if [[ -n "$mail" ]] &&
    printf 'To: root\nSubject: %s\n\n%s\n' "$2" "$3" |
    if [[ "$mail" == *sendmail ]]; then
      timeout 60 "$mail" root
    else
      timeout 60 "$mail"
    fi >>"$LOG" 2>&1 7>&- 8>&-; then
    say "No Proxmox notification possible; mailed root instead"
    return 0
  fi
  say "WARNING: could not send a notification: $2"
  return 0
}

schedule_value() { sed -n "s/^$1=//p" "$SCHEDULE_CONF" 2>/dev/null | head -n1; }

load_schedule() {
  local id
  [[ -r "$SCHEDULE_CONF" ]] || return 1
  STORAGE=$(schedule_value STORAGE)
  CONFIG=$(schedule_value CONFIG)
  DAYS=$(schedule_value DAYS)
  RUN_AT=$(schedule_value TIME)
  KEEP=$(schedule_value KEEP)
  UPDATE_TIMEOUT=$(schedule_value UPDATE_TIMEOUT)
  HEALTH_TIMEOUT=$(schedule_value HEALTH_TIMEOUT)
  NOTIFY_SUCCESS=$(schedule_value NOTIFY_SUCCESS)
  read -r -a VMIDS <<<"$(schedule_value VMIDS)"
  [[ "$STORAGE" =~ ^[A-Za-z][A-Za-z0-9._-]*$ && "$KEEP" =~ ^[1-9][0-9]?$ &&
    "$UPDATE_TIMEOUT" =~ ^[1-9][0-9]{0,5}$ && "$HEALTH_TIMEOUT" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  ((${#VMIDS[@]})) || return 1
  for id in "${VMIDS[@]}"; do [[ "$id" =~ ^[1-9][0-9]{2,8}$ ]] || return 1; done
}

# Writes stdin to a file in one step.
put_file() { # path mode
  local tmp
  mkdir -p "${1%/*}" && tmp=$(mktemp "${1%/*}/.lsu.XXXXXX") || return 1
  if cat >"$tmp" && chmod "$2" "$tmp" && mv -f "$tmp" "$1"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# The script as it is running, from its file or from bash -c.
own_text() {
  local text=""
  if [[ -n "${BASH_EXECUTION_STRING:-}" ]]; then
    text=$BASH_EXECUTION_STRING
  elif [[ -f "$SELF" ]]; then
    text=$(cat "$SELF")
  fi
  [[ "$text" == '#!'* ]] || return 1
  printf '%s\n' "$text"
}

# A copy an earlier --install-schedule wrote, and not something put there since.
own_copy() { # path
  [[ -f "$1" && ! -L "$1" && "$(sed -n 2p "$1" 2>/dev/null)" == "$INSTALL_MARK" ]]
}

check_install_path() {
  [[ "$INSTALL_PATH" =~ ^/[^[:space:]%]*[^[:space:]%/]$ ]] || {
    echo "NOTHING CHANGED - LSU_INSTALL_PATH must be an absolute file path without spaces or %" >&2
    exit "$EX_REFUSED"
  }
  [[ -e "$INSTALL_PATH" || -L "$INSTALL_PATH" ]] || return 0
  own_copy "$INSTALL_PATH" && return 0
  if [[ ! -d "$INSTALL_PATH" ]] && on_terminal; then
    whiptail --backtitle "$BACKTITLE" --title "$TITLE" --defaultno --yesno \
      "$INSTALL_PATH exists and was not installed by --install-schedule.\n\nYes REPLACES that file: its content is lost. Removing the schedule later DELETES it.\n\nReplace it?" 15 70 &&
      return 0
  fi
  echo "NOTHING CHANGED - $INSTALL_PATH exists and was not installed by --install-schedule. Move it away, or set LSU_INSTALL_PATH to another path." >&2
  exit "$EX_REFUSED"
}

# Prints a change of the schedule and keeps it in the log folder.
schedule_log() { # line
  echo "$1"
  echo "$(date '+%F %T') $1" >>"$LOG_ROOT/schedule.log" || echo "WARNING: cannot write $LOG_ROOT/schedule.log"
  journal info "$1"
}

install_schedule() {
  local id why type text day cron_days="" list status n=0 action=installed
  require_node
  clean_days "$DAYS" || {
    echo "NOTHING CHANGED - bad --days '$DAYS'" >&2
    exit "$EX_USAGE"
  }
  if [[ -n "$CONFIG" ]]; then
    CONFIG=$(readlink -f -- "$CONFIG") && [[ -r "$CONFIG" ]] || {
      echo "NOTHING CHANGED - cannot read the config file" >&2
      exit "$EX_REFUSED"
    }
  fi
  echo "Checking the backup storage..." >&2
  type=$(storage_type "$STORAGE")
  can_protect "$type" || {
    echo "NOTHING CHANGED - storage '$STORAGE' is not available or cannot protect backups" >&2
    exit "$EX_REFUSED"
  }
  list=$(pct list 2>/dev/null)
  for id in "${VMIDS[@]}"; do
    progress "Checking $id ($((++n))/${#VMIDS[@]})"
    status=$(awk -v id="$id" '$1 == id {print $2}' <<<"$list")
    why=$(why_refused "$id" "$status")
    [[ -z "$why" ]] || {
      progress_end
      echo "NOTHING CHANGED - LXC $id would be refused: $why" >&2
      exit "$EX_REFUSED"
    }
  done
  progress_end
  text=$(own_text) || {
    echo "NOTHING CHANGED - cannot read this script to install it; download it to a file and run that" >&2
    exit "$EX_REFUSED"
  }
  check_install_path
  for day in ${DAYS//,/ }; do
    cron_days+=${cron_days:+,}$(($(day_index "$day") + 1))
  done

  # The cron entry goes last, so a failure leaves nothing that would run.
  install_failed() {
    echo "FAILED to install the schedule" >&2
    exit "$EX_REFUSED"
  }
  mkdir -p "$LOG_ROOT" || install_failed
  [[ ! -e "$SCHEDULE_CONF" ]] || action=replaced
  # Running from an installed copy, the text has the marker already.
  text=${text/$'\n'"$INSTALL_MARK"$'\n'/$'\n'}
  printf '%s\n%s\n%s\n' "${text%%$'\n'*}" "$INSTALL_MARK" "${text#*$'\n'}" |
    put_file "$INSTALL_PATH" 755 || install_failed
  put_file "$SCHEDULE_CONF" 600 <<CONF || install_failed
# lxc-safe-update schedule; change it with --install-schedule
VMIDS=${VMIDS[*]}
STORAGE=$STORAGE
DAYS=$DAYS
TIME=$RUN_AT
KEEP=$KEEP
CONFIG=$CONFIG
UPDATE_TIMEOUT=$UPDATE_TIMEOUT
HEALTH_TIMEOUT=$HEALTH_TIMEOUT
NOTIFY_SUCCESS=$NOTIFY_SUCCESS
INSTALLED=$INSTALL_PATH
CONF
  put_file "$CRON_FILE" 644 <<CRON || install_failed
# lxc-safe-update schedule; remove it with --remove-schedule
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$((10#${RUN_AT#*:})) $((10#${RUN_AT%:*})) * * $cron_days root $INSTALL_PATH --scheduled >>$LOG_ROOT/cron.log 2>&1
CRON
  write_templates || echo "WARNING: cannot write $TEMPLATE_DIR; notifications will be retried at run time"
  check_time_against_backups
  schedule_log "Schedule $action: LXC ${VMIDS[*]} on $DAYS at $RUN_AT, backups to '$STORAGE' (keep $KEEP)"
  echo "Script: $INSTALL_PATH  Logs: $LOG_ROOT"
}

remove_schedule() {
  local script copy=() was
  require_node
  if [[ ! -e "$CRON_FILE" && ! -e "$SCHEDULE_CONF" ]]; then
    echo "No schedule installed"
    return 0
  fi
  script=$(schedule_value INSTALLED) # LSU_INSTALL_PATH may differ by now
  script=${script:-$INSTALL_PATH}
  if own_copy "$script"; then
    copy=("$script")
  elif [[ -e "$script" || -L "$script" ]]; then
    echo "Left $script in place: it was not installed by --install-schedule"
  fi
  was="LXC $(schedule_value VMIDS) on $(schedule_value DAYS) at $(schedule_value TIME), backups to '$(schedule_value STORAGE)'"
  rm -f "$CRON_FILE" "$SCHEDULE_CONF" "${copy[@]}" \
    "$TEMPLATE_DIR/lxc-safe-update-subject.txt.hbs" "$TEMPLATE_DIR/lxc-safe-update-body.txt.hbs" || {
    echo "FAILED to remove the schedule" >&2
    exit "$EX_REFUSED"
  }
  mkdir -p "$LOG_ROOT"
  schedule_log "Schedule removed: $was"
  echo "Logs are kept in $LOG_ROOT"
}

show_schedule() {
  local last
  require_node
  if ! load_schedule; then
    [[ -e "$CRON_FILE" || -e "$SCHEDULE_CONF" ]] &&
      echo "The schedule in $SCHEDULE_CONF is incomplete; set it up again" && return 0
    echo "No schedule installed"
    return 0
  fi
  cat <<SHOW
LXCs:    ${VMIDS[*]}
When:    $DAYS at $RUN_AT
Storage: $STORAGE (keep $KEEP backups per LXC)
Notify:  $( ((NOTIFY_SUCCESS)) && echo "every run" || echo "only when something went wrong")
Cron:    $(grep -- '--scheduled' "$CRON_FILE" 2>/dev/null || echo "MISSING - set the schedule up again")
SHOW
  check_time_against_backups
  last=$(find "$LOG_ROOT" -maxdepth 1 -name 'scheduled-*.log' 2>/dev/null | sort | tail -n1)
  [[ -z "$last" ]] || {
    echo "Last run ($last):"
    tail -n 15 "$last"
  }
}

# One LXC after another, each in its own process exactly like a manual run.
run_scheduled() {
  local id rc out result state body="" failed=0 declined=0 config=() lock
  require_node
  mkdir -p "$LOG_ROOT" || exit "$EX_REFUSED"
  LOG=$LOG_ROOT/scheduled-$(date +%Y%m%d-%H%M%S)-$$.log
  if ! load_schedule; then
    say "NOTHING CHANGED - no usable schedule in $SCHEDULE_CONF"
    journal err "event=run-not-started reason=\"no usable schedule in $SCHEDULE_CONF\" log=$LOG"
    notify error "lxc-safe-update: scheduled run did not start" "No usable schedule in $SCHEDULE_CONF"
    exit "$EX_SCHEDULE"
  fi

  lock=$LOCK_DIR/lxc-safe-update
  if ! (umask 077 && : >>"$lock.lock" && : >>"$lock-scheduled.lock") ||
    ! exec 7>>"$lock-scheduled.lock" 8>>"$lock.lock"; then
    journal err "event=run-not-started reason=\"cannot create or open the lock files\" log=$LOG"
    exit "$EX_REFUSED"
  fi
  if ! flock -n 7 || ! flock -w "$LOCK_WAIT" 8; then
    say "NOTHING CHANGED - another lxc-safe-update run is still active"
    journal warning "event=run-start lxcs=${#VMIDS[@]} log=$LOG"
    for id in "${VMIDS[@]}"; do
      journal_result "$EX_REFUSED" "$id" "$(ct_name "$id")" "another lxc-safe-update run is still active" "$LOG"
    done
    journal err "event=run-end lxcs=${#VMIDS[@]} failed=${#VMIDS[@]} declined=0 log=$LOG"
    notify error "lxc-safe-update: scheduled run did not start" \
      "Another lxc-safe-update run was still active. Not updated: ${VMIDS[*]}"
    exit "$EX_SCHEDULE"
  fi

  trap '' HUP PIPE
  trap 'STOP=1' INT TERM QUIT
  [[ -z "$CONFIG" ]] || config=(--config "$CONFIG")
  say "Scheduled run: LXC ${VMIDS[*]}, backups to '$STORAGE'"
  journal info "event=run-start lxcs=${#VMIDS[@]} log=$LOG"
  out=$LOG_ROOT/.scheduled-output
  for id in "${VMIDS[@]}"; do
    if ((STOP)); then
      failed=$((failed + 1))
      say "$id: NOT RUN - the scheduled run was stopped"
      journal_result "$EX_INTERRUPTED" "$id" "$(ct_name "$id")" "not run: the scheduled run was stopped" "$LOG"
      body+="$id: NOT RUN - the scheduled run was stopped"$'\n'
      continue
    fi
    rc=0
    LSU_IN_SCHEDULE=1 bash "$SELF" --storage "$STORAGE" "${config[@]}" --keep "$KEEP" \
      --update-timeout "$UPDATE_TIMEOUT" --health-timeout "$HEALTH_TIMEOUT" "$id" >"$out" 2>&1 </dev/null || rc=$?
    cat "$out" 2>/dev/null
    result=$(sed -n 's/^RESULT: //p' "$out" | tail -n1)
    # The child logs its result with its RESULT line; without one, this does.
    [[ -n "$result" ]] ||
      journal_result "$rc" "$id" "$(ct_name "$id")" "the update process ended without a result" "$LOG"
    case "$rc" in
    "$EX_OK") state=ok ;;
    "$EX_SKIPPED")
      state=DECLINED
      declined=$((declined + 1))
      ;;
    *)
      if ((rc == EX_REFUSED)) && [[ "$result" == *"never-automatic list"* ]]; then
        state=skipped
      else
        state=FAILED
        failed=$((failed + 1))
      fi
      ;;
    esac
    say "$id: $state - ${result:-no result, exit $rc}"
    body+="$id: $state - ${result:-no result, exit $rc}"$'\n'
  done
  rm -f "$out"

  say "Done: ${#VMIDS[@]} LXC, $failed failed, $declined declined"
  local priority=info
  ((declined)) && priority=warning
  ((failed)) && priority=err
  journal "$priority" "event=run-end lxcs=${#VMIDS[@]} failed=$failed declined=$declined log=$LOG"
  body+=$'\n'"Summary log on the node: $LOG"
  if ((failed)); then
    notify error "lxc-safe-update: $failed of ${#VMIDS[@]} LXC failed" "$body"
    exit "$EX_SCHEDULE"
  elif ((declined)); then
    notify warning "lxc-safe-update: $declined of ${#VMIDS[@]} LXC declined the update" "$body"
  elif ((NOTIFY_SUCCESS)); then
    notify info "lxc-safe-update: all good" "$body"
  fi
  exit "$EX_OK"
}

# The questions of "Set up a schedule". Fills the settings install_schedule reads.
ask_schedule() {
  local id status rest type why picked items=() skipped="" starts free note list total n=0 name summary
  local names=() current="" intro="LXCs to update, one after another:"
  require_node
  current=$(schedule_value VMIDS)
  [[ -z "$current" ]] ||
    intro="Scheduled now: $current on $(schedule_value DAYS) at $(schedule_value TIME)"$'\n'"$intro"
  echo "Reading the LXC list..." >&2
  list=$(pct list 2>/dev/null | awk '$2 == "running"')
  total=$(grep -c . <<<"$list")
  while read -r id status rest; do
    [[ -n "$id" ]] || continue
    name=${rest##* }
    progress "Checking $id $name ($((++n))/$total)"
    why=$(why_refused "$id" "$status")
    if [[ -n "$why" ]]; then
      skipped+="$id $name: $why"$'\n'
    else
      items+=("$id" "$name" OFF)
      names[id]=$name
    fi
  done <<<"$list"
  progress_end
  [[ -z "$skipped" ]] ||
    whiptail --backtitle "$BACKTITLE" --title "$TITLE" --scrolltext --msgbox \
      "Left out, a run would refuse them:"$'\n\n'"$skipped" 20 76 || cancelled
  ((${#items[@]})) || {
    echo "NOTHING CHANGED - no LXC on this node can be updated" >&2
    exit "$EX_REFUSED"
  }
  picked=$(checklist "$intro" 22 70 9 "${items[@]}") || cancelled
  read -r -d '' -a VMIDS <<<"$picked"

  items=()
  echo "Reading the backup storages..." >&2
  while read -r id type status rest; do
    [[ "$status" == active ]] && can_protect "$type" && items+=("$id" "$type")
  done < <(pvesm status --content backup 2>/dev/null)
  ((${#items[@]})) || {
    echo "NOTHING CHANGED - no active storage can hold protected backups" >&2
    exit "$EX_REFUSED"
  }
  STORAGE=$(choose "Select the backup storage:" "${items[@]}") || cancelled

  items=()
  for id in "${DAY_NAMES[@]}"; do items+=("$id" "" OFF); done
  picked=$(checklist "Days to run on:" 18 50 7 "${items[@]}") || cancelled
  clean_days "${picked//$'\n'/,}" || cancelled

  load_backup_starts || true # what could be read still counts
  starts=$STARTS
  free=$(free_time 240 "$DAYS" "$starts") || free=04:00
  note="Time of day (HH:MM, node time):"
  while :; do
    RUN_AT=$(whiptail --backtitle "$BACKTITLE" --title "$TITLE" --inputbox "$note" 12 70 "$free" 3>&1 1>&2 2>&3) ||
      cancelled
    if ! valid_time "$RUN_AT"; then
      note="'$RUN_AT' is not a time. Time of day (HH:MM, node time):"
      continue
    fi
    why=$(conflict "$(minutes "$RUN_AT")" "$DAYS" "$starts") || break
    free=$(free_time "$(minutes "$RUN_AT")" "$DAYS" "$starts") || free=$RUN_AT
    whiptail --backtitle "$BACKTITLE" --title "$TITLE" --yes-button "Change" --no-button "Keep $RUN_AT" --yesno \
      "$why.\n\nA clear time would be $free." 12 70 || break
    note="Time of day (HH:MM, node time):"
  done

  KEEP=$(whiptail --backtitle "$BACKTITLE" --title "$TITLE" --inputbox \
    "Backups made by this tool to keep per LXC:" 10 60 "$KEEP" 3>&1 1>&2 2>&3) || cancelled
  [[ "$KEEP" =~ ^[1-9][0-9]?$ ]] || cancelled
  NOTIFY_SUCCESS=0
  whiptail --backtitle "$BACKTITLE" --title "$TITLE" --defaultno --yesno \
    "Also send a notification when everything went well?" 10 60 && NOTIFY_SUCCESS=1
  # Days, time and storage come first: a long list scrolls.
  summary="Days: $DAYS"$'\n'"Time: $RUN_AT"$'\n'"Storage: $STORAGE (keep $KEEP)"$'\n\n'"${#VMIDS[@]} LXC to update:"
  for id in "${VMIDS[@]}"; do summary+=$'\n'"$id ${names[id]}"; done
  summary+=$'\n\n'"Each is backed up first and is down meanwhile; a failed update is rolled back by restoring over the LXC."
  local scroll=()
  # A scrolling box starts in the text, where Enter does nothing.
  if ((${#VMIDS[@]} > 8)); then
    scroll=(--scrolltext)
    summary="Arrows scroll the list. Tab to Yes or No, then Enter."$'\n'"$summary"
  fi
  whiptail --backtitle "$BACKTITLE" --title "$TITLE" "${scroll[@]}" --yesno "$summary" 22 70 || cancelled
}

# The menu shown when the script is started without saying what to do.
start_menu() {
  local action
  require_node
  action=$(choose "What do you want to do?" \
    run "Run once now" \
    install "Set up a schedule" \
    show "Show schedule" \
    remove "Remove schedule") || cancelled
  [[ "$action" == run ]] || MODE=$action
}

# ------------------------------------------------------------------ main ----

ROLLING_BACK=0

parse_args() {
  while (($#)); do
    case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --scheduled | --install-schedule | --remove-schedule | --show-schedule)
      [[ -z "$MODE" ]] || {
        usage >&2
        exit "$EX_USAGE"
      }
      MODE=${1#--}
      MODE=${MODE%-schedule}
      ;;
    --notify-success) NOTIFY_SUCCESS=1 ;;
    --storage | --config | --update-timeout | --health-timeout | --keep | --days | --time)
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
      --keep) KEEP=$2 ;;
      --days) DAYS=$2 ;;
      --time) RUN_AT=$2 ;;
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
      [[ -n "$1" ]] || {
        usage >&2
        exit "$EX_USAGE"
      }
      VMIDS+=("$1")
      ;;
    esac
    shift
  done
  if [[ "$MODE" != install ]]; then
    # Only a schedule takes more than one LXC, days or a time.
    ((${#VMIDS[@]} <= 1)) && [[ -z "$DAYS$RUN_AT" ]] || {
      usage >&2
      exit "$EX_USAGE"
    }
    VMID=${VMIDS[0]:-}
  fi
  [[ "$KEEP" =~ ^[1-9][0-9]?$ ]] || {
    usage >&2
    exit "$EX_USAGE"
  }
  case "$MODE" in
  scheduled | remove | show)
    if [[ -n "$VMID$STORAGE" ]] || ((DRY_RUN)); then
      usage >&2
      exit "$EX_USAGE"
    fi
    return 0
    ;;
  install)
    ((!DRY_RUN)) || {
      usage >&2
      exit "$EX_USAGE"
    }
    # With nothing to go on, a terminal is asked instead.
    if ((${#VMIDS[@]})) || [[ -n "$DAYS$RUN_AT" ]] || ! on_terminal; then
      if ((${#VMIDS[@]} == 0)) || [[ -z "$STORAGE" || -z "$DAYS" ]] || ! valid_time "$RUN_AT"; then
        echo "--install-schedule needs --storage, --days, --time HH:MM and VMIDs" >&2
        usage >&2
        exit "$EX_USAGE"
      fi
      local id
      for id in "${VMIDS[@]}"; do
        [[ "$id" =~ ^[1-9][0-9]{2,8}$ ]] || {
          usage >&2
          exit "$EX_USAGE"
        }
      done
    fi
    ;;
  esac
  if [[ -z "$MODE" && (-z "$VMID" || -z "$STORAGE") ]] && ! on_terminal; then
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
  local asked_to_install=0
  [[ "$MODE" != install || ${#VMIDS[@]} -gt 0 ]] || asked_to_install=1
  # Every Proxmox command inherits this. With a stricter one, vzdump's
  # unprivileged tar cannot enter its tmpdir, and pct restore and update would
  # create files nobody else can read. Privacy is set on the run directory.
  umask 022
  [[ "$MODE" == scheduled ]] && run_scheduled
  header_info
  if [[ -z "$MODE$VMID$STORAGE" ]] && ((!DRY_RUN)) && on_terminal; then
    start_menu
    [[ "$MODE" != install ]] || asked_to_install=1
  fi
  case "$MODE" in
  install)
    ((asked_to_install)) && ask_schedule
    install_schedule
    exit "$EX_OK"
    ;;
  remove)
    remove_schedule
    exit "$EX_OK"
    ;;
  show)
    show_schedule
    exit "$EX_OK"
    ;;
  esac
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
    # A scheduled run logs this one itself, as its child gives no RESULT line.
    ((DRY_RUN)) || [[ -n "${LSU_IN_SCHEDULE:-}" ]] ||
      journal_result "$EX_REFUSED" "$VMID" "$(ct_name "$VMID")" "cannot create $RUN_DIR" -
    exit "$EX_REFUSED"
  fi
  LOG=$RUN_DIR/run.log
  say "lxc-safe-update $VMID$( ((DRY_RUN)) && echo ' (dry run)')"
  if ((!DRY_RUN)); then
    JOURNAL=1
    CT_NAME=$(ct_name "$VMID")
    journal info "event=start vmid=$VMID name=${CT_NAME:--} log=$LOG"
  fi

  preflight
  abort_if_interrupted

  say "Detecting the health check and taking a baseline..."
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

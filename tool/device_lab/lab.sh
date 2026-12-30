#!/usr/bin/env bash
# All-for-all device lab: debug builds on Android (adb), this Linux machine
# and a Windows PC (ssh) pair with each other, make a group, then test
# messages, files and every route between each pair and in the group.
#
#   SSHPASS=… WINDOWS=user@host LINUX_BUNDLE=~/conest-lab/linux \
#     RELAY=host:7667 [MATRIX_URL=http://lan-ip:8008 MATRIX_PASSWORD=…] \
#     tool/device_lab/lab.sh
#
# Needs the CI debug artifacts installed:
#   Android: the debug APK (package dev.conest.conest.debug);
#   Linux:   the debug bundle unpacked at $LINUX_BUNDLE;
#   Windows: the debug bundle unpacked at $WINDOWS_DIR (default
#            C:\Users\<user>\conest-lab\conest-debug-windows-x64).
# Each lab instance keeps its own data (portable on desktops, the debug
# package's own on Android), next to the user's real Conest.
#
# Pairing, so that every device is every other's contact:
#   A (Android) waits and approves; B (Linux) takes A's invite and
#   approves; C (Windows) takes both and makes the group lab-all.
# Reports land in ./device-lab-reports/<run>/, summarised at the end
# (tool/device_lab/summarize.py).
set -euo pipefail

: "${WINDOWS:?user@host of the Windows PC, or none to leave Windows out}"
# WINDOWS=none: the run goes on the phone(s) and Linux only.
WIN_ON=1
[ "$WINDOWS" = none ] && WIN_ON=0
[ "$WIN_ON" = 0 ] || : "${SSHPASS:?the Windows password, in the environment only}"
: "${LINUX_BUNDLE:?the unpacked Linux debug bundle}"
RELAY=${RELAY:-}
RUN=${RUN:-all}
# The power setting each lab app runs with (the gate measures warm devices;
# POWER=cold or automatic tests cold mode itself).
POWER=${POWER:-balanced}
WAIT=${WAIT:-20}
# How long each device stays online after its own tests, for the others.
LINGER=${LINGER:-600}
# Every device writes its report by this many seconds after it starts, with
# what it has, even if its run hangs (the report says deadlineReached).
DEADLINE=${DEADLINE:-2700}
PACKAGE=${PACKAGE:-dev.conest.conest.debug}
win_user=${WINDOWS%@*}
WINDOWS_DIR=${WINDOWS_DIR:-C:\\Users\\$win_user\\conest-lab\\conest-debug-windows-x64}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
out=device-lab-reports/$stamp

relay_arg=()
[ -n "$RELAY" ] && relay_arg=("--debug-relay=$RELAY")
# Every carrier the devices can run, switched on before pairing (empty:
# none). Meshtastic and MeshCore need radios and are not in the lab.
# NOSTR_ROUTE_DIAGNOSTICS=1 opts every device into bounded debug route evidence.
CARRIERS=${CARRIERS-nostr,tor,email,bitchat,reticulum}
RETICULUM=${RETICULUM:-}
# The chatmail server for email (a network may block the default).
CHATMAIL=${CHATMAIL:-}
# Each lab device's mail account, kept between runs (chatmail servers limit
# sign-ups per address, and every fresh run would sign up again): one file
# per device name, written after a sign-up. Outside the repo.
EMAIL_DIR=${EMAIL_DIR:-$HOME/conest-lab/email}
# A lab homeserver with an account per device named lab-android,
# lab-linux and lab-windows, all with MATRIX_PASSWORD (empty: no Matrix).
# One transport only (a TransportKind name, such as nostr or tor): every
# other one, LAN too, is off on every device from before pairing, so
# contacts are added and messages sent over it alone.
ONLY=${ONLY:-}
MATRIX_URL=${MATRIX_URL:-}
MATRIX_PASSWORD=${MATRIX_PASSWORD:-}
# Conest sends Matrix passwords over plain HTTP only to this machine
# (localhost). MATRIX_TUNNEL=PORT makes a lab homeserver on this Linux
# machine's PORT local on the phone (adb reverse) and on Windows (an ssh
# tunnel for the run); use MATRIX_URL=http://localhost:PORT with it.
MATRIX_TUNNEL=${MATRIX_TUNNEL:-}
# TUNNELS="PORT …" does the same for other lab services on this machine
# (a Reticulum node: RETICULUM=localhost:PORT), past its firewall.
TUNNELS=${TUNNELS:-}

# Only the explicitly selected three-device gate uses this adapter. It
# validates the profiles and private fixtures before any reset. The same
# preflight runs for direct lab invocations in this mode.
EXISTING_ACCOUNTS_ONLY=${EXISTING_ACCOUNTS_ONLY-0}
cleanup_accounts=0
android_uid="" android_pid="" instrument_helper="" instrument_armed=0
android_user=0 android_generation=0 android_owner_uid="" android_owner_pin="" android_name=""

# The private preflight leases the named phone and its sole owner profile.
# Pin all further calls, including the bounded child-shell report probes.
strict_adb() {
  (unset SSHPASS; timeout -k 2 30 adb -s "$ANDROID_SERIAL" "$@" 2>/dev/null)
}
export -f strict_adb

# The private owner creates a full user after the cleanup trap is armed.
# Check both rosters and the package independently of its prepare receipt.
strict_android_identity() {
  local command snapshot
  [[ "$PACKAGE" = dev.conest.conest.debug && "$android_user" =~ ^(0|[1-9][0-9]{0,4})$ ]] || return 1
  # Read one fresh snapshot within the report deadline. Every command must
  # succeed and the foreground must match before either roster is requested.
  command='set -eu; u=$(am get-current-user); test "$u" = '"$android_user"'; echo "$u"; '
  command+='echo __conest_part__; pm list users; echo __conest_part__; dumpsys user; echo __conest_part__; '
  command+="pm list packages -U --user $android_user $PACKAGE; echo __conest_end__"
  snapshot=$(strict_adb shell "$command") || return 1
  python3 -c '
import hashlib, re, sys
user, generation, name, package = sys.argv[1:]
def require(ok):
    if not ok:
        sys.exit(1)
raw = sys.stdin.read().replace("\r\n", "\n")
require(raw.count("__conest_part__") == 3 and raw.count("__conest_end__") == 1)
require(raw.endswith("\n__conest_end__\n") and "\r" not in raw)
observed, roster, dump, packages = raw.removesuffix("\n__conest_end__\n").split("\n__conest_part__\n")
require(observed == user)
expected = {"0", user}
record = r"UserInfo\{([0-9]+):([^{}]*):([a-fA-F0-9]+)\}"
lines = roster.strip().splitlines()
require(lines and lines[0].strip() == "Users:")
listed = {}
for line in lines[1:]:
    row = re.fullmatch(record + r"(?:\s+running)?", line.strip())
    require(row and row[1] not in listed)
    listed[row[1]] = (row[2], row[3])
require(set(listed) == expected)
seen, typed, current, foreground = set(), set(), None, False
for line in dump.splitlines():
    line = line.strip()
    if line.startswith("Current user:"):
        require(not foreground and line.split(":", 1)[1].strip() == user)
        foreground = True
    if line.startswith("UserInfo{"):
        row = re.fullmatch(record + r"\s+serialNo=([0-9]+)(?:\s+.*)?", line)
        require(row and row[1] in listed and row[1] not in seen)
        current = row[1]
        seen.add(current)
        label, flags = listed[current]
        require(row[3] == flags)
        if current == "0":
            # PM can supply a localized owner label when dumpsys stores null.
            # Pin both views for this run without passing the label to children.
            require(row[4] == "0" and label.isprintable() and (row[2] == label or row[2] == "null"))
            owner = hashlib.sha256("\0".join((label, row[2], flags)).encode()).hexdigest()
        else:
            require(row[4] == generation and row[2] == label == name)
    if current is not None and line.startswith("Type:"):
        kind = "SYSTEM" if current == "0" else "SECONDARY"
        require(current not in typed and line.split(":", 1)[1].strip() == "android.os.usertype.full." + kind)
        typed.add(current)
require(foreground and seen == typed == expected)
prefix = "package:" + package
app = [line.strip() for line in packages.splitlines() if line.split()[:1] == [prefix]]
require(len(app) == 1 and re.fullmatch(re.escape(prefix) + r" uid:[1-9][0-9]*", app[0]))
print(app[0].split("uid:")[1] + ":" + owner)
' "$android_user" "$android_generation" "$android_name" "$PACKAGE" \
    <<<"$snapshot" 2>/dev/null
}

strict_android_target() {
  local serial user uid declared pin expected=${android_user:-0}
  local -a scope=()
  serial=$(strict_adb get-serialno) || return 1
  [[ "${serial%$'\r'}" = "$ANDROID_SERIAL" ]] || return 1
  if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
    declared=$(strict_android_identity) || return 1
    [[ "$declared" =~ ^([1-9][0-9]*):([a-f0-9]{64})$ ]] || return 1
    declared=${BASH_REMATCH[1]}
    pin=${BASH_REMATCH[2]}
    if [[ -z "${android_owner_pin:-}" ]]; then
      [[ "$expected" = 0 ]] || return 1
      android_owner_pin=$pin
    else
      [[ "$pin" = "$android_owner_pin" ]] || return 1
    fi
    [[ "${android_uid:-$declared}" = "$declared" ]] || return 1
    scope=(--user "$expected")
  else
    user=$(strict_adb shell am get-current-user) || return 1
    [[ "$expected" = 0 && "${user%$'\r'}" = 0 ]] || return 1
  fi
  uid=$(strict_adb shell run-as "$PACKAGE" "${scope[@]}" id -u) || return 1
  uid=${uid%$'\r'}
  [[ "${declared:-$uid}" = "$uid" && "${android_uid:-$uid}" = "$uid" ]] || return 1
  if [ "$expected" = 0 ]; then
    [[ "$uid" =~ ^1[0-9]{4}$ ]] || return 1
  else
    [[ "$uid" = "$expected$android_owner_uid" ]] || return 1
  fi
  android_uid=$uid
}

strict_android_process() {
  local value uid
  # Distinguish an inactive package from a failed adb connection.
  value=$(strict_adb shell "pidof $PACKAGE || { [ \$? = 1 ] && echo inactive; }") || return 1
  value=${value%$'\r'}
  [[ "$value" = inactive || "$value" =~ ^[1-9][0-9]*$ ]] || return 1
  if [[ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 && "$value" != inactive ]]; then
    uid=$(strict_adb shell ps -p "$value" -o UID=) || return 1
    [[ "$uid" =~ ^[[:space:]]*([1-9][0-9]*)[[:space:]]*$ &&
       "${BASH_REMATCH[1]}" = "$android_uid" ]] || return 1
  fi
  printf '%s' "$value"
}

strict_android_bound() {
  local pid
  [[ "$android_user" != 0 && -n "$android_owner_uid" ]] || return 1
  strict_android_target || return 1
  pid=$(strict_android_process) || return 1
  case "$1" in
    fresh) [[ "$pid" = inactive ]] ;;
    invite) [[ "$pid" = "$android_pid" && "$pid" != inactive ]] ;;
    report) [[ -n "$android_pid" && ( "$pid" = inactive || "$pid" = "$android_pid" ) ]] ;;
    tunnel) [[ "$pid" = inactive || "$pid" = "$android_pid" ]] ;;
    *) return 1 ;;
  esac
}

strict_android_file() {
  local phase=$1 transport=$2
  shift 2
  # Distinguish lost ownership from a report which is still being written.
  strict_android_bound "$phase" || return 125
  strict_adb "$transport" run-as "$PACKAGE" --user "$android_user" "$@"
}
export -f strict_android_identity strict_android_target strict_android_process \
  strict_android_bound strict_android_file

strict_instrument_preflight() {
  ENERGY=${ENERGY:-0} SCREEN=${SCREEN:-on} BACKGROUND=${BACKGROUND:-foreground}
  [[ "$ENERGY" =~ ^[01]$ && "$SCREEN" =~ ^(on|off)$ &&
     "$BACKGROUND" =~ ^(foreground|home)$ ]] || return 1
  [ "$SCREEN" != off ] || BACKGROUND=home
  [[ "$ENERGY:$SCREEN:$BACKGROUND" != 0:on:foreground ]] || return 0
  # Instrumented runs need an independent adapter with an explicit grant
  # and its own recovery policy. Never use the legacy global battery reset.
  instrument_helper=${CONEST_LAB_INSTRUMENT_HELPER:-}
  [[ "$instrument_helper" = /* && -f "$instrument_helper" &&
     -x "$instrument_helper" && ! -L "$instrument_helper" ]] || return 1
  export ENERGY SCREEN BACKGROUND
  "$instrument_helper" preflight </dev/null >/dev/null 2>&1
}

strict_ssh_options() {
  local known=${CONEST_LAB_WINDOWS_KNOWN_HOSTS:-}
  ssh_options=(-F /dev/null -o StrictHostKeyChecking=yes -o UpdateHostKeys=no
    -o ConnectTimeout=10 -o ConnectionAttempts=1 -o ServerAliveInterval=10
    -o ServerAliveCountMax=2 -o NumberOfPasswordPrompts=1)
  if [ -n "$known" ]; then
    [[ "$known" = /* && -f "$known" && ! -L "$known" &&
       "$known" =~ ^[[:alnum:]_./-]+$ ]] || return 1
    ssh_options+=(-o "UserKnownHostsFile=$known" -o GlobalKnownHostsFile=/dev/null)
  fi
}

strict_remote() {
  local command=$1; shift
  local -a ssh_options
  strict_ssh_options || return 1
  timeout -k 2 60 sshpass -e "$command" "${ssh_options[@]}" "$@" 2>/dev/null
}

win() {
  [ "$WIN_ON" = 1 ] || return 0
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
    strict_remote ssh "$WINDOWS" "$@"
  else
    sshpass -e ssh -o StrictHostKeyChecking=accept-new "$WINDOWS" "$@"
  fi
}
# The bounded wait_for probes run in a child shell.
export -f win strict_remote strict_ssh_options
export WIN_ON WINDOWS EXISTING_ACCOUNTS_ONLY

check_windows_pin() {
  # Private preflight emits only SHA256 of the UTF-8 lines (each ends in
  # LF): conest-windows-trial-v1, SID, exact WINDOWS_DIR and the lowercase
  # digests of conest.exe, data/app.so and conest_native.dll, in that order.
  local expected=${CONEST_WINDOWS_TRIAL_PIN:-}
  [[ "$windows_trial" =~ ^[a-f0-9]{64}$ &&
     ( "$expected" = "$windows_trial" || ( -z "$expected" && "${CONEST_LAB_GATE:-0}" = 0 ) ) ]] || return 1
  [[ "$WINDOWS" =~ ^([[:alnum:]_.-]+@)?[[:alnum:]][[:alnum:]_.-]*$ && "$WINDOWS" != -* ]] || return 1
  script_sha=81b24c219e5644ae1422ebf8cb99a487910d3d01198c5afa590644f7882b3971
  local actual
  actual=$(sha256sum <"$(dirname "$0")/windows_strict.ps1") || return 1
  [[ "${actual%% *}" = "$script_sha" ]] || return 1
  win "exit 0" </dev/null >/dev/null 2>&1
}

account_preflight() {
  case "${CONEST_LAB_WINDOWS_ROUTINE-0}:$EXISTING_ACCOUNTS_ONLY" in
    0:*) ;;
    1:1) [[ "${CONEST_LAB_GATE:-0}" = 1 &&
       "${CONEST_LAB_RUN_ID:-}" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+-[0-9]+$ ]] || return 1 ;;
    *) return 1 ;;
  esac
  case "${CONEST_LAB_ANDROID_SECONDARY-0}:$EXISTING_ACCOUNTS_ONLY" in
    0:0) return 0 ;;
    0:1) ;;
    1:1) [[ "${CONEST_LAB_GATE:-0}" = 1 &&
       "${CONEST_LAB_RUN_ID:-}" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+-[0-9]+$ ]] || return 1 ;;
    *) return 1 ;;
  esac
  unset MATRIX_PASSWORD
  local helper=${CONEST_LAB_ACCOUNT_HELPER:-}
  [[ "$helper" = /* && -f "$helper" && -x "$helper" && ! -L "$helper" &&
     "$PACKAGE" = dev.conest.conest.debug && "${FRESH:-0}" = 1 &&
     "${ANDROID_SERIAL:-}" =~ ^[[:alnum:]][[:alnum:]_.:-]*$ &&
     "${ANDROID:-1}" = 1 && -z "${ANDROID2:-}" && "$WIN_ON" = 1 &&
     ! -v ANDROID_CARRIERS && ! -v LINUX_CARRIERS && ! -v WINDOWS_CARRIERS ]] || return 1
  export ANDROID_SERIAL
  # Endpoints are public host:port pairs. Account data belongs only in
  # the helper's private fixture, never in the transport arguments.
  local endpoint
  for endpoint in "${RELAY:-}" "${RETICULUM:-}"; do
    [[ -z "$endpoint" || "$endpoint" =~ ^([[:alnum:].-]+|\[[0-9a-fA-F:]+\]):[0-9]{1,5}$ ]] || return 1
  done
  [[ -z "$CARRIERS" || "$CARRIERS" =~ ^(nostr|tor|email|bitchat|reticulum)(,(nostr|tor|email|bitchat|reticulum))*$ ]] || return 1
  if [ "$ONLY" = deltaChat ]; then
    [ "$CARRIERS" = email ] || return 1
  elif [[ -n "$ONLY" && ",$CARRIERS," = *,email,* ]]; then
    return 1
  fi
  if [ "$ONLY" = matrix ]; then
    MATRIX_URL=${MATRIX_URL:-http://localhost:${MATRIX_TUNNEL:-8008}}
  elif [ -n "$ONLY" ]; then
    MATRIX_URL=
  fi
  [ -n "$MATRIX_URL" ] || MATRIX_TUNNEL=
  export MATRIX_URL MATRIX_TUNNEL WINDOWS_DIR
  python3 "$(dirname "$0")/lab_endpoint.py" </dev/null >/dev/null 2>&1 || return 1
  windows_trial=$("$helper" preflight </dev/null 2>/dev/null) || return 1
  check_windows_pin || return 1
  # Strict cleanup requires a stable handle to the exact child process.
  python3 -c 'import os, signal; os.close(os.pidfd_open(os.getpid())); signal.pidfd_send_signal' \
    </dev/null >/dev/null 2>&1 || return 1
  strict_android_target && [[ "$(strict_android_process)" = inactive ]] &&
    strict_instrument_preflight
}

# The private helper stages one bounded, one-use account tuple directly
# in the selected app's private storage. No credentials in the generated
# Windows batch file, Android intents, command line or report directory.
stage_accounts() {
  [ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 ] || return 0
  local selection=
  if [[ ",$CARRIERS," = *,email,* ]]; then selection=email; fi
  if [ -n "$MATRIX_URL" ]; then selection=${selection:+email,}matrix; fi
  [ -n "$selection" ] || return 0
  if ! "$CONEST_LAB_ACCOUNT_HELPER" stage "$1" "$selection" </dev/null >/dev/null 2>&1; then
    echo 'Could not stage private lab accounts.' >&2
    return 1
  fi
}

# These paths also appear in cmd.exe strings and bounded shell probes.
# Restrict alternate bundle paths to ordinary absolute drive paths.
valid_windows_dir() {
  local pattern='^[A-Za-z]:\\([[:alnum:]_ .-]+\\)*[[:alnum:]_ .-]+$'
  [[ "$1" =~ $pattern && "$1\\" != *'.\'* && "$1\\" != *' \'* ]]
}

# Linux uptime is monotonic even if a lab host resynchronizes its wall clock.
strict_now() {
  IFS='. ' read -r strict_time _ </proc/uptime && [[ "$strict_time" =~ ^[0-9]+$ ]]
}

strict_budget() {
  local value
  for value in "$DEADLINE" "$IDLE" "$WAIT" "$LINGER" "${MAX_RUN:-1}"; do
    [[ "$value" =~ ^(0|[1-9][0-9]{0,4})$ ]] || return 1
  done
  # Match DebugRunRequest. Leave room for orderly exit within the Windows
  # task's two-hour limit. IDLE runs after the app cancels its own deadline.
  (( DEADLINE >= 60 && DEADLINE <= 21600 && IDLE <= 14400 &&
     WAIT <= 600 && LINGER <= 3600 && DEADLINE + IDLE + 120 <= 7200 )) || return 1
  # Allow up to ten minutes to bring up the other participants and two
  # minutes for shutdown and report collection. All waits share this cutoff.
  local maximum=$((DEADLINE + IDLE + 720))
  (( maximum <= 7200 )) || maximum=7200
  strict_seconds=${MAX_RUN:-$maximum}
  (( strict_seconds >= DEADLINE + IDLE && strict_seconds <= 7200 )) || return 1
  strict_now
}

if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
  IDLE=${IDLE:-0}
  if ! strict_budget; then
    echo 'Invalid strict lab deadline, task limit or wait intervals.' >&2
    exit 1
  fi
  if [ "${CONEST_LAB_GATE:-0}" = 1 ]; then
    [[ "${CONEST_LAB_RUN_ID:-}" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9]+-[0-9]+$ ]] || exit 1
    out=device-lab-reports/$CONEST_LAB_RUN_ID
  fi
fi

if [ "$WIN_ON" = 1 ] && ! valid_windows_dir "$WINDOWS_DIR"; then
  echo 'Expected an absolute local Windows bundle path.' >&2
  exit 1
fi
if ! account_preflight; then
  echo 'Existing account lab preflight failed. Check the private adapter and approved Debug targets.' >&2
  exit 1
fi
if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
  umask 077
  mkdir -p device-lab-reports
  mkdir "$out"
else
  mkdir -p "$out"
fi

# Per device: ANDROID_CARRIERS, LINUX_CARRIERS, WINDOWS_CARRIERS.
carrier_args() { # device name
  local args=() var carriers
  var=$(echo "${1#lab-}" | tr '[:lower:]' '[:upper:]')_CARRIERS
  carriers=${!var-$CARRIERS}
  [ -n "$RETICULUM" ] && args+=("--debug-reticulum=$RETICULUM")
  if [ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 ]; then
    # Older builds ignore both switches. They must never receive the
    # ordinary --debug-carriers=email which would start registration.
    args+=(--debug-existing-accounts-only)
    [ -n "$carriers" ] && args+=("--debug-existing-carriers=$carriers")
    [ -n "$MATRIX_URL" ] && args+=(--debug-existing-matrix)
  else
    [ -n "$carriers" ] && args+=("--debug-carriers=$carriers")
    if [[ ",$carriers," = *,email,* ]]; then
      [ -n "$CHATMAIL" ] && args+=("--debug-chatmail=$CHATMAIL")
      [ -s "$EMAIL_DIR/$1" ] && args+=("--debug-email=$(tr -d '\r\n' <"$EMAIL_DIR/$1")")
    fi
    if [[ -n "$MATRIX_URL" && ( -z "$ONLY" || "$ONLY" = matrix ) ]]; then
      args+=("--debug-matrix=$MATRIX_URL,$1,$MATRIX_PASSWORD")
    fi
  fi
  [ -n "$ONLY" ] && args+=("--debug-only-transport=$ONLY")
  # Explicit, default-off route evidence for all three launch paths.
  [ "${NOSTR_ROUTE_DIAGNOSTICS:-0}" = 1 ] && args+=(--debug-nostr-route-diagnostics)
  echo "${args[*]:-}"
}

# ANDROID2=SERIAL: a second phone (adb serial) joins as lab-android2: every
# device then has three contacts, and phone-to-phone routes (the Bluetooth
# mesh over real radios) get tested too.
ANDROID2=${ANDROID2:-}
contacts_each=2
[ -n "$ANDROID2" ] && contacts_each=3
[ "$WIN_ON" = 0 ] && contacts_each=$((contacts_each - 1))

# Cleanup steps run in their own errexit shell: a failing command inside a
# function cannot be hidden by that function's later successful command.
# Only fixed stage names and statuses are logged; never command arguments.
cleanup_step() {
  local stage=$1 status
  shift
  (set -e; "$@") >/dev/null 2>&1
  status=$?
  if [ "$status" -ne 0 ]; then
    printf 'LAB_CLEANUP_FAILURE stage=%s status=%s\n' "$stage" "$status" >&2
    [ "$cleanup_status" -ne 0 ] || cleanup_status=$status
  fi
  return 0
}

# Some Android shells can read a setting but cannot write it. Restore only
# changed values; read/write failures still make cleanup fail visibly.
restore_android_setting() {
  local namespace=$1 setting=$2 saved=$3 current
  shift 3
  current=$("$@" shell settings get "$namespace" "$setting") || return $?
  current=${current//$'\r'/}
  [ "$current" != "$saved" ] || return 0
  "$@" shell settings put "$namespace" "$setting" "$saved"
}

# The private adapter leases one phone. Never replace a service already
# using a requested port, or claim a port before adb confirms acquisition.
acquire_strict_tunnels() {
  local requested="$MATRIX_TUNNEL $TUNNELS" port
  local -a ports
  [[ "$requested" =~ ^[0-9[:blank:]]+$ ]] || return 1
  read -ra ports <<<"$requested"
  for port in "${ports[@]}"; do
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ && "$port" -le 65535 ]] || return 1
    [[ " $tunnel_ports " == *" $port "* ]] && continue
    if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
      strict_android_bound fresh || return 1
    fi
    strict_adb reverse --no-rebind "tcp:$port" "tcp:$port" >/dev/null || return $?
    tunnel_ports="${tunnel_ports:+$tunnel_ports }$port"
  done
}

release_strict_tunnel() {
  local address="tcp:$1" records device remote local_address extra found=0
  if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
    strict_android_bound tunnel || return 1
  fi
  records=$(strict_adb reverse --list) || return $?
  while read -r device remote local_address extra; do
    [ -n "$device" ] || continue
    [[ -n "$remote" && -n "$local_address" && -z "$extra" ]] || return 1
    [ "$remote" = "$address" ] || continue
    [[ "$local_address" = "$address" && "$found" = 0 ]] || return 1
    found=1
  done <<<"${records//$'\r'/}"
  [ "$found" = 1 ] || return 0
  if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
    strict_android_bound tunnel || return 1
  fi
  strict_adb reverse --remove "$address"
}

release_strict_android() {
  local current
  strict_android_target || return 1
  current=$(strict_android_process) || return 1
  [ "$current" != inactive ] || return 0
  [ "$current" = "$android_pid" ] || return 1
  strict_adb shell am force-stop --user "${android_user:-0}" "$PACKAGE" || return 1
  if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
    strict_android_target || return 1
  fi
  [[ "$(strict_android_process)" = inactive ]]
}

# Pin the child before inspecting it, then signal only through this handle.
# A stale numeric PID must never target another app after a timeout.
stop_strict_child() {
  python3 - "$1" "$$" "$2" <<'PY'
import os, select, signal, sys
pid, owner, executable = sys.argv[1:]
try:
    fd = os.pidfd_open(int(pid))
    with open(f"/proc/{pid}/status") as status:
        parent = next(line.split()[1] for line in status if line.startswith("PPid:"))
    if parent != owner or not os.path.samefile(f"/proc/{pid}/exe", executable):
        sys.exit(1)
    for action, seconds in [(signal.SIGTERM, 10), (signal.SIGKILL, 2)]:
        signal.pidfd_send_signal(fd, action)
        if select.select([fd], [], [], seconds)[0]:
            break
    else:
        sys.exit(1)
except ProcessLookupError:
    pass
except FileNotFoundError:
    if not select.select([fd], [], [], 0)[0]:
        sys.exit(1)
PY
}

strict_task_command() {
  local digest
  for digest in "$windows_trial" "$launch_sha" "$script_sha"; do
    [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  done
  [[ "$windows_task" =~ ^ConestLab-[0-9]+-[0-9]+-[0-9]+$ &&
     ( -z "$1" || "$1" = -Cleanup || "$1" = -Preflight ) ]] || return 1
  # Verify the trusted script and the exact launch bytes before invocation.
  # OpenRead keeps both files pinned without write or delete sharing.
  win "powershell -NoProfile -NonInteractive -Command \"\
\$ErrorActionPreference='Stop'; try { \
\$d=Join-Path \$env:USERPROFILE 'conest-lab\\$windows_task'; \
\$p=Join-Path \$d 'lab-task.ps1'; \
\$s=[IO.File]::OpenRead(\$p); \$a=[IO.File]::OpenRead((Join-Path \$d 'launch.args')); \
if ((Get-FileHash -InputStream \$s -Algorithm SHA256).Hash -ne '$script_sha' -or \
(Get-FileHash -InputStream \$a -Algorithm SHA256).Hash -ne '$launch_sha') { exit 1 }; \
& \$p -TrialDigest '$windows_trial' -LaunchDigest '$launch_sha' -ScriptDigest '$script_sha' $1; \
if (-not \$?) { exit 1 }; exit 0 } catch { exit 1 }\"" </dev/null >/dev/null 2>&1
}

release_strict_windows() {
  local dir="%USERPROFILE%\\conest-lab\\$windows_task" file
  # A failed connection may still have registered the task. Keep the
  # exact recovery inputs if Task Scheduler cannot confirm its removal.
  if [ "$windows_task_started" = 1 ]; then
    strict_task_command -Cleanup || return $?
  fi
  for file in launch.args lab-task.ps1; do
    win "if exist \"$dir\\$file\" del \"$dir\\$file\"" || return $?
  done
  win "if exist \"$dir\" rmdir \"$dir\""
}

cleanup_lab() {
  local workload_status=$?
  local cleanup_status=0 port
  trap - EXIT
  # Capture each isolated step's status without stopping the remaining ones.
  set +e
  if [[ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 && -n "${linux_pid:-}" ]]; then
    cleanup_step linux_app stop_strict_child "$linux_pid" "$LINUX_BUNDLE/conest"
  fi
  if [[ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 && -n "${android_pid:-}" ]]; then
    cleanup_step android_app release_strict_android
  fi
  if [[ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 && -n "${windows_task:-}" ]]; then
    cleanup_step windows_task release_strict_windows
  fi
  if [ -n "${tunnel_pid:-}" ]; then
    if [ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 ]; then
      cleanup_step tunnel_stop stop_strict_child "$tunnel_pid" "$(type -P sshpass)"
    else
      cleanup_step tunnel_stop kill "$tunnel_pid"
    fi
  fi
  for port in ${tunnel_ports:-}; do
    if [ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 ]; then
      cleanup_step android_reverse release_strict_tunnel "$port"
    else
      cleanup_step android_reverse adb reverse --remove "tcp:$port"
      if [ -n "${ANDROID2:-}" ]; then
        cleanup_step android2_reverse adb -s "$ANDROID2" reverse --remove "tcp:$port"
      fi
    fi
  done
  if [ -n "$screen_timeout" ]; then
    cleanup_step android_screen_timeout restore_android_setting system screen_off_timeout "$screen_timeout" adb
  fi
  if [ -n "$screen_timeout2" ]; then
    cleanup_step android2_screen_timeout restore_android_setting system screen_off_timeout "$screen_timeout2" adb -s "$ANDROID2"
  fi
  if [ -n "$stay_on" ]; then
    cleanup_step android_stay_on restore_android_setting global stay_on_while_plugged_in "$stay_on" adb
  fi
  if [ -n "${ANDROID2:-}" ]; then
    if [ -n "$stay_on2" ]; then
      cleanup_step android2_stay_on restore_android_setting global stay_on_while_plugged_in "$stay_on2" adb -s "$ANDROID2"
    fi
    if [ "$bluetooth2" = 0 ]; then
      cleanup_step android2_bluetooth adb -s "$ANDROID2" shell svc bluetooth disable
    fi
  fi
  if [ "${energy_armed:-1}" = 1 ] && [ "${ENERGY:-0}" = 1 ] && [ -f "$out/.energy-on" ]; then
    cleanup_step energy_stop "$(dirname "$0")/energy.sh" stop "$out"
  fi
  if [ "${instrument_armed:-0}" = 1 ]; then
    cleanup_step instrumentation "$instrument_helper" cleanup "$out" </dev/null
  fi
  if [ "${cleanup_accounts:-0}" = 1 ]; then
    cleanup_accounts=0
    cleanup_step private_accounts "$CONEST_LAB_ACCOUNT_HELPER" cleanup </dev/null
  fi
  # A workload failure wins; cleanup failures still make a clean workload red.
  [ "$workload_status" -eq 0 ] || exit "$workload_status"
  exit "$cleanup_status"
}

arm_lab_cleanup() {
  trap cleanup_lab EXIT
}

prepare_strict_profiles() {
  if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" != 1 ]; then
    "$CONEST_LAB_ACCOUNT_HELPER" prepare </dev/null >/dev/null 2>&1
    return $?
  fi
  local receipt
  # Only the leased owner's successful prepare may select a secondary user.
  # A single bounded receipt also pins the independent creation serial and name.
  receipt=$("$CONEST_LAB_ACCOUNT_HELPER" prepare </dev/null 2>/dev/null |
    python3 -c '
import re, sys
line = sys.stdin.buffer.read(96)
if not re.fullmatch(rb"[1-9][0-9]{0,4}:[1-9][0-9]{5,9}:[1-9][0-9]{0,9}:ConestTrial[0-9a-f]{24}\n", line):
    sys.exit(1)
sys.stdout.buffer.write(line)
') || return 1
  android_owner_uid=$android_uid
  IFS=: read -r android_user android_uid android_generation android_name <<<"$receipt" || return 1
  # Android allocates a 100000-UID range per user. The original verified
  # application ID is five decimal digits and must match both installations.
  [[ "$android_owner_uid" =~ ^1[0-9]{4}$ && "$android_uid" = "$android_user$android_owner_uid" &&
     "$android_uid" -le 2147483647 && "$android_generation" -le 2147483647 ]] || return 1
  strict_android_bound fresh || return 1
  export CONEST_LAB_ANDROID_SECONDARY PACKAGE android_user android_uid android_owner_uid \
    android_generation android_name android_pid android_owner_pin
}

# A protected run needs fresh synthetic profiles on all three devices.
# Only the adapter holding the verified backup and exclusive lease can
# prepare these profiles. Never fall through to the legacy reset path.
if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
  # The adapter's cleanup is idempotent even if prepare failed halfway,
  # or no carrier needed account staging. Never use inherited cleanup state.
  stay_on="" stay_on2="" bluetooth2="" screen_timeout="" screen_timeout2=""
  tunnel_pid="" tunnel_ports="" windows_task="" windows_task_started=0 energy_armed=0
  linux_pid="" android_pid="" instrument_armed=0
  arm_lab_cleanup
  cleanup_accounts=1
  if ! prepare_strict_profiles; then
    echo 'Could not prepare reversible lab profiles.' >&2
    exit 1
  fi
elif [ "${FRESH:-0}" = 1 ]; then
  # pm clear needs a permission some phones (Xiaomi) withhold from adb;
  # the debug app's own data can be removed with run-as instead.
  if [ "${ANDROID:-1}" = 1 ]; then
    adb shell am force-stop "$PACKAGE"
    adb shell "su -c 'pm clear $PACKAGE'" >/dev/null 2>&1 ||
      adb shell "run-as $PACKAGE sh -c 'for f in * .[!.]*; do [ \"\$f\" = lib ] || rm -rf \"\$f\"; done'" 2>/dev/null || true
  fi
  if [ -n "$ANDROID2" ]; then
    adb -s "$ANDROID2" shell am force-stop "$PACKAGE"
    adb -s "$ANDROID2" shell "su -c 'pm clear $PACKAGE'" >/dev/null 2>&1 ||
      adb -s "$ANDROID2" shell "run-as $PACKAGE sh -c 'for f in * .[!.]*; do [ \"\$f\" = lib ] || rm -rf \"\$f\"; done'" 2>/dev/null || true
  fi
  rm -rf "$LINUX_BUNDLE/conest_data"
  win "if exist \"$WINDOWS_DIR\\conest_data\" rmdir /S /Q \"$WINDOWS_DIR\\conest_data\"" || true
fi

# Android blocks a backgrounded app's network (netpolicy APP_BACKGROUND):
# once another app came to the front the lab app failed every send. The
# screen stays on for the run (on battery too), and the phone's own
# setting is put back; using the phone mid-run still backgrounds the app.
stay_on=""
if [[ "$EXISTING_ACCOUNTS_ONLY" = 0 && "${ANDROID:-1}" = 1 ]]; then
  stay_on=$(adb shell settings get global stay_on_while_plugged_in 2>/dev/null | tr -d '\r')
  adb shell svc power stayon true >/dev/null 2>&1 || true
  adb shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
  adb shell wm dismiss-keyguard >/dev/null 2>&1 || true
fi
stay_on2="" bluetooth2=""
if [ -n "$ANDROID2" ]; then
  stay_on2=$(adb -s "$ANDROID2" shell settings get global stay_on_while_plugged_in 2>/dev/null | tr -d '\r')
  bluetooth2=$(adb -s "$ANDROID2" shell settings get global bluetooth_on 2>/dev/null | tr -d '\r')
  adb -s "$ANDROID2" shell svc power stayon true >/dev/null 2>&1 || true
  adb -s "$ANDROID2" shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
  adb -s "$ANDROID2" shell wm dismiss-keyguard >/dev/null 2>&1 || true
  [ "$bluetooth2" = 0 ] && adb -s "$ANDROID2" shell svc bluetooth enable >/dev/null 2>&1
fi
# SCREEN=off: once a phone's app is up and behind the home screen, the
# screen may turn off (after 15 s) and the phone doze, as in a pocket: what
# still arrives is the background service's doing. Each phone's own
# timeout is put back at the end.
SCREEN=${SCREEN:-on}
screen_timeout="" screen_timeout2=""
if [[ "$EXISTING_ACCOUNTS_ONLY" = 0 && "$SCREEN" = off ]]; then
  BACKGROUND=home
  [ "${ANDROID:-1}" = 1 ] && screen_timeout=$(adb shell settings get system screen_off_timeout 2>/dev/null | tr -d '\r')
  [ -n "$ANDROID2" ] && screen_timeout2=$(adb -s "$ANDROID2" shell settings get system screen_off_timeout 2>/dev/null | tr -d '\r')
fi
[ "$EXISTING_ACCOUNTS_ONLY" = 1 ] || arm_lab_cleanup

tunnel_pid=""
if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
  acquire_strict_tunnels
else
  tunnel_ports=$(echo $MATRIX_TUNNEL $TUNNELS)
fi
if [ -n "$tunnel_ports" ]; then
  forwards=()
  for port in $tunnel_ports; do
    if [ "$EXISTING_ACCOUNTS_ONLY" = 0 ]; then
      [ "${ANDROID:-1}" = 1 ] && adb reverse "tcp:$port" "tcp:$port" >/dev/null
      [ -n "$ANDROID2" ] && adb -s "$ANDROID2" reverse "tcp:$port" "tcp:$port" >/dev/null
    fi
    forwards+=(-R "$port:localhost:$port")
  done
  if [ "$WIN_ON" = 1 ]; then
    if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
      strict_ssh_options
    else
      ssh_options=(-o StrictHostKeyChecking=accept-new)
    fi
    sshpass -e ssh "${ssh_options[@]}" -o ExitOnForwardFailure=yes \
      -N "${forwards[@]}" "$WINDOWS" 2>/dev/null &
    tunnel_pid=$!
  fi
  # The existing EXIT handler also owns these tunnels.
fi

wait_for() { # description, command that succeeds when ready, tries
  if [ "${EXISTING_ACCOUNTS_ONLY:-0}" = 1 ]; then
    local cutoff=$strict_until remaining
    strict_now || return 1
    if [[ "$1" == *' invite' ]] && (( strict_time + 600 < cutoff )); then
      cutoff=$((strict_time + 600))
    fi
    while (( strict_time < cutoff )); do
      remaining=$((cutoff - strict_time))
      if timeout -k 2 "$((remaining < 30 ? remaining : 30))" bash -c "$2" >/dev/null 2>&1; then
        strict_now && (( strict_time < cutoff )) && return 0
        break
      elif [[ $? = 125 && "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]]; then
        return 1
      fi
      strict_now || return 1
      remaining=$((cutoff - strict_time))
      (( remaining > 0 )) || break
      sleep "$((remaining < 2 ? remaining : 2))"
      strict_now || return 1
    done
    echo "Timed out waiting for $1" >&2
    return 1
  fi
  for _ in $(seq 1 "${3:-120}"); do
    # Each probe has a hard limit: a hung adb or ssh call once held a run
    # for 11 hours.
    if timeout 30 bash -c "$2" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  echo "Timed out waiting for $1" >&2
  return 1
}

# --- Devices ------------------------------------------------------------------
# Each device takes the invites it is given (and so sends those contact
# requests) and approves the requests it gets. ORDER=reverse turns who
# asks whom around, so both directions of adding a contact get tested:
#   normal:  Android; Linux takes Android's; Windows takes both, makes the group
#   reverse: Windows; Linux takes Windows'; Android takes both, makes the group
ANDROID=${ANDROID:-1}
ORDER=${ORDER:-normal}
# IDLE=SECONDS: after the tests every device stays online, idle, this long
# (with ENERGY=1: what an idle hour costs). ENERGY=1: battery, CPU and data
# per device for the whole run (tool/device_lab/energy.sh).
IDLE=${IDLE:-0}
ENERGY=${ENERGY:-0}
# BACKGROUND=home: the Android app is sent behind the home screen as soon
# as it is up, and stays there for the whole run.
BACKGROUND=${BACKGROUND:-}
android_report=files/conest-debug-report.json
linux_report="$PWD/$out/linux.json"
win_report="$WINDOWS_DIR\\lab-report.json"
# Invites hold | and other characters cmd reads: each is quoted, and
# their % (percent-encoded carrier addresses) doubled, or a batch file
# expands %…% as variables and the invite's signature no longer matches.
cmd_escape() { printf '%s' "${1//%/%%}"; }
adb_root() { adb shell "su -c '$1'" >/dev/null 2>&1 || adb shell "$1" >/dev/null 2>&1; }
linux_pid=""

start_android() { # group title or "", invites…
  start_phone "" lab-android "$@"
  invite_android=$phone_invite
}

start_android2() { # group title or "", invites…
  start_phone "$ANDROID2" lab-android2 "$@"
  invite_android2=$phone_invite
}

start_phone() { # serial ("" = adb's default), name, group title or "", invites…
  local serial=$1 name=$2 group=$3; shift 3
  local adb=(adb)
  [ -n "$serial" ] && adb=(adb -s "$serial")
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
    [[ -z "$serial" || "$serial" = "$ANDROID_SERIAL" ]] || return 1
    adb=(strict_adb)
    local -a scope=()
    if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
      strict_android_bound fresh || return 1
      scope=(--user "$android_user")
    else
      strict_android_target || return 1
      [[ "$(strict_android_process)" = inactive ]] || return 1
    fi
    # The adapter must have prepared a fresh profile. Never erase stale
    # evidence or attempt to change the package's permission state here.
    strict_adb shell run-as "$PACKAGE" "${scope[@]}" sh -c \
      "'for f in $android_report $android_report.invite $android_report.email; do [ ! -e \"\$f\" ] && [ ! -L \"\$f\" ] || exit 1; done'" || return 1
  else
    "${adb[@]}" shell am force-stop "$PACKAGE"
    # The Bluetooth mesh asks for these and nobody is there to tap Allow;
    # some phones (Xiaomi) refuse pm grant from adb, but not as root. One the
    # app does not ask for (or the phone does not have) is refused: that must
    # not end the run (set -e ended it silently on the second phone).
    for permission in BLUETOOTH_SCAN BLUETOOTH_CONNECT BLUETOOTH_ADVERTISE \
      ACCESS_FINE_LOCATION ACCESS_COARSE_LOCATION POST_NOTIFICATIONS NEARBY_WIFI_DEVICES \
      RECORD_AUDIO; do
      ANDROID_SERIAL=${serial:-${ANDROID_SERIAL:-}} adb_root "pm grant $PACKAGE android.permission.$permission" || true
    done
    "${adb[@]}" shell run-as "$PACKAGE" rm -f "$android_report" "$android_report.invite" || true
  fi
  local args="--debug-run=$RUN --debug-name=$name --debug-power=$POWER --debug-approve --debug-no-reserve --debug-linger=$LINGER --debug-deadline=$DEADLINE --debug-idle=$IDLE --debug-serve=600 --debug-expect-contacts=$contacts_each --debug-wait=$WAIT ${relay_arg[*]:-} $(carrier_args "$name")"
  if [ -n "$group" ]; then args="$args --debug-group=$group"; else args="$args --debug-expect-group=lab-all"; fi
  for invite in "$@"; do args="$args --debug-accept-invite=$invite"; done
  stage_accounts "$name" || return 1
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
    local launch component="$PACKAGE/dev.conest.conest.MainActivity"
    [[ "$args" != *"'"* && "$args" != *[[:cntrl:]]* ]] || return 1
    if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
      strict_android_bound fresh || return 1
    else
      [[ "$(strict_android_process)" = inactive ]] || return 1
    fi
    launch=$(strict_adb shell am start -W --user "${android_user:-0}" -n "$component" \
      --es conestDebugArgs "'$args'") || return 1
    launch=$'\n'${launch//$'\r'/}$'\n'
    [[ "$launch" = *$'\nStatus: ok\n'* && "$launch" = *$'\n'"Activity: $component"$'\n'* &&
       "$launch" != *Warning:* ]] || return 1
    if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
      strict_android_target || return 1
    fi
    android_pid=$(strict_android_process) || return 1
    [[ "$android_pid" != inactive ]] || return 1
  else
    "${adb[@]}" shell am start -n "$PACKAGE/dev.conest.conest.MainActivity" \
      --es conestDebugArgs "'$args'" >/dev/null
  fi
  if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
    wait_for "the $name invite" "strict_android_file invite shell test -s $android_report.invite" 300 || return 1
    phone_invite=$(strict_android_file invite exec-out cat "$android_report.invite") || return 1
  else
    wait_for "the $name invite" "${adb[*]} shell run-as $PACKAGE test -s $android_report.invite" 300
    phone_invite=$("${adb[@]}" exec-out run-as "$PACKAGE" cat "$android_report.invite")
  fi
  echo "$name is up."
  # BACKGROUND=home: the run goes on with the lab app behind the home
  # screen (the screen stays on); does a backgrounded app keep its network?
  if [ "$BACKGROUND" = home ]; then
    if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
      "$instrument_helper" background "$out" </dev/null >/dev/null 2>&1
      return $?
    fi
    # The home screen by intent: some phones (Xiaomi) refuse injected keys.
    "${adb[@]}" shell am start -a android.intent.action.MAIN \
      -c android.intent.category.HOME >/dev/null
    echo "$name app sent to the background."
    if [ "$SCREEN" = off ]; then
      "${adb[@]}" shell svc power stayon false >/dev/null 2>&1 || true
      "${adb[@]}" shell settings put system screen_off_timeout 15000 >/dev/null 2>&1 || true
      echo "$name screen may turn off now."
    fi
  fi
}

start_linux() { # group title or "", invites…
  local group=$1; shift
  local args=() log="$out/linux.log" probe
  # Only structured, redacted reports are evidence in a protected run.
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then log=/dev/null; fi
  if [ -n "$group" ]; then args+=("--debug-group=$group"); else args+=("--debug-expect-group=lab-all"); fi
  for invite in "$@"; do args+=("--debug-accept-invite=$invite"); done
  stage_accounts lab-linux || return 1
  env -u SSHPASS -u MATRIX_PASSWORD "$LINUX_BUNDLE/conest" --debug-run="$RUN" --debug-name=lab-linux \
    "${args[@]}" --debug-power="$POWER" --debug-approve --debug-no-reserve --debug-linger="$LINGER" --debug-idle="$IDLE" --debug-serve=540 --debug-expect-contacts="$contacts_each" \
    --debug-wait="$WAIT" --debug-deadline="$DEADLINE" "${relay_arg[@]}" $(carrier_args lab-linux) --debug-report="$linux_report" \
    --debug-exit >"$log" 2>&1 &
  linux_pid=$!
  printf -v probe 'test -s %q' "$linux_report.invite"
  wait_for "the Linux invite" "$probe" 300
  invite_linux=$(cat "$linux_report.invite")
  echo "Linux is up."
}

start_legacy_windows() {
  cat >"$out/start-windows.cmd" <<EOF
@echo off
"$WINDOWS_DIR\\conest.exe" $1
EOF
  sshpass -e scp -q "$out/start-windows.cmd" "$WINDOWS:conest-lab/start-lab.cmd"
  # LAN tests need inbound connections to the lab exe (only it, and only
  # for the run).
  win "netsh advfirewall firewall add rule name=ConestLab dir=in action=allow program=\"$WINDOWS_DIR\\conest.exe\" enable=yes" >/dev/null ||
    echo "Could not add the Windows firewall rule (LAN may be one-way)."
  # A task, so it runs on the user's desktop; allowed on battery (a laptop
  # on battery otherwise leaves it queued), and long enough for a serve run.
  cat >"$out/lab-task.ps1" <<'PS1'
$a = New-ScheduledTaskAction -Execute "$env:USERPROFILE\conest-lab\start-lab.cmd"
$s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 12)
$p = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive
Register-ScheduledTask -TaskName ConestLab -Action $a -Settings $s -Principal $p -Force | Out-Null
Start-ScheduledTask -TaskName ConestLab
PS1
  sshpass -e scp -q "$out/lab-task.ps1" "$WINDOWS:conest-lab/lab-task.ps1"
  stage_accounts lab-windows || return 1
  win "powershell -NoProfile -ExecutionPolicy Bypass -File %USERPROFILE%\\conest-lab\\lab-task.ps1" >/dev/null
}

# No firewall changes or global tasks in an existing-account trial. The
# task runs the app directly, so stopping it requires no process search.
start_strict_windows() {
  local actual
  printf '%s\n' "$WINDOWS_DIR\\conest.exe" "$1" >"$out/launch.args" || return $?
  cp "$(dirname "$0")/windows_strict.ps1" "$out/lab-task.ps1" || return 1
  actual=$(sha256sum <"$out/lab-task.ps1") || return 1
  [[ "${actual%% *}" = "$script_sha" ]] || return 1
  actual=$(sha256sum <"$out/launch.args") || return 1
  launch_sha=${actual%% *}
  strict_remote scp -q "$out/launch.args" "$out/lab-task.ps1" "$WINDOWS:conest-lab/$windows_task/" || return $?
  strict_task_command -Preflight || return $?
  stage_accounts lab-windows || return 1
  windows_task_started=1
  strict_task_command ""
}

start_windows() { # group title or "", invites…
  local group=$1 extra="" invite launch id
  shift
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
    id="ConestLab-$BASHPID-$RANDOM-$RANDOM"
    win "mkdir \"%USERPROFILE%\\conest-lab\\$id\"" || return 1
    windows_task=$id
    win_report="$WINDOWS_DIR\\$id.json"
    win "if exist \"$win_report\" exit 1" || return 1
    win "if exist \"$win_report.invite\" exit 1" || return 1
  else
    win "if exist \"$win_report\" del \"$win_report\"" || true
    win "if exist \"$win_report.invite\" del \"$win_report.invite\"" || true
  fi
  if [ -n "$group" ]; then extra="--debug-group=$group"; else extra="--debug-expect-group=lab-all"; fi
  for invite in "$@"; do
    if [ "$EXISTING_ACCOUNTS_ONLY" = 0 ]; then invite=$(cmd_escape "$invite"); fi
    extra="$extra \"--debug-accept-invite=$invite\""
  done
  launch="--debug-run=$RUN --debug-name=lab-windows --debug-power=$POWER $extra --debug-approve --debug-no-reserve --debug-linger=$LINGER --debug-deadline=$DEADLINE --debug-idle=$IDLE --debug-serve=540 --debug-expect-contacts=$contacts_each --debug-wait=$WAIT ${relay_arg[*]:-} $(carrier_args lab-windows) --debug-report=\"$win_report\" --debug-exit"
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
    start_strict_windows "$launch" || return $?
  else
    start_legacy_windows "$launch"
  fi
  wait_for "the Windows invite" "win \"if exist \\\"$win_report.invite\\\" (exit 0) else (exit 1)\"" 300 || return 1
  invite_windows=$(win "type \"$win_report.invite\"" | tr -d '\r\n') || return 1
  if [[ "${CONEST_LAB_WINDOWS_ROUTINE:-0}" = 1 ]]; then
    # Match the live task, candidate listeners and this run's invite before pairing.
    [[ "$EXISTING_ACCOUNTS_ONLY" = 1 && -n "$invite_windows" && ${#invite_windows} -le 16384 ]] || return 1
    "$CONEST_LAB_ACCOUNT_HELPER" verify-windows lab-windows </dev/null >/dev/null 2>&1 || return 1
  fi
  echo "Windows started."
}

if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
  strict_now
  strict_until=$((strict_time + strict_seconds))
fi
if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
  if [ -n "$instrument_helper" ]; then
    instrument_armed=1
    "$instrument_helper" start "$out" </dev/null >/dev/null 2>&1
  fi
else
  energy_armed=1
  [ "$ENERGY" = 1 ] && "$(dirname "$0")/energy.sh" start "$out"
fi
if [ "$ORDER" = reverse ] && [ "$WIN_ON" = 0 ]; then
  start_linux ""
  invites=("$invite_linux")
  if [ -n "$ANDROID2" ]; then
    start_android2 "" "${invites[@]}"
    start_android lab-all "${invites[@]}" "$invite_android2"
  else
    start_android lab-all "${invites[@]}"
  fi
elif [ "$ORDER" = reverse ]; then
  start_windows ""
  start_linux "" "$invite_windows"
  invites=("$invite_windows" "$invite_linux")
  if [ -n "$ANDROID2" ]; then
    if [ "$ANDROID" = 1 ]; then
      start_android2 "" "${invites[@]}"
      start_android lab-all "${invites[@]}" "$invite_android2"
    else
      start_android2 lab-all "${invites[@]}"
    fi
  elif [ "$ANDROID" = 1 ]; then
    start_android lab-all "${invites[@]}"
  fi
else
  invites=()
  if [ "$ANDROID" = 1 ]; then
    start_android ""
    invites=("$invite_android")
  fi
  if [ -n "$ANDROID2" ]; then
    start_android2 "" "${invites[@]}"
    invites+=("$invite_android2")
  fi
  if [ "$WIN_ON" = 1 ]; then
    start_linux "" "${invites[@]}"
    start_windows lab-all "${invites[@]}" "$invite_linux"
  else
    start_linux lab-all "${invites[@]}"
  fi
fi

# --- Reports ------------------------------------------------------------------------
# A run that never finishes (a device waiting for contacts that cannot
# reach it, as Tor on a censored network did all night on 2026-10-29) is
# stopped after its linger and idle time plus 40 minutes (MAX_RUN), so the
# others' reports and the series still go on.
if [ -n "$linux_pid" ]; then
  max_run=${MAX_RUN:-$((LINGER + IDLE + 2400))}
  waited=0
  while kill -0 "$linux_pid" 2>/dev/null; do
    if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
      strict_now
      remaining=$((strict_until - strict_time))
      (( remaining > 0 )) || break
      sleep "$((remaining < 5 ? remaining : 5))"
    else
      [ "$waited" -lt "$max_run" ] || break
      sleep 5
      waited=$((waited + 5))
    fi
  done
  if kill -0 "$linux_pid" 2>/dev/null; then
    if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
      echo 'Linux trial timed out.' >&2
      exit 1
    fi
    echo "Linux run still going after ${max_run} s: stopped."
    kill "$linux_pid" 2>/dev/null || true
    sleep 10
    kill -9 "$linux_pid" 2>/dev/null || true
  fi
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
    wait "$linux_pid" || { linux_pid=""; echo 'Linux trial failed.' >&2; exit 1; }
    linux_pid=""
  else
    wait "$linux_pid" || echo "Linux run ended with an error (see linux.log)."
  fi
fi
strict_probe() {
  local remaining
  strict_now || return 1
  remaining=$((strict_until - strict_time))
  (( remaining > 0 )) || return 1
  timeout -k 2 "$((remaining < 30 ? remaining : 30))" bash -c '"$@"' probe "$@"
}

# Round-robin so one missing report does not prevent collecting the other.
# Probe and read share the same deadline, including after a long Linux wait.
strict_collect() {
  local windows=0 android=0 remaining failed=0
  local -a android_test=(strict_adb shell run-as "$PACKAGE") android_read=(strict_adb exec-out run-as "$PACKAGE")
  if [ "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]; then
    android_test=(strict_android_file report shell)
    android_read=(strict_android_file report exec-out)
  fi
  while (( !windows || !android )); do
    if (( !windows )) && strict_probe win "if exist \"$win_report\" (exit 0) else (exit 1)" >/dev/null; then
      strict_probe win "type \"$win_report\"" | head -c 33554433 >"$out/windows.json" || failed=1
      windows=1
    fi
    if (( !android )); then
      if strict_probe "${android_test[@]}" test -s "$android_report" >/dev/null; then
        strict_probe "${android_read[@]}" cat "$android_report" | head -c 33554433 >"$out/android.json" || failed=1
        android=1
      elif [[ $? = 125 && "${CONEST_LAB_ANDROID_SECONDARY:-0}" = 1 ]]; then
        return 1
      fi
    fi
    strict_now
    remaining=$((strict_until - strict_time))
    if (( remaining <= 0 )); then
      echo 'Strict trial timed out while collecting reports.' >&2
      return 1
    fi
    (( windows && android )) || sleep "$((remaining < 2 ? remaining : 2))"
  done
  if (( failed )); then
    echo 'Strict trial report read failed.' >&2
    return 1
  fi
}

# The app may exit zero after a caught startup error. Validate the actual
# reports before returning success. Budget comparisons remain in gate.py.
strict_reports() {
  python3 -I -B - "$(dirname "$0")" "$out" "${ONLY:-all}-$ORDER-$RUN" "$DEADLINE" "$IDLE" <<'PY'
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, sys.argv[1])
import nightly_evidence as evidence

folder, label, deadline, idle = sys.argv[2:]
gate = evidence.gate
try:
    devices = gate.DEVICES
    reports = {d: evidence._load(Path(folder) / (d + ".json")) for d in devices}
    build = gate._validate_reports(label, reports, os.environ.get("CONEST_GATE_BUILD"))
    evidence._require(re.fullmatch(r"debug-[1-9][0-9]{0,13}-([a-f0-9]{40})@\1", build))
    _, order, kind = label.split("-")
    evidence._require(order in ("normal", "reverse"))
    for index, name in enumerate(devices if order == "normal" else devices[::-1]):
        report = reports[name]
        evidence._participant(name, report, index, None, int(deadline))
        evidence._require(report.get("idle", {}).get("seconds", 0) == int(idle))
        evidence._require(all(isinstance(report[k], list) for k in ("calls", "timings", "chats")))
        evidence._require(isinstance(report.get("performance"), dict))
    if kind == "calls":
        evidence._require(not gate.call_evidence.problems(reports))
except evidence.DATA_ERRORS:
    sys.exit("Missing, invalid or incomplete strict trial reports.")
PY
}

if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
  strict_collect
  strict_reports
elif [ "$WIN_ON" = 1 ] && wait_for "the Windows report" "win \"if exist \\\"$win_report\\\" (exit 0) else (exit 1)\"" 300; then
  win "type \"$win_report\"" >"$out/windows.json"
fi
if [[ "$EXISTING_ACCOUNTS_ONLY" = 0 && "$ANDROID" = 1 ]]; then
  if wait_for "the Android report" "adb shell run-as $PACKAGE test -s $android_report" 300; then
    adb exec-out run-as "$PACKAGE" cat "$android_report" >"$out/android.json"
  fi
  adb shell am force-stop "$PACKAGE" >/dev/null 2>&1 || true
fi
if [ -n "$ANDROID2" ]; then
  if wait_for "the Android 2 report" "adb -s $ANDROID2 shell run-as $PACKAGE test -s $android_report" 300; then
    adb -s "$ANDROID2" exec-out run-as "$PACKAGE" cat "$android_report" >"$out/android2.json"
  fi
  adb -s "$ANDROID2" shell am force-stop "$PACKAGE" >/dev/null 2>&1 || true
fi
# Mail accounts signed up this run, kept for the next (and not left next
# to the reports).
keep_email() { # device name, file with the account (removed)
  [ -s "$2" ] && cp "$2" "$EMAIL_DIR/$1"
  rm -f "$2"
}
if [ "$EXISTING_ACCOUNTS_ONLY" = 0 ]; then
  mkdir -p "$EMAIL_DIR"
  keep_email lab-linux "$linux_report.email"
  win "type \"$win_report.email\"" 2>/dev/null | tr -d '\r\n' >"$out/.windows.email" || true
  win "if exist \"$win_report.email\" del \"$win_report.email\"" >/dev/null 2>&1 || true
  keep_email lab-windows "$out/.windows.email"
  if [ "$ANDROID" = 1 ]; then
    adb exec-out run-as "$PACKAGE" cat "$android_report.email" >"$out/.android.email" 2>/dev/null || true
    keep_email lab-android "$out/.android.email"
  fi
  if [ -n "$ANDROID2" ]; then
    adb -s "$ANDROID2" exec-out run-as "$PACKAGE" cat "$android_report.email" >"$out/.android2.email" 2>/dev/null || true
    keep_email lab-android2 "$out/.android2.email"
  fi
fi
if [ "$EXISTING_ACCOUNTS_ONLY" = 0 ]; then
  # Only legacy runs share a task and temporary firewall rule.
  win "powershell -NoProfile -Command \"Get-Process conest -ErrorAction SilentlyContinue | Where-Object Path -Like '*\\conest-lab\\*' | Stop-Process -Force\"" >/dev/null 2>&1 || true
  win "schtasks /Delete /F /TN ConestLab" >/dev/null || true
  win "netsh advfirewall firewall delete rule name=ConestLab" >/dev/null || true
fi
if [[ "$EXISTING_ACCOUNTS_ONLY" = 0 && "$ENERGY" = 1 ]]; then
  "$(dirname "$0")/energy.sh" stop "$out"
fi
echo "Reports in $out"
python3 "$(dirname "$0")/summarize.py" "$out" || true

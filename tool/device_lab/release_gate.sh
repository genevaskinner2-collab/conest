#!/usr/bin/env bash
# The release gate: lab runs on the installed build, compared with the last
# gate that passed, so a release never delivers less than the one before.
#
#   SSHPASS=… WINDOWS=user@host LINUX_BUNDLE=… RELAY=host:7667 \
#     CONEST_LAB_ACCOUNT_HELPER=/absolute/private/adapter \
#     [MATRIX_TUNNEL=8008 TUNNELS=4242 RETICULUM=localhost:4242] \
#     tool/device_lab/release_gate.sh quick|full
#
#   quick (before every nightly tag, about an hour): all transports together
#     in both orders, then the relay, Iroh, Nostr, Matrix and email each
#     alone, then a calls run.
#   full (before every stable, a few hours): every transport alone in both
#     orders, contacts on the main ones, all together, interactions, calls.
#
# Install the build first (tool/device_lab/install.sh <run id>). The
# baseline is ~/conest-lab/gate/<mode>-last-pass.json; a passing run
# replaces it (a dated copy stays). Exit 1 on a regression (gate.py says
# why). The private adapter validates existing lab accounts and the
# authorized candidate profiles without writing anything on preflight.
#
# For a quick trial without promotion, set CONEST_GATE_EVIDENCE_DIR to a
# new absolute directory and CONEST_GATE_BUILD to the packaged Debug ID.
# Use an absolute LINUX_BUNDLE. Trial logs, reports, statuses.json and
# observations.json stay with a private copy of the original comparator.
set -uo pipefail
umask 077
unset MATRIX_PASSWORD

here=$(cd "$(dirname "$0")" && pwd)
mode=${1:-quick}
gate_dir=${GATE_DIR:-$HOME/conest-lab/gate}
baseline="$gate_dir/$mode-last-pass.json"
labels=()
planned=()
planning=1
lab_failures=()
trial_dir=${CONEST_GATE_EVIDENCE_DIR-}

# These values participate in shell arithmetic and must fit the app's parser.
wait_seconds=${WAIT:-20}
linger_seconds=${LINGER:-180}
deadline_seconds=${DEADLINE:-2700}
# Both plans include calls. Reserve the owner's three one-minute calls,
# both connection windows, the initial and final waits and two handovers.
if [[ ! "$wait_seconds" =~ ^(0|[1-9][0-9]{0,2})$ ||
      ! "$linger_seconds" =~ ^(0|[1-9][0-9]{0,3})$ ||
      ! "$deadline_seconds" =~ ^[1-9][0-9]{0,4}$ ]] ||
   (( wait_seconds > 600 || linger_seconds > 3600 ||
      deadline_seconds < 240 + 4 * wait_seconds )); then
  echo 'gate FAILED: invalid wait, linger or calls deadline' >&2
  exit 1
fi

run_lab() { # label, then env assignments for lab.sh
  local label=$1
  if [ "$planning" = 1 ]; then
    planned+=("$label")
    return 0
  fi
  shift
  local run
  run="$(date -u +%Y%m%dT%H%M%SZ)-$BASHPID-${#labels[@]}"
  echo "=== $label $(date -u +%FT%TZ)"
  local status=0 linger=$linger_seconds
  # Answerers start lingering while the owner still has two direct
  # calls, two waits and a group call ahead (220 s before connection time).
  # They finish promptly when all peers have actually signalled completion.
  # Include both 30s connection windows and a minute for the group join.
  if [[ "$label" == *-calls ]]; then
    local minimum=$((300 + 2 * wait_seconds))
    (( minimum >= 600 )) || minimum=600
    (( linger >= minimum )) || linger=$minimum
  elif [[ "$label" == deltaChat-* ]] && (( linger < 600 )); then
    linger=600
  fi
  # Bash defers these signals until the foreground runner returns. Preserve
  # that run's status, even if only the gate received the interruption.
  local interrupted=0 log="gate-$label.log"
  trap 'interrupted=1' HUP INT QUIT TERM
  env -u ANDROID_CARRIERS -u LINUX_CARRIERS -u WINDOWS_CARRIERS \
    EXISTING_ACCOUNTS_ONLY=1 CONEST_LAB_RUN_ID="$run" \
    LINGER="$linger" WAIT="$wait_seconds" "$@" \
    "$here/lab.sh" >"$log" 2>&1 || status=$?
  # lab.sh preserves the workload status when cleanup also fails. Detect
  # even a partial diagnostic after binary output. Only grep's no-match
  # result permits another launch. A signal can bypass the cleanup trap.
  local scan=0 stop=
  if [[ -f "$log" && ! -L "$log" ]]; then
    LC_ALL=C grep -aFq LAB_CLEANUP_FAILURE "$log" || scan=$?
  fi
  trap - HUP INT QUIT TERM
  if (( interrupted || (status > 128 && status <= 192) )); then
    stop=interrupted
  elif (( scan != 1 )); then
    stop='cleanup unverified'
  fi
  # A zero exit can accompany a failed cleanup. Preserve both before
  # checking report presence so a later audit reaches the same verdict.
  if [ -n "$trial_dir" ]; then
    python3 -B "$here/nightly_evidence.py" record "$trial_dir" "$CONEST_GATE_BUILD" \
      "$label" "$run" "$status" "$deadline_seconds" "$stop" || exit 1
  fi
  if [ -n "$stop" ]; then
    echo "$label: interrupted or cleanup unverified. Gate stopped without promotion." >&2
    exit 1
  fi
  if [[ ! -d "device-lab-reports/$run" || -L "device-lab-reports/$run" ]]; then
    (( status != 0 )) || status=1
    echo "$label: no reports (see gate-$label.log)"
    if [ -z "$trial_dir" ]; then run="missing-$label"; fi
  fi
  labels+=("$label=device-lab-reports/$run")
  if [ "$status" -ne 0 ]; then
    echo "$label: lab.sh exited $status; reports retained (see gate-$label.log)" >&2
    lab_failures+=("$label=$status")
  fi
}

alone() { # transport, order, scenario
  local carriers="" matrix_url=""
  case "$1" in
    nostr | tor | reticulum | bitchat) carriers=$1 ;;
    # Mail is paced by its quota (50 a minute shared with receipts, by
    # design): judged on eventual delivery, so the devices stay up longer.
    deltaChat) carriers=email ;;
  esac
  [ "$1" = matrix ] && matrix_url=${MATRIX_URL:-http://localhost:${MATRIX_TUNNEL:-8008}}
  run_lab "$1-$2-$3" FRESH=1 ORDER="$2" ONLY="$1" CARRIERS="$carriers" \
    MATRIX_URL="$matrix_url" RUN="$3"
}

together() { # order, scenario
  run_lab "all-$1-$2" FRESH=1 ONLY= ORDER="$1" RUN="$2"
}

scenarios() {
  case "$mode" in
    quick)
      together normal burst
      together reverse burst
      for transport in conestRelay iroh nostr matrix deltaChat; do
        alone "$transport" normal burst
      done
      together normal calls
      ;;
    full)
      for transport in lan conestRelay iroh nostr deltaChat matrix tor reticulum bitchat; do
        for order in normal reverse; do alone "$transport" "$order" burst; done
      done
      for transport in lan conestRelay iroh nostr deltaChat matrix; do
        alone "$transport" normal contacts
      done
      for order in normal reverse; do
        together "$order" burst
        together "$order" interactions
        together "$order" calls
      done
      ;;
    *)
      echo "usage: $0 quick|full" >&2
      exit 2
      ;;
  esac
}

# Generate the preflight from the same cases the live run will dispatch.
scenarios
# Validate before dispatch. The Matrix value used by a single-route run
# is a public endpoint. Only the private adapter handles login material.
if ! python3 -I -B "$here/lab_endpoint.py"; then
  echo 'gate FAILED: invalid public Matrix endpoint or tunnel port' >&2
  exit 1
fi
python3 "$here/gate.py" preflight "$baseline" "${planned[@]}" || exit 1
if [[ -v CONEST_GATE_EVIDENCE_DIR ]]; then
  if [[ "$mode" != quick || "$trial_dir" != /* || "${LINUX_BUNDLE:-}" != /* ]]; then
    echo 'Quick evidence requires a new absolute directory and absolute bundle path.' >&2
    exit 1
  fi
  python3 -B "$here/nightly_evidence.py" begin "$trial_dir" "${CONEST_GATE_BUILD-}" \
    "$baseline" "${planned[@]}" || exit 1
fi
helper=${CONEST_LAB_ACCOUNT_HELPER:-}
if [[ "$helper" != /* || ! -f "$helper" || ! -x "$helper" || -L "$helper" ]] ||
   ! trial=$("$helper" preflight </dev/null 2>/dev/null) ||
   [[ ! "$trial" =~ ^[0-9a-f]{64}$ || "${CONEST_WINDOWS_TRIAL_PIN-$trial}" != "$trial" ]]; then
  echo 'gate FAILED: set CONEST_LAB_ACCOUNT_HELPER to an approved private adapter with existing email and Matrix fixtures for all three devices' >&2
  exit 1
fi
export CONEST_WINDOWS_TRIAL_PIN=$trial CONEST_LAB_GATE=1
if [ -n "$trial_dir" ]; then cd -P -- "$trial_dir" || exit 1; fi
planning=0
scenarios

if [ -n "$trial_dir" ]; then
  if python3 -B "$here/nightly_evidence.py" "$CONEST_GATE_BUILD" --statuses statuses.json \
       --baseline baseline.json "${labels[@]}" > observations.json &&
     [ "${#lab_failures[@]}" -eq 0 ]; then
    echo "Quick observations passed. Baseline unchanged."
    exit 0
  fi
  echo "Quick observations failed or unverified. Baseline unchanged." >&2
  exit 1
fi

echo "=== gate ($mode) against $baseline"
budgets=()
# Before a stable, the app's own stutter and latency must also stay within
# fixed budgets (gate.py), whatever the last run did.
[ "$mode" = full ] && budgets=(--budgets)
if [ "${#lab_failures[@]}" -gt 0 ]; then
  python3 "$here/gate.py" check "$baseline" "${budgets[@]}" "${labels[@]}"
  echo "gate FAILED: lab runs exited nonzero (${lab_failures[*]}); no baseline recorded" >&2
  exit 1
fi
archive="$gate_dir/$mode-$(date -u +%Y%m%dT%H%M%SZ).json"
if python3 "$here/gate.py" qualify "$baseline" "$archive" "${budgets[@]}" "${labels[@]}"; then
  echo "gate passed"
else
  echo "gate FAILED: no tag until this is explained or fixed"
  exit 1
fi

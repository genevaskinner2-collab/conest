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
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mode=${1:-quick}
gate_dir=${GATE_DIR:-$HOME/conest-lab/gate}
baseline="$gate_dir/$mode-last-pass.json"
labels=()
planned=()
planning=1
lab_failures=()

run_lab() { # label, then env assignments for lab.sh
  local label=$1
  if [ "$planning" = 1 ]; then
    planned+=("$label")
    return 0
  fi
  shift
  local before run
  before=$(ls device-lab-reports 2>/dev/null | tail -1)
  echo "=== $label $(date -u +%FT%TZ)"
  local status=0 linger=${LINGER:-180}
  # Answerers start lingering while the owner still has two direct
  # calls, two waits and a group call ahead (220 s before connection time).
  # They finish promptly when all peers have actually signalled completion.
  if [[ "$label" == *-calls ]] && [ "$linger" -lt 600 ]; then linger=600; fi
  env -u ANDROID_CARRIERS -u LINUX_CARRIERS -u WINDOWS_CARRIERS \
    EXISTING_ACCOUNTS_ONLY=1 \
    LINGER="$linger" WAIT="${WAIT:-20}" "$@" \
    "$here/lab.sh" >"gate-$label.log" 2>&1 || status=$?
  run=$(ls device-lab-reports 2>/dev/null | tail -1)
  if [ "$run" = "$before" ]; then
    echo "$label: no reports (see gate-$label.log)"
    labels+=("$label=device-lab-reports/missing-$label")
  else
    labels+=("$label=device-lab-reports/$run")
  fi
  if [ "$status" -ne 0 ]; then
    echo "$label: lab.sh exited $status; reports retained (see gate-$label.log)" >&2
    lab_failures+=("$label=$status")
  fi
}

alone() { # transport, order, scenario
  local carriers="" matrix_url="" linger=""
  case "$1" in
    nostr | tor | reticulum | bitchat) carriers=$1 ;;
    # Mail is paced by its quota (50 a minute shared with receipts, by
    # design): judged on eventual delivery, so the devices stay up longer.
    deltaChat) carriers=email linger=600 ;;
  esac
  [ "$1" = matrix ] && matrix_url=${MATRIX_URL:-http://localhost:${MATRIX_TUNNEL:-8008}}
  run_lab "$1-$2-$3" FRESH=1 ORDER="$2" ONLY="$1" CARRIERS="$carriers" \
    ${linger:+LINGER=$linger} MATRIX_URL="$matrix_url" RUN="$3"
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
unset MATRIX_PASSWORD
python3 "$here/gate.py" preflight "$baseline" "${planned[@]}" || exit 1
helper=${CONEST_LAB_ACCOUNT_HELPER:-}
if [[ "$helper" != /* || ! -f "$helper" || ! -x "$helper" || -L "$helper" ]] ||
   ! "$helper" preflight </dev/null >/dev/null 2>&1; then
  echo 'gate FAILED: set CONEST_LAB_ACCOUNT_HELPER to an approved private adapter with existing email and Matrix fixtures for all three devices' >&2
  exit 1
fi
planning=0
scenarios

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

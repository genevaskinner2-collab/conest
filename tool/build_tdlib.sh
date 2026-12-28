#!/usr/bin/env bash
# Builds TDLib's JSON library (libtdjson) from pinned source for the
# Telegram client (M30). Android and Windows use this same source pin.
#
#   tool/build_tdlib.sh linux-x64 build/linux/x64/profile/bundle/lib/libtdjson.so --notices
#   tool/build_tdlib.sh --verify-only linux-x64 path/to/libtdjson.so --notices
#
# Needs: binutils, cmake, gperf, zlib and OpenSSL development files, a C++17 compiler.
set -euo pipefail

VERSION=1.8.69
COMMIT=4c6377aa7386c39217878a9a56d581922ad37ca4
REPOSITORY=https://github.com/tdlib/td.git

verify_only=false
if [[ ${1:-} == --verify-only ]]; then
  verify_only=true
  shift
fi
notices=false
if [[ $# == 3 && $3 == --notices ]]; then
  notices=true
  set -- "$1" "$2"
fi
if [[ $# != 2 || $1 != linux-x64 ]] || { "$notices" && [[ ${2##*/} != libtdjson.so ]]; }; then
  echo "usage: $0 [--verify-only] linux-x64 path/to/libtdjson.so [--notices]" >&2
  exit 1
fi
target=$1
output=$2
if [[ $output != /* ]]; then output="$PWD/$output"; fi
notice="${output%/*}/tdjson-NOTICES.txt"

# Statically check the exact JSON API used by NativeTdEngine before putting
# a library in the bundle. This also covers cached builds without running
# cached code or requiring any Telegram credentials.
verify_tdlib() {
  [[ -s "$1" ]] || return 1
  LC_ALL=C readelf -W --file-header --program-headers --dyn-syms "$1" |
    awk '
      $1 == "Class:" && $2 == "ELF64" { elf64 = 1 }
      $1 == "Machine:" && $NF == "X86-64" { x64 = 1 }
      $1 == "Type:" && $2 == "DYN" { shared = 1 }
      $1 == "DYNAMIC" { dynamic = 1 }
      $1 == "INTERP" { executable = 1 }
      $4 == "FUNC" && ($5 == "GLOBAL" || $5 == "WEAK") &&
          ($6 == "DEFAULT" || $6 == "PROTECTED") && $7 ~ /^[0-9]+$/ {
        sub(/@@.*/, "", $8)
        if ($8 ~ /^td_(create_client_id|send|receive|execute)$/) found[$8] = 1
      }
      END {
        exit !(elf64 && x64 && shared && dynamic && !executable &&
               found["td_create_client_id"] && found["td_send"] &&
               found["td_receive"] && found["td_execute"])
      }'
}

notice_header() {
  printf 'libtdjson.so SHA256 %s\nTDLib %s/tree/%s\nLICENSE_1_0.txt SHA256 %s\n\n[TDLib]\n' \
    "${1%% *}" "${REPOSITORY%.git}" "$COMMIT" "${2%% *}"
}

verify_notice() {
  local library license
  [[ -s "$2" ]] || return 1
  library=$(sha256sum < "$1") || return 1
  license=$(tail -n +6 "$2" | sha256sum) || return 1
  tail -n +6 "$2" | grep '[^[:space:]]' >/dev/null || return 1
  cmp -s <(notice_header "$library" "$license") <(head -n 5 "$2")
}

if "$verify_only"; then
  if ! verify_tdlib "$output"; then
    echo "Missing or incompatible TDLib JSON library for $target" >&2
    exit 1
  fi
  if "$notices" && ! verify_notice "$output" "$notice"; then
    echo "Missing or stale Linux TDLib notices" >&2
    exit 1
  fi
  exit 0
fi

# Keep the prior bundle intact until the exact file going into it is ready.
# Staging beside the destination keeps the final rename on one filesystem.
mkdir -p "$(dirname "$output")"
stage=$(mktemp -d "$(dirname "$output")/.tdlib.XXXXXXXX")
staged="$stage/libtdjson.so"
staged_notice="$stage/tdjson-NOTICES.txt"
work=
cache_stage=
cleanup() {
  rm -rf -- "$stage"
  if [[ -n $cache_stage ]]; then rm -rf -- "$cache_stage"; fi
  if [[ -n $work ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT

publish() {
  if "$notices"; then
    verify_notice "$staged" "$staged_notice"
    if [[ -f $notice ]]; then cp -p -- "$notice" "$stage/prior"; fi
    mv -fT -- "$staged_notice" "$notice"
  fi
  if ! mv -fT -- "$staged" "$output"; then
    if "$notices"; then
      if [[ -f $stage/prior ]]; then mv -fT -- "$stage/prior" "$notice"; else rm -f -- "$notice"; fi
    fi
    exit 1
  fi
}

cache_dir=${CONEST_TDLIB_CACHE:-$HOME/.cache/conest-tdlib}
name="$target-$COMMIT"
cached="$cache_dir/$name"
staged_digest() {
  local digest
  digest=$(sha256sum < "$staged") || return 1
  printf '%s  %s\n' "${digest%% *}" "$name"
}

# A cached build is used only if it still matches the hash written next to
# it when it was built. The hash lives in the same cache, so this catches
# damage, not tampering: whoever can write the cache can write both files.
# Release builds therefore never use a cache (see release.yml).
reuse=false
if [[ -f $cached && -s $cached && -f $cached.sha256 ]] &&
  cp -- "$cached" "$staged" &&
  staged_digest | cmp -s - "$cached.sha256" &&
  verify_tdlib "$staged"; then
  if ! "$notices" || { [[ -f $cached.notice ]] &&
      cp -- "$cached.notice" "$staged_notice" && verify_notice "$staged" "$staged_notice"; }; then
    publish
    echo "Reused TDLib $VERSION for $target from $cached"
    exit 0
  fi
  # A pre-notice cache still has a verified library. Recover just its
  # license from the same pinned checkout without recompiling TDLib.
  reuse=true
fi

work=$(mktemp -d)
git init --quiet "$work/td"
git -C "$work/td" fetch --quiet --depth 1 "$REPOSITORY" "$COMMIT"
git -C "$work/td" checkout --quiet FETCH_HEAD
actual=$(git -C "$work/td" rev-parse HEAD)
if [ "$actual" != "$COMMIT" ]; then
  echo "TDLib is $actual, expected $COMMIT" >&2
  exit 1
fi
if ! "$reuse"; then
  cmake -S "$work/td" -B "$work/build" -DCMAKE_BUILD_TYPE=Release \
    -DTD_ENABLE_LTO=OFF > /dev/null
  cmake --build "$work/build" --target tdjson -j"$(nproc)"
  strip --strip-unneeded -o "$staged" "$work/build/libtdjson.so"
  if ! verify_tdlib "$staged"; then
    echo "Built an incompatible TDLib JSON library for $target" >&2
    exit 1
  fi
fi
mkdir -p "$cache_dir"
cache_stage=$(mktemp -d "$cache_dir/.tdlib.XXXXXXXX")
if "$notices"; then
  license="$work/td/LICENSE_1_0.txt"
  if [[ ! -s $license ]] || ! grep -q '[^[:space:]]' "$license"; then
    echo "Missing TDLib distribution license" >&2
    exit 1
  fi
  notice_header "$(sha256sum < "$staged")" "$(sha256sum < "$license")" > "$staged_notice"
  cat "$license" >> "$staged_notice"
  cp -- "$staged_notice" "$cache_stage/$name.notice"
  verify_notice "$staged" "$cache_stage/$name.notice"
  mv -fT -- "$cache_stage/$name.notice" "$cached.notice"
fi
if ! "$reuse"; then
  cp -- "$staged" "$cache_stage/$name"
  staged_digest > "$cache_stage/$name.sha256"
  mv -fT -- "$cache_stage/$name" "$cached"
  mv -fT -- "$cache_stage/$name.sha256" "$cached.sha256"
fi
publish
echo "Packaged TDLib $VERSION for $target at $output"

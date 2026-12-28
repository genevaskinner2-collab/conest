#!/usr/bin/env bash
# Builds TDLib's JSON library (libtdjson) from pinned source for the
# Telegram client (M30). Used on Linux; Android and Windows follow once
# their OpenSSL toolchains are set up in CI.
#
#   tool/build_tdlib.sh linux-x64 build/linux/x64/profile/bundle/lib/libtdjson.so
#   tool/build_tdlib.sh --verify-only linux-x64 path/to/libtdjson.so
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
if [[ $# != 2 || $1 != linux-x64 ]]; then
  echo "usage: $0 [--verify-only] linux-x64 path/to/libtdjson.so" >&2
  exit 1
fi
target=$1
output=$(realpath -m "$2")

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

if "$verify_only"; then
  if ! verify_tdlib "$output"; then
    echo "Missing or incompatible TDLib JSON library for $target" >&2
    exit 1
  fi
  exit 0
fi

cache_dir=${CONEST_TDLIB_CACHE:-$HOME/.cache/conest-tdlib}
cached="$cache_dir/$target-$COMMIT"
# A cached build is used only if it still matches the hash written next to
# it when it was built. The hash lives in the same cache, so this catches
# damage, not tampering: whoever can write the cache can write both files.
# Release builds therefore never use a cache (see release.yml).
if [ -s "$cached" ] && [ -s "$cached.sha256" ] &&
  (cd "$cache_dir" && name=$(basename "$cached") &&
    sha256sum "$name" | cmp -s - "$name.sha256") &&
  verify_tdlib "$cached"; then
  mkdir -p "$(dirname "$output")"
  cp "$cached" "$output"
  echo "Reused TDLib $VERSION for $target from $cached"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git init --quiet "$work/td"
git -C "$work/td" fetch --quiet --depth 1 "$REPOSITORY" "$COMMIT"
git -C "$work/td" checkout --quiet FETCH_HEAD
actual=$(git -C "$work/td" rev-parse HEAD)
if [ "$actual" != "$COMMIT" ]; then
  echo "TDLib is $actual, expected $COMMIT" >&2
  exit 1
fi
cmake -S "$work/td" -B "$work/build" -DCMAKE_BUILD_TYPE=Release \
  -DTD_ENABLE_LTO=OFF > /dev/null
cmake --build "$work/build" --target tdjson -j"$(nproc)"
mkdir -p "$(dirname "$output")" "$cache_dir"
cp "$work/build/libtdjson.so" "$output"
strip --strip-unneeded "$output" || true
if ! verify_tdlib "$output"; then
  echo "Built an incompatible TDLib JSON library for $target" >&2
  exit 1
fi
cp "$output" "$cached"
(cd "$cache_dir" && sha256sum "$(basename "$cached")" > "$(basename "$cached").sha256")
echo "Built TDLib $VERSION for $target at $output"

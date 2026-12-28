#!/usr/bin/env bash
# Builds lyrebird, Tor's pluggable transport client (obfs4, webtunnel,
# snowflake, meek), from pinned source for bundling with Conest.
#
#   tool/build_lyrebird.sh linux-x64 build/linux/x64/release/bundle/lyrebird
#   tool/build_lyrebird.sh windows-x64 build/windows/x64/runner/Release/lyrebird.exe
#   tool/build_lyrebird.sh android-arm64 build/app/lyrebirdJniLibs/arm64-v8a/liblyrebird.so
#
# Android uses Flutter's SDK-installed NDK or a local NDK override.
set -euo pipefail

VERSION=lyrebird-0.8.1
COMMIT=0b10edbb61e0ca6fb70c7d57aeaabf315f1fade1
REPOSITORY=https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/lyrebird.git

if [[ $# != 2 ]]; then
  echo "usage: $0 {linux-x64|windows-x64|android-arm64} output" >&2
  exit 1
fi
target=$1
output=$(realpath -m "$2")
case "$target" in
  linux-x64) export GOOS=linux GOARCH=amd64 ;;
  windows-x64) export GOOS=windows GOARCH=amd64 ;;
  android-arm64) export GOOS=android GOARCH=arm64 ;;
  *) echo "unknown target $target" >&2; exit 1 ;;
esac

# Read Go build metadata without executing a foreign binary. Git Bash
# can receive CRLF output from the Windows Go toolchain.
verify_bridge() {
  go version -m "$1" | awk -v os="$GOOS" -v arch="$GOARCH" '
    { sub(/\r$/, "") }
    $1 == "build" && $2 ~ /^GOOS=/ { if ($2 == "GOOS=" os) system_ok++; else bad=1 }
    $1 == "build" && $2 ~ /^GOARCH=/ { if ($2 == "GOARCH=" arch) arch_ok++; else bad=1 }
    END { exit !(system_ok == 1 && arch_ok == 1 && !bad) }'
}

# Verify the exact bytes that will replace the previous output, including
# on cache hits. Keep temporary files on each destination's filesystem.
mkdir -p "$(dirname "$output")"
stage=$(mktemp -d "$(dirname "$output")/.lyrebird.XXXXXXXX")
staged="$stage/$(basename "$output")"
work=
cache_stage=
cleanup() {
  rm -rf "$stage"
  if [[ -n "$cache_stage" ]]; then rm -rf "$cache_stage"; fi
  if [[ -n "$work" ]]; then
    chmod -R u+w "$work" 2>/dev/null || true
    rm -rf "$work"
  fi
}
trap cleanup EXIT

publish_bridge() {
  chmod +x "$staged"
  mv -f "$staged" "$output"
}

# The adjacent digest detects incomplete or damaged cache entries. It
# cannot authenticate an untrusted cache.
cache_dir=${CONEST_LYREBIRD_CACHE:-$HOME/.cache/conest-lyrebird}
cached="$cache_dir/$target-$COMMIT"
if [[ $target == android-arm64 ]]; then
  # Match android/app/build.gradle.kts and the NDK installed by both CI jobs.
  # A build from a local override must not satisfy the pinned SDK cache.
  ndk_version=28.2.13676358
  ndk=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}
  if [[ -z "$ndk" || ${CI:-} == true || ${GITHUB_ACTIONS:-} == true ]]; then
    for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}"; do
      if [[ -n "$sdk" && -d "$sdk/ndk/$ndk_version" ]]; then
        ndk="$sdk/ndk/$ndk_version"
        cached+="-ndk-$ndk_version"
        break
      fi
    done
  fi
fi
if [[ -f "$cached" && -s "$cached" && -f "$cached.sha256" ]] &&
  cp "$cached" "$staged" &&
  (sha256sum < "$staged" | cmp -s - "$cached.sha256") &&
  verify_bridge "$staged"; then
  publish_bridge
  echo "Reused $VERSION for $target from $cached"
  exit 0
fi
rm -f "$staged"

export CGO_ENABLED=0
ldflags='-s -w -buildid='
if [[ $target == android-arm64 ]]; then
  compiler="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang"
  if [[ -z "$ndk" || ! -x "$compiler" ]]; then
    echo "Missing Android NDK compiler for $target (expected NDK $ndk_version or a local override)" >&2
    exit 1
  fi
  export CGO_ENABLED=1 CC="$compiler"
  # snowflake's Android network-interface helper (wlynxg/anet) links to
  # a Go-internal symbol, which Go 1.23+ only allows with this flag.
  ldflags="$ldflags -checklinkname=0"
fi
work=$(mktemp -d)

# The same commit through the Go module proxy, checked against Go's
# checksum database and this hash, for when gitlab.torproject.org is down.
MODULE=gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/lyrebird
MODULE_VERSION=v0.0.0-20260115133752-0b10edbb61e0
MODULE_SUM=h1:l15DHGpOwsY5auqBcLjmHxUvm7EV3bhRbPVsiu40Hsw=

cloned=false
for delay in 0 20 60; do
  sleep "$delay"
  rm -rf "$work/lyrebird"
  if git clone --quiet --depth 1 --branch "$VERSION" "$REPOSITORY" \
    "$work/lyrebird"; then
    cloned=true
    break
  fi
done
if $cloned; then
  actual=$(git -C "$work/lyrebird" rev-parse HEAD)
  if [ "$actual" != "$COMMIT" ]; then
    echo "lyrebird $VERSION is $actual, expected $COMMIT" >&2
    exit 1
  fi
else
  echo "gitlab.torproject.org unreachable; using the Go module proxy" >&2
  download=$(cd "$work" && GOFLAGS=-mod=mod GOPATH="$work/gopath" \
    go mod download -json "$MODULE@$MODULE_VERSION")
  sum=$(printf '%s' "$download" | sed -n 's/^\t"Sum": "\(.*\)",$/\1/p')
  if [ "$sum" != "$MODULE_SUM" ]; then
    echo "lyrebird module sum is '$sum', expected $MODULE_SUM" >&2
    exit 1
  fi
  cp -r "$work/gopath/pkg/mod/$MODULE@$MODULE_VERSION" "$work/lyrebird"
  chmod -R u+w "$work/lyrebird" "$work/gopath"
fi

(cd "$work/lyrebird" &&
  go build -trimpath -buildvcs=false -ldflags="$ldflags" \
    -o "$staged" ./cmd/lyrebird)
if ! verify_bridge "$staged"; then
  echo "Built an incompatible lyrebird for $target" >&2
  exit 1
fi
mkdir -p "$cache_dir"
cache_stage=$(mktemp -d "$cache_dir/.lyrebird.XXXXXXXX")
cp "$staged" "$cache_stage/bridge"
sha256sum < "$staged" > "$cache_stage/bridge.sha256"
mv -f "$cache_stage/bridge" "$cached"
mv -f "$cache_stage/bridge.sha256" "$cached.sha256"
publish_bridge
echo "Built $VERSION for $target at $output"

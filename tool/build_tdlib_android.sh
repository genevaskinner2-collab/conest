#!/usr/bin/env bash
# Build the standalone Telegram client's JSON interface for a Linux Android build.
#   tool/build_tdlib_android.sh build/app/tdlib arm64-v8a,x86_64
#   tool/build_tdlib_android.sh --verify-only build/app/tdlib arm64-v8a
#   tool/build_tdlib_android.sh --verify-library arm64-v8a path/to/libtdjson.so
# Use a dedicated output directory. Requires Git, curl, binutils, Perl, make,
# CMake, Ninja, a host C++ compiler, gperf, pkg-config, OpenSSL and zlib headers.
set -euo pipefail

ndk_version=28.2.13676358
api=24
jobs=2
# https://github.com/openssl/openssl/releases/expanded_assets/openssl-3.5.10
openssl_version=3.5.10
openssl_sha256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
td_revision=$(sed -n 's/^COMMIT=//p' "$(dirname "$0")/build_tdlib.sh")
[[ $td_revision =~ ^[0-9a-f]{40}$ ]] || { echo "Missing TDLib source pin" >&2; exit 1; }

fail() { echo "$*" >&2; exit 1; }

mode=build
if [[ ${1:-} == --verify-only || ${1:-} == --verify-library ]]; then
  mode=$1
  shift
fi
[[ $# == 1 || $# == 2 ]] || fail "Expected an output directory and optional ABI list"
if [[ $mode == --verify-library ]]; then
  [[ $# == 2 ]] || fail "Expected an ABI and library"
  targets=$1
else
  targets=${2:-${CON_ANDROID_TARGETS:-arm64-v8a}}
fi
case "$targets" in
  arm64-v8a|x86_64|arm64-v8a,x86_64|x86_64,arm64-v8a) ;;
  *) fail "Unsupported Android TDLib ABI list: $targets" ;;
esac
IFS=, read -ra abis <<< "$targets"

ndk=
for candidate in "${ANDROID_HOME:-}/ndk/$ndk_version" "${ANDROID_SDK_ROOT:-}/ndk/$ndk_version" \
    "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}"; do
  if [[ -f $candidate/source.properties ]] &&
      grep -Fxq "Pkg.Revision = $ndk_version" "$candidate/source.properties"; then
    ndk=$(realpath "$candidate")
    break
  fi
done
[[ -n $ndk ]] || fail "Install Android NDK $ndk_version for Linux x64"
toolchain=$ndk/toolchains/llvm/prebuilt/linux-x86_64
bin=$toolchain/bin

# The NDK linker writes the Android API level to .note.android.ident. A Linux
# x64 ELF with the same four exports is not sufficient for Android x86_64.
verify_library() {
  local abi=$1 dll=$2 machine=AArch64
  if [[ $abi == x86_64 ]]; then machine=X86-64; fi
  [[ -s $dll ]] || fail "Missing libtdjson.so for $abi"
  LC_ALL=C "$bin/llvm-readelf" -W -h -l -d -n --dyn-syms "$dll" |
    awk -v machine="$machine" -v api="$(printf '%02x' "$api")" '
      function hex(s,  i,n) {
        for (i=3; i<=length(s); ++i) n=n*16+index("0123456789abcdef",tolower(substr(s,i,1)))-1
        return n+0
      }
      $1 == "Class:" && $2 == "ELF64" { elf64=1 }
      $1 == "Data:" && /little endian/ { little=1 }
      $1 == "Machine:" && $NF == machine { arch=1 }
      $1 == "Type:" && $2 == "DYN" { shared=1 }
      $1 == "DYNAMIC" { dynamic=1 }
      $1 == "INTERP" || $2 == "(TEXTREL)" { bad=1 }
      $1 == "LOAD" {
        if (hex($NF)<16384 || hex($2)%16384 != hex($3)%16384) bad=1
        if ($(NF-1)=="E") code=1
      }
      $2 == "(SONAME)" && $NF=="[libtdjson.so]" { soname=1 }
      $2 == "(NEEDED)" && $NF !~ /^\[lib(android|c|dl|log|m|z)\.so\]$/ { bad=1 }
      $1 == "Android" && $3 == "NT_ANDROID_TYPE_IDENT" { note=1; next }
      note {
        android=($1=="description" && $2=="data:" && $3==api && $4 $5 $6=="000000")
        note=0
      }
      $4=="FUNC" && ($5=="GLOBAL" || $5=="WEAK") &&
        ($6=="DEFAULT" || $6=="PROTECTED") && $7 ~ /^[0-9]+$/ {
          sub(/@@.*/, "", $8)
          if ($8 ~ /^td_(create_client_id|send|receive|execute)$/) found[$8]=1
      }
      END {
        exit !(!bad && elf64 && little && arch && shared && dynamic && soname &&
               code && android && found["td_create_client_id"] && found["td_send"] &&
               found["td_receive"] && found["td_execute"])
      }' || fail "Incompatible $abi libtdjson.so (API $api, 16 KiB, dependencies or JSON exports)"
}
if [[ $mode == --verify-library ]]; then
  [[ ${#abis[@]} == 1 ]] || fail "Expected one ABI"
  verify_library "$1" "$2"
  exit
fi

output=$(realpath -ms -- "$1")
verify_bundle() {
  local abi
  [[ -s $1/assets/tdjson-NOTICES.txt ]] || fail "Missing Android TDLib notices"
  for abi in "${abis[@]}"; do
    verify_library "$abi" "$1/jniLibs/$abi/libtdjson.so"
  done
  manifest "$1" | cmp -s - "$1/.tdlib" || fail "Stale Android TDLib bundle"
}
manifest() (
  cd "$1"
  printf 'TDLib %s OpenSSL %s NDK %s\n' "$td_revision" "$openssl_version" "$ndk_version"
  sha256sum assets/tdjson-NOTICES.txt jniLibs/*/libtdjson.so
)
if [[ $mode == --verify-only ]]; then
  verify_bundle "$output"
  exit
fi
if [[ -e $output || -L $output ]]; then
  [[ -d $output && ! -L $output && -f $output/.tdlib ]] ||
    fail "Refusing to replace an unmanaged directory: $output"
fi

# Stage on the output filesystem, independent of TMPDIR and the NDK cache.
parent=$(dirname "$output")
mkdir -p "$parent"
work=$(mktemp -d "$parent/.tdlib-android.XXXXXXXX")
cleanup() {
  if [[ -d $work/prior && ! -e $output ]]; then
    mv -T -- "$work/prior" "$output" || return 1
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
stage=$work/package
td=$work/td
ssl=$work/openssl-$openssl_version
mkdir -p "$stage/assets"
git init --quiet "$td"
git -C "$td" fetch --quiet --depth 1 https://github.com/tdlib/td.git "$td_revision"
git -C "$td" checkout --quiet --detach FETCH_HEAD
[[ $(git -C "$td" rev-parse HEAD) == "$td_revision" ]] || fail "TDLib source pin mismatch"
curl --fail --location --proto '=https' --retry 3 \
  "https://github.com/openssl/openssl/releases/download/openssl-$openssl_version/openssl-$openssl_version.tar.gz" \
  --output "$work/ssl.tar.gz"
(cd "$work"; printf '%s  ssl.tar.gz\n' "$openssl_sha256" | sha256sum --check -)
tar -C "$work" -xzf "$work/ssl.tar.gz"

notice() {
  [[ -s $2 ]] || fail "Missing $1 license"
  printf '\n[%s]\n' "$1"
  cat "$2"
}
{
  notice "TDLib $td_revision" "$td/LICENSE_1_0.txt"
  notice "OpenSSL $openssl_version" "$ssl/LICENSE.txt"
  if [[ -f $ssl/NOTICE ]]; then notice "OpenSSL notice" "$ssl/NOTICE"; fi
  notice "Android NDK $ndk_version" "$ndk/NOTICE"
  notice "LLVM" "$toolchain/NOTICE"
} > "$stage/assets/tdjson-NOTICES.txt"

# Follow tdlib/td example/android/build-tdlib.sh for its JSON interface.
# Build and run the generators once with the host compiler, before switching
# to the NDK and cross-compiling the two supported targets serially.
cmake -S "$td/example/android" -B "$work/host" -G Ninja \
  -DTD_ANDROID_JSON=ON -DTD_GENERATE_SOURCE_FILES=ON -DTD_ENABLE_LTO=OFF \
  -DCMAKE_BUILD_TYPE=Release
cmake --build "$work/host" --parallel "$jobs" --target prepare_cross_compiling
for abi in "${abis[@]}"; do
  case "$abi" in
    arm64-v8a) platform=android-arm64; triple=aarch64-linux-android ;;
    x86_64) platform=android-x86_64; triple=x86_64-linux-android ;;
  esac
  prefix=$work/ssl-$abi
  build=$work/build-$abi
  mkdir -p "$work/openssl-build-$abi" "$stage/jniLibs/$abi"
  (
    cd "$work/openssl-build-$abi"
    export ANDROID_NDK_ROOT=$ndk ANDROID_NDK_HOME=$ndk PATH="$bin:$PATH"
    perl "$ssl/Configure" "$platform" "-D__ANDROID_API__=$api" -fPIC \
      no-shared no-tests no-module --libdir=lib "--prefix=$prefix"
    make -j"$jobs" build_libs
    make -j"$jobs" install_dev
  )
  cmake -S "$td/example/android" -B "$build" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$ndk/build/cmake/android.toolchain.cmake" \
    -DCMAKE_BUILD_TYPE=Release -DANDROID_ABI="$abi" -DANDROID_PLATFORM="android-$api" \
    -DANDROID_STL=c++_static -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON \
    -DTD_ANDROID_JSON=ON -DTD_ENABLE_LTO=OFF \
    -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DOPENSSL_INCLUDE_DIR="$prefix/include" \
    -DOPENSSL_SSL_LIBRARY="$prefix/lib/libssl.a" \
    -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.a" \
    -DZLIB_INCLUDE_DIR="$toolchain/sysroot/usr/include" \
    -DZLIB_LIBRARY="$toolchain/sysroot/usr/lib/$triple/$api/libz.so"
  cmake --build "$build" --parallel "$jobs" --target tdjson
  "$bin/llvm-strip" --strip-unneeded -o "$stage/jniLibs/$abi/libtdjson.so" "$build/td/libtdjson.so"
done
manifest "$stage" > "$stage/.tdlib"
verify_bundle "$stage"
if [[ -d $output ]]; then mv -T -- "$output" "$work/prior"; fi
mv -T -- "$stage" "$output"

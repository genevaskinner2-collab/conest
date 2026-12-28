"""Offline TDLib staging tests using tiny Android NDK shared libraries."""

import hashlib
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("build_tdlib_android.sh")
VERSION = "28.2.13676358"
TARGETS = {"arm64-v8a": "aarch64-linux-android", "x86_64": "x86_64-linux-android"}
API = ("td_create_client_id", "td_send", "td_receive", "td_execute")


def find_ndk():
    for variable in ("ANDROID_HOME", "ANDROID_SDK_ROOT", "ANDROID_NDK_ROOT", "ANDROID_NDK_HOME"):
        if os.environ.get(variable):
            root = Path(os.environ[variable])
            if variable in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
                root = root / "ndk" / VERSION
            properties = root / "source.properties"
            if properties.is_file() and VERSION in properties.read_text():
                return root
    return Path("/opt/android-sdk/ndk") / VERSION


NDK = find_ndk()
BIN = NDK / "toolchains/llvm/prebuilt/linux-x86_64/bin"

# Never fetch, run CMake, or build OpenSSL. Use the actual NDK tools to
# compile small fixtures, then run the real strip, ABI and staging checks.
DRIVER = r'''
git() {
  case "$1" in
    init) mkdir -p "$3/example/android"; echo 'TDLib license' > "$3/LICENSE_1_0.txt" ;;
    -C) if [[ $3 == rev-parse ]]; then echo "$td_revision"; fi ;;
    *) exit 98 ;;
  esac
}
curl() {
  for out; do :; done
  command cp "$FIXTURES/source.tar.gz" "$out"
}
perl() { [[ $1 == */Configure && $3 == '-D__ANDROID_API__=24' && $* == *no-shared* ]]; }
make() { [[ $1 == -j2 ]]; }
cmake() {
  if [[ $1 == --build ]]; then
    [[ $3 == --parallel && $4 == 2 ]] || exit 98
    if [[ $6 == tdjson ]]; then
      mkdir -p "$2/td"
      command cp "$FIXTURES/$abi.so" "$2/td/libtdjson.so"
    fi
  else
    [[ $* == *-DTD_ANDROID_JSON=ON* ]] || exit 98
    if [[ $4 != */host ]]; then
      [[ $* == *-DANDROID_STL=c++_static* && $* == *-DANDROID_PLATFORM=android-24* ]] || exit 98
    fi
  fi
}
source "$0" "$@"
'''


@unittest.skipUnless((BIN / "llvm-readelf").is_file(), "needs the pinned Android NDK")
class AndroidTdlibTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="conest android ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.output = self.root / "tdlib"
        self.env = dict(os.environ, ANDROID_NDK_HOME=str(NDK), FIXTURES=str(self.root))

    def library(self, abi, *, symbols=API, api=24, soname="libtdjson.so", extra=()):
        source = "\n".join(f"void {symbol}(void) {{}}" for symbol in symbols)
        binary = self.root / f"{abi}.so"
        subprocess.run(
            [BIN / f"{TARGETS[abi]}{api}-clang", "-shared", "-fPIC",
             f"-Wl,-soname,{soname}", *extra, "-x", "c", "-", "-o", binary],
            input=source, text=True, check=True,
        )
        return binary

    def execute(self, *args, script=SCRIPT, failure=None):
        result = subprocess.run(
            ["bash", "-c", DRIVER, script, *args],
            env=self.env, capture_output=True, text=True, timeout=15,
        )
        if failure is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(failure, result.stderr)

    def test_api_machine_and_alignment(self):
        for abi in TARGETS:
            with self.subTest(abi=abi):
                binary = self.library(abi)
                self.execute("--verify-library", abi, binary)
                other = next(key for key in TARGETS if key != abi)
                self.execute("--verify-library", other, binary, failure="Incompatible")
                self.library(abi, api=25)
                self.execute("--verify-library", abi, binary, failure="Incompatible")
                self.library(abi, extra=["-Wl,-z,max-page-size=4096"])
                self.execute("--verify-library", abi, binary, failure="Incompatible")

    def test_native_exports_and_dependencies(self):
        abi = "arm64-v8a"
        for symbol in API:
            with self.subTest(symbol=symbol):
                binary = self.library(abi, symbols=[s for s in API if s != symbol])
                self.execute("--verify-library", abi, binary, failure="Incompatible")
        binary = self.library(abi, soname="libforeign.so")
        self.execute("--verify-library", abi, binary, failure="Incompatible")
        dependency = self.root / "libforeign.so"
        binary.rename(dependency)
        binary = self.library(abi, extra=["-Wl,--no-as-needed", dependency])
        self.execute("--verify-library", abi, binary, failure="Incompatible")

    def test_rejects_bad_target_and_wrong_archive_before_building(self):
        self.execute(self.output, "armeabi-v7a", failure="Unsupported")
        (self.root / "source.tar.gz").write_bytes(b"not the pinned OpenSSL source")
        self.execute(self.output, "arm64-v8a", failure="checksum")
        self.assertFalse(self.output.exists())

    def test_complete_bundle_and_partial_failure(self):
        for abi in TARGETS:
            self.library(abi)
        source = SCRIPT.read_text(encoding="utf-8")
        version = re.search(r"^openssl_version=(.+)$", source, re.MULTILINE)[1]
        archive = self.root / "source.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            info = tarfile.TarInfo(f"openssl-{version}/LICENSE.txt")
            data = b"OpenSSL license"
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))

        # In a disposable copy pin only the synthetic archive, keeping the
        # digest comparison and every binary and ABI check unchanged.
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        script = self.root / SCRIPT.name
        script.write_text(re.sub(r"(?m)^openssl_sha256=[a-f0-9]{64}$",
                                 "openssl_sha256=" + digest, source), encoding="utf-8")
        shutil.copyfile(SCRIPT.with_name("build_tdlib.sh"), self.root / "build_tdlib.sh")
        targets = ",".join(TARGETS)
        self.execute(self.output, targets, script=script)
        self.execute("--verify-only", self.output, targets, script=script)
        notices = self.output / "assets/tdjson-NOTICES.txt"
        self.assertIn(b"TDLib license", notices.read_bytes())
        self.assertIn(b"OpenSSL license", notices.read_bytes())
        self.assertIn(b"[LLVM]", notices.read_bytes())

        self.library("x86_64", symbols=API[:-1])
        self.execute(self.output, targets, script=script, failure="Incompatible x86_64")
        self.execute("--verify-only", self.output, targets, script=script)
        self.assertFalse(list(self.root.glob(".tdlib-android.*")))
        notices.write_bytes(b"changed")
        self.execute("--verify-only", self.output, targets, script=script, failure="Stale")


if __name__ == "__main__":
    unittest.main()

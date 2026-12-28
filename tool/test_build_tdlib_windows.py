"""Offline TDLib staging tests. Build tiny PE fixtures, never run a DLL."""

from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("build_tdlib_windows.ps1")
POWERSHELL = SCRIPT.read_text(encoding="utf-8")
STAGER = POWERSHELL.split("$stageTdjson = @'\n", 1)[1].split("\n'@", 1)[0]
TD = re.search(
    r"^COMMIT=([0-9a-f]{40})$",
    SCRIPT.with_name("build_tdlib.sh").read_text(encoding="utf-8"),
    re.MULTILINE,
)[1]
PORTS = re.search(r"\$portsRevision = '([0-9a-f]{40})'", POWERSHELL)[1]
API = ("td_create_client_id", "td_send", "td_receive", "td_execute")
TOOLS = ("clang", "lld-link", "llvm-readobj")


@unittest.skipUnless(all(map(shutil.which, TOOLS)), "requires clang and LLVM tools")
class WindowsTdlibTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="conest td ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.destination = self.root / "portable app"
        self.output = self.destination / "tdjson.dll"
        self.notice = self.destination / "tdjson-NOTICES.txt"
        self.licenses = [self.root / name for name in ("td", "openssl", "zlib")]
        for item in self.licenses:
            item.write_bytes(f"Notice for {item.name}".encode())

    def build(self, source, name="tdjson", extra=(), arch="x86_64"):
        obj = self.root / f"{name}.obj"
        subprocess.run(
            ["clang", "-target", f"{arch}-pc-windows-msvc",
             "-c", "-x", "c", "-", "-o", obj],
            input=source, text=True, check=True,
        )
        dll = self.root / f"{name}.dll"
        subprocess.run(
            ["lld-link", "/dll", "/noentry", "/nodefaultlib",
             f"/out:{dll}", obj, *extra],
            check=True,
        )
        return dll

    def dll(self, exports=API, declaration="", extra=(), arch="x86_64"):
        source = declaration + "\n" + "\n".join(
            f"__declspec(dllexport) void {symbol}(void) {{}}" for symbol in exports
        )
        return self.build(source, extra=extra, arch=arch)

    def stage(self, source=None, *, failure=None):
        args = [sys.executable, "-I", "-", self.destination, TD, PORTS]
        if source is not None:
            args += [source, *self.licenses]
        result = subprocess.run(args, input=STAGER, capture_output=True, text=True)
        if failure is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(failure, result.stderr)

    def test_release_bundle_and_notices_follow_the_actual_dll(self):
        binary = self.dll()
        self.stage(binary)
        self.assertEqual(self.output.read_bytes(), binary.read_bytes())
        self.assertEqual(set(self.destination.iterdir()), {self.output, self.notice})
        text = self.notice.read_text(encoding="utf-8")
        for value in (TD, PORTS, "Notice for td", "Notice for openssl", "Notice for zlib"):
            self.assertIn(value, text)
        self.stage()
        self.output.write_bytes(binary.read_bytes() + b"changed")
        self.stage(failure="stale TDLib")

    def test_rejects_x86_and_missing_or_non_code_exports(self):
        self.stage(self.dll(arch="i686"), failure="AMD64 DLL")
        for name in API:
            with self.subTest(name=name):
                self.stage(self.dll([s for s in API if s != name]), failure=name)
        self.stage(self.dll(API[:-1], "__declspec(dllexport) int td_execute = 1;"),
                   failure="td_execute")
        self.stage(self.dll(API[:-1], extra=["/export:td_execute=proxy.exec"]),
                   failure="td_execute")
        self.assertFalse(self.output.exists())

    def test_system_imports_only(self):
        for name in ("kernel32", "libcrypto-3-x64", "zlib1", "vcruntime140"):
            with self.subTest(name=name):
                provider = self.build("__declspec(dllexport) void dep(void) {}", name)
                client = self.dll(
                    declaration="__declspec(dllimport) void dep(void); void call(void) {dep();}",
                    extra=[provider.with_suffix(".lib")],
                )
                self.stage(client, failure=None if name == "kernel32" else name)

    def test_missing_notice_or_failed_promotion_keeps_the_prior_bundle(self):
        binary = self.dll()
        self.stage(binary)
        previous = self.notice.read_bytes()
        self.licenses[-1].write_bytes(b"")
        self.stage(binary, failure="Empty zlib")
        self.assertEqual(previous, self.notice.read_bytes())
        self.assertEqual(binary.read_bytes(), self.output.read_bytes())

        self.licenses[-1].write_bytes(b"new")
        # A directory can't be replaced by a file, even as root.
        self.output.unlink()
        self.output.mkdir()
        self.stage(binary, failure="tdjson.dll")
        self.assertEqual(previous, self.notice.read_bytes())
        self.assertEqual(set(self.destination.iterdir()), {self.output, self.notice})

    @unittest.skipUnless(shutil.which("pwsh"), "requires PowerShell 7")
    def test_powershell_verify_only_never_builds(self):
        self.stage(self.dll())
        subprocess.run(
            ["pwsh", "-NoProfile", "-File", SCRIPT,
             "-Destination", self.destination, "-VerifyOnly"],
            check=True, timeout=15,
        )


if __name__ == "__main__":
    unittest.main()

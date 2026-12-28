"""Offline TDLib staging tests. Build tiny PE fixtures, never run a DLL."""

from pathlib import Path
import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("build_tdlib_windows.ps1")
POWERSHELL = SCRIPT.read_text(encoding="utf-8")
STAGER = POWERSHELL.split("$stageTdjson = @'\n", 1)[1].split("\n'@", 1)[0]
SELECTOR = POWERSHELL.split("$selectTdToolchain = @'\n", 1)[1].split("\n'@", 1)[0]
TD = re.search(
    r"^COMMIT=([0-9a-f]{40})$",
    SCRIPT.with_name("build_tdlib.sh").read_text(encoding="utf-8"),
    re.MULTILINE,
)[1]
PORTS = re.search(r"\$portsRevision = '([0-9a-f]{40})'", POWERSHELL)[1]
API = ("td_create_client_id", "td_send", "td_receive", "td_execute")
TOOLS = ("clang", "lld-link", "llvm-readobj")


class ToolchainSelectionTest(unittest.TestCase):
    """Run the actual discovery code with synthetic vswhere and CMake replies."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="TD tools ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.finder = self.root / "vswhere.exe"
        self.system = self.root / "cmake.exe"
        self.finder.touch()
        self.system.touch()
        self.instances = []
        self.catalogs = {}
        self.probes = []
        self.tools = {"__name__": "fixture"}
        exec(compile(SELECTOR, "toolchain discovery", "exec"), self.tools)
        self.vs17 = "Visual Studio 17 2022"
        self.vs18 = "Visual Studio 18 2026"

    def instance(self, version, **fields):
        folder = self.root / ("Visual Studio " + version)
        folder.mkdir()
        instance = dict(installationVersion=version, installationPath=str(folder),
                        isComplete=True, isPrerelease=False, isRebootRequired=False)
        instance.update(fields)
        self.instances.append(instance)
        return folder

    def bundled(self, instance):
        exe = instance / "Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe"
        exe.parent.mkdir(parents=True)
        exe.touch()
        return exe

    def offer(self, cmake, *names, **options):
        self.catalogs[cmake] = {"generators": [
            {"name": name, "platformSupport": True, **options} for name in names]}

    def probe(self, argv, **kwargs):
        program = Path(argv[0])
        self.probes.append(program)
        self.assertTrue(kwargs["check"])
        self.assertLessEqual(kwargs["timeout"], 30)
        if program == self.finder:
            self.assertIn("Microsoft.VisualStudio.Component.VC.Tools.x86.x64", argv)
            self.assertIn("Microsoft.Component.MSBuild", argv)
            self.assertNotIn("-latest", argv)
            value = self.instances
        else:
            self.assertEqual(argv[1:], ["-E", "capabilities"])
            value = self.catalogs[program]
            if isinstance(value, Exception):
                raise value
        # Handle a UTF-8 byte-order marker from native Windows utilities.
        return subprocess.CompletedProcess(argv, 0, stdout=json.dumps(value).encode("utf-8-sig"))

    def select(self):
        with patch.object(subprocess, "run", side_effect=self.probe):
            return self.tools["select"](self.finder, self.system)

    def test_vs2026_only_uses_bundled_cmake_with_older_system_generator(self):
        instance = self.instance("18.3.10000.23")
        bundled = self.bundled(instance)
        self.offer(self.system, self.vs17)
        self.offer(bundled, self.vs18, self.vs17, supportedPlatforms=["Win32", "x64"])
        self.assertEqual(self.select(), dict(cmake=str(bundled), generator=self.vs18,
                                             instance=str(instance)))
        self.assertEqual(self.probes, [self.finder, bundled])

    def test_path_cmake_is_supported_without_the_bundled_component(self):
        instance = self.instance("17.14.10000.1")
        self.offer(self.system, self.vs17, self.vs18)
        self.assertEqual(self.select(), dict(cmake=str(self.system), generator=self.vs17,
                                             instance=str(instance)))

    def test_newest_usable_instance_matches_the_actual_generator_list(self):
        self.instance("18.0.10000.1")
        older = self.instance("17.15.10000.1")
        self.instance("18.20.10000.1", isPrerelease=True)
        self.instance("18.21.10000.1", isComplete=False)
        self.instance("18.22.10000.1", isRebootRequired=True)
        newer = self.instance("18.10.10000.1")
        self.instance("18.9.10000.1")
        self.offer(self.system, self.vs17)
        self.assertEqual(self.select()["instance"], str(older))
        self.assertEqual(self.probes.count(self.system), 1)
        self.offer(self.system, self.vs18, self.vs17)
        self.assertEqual(self.select()["instance"], str(newer))

    def test_broken_bundled_cmake_can_use_supported_standalone(self):
        bundled = self.bundled(self.instance("18.0.10000.1"))
        self.catalogs[bundled] = subprocess.TimeoutExpired("synthetic", 30)
        self.offer(self.system, self.vs18)
        self.assertEqual(self.select()["cmake"], str(self.system))

    def test_missing_or_mismatched_tools_fail_before_dependency_install(self):
        with self.assertRaisesRegex(ValueError, "MSBuild"):
            self.select()
        self.instance("18.0.10000.1")
        for options in [dict(platformSupport=False), dict(supportedPlatforms=["ARM64"])]:
            self.offer(self.system, self.vs18, **options)
            with self.assertRaisesRegex(ValueError, "x64 CMake"):
                self.select()
        self.offer(self.system, self.vs17)
        with self.assertRaisesRegex(ValueError, "4.2"):
            self.select()
        self.finder.unlink()
        with self.assertRaisesRegex(ValueError, "vswhere"):
            self.select()

    def test_same_instance_binds_dependencies_configure_and_release_output(self):
        self.assertLess(POWERSHELL.index("if ($VerifyOnly)"), POWERSHELL.index("$selectTdToolchain ="))
        self.assertLess(POWERSHELL.index("$env:VCPKG_VISUAL_STUDIO_PATH = $instance"),
                        POWERSHELL.index("Invoke-TdBuildCommand $tool @("))
        self.assertEqual(POWERSHELL.count("Invoke-TdBuildCommand $cmake @("), 2)
        for option in ("'-G', $toolchain.generator, '-A', 'x64'",
                       '"-DCMAKE_GENERATOR_INSTANCE=$instance"',
                       "'-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded'",
                       "'--config', 'Release', '--target', 'tdjson'",
                       '"$build/Release/tdjson.dll"'):
            self.assertIn(option, POWERSHELL)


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

#Requires -Version 7.0
# pwsh -NoProfile -File tool/build_tdlib_windows.ps1 -Destination <bundle>
# Requires x64 Windows, VS 2022 or 2026 C++, CMake, Git, Python 3.11+ and LLVM.
# The build follows https://tdlib.github.io/td/build.html with static inputs
# so the portable client doesn't depend on a vcpkg installation or its PATH.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Destination,
    [switch]$VerifyOnly
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)

# One TDLib revision for both desktop packages.
$linux = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'build_tdlib.sh') -Raw
$tdRevision = [regex]::Match($linux, '(?m)^COMMIT=([0-9a-f]{40})\r?$').Groups[1].Value
if (-not $tdRevision) { throw 'Missing TDLib source pin' }

# https://github.com/microsoft/vcpkg/releases/tag/2026.10.16
# https://github.com/microsoft/vcpkg-tool/releases/tag/2026-09-26
$portsRevision = '9eec002df1cd109f8f104cd966a763daf9751489'
$toolTag = '2026-09-26'
$toolSha256 = '2a4ae1467b9e797964c60c919d057b9e5dc1ec03f4b9632c1150026db25201f2'

function Invoke-TdBuildCommand([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program failed with exit code $LASTEXITCODE" }
}

function Get-TdPinnedSource([string]$Directory, [string]$Repository, [string]$Revision) {
    Invoke-TdBuildCommand 'git' @('init', '--quiet', $Directory)
    Invoke-TdBuildCommand 'git' @('-C', $Directory, 'fetch', '--quiet', '--depth=1', $Repository, $Revision)
    Invoke-TdBuildCommand 'git' @('-C', $Directory, '-c', 'core.autocrlf=false', 'checkout', '--quiet', '--detach', 'FETCH_HEAD')
    $actual = Invoke-TdBuildCommand 'git' @('-C', $Directory, 'rev-parse', 'HEAD')
    if ($actual -cne $Revision) { throw "Unexpected source revision for $Repository" }
}

# Use the same non-executing PE check in Windows packaging and offline CI.
$stageTdjson = @'
from pathlib import Path
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile

REQUIRED = {"td_create_client_id", "td_send", "td_receive", "td_execute"}
# Only OS imports. Unexpected shared OpenSSL, zlib, or CRT dependencies would
# otherwise resolve on a build host and fail on a clean Windows installation.
SYSTEM = set("""
advapi32 bcrypt crypt32 cryptbase dbghelp dnsapi gdi32 iphlpapi kernel32
kernelbase mswsock ncrypt normaliz ntdll ole32 oleaut32 psapi rpcrt4
secur32 shell32 shlwapi user32 userenv version winhttp winmm ws2_32
""".split())


def inspect(dll):
    result = subprocess.run(
        ["llvm-readobj", "--file-headers", "--sections", "--coff-exports",
         "--coff-imports", str(dll)],
        capture_output=True, text=True, errors="replace", check=True,
    )
    report = result.stdout
    if result.stderr.strip() or not all(item in report for item in (
        "Format: COFF-x86-64\n", "Machine: IMAGE_FILE_MACHINE_AMD64 ",
        "Magic: 0x20B\n", "IMAGE_FILE_DLL ", "IMAGE_FILE_EXECUTABLE_IMAGE ",
        "DelayImportDescriptorRVA: 0x0\n",
    )):
        raise ValueError("Expected a complete PE32+ AMD64 DLL without delayed imports")

    def blocks(kind):
        return re.findall(r"^ *" + kind + r" \{(.*?)^ *\}", report, re.M | re.S)

    def number(block, key):
        value = re.search(r"^ *" + key + r": (\S+)$", block, re.M)
        return int(value[1], 0) if value else 0

    def name(block):
        match = re.search(r"^ *Name: (.+)$", block, re.M)
        return match[1] if match else ""

    code = []
    for section in blocks("Section"):
        if "IMAGE_SCN_MEM_EXECUTE " in section:
            start = number(section, "VirtualAddress")
            size = min(number(section, "VirtualSize"), number(section, "RawDataSize"))
            code.append(range(start, start + size))
    missing = REQUIRED - {
        name(item) for item in blocks("Export")
        if "ForwardedTo:" not in item and any(number(item, "RVA") in area for area in code)
    }
    if missing:
        raise ValueError(f"Missing native TDLib function(s): {sorted(missing)}")
    imports = blocks("Import")
    if number(report, "ImportTableRVA") and not imports:
        raise ValueError("Unreadable import table")
    for item in imports:
        library = name(item).lower()
        if not (library.endswith(".dll") and library[:-4] in SYSTEM or
                re.fullmatch(r"(?:api|ext)-ms-win-[a-z0-9-]+\.dll", library)):
            raise ValueError(f"Unexpected TDLib dependency: {library}")


def provenance(dll, td, ports):
    with dll.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    return (f"tdjson.dll SHA256 {digest}\n"
            f"TDLib https://github.com/tdlib/td/tree/{td}\n"
            f"Dependencies https://github.com/microsoft/vcpkg/tree/{ports}\n").encode()


def package(destination, td, ports, *inputs):
    notice = "tdjson-NOTICES.txt"
    components = ["TDLib", "OpenSSL", "zlib"]
    if not inputs:
        dll = destination / "tdjson.dll"
        inspect(dll)
        text = (destination / notice).read_bytes()
        prefix = provenance(dll, td, ports)
        remaining = text[len(prefix):]
        for part in components:
            body, marker, remaining = remaining.partition(f"\n[{part}]\n".encode())
            if not marker or (part != components[0] and not body.strip()):
                raise ValueError(f"Incomplete TDLib distribution notices near {part}")
        if not text.startswith(prefix) or not remaining.strip():
            raise ValueError("Missing or stale TDLib distribution notices")
        return

    source, *licenses = inputs
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination) as folder:
        stage = Path(folder)
        dll = stage / "tdjson.dll"
        shutil.copyfile(source, dll)
        inspect(dll)
        with (stage / notice).open("wb") as stream:
            stream.write(provenance(dll, td, ports))
            for part, path in zip(components, licenses, strict=True):
                text = Path(path).read_bytes()
                if not text.strip():
                    raise ValueError(f"Empty {part} distribution notice")
                stream.write(f"\n[{part}]\n".encode() + text + b"\n")

        # An in-use DLL can fail to replace on Windows. Restore its notices.
        previous = destination / notice
        backup = stage / "prior"
        if previous.exists():
            shutil.copyfile(previous, backup)
        os.replace(stage / notice, previous)
        try:
            os.replace(dll, destination / dll.name)
        except OSError:
            if backup.exists():
                os.replace(backup, previous)
            else:
                previous.unlink()
            raise


if __name__ == "__main__":
    package(Path(sys.argv[1]), *sys.argv[2:])
'@

function Install-TdBundle([string[]]$Inputs) {
    $stageTdjson | & python -I - $Destination $tdRevision $portsRevision @Inputs
    if ($LASTEXITCODE -ne 0) { throw 'TDLib bundle verification failed' }
}

if ($VerifyOnly) {
    Install-TdBundle @()
    return
}

if (-not $IsWindows -or [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw 'Build TDLib on a Windows x64 runner'
}
# CMake can advertise VS 2022 even when only VS 2026 is installed. Match
# actual VC + MSBuild instances with a generator that can target x64.
# See github.com/microsoft/vswhere/wiki/Find-VC and cmake -E capabilities.
$selectTdToolchain = @'
from pathlib import Path
import json
import os
import re
import shutil
import subprocess
import sys


def query(executable, *args):
    output = subprocess.run([str(executable), *args], check=True, timeout=30,
                            capture_output=True).stdout
    return json.loads(output.decode('utf-8-sig'))


def select(vswhere, system_cmake):
    if not vswhere.is_file():
        raise ValueError('Visual Studio Installer vswhere.exe is required')
    instances = query(vswhere, '-products', '*', '-requires',
                      'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
                      'Microsoft.Component.MSBuild', '-format', 'json', '-utf8', '-nologo')
    generators = {17: 'Visual Studio 17 2022', 18: 'Visual Studio 18 2026'}
    available = []
    for item in instances:
        version = item.get('installationVersion', '')
        if (not re.fullmatch(r'(?:17|18)(?:\.[0-9]+){3}', version)
                or not item.get('isComplete') or item.get('isPrerelease')
                or item.get('isRebootRequired')):
            continue
        location = Path(item.get('installationPath', ''))
        if location.is_absolute() and location.is_dir() and ',' not in str(location):
            available.append((tuple(map(int, version.split('.'))), location))
    if not available:
        raise ValueError('Install VS 2022 or 2026 with MSBuild and x64 C++ tools')

    capabilities = {}
    for version, location in sorted(available, reverse=True):
        generator = generators[version[0]]
        # Flutter may have used its VS-bundled CMake while PATH points
        # to an older standalone CMake without the VS 2026 generator.
        bundled = location / 'Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe'
        for cmake in (bundled, system_cmake):
            if not cmake or not cmake.is_file():
                continue
            if cmake not in capabilities:
                try:
                    entries = query(cmake, '-E', 'capabilities')['generators']
                    capabilities[cmake] = {
                        g['name'] for g in entries if g.get('platformSupport') is True
                        and 'x64' in g.get('supportedPlatforms', ['x64'])
                    }
                except (OSError, ValueError, KeyError, subprocess.SubprocessError):
                    capabilities[cmake] = set()
            if generator in capabilities[cmake]:
                return dict(cmake=str(cmake), generator=generator, instance=str(location))
    raise ValueError('No matching x64 CMake generator. VS 2026 requires CMake 4.2+, '
                     'VS 2022 requires CMake 3.21+')


if __name__ == '__main__':
    if sys.version_info < (3, 11):
        sys.exit('TDLib requires Python 3.11 or newer')
    for program in ('git.exe', 'llvm-readobj.exe'):
        if not shutil.which(program):
            sys.exit(f'TDLib requires {program} on PATH')
    finder = Path(os.environ['ProgramFiles(x86)']) / 'Microsoft Visual Studio/Installer/vswhere.exe'
    system = shutil.which('cmake.exe')
    try:
        print(json.dumps(select(finder, Path(system) if system else None)))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'TDLib toolchain discovery failed: {error}')
'@
$selection = $selectTdToolchain | & python -I -
if ($LASTEXITCODE -ne 0) { throw 'No supported Windows TDLib build toolchain' }
$toolchain = $selection | ConvertFrom-Json
$cmake = $toolchain.cmake
$instance = $toolchain.instance
$env:VCPKG_VISUAL_STUDIO_PATH = $instance
Write-Host "TDLib generator $($toolchain.generator) x64, CMake $cmake"
$base = $env:RUNNER_TEMP
if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
$root = Join-Path $base ('ctd-' + [System.IO.Path]::GetRandomFileName())
$source = Join-Path $root 'td'
$ports = Join-Path $root 'vcpkg'
$build = Join-Path $root 'b'
$tool = Join-Path $ports 'vcpkg.exe'
$installed = Join-Path $ports 'installed/x64-windows-static'
$null = New-Item -ItemType Directory -Path $root
try {
    Get-TdPinnedSource $source 'https://github.com/tdlib/td.git' $tdRevision
    Get-TdPinnedSource $ports 'https://github.com/microsoft/vcpkg.git' $portsRevision
    # Verify the official bootstrap executable before its first invocation.
    Invoke-WebRequest -Uri "https://github.com/microsoft/vcpkg-tool/releases/download/$toolTag/vcpkg.exe" -OutFile $tool
    if ((Get-FileHash -LiteralPath $tool -Algorithm SHA256).Hash -ne $toolSha256) {
        throw 'Unexpected vcpkg executable digest'
    }

    $env:VCPKG_ROOT = $ports
    $env:VCPKG_DISABLE_METRICS = '1'
    $env:VCPKG_BINARY_SOURCES = 'clear'
    $env:VCPKG_OVERLAY_PORTS = $null
    $env:VCPKG_OVERLAY_TRIPLETS = $null
    Invoke-TdBuildCommand $tool @(
        'install', '--classic', '--clean-after-build', '--host-triplet=x64-windows',
        'gperf:x64-windows', 'openssl:x64-windows-static', 'zlib:x64-windows-static'
    )

    $env:PATH = (Join-Path $ports 'installed/x64-windows/tools/gperf') + ';' + $env:PATH
    Invoke-TdBuildCommand $cmake @(
        '-S', $source, '-B', $build, '-G', $toolchain.generator, '-A', 'x64',
        "-DCMAKE_GENERATOR_INSTANCE=$instance",
        "-DCMAKE_TOOLCHAIN_FILE=$ports/scripts/buildsystems/vcpkg.cmake",
        '-DVCPKG_MANIFEST_MODE=OFF', '-DVCPKG_TARGET_TRIPLET=x64-windows-static',
        '-DVCPKG_HOST_TRIPLET=x64-windows', '-DCMAKE_POLICY_DEFAULT_CMP0091=NEW',
        "-DOPENSSL_ROOT_DIR=$installed", "-DZLIB_ROOT=$installed",
        '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded', '-DOPENSSL_USE_STATIC_LIBS=TRUE',
        '-DOPENSSL_MSVC_STATIC_RT=TRUE', '-DCMAKE_DISABLE_FIND_PACKAGE_Crc32c=TRUE',
        '-DTD_ENABLE_LTO=OFF'
    )
    Invoke-TdBuildCommand $cmake @(
        '--build', $build, '--config', 'Release', '--target', 'tdjson', '--parallel', '2'
    )
    Install-TdBundle @(
        "$build/Release/tdjson.dll", "$source/LICENSE_1_0.txt",
        "$installed/share/openssl/copyright", "$installed/share/zlib/copyright"
    )
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}

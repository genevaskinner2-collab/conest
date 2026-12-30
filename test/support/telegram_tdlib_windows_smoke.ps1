# Run in a fresh x64 PowerShell process on a verified Windows package.
# Only the native JSON library is exercised. No TDLib parameters or account.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Library,
    [Parameter(Mandatory = $true)][string]$Sha256
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([IntPtr]::Size -ne 8 -or
    $Library -notmatch '\A[A-Za-z]:\\(?:[^:\x00-\x1f]+\\)?tdjson\.dll\z' -or
    $Sha256 -notmatch '\A[0-9a-f]{64}\z' -or
    ('ConestTdSmoke' -as [type])) {
    throw 'Expected a fresh x64 process and a verified local tdjson.dll'
}

$source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\tool\build_tdlib.sh'))
$version = [regex]::Match($source, '(?m)^VERSION=(\d+\.\d+\.\d+)\r?$').Groups[1].Value
$revision = [regex]::Match($source, '(?m)^COMMIT=([0-9a-f]{40})\r?$').Groups[1].Value
$dll = Get-Item -LiteralPath $Library
if (!$version -or !$revision -or $dll.PSIsContainer -or
    ($dll.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Missing TDLib package or source pin'
}
$notice = Join-Path $dll.DirectoryName 'tdjson-NOTICES.txt'
$lines = @(Get-Content -LiteralPath $notice -TotalCount 2)
if ($lines.Count -ne 2 -or $lines[0] -ine "tdjson.dll SHA256 $Sha256" -or
    $lines[1] -cne "TDLib https://github.com/tdlib/td/tree/$revision") {
    throw 'TDLib package notices do not match the candidate'
}

# Keep the file read-only through verification and loading. Only Windows
# system dependencies are expected, as enforced by the package verifier.
$guard = [IO.File]::Open($dll.FullName, 'Open', 'Read', 'Read')
try {
    if ((Get-FileHash -InputStream $guard -Algorithm SHA256).Hash -ine $Sha256) {
        throw 'TDLib package digest mismatch'
    }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class ConestTdSmoke {
    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Ansi)]
    static extern IntPtr GetProcAddress(IntPtr library, string name);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    delegate int CreateClient();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl, CharSet = CharSet.Ansi)]
    delegate void SendRequest(int id, string request);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    delegate IntPtr ReceiveReply(double timeout);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl, CharSet = CharSet.Ansi)]
    delegate IntPtr ExecuteRequest(string request);

    static CreateClient create;
    static SendRequest send;
    static ReceiveReply receive;

    static Delegate Bind(IntPtr module, string name, Type type) {
        IntPtr symbol = GetProcAddress(module, name);
        if (symbol == IntPtr.Zero) throw new EntryPointNotFoundException(name);
        return Marshal.GetDelegateForFunctionPointer(symbol, type);
    }
    public static string Load(string absolutePath) {
        IntPtr module = LoadLibraryExW(absolutePath, IntPtr.Zero, 0x800);
        if (module == IntPtr.Zero) throw new DllNotFoundException("TDLib");
        create = (CreateClient)Bind(module, "td_create_client_id", typeof(CreateClient));
        send = (SendRequest)Bind(module, "td_send", typeof(SendRequest));
        receive = (ReceiveReply)Bind(module, "td_receive", typeof(ReceiveReply));
        ExecuteRequest execute = (ExecuteRequest)Bind(module, "td_execute", typeof(ExecuteRequest));
        return Marshal.PtrToStringAnsi(execute(
            "{\"@type\":\"setLogVerbosityLevel\",\"new_verbosity_level\":0}"));
    }
    public static int Create() { return create(); }
    public static void Send(int id, string request) { send(id, request); }
    public static string Receive() { return Marshal.PtrToStringAnsi(receive(0.25)); }
}
'@
    $quiet = ConvertFrom-Json -InputObject ([ConestTdSmoke]::Load($dll.FullName))
    if ($quiet.'@type' -cne 'ok') { throw 'TDLib logging setup failed' }
} finally {
    $guard.Dispose()
}

$active = [Collections.Generic.HashSet[int]]::new()
$seen = [Collections.Generic.HashSet[int]]::new()

function Read-TdReply([int]$ClientId, [string]$Tag) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.ElapsedMilliseconds -lt 10000) {
        $raw = [ConestTdSmoke]::Receive()
        if (!$raw) { continue }
        $event = ConvertFrom-Json -InputObject $raw
        $id = [int]$event.'@client_id'
        if (!$active.Contains($id)) { throw 'Unexpected TDLib client' }
        $extra = $event.PSObject.Properties['@extra']
        if ($null -ne $extra) {
            if ($id -ne $ClientId -or $extra.Value -cne $Tag) {
                throw 'Misdirected TDLib reply'
            }
            if ($Tag -cne 'close') { return $event }
            if ($event.'@type' -cne 'ok') { throw 'TDLib refused shutdown' }
        } elseif ($event.'@type' -ceq 'updateAuthorizationState' -and
                  $event.authorization_state.'@type' -ceq 'authorizationStateClosed') {
            if ($Tag -cne 'close' -or $id -ne $ClientId) {
                throw 'Unexpected TDLib closure'
            }
            [void]$active.Remove($ClientId)
            return
        }
    }
    throw 'TDLib did not acknowledge the request'
}

function Test-TdClient([switch]$Overlap) {
    $client = [ConestTdSmoke]::Create()
    if ($client -le 0 -or !$seen.Add($client)) { throw 'Invalid TDLib client ID' }
    [void]$active.Add($client)
    try {
        [ConestTdSmoke]::Send($client, '{"@type":"getOption","name":"version","@extra":"version"}')
        $answer = Read-TdReply $client 'version'
        if ($answer.'@type' -cne 'optionValueString' -or $answer.value -cne $version) {
            throw 'Unexpected TDLib version'
        }
        if ($Overlap) { Test-TdClient }
        [ConestTdSmoke]::Send($client, '{"@type":"getAuthorizationState","@extra":"state"}')
        $state = Read-TdReply $client 'state'
        if ($state.'@type' -cne 'authorizationStateWaitTdlibParameters') {
            throw 'TDLib client lost its pre-login state'
        }
    } finally {
        [ConestTdSmoke]::Send($client, '{"@type":"close","@extra":"close"}')
        Read-TdReply $client 'close'
    }
}

Test-TdClient -Overlap
Test-TdClient
if ($active.Count -ne 0 -or $seen.Count -ne 3) { throw 'TDLib lifecycle incomplete' }
Write-Output "TDLib $version native library passed pre-login, shutdown and restart"

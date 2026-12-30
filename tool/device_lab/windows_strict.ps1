# Windows PowerShell 5.1. The private adapter leases one interactive user
# and verifies the entire extracted package before granting this trial.
[CmdletBinding()]
param([string]$TrialDigest, [string]$LaunchDigest, [string]$ScriptDigest,
      [switch]$Preflight, [switch]$Cleanup)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$handles = [Collections.Generic.List[IO.Stream]]::new()

function Get-TextDigest([string]$Value) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        ([BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes($Value)))).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

# The adapter already checked independent file IDs. Recheck all ancestors
# before opening any launch input. Keep the executable and sidecars open
# without write/delete sharing through registration and the start request.
function Assert-TrialPath([string]$Path) {
    if ($Path -cnotmatch '^[A-Za-z]:\\[^:]+$' -or [IO.Path]::GetFullPath($Path) -cne $Path) {
        throw 'Invalid trial path'
    }
    while ($Path) {
        if ([IO.File]::GetAttributes($Path) -band 0x00441440) { throw 'Unsupported trial path' }
        $Path = [IO.Path]::GetDirectoryName($Path)
    }
}

function Get-TrialHash([string]$Path, [long]$Limit, [switch]$Hold) {
    Assert-TrialPath $Path
    $file = Get-Item -LiteralPath $Path
    if ($file.PSIsContainer -or $file.LinkType -or $file.Length -lt 1 -or $file.Length -gt $Limit) {
        throw 'Invalid trial file'
    }
    $stream = [IO.File]::OpenRead($Path)
    try {
        if ($stream.Length -ne $file.Length) { throw 'Changed file' }
        (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant()
    } finally {
        if ($Hold) { $handles.Add($stream) } else { $stream.Dispose() }
    }
}

function Assert-FreshProfile {
    $profileRoot = Join-Path $root 'conest_data'
    Assert-TrialPath $profileRoot
    $marker = Join-Path $profileRoot 'conest_storage_profile.json'
    if ((Get-TrialHash $marker 109) -cne 'd20a0fe403ad2fdb55ac3bd2540544c2cc01d62aa2ed7ba3a96397fb2a35ae0d') {
        throw 'Missing portable trial marker'
    }
    $expectsFixture = !$Preflight -and ($launch -cmatch ' --debug-existing-matrix ' -or
        $launch -cmatch ' --debug-existing-carriers=(?:[a-z]+,)*email(?:,| )')
    foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($profileRoot)) {
        if ($entry -ceq $marker) { continue }
        if (!$expectsFixture -or $entry -cne (Join-Path $profileRoot 'conest-debug-accounts.json')) {
            throw 'Unexpected profile state'
        }
        Assert-TrialPath $entry
        # The app consumes the private fixture. Never open it here.
        $fixture = Get-Item -LiteralPath $entry
        if ($fixture.PSIsContainer -or $fixture.LinkType -or $fixture.Length -lt 1 -or $fixture.Length -gt 4096) {
            throw 'Invalid fixture'
        }
        $expectsFixture = $false
    }
    if ($expectsFixture) { throw 'Missing staged input' }
    foreach ($suffix in @('', '.invite', '.email')) {
        if (Test-Path -LiteralPath ($report + $suffix)) { throw 'Stale report' }
    }
}

function Get-TrialTask {
    try {
        $task = Get-ScheduledTask -TaskPath '\' -TaskName $name
    } catch {
        if ($_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*') { return }
        throw
    }
    if ($task.TaskName -cne $name -or $task.TaskPath -ne '\' -or
        $task.Description -cne $description -or $task.Actions.Count -ne 1 -or
        $task.Actions[0].Execute -cne $exe -or $task.Actions[0].Arguments -cne $launch -or
        !(Test-TrialPrincipal $task.Principal.UserId) -or
        $task.Principal.LogonType -ne 'Interactive' -or $task.Principal.RunLevel -ne 'Limited' -or
        $task.Triggers) {
        throw 'Unexpected task'
    }
    return $task
}

# Task Scheduler can return a local account name instead of the SID.
# Resolve either spelling and bind the result to the enrolled identity.
function Test-TrialPrincipal([string]$Id) {
    if ($Id -ceq $sid) { return $true }
    if (!$Id -or ($Id -ine $identity.Name -and $Id -ine $env:USERNAME)) { return $false }
    $account = [Security.Principal.NTAccount]::new($Id)
    return ($account.Translate([Security.Principal.SecurityIdentifier]).Value -ceq $sid)
}

function Invoke-Trial {
    foreach ($pin in @($TrialDigest, $LaunchDigest, $ScriptDigest)) {
        if ($pin -cnotmatch '^[0-9a-f]{64}$') { throw 'Missing approval' }
    }
    $name = Split-Path -Leaf $PSScriptRoot
    $trialDirectory = Join-Path $env:USERPROFILE "conest-lab\$name"
    $arguments = Join-Path $trialDirectory 'launch.args'
    if ($name -cnotmatch '^ConestLab-[0-9]+-[0-9]+-[0-9]+$' -or
        $PSCommandPath -ine (Join-Path $trialDirectory 'lab-task.ps1') -or
        (Get-TrialHash $PSCommandPath 65536 -Hold) -cne $ScriptDigest -or
        (Get-TrialHash $arguments 65536 -Hold) -cne $LaunchDigest) { throw 'Approval mismatch' }
    $lines = [IO.File]::ReadAllLines($arguments, $utf8)
    if ($lines.Count -ne 2) { throw 'Invalid launch' }
    $exe, $launch = $lines
    $root = [IO.Path]::GetDirectoryName($exe)
    $report = Join-Path $root "$name.json"
    if ($exe -cne (Join-Path $root 'conest.exe') -or
        $launch -cnotmatch '^--debug-run=[a-z]+ --debug-name=lab-windows ' -or
        $launch -cnotmatch ' --debug-existing-accounts-only ' -or
        $launch -cmatch ' --debug-(email|matrix|carriers|chatmail)=' -or
        !$launch.EndsWith((' --debug-report="' + $report + '" --debug-exit'), [StringComparison]::Ordinal)) {
        throw 'Invalid lab arguments'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $sid = $identity.User.Value
    $runner = Get-TrialHash $exe 201326592 -Hold
    $app = Get-TrialHash (Join-Path $root 'data\app.so') 201326592 -Hold
    $native = Get-TrialHash (Join-Path $root 'conest_native.dll') 201326592 -Hold
    $binding = @('conest-windows-trial-v1', $sid, $root, $runner, $app, $native, '') -join "`n"
    if ((Get-TextDigest $binding) -cne $TrialDigest) { throw 'Trial mismatch' }
    # A previous SSH call may have timed out while registration was still
    # in flight. Refuse concurrent cleanup and retain the recovery inputs.
    $handles.Add([IO.FileStream]::new((Join-Path $trialDirectory 'scheduler.lock'),
        [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None,
        1, [IO.FileOptions]::DeleteOnClose))
    $prefix = "$TrialDigest/$LaunchDigest/$ScriptDigest/"
    $description = $prefix + [Guid]::NewGuid().ToString('N')
    $receipt = Join-Path $trialDirectory 'registered'
    if ($Cleanup -and (Test-Path -LiteralPath $receipt)) {
        $digest = Get-TrialHash $receipt 227
        $description = [IO.File]::ReadAllText($receipt, $utf8)
        if ($description.Length -ne 227 -or !$description.StartsWith($prefix, [StringComparison]::Ordinal) -or
            $description.Substring($prefix.Length) -cnotmatch '^[a-f0-9]{32}$' -or
            (Get-TextDigest $description) -cne $digest) { throw 'Unknown receipt' }
    }
    $task = Get-TrialTask
    if ($Cleanup) {
        if ($null -ne $task) {
            if ((Get-TrialHash $receipt 227) -cne (Get-TextDigest $description)) { throw 'Missing receipt' }
            if ($task.State -in 'Queued', 'Running') {
                Stop-ScheduledTask -InputObject $task
                for ($i = 0; $i -lt 20; $i++) {
                    Start-Sleep -Milliseconds 250
                    $task = Get-TrialTask
                    if ($null -eq $task -or $task.State -eq 'Ready') { break }
                }
            }
            if ($null -ne $task) {
                if ($task.State -ne 'Ready') { throw 'Task did not stop' }
                Unregister-ScheduledTask -InputObject $task -Confirm:$false
                if ($null -ne (Get-TrialTask)) { throw 'Task still registered' }
            }
        }
        if (Test-Path -LiteralPath $receipt) {
            if ((Get-TrialHash $receipt 227) -cne (Get-TextDigest $description)) { throw 'Unknown receipt' }
            [IO.File]::Delete($receipt)
        }
        return
    }
    if ($null -ne $task -or (Test-Path -LiteralPath $receipt)) { throw 'Stale registration' }
    Assert-FreshProfile
    if ($Preflight) { return }
    $a = New-ScheduledTaskAction -Execute $exe -Argument $launch
    $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    $p = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited
    # Persist the unique ownership token first. A disconnect at registration
    # can then be recovered whether or not Task Scheduler accepted it.
    $handle = [IO.File]::Open($receipt, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = $utf8.GetBytes($description)
        $handle.Write($bytes, 0, $bytes.Length)
        $handle.Flush($true)
    } finally { $handle.Dispose() }
    Register-ScheduledTask -TaskPath '\' -TaskName $name -Description $description -Action $a -Settings $s -Principal $p | Out-Null
    $task = Get-TrialTask
    if ($null -eq $task -or $task.State -ne 'Ready') { throw 'Unexpected registration' }
    Start-ScheduledTask -InputObject $task
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 250
        $task = Get-TrialTask
        if ($null -ne $task -and $task.State -eq 'Running') { return }
    }
    throw 'Task did not start'
}

try {
    Invoke-Trial
} catch {
    [Console]::Error.WriteLine('Windows trial validation or scheduling failed.')
    exit 1
} finally {
    foreach ($handle in $handles) { $handle.Dispose() }
}

# Windows PowerShell 5.1 x64. One fresh process per phase. -SelfTest
# requires no trial inputs. The private adapter authenticates BOTH hashes
# independently and checks this script before invocation. Never derive an
# approval from a file presented by the trial. Use exclusive local NTFS,
# a dedicated non-admin desktop and independently monitored isolation of
# inbound and outbound traffic for the entire tree, even on disconnect.
# A Windows job controls lifetime only. It cannot provide network isolation.
#
# The adapter verifies inner ZIPs with desktop_rollback.package_inventory
# and each capture with windows_qualification.collect. Pass the original
# stage plan, its digest, and the verified prelaunch collector output.
# Stage schema 2 uses baseline.inventory.json from this evidence directory.
# For restart reuse that stage plan and upgrade.inventory.json. Verify
# each receipt before authorizing the next phase. Always recheck archive
# and baseline after stopping, including failed attempts. Only the private
# adapter can qualify all three startups with verify(require_exact=True).
[CmdletBinding()]
param([string]$PlanPath, [string]$PlanSha256, [string]$ContainmentPath, [string]$ContainmentSha256,
      [switch]$SelfTest)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$locks = [Collections.Generic.List[IDisposable]]::new()

function Assert-PlainPath([string]$Path) {
    if ($Path -cnotmatch '\A[A-Za-z]:\\[^:\x00-\x1f<>"|?*]+\z' -or
        $Path.Length -gt 259 -or [IO.Path]::GetFullPath($Path) -cne $Path -or
        $Path -match '[. ](?:\\|$)') { throw 'Invalid trial path' }
    $volume = [IO.DriveInfo]::new($Path.Substring(0, 3))
    if ($volume.DriveType -ne 'Fixed' -or $volume.DriveFormat -ne 'NTFS') { throw 'Nonlocal input' }
    while ($Path) {
        if ([IO.File]::GetAttributes($Path) -band 0x00441440) { throw 'Unsupported path' }
        $Path = [IO.Path]::GetDirectoryName($Path)
    }
}

function Assert-Private([string]$Path) {
    $acl = [IO.Directory]::GetAccessControl($Path)
    $kind = [Security.Principal.SecurityIdentifier]
    if ($acl.GetOwner($kind).Value -cne $plan.sid) { throw 'Unexpected owner' }
    $owned = $false
    foreach ($rule in $acl.GetAccessRules($true, $true, $kind)) {
        if ($rule.AccessControlType -ne 'Allow') { continue }
        $id = $rule.IdentityReference.Value
        if ($id -notin @($plan.sid, 'S-1-5-18', 'S-1-5-32-544')) { throw 'Shared directory' }
        if ($id -eq $plan.sid) { $owned = $true }
    }
    if (!$owned) { throw 'Missing access' }
}

function Open-Input([string]$Path, [int]$Limit) {
    Assert-PlainPath $Path
    $stream = [IO.File]::OpenRead($Path)
    $locks.Add($stream)
    if ($stream.Length -lt 1 -or $stream.Length -gt $Limit -or (Get-Item -LiteralPath $Path).LinkType) {
        throw 'Unsupported input'
    }
    return $stream
}

function Open-Pinned([string]$Path, [string]$Digest, [int]$Limit) {
    if ($Digest -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Missing approval' }
    $stream = Open-Input $Path $Limit
    if ((Get-FileHash -InputStream $stream -Algorithm SHA256).Hash -ine $Digest) {
        throw 'Input binding changed'
    }
    $stream.Position = 0
    return $stream
}

function Read-Object([IO.Stream]$Stream) {
    $reader = [IO.StreamReader]::new($Stream, $utf8, $false, 4096, $true)
    try {
        $raw = $reader.ReadToEnd()
        if ($raw -cnotmatch '\A\s*\{') { throw 'Expected JSON object' }
        return (ConvertFrom-Json -InputObject $raw)
    }
    finally { $reader.Dispose() }
}

function Get-Utc($Value) {
    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq 'Unspecified') { throw 'Unzoned timestamp' }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string] -or $Value -cnotmatch '\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?Z\z') { throw 'Missing UTC time' }
    return [DateTime]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function Assert-Schema($Record, [int]$Version) {
    if (($Record.schema -isnot [int] -and $Record.schema -isnot [long]) -or
        $Record.schema -ne $Version) { throw 'Invalid schema' }
}

function Assert-Strings($Record, [string[]]$Names) {
    foreach ($field in $Names) {
        if ($Record.$field -isnot [string] -or !$Record.$field) { throw 'Invalid field' }
    }
}

function Assert-Containment {
    $now = [DateTime]::UtcNow
    $observed = Get-Utc $proof.observedAtUtc
    $expires = Get-Utc $proof.expiresAtUtc
    Assert-Schema $proof 1
    Assert-Strings $proof @('sid', 'planSha256')
    # Fresh adapter measurement, valid through process and cleanup deadlines.
    if ($proof.planSha256 -cne $PlanSha256 -or $proof.sid -cne $plan.sid -or
        ($proof.sessionId -isnot [int] -and $proof.sessionId -isnot [long]) -or
        $proof.sessionId -ne $plan.sessionId -or
        $proof.dedicatedDesktop -isnot [bool] -or !$proof.dedicatedDesktop -or
        $proof.networkIsolated -isnot [bool] -or !$proof.networkIsolated -or
        $proof.descendantsIsolated -isnot [bool] -or !$proof.descendantsIsolated -or
        $observed -gt $now -or $observed -lt $now.AddMinutes(-2) -or
        $expires -lt $now.AddSeconds(195) -or $expires -gt $observed.AddMinutes(6)) {
        throw 'Missing isolation grant'
    }
}

function Assert-Desktop {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        if ($identity.User.Value -cne $plan.sid -or
            $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
            ![Environment]::UserInteractive -or ![ConestActiveDesk]::Active($plan.sessionId)) {
            throw 'Different session'
        }
    } finally { $identity.Dispose() }
}

function Read-Capture([string]$Path, [string]$Digest, [string]$ExpectedRoot, [bool]$SeedOnly) {
    $record = Read-Object (Open-Pinned $Path $Digest 16777216)
    Assert-Schema $record 1
    if ($record.root -isnot [string] -or $record.root -cne $ExpectedRoot -or
        $record.seed -isnot [bool] -or $record.seed -ne $SeedOnly -or
        $record.entries -isnot [array] -or $record.entries.Count -gt 8192) {
        throw 'Invalid trial capture'
    }
    return Index-Entries $record.entries $SeedOnly
}

function Index-Entries($Rows, [bool]$SeedOnly) {
    $index = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $Rows) {
        if ($row.path -isnot [string] -or !$names.Add($row.path) -or
            $row.path -ieq 'conest_data/conest-debug-accounts.json') { throw 'Unexpected entry' }
        $index.Add($row.path, $row)
    }
    if (!$SeedOnly) {
        foreach ($file in @('conest_data/conest.vault', 'conest_data/conest_vault_key.json')) {
            if (!$index.ContainsKey($file) -or $index[$file].size -le 0) { throw 'Incomplete profile' }
        }
    }
    return ,$index
}

function Assert-Current($Expected, [string]$Trial, [string]$Digest, [bool]$SeedOnly) {
    $current = [ConestTrialScan]::Read($Trial, $SeedOnly, $Digest)
    if ($current.Length -ne $Expected.Count) { throw 'Changed trial' }
    foreach ($row in $current) {
        $prior = $Expected[$row.path]
        if ($null -eq $prior -or $row.identity -cne $prior.identity -or $row.size -ne $prior.size -or
            $row.sha256 -cne $prior.sha256 -or $row.attributes -ne $prior.attributes -or
            $row.links -ne $prior.links) { throw 'Unexpected trial entry' }
    }
}

function Assert-Package($Entries) {
    # Compare every image member, including directories added by the ZIP
    # inventory. The stage script has already checked the actual ZIP bytes.
    $missing = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in $Entries.Keys) {
        if ($name -cne 'conest_data' -and !$name.StartsWith('conest_data/', [StringComparison]::Ordinal)) {
            [void]$missing.Add($name)
        }
    }
    if ($stage.members -isnot [array] -or $stage.members.Length -ne $missing.Count) {
        throw 'Incomplete package'
    }
    foreach ($pair in $stage.members) {
        if ($pair -isnot [array] -or $pair.Length -ne 2 -or $pair[0] -isnot [string] -or
            !$missing.Remove($pair[0]) -or $pair[1] -isnot [array] -or $pair[1].Length -ne 3) {
            throw 'Unexpected package member'
        }
        $entry = $Entries[$pair[0]]
        $size, $hash, $executable = $pair[1]
        if (($size -isnot [int] -and $size -isnot [long]) -or $size -ne $entry.size -or
            $executable -isnot [bool] -or $executable -or $entry.sha256 -cne $hash -or
            ($null -eq $hash) -ne [bool]($entry.attributes -band 16)) { throw 'Image mismatch' }
    }
}

function Assert-Independent($Entries, [bool]$ExactClone) {
    $originals = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $remaining = 0
    foreach ($source in $baseline.Values) {
        [void]$originals.Add($source.identity)
        if ($source.path -eq 'conest_data' -or $source.path.StartsWith('conest_data/')) { $remaining++ }
    }
    if ($Entries['data/app.so'].sha256 -ceq $baseline['data/app.so'].sha256 -or
        $Entries['conest_data/conest_vault_key.json'].sha256 -cne
            $baseline['conest_data/conest_vault_key.json'].sha256) { throw 'Wrong upgrade pair' }
    foreach ($row in $Entries.Values) {
        if ($originals.Contains($row.identity)) { throw 'Shared object' }
        if (!$ExactClone -or ($row.path -cne 'conest_data' -and !$row.path.StartsWith('conest_data/'))) {
            continue
        }
        $remaining--
        $before = $baseline[$row.path]
        if ($null -eq $before -or $row.attributes -ne $before.attributes -or
            $row.size -ne $before.size -or $row.sha256 -cne $before.sha256) { throw 'Changed clone' }
    }
    if ($ExactClone -and $remaining -ne 0) { throw 'Incomplete clone' }
}

function Lock-Image {
    # Check before deriving paths from the inventory. Then hold ancestors
    # before children and recheck all content under the image locks.
    Assert-Current $inventory $root $plan.trialDigest $seed
    Assert-Package $inventory
    if (!$seed) { Assert-Independent $inventory ($phase -ceq 'upgrade') }
    foreach ($path in ($inventory.Keys | Sort-Object Length)) {
        if ($path.StartsWith('conest_data/', [StringComparison]::Ordinal) -and
            $path -cne 'conest_data/conest_storage_profile.json') { continue }
        $entry = $inventory[$path]
        $item = if ($path -ceq '.') { $root } else { [IO.Path]::Combine($root, $path.Replace('/', '\')) }
        Assert-PlainPath $item
        if (!$entry.identity) { throw 'Invalid object' }
        $locks.Add([ConestTrialScan]::Hold($item, [bool]($entry.attributes -band 16), $entry.identity, $entry.size))
    }
    Assert-Private (Join-Path $root 'conest_data')
    Assert-Current $inventory $root $plan.trialDigest $seed
}

function Save-Capture {
    $rows = [ConestTrialScan]::Read($root, $false, $plan.trialDigest)
    $after = Index-Entries $rows $false
    Assert-Package $after
    foreach ($name in $inventory.Keys) {
        if (!$name.StartsWith('conest_data/') -and
            ($after[$name].identity -cne $inventory[$name].identity -or
             $after[$name].attributes -ne $inventory[$name].attributes)) { throw 'Changed image' }
    }
    if (!$seed) {
        Assert-Independent $after $false
        Assert-Current $baseline $baselineRoot $stage.baselineTrialDigest $false
    }
    $record = @{schema=1; root=$root; seed=$false; entries=$rows}
    $bytes = $utf8.GetBytes(($record | ConvertTo-Json -Compress -Depth 4))
    if ($bytes.Length -gt 16777216) { throw 'Oversized capture' }
    $path = Join-Path $evidence "$phase.inventory.json"
    Write-NewFile $path $bytes
    $file = Open-Input $path 16777216
    $receipt['postInventorySha256'] = (Get-FileHash -InputStream $file -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-Arguments($Record, [string]$Trial, [string]$ReportPath, [bool]$BaselinePhase) {
    $required = @((Join-Path $Trial 'conest.exe'), '--debug-run=none', '--debug-only-transport=lan',
        '--debug-wait=0', '--debug-deadline=120', "--debug-report=$ReportPath", '--debug-exit')
    if ($BaselinePhase) { $required += '--debug-name=lab-upgrade' }
    if ($Record.argv -isnot [array] -or $Record.argv.Length -ne $required.Length) { throw 'Incorrect arguments' }
    for ($i = 0; $i -lt $required.Length; $i++) {
        if ($Record.argv[$i] -isnot [string] -or $Record.argv[$i] -cne $required[$i] -or
            $required[$i].Contains('"')) { throw 'Unexpected argument' }
    }
    return ,$required
}

function Assert-Evidence([bool]$Completed, [switch]$Claimed) {
    $allowed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($part in @('baseline', 'upgrade', 'restart')) {
        if ($part -ceq $phase -and !$Completed) { break }
        foreach ($suffix in @('.started', '.json', '.json.invite', '.inventory.json', '.receipt.json')) {
            if ($part -ceq $phase -and $suffix -ceq '.receipt.json') { continue }
            [void]$allowed.Add($part + $suffix)
        }
        if ($part -ceq $phase) { break }
    }
    if ($Claimed) { [void]$allowed.Add("$phase.started") }
    foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($evidence)) {
        if (!$allowed.Remove([IO.Path]::GetFileName($path))) { throw 'Occupied report' }
    }
    if ($allowed.Count) { throw 'Missing trial output' }
}

function Assert-Previous {
    # Walk back from the adapter-approved receipt. A restart also reopens
    # the baseline receipt. The raw report and invite stay on the host.
    $digest = $plan.previousReceiptSha256
    $before = [DateTime]::UtcNow
    $history = if ($phase -ceq 'restart') { 'upgrade', 'baseline' } elseif (!$seed) { 'baseline' }
    foreach ($part in $history) {
        $path = Join-Path $evidence "$part.receipt.json"
        $prior = Read-Object (Open-Pinned $path $digest 65536)
        Assert-Schema $prior 1
        Assert-Strings $prior @('sid','trialRoot','phase','build','planSha256','trialDigest',
            'packageSha256','stagePlanSha256','reportSha256','containmentSha256','postInventorySha256',
            'launcherSha256','collectorSha256')
        foreach ($number in @($prior.sessionId, $prior.processId, $prior.processes)) {
            if (($number -isnot [int] -and $number -isnot [long]) -or $number -le 0) {
                throw 'Invalid process identity'
            }
        }
        $start = Get-Utc $prior.launched
        $end = Get-Utc $prior.exited
        if ($prior.phase -cne $part -or $prior.sid -cne $plan.sid -or
            ($prior.exitCode -isnot [int] -and $prior.exitCode -isnot [long]) -or $prior.exitCode -ne 0 -or
            $prior.sessionId -ne $plan.sessionId -or
            $prior.planSha256 -cnotmatch '\A[a-f0-9]{64}\z' -or
            $prior.containmentSha256 -cnotmatch '\A[a-f0-9]{64}\z' -or
            $prior.launcherSha256 -cne $plan.launcherSha256 -or $prior.collectorSha256 -cne $plan.collectorSha256 -or
            $end -ge $before -or $end -lt $start -or ($end - $start).TotalSeconds -gt 180) {
            throw 'Invalid previous receipt'
        }
        $old = $part -ceq 'baseline'
        if ($old) {
            if ($prior.build -cnotmatch '\Adebug-355-([a-f0-9]{40})@\1\z' -or
                $prior.packageSha256 -ceq $plan.packageSha256 -or $prior.trialRoot -cne $baselineRoot -or
                $prior.trialDigest -cne $stage.baselineTrialDigest -or
                $prior.postInventorySha256 -cne $stage.baselineInventorySha256) { throw 'Wrong baseline' }
        } elseif ($prior.trialRoot -cne $root -or $prior.trialDigest -cne $plan.trialDigest -or
            $prior.build -cne $plan.build -or $prior.packageSha256 -cne $plan.packageSha256 -or
            $prior.stagePlanSha256 -cne $plan.stagePlanSha256 -or
            $prior.postInventorySha256 -cne $plan.inventorySha256) { throw 'Wrong restart' }
        $attempt = Open-Input (Join-Path $evidence "$part.started") 64
        $reader = [IO.StreamReader]::new($attempt, $utf8, $false, 128, $true)
        try {
            if ($reader.ReadToEnd() -cne $prior.planSha256) { throw 'Changed attempt' }
        } finally { $reader.Dispose() }
        $path = Join-Path $evidence "$part.json"
        [void](Assert-Arguments $prior $prior.trialRoot $path $old)
        $file = Open-Pinned $path $prior.reportSha256 33554432
        Assert-Report $prior $file $path $old
        $before = $start
        $digest = $prior.previousReceiptSha256
    }
    if ($null -ne $digest) { throw 'Unexpected previous phase' }
}

function Start-Trial([string[]]$Arguments) {
    $variables = [Collections.Generic.List[string]]::new()
    foreach ($key in @('SystemRoot', 'SystemDrive', 'WINDIR', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA',
                       'TEMP', 'TMP', 'ProgramData', 'ProgramFiles', 'ProgramFiles(x86)', 'ComSpec',
                       'PROCESSOR_ARCHITECTURE', 'NUMBER_OF_PROCESSORS', 'USERNAME')) {
        $value = [Environment]::GetEnvironmentVariable($key)
        if ($value) { $variables.Add("$key=$value") }
    }
    $variables.Add("PATH=$env:SystemRoot\System32;$env:SystemRoot")
    $command = '"' + ($Arguments[1..($Arguments.Length-1)] -join '" "') + '"'
    foreach ($running in [Diagnostics.Process]::GetProcessesByName('conest')) {
        try {
            if ($running.SessionId -eq $plan.sessionId) { throw 'Occupied desktop' }
        } finally { $running.Dispose() }
    }
    Assert-Desktop
    Assert-Containment
    $launched = [DateTime]::UtcNow
    $result = [ConestTrialJob]::Run($Arguments[0], $command, $root, $variables.ToArray(), $plan.sessionId, 180000)
    $exited = [DateTime]::UtcNow
    if ($exited -lt $launched -or ($exited - $launched).TotalSeconds -gt 180 -or
        $exited -gt (Get-Utc $proof.expiresAtUtc)) { throw 'Overdue trial' }
    Assert-Desktop
    return @{schema=1; phase=$phase; planSha256=$PlanSha256; containmentSha256=$ContainmentSha256
             sid=$plan.sid; sessionId=$plan.sessionId; trialDigest=$plan.trialDigest; trialRoot=$root
             launcherSha256=$plan.launcherSha256; collectorSha256=$plan.collectorSha256
             stagePlanSha256=$plan.stagePlanSha256; packageSha256=$plan.packageSha256; build=$plan.build
             previousReceiptSha256=$plan.previousReceiptSha256; inventorySha256=$plan.inventorySha256
             argv=$Arguments; processId=$result.ProcessId; processes=$result.Processes; exitCode=0
             launched=$launched.ToString('o'); exited=$exited.ToString('o')}
}

function Assert-ReportData($Observation, $Data, [bool]$BaselinePhase) {
    Assert-Strings $data @('build','kind','name','onlyTransport','deviceId')
    $start = Get-Utc $data.startedAt
    $end = Get-Utc $data.finishedAt
    if ($data.build -cne $Observation.build -or $data.kind -cne 'none' -or $data.name -cne 'lab-upgrade' -or
        $data.onlyTransport -cne 'lan' -or $data.PSObject.Properties['phase'] -or
        $data.PSObject.Properties['deadlineReached'] -or $data.deviceId -cnotmatch '\Adev-[0-9a-f]{20}\z' -or
        (!$seed -and $data.deviceId -cne $plan.deviceId) -or $start -lt (Get-Utc $Observation.launched) -or
        $end -lt $start -or $end -gt (Get-Utc $Observation.exited) -or ($end - $start).TotalSeconds -gt 120) {
        throw 'Unexpected report'
    }
    foreach ($field in @('calls', 'chats', 'contacts', 'events', 'timings')) {
        if ($data.$field -isnot [array] -or $data.$field.Length) { throw 'Unexpected participant' }
    }
    foreach ($point in @('start', 'end')) {
        $entries = $data.carriers.$point
        if ($entries -isnot [array] -or $entries.Length -gt 1 -or
            ($entries.Length -eq 1 -and ($entries[0].kind -cne 'matrix' -or
             $entries[0].ready -isnot [bool] -or $entries[0].ready -or
             @($entries[0].PSObject.Properties).Count -ne 2))) { throw 'Unexpected carrier' }
    }
    $names = @('only TransportKind.lan', 'invite')
    if ($BaselinePhase) { $names = @('identity') + $names }
    if ($data.steps -isnot [array] -or $data.steps.Length -ne $names.Length -or
        ($BaselinePhase -and $data.steps[0].result -cne $data.deviceId) -or $data.steps[-2].result -cne 'lan' -or
        $data.steps[-1].result -isnot [string] -or !$data.steps[-1].result) {
        throw 'Unexpected setup'
    }
    for ($i = 0; $i -lt $names.Length; $i++) {
        $step = $data.steps[$i]
        Assert-Strings $step @('step','result')
        if ($step.step -cne $names[$i] -or $step.ok -isnot [bool] -or !$step.ok) { throw 'Failed step' }
    }
}

function Assert-Report($Observation, [IO.Stream]$File, [string]$ReportPath, [bool]$BaselinePhase) {
    $data = Read-Object $File
    Assert-ReportData $Observation $data $BaselinePhase
    foreach ($path in @($ReportPath, ($ReportPath + '.invite'))) {
        $written = [IO.File]::GetLastWriteTimeUtc($path)
        if ($written -lt (Get-Utc $Observation.launched) -or $written -gt (Get-Utc $Observation.exited)) {
            throw 'Stale report'
        }
    }
    # The private invite is written separately by both versions. Compare it
    # in place and never include it, or any app output, in the receipt.
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes($data.steps[-1].result)))
        [void](Open-Pinned ($ReportPath + '.invite') $hash.Replace('-', '').ToLowerInvariant() 65536)
    } finally { $sha.Dispose() }
}

function Write-NewFile([string]$Path, [byte[]]$Bytes) {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($Bytes, 0, $Bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function Invoke-Launch {
    if (![Environment]::Is64BitProcess) { throw 'Expected Windows x64' }
    $plan = Read-Object (Open-Pinned $PlanPath $PlanSha256 65536)
    $proof = Read-Object (Open-Pinned $ContainmentPath $ContainmentSha256 65536)
    Assert-Schema $plan 1
    Assert-Strings $plan @('labRoot','trialRoot','evidenceRoot','sid','phase','build','trialDigest',
        'inventoryPath','inventorySha256','stagePlanPath','stagePlanSha256','packageSha256',
        'collectorSha256','launcherSha256')
    $lab = $plan.labRoot
    $root = $plan.trialRoot
    $evidence = $plan.evidenceRoot
    $phase = $plan.phase
    $seed = $phase -ceq 'baseline'
    if ($phase -cnotin @('baseline', 'upgrade', 'restart') -or
        ($plan.sessionId -isnot [int] -and $plan.sessionId -isnot [long]) -or $plan.sessionId -le 0 -or
        $plan.build -cnotmatch '\Adebug-[1-9][0-9]{0,13}-([a-f0-9]{40})@\1\z' -or
        $plan.trialDigest -cnotmatch '\A[a-f0-9]{64}\z' -or $plan.packageSha256 -cnotmatch '\A[a-f0-9]{64}\z' -or
        [IO.Path]::GetDirectoryName($root) -cne $lab -or [IO.Path]::GetDirectoryName($evidence) -cne $lab -or
        [IO.Path]::GetFileName($root) -cnotmatch '\Aconest-trial-[0-9a-f]{32}\z' -or
        [IO.Path]::GetFileName($evidence) -cnotmatch '\Aconest-evidence-[0-9a-f]{32}\z') {
        throw 'Invalid launch approval'
    }
    $run = [long]($plan.build.Split('-')[1])
    if ($seed) {
        if ($run -ne 355 -or $null -ne $plan.deviceId -or $null -ne $plan.previousReceiptSha256) {
            throw 'Invalid seed'
        }
    } else {
        Assert-Strings $plan @('deviceId','previousReceiptSha256')
        if ($run -le 355 -or $plan.deviceId -cnotmatch '\Adev-[0-9a-f]{20}\z') { throw 'Wrong candidate' }
    }
    Assert-Containment
    Assert-Desktop
    Assert-PlainPath $lab
    Assert-PlainPath $root
    Assert-PlainPath $evidence
    foreach ($inputPath in @($PlanPath, $ContainmentPath, $plan.stagePlanPath)) {
        if ([IO.Path]::GetDirectoryName($inputPath) -cne $lab) { throw 'Unexpected input path' }
    }
    if ($phase -ceq 'restart') {
        if ($plan.inventoryPath -cne (Join-Path $evidence 'upgrade.inventory.json')) { throw 'Wrong restart input' }
    } elseif ([IO.Path]::GetDirectoryName($plan.inventoryPath) -cne $lab) { throw 'Wrong input' }
    $report = Join-Path $evidence "$phase.json"
    if ($report.Length -gt 246) { throw 'Long evidence path' }
    $argv = Assert-Arguments $plan $root $report $seed
    $collector = Join-Path $PSScriptRoot 'windows_qualification.ps1'
    [void](Open-Pinned $PSCommandPath $plan.launcherSha256 65536)
    [void](Open-Pinned $collector $plan.collectorSha256 65536)
    & $collector -LoadCollector
    $parents = [Collections.Generic.Stack[string]]::new()
    for ($path = $lab; $path; $path = [IO.Path]::GetDirectoryName($path)) { $parents.Push($path) }
    foreach ($path in $parents) { $locks.Add([ConestTrialScan]::Hold($path, $true, '', 0)) }
    $locks.Add([ConestTrialScan]::Hold($evidence, $true, '', 0))
    Assert-Private $lab
    Assert-Private $evidence
    Assert-Evidence $false
    $stage = Read-Object (Open-Pinned $plan.stagePlanPath $plan.stagePlanSha256 16777216)
    Assert-Strings $stage @('sid','labRoot','trialRoot','sha256')
    if ($stage.sid -cne $plan.sid -or $stage.labRoot -cne $lab -or $stage.trialRoot -cne $root -or
        $stage.sha256 -cne $plan.packageSha256) { throw 'Incorrect stage plan' }
    if ($seed) { Assert-Schema $stage 1 }
    else {
        Assert-Schema $stage 2
        Assert-Strings $stage @('collectorSha256','baselineTrialDigest','baselineInventoryPath','baselineInventorySha256')
        if ($stage.collectorSha256 -cne $plan.collectorSha256 -or
            $stage.baselineInventoryPath -cne (Join-Path $evidence 'baseline.inventory.json') -or
            $stage.baselineTrialDigest -cnotmatch '\A[a-f0-9]{64}\z') { throw 'Wrong baseline approval' }
        $old = Read-Object (Open-Pinned $stage.baselineInventoryPath $stage.baselineInventorySha256 16777216)
        Assert-Schema $old 1
        if ($old.seed -isnot [bool] -or $old.seed -or $old.entries -isnot [array] -or
            $old.entries.Count -gt 8192) { throw 'Wrong capture' }
        $baselineRoot = $old.root
        if ($baselineRoot -isnot [string] -or $baselineRoot -ieq $root -or
            [IO.Path]::GetDirectoryName($baselineRoot) -cne $lab -or
            [IO.Path]::GetFileName($baselineRoot) -cnotmatch '\Aconest-trial-[0-9a-f]{32}\z') {
            throw 'Wrong original'
        }
        $baseline = Index-Entries $old.entries $false
        Assert-Current $baseline $baselineRoot $stage.baselineTrialDigest $false
    }
    Assert-Previous
    $inventory = Read-Capture $plan.inventoryPath $plan.inventorySha256 $root $seed
    Lock-Image
    # Reserve once. Never overwrite or clean up ambiguous private evidence.
    $attempt = Join-Path $evidence "$phase.started"
    Write-NewFile $attempt $utf8.GetBytes($PlanSha256)
    [void](Open-Input $attempt 64)
    Assert-Evidence $false -Claimed
    $receipt = Start-Trial $argv
    $file = Open-Input $report 33554432
    $receipt['reportSha256'] = (Get-FileHash -InputStream $file -Algorithm SHA256).Hash.ToLowerInvariant()
    $file.Position = 0
    Assert-Report $receipt $file $report $seed
    Save-Capture
    Assert-Evidence $true
    $receiptPath = Join-Path $evidence "$phase.receipt.json"
    $bytes = $utf8.GetBytes(($receipt | ConvertTo-Json -Compress -Depth 4))
    Write-NewFile ($receiptPath + '.tmp') $bytes
    [IO.File]::Move($receiptPath + '.tmp', $receiptPath)
}

# Run the PowerShell guards against generated objects in memory. Confirm
# expected failures explicitly, so a parser/runtime failure cannot pass.
function Assert-Denied([scriptblock]$Action, [string]$Expected) {
    try { & $Action }
    catch {
        if ($_.Exception.Message -ceq $Expected) { return }
        throw
    }
    throw 'Unexpected acceptance'
}

function Test-TrialGuards {
    $now = [DateTime]::UtcNow
    $plan = @{sid='test'; sessionId=1; deviceId=('dev-' + ('d' * 20))}
    $PlanSha256 = 'a' * 64
    $proof = @{schema=1; planSha256=$PlanSha256; sid='test'; sessionId=1; dedicatedDesktop=$true
        networkIsolated=$true; descendantsIsolated=$true; observedAtUtc=$now.ToString('o')
        expiresAtUtc=$now.AddMinutes(5).ToString('o')}
    Assert-Containment
    $proof.descendantsIsolated = $false
    Assert-Denied { Assert-Containment } 'Missing isolation grant'
    $proof.descendantsIsolated = $true
    $proof.expiresAtUtc = $now.AddSeconds(170).ToString('o')
    Assert-Denied { Assert-Containment } 'Missing isolation grant'

    $seed = $false
    $obs = @{build='test'; launched=$now.AddSeconds(-3).ToString('o'); exited=$now.ToString('o')}
    $sample = @{kind='none'; name='lab-upgrade'; deviceId=$plan.deviceId; build='test'; onlyTransport='lan'
        startedAt=$now.AddSeconds(-2).ToString('o'); finishedAt=$now.AddSeconds(-1).ToString('o')
        calls=@(); chats=@(); contacts=@(); events=@(); timings=@()
        carriers=@{start=@(@{kind='matrix'; ready=$false}); end=@()}
        steps=@(@{step='only TransportKind.lan'; ok=$true; result='lan'},
                @{step='invite'; ok=$true; result='synthetic'})}
    $stream = [IO.MemoryStream]::new($utf8.GetBytes(($sample | ConvertTo-Json -Depth 6)))
    try { $data = Read-Object $stream } finally { $stream.Dispose() }
    Assert-ReportData $obs $data $false
    $data.deviceId = 'dev-' + ('b' * 20)
    Assert-Denied { Assert-ReportData $obs $data $false } 'Unexpected report'
    $data.deviceId = $plan.deviceId
    $data.startedAt = $now.AddMinutes(-1).ToString('o')
    Assert-Denied { Assert-ReportData $obs $data $false } 'Unexpected report'
    $stage = ConvertFrom-Json '{"members":[[".",[0,null,false]],["plugin.dll",[4,"fixture",false]]]}'
    $entries = Index-Entries @(
        @{path='.'; attributes=16; size=0; sha256=$null}
        @{path='plugin.dll'; attributes=32; size=4; sha256='fixture'}
    ) $true
    Assert-Package $entries
    $entries['plugin.dll'].sha256 = 'changed'
    Assert-Denied { Assert-Package $entries } 'Image mismatch'
}

# Host check, without a package, account lookup, network access or trial.
# Pass only -SelfTest to a fresh Windows PowerShell process. The fixed
# System32 command starts one child and exits without invoking the app.
function Test-WindowsTrialHost {
    if ($PlanPath -or $PlanSha256 -or $ContainmentPath -or $ContainmentSha256) { throw 'Unexpected inputs' }
    Test-TrialGuards
    $dir = [Environment]::SystemDirectory
    $exe = [IO.Path]::Combine($dir, 'cmd.exe')
    $system = [IO.Path]::GetDirectoryName($dir)
    $variables = @("SystemRoot=$system", "ComSpec=$exe", "PATH=$dir")
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $control = [ConestTrialJob]::Run($exe, '/d /c exit 0', $dir, $variables, $sessionId, 5000)
    $run = [ConestTrialJob]::TestChild($variables, $sessionId)
    [Console]::Out.WriteLine("selftest:processes $($control.Processes) $($run.Processes)")
    # Some hosts include conhost.exe in both counts. Require one extra
    # process AND the exact exit code from the inner cmd.exe.
    if ($run.Processes -ne ($control.Processes + 1)) { throw 'Missing child' }
    $timedOut = [ConestTrialJob]::TestTimeout($variables, $sessionId)
    [Console]::Out.WriteLine("selftest:timeout $timedOut")
    if ($timedOut -ne $run.Processes) { throw 'Incomplete timeout test' }
    [Console]::Out.WriteLine('Windows trial helper self-test passed.')
}

try {
    if ($SelfTest) { [Console]::Out.WriteLine('selftest:parsed') }
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class ConestActiveDesk {
    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode)]
    static extern bool WTSQuerySessionInformation(IntPtr server, int id, int field, out IntPtr data, out int bytes);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr data);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool QueryFullProcessImageName(IntPtr process, uint flags, StringBuilder name, ref int size);
    [DllImport("user32.dll")] static extern IntPtr GetProcessWindowStation();
    [DllImport("user32.dll")] static extern IntPtr GetThreadDesktop(uint threadId);
    [DllImport("user32.dll")] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr desk);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool GetUserObjectInformation(IntPtr obj, int field, StringBuilder text, int size, out int needed);

    static bool Named(IntPtr handle, string expected) {
        var text = new StringBuilder(128);
        int size;
        return handle != IntPtr.Zero && GetUserObjectInformation(handle, 2, text, 256, out size)
            && String.Equals(text.ToString(), expected, StringComparison.OrdinalIgnoreCase);
    }

    // Process.MainModule races the loader during early initialization.
    // Query the actual child handle instead of reopening it by PID.
    public static bool ImageMatches(IntPtr process, string expected) {
        var image = new StringBuilder(1024);
        int size = image.Capacity;
        return QueryFullProcessImageName(process, 0, image, ref size)
            && String.Equals(image.ToString(), expected, StringComparison.OrdinalIgnoreCase);
    }

    public static bool Active(int expected) {
        using (var self = Process.GetCurrentProcess()) {
            if (self.SessionId != expected || expected <= 0) return false;
        }
        IntPtr data;
        int size;
        // WTSConnectState must be WTSActive, not merely logged in.
        if (!WTSQuerySessionInformation(IntPtr.Zero, expected, 8, out data, out size)) return false;
        try { if (data == IntPtr.Zero || size != 4 || Marshal.ReadInt32(data) != 0) return false; }
        finally { WTSFreeMemory(data); }
        if (!Named(GetProcessWindowStation(), "WinSta0") ||
            !Named(GetThreadDesktop(GetCurrentThreadId()), "Default")) return false;
        var desktop = OpenInputDesktop(0, false, 1); // DESKTOP_READOBJECTS
        if (desktop == IntPtr.Zero) return false;
        try { return Named(desktop, "Default"); }
        finally { CloseDesktop(desktop); }
    }
}

// Windows 10+. Create a new, unnamed job per run. JOB_LIST assigns the
// suspended process atomically, even if the launcher dies during creation.
// No breakaway flags. The only inherited handle is the null device.
public static class ConestTrialJob {
    [StructLayout(LayoutKind.Sequential)]
    struct Limits {
        public long ProcessTime, JobTime;
        public uint Flags;
        public UIntPtr MinWorking, MaxWorking;
        public uint ActiveLimit;
        public UIntPtr Affinity;
        public uint Priority, Scheduling;
        public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Counts {
        public long User, Kernel, PeriodUser, PeriodKernel;
        public uint Faults, Total, Active, Terminated;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Security {
        public int Size;
        public IntPtr Descriptor;
        public int Inherit;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Startup {
        public int Size;
        public IntPtr Reserved, Desktop, Title;
        public uint X, Y, Width, Height, Cols, Rows, Fill, Flags;
        public ushort Show, ReservedSize;
        public IntPtr ReservedBuffer, Input, Output, Error, Attributes;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Child {
        public IntPtr Process, Thread;
        public uint Id, ThreadId;
    }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int type, ref Limits data, int bytes);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool QueryInformationJobObject(IntPtr job, int type, out Counts data, int bytes, IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool member);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFile(string name, uint access, uint share, ref Security security,
                                uint mode, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr bytes);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool UpdateProcThreadAttribute(IntPtr list, int flags, IntPtr key, IntPtr value,
                                IntPtr size, IntPtr previous, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr process, IntPtr thread,
        bool inherit, uint flags, byte[] environment, string directory, ref Startup startup, out Child child);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ProcessIdToSessionId(uint id, out uint session);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint WaitForSingleObject(IntPtr handle, uint timeout);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr process, out uint exit);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);

    public static int Checkpoint;
    static void Check(bool ok) {
        Checkpoint++;
        if (!ok) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    }

    // A signalled root process does not imply a quiescent tree.
    static uint Drain(IntPtr job, int timeout) {
        var clock = Stopwatch.StartNew();
        for (;;) {
            Counts info;
            Check(QueryInformationJobObject(job, 1, out info, Marshal.SizeOf(typeof(Counts)), IntPtr.Zero));
            if (info.Active == 0) return info.Total;
            Check(clock.ElapsedMilliseconds < timeout);
            System.Threading.Thread.Sleep(50);
        }
    }

    public sealed class Result {
        public uint ProcessId, Processes;
    }

    public static Result Run(string exe, string args, string directory, string[] variables,
                             uint expectedSession, uint milliseconds) {
        return RunChecked(exe, args, directory, variables, expectedSession, milliseconds, 0);
    }

    public static Result TestChild(string[] variables, uint session) {
        var dir = Environment.SystemDirectory;
        string exe = System.IO.Path.Combine(dir, "cmd.exe");
        return RunChecked(exe, "/d /s /c \"\"%ComSpec%\" /d /c exit 37\"", dir, variables, session, 5000, 37);
    }

    sealed class Deadline : TimeoutException {
        public uint Processes;
    }

    // Exercise the real termination path without a package or a network.
    // The test only returns the count after the whole job has drained.
    public static uint TestTimeout(string[] variables, uint session) {
        var dir = Environment.SystemDirectory;
        string exe = System.IO.Path.Combine(dir, "cmd.exe");
        string args = "/d /s /c \"\"%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\" " +
                      "-NoLogo -NoProfile -NonInteractive -Command \"[Threading.Thread]::Sleep(8000)\"\"";
        try { RunChecked(exe, args, dir, variables, session, 1000, 0); }
        catch (Deadline expired) { return expired.Processes; }
        throw new InvalidOperationException();
    }

    static Result RunChecked(string exe, string args, string directory, string[] variables,
                             uint expectedSession, uint milliseconds, uint expectedExit) {
        Array.Sort(variables, StringComparer.OrdinalIgnoreCase);
        var environment = Encoding.Unicode.GetBytes(String.Join("\0", variables) + "\0\0");
        var command = new StringBuilder("\"" + exe + "\" " + args);
        Deadline expired = null;
        var child = new Child();
        var zero = IntPtr.Zero;
        var invalid = new IntPtr(-1);
        IntPtr list = zero, handles = zero, sink = invalid;
        bool initialized = false, started = false, complete = false;
        IntPtr job = CreateJobObject(zero, null);
        Check(job != zero);
        try {
            const uint KillOnClose = 0x2000, ActiveLimit = 8;
            var limits = new Limits { Flags = KillOnClose | ActiveLimit, ActiveLimit = 32 };
            Check(SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(typeof(Limits))));
            var security = new Security { Size = Marshal.SizeOf(typeof(Security)), Inherit = 1 };
            sink = CreateFile("NUL", 0xc0000000, 3, ref security, 3, 0, zero);
            Check(sink != invalid);
            IntPtr size = zero;
            InitializeProcThreadAttributeList(zero, 2, 0, ref size);
            Check(size.ToInt64() > 0 && size.ToInt64() <= 65536);
            list = Marshal.AllocHGlobal(size);
            initialized = InitializeProcThreadAttributeList(list, 2, 0, ref size);
            Check(initialized);
            handles = Marshal.AllocHGlobal(2 * IntPtr.Size);
            var slot = new IntPtr(IntPtr.Size);
            var jobs = IntPtr.Add(handles, IntPtr.Size);
            Marshal.WriteIntPtr(handles, sink);
            Marshal.WriteIntPtr(jobs, job);
            Check(UpdateProcThreadAttribute(list, 0, new IntPtr(0x20002), handles, slot, zero, zero));
            Check(UpdateProcThreadAttribute(list, 0, new IntPtr(0x2000d), jobs, slot, zero, zero));
            var startup = new Startup { Size = Marshal.SizeOf(typeof(Startup)), Attributes = list,
                Flags = 0x100, Input = sink, Output = sink, Error = sink };
            const uint Suspended = 4, Unicode = 0x400, Extended = 0x80000, NoWindow = 0x08000000;
            started = CreateProcess(exe, command, zero, zero, true, Suspended | Unicode | Extended | NoWindow,
                                    environment, directory, ref startup, out child);
            Check(started);
            bool member;
            uint session, code;
            Check(IsProcessInJob(child.Process, job, out member) && member);
            Check(ProcessIdToSessionId(child.Id, out session) && session == expectedSession);
            Check(ConestActiveDesk.ImageMatches(child.Process, exe));
            Check(ResumeThread(child.Thread) == 1);
            uint wait = WaitForSingleObject(child.Process, milliseconds);
            if (wait == 0x102) {
                expired = new Deadline();
                throw expired;
            }
            Check(wait == 0);
            Check(GetExitCodeProcess(child.Process, out code) && code == expectedExit);
            uint count = Drain(job, 2000);
            Check(count > 0);
            complete = true;
            return new Result { ProcessId = child.Id, Processes = count };
        } finally {
            try {
                if (started && !complete) {
                    Check(TerminateJobObject(job, 1));
                    uint total = Drain(job, 5000);
                    if (expired != null) expired.Processes = total;
                }
            } finally {
                CloseHandle(job);
                if (started) { CloseHandle(child.Thread); CloseHandle(child.Process); }
                if (initialized) DeleteProcThreadAttributeList(list);
                if (list != zero) Marshal.FreeHGlobal(list);
                if (handles != zero) Marshal.FreeHGlobal(handles);
                if (sink != invalid) CloseHandle(sink);
            }
        }
    }
}
'@
    if ($SelfTest) {
        [Console]::Out.WriteLine('selftest:compiled')
        Test-WindowsTrialHost
    } else { Invoke-Launch }
} catch {
    if ($SelfTest) {
        $reason = $_.Exception.GetBaseException()
        $line = $_.InvocationInfo.ScriptLineNumber
        $code = if ($reason -is [ComponentModel.Win32Exception]) { $reason.NativeErrorCode } else { 0 }
        $point = if ('ConestTrialJob' -as [type]) { [ConestTrialJob]::Checkpoint } else { 0 }
        [Console]::Out.WriteLine("selftest:failed $($reason.GetType().Name) $line $point $code")
    }
    [Console]::Error.WriteLine('Windows trial launch failed. Retain the private evidence and trial directories.')
    exit 1
} finally {
    foreach ($lock in $locks) { $lock.Dispose() }
}

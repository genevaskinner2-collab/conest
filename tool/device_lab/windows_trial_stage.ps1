# Windows PowerShell 5.1. The private adapter supplies an independently
# approved plan under an exclusive lease. Never pass a live profile.
[CmdletBinding()]
param([string]$PlanPath, [string]$PlanSha256)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$buffer = [byte[]]::new(65536)

function Assert-PlainPath([string]$Path) {
    if ($Path.Length -gt 259 -or $Path -cnotmatch '^[A-Za-z]:\\[^:]+$' -or
        [IO.Path]::GetFullPath($Path) -cne $Path -or $Path.EndsWith('\')) { throw 'Invalid path' }
    while ($Path) {
        if ([IO.File]::GetAttributes($Path) -band 0x00441440) { throw 'Unsupported file' }
        $Path = [IO.Path]::GetDirectoryName($Path)
    }
}

function Open-VerifiedInput([string]$Path, [string]$Digest, [long]$Limit) {
    Assert-PlainPath $Path
    $item = Get-Item -LiteralPath $Path
    if ($item.PSIsContainer -or $item.LinkType -or $Digest -cnotmatch '^[0-9a-f]{64}$') {
        throw 'Invalid input'
    }
    $stream = [IO.File]::OpenRead($Path)
    try {
        if ($stream.Length -lt 1 -or $stream.Length -gt $Limit -or
            (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash -ine $Digest) {
            throw 'Invalid input binding'
        }
        $stream.Position = 0
        return $stream
    } catch { $stream.Dispose(); throw }
}

function Assert-PrivateDirectory([string]$Path) {
    Assert-PlainPath $Path
    $acl = [IO.Directory]::GetAccessControl($Path)
    $kind = [Security.Principal.SecurityIdentifier]
    if ($acl.GetOwner($kind).Value -ne $sid) { throw 'Unexpected owner' }
    $owned = $false
    foreach ($rule in $acl.GetAccessRules($true, $true, $kind)) {
        if ($rule.AccessControlType -ne 'Allow') { continue }
        $user = $rule.IdentityReference.Value
        if ($user -notin @($sid, 'S-1-5-18', 'S-1-5-32-544')) { throw 'Nonprivate directory' }
        if ($user -eq $sid) { $owned = $true }
    }
    if (!$owned) { throw 'Explicit account access required' }
}

function Assert-MemberName([string]$Name) {
    if ($Name -ceq '.') { return }
    $parts = $Name.Split('/')
    if ($parts.Length -gt 64 -or $utf8.GetByteCount($Name) -gt 1024 -or
        $parts[0] -ieq 'conest_data') { throw 'Invalid component path' }
    foreach ($part in $parts) {
        if (!$part -or $part -match '[\x00-\x1f\x7f\\<>:"|?*]|[. ]$' -or
            $part -match '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9\u00B9\u00B2\u00B3]) *(?:\.|$)') {
            throw 'Invalid component name'
        }
    }
}

# Exact desktop_rollback.package_inventory(...).members from the pinned
# inner ZIP, including the "." directory and omitted parent entries.
function Read-Members {
    if ($plan.members -isnot [array] -or $plan.members.Count -gt 8192) { throw 'Invalid inventory' }
    $nodes = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    [long]$expanded = 0
    foreach ($pair in $plan.members) {
        if ($pair -isnot [array] -or $pair.Length -ne 2 -or $pair[0] -isnot [string] -or
            $pair[1] -isnot [array] -or $pair[1].Length -ne 3) { throw 'Invalid entry' }
        $name = $pair[0]
        $size, $hash, $executable = $pair[1]
        Assert-MemberName $name
        $directory = $null -eq $hash
        if (($size -isnot [int] -and $size -isnot [long]) -or $size -lt 0 -or $size -gt 201326592 -or
            $executable -isnot [bool] -or $executable -or ($directory -and $size -ne 0) -or
            (!$directory -and ($hash -isnot [string] -or $hash -cnotmatch '^[a-f0-9]{64}$'))) {
            throw 'Invalid metadata'
        }
        $expanded += $size
        $path = if ($name -ceq '.') { $pending } else { [IO.Path]::Combine($pending, $name.Replace('/', '\')) }
        if ($expanded -gt 1073741824 -or ($directory -and $path.Length -gt 247) -or
            $path.Length -gt 259 -or [IO.Path]::GetFullPath($path) -cne $path) { throw 'Package limit' }
        $nodes.Add($name, [pscustomobject]@{
            Name=$name; Path=$path; Directory=$directory; Size=$size; Hash=$hash; Entry=$null; Seen=$false
        })
    }
    if (!$nodes.ContainsKey('.') -or !$nodes['.'].Directory) { throw 'Missing package root' }
    foreach ($required in @('conest.exe', 'data/app.so', 'conest_native.dll')) {
        if (!$nodes.ContainsKey($required) -or $nodes[$required].Name -cne $required -or
            $nodes[$required].Directory -or !$nodes[$required].Size) { throw 'Missing trial image' }
    }
    if ($drive.AvailableFreeSpace -lt $expanded + 16777216) { throw 'Insufficient space' }
    return ,$nodes
}

# Bound the central directory before .NET materializes any entries. The
# private verifier accepts ordinary single-disk inner ZIPs without a comment.
function Read-CentralDirectory([IO.Stream]$Stream) {
    if ($Stream.Length -lt 22) { throw 'Short archive' }
    $Stream.Position = $Stream.Length - 22
    $reader = [IO.BinaryReader]::new($Stream, $utf8, $true)
    try {
        if ($reader.ReadUInt32() -ne 0x06054b50 -or $reader.ReadUInt32() -ne 0) { throw 'Invalid archive' }
        $count = $reader.ReadUInt16()
        if ($count -lt 1 -or $count -gt 8192 -or $reader.ReadUInt16() -ne $count) { throw 'Invalid count' }
        $length = $reader.ReadUInt32()
        $offset = $reader.ReadUInt32()
        if ($length -gt 16777216 -or $offset + $length + 22 -ne $Stream.Length -or
            $reader.ReadUInt16() -ne 0) { throw 'Invalid directory' }
        # Check each actual record, rather than trusting its declared count.
        # Read raw flags here for Windows PowerShell's .NET Framework ZIP API.
        $Stream.Position = $offset
        $rows = [Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt $count; $i++) {
            $header = $reader.ReadBytes(46)
            if ($header.Length -ne 46 -or [BitConverter]::ToUInt32($header, 0) -ne 0x02014b50) {
                throw 'Malformed ZIP header'
            }
            $flags = [BitConverter]::ToUInt16($header, 8)
            $method = [BitConverter]::ToUInt16($header, 10)
            $bytes = [BitConverter]::ToUInt16($header, 28)
            $attrs = [BitConverter]::ToUInt32($header, 38)
            if (($flags -band 1) -or $method -notin @(0, 8) -or ($attrs -band 1024) -or
                $bytes -lt 1 -or $bytes -gt 1050 -or [BitConverter]::ToUInt16($header, 34) -ne 0 -or
                [BitConverter]::ToUInt32($header, 42) -ge $offset) { throw 'Unsupported ZIP entry' }
            $encoding = if ($flags -band 2048) { $utf8 } else { [Text.Encoding]::GetEncoding(437) }
            $rows.Add([pscustomobject]@{
                Raw=$encoding.GetString($reader.ReadBytes($bytes)); Mode=($attrs -shr 16) -band 61440
            })
            $Stream.Position += [BitConverter]::ToUInt16($header, 30) + [BitConverter]::ToUInt16($header, 32)
            if ($Stream.Position -gt $offset + $length) { throw 'Unexpected directory data' }
        }
        if ($Stream.Position -ne $offset + $length) { throw 'Inconsistent ZIP length' }
        return ,$rows
    } finally { $reader.Dispose(); $Stream.Position = 0 }
}

function Copy-Member($Node, [IO.Stream]$Destination) {
    $stream = $Node.Entry.Open()
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        [long]$left = $Node.Size
        while ($left -gt 0) {
            $n = $stream.Read($buffer, 0, [Math]::Min([long]$buffer.Length, $left))
            if ($n -le 0) { throw 'Short member' }
            [void]$sha.TransformBlock($buffer, 0, $n, $buffer, 0)
            if ($null -ne $Destination) { $Destination.Write($buffer, 0, $n) }
            $left -= $n
        }
        if ($stream.ReadByte() -ne -1) { throw 'Oversized member' }
        [void]$sha.TransformFinalBlock($buffer, 0, 0)
        if (!$Node.Directory -and [BitConverter]::ToString($sha.Hash).Replace('-', '') -ine $Node.Hash) {
            throw 'Unexpected content'
        }
    } finally { $sha.Dispose(); $stream.Dispose() }
}

function Assert-ExactArchive {
    $prefix = 'conest-debug-windows-x64/'
    if ($archive.Entries.Count -ne $central.Count) { throw 'Inconsistent ZIP' }
    $index = 0
    foreach ($entry in $archive.Entries) {
        $record = $central[$index]
        $index++
        if ($record.Raw -cne $entry.FullName) { throw 'Unexpected ZIP name' }
        $raw = $entry.FullName.Replace('\', '/')
        if (!$raw.StartsWith($prefix, [StringComparison]::Ordinal)) { throw 'Invalid ZIP root' }
        $directory = $raw.EndsWith('/')
        $name = $raw.Substring($prefix.Length)
        if (!$name) { $name = '.' }
        elseif ($directory) { $name = $name.Substring(0, $name.Length - 1) }
        $kind = if ($directory) { 16384 } else { 32768 }
        if (!$nodes.ContainsKey($name) -or $record.Mode -notin @(0, $kind) -or
            ($name -ceq '.' -and $raw -cne $prefix)) {
            throw 'Unsupported member'
        }
        $node = $nodes[$name]
        if ($null -ne $node.Entry -or $node.Name -cne $name -or $node.Directory -ne $directory -or
            $node.Size -ne $entry.Length) { throw 'Mismatched or duplicate component' }
        $node.Entry = $entry
        $node.Seen = $true
        while ($name -cne '.') {
            $at = $name.LastIndexOf('/')
            $name = if ($at -ge 0) { $name.Substring(0, $at) } else { '.' }
            if (!$nodes.ContainsKey($name) -or $nodes[$name].Name -cne $name -or !$nodes[$name].Directory) {
                throw 'Ambiguous directory'
            }
            $nodes[$name].Seen = $true
        }
        Copy-Member $node $null
    }
    foreach ($node in $nodes.Values) {
        if (!$node.Seen) { throw 'Missing component' }
    }
}

# Schema 2 adds an independently verified, non-seed collector inventory as
# a separate pinned input. Keep the 16 MiB limit on each private JSON file.
function Assert-Baseline {
    $current = [ConestTrialScan]::Read($baseline.root, $false, $plan.baselineTrialDigest)
    if ($current.Length -ne $approved.Count) { throw 'Changed baseline' }
    foreach ($row in $current) {
        $before = $approved[$row.path]
        if ($null -eq $before -or $row.identity -cne $before.identity -or
            $row.attributes -ne $before.attributes -or $row.links -ne $before.links -or
            $row.size -ne $before.size -or $row.sha256 -cne $before.sha256) {
            throw 'Changed baseline entry'
        }
    }
}

function Read-Clone {
    if ($plan.baselineInventoryPath -isnot [string] -or
        !$plan.baselineInventoryPath.StartsWith($lab + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $plan.baselineTrialDigest -isnot [string] -or $plan.baselineTrialDigest -cnotmatch '\A[a-f0-9]{64}\z') {
        throw 'Missing baseline binding'
    }
    $collector = Join-Path $PSScriptRoot 'windows_qualification.ps1'
    $scriptFile = Open-VerifiedInput $collector $plan.collectorSha256 65536
    try { & $collector -LoadCollector } finally { $scriptFile.Dispose() }
    $inputFile = Open-VerifiedInput $plan.baselineInventoryPath $plan.baselineInventorySha256 16777216
    try {
        $reader = [IO.StreamReader]::new($inputFile, $utf8, $false)
        try { $source = ConvertFrom-Json -InputObject ($reader.ReadToEnd()) } finally { $reader.Dispose() }
    } finally { $inputFile.Dispose() }
    if ($source.root -isnot [string] -or [IO.Path]::GetDirectoryName($source.root) -cne $lab -or
        [IO.Path]::GetFileName($source.root) -cnotmatch '\Aconest-trial-[0-9a-f]{32}\z' -or
        $source.root -ieq $trial -or $source.schema -ne 1 -or $source.seed -isnot [bool] -or
        $source.seed -or $source.entries -isnot [array] -or $source.entries.Count -gt 8192) {
        throw 'Invalid baseline inventory'
    }
    # Pin all ancestors before opening descendants. A profile can be copied
    # only between these two private, disjoint siblings on the same volume.
    $parents = [Collections.Generic.Stack[string]]::new()
    for ($parent = $lab; $parent; $parent = [IO.Path]::GetDirectoryName($parent)) { $parents.Push($parent) }
    foreach ($parent in $parents) {
        $holds.Add([ConestTrialScan]::Hold($parent, $true, '', 0))
    }
    Assert-PrivateDirectory $lab
    foreach ($row in $source.entries) { $approved.Add($row.path, $row) }
    foreach ($file in @('conest_data/conest.vault', 'conest_data/conest_vault_key.json')) {
        if (!$approved.ContainsKey($file) -or $approved[$file].size -le 0) { throw 'Missing profile' }
    }
    if ($approved['data/app.so'].sha256 -ceq $nodes['data/app.so'].Hash -or
        $approved.ContainsKey('conest_data/conest-debug-accounts.json')) { throw 'Unexpected baseline' }
    return $source
}

function Pin-Profile {
    # Read the approved tree before deriving paths from any inventory row.
    Assert-Baseline
    $holds.Add([ConestTrialScan]::Hold($baseline.root, $true, $approved['.'].identity, 0))
    [long]$bytes = 0
    foreach ($node in $nodes.Values) { $bytes += $node.Size }
    $count = $nodes.Count
    foreach ($row in $baseline.entries) {
        if ($row.path -cne 'conest_data' -and !$row.path.StartsWith('conest_data/', [StringComparison]::Ordinal)) {
            continue
        }
        $count++
        $bytes += $row.size
        $directory = [bool]($row.attributes -band 16)
        $relative = $row.path.Replace('/', '\')
        $src = [IO.Path]::Combine($baseline.root, $relative)
        $dst = [IO.Path]::Combine($pending, $relative)
        if ($count -gt 8192 -or $bytes -gt 1073741824 -or $dst.Length -gt 259 -or
            ($directory -and $dst.Length -gt 247) -or [IO.Path]::GetFullPath($dst) -cne $dst -or
            [IO.Path]::GetFullPath($src) -cne $src -or
            !$src.StartsWith($baseline.root + '\', [StringComparison]::Ordinal)) {
            throw 'Invalid clone entry'
        }
        # The approved collector visits parents first. Reject an unordered
        # inventory instead of following an unpinned intermediate component.
        if (!$pinned.Contains([IO.Path]::GetDirectoryName($src))) { throw 'Missing parent lock' }
        $holds.Add([ConestTrialScan]::Hold($src, $directory, $row.identity, $row.size))
        if ($directory) { [void]$pinned.Add($src) }
        $cloneRows.Add([pscustomobject]@{Source=$src; Target=$dst; Directory=$directory; Entry=$row})
    }
    if ($drive.AvailableFreeSpace -lt $bytes + 16777216) { throw 'Insufficient clone space' }
    Add-Type -Namespace Conest -Name FreshTrial -MemberDefinition @'
        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
        public static extern bool CreateDirectory(string path, System.IntPtr security);
'@
}

function Copy-Profile {
    $locks = [Collections.Generic.List[IDisposable]]::new()
    try {
        $locks.Add([ConestTrialScan]::Hold($pending, $true, '', 0))
        Assert-PrivateDirectory $pending
        foreach ($item in $cloneRows) {
            $dst = $item.Target
            if ($item.Directory) {
                if (![Conest.FreshTrial]::CreateDirectory($dst, [IntPtr]::Zero)) { throw 'Occupied profile' }
                $locks.Add([ConestTrialScan]::Hold($dst, $true, '', 0))
            } else {
                $src = [IO.File]::OpenRead($item.Source)
                try {
                    if ($src.Length -ne $item.Entry.size -or
                        (Get-FileHash -InputStream $src -Algorithm SHA256).Hash -ine $item.Entry.sha256) {
                        throw 'Changed source file'
                    }
                    $src.Position = 0
                    $copy = [IO.FileStream]::new($dst, 'CreateNew', 'ReadWrite', 'None')
                    try {
                        $src.CopyTo($copy, 65536)
                        $copy.Flush($true)
                        $copy.Position = 0
                        if ($copy.Length -ne $item.Entry.size -or
                            (Get-FileHash -InputStream $copy -Algorithm SHA256).Hash -ine $item.Entry.sha256) {
                            throw 'Changed clone file'
                        }
                        $locks.Add($copy)
                    } catch { $copy.Dispose(); throw }
                } finally { $src.Dispose() }
            }
            # Only accept lossless copies. Never modify attributes of an
            # existing file to make a source and destination look alike.
            if ([uint32][IO.File]::GetAttributes($dst) -ne $item.Entry.attributes) {
                throw 'Changed clone attributes'
            }
        }
        Assert-Baseline
    } finally { foreach ($lock in $locks) { $lock.Dispose() } }
}

function Write-Trial {
    # A failed run leaves a known pending path for the private adapter. No
    # pre-existing tree is reused, overwritten, or recursively removed.
    if ((Test-Path -LiteralPath $pending) -or (Test-Path -LiteralPath $trial)) { throw 'Occupied trial' }
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($account)
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $account, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    if ($plan.schema -eq 2) {
        # Inherit from the verified private parent. Never apply ACLs to a
        # path after its creation, even if an interrupted job left it behind.
        if (![Conest.FreshTrial]::CreateDirectory($pending, [IntPtr]::Zero)) { throw 'Occupied staging' }
    } else {
        [void][IO.Directory]::CreateDirectory($pending, $acl)
    }
    Assert-PrivateDirectory $pending
    foreach ($prior in [IO.Directory]::EnumerateFileSystemEntries($pending)) { throw 'Occupied staging' }
    foreach ($node in $nodes.Values) {
        if ($node.Directory -and $node.Name -cne '.') {
            [void][IO.Directory]::CreateDirectory($node.Path)
            Assert-PlainPath $node.Path
        }
    }
    foreach ($node in $nodes.Values) {
        if ($node.Directory) { continue }
        $file = [IO.File]::Open($node.Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { Copy-Member $node $file; $file.Flush($true) } finally { $file.Dispose() }
    }
    $profileRoot = Join-Path $pending 'conest_data'
    if (Test-Path -LiteralPath $profileRoot) { throw 'Unexpected profile' }
    if ($plan.schema -eq 2) {
        Copy-Profile
    } else {
        Write-Marker $profileRoot
    }
    [IO.Directory]::Move($pending, $trial)
}

function Write-Marker([string]$profileRoot) {
    [void][IO.Directory]::CreateDirectory($profileRoot)
    Assert-PlainPath $profileRoot
    $marker = @(
        '{',
        '  "version": 1,',
        '  "mode": "portable",',
        '  "unlockMode": "keyFile",',
        '  "automaticStartupChecksEnabled": false',
        '}'
    ) -join "`n"
    $file = [IO.File]::Open((Join-Path $profileRoot 'conest_storage_profile.json'),
        [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = $utf8.GetBytes($marker)
        $file.Write($bytes, 0, $bytes.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
}

function Invoke-Stage {
    $inputFile = Open-VerifiedInput $PlanPath $PlanSha256 16777216
    try {
        $reader = [IO.StreamReader]::new($inputFile, $utf8, $false)
        try { $plan = ConvertFrom-Json -InputObject ($reader.ReadToEnd()) } finally { $reader.Dispose() }
    } finally { $inputFile.Dispose() }
    $account = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $sid = $account.Value
    if (($plan.schema -isnot [int] -and $plan.schema -isnot [long]) -or $plan.schema -notin @(1, 2) -or
        $plan.sid -isnot [string] -or $plan.sid -cne $sid -or $plan.labRoot -isnot [string] -or
        $plan.trialRoot -isnot [string] -or $plan.zipPath -isnot [string] -or $plan.sha256 -isnot [string]) {
        throw 'Invalid trial approval'
    }
    $lab = $plan.labRoot
    $trial = $plan.trialRoot
    $pending = $trial + '.pending'
    Assert-PrivateDirectory $lab
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($lab))
    if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -ne 'NTFS' -or
        [IO.Path]::GetDirectoryName($trial) -cne $lab -or [IO.Path]::GetFileName($trial) -cnotmatch '^conest-trial-[0-9a-f]{32}$' -or
        !$PlanPath.StartsWith($lab + '\', [StringComparison]::OrdinalIgnoreCase) -or
        !$plan.zipPath.StartsWith($lab + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $pending.Length -gt 215 -or (Test-Path -LiteralPath $pending) -or (Test-Path -LiteralPath $trial)) {
        throw 'Invalid destination'
    }
    $nodes = Read-Members
    $stream = Open-VerifiedInput $plan.zipPath $plan.sha256 536870912
    try {
        $central = Read-CentralDirectory $stream
        $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read,
            $true, [Text.Encoding]::GetEncoding(437))
        try {
            Assert-ExactArchive
            $holds = [Collections.Generic.List[IDisposable]]::new()
            try {
                if ($plan.schema -eq 2) {
                    $approved = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
                    $cloneRows = [Collections.Generic.List[object]]::new()
                    $pinned = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                    $baseline = Read-Clone
                    [void]$pinned.Add($baseline.root)
                    Pin-Profile
                }
                Write-Trial
            } finally { foreach ($lock in $holds) { $lock.Dispose() } }
        } finally { $archive.Dispose() }
    } finally { $stream.Dispose() }
    $binding = @('conest-windows-trial-v1', $sid, $trial, $nodes['conest.exe'].Hash,
        $nodes['data/app.so'].Hash, $nodes['conest_native.dll'].Hash, '') -join "`n"
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        [Console]::Out.WriteLine([BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes($binding))).Replace('-', '').ToLowerInvariant())
    } finally { $sha.Dispose() }
}

try {
    Add-Type -AssemblyName System.IO.Compression
    Invoke-Stage
} catch {
    [Console]::Error.WriteLine('Windows trial staging failed. Retain the private staging inputs.')
    exit 1
}

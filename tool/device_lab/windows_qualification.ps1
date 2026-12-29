# Private adapter only. Pass one quiescent synthetic copy on local NTFS.
# Pass the approved digest from windows_trial_stage.ps1 for this exact copy.
# Never pass an archive, personal profile, or shared application directory.
[CmdletBinding()]
param([string]$Root, [string]$TrialDigest, [switch]$Seed, [switch]$LoadCollector)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if ($LoadCollector) {
        # windows_trial_stage.ps1 checks this script's digest before loading.
        if ($Root -or $TrialDigest -or $Seed -or ('ConestTrialScan' -as [type])) {
            throw 'Expected a fresh collector process'
        }
    } elseif ($TrialDigest -cnotmatch '\A[0-9a-f]{64}\z' -or
              $Root -cnotmatch '\A[A-Za-z]:\\[^:\x00-\x1f]+\\conest-trial-[0-9a-f]{32}\z') {
        throw 'Missing trial binding'
    }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

public sealed class ConestTrialScan {
    public sealed class Row {
        public string path, identity, sha256;
        public uint attributes, links, size;
    }
    // BY_HANDLE_FILE_INFORMATION. FILETIME consists of two DWORDs.
    [StructLayout(LayoutKind.Sequential)]
    struct Info {
        public uint attrs, createdLo, createdHi, accessLo, accessHi, writtenLo, writtenHi;
        public uint volume, sizeHi, size, links, idHi, idLo;
        public string Id { get { return volume.ToString("x8") + ":" + idHi.ToString("x8") + idLo.ToString("x8"); } }
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string path, uint access, uint share,
        IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll")]
    static extern bool GetFileInformationByHandle(SafeFileHandle h, out Info info);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern uint GetFinalPathNameByHandle(SafeFileHandle h, StringBuilder path, uint size, uint flags);

    const string Profile = "conest_data", Marker = "conest_storage_profile.json";
    const string MarkerHash = "d20a0fe403ad2fdb55ac3bd2540544c2cc01d62aa2ed7ba3a96397fb2a35ae0d";
    const uint OpenReparsePoint = 0x00200000, BackupSemantics = 0x02000000;
    const uint Unsupported = 0x00441440; // recall, offline, reparse, device
    readonly List<Row> rows = new List<Row>();
    readonly Dictionary<string, bool> ids = new Dictionary<string, bool>();
    uint volume;
    long total;
    bool seed;
    string trialDigest;

    static void Check(bool ok) {
        if (!ok) throw new InvalidDataException();
    }

    static SafeFileHandle Open(string file, bool ancestor) {
        // Keep ancestors open without delete sharing for the entire descent.
        return CreateFile(file, ancestor ? 0x80u : 0x80000000u, ancestor ? 3u : 1u,
                          IntPtr.Zero, 3, OpenReparsePoint | BackupSemantics, IntPtr.Zero);
    }

    static Info Stat(SafeFileHandle h, string file) {
        Info info;
        Check(!h.IsInvalid);
        Check(GetFileInformationByHandle(h, out info));
        Check((info.attrs & Unsupported) == 0 && (info.idLo | info.idHi) != 0);
        var actual = new StringBuilder(2048);
        uint n = GetFinalPathNameByHandle(h, actual, 2048, 0);
        Check(n > 0 && n < 2048 && String.Equals(actual.ToString(), @"\\?\" + file,
              StringComparison.OrdinalIgnoreCase));
        return info;
    }

    static void Unchanged(SafeFileHandle h, string file, Info before) {
        Info after = Stat(h, file);
        Check(after.Id == before.Id && after.attrs == before.attrs && after.links == before.links &&
              after.sizeHi == before.sizeHi && after.size == before.size &&
              after.writtenLo == before.writtenLo && after.writtenHi == before.writtenHi);
    }

    // Keep an approved entry pinned between verification and copying. New
    // directories have no prior identity. Files must always match one.
    public static SafeFileHandle Hold(string file, bool directory, string identity, long bytes) {
        var h = Open(file, directory && String.IsNullOrEmpty(identity));
        try {
            Info info = Stat(h, file);
            Check(((info.attrs & 16) != 0) == directory);
            Check((directory && String.IsNullOrEmpty(identity)) || identity == info.Id);
            Check(directory || (info.links == 1 && info.sizeHi == 0 && info.size == bytes));
            return h;
        } catch { h.Dispose(); throw; }
    }

    void Visit(string file, string path, int depth, bool launchFile = false) {
        Check(depth <= 64 && rows.Count < 8192 && path.Length <= 1024);
        using (var h = Open(file, false)) {
            Info info = Stat(h, file);
            bool dir = (info.attrs & 16) != 0;
            Check(info.volume == volume && info.links > 0);
            ids.Add(info.Id, true); // duplicate file or directory identity fails
            var row = new Row { path = path, identity = info.Id, attributes = info.attrs, links = info.links };
            rows.Add(row);
            bool marker = path == Profile + "/" + Marker;
            Check((path != Profile || dir) && (!marker || !dir));
            if (launchFile) Check(!dir && info.size > 0 && info.size <= 201326592);
            if (dir) {
                // Check the synthetic marker before touching any profile payload.
                string first = path == "." ? Profile : path == Profile ? Marker : null;
                if (first != null) Child(file, path, first, depth);
                foreach (string child in Directory.EnumerateFileSystemEntries(file)) {
                    string name = Path.GetFileName(child);
                    if (name == first) continue;
                    // Already hashed and held open until the scan finishes.
                    if ((path == "." && (name == "conest.exe" || name == "conest_native.dll")) ||
                        (path == "data" && name == "app.so")) continue;
                    Check(!seed || path != Profile);
                    Child(file, path, name, depth);
                }
                Unchanged(h, file, info);
            } else {
                Check(info.links == 1 && info.sizeHi == 0 && (total += info.size) <= 1073741824);
                Check(!marker || info.size == 109);
                row.size = info.size;
                using (var stream = new FileStream(h, FileAccess.Read, 65536, false))
                using (var sha = SHA256.Create()) {
                    row.sha256 = BitConverter.ToString(sha.ComputeHash(stream)).Replace("-", "").ToLowerInvariant();
                    Check(stream.Position == info.size && (!marker || row.sha256 == MarkerHash));
                    Unchanged(h, file, info);
                }
            }
        }
    }

    void Child(string parent, string path, string name, int depth) {
        Visit(Path.Combine(parent, name), path == "." ? name : path + "/" + name, depth + 1);
    }

    static void CheckPrivate(string path, SecurityIdentifier sid) {
        var acl = new DirectorySecurity(path, AccessControlSections.Owner | AccessControlSections.Access);
        Check(acl.GetOwner(typeof(SecurityIdentifier)).Equals(sid));
        bool owned = false;
        foreach (FileSystemAccessRule rule in acl.GetAccessRules(true, true, typeof(SecurityIdentifier))) {
            if (rule.AccessControlType != AccessControlType.Allow) continue;
            string user = rule.IdentityReference.Value;
            Check(user == sid.Value || user == "S-1-5-18" || user == "S-1-5-32-544");
            if (user == sid.Value) owned = true;
        }
        Check(owned);
    }

    void ReadTrial(string root) {
        // Descend holds every ancestor. Pin both directories and the launch
        // files without delete or write sharing through the profile scan.
        string data = Path.Combine(root, "data");
        string exe = Path.Combine(root, "conest.exe");
        string app = Path.Combine(data, "app.so");
        string native = Path.Combine(root, "conest_native.dll");
        using (var identity = WindowsIdentity.GetCurrent())
        using (var trial = Open(root, false)) {
            Check((Stat(trial, root).attrs & 16) != 0);
            CheckPrivate(Path.GetDirectoryName(root), identity.User);
            CheckPrivate(root, identity.User);
            using (var assets = Open(data, false)) {
                Check((Stat(assets, data).attrs & 16) != 0);
                using (var runner = Open(exe, false))
                using (var image = Open(app, false))
                using (var library = Open(native, false)) {
                    Check(!runner.IsInvalid && !image.IsInvalid && !library.IsInvalid);
                    Visit(exe, "conest.exe", 1, true);
                    Visit(app, "data/app.so", 2, true);
                    Visit(native, "conest_native.dll", 1, true);
                    string binding = String.Join("\n", new [] { "conest-windows-trial-v1",
                        identity.User.Value, root, rows[0].sha256, rows[1].sha256, rows[2].sha256, "" });
                    using (var sha = SHA256.Create()) {
                        byte[] digest = sha.ComputeHash(new UTF8Encoding(false, true).GetBytes(binding));
                        Check(BitConverter.ToString(digest).Replace("-", "").ToLowerInvariant() == trialDigest);
                    }
                    Visit(root, ".", 0);
                }
            }
        }
    }

    void Descend(string parent, string[] parts, int i) {
        if (i == parts.Length) { ReadTrial(parent); return; }
        using (var h = Open(parent, true)) {
            Info info = Stat(h, parent);
            if (i == 0) volume = info.volume;
            Check((info.attrs & 16) != 0 && info.volume == volume);
            Descend(Path.Combine(parent, parts[i]), parts, i + 1);
        }
    }

    public static Row[] Read(string root, bool seed, string trialDigest) {
        Check(root.Length > 3 && root.Length <= 1024 && root.Substring(1, 2) == @":\" &&
              root.IndexOf(':', 2) == -1 && Path.GetFullPath(root) == root && !root.EndsWith(@"\"));
        var drive = new DriveInfo(root.Substring(0, 3));
        Check(drive.DriveType == DriveType.Fixed && drive.DriveFormat == "NTFS");
        string[] parts = root.Substring(3).Split('\\');
        Check(parts.Length <= 64);
        var scan = new ConestTrialScan { seed = seed, trialDigest = trialDigest };
        scan.Descend(root.Substring(0, 3), parts, 0);
        return scan.rows.ToArray();
    }
}
'@
    if ($LoadCollector) { return }
    $rows = [ConestTrialScan]::Read($Root, $Seed.IsPresent, $TrialDigest)
    $inventory = @{schema = 1; root = $Root; seed = $Seed.IsPresent; entries = $rows}
    $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
    $bytes = $utf8.GetBytes(($inventory | ConvertTo-Json -Compress -Depth 4))
    if ($bytes.Length -gt 16777216) { throw 'Inventory too large' }
    $output = [Console]::OpenStandardOutput()
    $output.Write($bytes, 0, $bytes.Length)
    $output.Flush()
} catch {
    [Console]::Error.WriteLine('Unable to verify an independent Windows trial copy.')
    exit 1
}

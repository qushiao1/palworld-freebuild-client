[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$GameRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$NativeRuntimeContractId = 'freebuild-native-runtime/24181527/v1'
$RuntimeStatusRelativePath = 'Scripts\FreeBuildNative.status.log'

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace FreeBuild.UninstallSecurity {
    public static class NativeFs {
        const uint FILE_READ_ATTRIBUTES = 0x00000080;
        const uint FILE_SHARE_READ = 0x1;
        const uint FILE_SHARE_WRITE = 0x2;
        const uint OPEN_EXISTING = 3;
        const uint FILE_ATTRIBUTE_DIRECTORY = 0x10;
        const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
        const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        const int FileAttributeTagInfo = 9;

        [StructLayout(LayoutKind.Sequential)]
        struct FILE_ATTRIBUTE_TAG_INFO {
            public uint FileAttributes;
            public uint ReparseTag;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(
            string path, uint access, uint share, IntPtr security,
            uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(
            SafeFileHandle file, StringBuilder path, uint pathLength, uint flags);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandleEx(
            SafeFileHandle file, int infoClass,
            out FILE_ATTRIBUTE_TAG_INFO info, uint size);

        static Exception Error(string operation) {
            int error = Marshal.GetLastWin32Error();
            return new Win32Exception(error, operation + " failed (Win32 " + error + ").");
        }

        static SafeFileHandle Open(string path, uint access, uint share, uint disposition, uint flags) {
            SafeFileHandle handle = CreateFileW(
                path, access, share, IntPtr.Zero, disposition, flags, IntPtr.Zero);
            if (handle.IsInvalid) {
                handle.Dispose();
                throw Error("CreateFileW(" + path + ")");
            }
            return handle;
        }

        static void RequireDirectory(SafeFileHandle handle) {
            FILE_ATTRIBUTE_TAG_INFO info;
            if (!GetFileInformationByHandleEx(
                    handle, FileAttributeTagInfo, out info,
                    (uint)Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO)))) {
                throw Error("GetFileInformationByHandleEx");
            }
            if ((info.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
                throw new IOException("Refusing reparse point tag 0x" + info.ReparseTag.ToString("X8") + ".");
            }
            if ((info.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                throw new IOException("Expected a directory handle.");
            }
        }

        public static SafeFileHandle LockDirectory(string path) {
            SafeFileHandle handle = Open(
                path, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE,
                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT);
            try { RequireDirectory(handle); return handle; }
            catch { handle.Dispose(); throw; }
        }

        public static string FinalDosPath(SafeFileHandle handle) {
            int capacity = 512;
            for (;;) {
                StringBuilder buffer = new StringBuilder(capacity);
                uint length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
                if (length == 0) throw Error("GetFinalPathNameByHandleW");
                if (length < buffer.Capacity) return buffer.ToString();
                capacity = checked((int)length + 1);
            }
        }
    }
}
'@

function Convert-StableFinalPath {
    param([Parameter(Mandatory)][string]$Path)
    if ($Path.StartsWith('\\?\UNC\', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "UNC paths are not supported for a stable filesystem anchor: $Path"
    }
    $normalized = if ($Path.StartsWith('\\?\', [System.StringComparison]::Ordinal)) {
        $Path.Substring(4)
    }
    else {
        $Path
    }
    $full = [System.IO.Path]::GetFullPath($normalized)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $root
    }
    return $full.TrimEnd('\', '/')
}

function Assert-StableHandlePath {
    param(
        [Parameter(Mandatory)]$Handle,
        [Parameter(Mandatory)][string]$ExpectedPath,
        [Parameter(Mandatory)][string]$Label
    )
    $actual = Convert-StableFinalPath -Path ([FreeBuild.UninstallSecurity.NativeFs]::FinalDosPath($Handle))
    $expected = Convert-StableFinalPath -Path $ExpectedPath
    if (-not $actual.Equals($expected, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "$Label final handle path mismatch. Expected '$expected'; found '$actual'."
    }
}

function Open-StableDirectoryChains {
    param([Parameter(Mandatory)][string[]]$Paths)
    $anchors = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    try {
        if ($Paths.Count -eq 0) {
            throw 'At least one stable directory-chain root is required.'
        }
        $firstFullPath = [System.IO.Path]::GetFullPath($Paths[0])
        $anchorRoot = [System.IO.Path]::GetPathRoot($firstFullPath)
        if ([string]::IsNullOrWhiteSpace($anchorRoot)) {
            throw "Stable directory-chain root has no local volume root: $firstFullPath"
        }
        foreach ($path in $Paths) {
            $full = [System.IO.Path]::GetFullPath($path)
            $pathRoot = [System.IO.Path]::GetPathRoot($full)
            if (-not $pathRoot.Equals($anchorRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Stable directory-chain target must remain on local volume '$anchorRoot': $full"
            }
            $candidates = [System.Collections.Generic.List[string]]::new()
            $candidates.Add($anchorRoot)
            $current = $anchorRoot
            foreach ($segment in @([System.IO.Path]::GetRelativePath($anchorRoot, $full) -split '[\\/]' | Where-Object { $_ -and $_ -ne '.' })) {
                $current = Join-Path $current $segment
                $candidates.Add($current)
            }
            foreach ($candidate in $candidates) {
                $candidateFull = Convert-StableFinalPath -Path $candidate
                if ($seen.ContainsKey($candidateFull)) {
                    continue
                }
                $handle = [FreeBuild.UninstallSecurity.NativeFs]::LockDirectory($candidate)
                try {
                    Assert-StableHandlePath -Handle $handle -ExpectedPath $candidate -Label 'stable directory anchor'
                }
                catch {
                    $handle.Dispose()
                    throw
                }
                $anchors.Add([PSCustomObject]@{
                    handle = $handle
                    expectedPath = $candidateFull
                })
                $seen[$candidateFull] = $true
            }
        }
        return $anchors
    }
    catch {
        for ($index = $anchors.Count - 1; $index -ge 0; $index--) {
            $anchors[$index].handle.Dispose()
        }
        throw
    }
}

function Assert-StableDirectoryAnchors {
    param([AllowNull()][object[]]$Anchors)
    foreach ($anchor in @($Anchors)) {
        Assert-StableHandlePath `
            -Handle $anchor.handle `
            -ExpectedPath ([string]$anchor.expectedPath) `
            -Label 'stable directory anchor'
    }
}

function Close-StableHandles {
    param([AllowNull()][object[]]$Anchors)
    $items = @($Anchors)
    for ($index = $items.Count - 1; $index -ge 0; $index--) {
        if ($null -ne $items[$index]) {
            $items[$index].handle.Dispose()
        }
    }
}

function Close-StableHandlesAtOrBelow {
    param(
        [AllowNull()][object[]]$Anchors,
        [Parameter(Mandatory)][string]$Root
    )
    $rootFull = Convert-StableFinalPath -Path $Root
    $rootPrefix = $rootFull.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $remaining = [System.Collections.Generic.List[object]]::new()
    foreach ($anchor in @($Anchors)) {
        $expectedPath = Convert-StableFinalPath -Path ([string]$anchor.expectedPath)
        if ($expectedPath.Equals($rootFull, [System.StringComparison]::OrdinalIgnoreCase) -or
            $expectedPath.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $anchor.handle.Dispose()
        }
        else {
            $remaining.Add($anchor)
        }
    }
    return @($remaining)
}

function Assert-UninstallAnchors {
    param(
        [AllowNull()][object[]]$DirectoryAnchors,
        [AllowNull()]$StateRootAnchor,
        [AllowNull()]$TransactionBaseAnchor,
        [AllowNull()]$TransactionRootAnchor
    )
    Assert-StableDirectoryAnchors -Anchors $DirectoryAnchors
    if ($null -ne $StateRootAnchor) {
        Assert-StableHandlePath `
            -Handle $StateRootAnchor.handle `
            -ExpectedPath ([string]$StateRootAnchor.expectedPath) `
            -Label 'uninstall state root anchor'
    }
    if ($null -ne $TransactionBaseAnchor) {
        Assert-StableHandlePath `
            -Handle $TransactionBaseAnchor.handle `
            -ExpectedPath ([string]$TransactionBaseAnchor.expectedPath) `
            -Label 'uninstall transaction base anchor'
    }
    if ($null -ne $TransactionRootAnchor) {
        Assert-StableHandlePath `
            -Handle $TransactionRootAnchor.handle `
            -ExpectedPath ([string]$TransactionRootAnchor.expectedPath) `
            -Label 'uninstall transaction root anchor'
    }
}

function Resolve-ExistingDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "$Label directory is missing: $Path"
    }
    return [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Path).Path)
}

function Assert-DescendantPath {
    param(
        [Parameter(Mandatory)][string]$Candidate,
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Label
    )
    $candidateFull = [System.IO.Path]::GetFullPath($Candidate)
    $rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
    $rootPrefix = $rootFull + [System.IO.Path]::DirectorySeparatorChar
    if (-not $candidateFull.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "$Label must stay below '$rootFull'; resolved path was '$candidateFull'."
    }

    $pathsToInspect = [System.Collections.Generic.List[string]]::new()
    $pathsToInspect.Add($rootFull)
    $currentPath = $rootFull
    $relativePath = [System.IO.Path]::GetRelativePath($rootFull, $candidateFull)
    foreach ($segment in @($relativePath -split '[\\/]' | Where-Object { $_ -and $_ -ne '.' })) {
        $currentPath = Join-Path $currentPath $segment
        $pathsToInspect.Add($currentPath)
    }
    foreach ($pathToInspect in $pathsToInspect) {
        if (Test-Path -LiteralPath $pathToInspect) {
            $attributes = (Get-Item -LiteralPath $pathToInspect -Force).Attributes
            if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "$Label crosses a reparse point (junction/symbolic link), which is not allowed: $pathToInspect"
            }
        }
    }
    return $candidateFull
}

function Assert-NoReparsePointsInTree {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Root)) {
        return
    }

    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push([System.IO.Path]::GetFullPath($Root))
    while ($pending.Count -gt 0) {
        $currentPath = $pending.Pop()
        $currentItem = Get-Item -LiteralPath $currentPath -Force
        if (($currentItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Label contains a reparse point (junction/symbolic link), which is not allowed: $currentPath"
        }
        if (-not $currentItem.PSIsContainer) {
            continue
        }

        foreach ($child in @(Get-ChildItem -LiteralPath $currentPath -Force)) {
            if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "$Label contains a reparse point (junction/symbolic link), which is not allowed: $($child.FullName)"
            }
            if ($child.PSIsContainer) {
                $pending.Push($child.FullName)
            }
        }
    }
}

function Assert-PathEqual {
    param(
        [Parameter(Mandatory)][string]$Actual,
        [Parameter(Mandatory)][string]$Expected,
        [Parameter(Mandatory)][string]$Label
    )
    $actualFull = [System.IO.Path]::GetFullPath($Actual).TrimEnd('\', '/')
    $expectedFull = [System.IO.Path]::GetFullPath($Expected).TrimEnd('\', '/')
    if (-not $actualFull.Equals($expectedFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "$Label path mismatch. Expected '$expectedFull'; found '$actualFull'."
    }
}

function Get-TreeSnapshot {
    param([Parameter(Mandatory)][string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        return @()
    }
    $rootFull = [System.IO.Path]::GetFullPath($Root)
    Assert-NoReparsePointsInTree -Root $rootFull -Label 'snapshot source'
    return @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -Force | ForEach-Object {
        [PSCustomObject]@{
            relativePath = [System.IO.Path]::GetRelativePath($rootFull, $_.FullName)
            sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
    } | Sort-Object relativePath)
}

function Assert-SnapshotsEqual {
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Expected,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Actual,
        [Parameter(Mandatory)][string]$Label
    )
    $Expected = @($Expected)
    $Actual = @($Actual)
    $expectedJson = @($Expected | Sort-Object relativePath) | ConvertTo-Json -Depth 5 -Compress
    $actualJson = @($Actual | Sort-Object relativePath) | ConvertTo-Json -Depth 5 -Compress
    if ($expectedJson -ne $actualJson) {
        throw "$Label tree hash verification failed."
    }
}

function Assert-RuntimeStatusLog {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$RelativePath
    )
    $path = Join-Path $Root $RelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Runtime status log is missing or is not a file: $path"
    }
    $item = Get-Item -LiteralPath $path -Force
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Runtime status log must be a regular non-reparse file: $path"
    }
    $stream = [System.IO.FileStream]::new(
        $path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    try {
        if ($stream.Length -le 0 -or $stream.Length -gt 16384) {
            throw "Runtime status log size must be between 1 and 16384 bytes; found $($stream.Length)."
        }
        $bytes = [byte[]]::new([int]$stream.Length)
        $offset = 0
        while ($offset -lt $bytes.Length) {
            $read = $stream.Read($bytes, $offset, $bytes.Length - $offset)
            if ($read -le 0) {
                throw 'Runtime status log ended before its declared length.'
            }
            $offset += $read
        }
    }
    finally {
        $stream.Dispose()
    }

    for ($index = 0; $index -lt $bytes.Length; $index++) {
        $value = $bytes[$index]
        if ($value -eq 13) {
            if ($index + 1 -ge $bytes.Length -or $bytes[$index + 1] -ne 10) {
                throw 'Runtime status log must use CRLF line endings.'
            }
            $index++
            continue
        }
        if ($value -eq 10) {
            throw 'Runtime status log must use CRLF line endings.'
        }
        if ($value -lt 0x20 -or $value -gt 0x7E) {
            throw 'Runtime status log must contain printable ASCII plus CRLF only.'
        }
    }
    if ($bytes.Length -lt 2 -or $bytes[$bytes.Length - 2] -ne 13 -or $bytes[$bytes.Length - 1] -ne 10) {
        throw 'Runtime status log must end with CRLF.'
    }

    $text = [Text.ASCIIEncoding]::new().GetString($bytes)
    $lines = @($text.Substring(0, $text.Length - 2) -split "`r`n")
    if ($lines.Count -eq 0 -or
        $lines[0] -cnotmatch '^\[FreeBuildNativeSupport\] NATIVE_STATUS=(HOOK_ACTIVE|UNSUPPORTED_BUILD|PIN_FAILED|HOOK_FAILED)$') {
        throw 'Runtime status log first line must contain an allowlisted NATIVE_STATUS value.'
    }
    for ($lineIndex = 1; $lineIndex -lt $lines.Count; $lineIndex++) {
        $line = $lines[$lineIndex]
        if ($line -ceq '[FreeBuildNativeSupport] NATIVE_WARNING=TARGET_CACHE_FLUSH_FAILED') {
            continue
        }
        if ($line -cmatch '^\[FreeBuildNativeSupport\] NATIVE_GATE original=25 override=60 count=(1|10|100|[1-9][0-9]*000)$') {
            continue
        }
        if ($line -cmatch '^\[FreeBuildNativeSupport\] NATIVE_CONNECTIVITY original=0 override=1 count=(1|10|100|1000)$') {
            continue
        }
        if ($line -cmatch '^\[FreeBuildNativeSupport\] NATIVE_AUTH_OVERLAP before=[01] after=0 count=(1|10|100|1000)$') {
            continue
        }
        if ($line -cmatch '^\[FreeBuildNativeSupport\] NATIVE_AUTH_FINAL result=([0-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5]) count=(1|10|100|1000)$') {
            continue
        }
        throw "Runtime status log line $($lineIndex + 1) must be the allowlisted warning or an exact NATIVE_GATE/NATIVE_CONNECTIVITY/NATIVE_AUTH count milestone."
    }
}

function Get-DeployedSnapshotForManifest {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][Int64]$SchemaVersion,
        [Parameter(Mandatory)][bool]$AllowRuntimeStatus,
        [Parameter(Mandatory)][string]$Label
    )
    $snapshot = @(Get-TreeSnapshot -Root $Root)
    if ($SchemaVersion -ne 2 -or -not $AllowRuntimeStatus) {
        return $snapshot
    }
    $runtimeRecords = @($snapshot | Where-Object { [string]$_.relativePath -ceq $RuntimeStatusRelativePath })
    if ($runtimeRecords.Count -gt 1) {
        throw "$Label contains duplicate runtime status log records."
    }
    if ($runtimeRecords.Count -eq 1) {
        Assert-RuntimeStatusLog -Root $Root -RelativePath $RuntimeStatusRelativePath
        return @($snapshot | Where-Object { [string]$_.relativePath -cne $RuntimeStatusRelativePath })
    }
    return $snapshot
}

function Copy-DirectoryVerified {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
        throw "$Label source directory is missing: $Source"
    }
    if (Test-Path -LiteralPath $Destination) {
        throw "$Label destination must not exist before copy: $Destination"
    }
    Assert-NoReparsePointsInTree -Root $Source -Label "$Label source"
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $Destination) -Force)
    Copy-Item -LiteralPath $Source -Destination $Destination -Recurse -Force
    Assert-SnapshotsEqual -Expected (Get-TreeSnapshot -Root $Source) -Actual (Get-TreeSnapshot -Root $Destination) -Label $Label
}

function Remove-DirectoryBelowMods {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ModsRoot,
        [Parameter(Mandatory)][string]$Label
    )
    $safePath = Assert-DescendantPath -Candidate $Path -Root $ModsRoot -Label $Label
    if (Test-Path -LiteralPath $safePath) {
        Assert-NoReparsePointsInTree -Root $safePath -Label $Label
        Remove-Item -LiteralPath $safePath -Recurse -Force
    }
}

function Assert-GameStoppedForRoot {
    param([Parameter(Mandatory)][string]$ResolvedGameRoot)

    $gameRootPrefix = $ResolvedGameRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $unknownPathCount = 0
    foreach ($process in @(Get-Process -Name 'Palworld-Win64-Shipping', 'Palworld' -ErrorAction SilentlyContinue)) {
        $processPath = $null
        try {
            $processPath = $process.Path
        }
        catch {
            $processPath = $null
        }

        if ([string]::IsNullOrWhiteSpace([string]$processPath)) {
            $unknownPathCount++
            continue
        }
        $processPathFull = [System.IO.Path]::GetFullPath([string]$processPath)
        if ($processPathFull.StartsWith($gameRootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Palworld is running from the selected game root (PID $($process.Id)). Exit the game before uninstalling the prototype."
        }
    }

    if ($unknownPathCount -gt 0) {
        $temporaryRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        if (-not $ResolvedGameRoot.StartsWith($temporaryRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw 'Palworld is running and its executable path could not be inspected. Exit the game before uninstalling the prototype.'
        }
    }
}

function Get-NativeRuntimeUninstallContract {
    param([Parameter(Mandatory)][string]$RepositoryRoot)

    $contractPath = Join-Path $RepositoryRoot 'tests\expected-settings.json'
    if (-not (Test-Path -LiteralPath $contractPath -PathType Leaf)) {
        throw "Native runtime contract is missing: $contractPath"
    }
    $contract = Get-Content -LiteralPath $contractPath -Raw | ConvertFrom-Json
    if ($contract.nativeRuntime -isnot [PSCustomObject]) {
        throw 'expected-settings nativeRuntime must be a JSON object.'
    }
    $expectedRelativePath = 'src/Probe/FreeBuildProbe/Scripts/FreeBuildNative.dll'
    if ([string]$contract.nativeRuntime.relativePath -cne $expectedRelativePath) {
        throw "Native runtime contract relativePath must be '$expectedRelativePath'."
    }
    $rawSize = $contract.nativeRuntime.size
    if (($rawSize -isnot [Int64] -and $rawSize -isnot [Int32]) -or [Int64]$rawSize -le 0) {
        throw 'Native runtime contract size must be a positive JSON integer.'
    }
    $sha256 = [string]$contract.nativeRuntime.sha256
    if ($sha256 -cnotmatch '^[0-9A-F]{64}$') {
        throw 'Native runtime contract SHA-256 must be exactly 64 uppercase hexadecimal characters.'
    }
    return [PSCustomObject]@{
        probeRelativePath = 'Scripts/FreeBuildNative.dll'
        size = [Int64]$rawSize
        sha256 = $sha256
    }
}

function Assert-JsonObjectShape {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string[]]$PropertyNames,
        [Parameter(Mandatory)][string]$Label
    )
    if ($Value -isnot [PSCustomObject]) {
        throw "$Label must be a JSON object."
    }
    $actualNames = @($Value.PSObject.Properties.Name | Sort-Object -CaseSensitive)
    $expectedNames = @($PropertyNames | Sort-Object -CaseSensitive)
    $actualShape = $actualNames | ConvertTo-Json -Compress
    $expectedShape = $expectedNames | ConvertTo-Json -Compress
    if ($actualShape -cne $expectedShape) {
        throw "$Label has an invalid property set. Expected '$($expectedNames -join ', ')'; found '$($actualNames -join ', ')'."
    }
}

function Assert-JsonString {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Label,
        [switch]$AllowEmpty
    )
    if ($Value -isnot [string] -or (-not $AllowEmpty -and [string]::IsNullOrWhiteSpace($Value))) {
        $suffix = if ($AllowEmpty) { '' } else { ' containing a value' }
        throw "$Label must be a JSON string$suffix."
    }
}

function Assert-JsonInteger {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Label
    )
    if ($Value -isnot [Int64] -and $Value -isnot [Int32]) {
        throw "$Label must be a JSON integer."
    }
}

function Assert-JsonBoolean {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Label
    )
    if ($Value -isnot [bool]) {
        throw "$Label must be a JSON Boolean."
    }
}

function Assert-JsonArray {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Label
    )
    if ($Value -isnot [System.Object[]]) {
        throw "$Label must be a JSON array."
    }
}

function Assert-ManifestRelativePath {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Label
    )
    Assert-JsonString -Value $Value -Label $Label
    if ([System.IO.Path]::IsPathRooted($Value) -or $Value.Contains('/') -or $Value.Contains(':')) {
        throw "$Label must be a relative Windows path using backslash separators."
    }
    $segments = @($Value -split '\\')
    if ($segments.Count -eq 0 -or @($segments | Where-Object {
        [string]::IsNullOrWhiteSpace($_) -or $_ -in @('.', '..') -or $_.EndsWith('.') -or $_.EndsWith(' ')
    }).Count -gt 0) {
        throw "$Label contains an unsafe path segment."
    }
}

function Assert-ManifestHash {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][string]$Label
    )
    Assert-JsonString -Value $Value -Label $Label
    if ($Value -cnotmatch '^[0-9A-F]{64}$') {
        throw "$Label must be exactly 64 uppercase hexadecimal characters."
    }
}

function Assert-ManifestFileRecords {
    param(
        [AllowNull()]$Records,
        [Parameter(Mandatory)][ValidateSet('deployed', 'prior')][string]$Kind,
        [Parameter(Mandatory)][string]$Label
    )
    Assert-JsonArray -Value $Records -Label $Label
    $seenPaths = @{}
    for ($recordIndex = 0; $recordIndex -lt $Records.Count; $recordIndex++) {
        $record = $Records[$recordIndex]
        $recordLabel = "$Label[$recordIndex]"
        $properties = if ($Kind -ceq 'deployed') {
            @('relativePath', 'sourceSha256', 'deployedSha256')
        }
        else {
            @('relativePath', 'sha256')
        }
        Assert-JsonObjectShape -Value $record -PropertyNames $properties -Label $recordLabel
        Assert-ManifestRelativePath -Value $record.relativePath -Label "$recordLabel.relativePath"
        if ($seenPaths.ContainsKey($record.relativePath)) {
            throw "$Label contains duplicate relativePath '$($record.relativePath)'."
        }
        $seenPaths[$record.relativePath] = $true
        if ($Kind -ceq 'deployed') {
            Assert-ManifestHash -Value $record.sourceSha256 -Label "$recordLabel.sourceSha256"
            Assert-ManifestHash -Value $record.deployedSha256 -Label "$recordLabel.deployedSha256"
        }
        else {
            Assert-ManifestHash -Value $record.sha256 -Label "$recordLabel.sha256"
        }
    }
}

function Assert-InstallManifestSchema {
    param(
        [Parameter(Mandatory)]$Manifest,
        [Parameter(Mandatory)][string]$ExpectedContractId
    )
    if ($Manifest -isnot [PSCustomObject]) {
        throw 'Install manifest root must be a JSON object.'
    }
    if (-not $Manifest.PSObject.Properties['schemaVersion']) {
        throw 'Install manifest is missing schemaVersion.'
    }
    Assert-JsonInteger -Value $Manifest.schemaVersion -Label 'manifest schemaVersion'
    $schemaVersion = [Int64]$Manifest.schemaVersion
    if ($schemaVersion -notin @(1, 2)) {
        throw "Unsupported install manifest schema version: $schemaVersion"
    }
    $topLevelProperties = @(
        'schemaVersion', 'installedAtUtc', 'gameRoot', 'steamBuildId',
        'palSchemaVersion', 'ue4ssVersion', 'installations'
    )
    if ($schemaVersion -eq 2) {
        $topLevelProperties += 'contractId'
    }
    Assert-JsonObjectShape -Value $Manifest -PropertyNames $topLevelProperties -Label 'install manifest'
    Assert-JsonString -Value $Manifest.installedAtUtc -Label 'manifest installedAtUtc'
    Assert-JsonString -Value $Manifest.gameRoot -Label 'manifest gameRoot'
    Assert-JsonString -Value $Manifest.steamBuildId -Label 'manifest steamBuildId'
    Assert-JsonString -Value $Manifest.palSchemaVersion -Label 'manifest palSchemaVersion'
    Assert-JsonString -Value $Manifest.ue4ssVersion -Label 'manifest ue4ssVersion'
    if ($schemaVersion -eq 2) {
        Assert-JsonString -Value $Manifest.contractId -Label 'manifest contractId'
        if ($Manifest.contractId -cne $ExpectedContractId) {
            throw "Install manifest contractId must be '$ExpectedContractId'."
        }
    }
    Assert-JsonArray -Value $Manifest.installations -Label 'manifest installations'
    if ($Manifest.installations.Count -ne 2) {
        throw "Install manifest must contain exactly two installations; found $($Manifest.installations.Count)."
    }
    for ($installationIndex = 0; $installationIndex -lt $Manifest.installations.Count; $installationIndex++) {
        $installation = $Manifest.installations[$installationIndex]
        $installationLabel = "manifest installations[$installationIndex]"
        Assert-JsonObjectShape -Value $installation -PropertyNames @(
            'name', 'sourcePath', 'destinationPath', 'existedBefore',
            'backupPath', 'priorFiles', 'files'
        ) -Label $installationLabel
        Assert-JsonString -Value $installation.name -Label "$installationLabel.name"
        Assert-JsonString -Value $installation.sourcePath -Label "$installationLabel.sourcePath"
        Assert-JsonString -Value $installation.destinationPath -Label "$installationLabel.destinationPath"
        Assert-JsonBoolean -Value $installation.existedBefore -Label "$installationLabel.existedBefore"
        if ($schemaVersion -eq 2) {
            Assert-ManifestFileRecords -Records $installation.priorFiles -Kind prior -Label "$installationLabel.priorFiles"
        }
        elseif ($null -eq $installation.priorFiles) {
            if ($installation.existedBefore) {
                throw "$installationLabel.priorFiles cannot be JSON null when legacy existedBefore is true."
            }
            $installation.priorFiles = @()
        }
        elseif ($installation.priorFiles -is [PSCustomObject]) {
            if (-not $installation.existedBefore) {
                throw "$installationLabel.priorFiles must be empty or JSON null when legacy existedBefore is false."
            }
            $legacyPriorRecords = @($installation.priorFiles)
            Assert-ManifestFileRecords -Records $legacyPriorRecords -Kind prior -Label "$installationLabel.priorFiles"
            $installation.priorFiles = $legacyPriorRecords
        }
        else {
            Assert-ManifestFileRecords -Records $installation.priorFiles -Kind prior -Label "$installationLabel.priorFiles"
        }
        Assert-ManifestFileRecords -Records $installation.files -Kind deployed -Label "$installationLabel.files"
        if ($schemaVersion -eq 2 -and @($installation.files | Where-Object {
            [string]$_.relativePath -ceq $RuntimeStatusRelativePath
        }).Count -gt 0) {
            throw "$installationLabel.files must not claim the schema-2 runtime-owned status log."
        }
        if ($installation.existedBefore) {
            Assert-JsonString -Value $installation.backupPath -Label "$installationLabel.backupPath"
        }
        else {
            if ($null -ne $installation.backupPath) {
                throw "$installationLabel.backupPath must be JSON null when existedBefore is false."
            }
            if (@($installation.priorFiles).Count -ne 0) {
                throw "$installationLabel.priorFiles must be empty when existedBefore is false."
            }
        }
    }
    return $schemaVersion
}

$resolvedGameRoot = Resolve-ExistingDirectory -Path $GameRoot -Label 'Palworld root'
$modsRoot = Resolve-ExistingDirectory -Path (Join-Path $resolvedGameRoot 'Mods') -Label 'Palworld Mods'
$stateRoot = Assert-DescendantPath -Candidate (Join-Path $modsRoot '.freebuild-prototype') -Root $modsRoot -Label 'prototype state directory'
$manifestPath = Join-Path $stateRoot 'install-manifest.json'
$transactionBase = Assert-DescendantPath -Candidate (Join-Path $modsRoot '.freebuild-uninstall') -Root $modsRoot -Label 'uninstall transaction base'
$backupBase = Assert-DescendantPath -Candidate (Join-Path $modsRoot '.freebuild-backups') -Root $modsRoot -Label 'backup base'

if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    if (Test-Path -LiteralPath $stateRoot) {
        throw "Prototype state residue exists without an install manifest: $stateRoot"
    }
    if (Test-Path -LiteralPath $transactionBase) {
        throw "Prototype uninstall transaction residue exists without an install manifest: $transactionBase"
    }
    if (Test-Path -LiteralPath $backupBase) {
        throw "Prototype backup residue exists without an install manifest: $backupBase"
    }
    Write-Host 'PASS: nothing installed; no FreeBuild prototype manifest was found.'
    return
}

if (Test-Path -LiteralPath $transactionBase) {
    throw "Prototype uninstall transaction residue already exists; inspect it manually before retrying: $transactionBase"
}

Assert-GameStoppedForRoot -ResolvedGameRoot $resolvedGameRoot

$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -DateKind String
$manifestSchemaVersion = Assert-InstallManifestSchema -Manifest $manifest -ExpectedContractId $NativeRuntimeContractId
Assert-PathEqual -Actual ([string]$manifest.gameRoot) -Expected $resolvedGameRoot -Label 'manifest game root'

$expectedPalDestination = [System.IO.Path]::GetFullPath((Join-Path $modsRoot 'NativeMods\UE4SS\Mods\PalSchema\mods\FreeBuildClient'))
$expectedProbeDestination = [System.IO.Path]::GetFullPath((Join-Path $modsRoot 'NativeMods\UE4SS\Mods\FreeBuildProbe'))
$expectedDestinationByName = @{
    FreeBuildClient = $expectedPalDestination
    FreeBuildProbe = $expectedProbeDestination
}
$stashLeafByName = @{
    FreeBuildClient = 'pal-schema-client'
    FreeBuildProbe = 'lua-probe'
}
$installations = $manifest.installations
if ($installations.Count -ne 2) {
    throw "Install manifest must contain exactly two installations; found $($installations.Count)."
}
$seenTargetNames = @{}
foreach ($installation in $installations) {
    $targetName = [string]$installation.name
    if (-not $expectedDestinationByName.ContainsKey($targetName)) {
        throw "Install manifest contains an unrecognized target name: $targetName"
    }
    if ($seenTargetNames.ContainsKey($targetName)) {
        throw "Install manifest contains duplicate target name: $targetName"
    }
    $seenTargetNames[$targetName] = $true

    $actualDestination = [System.IO.Path]::GetFullPath([string]$installation.destinationPath)
    $expectedDestination = [string]$expectedDestinationByName[$targetName]
    if (-not $actualDestination.Equals($expectedDestination, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Install manifest target '$targetName' must map to '$expectedDestination'; found '$actualDestination'."
    }
}
foreach ($requiredTargetName in $expectedDestinationByName.Keys) {
    if (-not $seenTargetNames.ContainsKey([string]$requiredTargetName)) {
        throw "Install manifest is missing required target: $requiredTargetName"
    }
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$nativeRuntimeContract = Get-NativeRuntimeUninstallContract -RepositoryRoot $repositoryRoot
$probeInstallation = @($installations | Where-Object { [string]$_.name -ceq 'FreeBuildProbe' })
if ($probeInstallation.Count -ne 1) {
    throw "Native runtime contract requires exactly one FreeBuildProbe installation; found $($probeInstallation.Count)."
}
$nativeRuntimeRecords = @($probeInstallation[0].files | Where-Object {
    ([string]$_.relativePath).Replace('\', '/') -ceq $nativeRuntimeContract.probeRelativePath
})
if ($manifestSchemaVersion -eq 2 -and $nativeRuntimeRecords.Count -ne 1) {
    throw "Schema-2 native runtime contract requires exactly one '$($nativeRuntimeContract.probeRelativePath)' manifest record; found $($nativeRuntimeRecords.Count)."
}
if ($manifestSchemaVersion -eq 1 -and $nativeRuntimeRecords.Count -gt 1) {
    throw "Legacy schema-1 manifest may contain at most one native runtime record; found $($nativeRuntimeRecords.Count)."
}
if ($nativeRuntimeRecords.Count -eq 1) {
    $nativeRuntimeRecord = $nativeRuntimeRecords[0]
    if ([string]$nativeRuntimeRecord.sourceSha256 -cne $nativeRuntimeContract.sha256 -or
        [string]$nativeRuntimeRecord.deployedSha256 -cne $nativeRuntimeContract.sha256) {
        throw 'Native runtime contract hash does not match the source/deployed hashes recorded in the install manifest.'
    }
    $deployedNativePath = Assert-DescendantPath `
        -Candidate (Join-Path ([string]$expectedDestinationByName['FreeBuildProbe']) 'Scripts\FreeBuildNative.dll') `
        -Root $modsRoot `
        -Label 'native runtime contract deployed path'
    if (-not (Test-Path -LiteralPath $deployedNativePath -PathType Leaf)) {
        throw "Native runtime contract deployed DLL is missing: $deployedNativePath"
    }
    $deployedNativeItem = Get-Item -LiteralPath $deployedNativePath -Force
    if (($deployedNativeItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Native runtime contract deployed DLL must not be a reparse point: $deployedNativePath"
    }
    if ([Int64]$deployedNativeItem.Length -ne $nativeRuntimeContract.size) {
        throw "Native runtime contract deployed DLL size mismatch. Expected $($nativeRuntimeContract.size); found $($deployedNativeItem.Length)."
    }
    $deployedNativeSha256 = (Get-FileHash -LiteralPath $deployedNativePath -Algorithm SHA256).Hash
    if ($deployedNativeSha256 -cne $nativeRuntimeContract.sha256) {
        throw "Native runtime contract deployed DLL SHA-256 mismatch. Expected $($nativeRuntimeContract.sha256); found $deployedNativeSha256."
    }
}

# Validate every destructive path and every current/backup hash before changing anything.
$recordedBackupRoot = $null
$recordedBackupPaths = [System.Collections.Generic.List[string]]::new()
foreach ($installation in $installations) {
    $targetName = [string]$installation.name
    $destination = Assert-DescendantPath -Candidate ([string]$installation.destinationPath) -Root $modsRoot -Label "$targetName destination"
    if (-not (Test-Path -LiteralPath $destination -PathType Container)) {
        throw "Installed prototype directory is missing; refusing partial uninstall: $destination"
    }

    $expectedDeployed = @($installation.files | ForEach-Object {
        [PSCustomObject]@{ relativePath = [string]$_.relativePath; sha256 = [string]$_.deployedSha256 }
    })
    $actualDeployed = Get-DeployedSnapshotForManifest `
        -Root $destination `
        -SchemaVersion $manifestSchemaVersion `
        -AllowRuntimeStatus ($targetName -ceq 'FreeBuildProbe') `
        -Label "$targetName deployed"
    Assert-SnapshotsEqual -Expected $expectedDeployed -Actual $actualDeployed -Label "$($installation.name) deployed"

    if ([bool]$installation.existedBefore) {
        if ($null -eq $installation.backupPath -or [string]::IsNullOrWhiteSpace([string]$installation.backupPath)) {
            throw "$($installation.name) should have a backup path but none was recorded."
        }
        $backupPath = Assert-DescendantPath -Candidate ([string]$installation.backupPath) -Root $backupBase -Label "$($installation.name) backup"
        $candidateBackupRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent $backupPath))
        Assert-PathEqual -Actual (Split-Path -Parent $candidateBackupRoot) -Expected $backupBase -Label "$($installation.name) backup root parent"
        Assert-PathEqual -Actual $backupPath -Expected (Join-Path $candidateBackupRoot $targetName) -Label "$($installation.name) backup leaf"
        if ($null -eq $recordedBackupRoot) {
            $recordedBackupRoot = $candidateBackupRoot
        }
        else {
            Assert-PathEqual -Actual $candidateBackupRoot -Expected $recordedBackupRoot -Label "$($installation.name) shared backup root"
        }
        $recordedBackupPaths.Add([System.IO.Path]::GetFullPath($backupPath))
        if (-not (Test-Path -LiteralPath $backupPath -PathType Container)) {
            throw "Required backup directory is missing: $backupPath"
        }
        $expectedPrior = @()
        foreach ($priorFile in @($installation.priorFiles)) {
            if ($null -ne $priorFile) {
                $expectedPrior += [PSCustomObject]@{
                    relativePath = [string]$priorFile.relativePath
                    sha256 = [string]$priorFile.sha256
                }
            }
        }
        Assert-SnapshotsEqual -Expected $expectedPrior -Actual (Get-TreeSnapshot -Root $backupPath) -Label "$($installation.name) backup"
    }
    elseif ($null -ne $installation.backupPath -and -not [string]::IsNullOrWhiteSpace([string]$installation.backupPath)) {
        throw "$($installation.name) records an unexpected backup for a new destination."
    }
}

if ($null -eq $recordedBackupRoot) {
    if (Test-Path -LiteralPath $backupBase) {
        throw "Prototype backup residue is not referenced by the install manifest: $backupBase"
    }
}
else {
    if (-not (Test-Path -LiteralPath $backupBase -PathType Container)) {
        throw "Manifest-owned backup base is missing: $backupBase"
    }
    $backupBaseEntries = @(Get-ChildItem -LiteralPath $backupBase -Force)
    if ($backupBaseEntries.Count -ne 1 -or
        -not $backupBaseEntries[0].PSIsContainer -or
        -not ([System.IO.Path]::GetFullPath($backupBaseEntries[0].FullName)).Equals($recordedBackupRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Backup base must contain exactly the one manifest-owned backup root: $recordedBackupRoot"
    }
    $backupRootEntries = @(Get-ChildItem -LiteralPath $recordedBackupRoot -Force)
    if ($backupRootEntries.Count -ne $recordedBackupPaths.Count) {
        throw "Manifest-owned backup root contains an unexpected number of entries: $recordedBackupRoot"
    }
    foreach ($backupRootEntry in $backupRootEntries) {
        $entryFull = [System.IO.Path]::GetFullPath($backupRootEntry.FullName)
        if (-not $backupRootEntry.PSIsContainer -or
            -not @($recordedBackupPaths | Where-Object { $_.Equals($entryFull, [System.StringComparison]::OrdinalIgnoreCase) }).Count) {
            throw "Manifest-owned backup root contains an unexpected entry: $entryFull"
        }
    }
}

$transactionRoot = Assert-DescendantPath -Candidate (
    Join-Path $transactionBase ([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N'))
) -Root $modsRoot -Label 'uninstall transaction root'
if (Test-Path -LiteralPath $transactionRoot) {
    throw "Generated uninstall transaction root already exists: $transactionRoot"
}

$stablePaths = [System.Collections.Generic.List[string]]::new()
$stablePaths.Add($resolvedGameRoot)
$stablePaths.Add((Split-Path -Parent $expectedPalDestination))
$stablePaths.Add((Split-Path -Parent $expectedProbeDestination))
foreach ($installation in $installations) {
    if ([bool]$installation.existedBefore) {
        $stablePaths.Add([System.IO.Path]::GetFullPath([string]$installation.backupPath))
    }
}

$stableDirectoryHandles = @()
$stateRootAnchor = $null
$transactionBaseAnchor = $null
$transactionRootAnchor = $null
$transitioned = [System.Collections.Generic.List[object]]::new()
$transactionCommitted = $false

try {
    $stableDirectoryHandles = @(Open-StableDirectoryChains -Paths $stablePaths.ToArray())

    $stateRootHandle = [FreeBuild.UninstallSecurity.NativeFs]::LockDirectory($stateRoot)
    try {
        Assert-StableHandlePath -Handle $stateRootHandle -ExpectedPath $stateRoot -Label 'uninstall state root anchor'
    }
    catch {
        $stateRootHandle.Dispose()
        throw
    }
    $stateRootAnchor = [PSCustomObject]@{
        handle = $stateRootHandle
        expectedPath = Convert-StableFinalPath -Path $stateRoot
    }

    $transactionBaseHandle = $null
    $transactionRootHandle = $null
    Assert-UninstallAnchors `
        -DirectoryAnchors $stableDirectoryHandles `
        -StateRootAnchor $stateRootAnchor `
        -TransactionBaseAnchor $null `
        -TransactionRootAnchor $null
    [void](New-Item -ItemType Directory -Path $transactionBase)
    $transactionBaseHandle = [FreeBuild.UninstallSecurity.NativeFs]::LockDirectory($transactionBase)
    try {
        Assert-StableHandlePath -Handle $transactionBaseHandle -ExpectedPath $transactionBase -Label 'uninstall transaction base anchor'
    }
    catch {
        $transactionBaseHandle.Dispose()
        throw
    }
    $transactionBaseAnchor = [PSCustomObject]@{
        handle = $transactionBaseHandle
        expectedPath = Convert-StableFinalPath -Path $transactionBase
    }
    Assert-UninstallAnchors `
        -DirectoryAnchors $stableDirectoryHandles `
        -StateRootAnchor $stateRootAnchor `
        -TransactionBaseAnchor $transactionBaseAnchor `
        -TransactionRootAnchor $null
    [void](New-Item -ItemType Directory -Path $transactionRoot)
    $transactionRootHandle = [FreeBuild.UninstallSecurity.NativeFs]::LockDirectory($transactionRoot)
    try {
        Assert-StableHandlePath -Handle $transactionRootHandle -ExpectedPath $transactionRoot -Label 'uninstall transaction root anchor'
    }
    catch {
        $transactionRootHandle.Dispose()
        throw
    }
    $transactionRootAnchor = [PSCustomObject]@{
        handle = $transactionRootHandle
        expectedPath = Convert-StableFinalPath -Path $transactionRoot
    }

    try {
        for ($index = $installations.Count - 1; $index -ge 0; $index--) {
            $installation = $installations[$index]
            $targetName = [string]$installation.name
            $destination = Assert-DescendantPath -Candidate ([string]$installation.destinationPath) -Root $modsRoot -Label "$targetName installed directory"
            $stashPath = Assert-DescendantPath -Candidate (Join-Path $transactionRoot ([string]$stashLeafByName[$targetName])) -Root $transactionRoot -Label "$targetName transaction stash"
            if (Test-Path -LiteralPath $stashPath) {
                throw "$targetName transaction stash already exists: $stashPath"
            }
            $expectedDeployed = @($installation.files | ForEach-Object {
                [PSCustomObject]@{ relativePath = [string]$_.relativePath; sha256 = [string]$_.deployedSha256 }
            })

            Assert-UninstallAnchors `
                -DirectoryAnchors $stableDirectoryHandles `
                -StateRootAnchor $stateRootAnchor `
                -TransactionBaseAnchor $transactionBaseAnchor `
                -TransactionRootAnchor $transactionRootAnchor
            Move-Item -LiteralPath $destination -Destination $stashPath
            $transitioned.Add([PSCustomObject]@{
                name = $targetName
                destination = $destination
                stashPath = $stashPath
                expectedDeployed = $expectedDeployed
            })
            $actualStash = Get-DeployedSnapshotForManifest `
                -Root $stashPath `
                -SchemaVersion $manifestSchemaVersion `
                -AllowRuntimeStatus ($targetName -ceq 'FreeBuildProbe') `
                -Label "$targetName transaction stash"
            Assert-SnapshotsEqual -Expected $expectedDeployed -Actual $actualStash -Label "$targetName transaction stash"

            if ([bool]$installation.existedBefore) {
                $backupPath = Assert-DescendantPath -Candidate ([string]$installation.backupPath) -Root $backupBase -Label "$($installation.name) backup restore"
                Assert-UninstallAnchors `
                    -DirectoryAnchors $stableDirectoryHandles `
                    -StateRootAnchor $stateRootAnchor `
                    -TransactionBaseAnchor $transactionBaseAnchor `
                    -TransactionRootAnchor $transactionRootAnchor
                Copy-DirectoryVerified -Source $backupPath -Destination $destination -Label "$($installation.name) restore"
                $expectedPrior = @()
                foreach ($priorFile in @($installation.priorFiles)) {
                    if ($null -ne $priorFile) {
                        $expectedPrior += [PSCustomObject]@{
                            relativePath = [string]$priorFile.relativePath
                            sha256 = [string]$priorFile.sha256
                        }
                    }
                }
                Assert-SnapshotsEqual -Expected $expectedPrior -Actual (Get-TreeSnapshot -Root $destination) -Label "$($installation.name) restored"
            }
        }

        # Removing the manifest is the transaction commit point. Until this succeeds,
        # every original deployment remains available in the same-volume stash.
        Assert-UninstallAnchors `
            -DirectoryAnchors $stableDirectoryHandles `
            -StateRootAnchor $stateRootAnchor `
            -TransactionBaseAnchor $transactionBaseAnchor `
            -TransactionRootAnchor $transactionRootAnchor
        Remove-Item -LiteralPath $manifestPath -Force
        $transactionCommitted = $true
    }
    catch {
        $transactionError = $_.Exception
        $rollbackErrors = [System.Collections.Generic.List[string]]::new()
        for ($index = $transitioned.Count - 1; $index -ge 0; $index--) {
            $transition = $transitioned[$index]
            try {
                Assert-UninstallAnchors `
                    -DirectoryAnchors $stableDirectoryHandles `
                    -StateRootAnchor $stateRootAnchor `
                    -TransactionBaseAnchor $transactionBaseAnchor `
                    -TransactionRootAnchor $transactionRootAnchor
                if (Test-Path -LiteralPath $transition.destination) {
                    Remove-DirectoryBelowMods -Path $transition.destination -ModsRoot $modsRoot -Label "$($transition.name) rollback active destination"
                }
                if (-not (Test-Path -LiteralPath $transition.stashPath -PathType Container)) {
                    throw "Transaction stash is missing: $($transition.stashPath)"
                }
                Assert-UninstallAnchors `
                    -DirectoryAnchors $stableDirectoryHandles `
                    -StateRootAnchor $stateRootAnchor `
                    -TransactionBaseAnchor $transactionBaseAnchor `
                    -TransactionRootAnchor $transactionRootAnchor
                Move-Item -LiteralPath $transition.stashPath -Destination $transition.destination
                $actualRollback = Get-DeployedSnapshotForManifest `
                    -Root $transition.destination `
                    -SchemaVersion $manifestSchemaVersion `
                    -AllowRuntimeStatus ($transition.name -ceq 'FreeBuildProbe') `
                    -Label "$($transition.name) rollback"
                Assert-SnapshotsEqual -Expected $transition.expectedDeployed -Actual $actualRollback -Label "$($transition.name) rollback"
            }
            catch {
                $rollbackErrors.Add("$($transition.name): $($_.Exception.Message)")
            }
        }

        if ($rollbackErrors.Count -eq 0) {
            try {
                Assert-UninstallAnchors `
                    -DirectoryAnchors $stableDirectoryHandles `
                    -StateRootAnchor $stateRootAnchor `
                    -TransactionBaseAnchor $transactionBaseAnchor `
                    -TransactionRootAnchor $transactionRootAnchor
                if (-not (Test-Path -LiteralPath $transactionRoot -PathType Container) -or
                    @(Get-ChildItem -LiteralPath $transactionRoot -Force).Count -ne 0) {
                    throw "Rolled-back uninstall transaction root is missing or non-empty: $transactionRoot"
                }
                $transactionRootAnchor.handle.Dispose()
                $transactionRootAnchor = $null
                Assert-UninstallAnchors `
                    -DirectoryAnchors $stableDirectoryHandles `
                    -StateRootAnchor $stateRootAnchor `
                    -TransactionBaseAnchor $transactionBaseAnchor `
                    -TransactionRootAnchor $null
                Remove-Item -LiteralPath $transactionRoot -Force
                if (-not (Test-Path -LiteralPath $transactionBase -PathType Container) -or
                    @(Get-ChildItem -LiteralPath $transactionBase -Force).Count -ne 0) {
                    throw "Rolled-back uninstall transaction base is missing or non-empty: $transactionBase"
                }
                $transactionBaseAnchor.handle.Dispose()
                $transactionBaseAnchor = $null
                Assert-UninstallAnchors `
                    -DirectoryAnchors $stableDirectoryHandles `
                    -StateRootAnchor $stateRootAnchor `
                    -TransactionBaseAnchor $null `
                    -TransactionRootAnchor $null
                Remove-Item -LiteralPath $transactionBase -Force
            }
            catch {
                $rollbackErrors.Add("cleanup: $($_.Exception.Message)")
            }
        }

        if ($rollbackErrors.Count -gt 0) {
            throw "Uninstall failed: $($transactionError.Message) Rollback was incomplete: $($rollbackErrors -join '; ')"
        }
        throw "Uninstall failed and all prototype directories were rolled back: $($transactionError.Message)"
    }

    if ($transactionCommitted) {
        $cleanupErrors = [System.Collections.Generic.List[string]]::new()
        try {
            Assert-UninstallAnchors `
                -DirectoryAnchors $stableDirectoryHandles `
                -StateRootAnchor $stateRootAnchor `
                -TransactionBaseAnchor $transactionBaseAnchor `
                -TransactionRootAnchor $transactionRootAnchor
            $stateRootAnchor.handle.Dispose()
            $stateRootAnchor = $null
            if (-not (Test-Path -LiteralPath $stateRoot -PathType Container) -or
                @(Get-ChildItem -LiteralPath $stateRoot -Force).Count -ne 0) {
                throw "Committed install state root is missing or non-empty after manifest removal: $stateRoot"
            }
            Remove-Item -LiteralPath $stateRoot -Force
        }
        catch {
            $cleanupErrors.Add("state: $($_.Exception.Message)")
        }

        try {
            Assert-UninstallAnchors `
                -DirectoryAnchors $stableDirectoryHandles `
                -StateRootAnchor $stateRootAnchor `
                -TransactionBaseAnchor $transactionBaseAnchor `
                -TransactionRootAnchor $transactionRootAnchor
            $transactionRootAnchor.handle.Dispose()
            $transactionRootAnchor = $null
            Assert-UninstallAnchors `
                -DirectoryAnchors $stableDirectoryHandles `
                -StateRootAnchor $stateRootAnchor `
                -TransactionBaseAnchor $transactionBaseAnchor `
                -TransactionRootAnchor $null
            Remove-DirectoryBelowMods -Path $transactionRoot -ModsRoot $modsRoot -Label 'committed uninstall transaction stash'
            if (-not (Test-Path -LiteralPath $transactionBase -PathType Container) -or
                @(Get-ChildItem -LiteralPath $transactionBase -Force).Count -ne 0) {
                throw "Committed uninstall transaction base is missing or non-empty: $transactionBase"
            }
            $transactionBaseAnchor.handle.Dispose()
            $transactionBaseAnchor = $null
            Assert-UninstallAnchors `
                -DirectoryAnchors $stableDirectoryHandles `
                -StateRootAnchor $stateRootAnchor `
                -TransactionBaseAnchor $null `
                -TransactionRootAnchor $null
            Remove-Item -LiteralPath $transactionBase -Force
        }
        catch {
            $cleanupErrors.Add("transaction: $($_.Exception.Message)")
        }

        try {
            if ($null -ne $recordedBackupRoot) {
                $stableDirectoryHandles = @(Close-StableHandlesAtOrBelow -Anchors $stableDirectoryHandles -Root $backupBase)
                Assert-StableDirectoryAnchors -Anchors $stableDirectoryHandles
                Remove-DirectoryBelowMods -Path $recordedBackupRoot -ModsRoot $modsRoot -Label 'manifest-owned committed backup root'
                if (-not (Test-Path -LiteralPath $backupBase -PathType Container) -or
                    @(Get-ChildItem -LiteralPath $backupBase -Force).Count -ne 0) {
                    throw "Manifest-owned backup base is missing or non-empty after backup cleanup: $backupBase"
                }
                Remove-Item -LiteralPath $backupBase -Force
            }
        }
        catch {
            $cleanupErrors.Add("backup: $($_.Exception.Message)")
        }

        foreach ($cleanupError in $cleanupErrors) {
            Write-Warning "Uninstall committed, but prototype cleanup failed ($cleanupError)"
        }
    }
}
finally {
    if ($null -ne $transactionRootAnchor) {
        $transactionRootAnchor.handle.Dispose()
    }
    if ($null -ne $transactionBaseAnchor) {
        $transactionBaseAnchor.handle.Dispose()
    }
    if ($null -ne $stateRootAnchor) {
        $stateRootAnchor.handle.Dispose()
    }
    Close-StableHandles -Anchors $stableDirectoryHandles
}

Write-Host 'PASS: uninstalled FreeBuildClient and FreeBuildProbe.'
Write-Host 'Any pre-existing destinations were restored from verified backups.'
Write-Host 'No pak, save, PalModSettings.ini, mods.txt, or mods.json file was edited.'

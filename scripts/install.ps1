[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$GameRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ExpectedBuildId = '24181527'
$ExpectedPalSchemaVersion = '0.6.0'
$ExpectedUe4ssVersion = 'experimental-palworld-5'
$NativeRuntimeContractId = 'freebuild-native-runtime/24181527/v1'

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace FreeBuild.Security {
    public static class NativeFs {
        const uint GENERIC_READ = 0x80000000;
        const uint GENERIC_WRITE = 0x40000000;
        const uint FILE_READ_ATTRIBUTES = 0x00000080;
        const uint FILE_SHARE_READ = 0x1;
        const uint FILE_SHARE_WRITE = 0x2;
        const uint CREATE_NEW = 1;
        const uint OPEN_EXISTING = 3;
        const uint FILE_ATTRIBUTE_NORMAL = 0x80;
        const uint FILE_ATTRIBUTE_DIRECTORY = 0x10;
        const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
        const uint FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;
        const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        const uint DUPLICATE_SAME_ACCESS = 0x2;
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

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileSizeEx(SafeFileHandle file, out long size);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DuplicateHandle(
            IntPtr sourceProcess, SafeFileHandle source,
            IntPtr targetProcess, out SafeFileHandle target,
            uint access, bool inherit, uint options);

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

        static void RequireKind(SafeFileHandle handle, bool directory) {
            FILE_ATTRIBUTE_TAG_INFO info;
            if (!GetFileInformationByHandleEx(
                    handle, FileAttributeTagInfo, out info,
                    (uint)Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO)))) {
                throw Error("GetFileInformationByHandleEx");
            }
            if ((info.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
                throw new IOException("Refusing reparse point tag 0x" + info.ReparseTag.ToString("X8") + ".");
            }
            bool actualDirectory = (info.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
            if (actualDirectory != directory) {
                throw new IOException(directory ? "Expected a directory handle." : "Expected a regular-file handle.");
            }
        }

        public static SafeFileHandle LockDirectory(string path) {
            SafeFileHandle handle = Open(
                path, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE,
                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT);
            try { RequireKind(handle, true); return handle; }
            catch { handle.Dispose(); throw; }
        }

        public static SafeFileHandle LockReadFile(string path) {
            SafeFileHandle handle = Open(
                path, GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING,
                FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN);
            try { RequireKind(handle, false); return handle; }
            catch { handle.Dispose(); throw; }
        }

        public static SafeFileHandle CreateNewLockedFile(string path) {
            SafeFileHandle handle = Open(
                path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ, CREATE_NEW,
                FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN);
            try { RequireKind(handle, false); return handle; }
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

        public static long Length(SafeFileHandle handle) {
            long length;
            if (!GetFileSizeEx(handle, out length)) throw Error("GetFileSizeEx");
            return length;
        }

        static SafeFileHandle Duplicate(SafeFileHandle handle) {
            SafeFileHandle duplicate;
            IntPtr process = GetCurrentProcess();
            if (!DuplicateHandle(process, handle, process, out duplicate, 0, false, DUPLICATE_SAME_ACCESS)) {
                throw Error("DuplicateHandle");
            }
            return duplicate;
        }

        public static string Sha256(SafeFileHandle handle) {
            using (SafeFileHandle duplicate = Duplicate(handle))
            using (FileStream stream = new FileStream(duplicate, FileAccess.Read, 1024 * 1024, false))
            using (SHA256 sha = SHA256.Create()) {
                stream.Position = 0;
                return BitConverter.ToString(sha.ComputeHash(stream)).Replace("-", "");
            }
        }

        public static void Copy(SafeFileHandle source, SafeFileHandle destination) {
            using (SafeFileHandle sourceDuplicate = Duplicate(source))
            using (SafeFileHandle destinationDuplicate = Duplicate(destination))
            using (FileStream input = new FileStream(sourceDuplicate, FileAccess.Read, 1024 * 1024, false))
            using (FileStream output = new FileStream(destinationDuplicate, FileAccess.ReadWrite, 1024 * 1024, false)) {
                input.Position = 0;
                output.Position = 0;
                output.SetLength(0);
                input.CopyTo(output, 1024 * 1024);
                output.Flush(true);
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
    $actual = Convert-StableFinalPath -Path ([FreeBuild.Security.NativeFs]::FinalDosPath($Handle))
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
                $handle = [FreeBuild.Security.NativeFs]::LockDirectory($candidate)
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

function Assert-InstallAnchors {
    param(
        [AllowNull()][object[]]$DirectoryAnchors,
        [AllowNull()]$BackupBaseHandle,
        [AllowNull()][string]$BackupBasePath,
        [AllowNull()]$BackupRootHandle,
        [AllowNull()][string]$BackupRootPath,
        [AllowNull()]$StateRootHandle,
        [AllowNull()][string]$StateRootPath,
        [AllowNull()]$DeployedNativeHandle,
        [AllowNull()][string]$DeployedNativePath
    )
    Assert-StableDirectoryAnchors -Anchors $DirectoryAnchors
    foreach ($anchor in @(
        [PSCustomObject]@{ handle = $BackupBaseHandle; path = $BackupBasePath; label = 'backup base anchor' },
        [PSCustomObject]@{ handle = $BackupRootHandle; path = $BackupRootPath; label = 'backup root anchor' },
        [PSCustomObject]@{ handle = $StateRootHandle; path = $StateRootPath; label = 'install state root anchor' },
        [PSCustomObject]@{ handle = $DeployedNativeHandle; path = $DeployedNativePath; label = 'deployed native anchor' }
    )) {
        if ($null -ne $anchor.handle) {
            Assert-StableHandlePath -Handle $anchor.handle -ExpectedPath ([string]$anchor.path) -Label ([string]$anchor.label)
        }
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

function Copy-DirectoryVerified {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$Label,
        [AllowNull()]$PinnedFile
    )
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
        throw "$Label source directory is missing: $Source"
    }
    if (Test-Path -LiteralPath $Destination) {
        throw "$Label destination must not exist before copy: $Destination"
    }
    Assert-NoReparsePointsInTree -Root $Source -Label "$Label source"
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $Destination) -Force)
    $destinationHandle = $null
    try {
        if ($null -eq $PinnedFile) {
            Copy-Item -LiteralPath $Source -Destination $Destination -Recurse -Force
        }
        else {
            [void](New-Item -ItemType Directory -Path $Destination)
            $sourceFull = [System.IO.Path]::GetFullPath($Source)
            foreach ($sourceDirectory in @(Get-ChildItem -LiteralPath $sourceFull -Recurse -Directory -Force | Sort-Object FullName)) {
                $relativeDirectory = [System.IO.Path]::GetRelativePath($sourceFull, $sourceDirectory.FullName)
                [void](New-Item -ItemType Directory -Path (Join-Path $Destination $relativeDirectory))
            }
            $pinnedMatches = 0
            foreach ($sourceFile in @(Get-ChildItem -LiteralPath $sourceFull -Recurse -File -Force)) {
                $relativeFile = [System.IO.Path]::GetRelativePath($sourceFull, $sourceFile.FullName)
                $destinationFile = Join-Path $Destination $relativeFile
                if ($relativeFile.Replace('\', '/') -ceq ([string]$PinnedFile.relativePath).Replace('\', '/')) {
                    $pinnedMatches++
                    $destinationHandle = [FreeBuild.Security.NativeFs]::CreateNewLockedFile($destinationFile)
                    try {
                        Assert-StableHandlePath -Handle $destinationHandle -ExpectedPath $destinationFile -Label "$Label pinned destination"
                        [FreeBuild.Security.NativeFs]::Copy($PinnedFile.sourceHandle, $destinationHandle)
                    }
                    finally {
                        $destinationHandle.Dispose()
                        $destinationHandle = $null
                    }
                    $destinationHandle = [FreeBuild.Security.NativeFs]::LockReadFile($destinationFile)
                    Assert-StableHandlePath -Handle $destinationHandle -ExpectedPath $destinationFile -Label "$Label pinned destination recheck"
                    continue
                }
                Copy-Item -LiteralPath $sourceFile.FullName -Destination $destinationFile
            }
            if ($pinnedMatches -ne 1) {
                throw "$Label must contain exactly one pinned file '$($PinnedFile.relativePath)'; found $pinnedMatches."
            }
        }
        Assert-SnapshotsEqual -Expected (Get-TreeSnapshot -Root $Source) -Actual (Get-TreeSnapshot -Root $Destination) -Label $Label
        if ($null -ne $PinnedFile) {
            $transferredHandle = $destinationHandle
            $destinationHandle = $null
            return $transferredHandle
        }
    }
    finally {
        if ($null -ne $destinationHandle) {
            $destinationHandle.Dispose()
        }
    }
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

function Assert-PackageInfo {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedPackageName,
        [Parameter(Mandatory)][string]$ExpectedVersion,
        [Parameter(Mandatory)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "$Label metadata is missing: $Path"
    }
    $info = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ([string]$info.PackageName -ne $ExpectedPackageName -or [string]$info.Version -ne $ExpectedVersion) {
        throw "$Label metadata mismatch. Expected PackageName='$ExpectedPackageName', Version='$ExpectedVersion'; found PackageName='$($info.PackageName)', Version='$($info.Version)'."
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
            throw "Palworld is running from the selected game root (PID $($process.Id)). Exit the game before installing the prototype."
        }
    }

    if ($unknownPathCount -gt 0) {
        $temporaryRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        if (-not $ResolvedGameRoot.StartsWith($temporaryRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw 'Palworld is running and its executable path could not be inspected. Exit the game before installing the prototype.'
        }
    }
}

function Get-DeploymentFileRecords {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [AllowNull()]$PinnedFile
    )
    $records = @()
    foreach ($sourceFile in @(Get-TreeSnapshot -Root $Source)) {
        $deployedPath = Join-Path $Destination $sourceFile.relativePath
        if ($null -ne $PinnedFile -and
            $sourceFile.relativePath.Replace('\', '/') -ceq ([string]$PinnedFile.relativePath).Replace('\', '/')) {
            $records += [PSCustomObject]@{
                relativePath = $sourceFile.relativePath
                sourceSha256 = [FreeBuild.Security.NativeFs]::Sha256($PinnedFile.sourceHandle)
                deployedSha256 = [FreeBuild.Security.NativeFs]::Sha256($PinnedFile.deployedHandle)
            }
        }
        else {
            $records += [PSCustomObject]@{
                relativePath = $sourceFile.relativePath
                sourceSha256 = $sourceFile.sha256
                deployedSha256 = (Get-FileHash -LiteralPath $deployedPath -Algorithm SHA256).Hash
            }
        }
    }
    return $records
}

function Get-NativeRuntimeFileEvidence {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Label
    )

    $resolved = [System.IO.Path]::GetFullPath($Path)
    if (-not [System.IO.File]::Exists($resolved)) {
        throw "$Label is missing: $resolved"
    }
    $item = Get-Item -LiteralPath $resolved -Force
    if ($item.PSIsContainer -or
        ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "$Label must be a regular non-reparse file: $resolved"
    }
    $stream = [System.IO.FileStream]::new(
        $resolved,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    try {
        $hash = [System.Security.Cryptography.SHA256]::Create()
        try {
            $sha256 = [Convert]::ToHexString($hash.ComputeHash($stream))
        }
        finally {
            $hash.Dispose()
        }
        return [PSCustomObject]@{
            path = $resolved
            size = [Int64]$stream.Length
            sha256 = $sha256
        }
    }
    finally {
        $stream.Dispose()
    }
}

function Get-NativeRuntimeContract {
    param(
        [Parameter(Mandatory)]$Contract,
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][string]$SourceProbe
    )

    if ($Contract.nativeRuntime -isnot [PSCustomObject]) {
        throw 'expected-settings nativeRuntime must be a JSON object.'
    }
    $expectedRelativePath = 'src/Probe/FreeBuildProbe/Scripts/FreeBuildNative.dll'
    $relativePath = [string]$Contract.nativeRuntime.relativePath
    if ($relativePath -cne $expectedRelativePath) {
        throw "Native runtime relativePath drift. Expected '$expectedRelativePath'; found '$relativePath'."
    }
    $rawSize = $Contract.nativeRuntime.size
    if (($rawSize -isnot [Int64] -and $rawSize -isnot [Int32]) -or [Int64]$rawSize -le 0) {
        throw 'Native runtime size contract must be a positive JSON integer.'
    }
    $expectedSize = [Int64]$rawSize
    $expectedSha256 = [string]$Contract.nativeRuntime.sha256
    if ($expectedSha256 -cnotmatch '^[0-9A-F]{64}$') {
        throw 'Native runtime SHA-256 contract must be exactly 64 uppercase hexadecimal characters.'
    }
    $sourcePath = Assert-DescendantPath `
        -Candidate (Join-Path $RepositoryRoot ($relativePath.Replace('/', '\'))) `
        -Root $RepositoryRoot `
        -Label 'native runtime source'
    $expectedSourcePath = [System.IO.Path]::GetFullPath((Join-Path $SourceProbe 'Scripts\FreeBuildNative.dll'))
    if (-not $sourcePath.Equals($expectedSourcePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Native runtime source must resolve to '$expectedSourcePath'; found '$sourcePath'."
    }
    if (-not [System.IO.File]::Exists($sourcePath)) {
        throw "Native runtime source is missing: $sourcePath"
    }
    $sourceHandle = [FreeBuild.Security.NativeFs]::LockReadFile($sourcePath)
    try {
        Assert-StableHandlePath -Handle $sourceHandle -ExpectedPath $sourcePath -Label 'native runtime source'
        $actualSize = [FreeBuild.Security.NativeFs]::Length($sourceHandle)
        $actualSha256 = [FreeBuild.Security.NativeFs]::Sha256($sourceHandle)
        if ($actualSize -ne $expectedSize) {
            throw "Native runtime source size mismatch. Expected $expectedSize; found $actualSize."
        }
        if ($actualSha256 -cne $expectedSha256) {
            throw "Native runtime source SHA-256 mismatch. Expected $expectedSha256; found $actualSha256."
        }
        return [PSCustomObject]@{
            relativePath = $expectedRelativePath
            probeRelativePath = 'Scripts\FreeBuildNative.dll'
            sourcePath = $sourcePath
            sourceHandle = $sourceHandle
            size = $expectedSize
            sha256 = $expectedSha256
        }
    }
    catch {
        $sourceHandle.Dispose()
        throw
    }
}

function Assert-NativeRuntimeFileMatchesContract {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$NativeRuntimeContract,
        [Parameter(Mandatory)][string]$Label
    )

    $evidence = Get-NativeRuntimeFileEvidence -Path $Path -Label $Label
    if ($evidence.size -ne [Int64]$NativeRuntimeContract.size) {
        throw "$Label size mismatch. Expected $($NativeRuntimeContract.size); found $($evidence.size)."
    }
    if ($evidence.sha256 -cne [string]$NativeRuntimeContract.sha256) {
        throw "$Label SHA-256 mismatch. Expected $($NativeRuntimeContract.sha256); found $($evidence.sha256)."
    }
    return $evidence
}

function Assert-NativeRuntimeHandleMatchesContract {
    param(
        [Parameter(Mandatory)]$Handle,
        [Parameter(Mandatory)][string]$ExpectedPath,
        [Parameter(Mandatory)]$NativeRuntimeContract,
        [Parameter(Mandatory)][string]$Label
    )
    Assert-StableHandlePath -Handle $Handle -ExpectedPath $ExpectedPath -Label $Label
    $size = [FreeBuild.Security.NativeFs]::Length($Handle)
    if ($size -ne [Int64]$NativeRuntimeContract.size) {
        throw "$Label size mismatch. Expected $($NativeRuntimeContract.size); found $size."
    }
    $sha256 = [FreeBuild.Security.NativeFs]::Sha256($Handle)
    if ($sha256 -cne [string]$NativeRuntimeContract.sha256) {
        throw "$Label SHA-256 mismatch. Expected $($NativeRuntimeContract.sha256); found $sha256."
    }
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$resolvedGameRoot = Resolve-ExistingDirectory -Path $GameRoot -Label 'Palworld root'
$modsRoot = Resolve-ExistingDirectory -Path (Join-Path $resolvedGameRoot 'Mods') -Label 'Palworld Mods'
$gameExecutable = Join-Path $resolvedGameRoot 'Pal\Binaries\Win64\Palworld-Win64-Shipping.exe'
if (-not (Test-Path -LiteralPath $gameExecutable -PathType Leaf)) {
    throw "Palworld executable is missing: $gameExecutable"
}

Assert-GameStoppedForRoot -ResolvedGameRoot $resolvedGameRoot

$manualProxy = Join-Path $resolvedGameRoot 'Pal\Binaries\Win64\dwmapi.dll'
if (Test-Path -LiteralPath $manualProxy -PathType Leaf) {
    throw "A manual UE4SS proxy is present at '$manualProxy'. Do not combine it with the official Loader deployment."
}

$steamAppsRoot = [System.IO.Path]::GetFullPath((Join-Path $resolvedGameRoot '..\..'))
$appManifestPath = Join-Path $steamAppsRoot 'appmanifest_1623730.acf'
if (-not (Test-Path -LiteralPath $appManifestPath -PathType Leaf)) {
    throw "Steam app manifest is missing: $appManifestPath"
}
$appManifestText = Get-Content -LiteralPath $appManifestPath -Raw
$buildMatch = [regex]::Match($appManifestText, '"buildid"\s+"(?<BuildId>\d+)"')
if (-not $buildMatch.Success -or $buildMatch.Groups['BuildId'].Value -ne $ExpectedBuildId) {
    $actualBuild = if ($buildMatch.Success) { $buildMatch.Groups['BuildId'].Value } else { '<missing>' }
    throw "Unsupported Palworld build. Expected '$ExpectedBuildId'; found '$actualBuild'."
}

$ue4ssRoot = Resolve-ExistingDirectory -Path (Join-Path $modsRoot 'NativeMods\UE4SS') -Label 'deployed UE4SS'
$palSchemaRoot = Resolve-ExistingDirectory -Path (Join-Path $ue4ssRoot 'Mods\PalSchema') -Label 'deployed PalSchema'
Assert-PackageInfo -Path (Join-Path $modsRoot 'ManagedMods\PalSchema\Info.json') -ExpectedPackageName 'PalSchema' -ExpectedVersion $ExpectedPalSchemaVersion -Label 'managed PalSchema'
Assert-PackageInfo -Path (Join-Path $modsRoot 'ManagedMods\UE4SSExperimentalPW\Info.json') -ExpectedPackageName 'UE4SSExperimentalPW' -ExpectedVersion $ExpectedUe4ssVersion -Label 'managed UE4SS'
Assert-PackageInfo -Path (Join-Path $palSchemaRoot 'Info.json') -ExpectedPackageName 'PalSchema' -ExpectedVersion $ExpectedPalSchemaVersion -Label 'deployed PalSchema'
Assert-PackageInfo -Path (Join-Path $ue4ssRoot 'Info.json') -ExpectedPackageName 'UE4SSExperimentalPW' -ExpectedVersion $ExpectedUe4ssVersion -Label 'deployed UE4SS'

$sourcePalSchema = Resolve-ExistingDirectory -Path (Join-Path $repositoryRoot 'src\PalSchema\FreeBuildClient') -Label 'prototype PalSchema source'
$sourceProbe = Resolve-ExistingDirectory -Path (Join-Path $repositoryRoot 'src\Probe\FreeBuildProbe') -Label 'prototype probe source'
$sourceRuntimeStatusPath = Join-Path $sourceProbe 'Scripts\FreeBuildNative.status.log'
if (Test-Path -LiteralPath $sourceRuntimeStatusPath) {
    throw "The schema-2 runtime-owned status log must not be present in the package source: $sourceRuntimeStatusPath"
}
$palDestination = Assert-DescendantPath -Candidate (Join-Path $palSchemaRoot 'mods\FreeBuildClient') -Root $modsRoot -Label 'PalSchema destination'
$probeDestination = Assert-DescendantPath -Candidate (Join-Path $ue4ssRoot 'Mods\FreeBuildProbe') -Root $modsRoot -Label 'probe destination'

$stateRoot = Assert-DescendantPath -Candidate (Join-Path $modsRoot '.freebuild-prototype') -Root $modsRoot -Label 'prototype state directory'
$manifestPath = Join-Path $stateRoot 'install-manifest.json'
$transactionBase = Assert-DescendantPath -Candidate (Join-Path $modsRoot '.freebuild-uninstall') -Root $modsRoot -Label 'uninstall transaction base'
$backupBase = Assert-DescendantPath -Candidate (Join-Path $modsRoot '.freebuild-backups') -Root $modsRoot -Label 'backup base'
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    throw "A prototype install manifest already exists. Run uninstall.ps1 first: $manifestPath"
}
if (Test-Path -LiteralPath $stateRoot) {
    throw "Prototype state directory exists without a valid manifest; inspect it manually: $stateRoot"
}
if (Test-Path -LiteralPath $transactionBase) {
    throw "Prototype uninstall transaction residue exists; inspect it manually before installing: $transactionBase"
}
if (Test-Path -LiteralPath $backupBase) {
    throw "Prototype backup residue exists without an install manifest; inspect it manually before installing: $backupBase"
}

$contract = Get-Content -LiteralPath (Join-Path $repositoryRoot 'tests\expected-settings.json') -Raw | ConvertFrom-Json
$nativeRuntimeContract = Get-NativeRuntimeContract `
    -Contract $contract `
    -RepositoryRoot $repositoryRoot `
    -SourceProbe $sourceProbe
$targetPropertyNames = @($contract.settings.PSObject.Properties.Name) + [string]$contract.collisionScale.property
$palSchemaModsRoot = Resolve-ExistingDirectory -Path (Join-Path $palSchemaRoot 'mods') -Label 'PalSchema mods'
$palDestinationPrefix = $palDestination.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
$conflicts = @()
foreach ($file in @(Get-ChildItem -LiteralPath $palSchemaModsRoot -Recurse -File -Force | Where-Object { $_.Extension -in @('.json', '.jsonc') })) {
    $fileFull = [System.IO.Path]::GetFullPath($file.FullName)
    if ($fileFull.StartsWith($palDestinationPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        continue
    }
    $text = Get-Content -LiteralPath $fileFull -Raw
    foreach ($propertyName in $targetPropertyNames) {
        if ($text -match [regex]::Escape($propertyName)) {
            $conflicts += "$fileFull -> $propertyName"
        }
    }
}
if ($conflicts.Count -gt 0) {
    throw "PalSchema conflict detected; another mod targets the same setting(s):`n$($conflicts -join "`n")"
}

$backupRoot = Assert-DescendantPath -Candidate (
    Join-Path $backupBase ([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N'))
) -Root $modsRoot -Label 'backup root'
$specifications = @(
    [PSCustomObject]@{ name = 'FreeBuildClient'; source = $sourcePalSchema; destination = $palDestination },
    [PSCustomObject]@{ name = 'FreeBuildProbe'; source = $sourceProbe; destination = $probeDestination }
)
foreach ($specification in $specifications) {
    if ((Test-Path -LiteralPath $specification.destination) -and
        -not (Test-Path -LiteralPath $specification.destination -PathType Container)) {
        throw "$($specification.name) destination exists but is not a directory; refusing to modify it: $($specification.destination)"
    }
}
$stableDirectoryHandles = @()
try {
    $stableDirectoryHandles = @(Open-StableDirectoryChains -Paths @(
        $resolvedGameRoot,
        $palSchemaModsRoot,
        (Split-Path -Parent $probeDestination)
    ))
}
catch {
    $nativeRuntimeContract.sourceHandle.Dispose()
    throw
}
$backupBaseHandle = $null
$backupRootHandle = $null
$stateRootHandle = $null
$deployedNativeHandle = $null
$deployedNativePath = $null
$operations = [System.Collections.Generic.List[object]]::new()

try {
    Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
    foreach ($specification in $specifications) {
        Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
        $existedBefore = Test-Path -LiteralPath $specification.destination -PathType Container
        $priorSnapshot = if ($existedBefore) { @(Get-TreeSnapshot -Root $specification.destination) } else { @() }
        $backupPath = $null
        if ($existedBefore) {
            Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
            if ($null -eq $backupRootHandle) {
                [void](New-Item -ItemType Directory -Path $backupBase)
                $backupBaseHandle = [FreeBuild.Security.NativeFs]::LockDirectory($backupBase)
                Assert-StableHandlePath -Handle $backupBaseHandle -ExpectedPath $backupBase -Label 'backup base anchor'
                [void](New-Item -ItemType Directory -Path $backupRoot)
                $backupRootHandle = [FreeBuild.Security.NativeFs]::LockDirectory($backupRoot)
                Assert-StableHandlePath -Handle $backupRootHandle -ExpectedPath $backupRoot -Label 'backup root anchor'
            }
            Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
            $backupPath = Assert-DescendantPath -Candidate (Join-Path $backupRoot $specification.name) -Root $modsRoot -Label "$($specification.name) backup"
            Copy-DirectoryVerified -Source $specification.destination -Destination $backupPath -Label "$($specification.name) backup"
            Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
            Assert-SnapshotsEqual -Expected $priorSnapshot -Actual (Get-TreeSnapshot -Root $backupPath) -Label "$($specification.name) backup"
        }

        $operation = [PSCustomObject]@{
            name = $specification.name
            source = $specification.source
            destination = $specification.destination
            existedBefore = $existedBefore
            backupPath = $backupPath
            priorFiles = $priorSnapshot
        }
        $operations.Add($operation)

        if ($existedBefore) {
            Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
            Remove-DirectoryBelowMods -Path $specification.destination -ModsRoot $modsRoot -Label "$($specification.name) existing destination"
        }
        $pinnedFile = if ($specification.name -ceq 'FreeBuildProbe') {
            [PSCustomObject]@{
                relativePath = $nativeRuntimeContract.probeRelativePath
                sourceHandle = $nativeRuntimeContract.sourceHandle
            }
        }
        else {
            $null
        }
        Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
        $copyResult = Copy-DirectoryVerified `
            -Source $specification.source `
            -Destination $specification.destination `
            -Label "$($specification.name) deployment" `
            -PinnedFile $pinnedFile
        if ($specification.name -ceq 'FreeBuildProbe') {
            $deployedNativeHandle = $copyResult
            $deployedNativePath = Join-Path $specification.destination $nativeRuntimeContract.probeRelativePath
            if ($null -eq $deployedNativeHandle) {
                $deployedNativeHandle = [FreeBuild.Security.NativeFs]::LockReadFile($deployedNativePath)
            }
            Assert-NativeRuntimeHandleMatchesContract `
                -Handle $deployedNativeHandle `
                -ExpectedPath $deployedNativePath `
                -NativeRuntimeContract $nativeRuntimeContract `
                -Label 'native runtime deployed DLL'
            Assert-NativeRuntimeHandleMatchesContract `
                -Handle $nativeRuntimeContract.sourceHandle `
                -ExpectedPath $nativeRuntimeContract.sourcePath `
                -NativeRuntimeContract $nativeRuntimeContract `
                -Label 'native runtime source recheck'
        }
        Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
    }

    Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
    $installations = @($operations | ForEach-Object {
        $pinnedRecord = if ($_.name -ceq 'FreeBuildProbe') {
            [PSCustomObject]@{
                relativePath = $nativeRuntimeContract.probeRelativePath
                sourceHandle = $nativeRuntimeContract.sourceHandle
                deployedHandle = $deployedNativeHandle
            }
        }
        else {
            $null
        }
        [PSCustomObject]@{
            name = $_.name
            sourcePath = $_.source
            destinationPath = $_.destination
            existedBefore = $_.existedBefore
            backupPath = $_.backupPath
            priorFiles = @($_.priorFiles)
            files = @(Get-DeploymentFileRecords -Source $_.source -Destination $_.destination -PinnedFile $pinnedRecord)
        }
    })
    if ($installations.Count -ne 2) {
        throw "Install manifest staging must contain exactly two installations; found $($installations.Count)."
    }
    $probeInstallations = @($installations | Where-Object { [string]$_.name -ceq 'FreeBuildProbe' })
    if ($probeInstallations.Count -ne 1) {
        throw "Install manifest staging must contain exactly one FreeBuildProbe installation; found $($probeInstallations.Count)."
    }
    $nativeRuntimeRecords = @($probeInstallations[0].files | Where-Object {
        ([string]$_.relativePath).Replace('\', '/') -ceq 'Scripts/FreeBuildNative.dll'
    })
    if ($nativeRuntimeRecords.Count -ne 1) {
        throw "Install manifest staging must contain exactly one native runtime record; found $($nativeRuntimeRecords.Count)."
    }
    if ([string]$nativeRuntimeRecords[0].sourceSha256 -cne $nativeRuntimeContract.sha256 -or
        [string]$nativeRuntimeRecords[0].deployedSha256 -cne $nativeRuntimeContract.sha256) {
        throw 'Install manifest staging native runtime hashes do not match the fixed contract.'
    }
    foreach ($operation in @($operations | Where-Object { [bool]$_.existedBefore })) {
        Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
        Assert-SnapshotsEqual `
            -Expected $operation.priorFiles `
            -Actual (Get-TreeSnapshot -Root $operation.backupPath) `
            -Label "$($operation.name) pre-commit backup"
    }
    $manifest = [ordered]@{
        schemaVersion = 2
        contractId = $NativeRuntimeContractId
        installedAtUtc = [DateTime]::UtcNow.ToString('o')
        gameRoot = $resolvedGameRoot
        steamBuildId = $ExpectedBuildId
        palSchemaVersion = $ExpectedPalSchemaVersion
        ue4ssVersion = $ExpectedUe4ssVersion
        installations = $installations
    }

    Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
    [void](New-Item -ItemType Directory -Path $stateRoot)
    $stateRootHandle = [FreeBuild.Security.NativeFs]::LockDirectory($stateRoot)
    Assert-StableHandlePath -Handle $stateRootHandle -ExpectedPath $stateRoot -Label 'install state root anchor'
    $temporaryManifest = Join-Path $stateRoot ('install-manifest.json.tmp-' + [guid]::NewGuid().ToString('N'))
    $manifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $temporaryManifest -Encoding utf8NoBOM
    Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
    Move-Item -LiteralPath $temporaryManifest -Destination $manifestPath
}
catch {
    $installError = $_.Exception
    $rollbackErrors = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $deployedNativeHandle) {
        $deployedNativeHandle.Dispose()
        $deployedNativeHandle = $null
    }
    if ($null -ne $stateRootHandle) {
        $stateRootHandle.Dispose()
        $stateRootHandle = $null
    }
    for ($index = $operations.Count - 1; $index -ge 0; $index--) {
        $operation = $operations[$index]
        try {
            Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
            if (Test-Path -LiteralPath $operation.destination) {
                Remove-DirectoryBelowMods -Path $operation.destination -ModsRoot $modsRoot -Label "$($operation.name) rollback destination"
            }
            if ($operation.existedBefore) {
                if ($null -eq $operation.backupPath -or
                    -not (Test-Path -LiteralPath $operation.backupPath -PathType Container)) {
                    throw "Rollback backup is missing: $($operation.backupPath)"
                }
                Assert-SnapshotsEqual `
                    -Expected $operation.priorFiles `
                    -Actual (Get-TreeSnapshot -Root $operation.backupPath) `
                    -Label "$($operation.name) rollback backup"
                Copy-DirectoryVerified -Source $operation.backupPath -Destination $operation.destination -Label "$($operation.name) rollback restore"
                Assert-SnapshotsEqual `
                    -Expected $operation.priorFiles `
                    -Actual (Get-TreeSnapshot -Root $operation.destination) `
                    -Label "$($operation.name) rollback restored destination"
            }
        }
        catch {
            $rollbackErrors.Add("$($operation.name): $($_.Exception.Message)")
        }
    }

    if ($null -ne $backupRootHandle) {
        $backupRootHandle.Dispose()
        $backupRootHandle = $null
    }
    if ($null -ne $backupBaseHandle) {
        $backupBaseHandle.Dispose()
        $backupBaseHandle = $null
    }
    if ($rollbackErrors.Count -eq 0) {
        try {
            Assert-InstallAnchors $stableDirectoryHandles $backupBaseHandle $backupBase $backupRootHandle $backupRoot $stateRootHandle $stateRoot $deployedNativeHandle $deployedNativePath
            if (Test-Path -LiteralPath $stateRoot) {
                Remove-DirectoryBelowMods -Path $stateRoot -ModsRoot $modsRoot -Label 'failed install state'
            }
            if (Test-Path -LiteralPath $backupRoot) {
                Remove-DirectoryBelowMods -Path $backupRoot -ModsRoot $modsRoot -Label 'failed install backup root'
            }
            $backupBase = Split-Path -Parent $backupRoot
            if ((Test-Path -LiteralPath $backupBase -PathType Container) -and
                @(Get-ChildItem -LiteralPath $backupBase -Force).Count -eq 0) {
                Remove-DirectoryBelowMods -Path $backupBase -ModsRoot $modsRoot -Label 'empty failed install backup base'
            }
        }
        catch {
            $rollbackErrors.Add("cleanup: $($_.Exception.Message)")
        }
    }

    if ($rollbackErrors.Count -gt 0) {
        throw "Install failed: $($installError.Message) Rollback was incomplete: $($rollbackErrors -join '; ')"
    }
    throw "Install failed and all prototype directories were rolled back: $($installError.Message)"
}
finally {
    if ($null -ne $deployedNativeHandle) {
        $deployedNativeHandle.Dispose()
    }
    if ($null -ne $stateRootHandle) {
        $stateRootHandle.Dispose()
    }
    if ($null -ne $backupRootHandle) {
        $backupRootHandle.Dispose()
    }
    if ($null -ne $backupBaseHandle) {
        $backupBaseHandle.Dispose()
    }
    Close-StableHandles -Anchors $stableDirectoryHandles
    $nativeRuntimeContract.sourceHandle.Dispose()
}

Write-Host "PASS: installed FreeBuildClient and FreeBuildProbe for Steam build $ExpectedBuildId."
Write-Host "Manifest: $manifestPath"
Write-Host 'No pak, save, PalModSettings.ini, mods.txt, or mods.json file was edited.'

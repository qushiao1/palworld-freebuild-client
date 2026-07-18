[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $BuildDirectory,
    [string] $ExpectedSha256 = '',
    [switch] $DependencyPrefetchOnly,
    [switch] $InternalTestMode
)

$trustedPowerShellModulePath = [IO.Path]::Combine($PSHOME, 'Modules')
if (-not [IO.Directory]::Exists($trustedPowerShellModulePath)) {
    throw "Trusted PowerShell module root is missing: $trustedPowerShellModulePath"
}
[Environment]::SetEnvironmentVariable(
    'PSModulePath',
    $trustedPowerShellModulePath,
    [EnvironmentVariableTarget]::Process
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ExpectedSafetyHookCommit = '8a975dee560c424329dcb0e151f3649fa4b19146'
$ExpectedSafetyHookArchiveUri = 'https://codeload.github.com/cursey/safetyhook/zip/8a975dee560c424329dcb0e151f3649fa4b19146'
$ExpectedSafetyHookArchiveSize = 89233
$ExpectedSafetyHookArchiveSha256 = '5B7005C8DEC9728C7ED5371DAD9F636CA8EF5B7F2F39B387BFACE01664401BC4'
$ExpectedSafetyHookArchiveRoot = 'safetyhook-8a975dee560c424329dcb0e151f3649fa4b19146'
$ExpectedSafetyHookTreeEntries = 55
$ExpectedSafetyHookTreeSha256 = 'DCA5DFEB6FE8E2B9D4EF2F91C4D343CF095107DC0641B298C402D78C2EBE4893'
$ExpectedZydisCommit = '569320ad3c4856da13b9dbf1f0d9e20bda63870e'
$ExpectedZydisArchiveUri = 'https://codeload.github.com/zyantific/zydis/zip/569320ad3c4856da13b9dbf1f0d9e20bda63870e'
$ExpectedZydisArchiveSize = 1095263
$ExpectedZydisArchiveSha256 = 'D84774E10CAD915EE8077AF61DB251EFC5EBF817242B8A4364EDB1E4F9051E14'
$ExpectedZydisArchiveRoot = 'zydis-569320ad3c4856da13b9dbf1f0d9e20bda63870e'
$ExpectedZydisTreeEntries = 598
$ExpectedZydisTreeSha256 = '76B0543008ABC2F2B85139EB52B8BC399EC4094EFE6ED41974344AA97AABE3A2'
$ExpectedZycoreCommit = '74620eefd233bec20daeb66e78e744ff06e273b7'
$ExpectedZycoreArchiveUri = 'https://codeload.github.com/zyantific/zycore-c/zip/74620eefd233bec20daeb66e78e744ff06e273b7'
$ExpectedZycoreArchiveSize = 109986
$ExpectedZycoreArchiveSha256 = 'C1305FC2C820D14543EE21F8FA4555AC373C7BE55A0DE4AC16C15C14134AAF70'
$ExpectedZycoreArchiveRoot = 'zycore-c-74620eefd233bec20daeb66e78e744ff06e273b7'
$ExpectedZycoreTreeEntries = 62
$ExpectedZycoreTreeSha256 = '8E0873475EC899682C7D9E9BFEB09B9ECE2084863D832A1EEE658493DD9B9F26'
$ExpectedCTestNames = @(
    'FreeBuildBuildContractTests',
    'FreeBuildInstallSequenceTests',
    'FreeBuildResultPolicyTests'
)
$ExpectedRuntimeProjectPaths = [ordered]@{
    'FreeBuildNative' = 'native\FreeBuildNativeSupport\FreeBuildNative.vcxproj'
    'FreeBuildBuildContractTests' = 'native\FreeBuildNativeSupport\FreeBuildBuildContractTests.vcxproj'
    'FreeBuildInstallSequenceTests' = 'native\FreeBuildNativeSupport\FreeBuildInstallSequenceTests.vcxproj'
    'FreeBuildResultPolicyTests' = 'native\FreeBuildNativeSupport\FreeBuildResultPolicyTests.vcxproj'
    'safetyhook' = 'third_party\safetyhook\safetyhook.vcxproj'
    'Zydis' = '_deps\zydis-build\Zydis.vcxproj'
    'Zycore' = '_deps\zydis-build\zycore\Zycore.vcxproj'
}
$ExpectedRuntimeProjects = @($ExpectedRuntimeProjectPaths.Keys)
$ExpectedLocalProjectSources = [ordered]@{
    'FreeBuildNative' = @(
        'native\FreeBuildNativeSupport\src\FreeBuildNative.cpp',
        'native\FreeBuildNativeSupport\src\BuildContract.cpp'
    )
    'FreeBuildBuildContractTests' = @(
        'native\FreeBuildNativeSupport\tests\BuildContractTests.cpp',
        'native\FreeBuildNativeSupport\src\BuildContract.cpp'
    )
    'FreeBuildInstallSequenceTests' = @(
        'native\FreeBuildNativeSupport\tests\InstallSequenceTests.cpp'
    )
    'FreeBuildResultPolicyTests' = @(
        'native\FreeBuildNativeSupport\tests\ResultPolicyTests.cpp'
    )
}
$ProcessTimeoutMilliseconds = 3600000

function New-SanitizedChildEnvironment {
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $SourceEnvironment,
        [string] $TrustedRuntimeRoot = ''
    )

    # This is deliberately an allowlist. CMake, MSBuild and compiler
    # variables are not inherited, including names that future tool versions
    # may begin honoring. Normal Windows process-discovery and temporary-path
    # variables remain available.
    $allowedNames = @(
        'ALLUSERSPROFILE', 'COMPUTERNAME', 'DriverData',
        'ProgramData', 'PUBLIC', 'USERDOMAIN',
        'USERDOMAIN_ROAMINGPROFILE', 'USERNAME',
        'ALL_PROXY', 'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY'
    )
    $allowedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($allowedName in $allowedNames) {
        [void]$allowedSet.Add($allowedName)
    }
    $sanitized = [Collections.Generic.Dictionary[string,string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    foreach ($entry in $SourceEnvironment.GetEnumerator()) {
        $name = [string]$entry.Key
        if ($allowedSet.Contains($name) -and $null -ne $entry.Value) {
            $sanitized[$name] = [string]$entry.Value
        }
    }

    if (-not [Environment]::Is64BitOperatingSystem -or
        [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
        throw 'Native build requires a verified x64 Windows operating system.'
    }
    $sanitized['OS'] = 'Windows_NT'
    $sanitized['NUMBER_OF_PROCESSORS'] = [Environment]::ProcessorCount.ToString(
        [Globalization.CultureInfo]::InvariantCulture
    )
    $sanitized['PROCESSOR_ARCHITECTURE'] = 'AMD64'
    $sanitized['MSBUILDDISABLENODEREUSE'] = '1'

    $windowsDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
    $systemDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::System)
    $programFilesContract = Get-NativeBuildRegistryProgramFilesContract
    $programFiles = $programFilesContract.ProgramFiles
    $programFilesX86 = $programFilesContract.ProgramFilesX86
    $commonProgramFiles = $programFilesContract.CommonProgramFiles
    $commonProgramFilesX86 = $programFilesContract.CommonProgramFilesX86
    foreach ($requiredOsPath in @($windowsDirectory, $systemDirectory, $programFiles, $programFilesX86, $PSHOME)) {
        if ([string]::IsNullOrWhiteSpace($requiredOsPath) -or
            -not [IO.Path]::IsPathRooted($requiredOsPath) -or
            -not (Test-Path -LiteralPath $requiredOsPath -PathType Container)) {
            throw "Trusted OS runtime directory is unavailable: $requiredOsPath"
        }
    }
    $sanitized['SystemRoot'] = $windowsDirectory
    $sanitized['windir'] = $windowsDirectory
    $sanitized['SystemDrive'] = [IO.Path]::GetPathRoot($windowsDirectory).TrimEnd('\')
    $sanitized['ComSpec'] = Join-Path $systemDirectory 'cmd.exe'
    $sanitized['ProgramFiles'] = $programFiles
    $sanitized['ProgramFiles(x86)'] = $programFilesX86
    $sanitized['CommonProgramFiles'] = $commonProgramFiles
    $sanitized['CommonProgramFiles(x86)'] = $commonProgramFilesX86
    $sanitized['PATHEXT'] = '.COM;.EXE;.BAT;.CMD'
    $sanitized['PSModulePath'] = Join-Path $PSHOME 'Modules'

    $trustedPathEntries = [Collections.Generic.List[string]]::new()
    $seenTrustedPathEntries = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($trustedPathEntry in @(
        $PSHOME,
        $systemDirectory,
        $windowsDirectory,
        (Join-Path $systemDirectory 'Wbem'),
        (Join-Path $systemDirectory 'WindowsPowerShell\v1.0'),
        (Join-Path $systemDirectory 'OpenSSH')
    )) {
        if ((Test-Path -LiteralPath $trustedPathEntry -PathType Container) -and
            $seenTrustedPathEntries.Add([IO.Path]::GetFullPath($trustedPathEntry))) {
            $trustedPathEntries.Add([IO.Path]::GetFullPath($trustedPathEntry))
        }
    }
    $sanitized['Path'] = [string]::Join(';', $trustedPathEntries)

    if ([string]::IsNullOrWhiteSpace($TrustedRuntimeRoot)) {
        $TrustedRuntimeRoot = Join-Path (
            [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
        ) 'Temp'
    }
    $resolvedRuntimeRoot = [IO.Path]::GetFullPath($TrustedRuntimeRoot)
    if (-not (Test-Path -LiteralPath $resolvedRuntimeRoot -PathType Container)) {
        throw "Trusted child runtime root is unavailable: $resolvedRuntimeRoot"
    }
    $sanitized['TEMP'] = $resolvedRuntimeRoot
    $sanitized['TMP'] = $resolvedRuntimeRoot

    foreach ($forbiddenName in @(
        'CMAKE_TOOLCHAIN_FILE', 'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS',
        'CC', 'CXX', 'RC', 'ASM', 'INCLUDE', 'LIB', 'LIBPATH',
        'VCTargetsPath', 'CL', '_CL_', 'LINK', '_LINK_'
    )) {
        if ($sanitized.ContainsKey($forbiddenName)) {
            throw "Internal environment allowlist admitted forbidden variable $forbiddenName."
        }
    }
    foreach ($name in @($sanitized.Keys)) {
        if (($name -imatch '^MSBuild' -and
                -not $name.Equals('MSBUILDDISABLENODEREUSE', [StringComparison]::OrdinalIgnoreCase)) -or
            $name -imatch '^GIT_') {
            throw "Internal environment allowlist admitted forbidden variable $name."
        }
    }
    if ($sanitized['MSBUILDDISABLENODEREUSE'] -cne '1') {
        throw 'Internal environment allowlist did not disable MSBuild node reuse.'
    }
    return $sanitized
}

function Invoke-ChildProcess {
    param(
        [Parameter(Mandatory)] [string] $FileName,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Parameter(Mandatory)] [string] $WorkingDirectory,
        [Parameter(Mandatory)] [string] $Description,
        [string] $TrustedRuntimeRoot = '',
        [switch] $Quiet
    )

    if (-not [IO.Path]::IsPathRooted($FileName)) {
        throw "$Description executable path must be absolute: $FileName"
    }
    $resolvedFileName = [IO.Path]::GetFullPath($FileName)
    if (-not (Test-Path -LiteralPath $resolvedFileName -PathType Leaf)) {
        throw "$Description executable is missing: $resolvedFileName"
    }
    Assert-NoReparseAncestors -Path $resolvedFileName -Context "$Description executable"
    $requestedWorkingDirectory = [IO.Path]::GetFullPath($WorkingDirectory)
    if (-not (Test-Path -LiteralPath $requestedWorkingDirectory -PathType Container)) {
        throw "$Description requested working directory is missing: $requestedWorkingDirectory"
    }
    $childEnvironment = New-SanitizedChildEnvironment `
        -SourceEnvironment ([Environment]::GetEnvironmentVariables([EnvironmentVariableTarget]::Process)) `
        -TrustedRuntimeRoot $TrustedRuntimeRoot
    $isolatedWorkingDirectory = Join-Path $childEnvironment['TEMP'] "freebuild-child-cwd-$([Guid]::NewGuid().ToString('N'))"
    [void][IO.Directory]::CreateDirectory($isolatedWorkingDirectory)
    Assert-NoReparseAncestors -Path $isolatedWorkingDirectory -Context "$Description isolated working directory"
    if (@(Get-ChildItem -LiteralPath $isolatedWorkingDirectory -Force).Count -ne 0) {
        throw "$Description isolated working directory did not start empty."
    }

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $resolvedFileName
    $startInfo.WorkingDirectory = $isolatedWorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.Environment.Clear()
    foreach ($entry in $childEnvironment.GetEnumerator()) {
        $startInfo.Environment[[string]$entry.Key] = [string]$entry.Value
    }
    foreach ($argument in $Arguments) {
        [void]$startInfo.ArgumentList.Add($argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) {
            throw "Failed to start $Description."
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($ProcessTimeoutMilliseconds)) {
            try {
                $process.Kill($true)
                $process.WaitForExit()
            }
            catch {
                throw "$Description timed out and process-tree termination failed: $($_.Exception.Message)"
            }
            throw "$Description timed out after $ProcessTimeoutMilliseconds ms."
        }
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        if (-not $Quiet) {
            [Console]::Out.Write($stdout)
            [Console]::Error.Write($stderr)
        }
        if ($process.ExitCode -ne 0) {
            throw "$Description failed with exit code $($process.ExitCode). stdout=$stdout stderr=$stderr"
        }
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout = $stdout
            Stderr = $stderr
        }
    }
    finally {
        $process.Dispose()
        if (Test-Path -LiteralPath $isolatedWorkingDirectory -PathType Container) {
            Assert-NoReparseTree -Root $isolatedWorkingDirectory -Context "$Description completed isolated working directory"
            foreach ($file in Get-ChildItem -LiteralPath $isolatedWorkingDirectory -Force -Recurse -File) {
                [IO.File]::SetAttributes($file.FullName, [IO.FileAttributes]::Normal)
            }
            [IO.Directory]::Delete($isolatedWorkingDirectory, $true)
        }
    }
}

function Assert-NoReparseAncestors {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Context
    )

    $current = Get-Item -LiteralPath $Path -Force
    while ($null -ne $current) {
        if (($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Context traverses reparse point: $($current.FullName)"
        }
        $current = if ($current -is [IO.FileInfo]) {
            $current.Directory
        }
        else {
            $current.Parent
        }
    }
}

function Get-NativeBuildRegistryProgramFilesContract {
    $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64
    )
    try {
        $currentVersionKey = $baseKey.OpenSubKey(
            'SOFTWARE\Microsoft\Windows\CurrentVersion',
            $false
        )
        if ($null -eq $currentVersionKey) {
            throw 'Registry64 Windows CurrentVersion key is missing.'
        }
        try {
            $valueContracts = [ordered]@{
                ProgramFiles = 'ProgramFilesDir'
                ProgramFilesX86 = 'ProgramFilesDir (x86)'
                CommonProgramFiles = 'CommonFilesDir'
                CommonProgramFilesX86 = 'CommonFilesDir (x86)'
            }
            $resolvedValues = [ordered]@{}
            foreach ($entry in $valueContracts.GetEnumerator()) {
                $valueName = [string]$entry.Value
                if ($currentVersionKey.GetValueKind($valueName) -ne [Microsoft.Win32.RegistryValueKind]::String) {
                    throw "Registry64 $valueName must be a REG_SZ value."
                }
                $value = $currentVersionKey.GetValue(
                    $valueName,
                    $null,
                    [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
                )
                if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value) -or
                    $value -notmatch '^[A-Za-z]:\\') {
                    throw "Registry64 $valueName is not an absolute local-drive path."
                }
                $canonical = [IO.Path]::GetFullPath($value).TrimEnd(
                    [IO.Path]::DirectorySeparatorChar,
                    [IO.Path]::AltDirectorySeparatorChar
                )
                if (-not [IO.Directory]::Exists($canonical)) {
                    throw "Registry64 $valueName directory is missing: $canonical"
                }
                $driveRoot = [IO.Path]::GetPathRoot($canonical)
                if ($driveRoot -notmatch '^[A-Za-z]:\\$') {
                    throw "Registry64 $valueName is not rooted on a local drive: $canonical"
                }
                $drive = [IO.DriveInfo]::new($driveRoot)
                if ($drive.DriveType -ne [IO.DriveType]::Fixed) {
                    throw "Registry64 $valueName is not on a fixed drive: $canonical"
                }
                $resolvedValues[[string]$entry.Key] = $canonical
            }
            foreach ($pair in @(
                @($resolvedValues.CommonProgramFiles, $resolvedValues.ProgramFiles, 'CommonFilesDir'),
                @($resolvedValues.CommonProgramFilesX86, $resolvedValues.ProgramFilesX86, 'CommonFilesDir (x86)')
            )) {
                if (-not (Test-IsSameOrDescendant -Candidate $pair[0] -Root $pair[1])) {
                    throw "Registry64 $($pair[2]) is outside its matching Program Files root: $($pair[0])"
                }
            }
            return [pscustomobject]$resolvedValues
        }
        finally {
            $currentVersionKey.Dispose()
        }
    }
    finally {
        $baseKey.Dispose()
    }
}

function Get-NativeBuildTrustedProgramFilesRoots {
    $contract = Get-NativeBuildRegistryProgramFilesContract
    $roots = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($root in @($contract.ProgramFiles, $contract.ProgramFilesX86)) {
        if ($seen.Add($root)) {
            $roots.Add($root)
        }
    }
    if ($roots.Count -eq 0) {
        throw 'Registry64 did not provide any unique Program Files roots.'
    }
    return $roots.ToArray()
}

function Assert-NativeBuildTrustedSecurityDescriptor {
    param(
        [Parameter(Mandatory)] [Security.AccessControl.RawSecurityDescriptor] $SecurityDescriptor,
        [Parameter(Mandatory)] [string] $Context
    )

    $privilegedSids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($sid in @(
        'S-1-5-18',
        'S-1-5-32-544',
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    )) {
        [void]$privilegedSids.Add($sid)
    }
    if ($null -eq $SecurityDescriptor.Owner -or
        -not $privilegedSids.Contains($SecurityDescriptor.Owner.Value)) {
        throw "$Context has a nonprivileged owner: $($SecurityDescriptor.Owner.Value)"
    }
    if (($SecurityDescriptor.ControlFlags -band [Security.AccessControl.ControlFlags]::DiscretionaryAclPresent) -eq 0 -or
        $null -eq $SecurityDescriptor.DiscretionaryAcl) {
        throw "$Context has no DACL."
    }
    $dangerousWriteMask = 0x500D0156
    foreach ($ace in $SecurityDescriptor.DiscretionaryAcl) {
        if (($ace.AceFlags -band [Security.AccessControl.AceFlags]::InheritOnly) -ne 0) {
            continue
        }
        if ($ace -isnot [Security.AccessControl.QualifiedAce]) {
            throw "$Context has an unsupported DACL entry."
        }
        if ($ace.AceQualifier -eq [Security.AccessControl.AceQualifier]::AccessAllowed -and
            -not $privilegedSids.Contains($ace.SecurityIdentifier.Value) -and
            ($ace.AccessMask -band $dangerousWriteMask) -ne 0) {
            throw "$Context is writable by nonprivileged SID $($ace.SecurityIdentifier.Value)."
        }
    }
}

function Assert-NativeBuildTrustedParentSecurityDescriptor {
    param(
        [Parameter(Mandatory)] [Security.AccessControl.RawSecurityDescriptor] $SecurityDescriptor,
        [Parameter(Mandatory)] [string] $Context
    )

    $privilegedSids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($sid in @(
        'S-1-5-18',
        'S-1-5-32-544',
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    )) {
        [void]$privilegedSids.Add($sid)
    }
    $ownerValue = if ($null -eq $SecurityDescriptor.Owner) {
        '<null>'
    }
    else {
        $SecurityDescriptor.Owner.Value
    }
    if (-not $privilegedSids.Contains($ownerValue)) {
        throw "$Context parent has a nonprivileged owner: $ownerValue"
    }
    if (($SecurityDescriptor.ControlFlags -band [Security.AccessControl.ControlFlags]::DiscretionaryAclPresent) -eq 0 -or
        $null -eq $SecurityDescriptor.DiscretionaryAcl) {
        throw "$Context parent has no DACL."
    }
    $replaceOrControlMask = 0x100D0040
    foreach ($ace in $SecurityDescriptor.DiscretionaryAcl) {
        if (($ace.AceFlags -band [Security.AccessControl.AceFlags]::InheritOnly) -ne 0) {
            continue
        }
        if ($ace -isnot [Security.AccessControl.QualifiedAce]) {
            throw "$Context parent has an unsupported DACL entry."
        }
        if ($ace.AceQualifier -eq [Security.AccessControl.AceQualifier]::AccessAllowed -and
            -not $privilegedSids.Contains($ace.SecurityIdentifier.Value) -and
            ($ace.AccessMask -band $replaceOrControlMask) -ne 0) {
            throw "$Context parent permits nonprivileged SID $($ace.SecurityIdentifier.Value) to replace, delete, or control a protected ancestor."
        }
    }
}

function Assert-NativeBuildTrustedProgramFilesParentChain {
    param(
        [Parameter(Mandatory)] [string] $TrustedRoot,
        [Parameter(Mandatory)] [string] $Context
    )

    $canonicalRoot = [IO.Path]::GetFullPath($TrustedRoot).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    if (-not [IO.Directory]::Exists($canonicalRoot)) {
        throw "$Context trusted Program Files root is missing: $canonicalRoot"
    }
    $driveRoot = [IO.Path]::GetPathRoot($canonicalRoot).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    $current = (Get-Item -LiteralPath $canonicalRoot -Force).Parent
    if ($null -eq $current) {
        throw "$Context trusted Program Files root has no auditable parent chain: $canonicalRoot"
    }
    while ($null -ne $current) {
        if (($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Context parent chain traverses a reparse point: $($current.FullName)"
        }
        $security = [IO.FileSystemAclExtensions]::GetAccessControl(
            [IO.DirectoryInfo]$current,
            [Security.AccessControl.AccessControlSections]::Owner -bor
                [Security.AccessControl.AccessControlSections]::Access
        )
        $binaryDescriptor = $security.GetSecurityDescriptorBinaryForm()
        $rawDescriptor = [Security.AccessControl.RawSecurityDescriptor]::new($binaryDescriptor, 0)
        Assert-NativeBuildTrustedParentSecurityDescriptor `
            -SecurityDescriptor $rawDescriptor `
            -Context "$Context path component $($current.FullName)"
        $currentCanonical = [IO.Path]::GetFullPath($current.FullName).TrimEnd(
            [IO.Path]::DirectorySeparatorChar,
            [IO.Path]::AltDirectorySeparatorChar
        )
        if ($currentCanonical.Equals($driveRoot, [StringComparison]::OrdinalIgnoreCase)) {
            return
        }
        $current = $current.Parent
    }
    throw "$Context parent chain did not reach its fixed-drive root: $canonicalRoot"
}

function Assert-NativeBuildTrustedProgramFilesPath {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Context,
        [string[]] $TrustedRoots = @()
    )

    if (-not [IO.Path]::IsPathRooted($Path)) {
        throw "$Context path must be absolute: $Path"
    }
    $resolved = [IO.Path]::GetFullPath($Path).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    if (-not [IO.File]::Exists($resolved) -and -not [IO.Directory]::Exists($resolved)) {
        throw "$Context path is missing: $resolved"
    }
    if ($TrustedRoots.Count -eq 0) {
        $TrustedRoots = @(Get-NativeBuildTrustedProgramFilesRoots)
    }
    $matchingRoots = [Collections.Generic.List[string]]::new()
    $seenRoots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($rootText in $TrustedRoots) {
        $root = [IO.Path]::GetFullPath($rootText).TrimEnd(
            [IO.Path]::DirectorySeparatorChar,
            [IO.Path]::AltDirectorySeparatorChar
        )
        if ($seenRoots.Add($root) -and (Test-IsSameOrDescendant -Candidate $resolved -Root $root)) {
            $matchingRoots.Add($root)
        }
    }
    if ($matchingRoots.Count -ne 1) {
        throw "$Context must be located under exactly one trusted Program Files root: $resolved"
    }
    $trustedRoot = $matchingRoots[0]
    $current = Get-Item -LiteralPath $resolved -Force
    while ($null -ne $current) {
        if (($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Context traverses a reparse point: $($current.FullName)"
        }
        $security = if ($current -is [IO.FileInfo]) {
            [IO.FileSystemAclExtensions]::GetAccessControl(
                $current,
                [Security.AccessControl.AccessControlSections]::Owner -bor
                    [Security.AccessControl.AccessControlSections]::Access
            )
        }
        else {
            [IO.FileSystemAclExtensions]::GetAccessControl(
                [IO.DirectoryInfo]$current,
                [Security.AccessControl.AccessControlSections]::Owner -bor
                    [Security.AccessControl.AccessControlSections]::Access
            )
        }
        $binaryDescriptor = $security.GetSecurityDescriptorBinaryForm()
        $rawDescriptor = [Security.AccessControl.RawSecurityDescriptor]::new($binaryDescriptor, 0)
        Assert-NativeBuildTrustedSecurityDescriptor `
            -SecurityDescriptor $rawDescriptor `
            -Context "$Context path component $($current.FullName)"
        if ($current.FullName.Equals($trustedRoot, [StringComparison]::OrdinalIgnoreCase)) {
            Assert-NativeBuildTrustedProgramFilesParentChain `
                -TrustedRoot $trustedRoot `
                -Context $Context
            return $resolved
        }
        $current = if ($current -is [IO.FileInfo]) {
            $current.Directory
        }
        else {
            $current.Parent
        }
    }
    throw "$Context path chain did not reach its trusted Program Files root: $resolved"
}

function Assert-MsbuildResponseTextContract {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $Context
    )

    $lineNumber = 0
    foreach ($line in [regex]::Split($Text, '\r\n|\n|\r')) {
        $lineNumber++
        if ($line -notmatch '^[ \t]*(?:#[^\r\n]*)?$') {
            throw "$Context must be comment-only; line $lineNumber contains an MSBuild argument."
        }
    }
}

function Assert-TrustedMsbuildResponseFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string[]] $TrustedRoots
    )

    $resolved = [IO.Path]::GetFullPath($Path)
    if (-not [IO.File]::Exists($resolved)) {
        return [pscustomobject]@{
            Present = $false
            Path = $resolved
            Size = [UInt64]0
            Sha256 = ''
        }
    }
    [void](Assert-NativeBuildTrustedProgramFilesPath `
        -Path $resolved `
        -Context 'Visual Studio amd64 MSBuild automatic response file' `
        -TrustedRoots $TrustedRoots)
    $bytes = [IO.File]::ReadAllBytes($resolved)
    if ($bytes.Length -gt 4096) {
        throw "Visual Studio amd64 MSBuild automatic response file exceeds 4096 bytes: $($bytes.Length)"
    }
    try {
        $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    }
    catch {
        throw "Visual Studio amd64 MSBuild automatic response file is not strict UTF-8: $($_.Exception.Message)"
    }
    Assert-MsbuildResponseTextContract `
        -Text $text `
        -Context 'Visual Studio amd64 MSBuild automatic response file'
    return [pscustomobject]@{
        Present = $true
        Path = $resolved
        Size = [UInt64]$bytes.Length
        Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    }
}

function Assert-NoMsbuildResponseFiles {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Context
    )

    $resolvedRoot = [IO.Path]::GetFullPath($Root)
    if (-not [IO.Directory]::Exists($resolvedRoot)) {
        throw "$Context root is missing: $resolvedRoot"
    }
    $responseFiles = @(Get-ChildItem -LiteralPath $resolvedRoot -Recurse -Force -File | Where-Object {
        $_.Name.Equals('MSBuild.rsp', [StringComparison]::OrdinalIgnoreCase)
    })
    if ($responseFiles.Count -ne 0) {
        throw "$Context contains forbidden MSBuild.rsp: $($responseFiles.FullName -join ', ')"
    }
}

function Assert-TrustedSignedExecutable {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $ExpectedOriginalFilename,
        [Parameter(Mandatory)] [string] $ExpectedSignerOrganization,
        [string] $ExpectedProductName = '',
        [Parameter(Mandatory)] [string] $Context
    )

    $resolved = [IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "$Context executable is missing: $resolved"
    }
    Assert-NoReparseAncestors -Path $resolved -Context $Context
    $item = Get-Item -LiteralPath $resolved -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "$Context executable is a reparse point: $resolved"
    }
    $version = $item.VersionInfo
    if (-not [string]::IsNullOrEmpty($ExpectedOriginalFilename) -and
        $version.OriginalFilename -cne $ExpectedOriginalFilename) {
        throw "$Context OriginalFilename drift: expected $ExpectedOriginalFilename, found $($version.OriginalFilename)."
    }
    if (-not [string]::IsNullOrEmpty($ExpectedProductName) -and
        $version.ProductName -cne $ExpectedProductName) {
        throw "$Context ProductName drift: expected $ExpectedProductName, found $($version.ProductName)."
    }

    $securityManifest = Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1'
    if (-not (Test-Path -LiteralPath $securityManifest -PathType Leaf)) {
        throw "Trusted PowerShell Security module is missing: $securityManifest"
    }
    Assert-NoReparseAncestors -Path $securityManifest -Context 'PowerShell Security module'
    Import-Module -Name $securityManifest -ErrorAction Stop
    $signature = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $resolved
    if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
        $null -eq $signature.SignerCertificate -or
        $signature.SignerCertificate.Subject -notmatch (',\s*O=' + [regex]::Escape($ExpectedSignerOrganization) + '(?:,|$)')) {
        throw "$Context Authenticode validation failed: status=$($signature.Status) subject=$($signature.SignerCertificate.Subject)"
    }
    return $resolved
}

function Resolve-TrustedVsWhereExecutable {
    $programFilesContract = Get-NativeBuildRegistryProgramFilesContract
    $trustedRootList = [Collections.Generic.List[string]]::new()
    $seenTrustedRoots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($root in @($programFilesContract.ProgramFiles, $programFilesContract.ProgramFilesX86)) {
        if ($seenTrustedRoots.Add($root)) {
            $trustedRootList.Add($root)
        }
    }
    if ($trustedRootList.Count -eq 0) {
        throw 'Registry64 did not provide any unique Program Files roots.'
    }
    $trustedRoots = $trustedRootList.ToArray()
    $programFilesX86 = $programFilesContract.ProgramFilesX86
    $candidate = Join-Path $programFilesX86 'Microsoft Visual Studio\Installer\vswhere.exe'
    [void](Assert-NativeBuildTrustedProgramFilesPath `
        -Path $candidate `
        -Context 'Visual Studio Installer vswhere' `
        -TrustedRoots $trustedRoots)
    return Assert-TrustedSignedExecutable `
        -Path $candidate `
        -ExpectedOriginalFilename 'vswhere.exe' `
        -ExpectedProductName 'Visual Studio Setup' `
        -ExpectedSignerOrganization 'Microsoft Corporation' `
        -Context 'Visual Studio Installer vswhere'
}

function Assert-NoReparseTree {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Context
    )

    $items = @((Get-Item -LiteralPath $Root -Force)) + @(Get-ChildItem -LiteralPath $Root -Recurse -Force)
    foreach ($item in $items) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Context contains reparse point: $($item.FullName)"
        }
    }
}

function Test-IsSameOrDescendant {
    param(
        [Parameter(Mandatory)] [string] $Candidate,
        [Parameter(Mandatory)] [string] $Root
    )

    $resolvedCandidate = [IO.Path]::GetFullPath($Candidate).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    $resolvedRoot = [IO.Path]::GetFullPath($Root).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    return $resolvedCandidate.Equals($resolvedRoot, [StringComparison]::OrdinalIgnoreCase) -or
        $resolvedCandidate.StartsWith(
            $resolvedRoot + [IO.Path]::DirectorySeparatorChar,
            [StringComparison]::OrdinalIgnoreCase
        )
}

function Get-RepositoryLayout {
    param([Parameter(Mandatory)] [string] $RepositoryRoot)

    $resolvedRepositoryRoot = [IO.Path]::GetFullPath($RepositoryRoot)
    $dotGitPath = Join-Path $resolvedRepositoryRoot '.git'
    if (Test-Path -LiteralPath $dotGitPath -PathType Container) {
        $commonDirectory = [IO.Path]::GetFullPath($dotGitPath)
    }
    elseif (Test-Path -LiteralPath $dotGitPath -PathType Leaf) {
        $dotGitItem = Get-Item -LiteralPath $dotGitPath -Force
        if (($dotGitItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $dotGitItem.Length -gt 4096) {
            throw "Repository .git metadata is not a small plain file: $dotGitPath"
        }
        $dotGitText = [IO.File]::ReadAllText($dotGitPath).Trim()
        if ($dotGitText -notmatch '^gitdir: (?<Path>[^\r\n]+)$') {
            throw 'Repository .git metadata has an unexpected format.'
        }
        $gitDirectoryText = $Matches['Path']
        $gitDirectory = if ([IO.Path]::IsPathRooted($gitDirectoryText)) {
            [IO.Path]::GetFullPath($gitDirectoryText)
        }
        else {
            [IO.Path]::GetFullPath((Join-Path $resolvedRepositoryRoot $gitDirectoryText))
        }
        if (-not (Test-Path -LiteralPath $gitDirectory -PathType Container)) {
            throw "Worktree Git directory is missing: $gitDirectory"
        }
        Assert-NoReparseAncestors -Path $gitDirectory -Context 'worktree Git directory'
        $commonMetadataPath = Join-Path $gitDirectory 'commondir'
        if (-not (Test-Path -LiteralPath $commonMetadataPath -PathType Leaf)) {
            throw "Worktree commondir metadata is missing: $commonMetadataPath"
        }
        $commonMetadataItem = Get-Item -LiteralPath $commonMetadataPath -Force
        if (($commonMetadataItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $commonMetadataItem.Length -gt 4096) {
            throw "Worktree commondir metadata is not a small plain file: $commonMetadataPath"
        }
        $commonText = [IO.File]::ReadAllText($commonMetadataPath).Trim()
        if ([string]::IsNullOrWhiteSpace($commonText) -or $commonText.IndexOfAny([char[]](0..31)) -ge 0) {
            throw 'Worktree commondir metadata is invalid.'
        }
        $commonDirectory = if ([IO.Path]::IsPathRooted($commonText)) {
            [IO.Path]::GetFullPath($commonText)
        }
        else {
            [IO.Path]::GetFullPath((Join-Path $gitDirectory $commonText))
        }
    }
    else {
        throw "Repository .git metadata is missing: $dotGitPath"
    }
    if (-not (Test-Path -LiteralPath $commonDirectory -PathType Container)) {
        throw "Git common directory is missing: $commonDirectory"
    }
    Assert-NoReparseAncestors -Path $commonDirectory -Context 'Git common directory'
    $primaryRepositoryRoot = [IO.Path]::GetFullPath((Split-Path -Parent $commonDirectory))
    $workspaceRoot = [IO.Path]::GetFullPath((Split-Path -Parent $primaryRepositoryRoot))
    return [pscustomobject]@{
        CommonDirectory = $commonDirectory
        PrimaryRepositoryRoot = $primaryRepositoryRoot
        WorkspaceRoot = $workspaceRoot
    }
}

function Get-CanonicalSourceTreeEvidence {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [string[]] $ExcludedRelativePaths = @()
    )

    $resolvedRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) {
        throw "Source tree root is missing: $resolvedRoot"
    }
    Assert-NoReparseAncestors -Path $resolvedRoot -Context 'source tree root'
    Assert-NoReparseTree -Root $resolvedRoot -Context 'source tree'
    $excluded = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($excludedPath in $ExcludedRelativePaths) {
        if ([string]::IsNullOrWhiteSpace($excludedPath) -or
            $excludedPath.Contains('\') -or $excludedPath.Contains('/') -or
            -not $excluded.Add($excludedPath)) {
            throw "Source-tree exclusion must be a unique root-level name: $excludedPath"
        }
        $excludedItemPath = Join-Path $resolvedRoot $excludedPath
        if (-not (Test-Path -LiteralPath $excludedItemPath -PathType Leaf)) {
            throw "Required excluded source metadata file is missing: $excludedItemPath"
        }
        $excludedItem = Get-Item -LiteralPath $excludedItemPath -Force
        if (($excludedItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Excluded source metadata is a reparse point: $excludedItemPath"
        }
    }

    $byPath = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $caseFolded = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in Get-ChildItem -LiteralPath $resolvedRoot -Force -Recurse) {
        $relativePath = [IO.Path]::GetRelativePath($resolvedRoot, $item.FullName).Replace('\', '/')
        if ($excluded.Contains($relativePath)) {
            continue
        }
        if ($relativePath.Length -eq 0 -or $relativePath.Length -gt 1024 -or
            $relativePath.IndexOfAny([char[]](0..31)) -ge 0 -or
            -not $caseFolded.Add($relativePath) -or
            $byPath.ContainsKey($relativePath)) {
            throw "Source tree contains an invalid, duplicate, or case-colliding path: $relativePath"
        }
        if ($item -isnot [IO.FileInfo] -and $item -isnot [IO.DirectoryInfo]) {
            throw "Source tree contains a non-file/non-directory entry: $relativePath"
        }
        $byPath[$relativePath] = $item
    }
    $paths = [string[]]@($byPath.Keys)
    [Array]::Sort($paths, [StringComparer]::Ordinal)
    $records = [Collections.Generic.List[object]]::new()
    foreach ($relativePath in $paths) {
        $item = $byPath[$relativePath]
        if ($item -is [IO.DirectoryInfo]) {
            $records.Add([pscustomobject]@{
                RelativePath = $relativePath
                Kind = 'Directory'
                SourcePath = $item.FullName
                Length = [UInt64]0
                Sha256 = ''
            })
            continue
        }
        $stream = [IO.FileStream]::new(
            $item.FullName,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::Read,
            65536,
            [IO.FileOptions]::SequentialScan
        )
        try {
            if ($stream.Length -gt 64MB) {
                throw "Source tree file exceeds 64 MiB: $relativePath"
            }
            $length = [UInt64]$stream.Length
            $sha = [Security.Cryptography.SHA256]::Create()
            try {
                $hash = $sha.ComputeHash($stream)
            }
            finally {
                $sha.Dispose()
            }
            if ([UInt64]$stream.Length -ne $length) {
                throw "Source tree file length changed while hashing: $relativePath"
            }
            $records.Add([pscustomobject]@{
                RelativePath = $relativePath
                Kind = 'File'
                SourcePath = $item.FullName
                Length = $length
                Sha256 = [Convert]::ToHexString($hash)
            })
        }
        finally {
            $stream.Dispose()
        }
    }

    $manifest = [IO.MemoryStream]::new()
    $writer = [IO.BinaryWriter]::new($manifest, [Text.UTF8Encoding]::new($false, $true), $true)
    try {
        $domain = [Text.Encoding]::ASCII.GetBytes('FREEBUILD_SOURCE_TREE')
        $writer.Write([UInt32]$domain.Length)
        $writer.Write($domain)
        $writer.Write([UInt32]1)
        $writer.Write([UInt32]$records.Count)
        foreach ($record in $records) {
            $pathBytes = [Text.UTF8Encoding]::new($false, $true).GetBytes($record.RelativePath)
            $kindByte = if ($record.Kind -ceq 'Directory') { [byte]0x44 } else { [byte]0x46 }
            $writer.Write($kindByte)
            $writer.Write([UInt32]$pathBytes.Length)
            $writer.Write($pathBytes)
            if ($record.Kind -ceq 'File') {
                $writer.Write([UInt64]$record.Length)
                $writer.Write([Convert]::FromHexString($record.Sha256))
            }
        }
        $writer.Flush()
        $treeHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($manifest.ToArray()))
    }
    finally {
        $writer.Dispose()
        $manifest.Dispose()
    }
    return [pscustomobject]@{
        Root = $resolvedRoot
        EntryCount = $records.Count
        Sha256 = $treeHash
        Entries = $records.ToArray()
    }
}

function Assert-SourceTreeEvidence {
    param(
        [Parameter(Mandatory)] $Evidence,
        [Parameter(Mandatory)] [int] $ExpectedEntryCount,
        [Parameter(Mandatory)] [string] $ExpectedSha256,
        [Parameter(Mandatory)] [string] $Context
    )
    if ($Evidence.EntryCount -ne $ExpectedEntryCount -or $Evidence.Sha256 -cne $ExpectedSha256) {
        throw "$Context tree drift: expected $ExpectedEntryCount/$ExpectedSha256, found $($Evidence.EntryCount)/$($Evidence.Sha256)."
    }
}

function Assert-VerifiedSourceSnapshotContracts {
    param(
        [Parameter(Mandatory)] [string] $SafetyHookPath,
        [Parameter(Mandatory)] [string] $ZydisPath,
        [Parameter(Mandatory)] [string] $ZycorePath,
        [Parameter(Mandatory)] [string] $Context
    )

    $contracts = @(
        [pscustomobject]@{
            Name = 'SafetyHook'
            Path = $SafetyHookPath
            EntryCount = $ExpectedSafetyHookTreeEntries
            Sha256 = $ExpectedSafetyHookTreeSha256
        },
        [pscustomobject]@{
            Name = 'Zydis'
            Path = $ZydisPath
            EntryCount = $ExpectedZydisTreeEntries
            Sha256 = $ExpectedZydisTreeSha256
        },
        [pscustomobject]@{
            Name = 'Zycore'
            Path = $ZycorePath
            EntryCount = $ExpectedZycoreTreeEntries
            Sha256 = $ExpectedZycoreTreeSha256
        }
    )
    foreach ($contract in $contracts) {
        $evidence = Get-CanonicalSourceTreeEvidence -Root $contract.Path
        Assert-SourceTreeEvidence `
            -Evidence $evidence `
            -ExpectedEntryCount $contract.EntryCount `
            -ExpectedSha256 $contract.Sha256 `
            -Context "$Context $($contract.Name) snapshot"
    }
    Write-Output "VERIFIED_SOURCE_SNAPSHOTS_$($Context.ToUpperInvariant().Replace(' ', '_'))=3/3"
}

function Copy-VerifiedSourceSnapshot {
    param(
        [Parameter(Mandatory)] [string] $SourceRoot,
        [Parameter(Mandatory)] [string] $DestinationRoot,
        [Parameter(Mandatory)] [int] $ExpectedEntryCount,
        [Parameter(Mandatory)] [string] $ExpectedSha256,
        [string[]] $ExcludedRelativePaths = @()
    )

    $sourceEvidence = Get-CanonicalSourceTreeEvidence -Root $SourceRoot -ExcludedRelativePaths $ExcludedRelativePaths
    Assert-SourceTreeEvidence -Evidence $sourceEvidence -ExpectedEntryCount $ExpectedEntryCount -ExpectedSha256 $ExpectedSha256 -Context 'source snapshot input'
    $resolvedDestination = [IO.Path]::GetFullPath($DestinationRoot)
    if (Test-Path -LiteralPath $resolvedDestination) {
        throw "Verified snapshot destination must start absent: $resolvedDestination"
    }
    $destinationParent = Split-Path -Parent $resolvedDestination
    if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
        throw "Verified snapshot parent is missing: $destinationParent"
    }
    Assert-NoReparseAncestors -Path $destinationParent -Context 'verified snapshot parent'
    $pending = "$resolvedDestination.extracting.$([Guid]::NewGuid().ToString('N'))"
    [void][IO.Directory]::CreateDirectory($pending)
    $committed = $false
    try {
        foreach ($entry in $sourceEvidence.Entries) {
            $destinationPath = Join-Path $pending ($entry.RelativePath.Replace('/', '\'))
            if ($entry.Kind -ceq 'Directory') {
                [void][IO.Directory]::CreateDirectory($destinationPath)
                continue
            }
            $parent = Split-Path -Parent $destinationPath
            [void][IO.Directory]::CreateDirectory($parent)
            $sourceStream = [IO.FileStream]::new($entry.SourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            $destinationStream = [IO.FileStream]::new($destinationPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $sourceStream.CopyTo($destinationStream, 65536)
                $destinationStream.Flush($true)
            }
            finally {
                $destinationStream.Dispose()
                $sourceStream.Dispose()
            }
            [IO.File]::SetAttributes($destinationPath, [IO.FileAttributes]::ReadOnly)
        }
        $pendingEvidence = Get-CanonicalSourceTreeEvidence -Root $pending
        Assert-SourceTreeEvidence -Evidence $pendingEvidence -ExpectedEntryCount $ExpectedEntryCount -ExpectedSha256 $ExpectedSha256 -Context 'copied source snapshot'
        [IO.Directory]::Move($pending, $resolvedDestination)
        $committed = $true
        $finalEvidence = Get-CanonicalSourceTreeEvidence -Root $resolvedDestination
        Assert-SourceTreeEvidence -Evidence $finalEvidence -ExpectedEntryCount $ExpectedEntryCount -ExpectedSha256 $ExpectedSha256 -Context 'committed source snapshot'
        return $resolvedDestination
    }
    finally {
        if (-not $committed -and (Test-Path -LiteralPath $pending -PathType Container)) {
            try {
                Assert-NoReparseTree -Root $pending -Context 'failed source snapshot'
                foreach ($file in Get-ChildItem -LiteralPath $pending -Force -Recurse -File) {
                    [IO.File]::SetAttributes($file.FullName, [IO.FileAttributes]::Normal)
                }
                [IO.Directory]::Delete($pending, $true)
            }
            catch {
                throw "Source snapshot failed and safe cleanup also failed; retained ${pending}: $($_.Exception.Message)"
            }
        }
    }
}

function Get-VerifiedSourceArchive {
    param(
        [Parameter(Mandatory)] [string] $Uri,
        [Parameter(Mandatory)] [string] $OutputPath,
        [Parameter(Mandatory)] [UInt64] $ExpectedSize,
        [Parameter(Mandatory)] [string] $ExpectedSha256
    )

    $parsedUri = $null
    if (-not [Uri]::TryCreate($Uri, [UriKind]::Absolute, [ref]$parsedUri) -or
        $parsedUri.Scheme -cne 'https' -or
        $parsedUri.Host -cne 'codeload.github.com' -or
        -not $parsedUri.IsDefaultPort -or
        -not [string]::IsNullOrEmpty($parsedUri.UserInfo) -or
        -not [string]::IsNullOrEmpty($parsedUri.Query) -or
        -not [string]::IsNullOrEmpty($parsedUri.Fragment) -or
        $parsedUri.AbsolutePath -notmatch '^/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/zip/[0-9a-f]{40}$') {
        throw "Source archive URI is outside the fixed codeload HTTPS contract: $Uri"
    }
    if ($ExpectedSize -eq 0 -or $ExpectedSize -gt 8MB -or $ExpectedSha256 -notmatch '^[0-9A-F]{64}$') {
        throw 'Source archive size/hash oracle is invalid.'
    }
    $resolvedOutput = [IO.Path]::GetFullPath($OutputPath)
    if (Test-Path -LiteralPath $resolvedOutput) {
        throw "Source archive output must start absent: $resolvedOutput"
    }
    $outputParent = Split-Path -Parent $resolvedOutput
    if (-not (Test-Path -LiteralPath $outputParent -PathType Container)) {
        throw "Source archive output parent is missing: $outputParent"
    }
    Assert-NoReparseAncestors -Path $outputParent -Context 'source archive output parent'

    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.AutomaticDecompression = [Net.DecompressionMethods]::None
    $handler.UseCookies = $false
    $handler.UseDefaultCredentials = $false
    $client = [Net.Http.HttpClient]::new($handler, $true)
    $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromMinutes(5))
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $parsedUri)
    [void]$request.Headers.TryAddWithoutValidation('Accept-Encoding', 'identity')
    $committed = $false
    try {
        $response = $client.SendAsync(
            $request,
            [Net.Http.HttpCompletionOption]::ResponseHeadersRead,
            $deadline.Token
        ).GetAwaiter().GetResult()
        try {
            if ($response.StatusCode -ne [Net.HttpStatusCode]::OK -or $null -ne $response.Headers.Location) {
                throw "Source archive HTTP response is not an unredirected 200: $([int]$response.StatusCode) location=$($response.Headers.Location)"
            }
            if ($null -ne $response.Content.Headers.ContentLength -and
                [UInt64]$response.Content.Headers.ContentLength -ne $ExpectedSize) {
                throw "Source archive Content-Length drift: expected $ExpectedSize, found $($response.Content.Headers.ContentLength)."
            }
            $networkStream = $response.Content.ReadAsStreamAsync($deadline.Token).GetAwaiter().GetResult()
            $outputStream = [IO.FileStream]::new(
                $resolvedOutput,
                [IO.FileMode]::CreateNew,
                [IO.FileAccess]::Write,
                [IO.FileShare]::None,
                65536,
                [IO.FileOptions]::WriteThrough
            )
            try {
                $buffer = [byte[]]::new(65536)
                [UInt64]$total = 0
                while (($read = $networkStream.ReadAsync(
                    $buffer,
                    0,
                    $buffer.Length,
                    $deadline.Token
                ).GetAwaiter().GetResult()) -gt 0) {
                    $total += [UInt64]$read
                    if ($total -gt $ExpectedSize) {
                        throw "Source archive exceeded exact expected size $ExpectedSize."
                    }
                    $outputStream.Write($buffer, 0, $read)
                }
                $outputStream.Flush($true)
                if ($total -ne $ExpectedSize) {
                    throw "Source archive size drift: expected $ExpectedSize, found $total."
                }
            }
            finally {
                $outputStream.Dispose()
                $networkStream.Dispose()
            }
        }
        finally {
            $response.Dispose()
        }
        $identity = Get-FileIdentity -Path $resolvedOutput
        if ([UInt64]$identity.Length -ne $ExpectedSize -or $identity.Sha256 -cne $ExpectedSha256) {
            throw "Source archive identity drift: expected $ExpectedSize/$ExpectedSha256, found $($identity.Length)/$($identity.Sha256)."
        }
        $committed = $true
        return $resolvedOutput
    }
    catch [OperationCanceledException] {
        throw 'Source archive transfer exceeded its single five-minute deadline.'
    }
    finally {
        $request.Dispose()
        $client.Dispose()
        $deadline.Dispose()
        if (-not $committed -and (Test-Path -LiteralPath $resolvedOutput -PathType Leaf)) {
            [IO.File]::Delete($resolvedOutput)
        }
    }
}

function Expand-VerifiedSourceArchive {
    param(
        [Parameter(Mandatory)] [string] $ArchivePath,
        [Parameter(Mandatory)] [string] $DestinationRoot,
        [Parameter(Mandatory)] [string] $ExpectedTopDirectory,
        [Parameter(Mandatory)] [UInt64] $ExpectedArchiveSize,
        [Parameter(Mandatory)] [string] $ExpectedArchiveSha256,
        [Parameter(Mandatory)] [int] $ExpectedTreeEntries,
        [Parameter(Mandatory)] [string] $ExpectedTreeSha256
    )

    if ($ExpectedArchiveSize -eq 0 -or $ExpectedArchiveSize -gt 8MB -or
        $ExpectedArchiveSha256 -notmatch '^[0-9A-F]{64}$') {
        throw 'Archive size/hash oracle is invalid.'
    }
    if ($ExpectedTopDirectory -notmatch '^[A-Za-z0-9_.-]+-[0-9a-f]{40}$') {
        throw "Expected archive top directory is invalid: $ExpectedTopDirectory"
    }
    $resolvedDestination = [IO.Path]::GetFullPath($DestinationRoot)
    if (Test-Path -LiteralPath $resolvedDestination) {
        throw "Archive destination must start absent: $resolvedDestination"
    }
    $destinationParent = Split-Path -Parent $resolvedDestination
    if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
        throw "Archive destination parent is missing: $destinationParent"
    }
    Assert-NoReparseAncestors -Path $destinationParent -Context 'archive destination parent'
    $pending = "$resolvedDestination.extracting.$([Guid]::NewGuid().ToString('N'))"
    [void][IO.Directory]::CreateDirectory($pending)
    $committed = $false
    $archiveStream = $null
    $zip = $null
    try {
        $archiveStream = [IO.FileStream]::new(
            $ArchivePath,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::Read,
            65536,
            [IO.FileOptions]::SequentialScan
        )
        $archiveLength = [UInt64]$archiveStream.Length
        $archiveHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($archiveStream))
        if ([UInt64]$archiveStream.Length -ne $archiveLength -or
            $archiveLength -ne $ExpectedArchiveSize -or
            $archiveHash -cne $ExpectedArchiveSha256) {
            throw "Archive identity must pass exact size/SHA on the held handle before ZIP parsing: expected $ExpectedArchiveSize/$ExpectedArchiveSha256, found $archiveLength/$archiveHash."
        }
        [void]$archiveStream.Seek(0, [IO.SeekOrigin]::Begin)
        $zip = [IO.Compression.ZipArchive]::new($archiveStream, [IO.Compression.ZipArchiveMode]::Read, $false)
        if ($zip.Entries.Count -eq 0 -or $zip.Entries.Count -gt 2048) {
            throw "Archive entry count is outside 1..2048: $($zip.Entries.Count)"
        }
        $validatedEntries = [Collections.Generic.List[object]]::new()
        $ordinalPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $foldedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $pathKinds = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
        [UInt64]$totalExpanded = 0
        $rootEntryCount = 0
        foreach ($entry in $zip.Entries) {
            $fullName = $entry.FullName
            if ([string]::IsNullOrEmpty($fullName) -or $fullName.Length -gt 1200 -or
                $fullName.Contains('\') -or $fullName.Contains(':') -or
                $fullName.StartsWith('/') -or $fullName.StartsWith('//') -or
                $fullName.IndexOfAny([char[]](0..31)) -ge 0) {
                throw "Archive contains an unsafe path: $fullName"
            }
            $isDirectory = $fullName.EndsWith('/', [StringComparison]::Ordinal)
            $trimmedName = if ($isDirectory) { $fullName.Substring(0, $fullName.Length - 1) } else { $fullName }
            $segments = @($trimmedName -split '/')
            if ($segments.Count -eq 0 -or $segments[0] -cne $ExpectedTopDirectory) {
                throw "Archive contains a second or unexpected top root: $fullName"
            }
            foreach ($segment in $segments) {
                $baseName = ($segment -split '\.', 2)[0]
                if ([string]::IsNullOrEmpty($segment) -or $segment -in @('.', '..') -or
                    $segment.EndsWith(' ') -or $segment.EndsWith('.') -or
                    $baseName -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') {
                    throw "Archive contains an unsafe Windows path segment: $fullName"
                }
            }
            if ($segments.Count -eq 1) {
                if (-not $isDirectory -or $fullName -cne "$ExpectedTopDirectory/") {
                    throw "Archive top root must be one exact directory entry: $fullName"
                }
                $rootEntryCount++
                continue
            }
            $relativePath = [string]::Join('/', $segments[1..($segments.Count - 1)])
            if (-not $ordinalPaths.Add($relativePath) -or -not $foldedPaths.Add($relativePath)) {
                throw "Archive contains a duplicate or case-colliding path: $relativePath"
            }
            $kind = if ($isDirectory) { 'Directory' } else { 'File' }
            $pathKinds[$relativePath] = $kind
            $externalAttributes = [BitConverter]::ToUInt32(
                [BitConverter]::GetBytes([int]$entry.ExternalAttributes),
                0
            )
            $unixType = ($externalAttributes -shr 16) -band 0xF000
            $expectedUnixType = if ($isDirectory) { 0x4000 } else { 0x8000 }
            if (($externalAttributes -band [UInt32][IO.FileAttributes]::ReparsePoint) -ne 0 -or
                ($unixType -ne 0 -and $unixType -ne $expectedUnixType)) {
                throw "Archive contains a symlink, reparse point, or special entry: $relativePath"
            }
            if ($isDirectory) {
                if ($entry.Length -ne 0 -or $entry.CompressedLength -ne 0) {
                    throw "Archive directory carries file data: $relativePath"
                }
            }
            else {
                if ($entry.Length -gt 8MB) {
                    throw "Archive entry exceeds 8 MiB: $relativePath"
                }
                $totalExpanded += [UInt64]$entry.Length
                if ($totalExpanded -gt 32MB -or
                    ($entry.Length -gt 1MB -and ($entry.CompressedLength -eq 0 -or $entry.Length -gt ($entry.CompressedLength * 100)))) {
                    throw "Archive expanded-size or compression-ratio limit exceeded: $relativePath"
                }
            }
            $validatedEntries.Add([pscustomobject]@{
                Entry = $entry
                RelativePath = $relativePath
                Kind = $kind
            })
        }
        if ($rootEntryCount -ne 1) {
            throw "Archive must contain exactly one explicit top-root entry; found $rootEntryCount."
        }
        foreach ($validated in $validatedEntries) {
            $parts = @($validated.RelativePath -split '/')
            if ($parts.Count -le 1) { continue }
            for ($partCount = 1; $partCount -lt $parts.Count; $partCount++) {
                $parentPath = [string]::Join('/', $parts[0..($partCount - 1)])
                if ($pathKinds.ContainsKey($parentPath) -and $pathKinds[$parentPath] -cne 'Directory') {
                    throw "Archive contains a file/directory prefix collision: $parentPath"
                }
            }
        }
        foreach ($validated in $validatedEntries) {
            $destinationPath = Join-Path $pending ($validated.RelativePath.Replace('/', '\'))
            if ($validated.Kind -ceq 'Directory') {
                [void][IO.Directory]::CreateDirectory($destinationPath)
                continue
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destinationPath))
            $entryStream = $validated.Entry.Open()
            $outputStream = [IO.FileStream]::new($destinationPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $buffer = [byte[]]::new(65536)
                [UInt64]$written = 0
                while (($read = $entryStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $written += [UInt64]$read
                    if ($written -gt [UInt64]$validated.Entry.Length) {
                        throw "Archive entry expanded beyond declared length: $($validated.RelativePath)"
                    }
                    $outputStream.Write($buffer, 0, $read)
                }
                $outputStream.Flush($true)
                if ($written -ne [UInt64]$validated.Entry.Length) {
                    throw "Archive entry length drift while extracting: $($validated.RelativePath)"
                }
            }
            finally {
                $outputStream.Dispose()
                $entryStream.Dispose()
            }
            [IO.File]::SetAttributes($destinationPath, [IO.FileAttributes]::ReadOnly)
        }
        $zip.Dispose()
        $zip = $null
        $archiveStream.Dispose()
        $archiveStream = $null
        $pendingEvidence = Get-CanonicalSourceTreeEvidence -Root $pending
        Assert-SourceTreeEvidence -Evidence $pendingEvidence -ExpectedEntryCount $ExpectedTreeEntries -ExpectedSha256 $ExpectedTreeSha256 -Context 'extracted source archive'
        [IO.Directory]::Move($pending, $resolvedDestination)
        $committed = $true
        $finalEvidence = Get-CanonicalSourceTreeEvidence -Root $resolvedDestination
        Assert-SourceTreeEvidence -Evidence $finalEvidence -ExpectedEntryCount $ExpectedTreeEntries -ExpectedSha256 $ExpectedTreeSha256 -Context 'committed source archive'
        return $resolvedDestination
    }
    finally {
        if ($null -ne $zip) { $zip.Dispose() }
        if ($null -ne $archiveStream) { $archiveStream.Dispose() }
        if (-not $committed -and (Test-Path -LiteralPath $pending -PathType Container)) {
            try {
                Assert-NoReparseTree -Root $pending -Context 'failed archive extraction'
                foreach ($file in Get-ChildItem -LiteralPath $pending -Force -Recurse -File) {
                    [IO.File]::SetAttributes($file.FullName, [IO.FileAttributes]::Normal)
                }
                [IO.Directory]::Delete($pending, $true)
            }
            catch {
                throw "Archive extraction failed and safe cleanup also failed; retained ${pending}: $($_.Exception.Message)"
            }
        }
    }
}

function New-VerifiedDependencyTree {
    param([Parameter(Mandatory)] [string] $BuildRoot)

    $verifiedRoot = Join-Path $BuildRoot 'verified-sources'
    $archiveRoot = Join-Path $BuildRoot 'verified-archives'
    [void][IO.Directory]::CreateDirectory($verifiedRoot)
    [void][IO.Directory]::CreateDirectory($archiveRoot)
    Assert-NoReparseAncestors -Path $verifiedRoot -Context 'verified dependency root'
    Assert-NoReparseAncestors -Path $archiveRoot -Context 'verified archive root'

    $safetyHookArchive = Get-VerifiedSourceArchive `
        -Uri $ExpectedSafetyHookArchiveUri `
        -OutputPath (Join-Path $archiveRoot 'safetyhook.zip') `
        -ExpectedSize $ExpectedSafetyHookArchiveSize `
        -ExpectedSha256 $ExpectedSafetyHookArchiveSha256
    $zydisArchive = Get-VerifiedSourceArchive `
        -Uri $ExpectedZydisArchiveUri `
        -OutputPath (Join-Path $archiveRoot 'zydis.zip') `
        -ExpectedSize $ExpectedZydisArchiveSize `
        -ExpectedSha256 $ExpectedZydisArchiveSha256
    $zycoreArchive = Get-VerifiedSourceArchive `
        -Uri $ExpectedZycoreArchiveUri `
        -OutputPath (Join-Path $archiveRoot 'zycore.zip') `
        -ExpectedSize $ExpectedZycoreArchiveSize `
        -ExpectedSha256 $ExpectedZycoreArchiveSha256
    $safetyHookPath = Expand-VerifiedSourceArchive `
        -ArchivePath $safetyHookArchive `
        -DestinationRoot (Join-Path $verifiedRoot 'safetyhook') `
        -ExpectedTopDirectory $ExpectedSafetyHookArchiveRoot `
        -ExpectedArchiveSize $ExpectedSafetyHookArchiveSize `
        -ExpectedArchiveSha256 $ExpectedSafetyHookArchiveSha256 `
        -ExpectedTreeEntries $ExpectedSafetyHookTreeEntries `
        -ExpectedTreeSha256 $ExpectedSafetyHookTreeSha256
    $zydisPath = Expand-VerifiedSourceArchive `
        -ArchivePath $zydisArchive `
        -DestinationRoot (Join-Path $verifiedRoot 'zydis') `
        -ExpectedTopDirectory $ExpectedZydisArchiveRoot `
        -ExpectedArchiveSize $ExpectedZydisArchiveSize `
        -ExpectedArchiveSha256 $ExpectedZydisArchiveSha256 `
        -ExpectedTreeEntries $ExpectedZydisTreeEntries `
        -ExpectedTreeSha256 $ExpectedZydisTreeSha256
    $zycorePath = Expand-VerifiedSourceArchive `
        -ArchivePath $zycoreArchive `
        -DestinationRoot (Join-Path $verifiedRoot 'zycore') `
        -ExpectedTopDirectory $ExpectedZycoreArchiveRoot `
        -ExpectedArchiveSize $ExpectedZycoreArchiveSize `
        -ExpectedArchiveSha256 $ExpectedZycoreArchiveSha256 `
        -ExpectedTreeEntries $ExpectedZycoreTreeEntries `
        -ExpectedTreeSha256 $ExpectedZycoreTreeSha256

    $gitmodulesPath = Join-Path $zydisPath '.gitmodules'
    if (-not (Test-Path -LiteralPath $gitmodulesPath -PathType Leaf)) {
        throw "Verified Zydis .gitmodules is missing: $gitmodulesPath"
    }
    $gitmodulesText = [IO.File]::ReadAllText($gitmodulesPath)
    if ($gitmodulesText -notmatch '(?m)^\s*\[submodule "dependencies/zycore"\]\s*$' -or
        $gitmodulesText -notmatch '(?m)^\s*path\s*=\s*dependencies/zycore\s*$' -or
        $gitmodulesText -notmatch '(?m)^\s*url\s*=\s*https://github\.com/zyantific/zycore-c\s*$') {
        throw 'Verified Zydis .gitmodules relationship to Zycore drifted.'
    }

    return [pscustomobject]@{
        Root = $verifiedRoot
        ArchiveRoot = $archiveRoot
        SafetyHook = $safetyHookPath
        Zydis = $zydisPath
        Zycore = $zycorePath
    }
}

function Get-CMakeCacheValue {
    param(
        [Parameter(Mandatory)] [string] $CacheText,
        [Parameter(Mandatory)] [string] $Name
    )

    $matches = [regex]::Matches($CacheText, "(?m)^$([regex]::Escape($Name)):[^=]+=(?<Value>.*)$")
    if ($matches.Count -ne 1) {
        throw "CMake cache entry must appear exactly once: $Name (found $($matches.Count))"
    }
    return $matches[0].Groups['Value'].Value.Trim()
}

function ConvertTo-CMakeArgumentPayloadBase64 {
    param([Parameter(Mandatory)] [string[]] $Arguments)

    if ($Arguments.Count -eq 0) {
        throw 'At least one CMake argument is required.'
    }
    foreach ($argument in $Arguments) {
        if ([string]::IsNullOrEmpty($argument)) {
            throw 'CMake arguments must be nonempty strings.'
        }
        if ($argument.IndexOf([char]0) -ge 0) {
            throw 'CMake arguments must not contain NUL.'
        }
    }
    $json = ConvertTo-Json -InputObject $Arguments -Compress
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
    return [Convert]::ToBase64String($bytes)
}

function Invoke-CMake {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Parameter(Mandatory)] [string] $Description,
        [Parameter(Mandatory)] [string] $CMakePath
    )

    $argumentPayload = ConvertTo-CMakeArgumentPayloadBase64 -Arguments $Arguments
    $childArguments = @(
        '-NoProfile',
        '-NonInteractive',
        '-File',
        $script:CMakeInvoker,
        '-ArgumentPayloadBase64',
        $argumentPayload,
        '-CMakePath',
        $CMakePath
    )
    return Invoke-ChildProcess `
        -FileName $script:PowerShellPath `
        -Arguments $childArguments `
        -WorkingDirectory $script:RepoRoot `
        -Description $Description
}

function New-MsbuildIsolationContract {
    param([Parameter(Mandatory)] [string] $BuildRoot)

    $resolvedBuildRoot = [IO.Path]::GetFullPath($BuildRoot)
    $isolationRoot = [IO.Path]::GetFullPath((Join-Path $resolvedBuildRoot 'freebuild-tool-isolation'))
    if (-not (Test-IsSameOrDescendant -Candidate $isolationRoot -Root $resolvedBuildRoot) -or
        $isolationRoot.Contains(';', [StringComparison]::Ordinal)) {
        throw "MSBuild isolation root is unsafe: $isolationRoot"
    }
    if (Test-Path -LiteralPath $isolationRoot) {
        throw "MSBuild isolation root must start absent: $isolationRoot"
    }
    $userRoot = Join-Path $isolationRoot 'msbuild-user'
    $disabledRoot = Join-Path $isolationRoot 'disabled-directory-build'
    [void][IO.Directory]::CreateDirectory($userRoot)
    [void][IO.Directory]::CreateDirectory($disabledRoot)
    Assert-NoReparseAncestors -Path $isolationRoot -Context 'MSBuild isolation root'
    Assert-NoReparseTree -Root $isolationRoot -Context 'MSBuild isolation tree'
    if (@(Get-ChildItem -LiteralPath $userRoot -Force).Count -ne 0 -or
        @(Get-ChildItem -LiteralPath $disabledRoot -Force).Count -ne 0) {
        throw 'Fresh MSBuild isolation directories must be empty.'
    }
    $propsPath = Join-Path $disabledRoot 'Directory.Build.props'
    $targetsPath = Join-Path $disabledRoot 'Directory.Build.targets'
    $globalDefinitions = [string]::Join(';', @(
        'ImportDirectoryBuildProps=false',
        'ImportDirectoryBuildTargets=false',
        "DirectoryBuildPropsPath=$propsPath",
        "DirectoryBuildTargetsPath=$targetsPath",
        "UserRootDir=$userRoot"
    ))
    return [pscustomobject]@{
        Root = $isolationRoot
        UserRoot = $userRoot
        DisabledRoot = $disabledRoot
        PropsPath = $propsPath
        TargetsPath = $targetsPath
        GlobalDefinitions = $globalDefinitions
    }
}

function Get-VisualStudioToolchain {
    $result = Invoke-ChildProcess `
        -FileName $script:VsWherePath `
        -Arguments @(
            '-latest', '-version', '[17.0,18.0)', '-products', '*',
            '-requires', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
            'Microsoft.VisualStudio.Component.VC.CMake.Project',
            '-property', 'installationPath'
        ) `
        -WorkingDirectory $script:RepoRoot `
        -Description 'Visual Studio 2022 discovery' `
        -Quiet
    $installationPath = $result.Stdout.Trim()
    if ([string]::IsNullOrWhiteSpace($installationPath)) {
        throw 'Visual Studio 2022 CMake installation was not found.'
    }
    $installationPath = [IO.Path]::GetFullPath($installationPath)
    $trustedRoots = @(Get-NativeBuildTrustedProgramFilesRoots)
    [void](Assert-NativeBuildTrustedProgramFilesPath `
        -Path $installationPath `
        -Context 'Visual Studio 2022 installation' `
        -TrustedRoots $trustedRoots)
    $vcToolsVersionFile = Join-Path $installationPath 'VC\Auxiliary\Build\Microsoft.VCToolsVersion.default.txt'
    [void](Assert-NativeBuildTrustedProgramFilesPath `
        -Path $vcToolsVersionFile `
        -Context 'Visual Studio default VC tools version file' `
        -TrustedRoots $trustedRoots)
    $vcToolsVersionBytes = [IO.File]::ReadAllBytes($vcToolsVersionFile)
    if ($vcToolsVersionBytes.Length -eq 0 -or $vcToolsVersionBytes.Length -gt 64) {
        throw "Visual Studio default VC tools version file must contain 1..64 bytes; found $($vcToolsVersionBytes.Length)."
    }
    try {
        $vcToolsVersionText = [Text.UTF8Encoding]::new($false, $true).GetString($vcToolsVersionBytes)
    }
    catch {
        throw "Visual Studio default VC tools version file is not strict UTF-8: $($_.Exception.Message)"
    }
    if ($vcToolsVersionText -notmatch '^14\.\d{2}\.\d{5}(?:\r?\n)?$') {
        throw 'Visual Studio default VC tools version file does not contain one exact 14.xx.xxxxx version with an optional newline.'
    }
    $vcToolsVersion = $vcToolsVersionText.TrimEnd("`r", "`n")
    $parsedVcToolsVersion = [Version]$vcToolsVersion

    $bin = Join-Path $installationPath 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin'
    $cmakeCandidate = Join-Path $bin 'cmake.exe'
    $ctestCandidate = Join-Path $bin 'ctest.exe'
    $msbuildCandidate = Join-Path $installationPath 'MSBuild\Current\Bin\amd64\MSBuild.exe'
    $clCandidate = Join-Path $installationPath "VC\Tools\MSVC\$vcToolsVersion\bin\Hostx64\x64\cl.exe"
    foreach ($candidateContract in @(
        @{ Path = $cmakeCandidate; Context = 'Visual Studio CMake' },
        @{ Path = $ctestCandidate; Context = 'Visual Studio CTest' },
        @{ Path = $msbuildCandidate; Context = 'Visual Studio amd64 MSBuild' },
        @{ Path = $clCandidate; Context = 'Visual Studio Hostx64 x64 compiler' }
    )) {
        [void](Assert-NativeBuildTrustedProgramFilesPath `
            -Path $candidateContract.Path `
            -Context $candidateContract.Context `
            -TrustedRoots $trustedRoots)
    }
    $cmakePath = Assert-TrustedSignedExecutable `
        -Path $cmakeCandidate `
        -ExpectedOriginalFilename '' `
        -ExpectedSignerOrganization 'Microsoft Corporation' `
        -Context 'Visual Studio CMake'
    $ctestPath = Assert-TrustedSignedExecutable `
        -Path $ctestCandidate `
        -ExpectedOriginalFilename '' `
        -ExpectedSignerOrganization 'Microsoft Corporation' `
        -Context 'Visual Studio CTest'
    $msbuildPath = Assert-TrustedSignedExecutable `
        -Path $msbuildCandidate `
        -ExpectedOriginalFilename 'MSBuild.exe' `
        -ExpectedSignerOrganization 'Microsoft Corporation' `
        -Context 'Visual Studio amd64 MSBuild'
    $msbuildResponseFile = Assert-TrustedMsbuildResponseFile `
        -Path (Join-Path (Split-Path -Parent $msbuildPath) 'MSBuild.rsp') `
        -TrustedRoots $trustedRoots
    $clPath = Assert-TrustedSignedExecutable `
        -Path $clCandidate `
        -ExpectedOriginalFilename 'CL.EXE' `
        -ExpectedSignerOrganization 'Microsoft Corporation' `
        -Context 'Visual Studio Hostx64 x64 compiler'
    $clVersionInfo = (Get-Item -LiteralPath $clPath -Force).VersionInfo
    if ($clVersionInfo.FileMajorPart -ne 19 -or
        $clVersionInfo.FileMinorPart -ne $parsedVcToolsVersion.Minor) {
        throw "MSVC cl.exe version does not match toolset $vcToolsVersion; found $($clVersionInfo.FileVersion)."
    }
    $clCompilerVersion = [Version]::new(
        $clVersionInfo.FileMajorPart,
        $clVersionInfo.FileMinorPart,
        $clVersionInfo.FileBuildPart,
        $clVersionInfo.FilePrivatePart
    ).ToString(4)
    return [pscustomobject]@{
        InstallationPath = $installationPath
        CMakeBin = [IO.Path]::GetFullPath($bin)
        CMakePath = $cmakePath
        CTestPath = $ctestPath
        MSBuildPath = $msbuildPath
        MSBuildResponseFile = $msbuildResponseFile
        VcToolsVersion = $vcToolsVersion
        ClPath = $clPath
        ClCompilerVersion = $clCompilerVersion
    }
}

function Get-Windows10SdkContract {
    $programFilesContract = Get-NativeBuildRegistryProgramFilesContract
    $trustedRoots = @(Get-NativeBuildTrustedProgramFilesRoots)
    $sdkRoot = Join-Path $programFilesContract.ProgramFilesX86 'Windows Kits\10'
    [void](Assert-NativeBuildTrustedProgramFilesPath `
        -Path $sdkRoot `
        -Context 'Windows 10 SDK root' `
        -TrustedRoots $trustedRoots)
    $includeRoot = Join-Path $sdkRoot 'Include'
    [void](Assert-NativeBuildTrustedProgramFilesPath `
        -Path $includeRoot `
        -Context 'Windows 10 SDK Include root' `
        -TrustedRoots $trustedRoots)
    $versionDirectories = @(Get-ChildItem -LiteralPath $includeRoot -Force -Directory | Where-Object {
        $_.Name -match '^\d+\.\d+\.\d+\.\d+$'
    } | Sort-Object { [Version]$_.Name } -Descending)
    if ($versionDirectories.Count -eq 0) {
        throw "Windows 10 SDK Include root contains no canonical four-part version: $includeRoot"
    }
    $version = $versionDirectories[0].Name
    $paths = [ordered]@{
        WindowsHeader = Join-Path $includeRoot "$version\um\Windows.h"
        SdkDdkVerHeader = Join-Path $includeRoot "$version\shared\sdkddkver.h"
        CoreCrtHeader = Join-Path $includeRoot "$version\ucrt\corecrt.h"
        Kernel32Library = Join-Path $sdkRoot "Lib\$version\um\x64\kernel32.lib"
        UcrtLibrary = Join-Path $sdkRoot "Lib\$version\ucrt\x64\ucrt.lib"
        RcPath = Join-Path $sdkRoot "bin\$version\x64\rc.exe"
        MtPath = Join-Path $sdkRoot "bin\$version\x64\mt.exe"
    }
    foreach ($entry in $paths.GetEnumerator()) {
        [void](Assert-NativeBuildTrustedProgramFilesPath `
            -Path ([string]$entry.Value) `
            -Context "Windows 10 SDK $($entry.Key)" `
            -TrustedRoots $trustedRoots)
    }
    $paths.RcPath = Assert-TrustedSignedExecutable `
        -Path $paths.RcPath `
        -ExpectedOriginalFilename '' `
        -ExpectedSignerOrganization 'Microsoft Corporation' `
        -Context 'Windows 10 SDK x64 rc.exe'
    $paths.MtPath = Assert-TrustedSignedExecutable `
        -Path $paths.MtPath `
        -ExpectedOriginalFilename '' `
        -ExpectedSignerOrganization 'Microsoft Corporation' `
        -Context 'Windows 10 SDK x64 mt.exe'
    return [pscustomobject]@{
        Root = [IO.Path]::GetFullPath($sdkRoot)
        Version = $version
        IncludeRoot = [IO.Path]::GetFullPath((Join-Path $includeRoot $version))
        WindowsHeader = [IO.Path]::GetFullPath($paths.WindowsHeader)
        SdkDdkVerHeader = [IO.Path]::GetFullPath($paths.SdkDdkVerHeader)
        CoreCrtHeader = [IO.Path]::GetFullPath($paths.CoreCrtHeader)
        Kernel32Library = [IO.Path]::GetFullPath($paths.Kernel32Library)
        UcrtLibrary = [IO.Path]::GetFullPath($paths.UcrtLibrary)
        RcPath = [IO.Path]::GetFullPath($paths.RcPath)
        MtPath = [IO.Path]::GetFullPath($paths.MtPath)
    }
}

function Get-UniqueCMakeCompilerMetadataMatch {
    param(
        [Parameter(Mandatory)] [string] $MetadataText,
        [Parameter(Mandatory)] [string] $VariableName,
        [Parameter(Mandatory)] [string] $ReviewedValuePattern,
        [Parameter(Mandatory)] [string] $Context
    )

    $escapedName = [regex]::Escape($VariableName)
    $keyMatches = [regex]::Matches(
        $MetadataText,
        "(?m)^\s*set\(\s*$escapedName(?=\s|\))"
    )
    $valueMatches = [regex]::Matches($MetadataText, $ReviewedValuePattern)
    if ($keyMatches.Count -ne 1 -or $valueMatches.Count -ne 1) {
        throw "$Context $VariableName must appear exactly once with the reviewed value; key occurrences=$($keyMatches.Count), reviewed occurrences=$($valueMatches.Count)."
    }
    return $valueMatches[0]
}

function Assert-CMakeCacheContract {
    param(
        [Parameter(Mandatory)] [string] $BuildRoot,
        [Parameter(Mandatory)] [string] $VerifiedSafetyHookPath,
        [Parameter(Mandatory)] [string] $VerifiedZydisPath,
        [Parameter(Mandatory)] [string] $VerifiedZycorePath,
        [Parameter(Mandatory)] [string] $ExpectedGeneratorInstance,
        [Parameter(Mandatory)] [string] $ExpectedGeneratorPlatform,
        [Parameter(Mandatory)] [string] $ExpectedGeneratorToolset,
        [Parameter(Mandatory)] [string] $ExpectedCompilerPath,
        [Parameter(Mandatory)] [string] $ExpectedCompilerVersion,
        [Parameter(Mandatory)] $MsbuildIsolation
    )

    $cachePath = Join-Path $BuildRoot 'CMakeCache.txt'
    if (-not (Test-Path -LiteralPath $cachePath -PathType Leaf)) {
        throw "CMake cache is missing after configure: $cachePath"
    }
    $cache = [IO.File]::ReadAllText($cachePath)
    Assert-CMakeCacheInjectionContract -CacheText $cache -MsbuildIsolation $MsbuildIsolation
    $cmakeHomeDirectory = [IO.Path]::GetFullPath((Get-CMakeCacheValue -CacheText $cache -Name 'CMAKE_HOME_DIRECTORY'))
    if (-not $cmakeHomeDirectory.Equals($script:RepoRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake source drift: expected $($script:RepoRoot), found $cmakeHomeDirectory."
    }
    $generator = Get-CMakeCacheValue -CacheText $cache -Name 'CMAKE_GENERATOR'
    if ($generator -cne 'Visual Studio 17 2022') {
        throw "CMake generator drift: $generator"
    }
    $platform = Get-CMakeCacheValue -CacheText $cache -Name 'CMAKE_GENERATOR_PLATFORM'
    if ($platform -cne $ExpectedGeneratorPlatform) {
        throw "CMake generator platform drift: expected $ExpectedGeneratorPlatform, found $platform."
    }
    $configurations = Get-CMakeCacheValue -CacheText $cache -Name 'CMAKE_CONFIGURATION_TYPES'
    if ($configurations -cne 'Release') {
        throw "CMake configuration set drift: $configurations"
    }
    $generatorInstance = [IO.Path]::GetFullPath((Get-CMakeCacheValue -CacheText $cache -Name 'CMAKE_GENERATOR_INSTANCE'))
    if (-not $generatorInstance.Equals($ExpectedGeneratorInstance, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake generator instance drift: expected $ExpectedGeneratorInstance, found $generatorInstance."
    }
    $generatorToolset = Get-CMakeCacheValue -CacheText $cache -Name 'CMAKE_GENERATOR_TOOLSET'
    if ($generatorToolset -cne $ExpectedGeneratorToolset) {
        throw "CMake generator toolset drift: expected $ExpectedGeneratorToolset, found $generatorToolset."
    }
    $compilerMetadataFiles = @(Get-ChildItem -LiteralPath (Join-Path $BuildRoot 'CMakeFiles') -Recurse -Force -File -Filter 'CMakeCXXCompiler.cmake')
    if ($compilerMetadataFiles.Count -ne 1) {
        throw "Expected one CMakeCXXCompiler.cmake; found $($compilerMetadataFiles.Count)."
    }
    $compilerMetadata = [IO.File]::ReadAllText($compilerMetadataFiles[0].FullName)
    $compilerPathMatch = Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $compilerMetadata `
        -VariableName 'CMAKE_CXX_COMPILER' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_CXX_COMPILER\s+(?:"(?<Quoted>[^"]+)"|(?<Bare>[^\s\)]+))\s*\)\s*$' `
        -Context 'CMake CXX compiler metadata'
    [void](Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $compilerMetadata `
        -VariableName 'CMAKE_CXX_COMPILER_ID' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_CXX_COMPILER_ID\s+"?MSVC"?\s*\)\s*$' `
        -Context 'CMake CXX compiler metadata')
    $compilerVersionMatch = Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $compilerMetadata `
        -VariableName 'CMAKE_CXX_COMPILER_VERSION' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_CXX_COMPILER_VERSION\s+"?(?<Version>\d+(?:\.\d+)+)"?\s*\)\s*$' `
        -Context 'CMake CXX compiler metadata'
    [void](Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $compilerMetadata `
        -VariableName 'CMAKE_CXX_COMPILER_ARCHITECTURE_ID' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_CXX_COMPILER_ARCHITECTURE_ID\s+"?x64"?\s*\)\s*$' `
        -Context 'CMake CXX compiler metadata')
    $metadataCompilerText = if ($compilerPathMatch.Groups['Quoted'].Success) {
        $compilerPathMatch.Groups['Quoted'].Value
    }
    else {
        $compilerPathMatch.Groups['Bare'].Value
    }
    $metadataCompiler = [IO.Path]::GetFullPath($metadataCompilerText)
    $expectedCompiler = [IO.Path]::GetFullPath($ExpectedCompilerPath)
    if (-not (Test-Path -LiteralPath $metadataCompiler -PathType Leaf) -or
        -not $metadataCompiler.Equals($expectedCompiler, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake compiler metadata path drift: expected $expectedCompiler, found $metadataCompiler."
    }
    $compilerVersion = $compilerVersionMatch.Groups['Version'].Value
    try {
        $parsedCompilerVersion = [Version]$compilerVersion
    }
    catch {
        throw "CMake compiler metadata contains an invalid MSVC version '$compilerVersion': $($_.Exception.Message)"
    }
    if ($parsedCompilerVersion -lt [Version]'19.43') {
        throw "MSVC compiler version must be at least 19.43; found $compilerVersion."
    }
    if ($compilerVersion -cne $ExpectedCompilerVersion) {
        throw "CMake compiler metadata version drift: expected $ExpectedCompilerVersion, found $compilerVersion."
    }
    $cCompilerMetadataFiles = @(Get-ChildItem -LiteralPath (Join-Path $BuildRoot 'CMakeFiles') -Recurse -Force -File -Filter 'CMakeCCompiler.cmake')
    if ($cCompilerMetadataFiles.Count -ne 1) {
        throw "Expected one CMakeCCompiler.cmake; found $($cCompilerMetadataFiles.Count)."
    }
    $cCompilerMetadata = [IO.File]::ReadAllText($cCompilerMetadataFiles[0].FullName)
    $cCompilerPathMatch = Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $cCompilerMetadata `
        -VariableName 'CMAKE_C_COMPILER' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_C_COMPILER\s+(?:"(?<Quoted>[^"]+)"|(?<Bare>[^\s\)]+))\s*\)\s*$' `
        -Context 'CMake C compiler metadata'
    [void](Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $cCompilerMetadata `
        -VariableName 'CMAKE_C_COMPILER_ID' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_C_COMPILER_ID\s+"?MSVC"?\s*\)\s*$' `
        -Context 'CMake C compiler metadata')
    $cCompilerVersionMatch = Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $cCompilerMetadata `
        -VariableName 'CMAKE_C_COMPILER_VERSION' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_C_COMPILER_VERSION\s+"?(?<Version>\d+(?:\.\d+)+)"?\s*\)\s*$' `
        -Context 'CMake C compiler metadata'
    [void](Get-UniqueCMakeCompilerMetadataMatch `
        -MetadataText $cCompilerMetadata `
        -VariableName 'CMAKE_C_COMPILER_ARCHITECTURE_ID' `
        -ReviewedValuePattern '(?m)^\s*set\(\s*CMAKE_C_COMPILER_ARCHITECTURE_ID\s+"?x64"?\s*\)\s*$' `
        -Context 'CMake C compiler metadata')
    $cCompilerText = if ($cCompilerPathMatch.Groups['Quoted'].Success) {
        $cCompilerPathMatch.Groups['Quoted'].Value
    }
    else {
        $cCompilerPathMatch.Groups['Bare'].Value
    }
    $cCompilerPath = [IO.Path]::GetFullPath($cCompilerText)
    if (-not (Test-Path -LiteralPath $cCompilerPath -PathType Leaf) -or
        -not $cCompilerPath.Equals($expectedCompiler, [StringComparison]::OrdinalIgnoreCase)) {
        throw "C compiler metadata path drift: expected $expectedCompiler, found $cCompilerPath."
    }
    $cCompilerVersion = $cCompilerVersionMatch.Groups['Version'].Value
    if ($cCompilerVersion -cne $ExpectedCompilerVersion) {
        throw "C compiler metadata version drift: expected $ExpectedCompilerVersion, found $cCompilerVersion."
    }
    $resolvedSafetyHookSource = [IO.Path]::GetFullPath((
        Get-CMakeCacheValue -CacheText $cache -Name 'FREEBUILD_VERIFIED_SAFETYHOOK_SOURCE'
    ))
    if (-not $resolvedSafetyHookSource.Equals($VerifiedSafetyHookPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake verified SafetyHook source drift: expected $VerifiedSafetyHookPath, found $resolvedSafetyHookSource."
    }
    $sourceOverride = [IO.Path]::GetFullPath((Get-CMakeCacheValue -CacheText $cache -Name 'FETCHCONTENT_SOURCE_DIR_ZYDIS'))
    if (-not $sourceOverride.Equals($VerifiedZydisPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake Zydis source override drift: expected $VerifiedZydisPath, found $sourceOverride."
    }
    $disconnected = Get-CMakeCacheValue -CacheText $cache -Name 'FETCHCONTENT_FULLY_DISCONNECTED'
    if ($disconnected -cne 'ON') {
        throw "CMake FetchContent must be fully disconnected; found $disconnected."
    }
    $resolvedZydisSource = [IO.Path]::GetFullPath((Get-CMakeCacheValue -CacheText $cache -Name 'Zydis_SOURCE_DIR'))
    if (-not $resolvedZydisSource.Equals($VerifiedZydisPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake resolved Zydis source drift: expected $VerifiedZydisPath, found $resolvedZydisSource."
    }
    $resolvedZycoreSource = [IO.Path]::GetFullPath((Get-CMakeCacheValue -CacheText $cache -Name 'Zycore_SOURCE_DIR'))
    if (-not $resolvedZycoreSource.Equals($VerifiedZycorePath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake resolved Zycore source drift: expected $VerifiedZycorePath, found $resolvedZycoreSource."
    }
    $zycoreOverride = [IO.Path]::GetFullPath((Get-CMakeCacheValue -CacheText $cache -Name 'ZYAN_ZYCORE_PATH'))
    if (-not $zycoreOverride.Equals($VerifiedZycorePath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMake Zycore source override drift: expected $VerifiedZycorePath, found $zycoreOverride."
    }
    foreach ($option in @(
        'BUILD_SHARED_LIBS',
        'SAFETYHOOK_BUILD_DOCS',
        'SAFETYHOOK_BUILD_TEST',
        'SAFETYHOOK_BUILD_EXAMPLES',
        'SAFETYHOOK_AMALGAMATE',
        'SAFETYHOOK_USE_CXXMODULES'
    )) {
        if ((Get-CMakeCacheValue -CacheText $cache -Name $option) -cne 'OFF') {
            throw "CMake cache option $option must be OFF."
        }
    }
    if ((Get-CMakeCacheValue -CacheText $cache -Name 'SAFETYHOOK_FETCH_ZYDIS') -cne 'ON') {
        throw 'CMake cache option SAFETYHOOK_FETCH_ZYDIS must be ON with a verified source override.'
    }
    Write-Output 'CMAKE_CACHE_SOURCE_GENERATOR_PLATFORM=PASS'
    Write-Output "CMAKE_GENERATOR_INSTANCE=$generatorInstance"
    Write-Output "CMAKE_GENERATOR_TOOLSET=$generatorToolset"
    Write-Output "CMAKE_CXX_COMPILER_METADATA=$metadataCompiler"
    Write-Output "CMAKE_CXX_COMPILER_VERSION=$compilerVersion"
    Write-Output "CMAKE_C_COMPILER_METADATA=$cCompilerPath"
    Write-Output "CMAKE_C_COMPILER_VERSION=$cCompilerVersion"
    Write-Output "CMAKE_VERIFIED_SAFETYHOOK_SOURCE=$resolvedSafetyHookSource"
    Write-Output "CMAKE_VERIFIED_ZYDIS_SOURCE=$resolvedZydisSource"
    Write-Output "CMAKE_VERIFIED_ZYCORE_SOURCE=$resolvedZycoreSource"
}

function Assert-CMakeConfigureLogContract {
    param(
        [Parameter(Mandatory)] [string] $BuildRoot,
        [Parameter(Mandatory)] [string] $ExpectedMSBuildPath
    )

    $logPath = Join-Path $BuildRoot 'CMakeFiles\CMakeConfigureLog.yaml'
    if (-not (Test-Path -LiteralPath $logPath -PathType Leaf)) {
        throw "CMake configure log is missing: $logPath"
    }
    $logText = [IO.File]::ReadAllText($logPath)
    $markers = [regex]::Matches($logText, '(?m)^\s*Run Build Command\(s\):')
    $commands = [regex]::Matches(
        $logText,
        '(?m)^\s*Run Build Command\(s\):\s+"(?<Path>[A-Za-z]:[/\\][^"]+)"(?:\s|$)'
    )
    if ($markers.Count -ne 2 -or $commands.Count -ne 2) {
        throw "CMake configure log must contain exactly two parseable Run Build Command(s) records; markers=$($markers.Count) paths=$($commands.Count)."
    }
    $expected = [IO.Path]::GetFullPath($ExpectedMSBuildPath)
    foreach ($command in $commands) {
        $actual = [IO.Path]::GetFullPath($command.Groups['Path'].Value)
        if (-not $actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
            throw "CMake configure log MSBuild path drift: expected $expected, found $actual."
        }
    }
    Write-Output 'CMAKE_CONFIGURE_MSBUILD_PATHS=2/2'
}

function Assert-CMakeCacheInjectionContract {
    param(
        [Parameter(Mandatory)] [string] $CacheText,
        [Parameter(Mandatory)] $MsbuildIsolation
    )

    $expectedFlags = [ordered]@{
        CMAKE_C_FLAGS = '/DWIN32 /D_WINDOWS'
        CMAKE_C_FLAGS_DEBUG = '/Zi /Ob0 /Od /RTC1'
        CMAKE_C_FLAGS_MINSIZEREL = '/O1 /Ob1 /DNDEBUG'
        CMAKE_C_FLAGS_RELEASE = '/O2 /Ob2 /DNDEBUG'
        CMAKE_C_FLAGS_RELWITHDEBINFO = '/Zi /O2 /Ob1 /DNDEBUG'
        CMAKE_CXX_FLAGS = '/DWIN32 /D_WINDOWS /EHsc'
        CMAKE_CXX_FLAGS_DEBUG = '/Zi /Ob0 /Od /RTC1'
        CMAKE_CXX_FLAGS_MINSIZEREL = '/O1 /Ob1 /DNDEBUG'
        CMAKE_CXX_FLAGS_RELEASE = '/O2 /Ob2 /DNDEBUG'
        CMAKE_CXX_FLAGS_RELWITHDEBINFO = '/Zi /O2 /Ob1 /DNDEBUG'
        CMAKE_EXE_LINKER_FLAGS = '/machine:x64'
        CMAKE_EXE_LINKER_FLAGS_DEBUG = '/debug /INCREMENTAL'
        CMAKE_EXE_LINKER_FLAGS_MINSIZEREL = '/INCREMENTAL:NO'
        CMAKE_EXE_LINKER_FLAGS_RELEASE = '/INCREMENTAL:NO'
        CMAKE_EXE_LINKER_FLAGS_RELWITHDEBINFO = '/debug /INCREMENTAL'
        CMAKE_SHARED_LINKER_FLAGS = '/machine:x64'
        CMAKE_SHARED_LINKER_FLAGS_DEBUG = '/debug /INCREMENTAL'
        CMAKE_SHARED_LINKER_FLAGS_MINSIZEREL = '/INCREMENTAL:NO'
        CMAKE_SHARED_LINKER_FLAGS_RELEASE = '/INCREMENTAL:NO'
        CMAKE_SHARED_LINKER_FLAGS_RELWITHDEBINFO = '/debug /INCREMENTAL'
        CMAKE_MODULE_LINKER_FLAGS = '/machine:x64'
        CMAKE_MODULE_LINKER_FLAGS_DEBUG = '/debug /INCREMENTAL'
        CMAKE_MODULE_LINKER_FLAGS_MINSIZEREL = '/INCREMENTAL:NO'
        CMAKE_MODULE_LINKER_FLAGS_RELEASE = '/INCREMENTAL:NO'
        CMAKE_MODULE_LINKER_FLAGS_RELWITHDEBINFO = '/debug /INCREMENTAL'
    }
    $cacheRecords = [Collections.Generic.Dictionary[string,Collections.Generic.List[string]]]::new(
        [StringComparer]::Ordinal
    )
    foreach ($match in [regex]::Matches($CacheText, '(?m)^(?<Name>[A-Za-z_][A-Za-z0-9_\-]*):[^=\r\n]*=(?<Value>[^\r\n]*)\r?$')) {
        $name = $match.Groups['Name'].Value
        if (-not $cacheRecords.ContainsKey($name)) {
            $cacheRecords[$name] = [Collections.Generic.List[string]]::new()
        }
        $cacheRecords[$name].Add($match.Groups['Value'].Value.Trim())
    }
    foreach ($entry in $expectedFlags.GetEnumerator()) {
        if (-not $cacheRecords.ContainsKey([string]$entry.Key) -or
            $cacheRecords[[string]$entry.Key].Count -ne 1 -or
            $cacheRecords[[string]$entry.Key][0] -cne [string]$entry.Value) {
            $found = if ($cacheRecords.ContainsKey([string]$entry.Key)) {
                $cacheRecords[[string]$entry.Key] -join ' | '
            }
            else {
                '<missing>'
            }
            throw "CMake cache flag $($entry.Key) drift: expected '$($entry.Value)', found '$found'."
        }
    }
    $expectedGlobals = [string]$MsbuildIsolation.GlobalDefinitions
    if (-not $cacheRecords.ContainsKey('CMAKE_VS_GLOBALS') -or
        $cacheRecords['CMAKE_VS_GLOBALS'].Count -ne 1 -or
        $cacheRecords['CMAKE_VS_GLOBALS'][0] -cne $expectedGlobals) {
        throw 'CMake cache does not retain the exact reviewed CMAKE_VS_GLOBALS isolation contract.'
    }
    foreach ($entry in $cacheRecords.GetEnumerator()) {
        $name = [string]$entry.Key
        $isForbidden = $name -in @(
            'CMAKE_TOOLCHAIN_FILE', 'CMAKE_PROJECT_INCLUDE',
            'CMAKE_PROJECT_INCLUDE_BEFORE', 'CMAKE_PROJECT_TOP_LEVEL_INCLUDES',
            'CMAKE_PREFIX_PATH', 'CMAKE_PROGRAM_PATH', 'CMAKE_INCLUDE_PATH',
            'CMAKE_LIBRARY_PATH', 'CMAKE_FIND_ROOT_PATH',
            'CMAKE_MAKE_PROGRAM'
        ) -or $name -match '^CMAKE_(?:C|CXX|RC|ASM)_(?:COMPILER|LINKER)_LAUNCHER$'
        if ($isForbidden -and @($entry.Value | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -ne 0) {
            throw "CMake cache contains forbidden injected setting $name=$($entry.Value -join ' | ')"
        }
    }
}

function Assert-CTestContract {
    param(
        [Parameter(Mandatory)] [string] $CTestPath,
        [Parameter(Mandatory)] [string] $BuildRoot
    )

    $listResult = Invoke-ChildProcess `
        -FileName $CTestPath `
        -Arguments @('--test-dir', $BuildRoot, '-C', 'Release', '-N') `
        -WorkingDirectory $script:RepoRoot `
        -Description 'CTest test-list inspection'
    $names = @([regex]::Matches($listResult.Stdout, '(?m)^\s*Test\s+#\d+:\s+(?<Name>\S+)\s*$') | ForEach-Object {
        $_.Groups['Name'].Value
    } | Sort-Object -CaseSensitive)
    $expected = @($ExpectedCTestNames | Sort-Object -CaseSensitive)
    if ($names.Count -ne 3 -or [string]::Join('|', $names) -cne [string]::Join('|', $expected)) {
        throw "CTest must expose exactly the three reviewed tests. Found=[$($names -join ', ')]."
    }

    $testResult = Invoke-ChildProcess `
        -FileName $CTestPath `
        -Arguments @('--test-dir', $BuildRoot, '-C', 'Release', '--output-on-failure') `
        -WorkingDirectory $script:RepoRoot `
        -Description 'CTest Release suite'
    if ($testResult.Stdout -notmatch '100% tests passed, 0 tests failed out of 3') {
        throw "CTest success summary is missing: $($testResult.Stdout)"
    }
    Write-Output 'CTEST_RELEASE=3/3'
}

function Get-TlogCommandLines {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Context
    )

    $text = [IO.File]::ReadAllText($Path)
    $commands = [Collections.Generic.List[string]]::new()
    $currentKey = ''
    $currentParts = [Collections.Generic.List[string]]::new()
    foreach ($rawLine in $text -split '\r?\n') {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) {
            continue
        }
        if ($line.StartsWith('^', [StringComparison]::Ordinal)) {
            if (-not [string]::IsNullOrEmpty($currentKey)) {
                if ($currentParts.Count -eq 0) {
                    throw "$Context record $currentKey contains no command text: $Path"
                }
                $commands.Add([string]::Join(' ', $currentParts))
            }
            $currentKey = $line
            $currentParts.Clear()
            continue
        }
        if ([string]::IsNullOrEmpty($currentKey)) {
            throw "$Context contains command text before its first keyed record: $Path"
        }
        $currentParts.Add($line)
    }
    if ([string]::IsNullOrEmpty($currentKey)) {
        throw "$Context contains no keyed command records: $Path"
    }
    if ($currentParts.Count -eq 0) {
        throw "$Context record $currentKey contains no command text: $Path"
    }
    $commands.Add([string]::Join(' ', $currentParts))
    return $commands.ToArray()
}

function Get-MsvcProjectMetadata {
    param(
        [Parameter(Mandatory)] [xml] $Project,
        [Parameter(Mandatory)] [string] $TargetName,
        [Parameter(Mandatory)] [string] $ExpectedWindowsSdkVersion
    )

    $releaseConfigurationGroups = @($Project.SelectNodes("//*[local-name()='PropertyGroup']") | Where-Object {
        $_.GetAttribute('Label') -ceq 'Configuration' -and
            $_.GetAttribute('Condition') -match '^\s*''\$\(Configuration\)\|\$\(Platform\)''\s*==\s*''Release\|x64''\s*$'
    })
    if ($releaseConfigurationGroups.Count -ne 1) {
        throw "$TargetName must have exactly one Release|x64 Configuration PropertyGroup; found $($releaseConfigurationGroups.Count)."
    }
    $platformToolsetNodes = @($releaseConfigurationGroups[0].SelectNodes("./*[local-name()='PlatformToolset']"))
    if ($platformToolsetNodes.Count -ne 1 -or $platformToolsetNodes[0].InnerText.Trim() -cne 'v143') {
        $actualToolset = if ($platformToolsetNodes.Count -eq 1) {
            $platformToolsetNodes[0].InnerText.Trim()
        }
        else {
            "node-count=$($platformToolsetNodes.Count)"
        }
        throw "$TargetName Release|x64 PlatformToolset must be v143; found $actualToolset."
    }

    $sdkNodes = @($Project.SelectNodes("//*[local-name()='WindowsTargetPlatformVersion']"))
    if ($sdkNodes.Count -ne 1) {
        throw "$TargetName must declare exactly one WindowsTargetPlatformVersion; found $($sdkNodes.Count)."
    }
    $projectSdkVersion = $sdkNodes[0].InnerText.Trim()
    if ($projectSdkVersion -notmatch '^\d+\.\d+\.\d+\.\d+$' -or
        $projectSdkVersion -cne $ExpectedWindowsSdkVersion) {
        throw "$TargetName WindowsTargetPlatformVersion drift: expected $ExpectedWindowsSdkVersion, found $projectSdkVersion."
    }
    $preferredArchitectureNodes = @($Project.SelectNodes("//*[local-name()='PreferredToolArchitecture']"))
    if ($preferredArchitectureNodes.Count -ne 1 -or
        $preferredArchitectureNodes[0].InnerText.Trim() -cne 'x64') {
        $actualArchitecture = if ($preferredArchitectureNodes.Count -eq 1) {
            $preferredArchitectureNodes[0].InnerText.Trim()
        }
        else {
            "node-count=$($preferredArchitectureNodes.Count)"
        }
        throw "$TargetName PreferredToolArchitecture must be x64; found $actualArchitecture."
    }
    return [pscustomobject]@{
        WindowsSdkVersion = $projectSdkVersion
    }
}

function Assert-MsvcEvaluatedToolchainProperties {
    param(
        [Parameter(Mandatory)] [string] $JsonText,
        [Parameter(Mandatory)] [string] $TargetName,
        [Parameter(Mandatory)] [string] $ExpectedCompilerDirectory,
        [Parameter(Mandatory)] [string] $ExpectedVcToolsVersion,
        [Parameter(Mandatory)] [string] $ExpectedVcToolsInstallDirectory,
        [Parameter(Mandatory)] [string] $ExpectedWindowsSdkRoot,
        [Parameter(Mandatory)] [string] $ExpectedWindowsSdkVersion,
        [Parameter(Mandatory)] [string] $ExpectedMSBuildDirectory
    )

    if ([string]::IsNullOrWhiteSpace($JsonText) -or $JsonText.Length -gt 1048576) {
        throw "$TargetName evaluated MSBuild property JSON must contain 1..1048576 characters."
    }
    try {
        $document = $JsonText | ConvertFrom-Json -NoEnumerate
    }
    catch {
        throw "$TargetName evaluated MSBuild property output is not JSON: $($_.Exception.Message)"
    }
    $topLevelProperties = @($document.PSObject.Properties)
    if ($topLevelProperties.Count -ne 1 -or
        $topLevelProperties[0].Name -cne 'Properties' -or
        $null -eq $document.Properties) {
        throw "$TargetName evaluated MSBuild property output must contain only the Properties object."
    }
    $expectedNames = @(
        'ExecutablePath',
        'PreferredToolArchitecture',
        'VCToolArchitecture',
        'VCToolsVersion',
        'VCToolsInstallDir',
        'Platform',
        'Configuration',
        'PlatformToolset',
        'WindowsTargetPlatformVersion',
        'WindowsSdkDir',
        'CLToolPath',
        'CLToolExe',
        'LinkToolPath',
        'LinkToolExe',
        'MSBuildToolsPath',
        'MSBuildBinPath'
    )
    $actualPropertyNodes = @($document.Properties.PSObject.Properties)
    $expectedNameSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($expectedName in $expectedNames) {
        [void]$expectedNameSet.Add($expectedName)
    }
    if ($actualPropertyNodes.Count -ne $expectedNames.Count) {
        throw "$TargetName evaluated MSBuild property schema drift: expected $($expectedNames.Count), found $($actualPropertyNodes.Count)."
    }
    foreach ($propertyNode in $actualPropertyNodes) {
        if (-not $expectedNameSet.Remove($propertyNode.Name) -or $propertyNode.Value -isnot [string]) {
            throw "$TargetName evaluated MSBuild property schema contains an unexpected, duplicate, or non-string value: $($propertyNode.Name)."
        }
    }
    if ($expectedNameSet.Count -ne 0) {
        throw "$TargetName evaluated MSBuild property schema is missing: $([string]::Join(', ', $expectedNameSet))."
    }

    $properties = $document.Properties
    foreach ($scalarContract in @(
        @('PreferredToolArchitecture', 'x64'),
        @('VCToolArchitecture', 'Native64Bit'),
        @('VCToolsVersion', $ExpectedVcToolsVersion),
        @('Platform', 'x64'),
        @('Configuration', 'Release'),
        @('PlatformToolset', 'v143'),
        @('WindowsTargetPlatformVersion', $ExpectedWindowsSdkVersion),
        @('CLToolPath', ''),
        @('CLToolExe', ''),
        @('LinkToolPath', ''),
        @('LinkToolExe', '')
    )) {
        $actualValue = [string]$properties.($scalarContract[0])
        if ($actualValue -cne [string]$scalarContract[1]) {
            throw "$TargetName evaluated MSBuild property $($scalarContract[0]) drift: expected '$($scalarContract[1])', found '$actualValue'."
        }
    }

    $executableEntries = @(([string]$properties.ExecutablePath).Split(
        [char[]]@(';'),
        [StringSplitOptions]::None
    ))
    if ($executableEntries.Count -eq 0 -or [string]::IsNullOrWhiteSpace($executableEntries[0])) {
        throw "$TargetName evaluated MSBuild ExecutablePath has no first tool directory."
    }
    $actualCompilerDirectory = [IO.Path]::GetFullPath($executableEntries[0]).TrimEnd('\', '/')
    $expectedCompiler = [IO.Path]::GetFullPath($ExpectedCompilerDirectory).TrimEnd('\', '/')
    if (-not $actualCompilerDirectory.Equals($expectedCompiler, [StringComparison]::OrdinalIgnoreCase)) {
        throw "$TargetName evaluated MSBuild compiler search order drift: expected first $expectedCompiler, found $actualCompilerDirectory."
    }

    foreach ($pathContract in @(
        @('VCToolsInstallDir', $ExpectedVcToolsInstallDirectory),
        @('WindowsSdkDir', $ExpectedWindowsSdkRoot),
        @('MSBuildToolsPath', $ExpectedMSBuildDirectory),
        @('MSBuildBinPath', $ExpectedMSBuildDirectory)
    )) {
        $actualPath = [IO.Path]::GetFullPath([string]$properties.($pathContract[0])).TrimEnd('\', '/')
        $expectedPath = [IO.Path]::GetFullPath([string]$pathContract[1]).TrimEnd('\', '/')
        if (-not $actualPath.Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase)) {
            throw "$TargetName evaluated MSBuild property $($pathContract[0]) path drift: expected $expectedPath, found $actualPath."
        }
    }
}

function Assert-AllMsvcEvaluatedToolchainContracts {
    param(
        [Parameter(Mandatory)] [string] $BuildRoot,
        [Parameter(Mandatory)] $Toolchain,
        [Parameter(Mandatory)] $WindowsSdk,
        [Parameter(Mandatory)] $MsbuildIsolation
    )

    $propertyNames = @(
        'ExecutablePath',
        'PreferredToolArchitecture',
        'VCToolArchitecture',
        'VCToolsVersion',
        'VCToolsInstallDir',
        'Platform',
        'Configuration',
        'PlatformToolset',
        'WindowsTargetPlatformVersion',
        'WindowsSdkDir',
        'CLToolPath',
        'CLToolExe',
        'LinkToolPath',
        'LinkToolExe',
        'MSBuildToolsPath',
        'MSBuildBinPath'
    )
    $expectedVcToolsRoot = Join-Path $Toolchain.InstallationPath "VC\Tools\MSVC\$($Toolchain.VcToolsVersion)"
    $expectedCompilerDirectory = Split-Path -Parent $Toolchain.ClPath
    $expectedMSBuildDirectory = Split-Path -Parent $Toolchain.MSBuildPath
    foreach ($targetName in $ExpectedRuntimeProjects) {
        $projectPath = [IO.Path]::GetFullPath((Join-Path $BuildRoot ([string]$ExpectedRuntimeProjectPaths[$targetName])))
        $result = Invoke-ChildProcess `
            -FileName $Toolchain.MSBuildPath `
            -Arguments @(
                $projectPath,
                '-nologo',
                '-noAutoResponse',
                '-nodeReuse:false',
                '-p:Configuration=Release',
                '-p:Platform=x64',
                "-p:ImportDirectoryBuildProps=false",
                "-p:ImportDirectoryBuildTargets=false",
                "-p:DirectoryBuildPropsPath=$($MsbuildIsolation.PropsPath)",
                "-p:DirectoryBuildTargetsPath=$($MsbuildIsolation.TargetsPath)",
                "-p:UserRootDir=$($MsbuildIsolation.UserRoot)",
                ('-getProperty:' + [string]::Join(',', $propertyNames))
            ) `
            -WorkingDirectory $BuildRoot `
            -Description "$targetName evaluated MSBuild toolchain audit" `
            -TrustedRuntimeRoot $MsbuildIsolation.Root `
            -Quiet
        if (-not [string]::IsNullOrWhiteSpace($result.Stderr)) {
            throw "$targetName evaluated MSBuild toolchain audit wrote unexpected stderr: $($result.Stderr)"
        }
        Assert-MsvcEvaluatedToolchainProperties `
            -JsonText $result.Stdout `
            -TargetName $targetName `
            -ExpectedCompilerDirectory $expectedCompilerDirectory `
            -ExpectedVcToolsVersion $Toolchain.VcToolsVersion `
            -ExpectedVcToolsInstallDirectory $expectedVcToolsRoot `
            -ExpectedWindowsSdkRoot $WindowsSdk.Root `
            -ExpectedWindowsSdkVersion $WindowsSdk.Version `
            -ExpectedMSBuildDirectory $expectedMSBuildDirectory
    }
    Write-Output 'MSVC_EVALUATED_TOOLCHAIN_CONTRACTS_BEFORE_BUILD=7/7'
}

function Assert-MsvcIsolationContract {
    param(
        [Parameter(Mandatory)] [xml] $Project,
        [Parameter(Mandatory)] [string] $TargetName,
        [Parameter(Mandatory)] $Isolation
    )

    $expectedValues = [ordered]@{
        ImportDirectoryBuildProps = 'false'
        ImportDirectoryBuildTargets = 'false'
        DirectoryBuildPropsPath = [IO.Path]::GetFullPath($Isolation.PropsPath)
        DirectoryBuildTargetsPath = [IO.Path]::GetFullPath($Isolation.TargetsPath)
        UserRootDir = [IO.Path]::GetFullPath($Isolation.UserRoot)
    }
    foreach ($entry in $expectedValues.GetEnumerator()) {
        $nodes = @($Project.SelectNodes("//*[local-name()='$($entry.Key)']"))
        if ($nodes.Count -ne 1) {
            throw "$TargetName must declare exactly one $($entry.Key) isolation property; found $($nodes.Count)."
        }
        $actual = $nodes[0].InnerText.Trim()
        if ($entry.Key -in @('DirectoryBuildPropsPath', 'DirectoryBuildTargetsPath', 'UserRootDir')) {
            try {
                $actual = [IO.Path]::GetFullPath($actual)
            }
            catch {
                throw "$TargetName declares an invalid $($entry.Key) path: $actual"
            }
            if (-not $actual.Equals([string]$entry.Value, [StringComparison]::OrdinalIgnoreCase)) {
                throw "$TargetName $($entry.Key) drift: expected $($entry.Value), found $actual."
            }
        }
        elseif ($actual -cne [string]$entry.Value) {
            throw "$TargetName $($entry.Key) drift: expected $($entry.Value), found $actual."
        }
    }
    $directoryBuildImports = @($Project.SelectNodes("//*[local-name()='Import'][@Project]") | Where-Object {
        $_.GetAttribute('Project') -match '(?i)(?:^|[\\/])Directory\.Build\.(?:props|targets)$'
    })
    if ($directoryBuildImports.Count -ne 0) {
        throw "$TargetName contains a forbidden Directory.Build import."
    }
}

function Assert-AllMsvcIsolationContracts {
    param(
        [Parameter(Mandatory)] [string] $BuildRoot,
        [Parameter(Mandatory)] $Isolation
    )

    foreach ($targetName in $ExpectedRuntimeProjects) {
        $projectPath = [IO.Path]::GetFullPath((Join-Path $BuildRoot ([string]$ExpectedRuntimeProjectPaths[$targetName])))
        if (-not (Test-IsSameOrDescendant -Candidate $projectPath -Root $BuildRoot) -or
            -not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
            throw "$targetName generated project is missing before build: $projectPath"
        }
        $projectItem = Get-Item -LiteralPath $projectPath -Force
        if (($projectItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$targetName generated project is a reparse point before build: $projectPath"
        }
        [xml]$project = [IO.File]::ReadAllText($projectPath)
        Assert-MsvcIsolationContract -Project $project -TargetName $targetName -Isolation $Isolation
    }
    Write-Output 'MSVC_ISOLATION_GLOBALS=7/7'
}

function Assert-MsvcLinkIncrementalContract {
    param(
        [Parameter(Mandatory)] [xml] $Project,
        [Parameter(Mandatory)] [string] $TargetName
    )

    $linkIncrementalNodes = @($Project.SelectNodes("//*[local-name()='PropertyGroup']/*[local-name()='LinkIncremental']"))
    if ($linkIncrementalNodes.Count -ne 1) {
        throw "$TargetName must declare exactly one LinkIncremental node; found $($linkIncrementalNodes.Count)."
    }
    if ($linkIncrementalNodes[0].InnerText.Trim() -cne 'false') {
        throw "$TargetName LinkIncremental must be false; found $($linkIncrementalNodes[0].InnerText.Trim())."
    }
    $condition = $linkIncrementalNodes[0].ParentNode.GetAttribute('Condition')
    if (-not [string]::IsNullOrEmpty($condition) -and
        $condition -notmatch '^\s*''\$\(Configuration\)\|\$\(Platform\)''\s*==\s*''Release\|x64''\s*$') {
        throw "$TargetName LinkIncremental parent condition must be empty or exact Release|x64; found '$condition'."
    }
}

function Assert-MsvcVerifiedProjectSources {
    param(
        [Parameter(Mandatory)] [xml] $Project,
        [Parameter(Mandatory)] [string] $TargetName,
        [Parameter(Mandatory)] [string] $VerifiedSourceRoot
    )

    $compileNodes = @($Project.SelectNodes("//*[local-name()='ClCompile'][@Include]"))
    if ($compileNodes.Count -eq 0) {
        throw "$TargetName project contains no compile sources beneath $VerifiedSourceRoot."
    }
    $verifiedSources = [Collections.Generic.List[string]]::new()
    foreach ($compileNode in $compileNodes) {
        $include = $compileNode.GetAttribute('Include')
        if (-not [IO.Path]::IsPathRooted($include)) {
            throw "$TargetName project contains a non-absolute dependency source: $include"
        }
        $resolvedInclude = [IO.Path]::GetFullPath($include)
        if (-not (Test-IsSameOrDescendant -Candidate $resolvedInclude -Root $VerifiedSourceRoot)) {
            throw "$TargetName project compiles a source outside its verified snapshot: $resolvedInclude"
        }
        $verifiedSources.Add($resolvedInclude)
    }
    return $verifiedSources.ToArray()
}

function Assert-MsvcExactProjectSources {
    param(
        [Parameter(Mandatory)] [xml] $Project,
        [Parameter(Mandatory)] [string] $TargetName,
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [string[]] $ExpectedRelativeSources
    )

    $resolvedRepositoryRoot = [IO.Path]::GetFullPath($RepositoryRoot)
    $expectedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($relativeSource in $ExpectedRelativeSources) {
        if ([IO.Path]::IsPathRooted($relativeSource)) {
            throw "$TargetName expected source must be repository-relative: $relativeSource"
        }
        $expectedPath = [IO.Path]::GetFullPath((Join-Path $resolvedRepositoryRoot $relativeSource))
        if (-not (Test-IsSameOrDescendant -Candidate $expectedPath -Root $resolvedRepositoryRoot) -or
            -not $expectedSet.Add($expectedPath)) {
            throw "$TargetName contains an invalid or duplicate expected source: $relativeSource"
        }
    }

    $compileNodes = @($Project.SelectNodes("//*[local-name()='ClCompile'][@Include]"))
    $actualSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($compileNode in $compileNodes) {
        $include = $compileNode.GetAttribute('Include')
        if (-not [IO.Path]::IsPathRooted($include)) {
            throw "$TargetName project violates its exact reviewed source allowlist with a non-absolute path: $include"
        }
        $resolvedInclude = [IO.Path]::GetFullPath($include)
        if (-not $actualSet.Add($resolvedInclude) -or -not $expectedSet.Contains($resolvedInclude)) {
            throw "$TargetName project violates its exact reviewed source allowlist: $resolvedInclude"
        }
    }
    if ($actualSet.Count -ne $expectedSet.Count) {
        $missing = @($expectedSet | Where-Object { -not $actualSet.Contains($_) })
        throw "$TargetName project violates its exact reviewed source allowlist; missing: $($missing -join ', ')"
    }
    return @($actualSet)
}

function Assert-AllMsvcSourceContracts {
    param(
        [Parameter(Mandatory)] [string] $BuildRoot,
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [string] $VerifiedSafetyHookPath,
        [Parameter(Mandatory)] [string] $VerifiedZydisPath,
        [Parameter(Mandatory)] [string] $VerifiedZycorePath,
        [Parameter(Mandatory)] [string] $ExpectedWindowsSdkVersion
    )

    $verifiedDependencyRoots = @{
        'safetyhook' = $VerifiedSafetyHookPath
        'Zydis' = $VerifiedZydisPath
        'Zycore' = $VerifiedZycorePath
    }
    foreach ($targetName in $ExpectedRuntimeProjects) {
        $projectPath = [IO.Path]::GetFullPath((Join-Path $BuildRoot ([string]$ExpectedRuntimeProjectPaths[$targetName])))
        if (-not (Test-IsSameOrDescendant -Candidate $projectPath -Root $BuildRoot) -or
            -not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
            throw "$targetName generated project is missing before its source audit: $projectPath"
        }
        $projectItem = Get-Item -LiteralPath $projectPath -Force
        if (($projectItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$targetName generated project is a reparse point before its source audit: $projectPath"
        }
        [xml]$project = [IO.File]::ReadAllText($projectItem.FullName)
        [void](Get-MsvcProjectMetadata `
            -Project $project `
            -TargetName $targetName `
            -ExpectedWindowsSdkVersion $ExpectedWindowsSdkVersion)

        if ($verifiedDependencyRoots.ContainsKey($targetName)) {
            [void](Assert-MsvcVerifiedProjectSources `
                -Project $project `
                -TargetName $targetName `
                -VerifiedSourceRoot ([string]$verifiedDependencyRoots[$targetName]))
        }
        elseif ($ExpectedLocalProjectSources.Contains($targetName)) {
            [void](Assert-MsvcExactProjectSources `
                -Project $project `
                -TargetName $targetName `
                -RepositoryRoot $RepositoryRoot `
                -ExpectedRelativeSources @($ExpectedLocalProjectSources[$targetName]))
        }
        else {
            throw "$targetName has no reviewed source contract."
        }
    }
    Write-Output 'MSVC_SOURCE_CONTRACTS_BEFORE_BUILD=7/7'
}

function Assert-MsvcProjectContract {
    param(
        [Parameter(Mandatory)] [string] $BuildRoot,
        [Parameter(Mandatory)] [string] $VerifiedSafetyHookPath,
        [Parameter(Mandatory)] [string] $VerifiedZydisPath,
        [Parameter(Mandatory)] [string] $VerifiedZycorePath,
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] $MsbuildIsolation,
        [Parameter(Mandatory)] [string] $ExpectedWindowsSdkVersion
    )

    $sdkVersions = [Collections.Generic.List[string]]::new()
    foreach ($targetName in $ExpectedRuntimeProjects) {
        $relativeProjectPath = [string]$ExpectedRuntimeProjectPaths[$targetName]
        $projectPath = [IO.Path]::GetFullPath((Join-Path $BuildRoot $relativeProjectPath))
        if (-not (Test-IsSameOrDescendant -Candidate $projectPath -Root $BuildRoot) -or
            -not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
            throw "$targetName generated project is missing from its exact path: $projectPath"
        }
        $projectItem = Get-Item -LiteralPath $projectPath -Force
        if (($projectItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$targetName generated project is a reparse point: $projectPath"
        }
        [xml]$project = [IO.File]::ReadAllText($projectItem.FullName)
        Assert-MsvcIsolationContract -Project $project -TargetName $targetName -Isolation $MsbuildIsolation
        $projectMetadata = Get-MsvcProjectMetadata `
            -Project $project `
            -TargetName $targetName `
            -ExpectedWindowsSdkVersion $ExpectedWindowsSdkVersion
        $sdkVersions.Add($projectMetadata.WindowsSdkVersion)
        $expectedProjectSource = if ($targetName -ceq 'safetyhook') {
            $VerifiedSafetyHookPath
        }
        elseif ($targetName -ceq 'Zydis') {
            $VerifiedZydisPath
        }
        elseif ($targetName -ceq 'Zycore') {
            $VerifiedZycorePath
        }
        else {
            $null
        }
        if ($null -ne $expectedProjectSource) {
            [void](Assert-MsvcVerifiedProjectSources `
                -Project $project `
                -TargetName $targetName `
                -VerifiedSourceRoot $expectedProjectSource)
        }
        elseif ($ExpectedLocalProjectSources.Contains($targetName)) {
            [void](Assert-MsvcExactProjectSources `
                -Project $project `
                -TargetName $targetName `
                -RepositoryRoot $RepositoryRoot `
                -ExpectedRelativeSources @($ExpectedLocalProjectSources[$targetName]))
        }
        $releaseGroups = @($project.SelectNodes("//*[local-name()='ItemDefinitionGroup']") | Where-Object {
            $_.GetAttribute('Condition') -match '^\s*''\$\(Configuration\)\|\$\(Platform\)''\s*==\s*''Release\|x64''\s*$'
        })
        if ($releaseGroups.Count -ne 1) {
            throw "$targetName must have exactly one Release|x64 ItemDefinitionGroup; found $($releaseGroups.Count)."
        }
        $group = $releaseGroups[0]
        $runtime = $group.SelectSingleNode("./*[local-name()='ClCompile']/*[local-name()='RuntimeLibrary']")
        if ($null -eq $runtime -or $runtime.InnerText.Trim() -cne 'MultiThreaded') {
            throw "$targetName Release|x64 RuntimeLibrary must be MultiThreaded (/MT)."
        }
        $compileOptions = [string]::Join(' ', @($group.SelectNodes("./*[local-name()='ClCompile']/*[local-name()='AdditionalOptions']") | ForEach-Object {
            $_.InnerText
        }))
        if ($compileOptions -match '(?i)(?:^|\s)[/-]MDd?(?:\s|$)') {
            throw "$targetName Release|x64 injects a dynamic CRT option: $($Matches[0])"
        }

        $compileLogs = @(Get-ChildItem -LiteralPath $projectItem.Directory.FullName -Recurse -Force -File -Filter 'CL.command.1.tlog' | Where-Object {
            $_.FullName -match ('(?i)[\\/]' + [regex]::Escape($targetName) + '\.dir[\\/]')
        })
        if ($compileLogs.Count -ne 1) {
            throw "$targetName must have exactly one CL.command.1.tlog; found $($compileLogs.Count)."
        }
        $compileCommands = @(Get-TlogCommandLines -Path $compileLogs[0].FullName -Context "$targetName compiler tlog")
        foreach ($compileCommand in $compileCommands) {
            if ($compileCommand -notmatch '(?i)(?:^|\s)/MT(?:\s|$)' -or
                $compileCommand -match '(?i)(?:^|\s)/MDd?(?:\s|$)') {
                throw "$targetName compiler tlog command must contain /MT and no /MD: $compileCommand"
            }
        }

        if ($targetName -ceq 'FreeBuildNative') {
            $linkOptions = [string]::Join(' ', @($group.SelectNodes("./*[local-name()='Link']/*[local-name()='AdditionalOptions']") | ForEach-Object {
                $_.InnerText
            }))
            if ($linkOptions -notmatch '(?i)(?:^|\s)/Brepro(?:\s|$)') {
                throw 'FreeBuildNative Release|x64 link options do not contain /Brepro.'
            }
            $debugInfo = $group.SelectSingleNode("./*[local-name()='Link']/*[local-name()='GenerateDebugInformation']")
            if ($null -eq $debugInfo -or $debugInfo.InnerText.Trim() -ine 'false') {
                throw 'FreeBuildNative Release|x64 GenerateDebugInformation must be false.'
            }
            Assert-MsvcLinkIncrementalContract -Project $project -TargetName $targetName
            $linkLogs = @(Get-ChildItem -LiteralPath $projectItem.Directory.FullName -Recurse -Force -File -Filter 'link.command.1.tlog' | Where-Object {
                $_.FullName -match '(?i)[\\/]FreeBuildNative\.dir[\\/]'
            })
            if ($linkLogs.Count -ne 1) {
                throw "FreeBuildNative must have exactly one link.command.1.tlog; found $($linkLogs.Count)."
            }
            $linkCommands = @(Get-TlogCommandLines -Path $linkLogs[0].FullName -Context 'FreeBuildNative linker tlog')
            foreach ($linkCommand in $linkCommands) {
                if ($linkCommand -notmatch '(?i)(?:^|\s)/Brepro(?:\s|$)' -or
                    $linkCommand -notmatch '(?i)(?:^|\s)/INCREMENTAL:NO(?:\s|$)' -or
                    $linkCommand -match '(?i)(?:^|\s)/DEBUG(?:[:\s]|$)') {
                    throw "FreeBuildNative linker tlog must contain /Brepro and /INCREMENTAL:NO with no /DEBUG: $linkCommand"
                }
            }
        }
    }
    $uniqueSdkVersions = @($sdkVersions | Sort-Object -Unique)
    if ($sdkVersions.Count -ne $ExpectedRuntimeProjects.Count -or $uniqueSdkVersions.Count -ne 1) {
        throw "The seven reviewed projects must use one Windows SDK version; found [$($uniqueSdkVersions -join ', ')]."
    }
    Write-Output 'MSVC_STATIC_RUNTIME=7/7'
    Write-Output 'MSVC_VERIFIED_DEPENDENCY_PROJECT_SOURCES=3/3'
    Write-Output "MSVC_WINDOWS_TARGET_PLATFORM_VERSION=$($uniqueSdkVersions[0])"
    Write-Output 'FREEBUILD_LINK_REPRODUCIBLE=PASS'
}

function Get-NativeVerifierSha256FromOutput {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Output,
        [Parameter(Mandatory)] [string] $Context
    )

    $matches = [regex]::Matches(
        $Output,
        '(?m)^NATIVE_BINARY_SHA256=(?<Hash>[0-9A-F]{64})\r?$'
    )
    if ($matches.Count -ne 1) {
        throw "$Context must emit exactly one uppercase SHA-256 record; found $($matches.Count)."
    }
    return $matches[0].Groups['Hash'].Value
}

function Invoke-FormalVerifier {
    param(
        [Parameter(Mandatory)] [string] $CandidatePath,
        [Parameter(Mandatory)] [string] $ReleaseDllPath,
        [Parameter(Mandatory)] [string] $Description
    )

    $arguments = @(
        '-NoProfile', '-NonInteractive', '-File', $script:VerifierPath,
        '-StagedPath', $CandidatePath,
        '-ReleasePath', $ReleaseDllPath
    )
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        $arguments += @('-ExpectedSha256', $ExpectedSha256)
    }
    $result = Invoke-ChildProcess `
        -FileName $script:PowerShellPath `
        -Arguments $arguments `
        -WorkingDirectory $script:RepoRoot `
        -Description $Description
    return Get-NativeVerifierSha256FromOutput -Output $result.Stdout -Context $Description
}

function Publish-NativeArtifact {
    param(
        [Parameter(Mandatory)] [string] $ReleaseDllPath,
        [Parameter(Mandatory)] [string] $StagedDllPath
    )

    $releaseHash = Invoke-FormalVerifier `
        -CandidatePath $ReleaseDllPath `
        -ReleaseDllPath $ReleaseDllPath `
        -Description 'Release DLL preflight verification'
    $finalHash = Publish-VerifiedDll -ReleaseDllPath $ReleaseDllPath -StagedDllPath $StagedDllPath
    if ($finalHash -cne $releaseHash) {
        throw "Staged hash drift after publication: Release=$releaseHash staged=$finalHash"
    }
    return $finalHash
}

function Get-FileIdentity {
    param([Parameter(Mandatory)] [string] $Path)

    $stream = [IO.FileStream]::new(
        $Path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        [IO.FileShare]::Read,
        4096,
        [IO.FileOptions]::SequentialScan
    )
    try {
        if ($stream.Length -gt 64MB) {
            throw "Identity snapshot exceeds 64 MiB: $Path"
        }
        $bytes = [byte[]]::new([int]$stream.Length)
        $total = 0
        while ($total -lt $bytes.Length) {
            $read = $stream.Read($bytes, $total, $bytes.Length - $total)
            if ($read -eq 0) {
                throw "Identity snapshot became truncated: $Path"
            }
            $total += $read
        }
        return [pscustomobject]@{
            Length = $bytes.LongLength
            Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
        }
    }
    finally {
        $stream.Dispose()
    }
}

function Assert-SameIdentity {
    param(
        [Parameter(Mandatory)] $Actual,
        [Parameter(Mandatory)] $Expected,
        [Parameter(Mandatory)] [string] $Context
    )

    if ($Actual.Length -ne $Expected.Length -or $Actual.Sha256 -cne $Expected.Sha256) {
        throw "$Context identity changed: expected $($Expected.Length)/$($Expected.Sha256), found $($Actual.Length)/$($Actual.Sha256)."
    }
}

function Get-TransactionPathDiagnostic {
    param(
        [Parameter(Mandatory)] [string] $Label,
        [Parameter(Mandatory)] [string] $Path
    )

    try {
        if ([IO.Directory]::Exists($Path)) {
            return "$Label=$Path; state=directory"
        }
        if (-not [IO.File]::Exists($Path)) {
            return "$Label=$Path; state=missing"
        }
        $attributes = [IO.File]::GetAttributes($Path)
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            return "$Label=$Path; state=reparse-point"
        }
        $identity = Get-FileIdentity -Path $Path
        return "$Label=$Path; state=file; identity=$($identity.Length)/$($identity.Sha256)"
    }
    catch {
        return "$Label=$Path; state=identity-error; detail=$($_.Exception.Message)"
    }
}

function Publish-VerifiedDll {
    param(
        [Parameter(Mandatory)] [string] $ReleaseDllPath,
        [Parameter(Mandatory)] [string] $StagedDllPath
    )

    $stageDirectory = Split-Path -Parent $StagedDllPath
    if (-not (Test-Path -LiteralPath $stageDirectory -PathType Container)) {
        throw "Staging directory is missing: $stageDirectory"
    }
    Assert-NoReparseAncestors -Path $stageDirectory -Context 'native staging directory'
    $transactionId = [Guid]::NewGuid().ToString('N')
    $lockPath = Join-Path $stageDirectory 'FreeBuildNative.stage.lock'
    $temporaryPath = "$StagedDllPath.$transactionId.tmp"
    $backupPath = "$StagedDllPath.$transactionId.bak"
    $rollbackPath = "$StagedDllPath.$transactionId.rollback.tmp"
    $failedPath = "$StagedDllPath.$transactionId.failed.tmp"
    $lockStream = $null
    $lockOwned = $false
    $oldExisted = $false
    $oldIdentity = $null
    $replacementAttempted = $false
    $replacementCommitted = $false
    $artifactCommitted = $false
    $priorRestored = $false
    $retainBackup = $false
    $retainTransactionArtifacts = $false
    $primaryErrorRecord = $null
    $successfulHash = ''
    $cleanupErrors = [Collections.Generic.List[string]]::new()
    try {
        $lockStream = [IO.FileStream]::new(
            $lockPath,
            [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write,
            [IO.FileShare]::None
        )
        $lockOwned = $true
        $residuals = @(Get-ChildItem -LiteralPath $stageDirectory -Force -File | Where-Object {
            $_.Name -match '^FreeBuildNative\.dll\..*\.(?:tmp|bak)$'
        })
        if ($residuals.Count -ne 0) {
            throw "Residual native staging transaction files exist: $($residuals.FullName -join ', ')"
        }
        $oldExisted = Test-Path -LiteralPath $StagedDllPath -PathType Leaf
        if ($oldExisted) {
            $stagedItem = Get-Item -LiteralPath $StagedDllPath -Force
            if (($stagedItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Existing staged DLL is a reparse point: $StagedDllPath"
            }
            $oldIdentity = Get-FileIdentity -Path $StagedDllPath
        }
        [IO.File]::Copy($ReleaseDllPath, $temporaryPath, $false)
        [void](Invoke-FormalVerifier -CandidatePath $temporaryPath -ReleaseDllPath $ReleaseDllPath -Description 'temporary staged DLL verification')

        $replacementAttempted = $true
        if ($oldExisted) {
            [IO.File]::Replace($temporaryPath, $StagedDllPath, $backupPath, $true)
        }
        else {
            [IO.File]::Move($temporaryPath, $StagedDllPath)
        }
        $replacementCommitted = $true

        try {
            $finalHash = Invoke-FormalVerifier -CandidatePath $StagedDllPath -ReleaseDllPath $ReleaseDllPath -Description 'final staged DLL verification'
            if ($oldExisted) {
                [IO.File]::Delete($backupPath)
                if (Test-Path -LiteralPath $backupPath) {
                    throw "Verified staging backup could not be removed: $backupPath"
                }
            }
            $artifactCommitted = $true
            $successfulHash = $finalHash
        }
        catch {
            $finalFailure = $_.Exception.Message
            if (-not $oldExisted) {
                try {
                    [IO.File]::Delete($StagedDllPath)
                }
                catch {
                    $retainTransactionArtifacts = $true
                    $deleteFailure = $_.Exception.Message
                    $deleteDiagnostics = @(
                        Get-TransactionPathDiagnostic -Label 'staged' -Path $StagedDllPath
                        Get-TransactionPathDiagnostic -Label 'temporary' -Path $temporaryPath
                    ) -join '; '
                    throw "Final staged verification failed ($finalFailure); staged deletion failed at $StagedDllPath ($deleteFailure); transaction artifacts left in place; $deleteDiagnostics"
                }
                if ([IO.File]::Exists($StagedDllPath) -or [IO.Directory]::Exists($StagedDllPath)) {
                    $retainTransactionArtifacts = $true
                    $deleteDiagnostics = @(
                        Get-TransactionPathDiagnostic -Label 'staged' -Path $StagedDllPath
                        Get-TransactionPathDiagnostic -Label 'temporary' -Path $temporaryPath
                    ) -join '; '
                    throw "Final staged verification failed ($finalFailure); staged deletion returned but the path remains at $StagedDllPath; transaction artifacts left in place; $deleteDiagnostics"
                }
                throw "Final staged verification failed; no prior staged DLL existed and the new file at $StagedDllPath was removed: $finalFailure"
            }

            $rollbackError = ''
            try {
                if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
                    throw "Atomic backup is missing: $backupPath"
                }
                [IO.File]::Copy($backupPath, $rollbackPath, $false)
                [IO.File]::Replace($rollbackPath, $StagedDllPath, $failedPath, $true)
                $restoredIdentity = Get-FileIdentity -Path $StagedDllPath
                Assert-SameIdentity -Actual $restoredIdentity -Expected $oldIdentity -Context 'restored staged DLL'
                $priorRestored = $true
                [IO.File]::Delete($failedPath)
                [IO.File]::Delete($backupPath)
            }
            catch {
                $rollbackError = $_.Exception.Message
                $retainBackup = $true
                $retainTransactionArtifacts = $true
            }
            if (-not [string]::IsNullOrEmpty($rollbackError)) {
                $rollbackDiagnostics = @(
                    Get-TransactionPathDiagnostic -Label 'staged' -Path $StagedDllPath
                    Get-TransactionPathDiagnostic -Label 'temporary' -Path $temporaryPath
                    Get-TransactionPathDiagnostic -Label 'backup' -Path $backupPath
                    Get-TransactionPathDiagnostic -Label 'rollback' -Path $rollbackPath
                    Get-TransactionPathDiagnostic -Label 'failed' -Path $failedPath
                ) -join '; '
                throw "Final staged verification failed ($finalFailure); rollback failed ($rollbackError); prior-restored=$priorRestored; transaction artifacts left in place; $rollbackDiagnostics"
            }
            throw "Final staged verification failed and the prior staged DLL was restored with its original hash: $finalFailure"
        }
    }
    catch {
        $primaryErrorRecord = $_
        if ($replacementAttempted -and -not $replacementCommitted) {
            $retainTransactionArtifacts = $true
            $expectedOldIdentity = if ($null -eq $oldIdentity) {
                'unavailable'
            }
            else {
                "$($oldIdentity.Length)/$($oldIdentity.Sha256)"
            }
            $pathDiagnostics = @(
                Get-TransactionPathDiagnostic -Label 'staged' -Path $StagedDllPath
                Get-TransactionPathDiagnostic -Label 'temporary' -Path $temporaryPath
                Get-TransactionPathDiagnostic -Label 'backup' -Path $backupPath
                Get-TransactionPathDiagnostic -Label 'rollback' -Path $rollbackPath
                Get-TransactionPathDiagnostic -Label 'failed' -Path $failedPath
            ) -join '; '
            $ambiguousException = [InvalidOperationException]::new(
                "Native staging replacement attempted; outcome=ambiguous; expected-old-identity=$expectedOldIdentity; $pathDiagnostics; primary=$($primaryErrorRecord.Exception.Message)",
                $primaryErrorRecord.Exception
            )
            $primaryErrorRecord = [Management.Automation.ErrorRecord]::new(
                $ambiguousException,
                'NativeStagingReplacementAmbiguous',
                [Management.Automation.ErrorCategory]::InvalidResult,
                $StagedDllPath
            )
        }
        if (-not $replacementCommitted -and $oldExisted -and $null -ne $oldIdentity) {
            try {
                $currentIdentity = Get-FileIdentity -Path $StagedDllPath
                Assert-SameIdentity -Actual $currentIdentity -Expected $oldIdentity -Context 'untouched staged DLL'
            }
            catch {
                $identityFailure = $_.Exception.Message
                $retainTransactionArtifacts = $true
                if ([IO.File]::Exists($backupPath)) {
                    $retainBackup = $true
                }
                $identityAuditException = [InvalidOperationException]::new(
                    "Staging transaction failed ($($primaryErrorRecord.Exception.Message)); untouched staged DLL audit failed ($identityFailure).",
                    $primaryErrorRecord.Exception
                )
                $primaryErrorRecord = [Management.Automation.ErrorRecord]::new(
                    $identityAuditException,
                    'NativeStagingIdentityAuditFailed',
                    [Management.Automation.ErrorCategory]::InvalidData,
                    $StagedDllPath
                )
            }
        }
    }
    finally {
        try {
            if ($lockOwned -and $null -ne $lockStream) {
                try {
                    $lockStream.Dispose()
                }
                catch {
                    $cleanupErrors.Add("$lockPath (lock disposal failed: $($_.Exception.Message))")
                }
            }
            if (-not $retainTransactionArtifacts) {
                foreach ($cleanupPath in @($temporaryPath, $rollbackPath, $failedPath)) {
                    if (Test-Path -LiteralPath $cleanupPath -PathType Leaf) {
                        try {
                            [IO.File]::Delete($cleanupPath)
                            if (Test-Path -LiteralPath $cleanupPath) {
                                $cleanupErrors.Add("$cleanupPath (path still exists after File.Delete)")
                            }
                        }
                        catch {
                            $cleanupErrors.Add("$cleanupPath ($($_.Exception.Message))")
                        }
                    }
                }
                if (-not $retainBackup -and (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
                    try {
                        [IO.File]::Delete($backupPath)
                        if (Test-Path -LiteralPath $backupPath) {
                            $cleanupErrors.Add("$backupPath (path still exists after File.Delete)")
                        }
                    }
                    catch {
                        $cleanupErrors.Add("$backupPath ($($_.Exception.Message))")
                    }
                }
            }
            if ($lockOwned -and (Test-Path -LiteralPath $lockPath -PathType Leaf)) {
                try {
                    [IO.File]::Delete($lockPath)
                    if (Test-Path -LiteralPath $lockPath) {
                        $cleanupErrors.Add("$lockPath (path still exists after File.Delete)")
                    }
                }
                catch {
                    $cleanupErrors.Add("$lockPath ($($_.Exception.Message))")
                }
            }
        }
        catch {
            $cleanupErrors.Add("cleanup coordinator ($($_.Exception.Message))")
        }
    }

    if ($cleanupErrors.Count -ne 0) {
        $residualPaths = [Collections.Generic.List[string]]::new()
        foreach ($candidateResidual in @($temporaryPath, $rollbackPath, $failedPath, $backupPath, $lockPath)) {
            if ([IO.File]::Exists($candidateResidual) -or [IO.Directory]::Exists($candidateResidual)) {
                $residualPaths.Add($candidateResidual)
            }
        }
        $commitState = if ($artifactCommitted) {
            'artifact committed'
        }
        elseif ($priorRestored) {
            'prior artifact restored'
        }
        elseif ($replacementCommitted) {
            'replacement occurred but was not verified'
        }
        elseif ($replacementAttempted) {
            'replacement attempted; outcome=ambiguous'
        }
        else {
            'no artifact committed'
        }
        $primaryDiagnostic = if ($null -eq $primaryErrorRecord) {
            'none'
        }
        else {
            $primaryErrorRecord.Exception.Message
        }
        $residualDiagnostic = if ($residualPaths.Count -eq 0) {
            'none observed after cleanup attempts'
        }
        else {
            $residualPaths -join ', '
        }
        $backupDiagnostic = if ([IO.File]::Exists($backupPath) -or [IO.Directory]::Exists($backupPath)) {
            "retained at $backupPath"
        }
        else {
            "not present ($backupPath)"
        }
        $cleanupMessage = "Staging transaction cleanup failed; state=$commitState; primary failure=$primaryDiagnostic; backup=$backupDiagnostic; residual paths=$residualDiagnostic; cleanup failures=$($cleanupErrors -join '; ')"
        if ($null -ne $primaryErrorRecord) {
            throw [AggregateException]::new($cleanupMessage, $primaryErrorRecord.Exception)
        }
        throw [IO.IOException]::new($cleanupMessage)
    }
    if ($null -ne $primaryErrorRecord) {
        throw $primaryErrorRecord
    }
    if ([string]::IsNullOrWhiteSpace($successfulHash)) {
        throw 'Staging transaction completed without a primary error or a verified hash.'
    }
    return $successfulHash
}

$script:RepoRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$script:PowerShellPath = Join-Path $PSHOME 'pwsh.exe'
$script:CMakeInvoker = Join-Path $PSScriptRoot 'invoke-native-cmake.ps1'
$script:VerifierPath = Join-Path $PSScriptRoot 'verify-native-binary.ps1'
if ($InternalTestMode) {
    if ($MyInvocation.InvocationName -cne '.') {
        throw 'InternalTestMode is available only while dot-sourcing the build wrapper test contract.'
    }
    return
}
$script:VsWherePath = Resolve-TrustedVsWhereExecutable
Write-Output "TRUSTED_VSWHERE_EXECUTABLE=$($script:VsWherePath)"
foreach ($requiredScript in @($script:CMakeInvoker, $script:VerifierPath, $script:PowerShellPath)) {
    if (-not (Test-Path -LiteralPath $requiredScript -PathType Leaf)) {
        throw "Required build tool is missing: $requiredScript"
    }
}
if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and $ExpectedSha256 -notmatch '^[0-9A-Fa-f]{64}$') {
    throw 'ExpectedSha256 must contain exactly 64 hexadecimal characters.'
}
$repositoryLayout = Get-RepositoryLayout -RepositoryRoot $script:RepoRoot
$commonDirectory = $repositoryLayout.CommonDirectory
$primaryRepoRoot = $repositoryLayout.PrimaryRepositoryRoot
$workspaceRoot = $repositoryLayout.WorkspaceRoot
Assert-NoReparseAncestors -Path $script:RepoRoot -Context 'repository root'
Assert-NoReparseAncestors -Path $primaryRepoRoot -Context 'primary repository root'
Assert-NoReparseAncestors -Path $workspaceRoot -Context 'workspace root'

$resolvedBuildDirectory = [IO.Path]::GetFullPath($BuildDirectory)
$buildLeaf = [IO.Path]::GetFileName($resolvedBuildDirectory)
$buildParent = [IO.Path]::GetFullPath((Split-Path -Parent $resolvedBuildDirectory))
if (-not $buildParent.Equals($workspaceRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw "BuildDirectory must be a direct child of the approved workspace root $workspaceRoot; found $resolvedBuildDirectory"
}
foreach ($forbiddenBuildRoot in @($primaryRepoRoot, $script:RepoRoot, $commonDirectory)) {
    if (Test-IsSameOrDescendant -Candidate $resolvedBuildDirectory -Root $forbiddenBuildRoot) {
        throw "BuildDirectory must remain outside repositories, worktrees, and .git data: $resolvedBuildDirectory"
    }
}
if ($buildLeaf -notmatch '^build-native-[A-Za-z0-9](?:[A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$') {
    throw "BuildDirectory leaf must match the reviewed build-native-* form: $buildLeaf"
}
if (Test-Path -LiteralPath $resolvedBuildDirectory) {
    throw "BuildDirectory must be fresh and absent: $resolvedBuildDirectory"
}
Assert-NoReparseAncestors -Path $buildParent -Context 'build-directory parent'

[void][IO.Directory]::CreateDirectory($resolvedBuildDirectory)
Assert-NoReparseAncestors -Path $resolvedBuildDirectory -Context 'fresh build directory'
$verifiedDependencies = New-VerifiedDependencyTree -BuildRoot $resolvedBuildDirectory
$verifiedSafetyHook = $verifiedDependencies.SafetyHook
Assert-VerifiedSourceSnapshotContracts `
    -SafetyHookPath $verifiedSafetyHook `
    -ZydisPath $verifiedDependencies.Zydis `
    -ZycorePath $verifiedDependencies.Zycore `
    -Context 'before configure'
Assert-NoMsbuildResponseFiles `
    -Root $resolvedBuildDirectory `
    -Context 'build tree before configure'
if ($DependencyPrefetchOnly) {
    Write-Output "DEPENDENCY_PREFETCH_ONLY=PASS"
    Write-Output "VERIFIED_ZYDIS_SOURCE=$($verifiedDependencies.Zydis)"
    Write-Output "VERIFIED_ZYCORE_SOURCE=$($verifiedDependencies.Zycore)"
    Write-Output "VERIFIED_SAFETYHOOK_SOURCE=$verifiedSafetyHook"
    return
}
$msbuildIsolation = New-MsbuildIsolationContract -BuildRoot $resolvedBuildDirectory
$visualStudioToolchain = Get-VisualStudioToolchain
$windowsSdk = Get-Windows10SdkContract
$expectedGeneratorPlatform = "x64,version=$($windowsSdk.Version)"
$expectedGeneratorToolset = "v143,host=x64,version=$($visualStudioToolchain.VcToolsVersion)"
$buildStartedUtc = [DateTime]::UtcNow

Invoke-CMake `
    -Arguments @(
        '-S', $script:RepoRoot,
        '-B', $resolvedBuildDirectory,
        '-G', 'Visual Studio 17 2022',
        '-A', $expectedGeneratorPlatform,
        '-T', $expectedGeneratorToolset,
        "-DFREEBUILD_VERIFIED_SAFETYHOOK_SOURCE=$verifiedSafetyHook",
        "-DCMAKE_VS_GLOBALS=$($msbuildIsolation.GlobalDefinitions)",
        '-DCMAKE_CONFIGURATION_TYPES=Release',
        '-DBUILD_SHARED_LIBS=OFF',
        '-DSAFETYHOOK_BUILD_DOCS=OFF',
        '-DSAFETYHOOK_BUILD_TEST=OFF',
        '-DSAFETYHOOK_BUILD_EXAMPLES=OFF',
        '-DSAFETYHOOK_AMALGAMATE=OFF',
        '-DSAFETYHOOK_FETCH_ZYDIS=ON',
        '-DSAFETYHOOK_USE_CXXMODULES=OFF',
        "-DFETCHCONTENT_SOURCE_DIR_ZYDIS=$($verifiedDependencies.Zydis)",
        "-DZYAN_ZYCORE_PATH=$($verifiedDependencies.Zycore)",
        '-DFETCHCONTENT_FULLY_DISCONNECTED=ON'
    ) `
    -Description 'CMake Visual Studio 2022 x64 configure' `
    -CMakePath $visualStudioToolchain.CMakePath
Assert-NoMsbuildResponseFiles `
    -Root $resolvedBuildDirectory `
    -Context 'build tree after configure'
Assert-NoReparseTree -Root $resolvedBuildDirectory -Context 'configured build tree'
Assert-VerifiedSourceSnapshotContracts `
    -SafetyHookPath $verifiedSafetyHook `
    -ZydisPath $verifiedDependencies.Zydis `
    -ZycorePath $verifiedDependencies.Zycore `
    -Context 'after configure'
Assert-CMakeConfigureLogContract `
    -BuildRoot $resolvedBuildDirectory `
    -ExpectedMSBuildPath $visualStudioToolchain.MSBuildPath
Assert-AllMsvcIsolationContracts `
    -BuildRoot $resolvedBuildDirectory `
    -Isolation $msbuildIsolation
Assert-CMakeCacheContract `
    -BuildRoot $resolvedBuildDirectory `
    -VerifiedSafetyHookPath $verifiedSafetyHook `
    -VerifiedZydisPath $verifiedDependencies.Zydis `
    -VerifiedZycorePath $verifiedDependencies.Zycore `
    -ExpectedGeneratorInstance $visualStudioToolchain.InstallationPath `
    -ExpectedGeneratorPlatform $expectedGeneratorPlatform `
    -ExpectedGeneratorToolset $expectedGeneratorToolset `
    -ExpectedCompilerPath $visualStudioToolchain.ClPath `
    -ExpectedCompilerVersion $visualStudioToolchain.ClCompilerVersion `
    -MsbuildIsolation $msbuildIsolation
Assert-AllMsvcSourceContracts `
    -BuildRoot $resolvedBuildDirectory `
    -RepositoryRoot $script:RepoRoot `
    -VerifiedSafetyHookPath $verifiedSafetyHook `
    -VerifiedZydisPath $verifiedDependencies.Zydis `
    -VerifiedZycorePath $verifiedDependencies.Zycore `
    -ExpectedWindowsSdkVersion $windowsSdk.Version
Assert-AllMsvcEvaluatedToolchainContracts `
    -BuildRoot $resolvedBuildDirectory `
    -Toolchain $visualStudioToolchain `
    -WindowsSdk $windowsSdk `
    -MsbuildIsolation $msbuildIsolation

Invoke-CMake `
    -Arguments @(
        '--build', $resolvedBuildDirectory,
        '--config', 'Release',
        '--target',
        'FreeBuildNative',
        'FreeBuildResultPolicyTests',
        'FreeBuildBuildContractTests',
        'FreeBuildInstallSequenceTests',
        '--parallel',
        '--verbose',
        '--',
        '/noAutoResponse',
        '/nodeReuse:false'
    ) `
    -Description 'CMake Release helper and test target build' `
    -CMakePath $visualStudioToolchain.CMakePath
Assert-NoMsbuildResponseFiles `
    -Root $resolvedBuildDirectory `
    -Context 'build tree after build'
Assert-NoReparseTree -Root $resolvedBuildDirectory -Context 'completed build tree'
Assert-VerifiedSourceSnapshotContracts `
    -SafetyHookPath $verifiedSafetyHook `
    -ZydisPath $verifiedDependencies.Zydis `
    -ZycorePath $verifiedDependencies.Zycore `
    -Context 'after build'

Assert-MsvcProjectContract `
    -BuildRoot $resolvedBuildDirectory `
    -RepositoryRoot $script:RepoRoot `
    -VerifiedSafetyHookPath $verifiedSafetyHook `
    -VerifiedZydisPath $verifiedDependencies.Zydis `
    -VerifiedZycorePath $verifiedDependencies.Zycore `
    -MsbuildIsolation $msbuildIsolation `
    -ExpectedWindowsSdkVersion $windowsSdk.Version
Assert-CTestContract -CTestPath $visualStudioToolchain.CTestPath -BuildRoot $resolvedBuildDirectory

$expectedReleaseDllPath = [IO.Path]::GetFullPath((Join-Path $resolvedBuildDirectory 'native\FreeBuildNativeSupport\Release\FreeBuildNative.dll'))
if (-not (Test-Path -LiteralPath $expectedReleaseDllPath -PathType Leaf)) {
    throw "Exact Release DLL path is missing: $expectedReleaseDllPath"
}
$releaseCandidates = @(Get-ChildItem -LiteralPath $resolvedBuildDirectory -Recurse -Force -File | Where-Object {
    $_.Name -ieq 'FreeBuildNative.dll'
})
if ($releaseCandidates.Count -ne 1) {
    throw "Expected exactly one built FreeBuildNative.dll; found $($releaseCandidates.Count)."
}
$releaseDll = $releaseCandidates[0]
if (-not ([IO.Path]::GetFullPath($releaseDll.FullName)).Equals($expectedReleaseDllPath, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Built DLL path drift: expected $expectedReleaseDllPath, found $($releaseDll.FullName)."
}
if ($releaseDll.LastWriteTimeUtc -lt $buildStartedUtc.AddSeconds(-2)) {
    throw "Built DLL timestamp predates this fresh build: $($releaseDll.FullName)"
}
$stagedDll = Join-Path $script:RepoRoot 'src\Probe\FreeBuildProbe\Scripts\FreeBuildNative.dll'
$finalHash = Publish-NativeArtifact -ReleaseDllPath $releaseDll.FullName -StagedDllPath $stagedDll

Write-Output "NATIVE_BUILD_DIRECTORY=$resolvedBuildDirectory"
Write-Output "NATIVE_RELEASE_DLL=$($releaseDll.FullName)"
Write-Output "NATIVE_STAGED_DLL=$stagedDll"
Write-Output "NATIVE_BINARY_SIZE=$($releaseDll.Length)"
Write-Output "NATIVE_BINARY_SHA256=$finalHash"

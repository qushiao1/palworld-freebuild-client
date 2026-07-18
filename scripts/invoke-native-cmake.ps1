[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ArgumentPayloadBase64,
    [Parameter(Mandatory)] [string] $CMakePath,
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

function ConvertFrom-CMakeArgumentPayloadBase64 {
    param([Parameter(Mandatory)] [string] $ArgumentPayloadBase64)

    if ([string]::IsNullOrEmpty($ArgumentPayloadBase64) -or
        $ArgumentPayloadBase64.Length -gt 1048576 -or
        $ArgumentPayloadBase64.Length % 4 -ne 0 -or
        $ArgumentPayloadBase64 -notmatch '^[A-Za-z0-9+/]+={0,2}$') {
        throw 'CMake argument payload is not canonical bounded Base64.'
    }
    try {
        $bytes = [Convert]::FromBase64String($ArgumentPayloadBase64)
        $json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    }
    catch {
        throw "CMake argument payload Base64/UTF-8 decoding failed: $($_.Exception.Message)"
    }
    try {
        $decoded = $json | ConvertFrom-Json -NoEnumerate
    }
    catch {
        throw "CMake argument payload JSON decoding failed: $($_.Exception.Message)"
    }
    if ($decoded -isnot [array] -or $decoded.Count -eq 0) {
        throw 'CMake argument payload must decode to a nonempty JSON array.'
    }
    $arguments = [Collections.Generic.List[string]]::new()
    foreach ($argument in $decoded) {
        if ($argument -isnot [string] -or [string]::IsNullOrEmpty($argument)) {
            throw 'CMake argument payload entries must be nonempty strings.'
        }
        if ($argument.IndexOf([char]0) -ge 0) {
            throw 'CMake argument payload entries must not contain NUL.'
        }
        $arguments.Add($argument)
    }
    return $arguments.ToArray()
}

function New-SanitizedCMakeEnvironment {
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $SourceEnvironment,
        [Parameter(Mandatory)] $Isolation
    )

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
        throw 'Native CMake invocation requires a verified x64 Windows operating system.'
    }
    $sanitized['OS'] = 'Windows_NT'
    $sanitized['NUMBER_OF_PROCESSORS'] = [Environment]::ProcessorCount.ToString(
        [Globalization.CultureInfo]::InvariantCulture
    )
    $sanitized['PROCESSOR_ARCHITECTURE'] = 'AMD64'
    $sanitized['MSBUILDDISABLENODEREUSE'] = '1'
    $windowsDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
    $systemDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::System)
    $programFilesContract = Get-CMakeInvokerRegistryProgramFilesContract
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
    $sanitized['CMAKE_WINDOWS_KITS_10_DIR'] = Join-Path $programFilesX86 'Windows Kits\10'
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
    $sanitized['TEMP'] = [IO.Path]::GetFullPath($Isolation.TempRoot)
    $sanitized['TMP'] = [IO.Path]::GetFullPath($Isolation.TempRoot)
    $sanitized['UserRootDir'] = [IO.Path]::GetFullPath($Isolation.UserRoot)
    $sanitized['ImportDirectoryBuildProps'] = 'false'
    $sanitized['ImportDirectoryBuildTargets'] = 'false'
    $sanitized['DirectoryBuildPropsPath'] = [IO.Path]::GetFullPath($Isolation.PropsPath)
    $sanitized['DirectoryBuildTargetsPath'] = [IO.Path]::GetFullPath($Isolation.TargetsPath)
    $sanitized['GIT_CONFIG_COUNT'] = '0'
    $sanitized['GIT_CONFIG_GLOBAL'] = 'NUL'
    $sanitized['GIT_CONFIG_SYSTEM'] = 'NUL'
    $sanitized['GIT_CONFIG_NOSYSTEM'] = '1'
    $sanitized['GIT_TERMINAL_PROMPT'] = '0'
    $sanitized['GIT_NO_REPLACE_OBJECTS'] = '1'
    $sanitized['GIT_TEMPLATE_DIR'] = 'NUL'
    return $sanitized
}

function Assert-NoReparseAncestors {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Context
    )
    $current = Get-Item -LiteralPath $Path -Force
    while ($null -ne $current) {
        if (($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Context traverses a reparse point: $($current.FullName)"
        }
        $current = if ($current -is [IO.FileInfo]) {
            $current.Directory
        }
        else {
            $current.Parent
        }
    }
}

function Assert-NoReparseTree {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Context
    )
    foreach ($item in @((Get-Item -LiteralPath $Root -Force)) + @(Get-ChildItem -LiteralPath $Root -Recurse -Force)) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "$Context contains a reparse point: $($item.FullName)"
        }
    }
}

function Get-CMakeInvokerRegistryProgramFilesContract {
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
                if (-not (Test-CMakeInvokerIsSameOrDescendant -Candidate $pair[0] -Root $pair[1])) {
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

function Get-CMakeInvokerTrustedProgramFilesRoots {
    $contract = Get-CMakeInvokerRegistryProgramFilesContract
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

function Assert-CMakeInvokerTrustedSecurityDescriptor {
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

function Assert-CMakeInvokerTrustedParentSecurityDescriptor {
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

function Assert-CMakeInvokerTrustedProgramFilesParentChain {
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
        Assert-CMakeInvokerTrustedParentSecurityDescriptor `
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

function Test-CMakeInvokerIsSameOrDescendant {
    param(
        [Parameter(Mandatory)] [string] $Candidate,
        [Parameter(Mandatory)] [string] $Root
    )

    return $Candidate.Equals($Root, [StringComparison]::OrdinalIgnoreCase) -or
        $Candidate.StartsWith(
            $Root + [IO.Path]::DirectorySeparatorChar,
            [StringComparison]::OrdinalIgnoreCase
        )
}

function Assert-CMakeInvokerTrustedProgramFilesPath {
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
        $TrustedRoots = @(Get-CMakeInvokerTrustedProgramFilesRoots)
    }
    $matchingRoots = [Collections.Generic.List[string]]::new()
    $seenRoots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($rootText in $TrustedRoots) {
        $root = [IO.Path]::GetFullPath($rootText).TrimEnd(
            [IO.Path]::DirectorySeparatorChar,
            [IO.Path]::AltDirectorySeparatorChar
        )
        if ($seenRoots.Add($root) -and
            (Test-CMakeInvokerIsSameOrDescendant -Candidate $resolved -Root $root)) {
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
        Assert-CMakeInvokerTrustedSecurityDescriptor `
            -SecurityDescriptor $rawDescriptor `
            -Context "$Context path component $($current.FullName)"
        if ($current.FullName.Equals($trustedRoot, [StringComparison]::OrdinalIgnoreCase)) {
            Assert-CMakeInvokerTrustedProgramFilesParentChain `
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

function Assert-TrustedCMakeExecutable {
    param([Parameter(Mandatory)] [string] $Path)

    if (-not [IO.Path]::IsPathRooted($Path)) {
        throw "CMakePath must be absolute: $Path"
    }
    $resolved = [IO.Path]::GetFullPath($Path)
    $cmakeSuffix = '\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf) -or
        -not $resolved.EndsWith($cmakeSuffix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "CMakePath is not the reviewed Visual Studio CMake executable: $resolved"
    }
    $installationPath = $resolved.Substring(0, $resolved.Length - $cmakeSuffix.Length)
    if ([string]::IsNullOrWhiteSpace($installationPath) -or
        -not [IO.Path]::IsPathRooted($installationPath)) {
        throw "CMakePath does not contain an absolute Visual Studio installation root: $resolved"
    }
    $trustedRoots = @(Get-CMakeInvokerTrustedProgramFilesRoots)
    [void](Assert-CMakeInvokerTrustedProgramFilesPath `
        -Path $installationPath `
        -Context 'Visual Studio installation inferred from CMakePath' `
        -TrustedRoots $trustedRoots)
    [void](Assert-CMakeInvokerTrustedProgramFilesPath `
        -Path $resolved `
        -Context 'Visual Studio CMake executable' `
        -TrustedRoots $trustedRoots)
    $securityManifest = Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1'
    Assert-NoReparseAncestors -Path $securityManifest -Context 'PowerShell Security module'
    Import-Module -Name $securityManifest -ErrorAction Stop
    $signature = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $resolved
    if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
        $null -eq $signature.SignerCertificate -or
        $signature.SignerCertificate.Subject -notmatch ',\s*O=Microsoft Corporation(?:,|$)') {
        throw "Visual Studio CMake Authenticode validation failed: status=$($signature.Status) subject=$($signature.SignerCertificate.Subject)"
    }
    return $resolved
}

function Get-CMakeInvocationIsolation {
    param([Parameter(Mandatory)] [string[]] $Arguments)

    $phase = ''
    $buildRootText = ''
    if ($Arguments.Count -ge 2 -and $Arguments[0] -ceq '--build') {
        $phase = 'build'
        $buildRootText = $Arguments[1]
    }
    else {
        $buildMarkers = @()
        for ($index = 0; $index -lt $Arguments.Count; $index++) {
            if ($Arguments[$index] -ceq '-B') {
                $buildMarkers += $index
            }
        }
        if ($buildMarkers.Count -ne 1 -or $buildMarkers[0] + 1 -ge $Arguments.Count) {
            throw 'CMake configure arguments must contain exactly one -B build root.'
        }
        $phase = 'configure'
        $buildRootText = $Arguments[$buildMarkers[0] + 1]
    }
    if (-not [IO.Path]::IsPathRooted($buildRootText)) {
        throw "CMake build root must be absolute: $buildRootText"
    }
    $buildRoot = [IO.Path]::GetFullPath($buildRootText)
    if (-not (Test-Path -LiteralPath $buildRoot -PathType Container)) {
        throw "CMake build root is missing: $buildRoot"
    }
    Assert-NoReparseAncestors -Path $buildRoot -Context 'CMake build root'
    $root = Join-Path $buildRoot 'freebuild-tool-isolation'
    $userRoot = Join-Path $root 'msbuild-user'
    $disabledRoot = Join-Path $root 'disabled-directory-build'
    foreach ($directory in @($root, $userRoot, $disabledRoot)) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            throw "CMake isolation directory is missing: $directory"
        }
    }
    Assert-NoReparseTree -Root $root -Context 'CMake isolation tree'
    if (@(Get-ChildItem -LiteralPath $userRoot -Force).Count -ne 0 -or
        @(Get-ChildItem -LiteralPath $disabledRoot -Force).Count -ne 0) {
        throw 'CMake isolation user and disabled-import roots must remain empty.'
    }
    $propsPath = Join-Path $disabledRoot 'Directory.Build.props'
    $targetsPath = Join-Path $disabledRoot 'Directory.Build.targets'
    foreach ($forbiddenFile in @($propsPath, $targetsPath)) {
        if (Test-Path -LiteralPath $forbiddenFile) {
            throw "CMake isolation disabled-import sentinel unexpectedly exists: $forbiddenFile"
        }
    }
    $expectedGlobals = [string]::Join(';', @(
        'ImportDirectoryBuildProps=false',
        'ImportDirectoryBuildTargets=false',
        "DirectoryBuildPropsPath=$propsPath",
        "DirectoryBuildTargetsPath=$targetsPath",
        "UserRootDir=$userRoot"
    ))
    if ($phase -ceq 'configure') {
        $expectedArgument = "-DCMAKE_VS_GLOBALS=$expectedGlobals"
        $globalArguments = @($Arguments | Where-Object {
            $_.StartsWith('-DCMAKE_VS_GLOBALS=', [StringComparison]::Ordinal)
        })
        if ($globalArguments.Count -ne 1 -or $globalArguments[0] -cne $expectedArgument) {
            throw 'CMake configure arguments do not contain the exact MSBuild isolation globals.'
        }
    }
    $tempRoot = Join-Path $root "$phase-temp"
    if (Test-Path -LiteralPath $tempRoot) {
        throw "CMake phase temp root must start absent: $tempRoot"
    }
    [void][IO.Directory]::CreateDirectory($tempRoot)
    Assert-NoReparseAncestors -Path $tempRoot -Context 'CMake phase temp root'
    return [pscustomobject]@{
        Phase = $phase
        BuildRoot = $buildRoot
        Root = $root
        UserRoot = $userRoot
        DisabledRoot = $disabledRoot
        PropsPath = $propsPath
        TargetsPath = $targetsPath
        TempRoot = $tempRoot
    }
}

function Assert-CMakeIsolationStillClean {
    param([Parameter(Mandatory)] $Isolation)
    Assert-NoReparseTree -Root $Isolation.Root -Context 'completed CMake isolation tree'
    if (@(Get-ChildItem -LiteralPath $Isolation.UserRoot -Force).Count -ne 0 -or
        @(Get-ChildItem -LiteralPath $Isolation.DisabledRoot -Force).Count -ne 0 -or
        (Test-Path -LiteralPath $Isolation.PropsPath) -or
        (Test-Path -LiteralPath $Isolation.TargetsPath)) {
        throw 'CMake/MSBuild wrote to a directory reserved for disabled user imports.'
    }
}

$CMakeArguments = @(ConvertFrom-CMakeArgumentPayloadBase64 -ArgumentPayloadBase64 $ArgumentPayloadBase64)

if ($InternalTestMode) {
    if ($MyInvocation.InvocationName -cne '.') {
        throw 'InternalTestMode is available only while dot-sourcing the CMake invoker test contract.'
    }
    return
}
$cmake = Assert-TrustedCMakeExecutable -Path $CMakePath
$isolation = Get-CMakeInvocationIsolation -Arguments $CMakeArguments
$processEnvironment = New-SanitizedCMakeEnvironment `
    -SourceEnvironment ([System.Environment]::GetEnvironmentVariables([System.EnvironmentVariableTarget]::Process)) `
    -Isolation $isolation

$startInfo = [System.Diagnostics.ProcessStartInfo]::new()
$startInfo.FileName = $cmake
$startInfo.WorkingDirectory = $isolation.TempRoot
$startInfo.UseShellExecute = $false
$startInfo.RedirectStandardOutput = $true
$startInfo.RedirectStandardError = $true
$startInfo.Environment.Clear()

foreach ($entry in $processEnvironment.GetEnumerator()) {
    $key = [string]$entry.Key
    if (-not $startInfo.Environment.ContainsKey($key)) {
        $startInfo.Environment[$key] = [string]$entry.Value
    }
}

foreach ($argument in $CMakeArguments) {
    [void]$startInfo.ArgumentList.Add($argument)
}

$process = [System.Diagnostics.Process]::new()
$process.StartInfo = $startInfo
$cmakeExitCode = -1
$processError = $null
try {
    if (-not $process.Start()) {
        throw 'Failed to start CMake.'
    }
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    [Console]::Out.Write($stdoutTask.GetAwaiter().GetResult())
    [Console]::Error.Write($stderrTask.GetAwaiter().GetResult())
    $cmakeExitCode = $process.ExitCode
}
catch {
    $processError = $_
}
finally {
    $process.Dispose()
}
$isolationError = $null
try {
    Assert-CMakeIsolationStillClean -Isolation $isolation
}
catch {
    $isolationError = $_
}
if ($null -ne $processError -and $null -ne $isolationError) {
    throw [AggregateException]::new(
        "CMake invocation failed and the isolation post-audit also failed: $($isolationError.Exception.Message)",
        $processError.Exception
    )
}
if ($null -ne $processError) {
    throw $processError
}
if ($null -ne $isolationError) {
    throw $isolationError
}
exit $cmakeExitCode

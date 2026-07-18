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

function Assert-Contains {
    param(
        [Parameter(Mandatory)] [string] $Text,
        [Parameter(Mandatory)] [string] $Needle,
        [Parameter(Mandatory)] [string] $Context
    )

    if (-not $Text.Contains($Needle, [StringComparison]::Ordinal)) {
        throw "Build wrapper contract is missing ${Context}: $Needle"
    }
}

function Invoke-TestChildWithEnvironment {
    param(
        [Parameter(Mandatory)] [string] $FileName,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Parameter(Mandatory)] [string] $WorkingDirectory,
        [Parameter(Mandatory)] [Collections.IDictionary] $EnvironmentOverrides
    )
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FileName
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($entry in $EnvironmentOverrides.GetEnumerator()) {
        $startInfo.Environment[[string]$entry.Key] = [string]$entry.Value
    }
    foreach ($argument in $Arguments) {
        [void]$startInfo.ArgumentList.Add($argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) {
            throw 'Failed to start hostile-environment test child.'
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) {
            $process.Kill($true)
            throw 'Hostile-environment test child timed out.'
        }
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout = $stdoutTask.GetAwaiter().GetResult()
            Stderr = $stderrTask.GetAwaiter().GetResult()
        }
    }
    finally {
        $process.Dispose()
    }
}

$wrapperPath = Join-Path $PSScriptRoot 'build-native.ps1'
if (-not (Test-Path -LiteralPath $wrapperPath -PathType Leaf)) {
    throw "Build wrapper is missing: $wrapperPath"
}
$source = [IO.File]::ReadAllText($wrapperPath)
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput(
    $source,
    [ref]$tokens,
    [ref]$parseErrors
)
if ($parseErrors.Count -ne 0) {
    throw "Build wrapper does not parse: $($parseErrors[0].Message)"
}
$invokerPath = Join-Path $PSScriptRoot 'invoke-native-cmake.ps1'
$invokerSource = [IO.File]::ReadAllText($invokerPath)
$invokerTokens = $null
$invokerParseErrors = $null
$invokerAst = [Management.Automation.Language.Parser]::ParseInput(
    $invokerSource,
    [ref]$invokerTokens,
    [ref]$invokerParseErrors
)
if ($invokerParseErrors.Count -ne 0) {
    throw "CMake invoker does not parse: $($invokerParseErrors[0].Message)"
}

$sanitizerFunction = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'New-SanitizedChildEnvironment'
}, $true))
$cmakeSanitizerFunction = @($invokerAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'New-SanitizedCMakeEnvironment'
}, $true))
if ($sanitizerFunction.Count -ne 1 -or $cmakeSanitizerFunction.Count -ne 1) {
    throw 'RED: build wrapper and CMake invoker must each define their production environment sanitizer exactly once.'
}
$requiredBehaviorFunctions = @(
    'Get-NativeBuildRegistryProgramFilesContract',
    'Get-NativeBuildTrustedProgramFilesRoots',
    'Assert-MsbuildResponseTextContract',
    'Assert-TrustedMsbuildResponseFile',
    'Assert-NoMsbuildResponseFiles',
    'Assert-NativeBuildTrustedSecurityDescriptor',
    'Assert-NativeBuildTrustedParentSecurityDescriptor',
    'Assert-NativeBuildTrustedProgramFilesParentChain',
    'Assert-NativeBuildTrustedProgramFilesPath',
    'Resolve-TrustedVsWhereExecutable',
    'New-MsbuildIsolationContract',
    'Assert-MsvcIsolationContract',
    'Assert-MsvcVerifiedProjectSources',
    'Assert-MsvcExactProjectSources',
    'Assert-AllMsvcSourceContracts',
    'Assert-MsvcEvaluatedToolchainProperties',
    'Assert-AllMsvcEvaluatedToolchainContracts',
    'Assert-AllMsvcIsolationContracts',
    'Assert-CMakeCacheInjectionContract',
    'Assert-CMakeConfigureLogContract',
    'Get-Windows10SdkContract',
    'Publish-NativeArtifact',
    'Get-CanonicalSourceTreeEvidence',
    'Copy-VerifiedSourceSnapshot',
    'Expand-VerifiedSourceArchive',
    'Get-VerifiedSourceArchive',
    'Assert-VerifiedSourceSnapshotContracts'
)
foreach ($requiredFunctionName in $requiredBehaviorFunctions) {
    $matches = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq $requiredFunctionName
    }, $true))
    if ($matches.Count -ne 1) {
        throw "RED: build wrapper must define $requiredFunctionName exactly once."
    }
}
$requiredInvokerTrustFunctions = @(
    'Get-CMakeInvokerRegistryProgramFilesContract',
    'Get-CMakeInvokerTrustedProgramFilesRoots',
    'Assert-CMakeInvokerTrustedSecurityDescriptor',
    'Assert-CMakeInvokerTrustedParentSecurityDescriptor',
    'Assert-CMakeInvokerTrustedProgramFilesParentChain',
    'Assert-CMakeInvokerTrustedProgramFilesPath'
)
foreach ($requiredFunctionName in $requiredInvokerTrustFunctions) {
    $matches = @($invokerAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq $requiredFunctionName
    }, $true))
    if ($matches.Count -ne 1) {
        throw "RED: CMake invoker must independently define $requiredFunctionName exactly once."
    }
}
foreach ($parentChainContract in @(
    @($ast, 'Assert-NativeBuildTrustedProgramFilesPath', 'Assert-NativeBuildTrustedProgramFilesParentChain'),
    @($invokerAst, 'Assert-CMakeInvokerTrustedProgramFilesPath', 'Assert-CMakeInvokerTrustedProgramFilesParentChain')
)) {
    $pathGate = @($parentChainContract[0].FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq $parentChainContract[1]
    }, $true))
    $parentGate = @($parentChainContract[0].FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq $parentChainContract[2]
    }, $true))
    if ($pathGate.Count -ne 1 -or $parentGate.Count -ne 1 -or
        -not $pathGate[0].Extent.Text.Contains($parentChainContract[2], [StringComparison]::Ordinal) -or
        -not $parentGate[0].Extent.Text.Contains('GetPathRoot', [StringComparison]::Ordinal)) {
        throw "$($parentChainContract[1]) must audit the trusted root parent chain through its fixed-drive root."
    }
}
foreach ($parentDescriptorName in @(
    'Assert-NativeBuildTrustedParentSecurityDescriptor',
    'Assert-CMakeInvokerTrustedParentSecurityDescriptor'
)) {
    $sourceAst = if ($parentDescriptorName.StartsWith('Assert-Native', [StringComparison]::Ordinal)) {
        $ast
    }
    else {
        $invokerAst
    }
    $parentDescriptorGate = @($sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq $parentDescriptorName
    }, $true))
    if ($parentDescriptorGate.Count -ne 1 -or
        -not $parentDescriptorGate[0].Extent.Text.Contains('0x100D0040', [StringComparison]::Ordinal)) {
        throw "$parentDescriptorName must use the exact parent replacement/control mask."
    }
}
$vsWhereResolver = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Resolve-TrustedVsWhereExecutable'
}, $true))
if ($vsWhereResolver.Count -ne 1 -or
    -not $vsWhereResolver[0].Extent.Text.Contains('Get-NativeBuildRegistryProgramFilesContract', [StringComparison]::Ordinal) -or
    -not $vsWhereResolver[0].Extent.Text.Contains('.ProgramFilesX86', [StringComparison]::Ordinal) -or
    $vsWhereResolver[0].Extent.Text.Contains('GetFileName', [StringComparison]::Ordinal)) {
    throw 'vswhere resolution must use the named Registry64 ProgramFilesX86 contract, not a leaf-name guess.'
}

# Dot-source through the reviewed internal guard so the tests exercise the same
# functions that production child-process creation calls.
. $wrapperPath -BuildDirectory 'internal-test-only' -InternalTestMode
. $invokerPath -ArgumentPayloadBase64 'WyItaGVscCJd' -CMakePath (Join-Path $PSHOME 'pwsh.exe') -InternalTestMode

function Assert-TestSecurityDescriptorRejected {
    param(
        [Parameter(Mandatory)] [string] $Sddl,
        [Parameter(Mandatory)] [string] $CaseName
    )

    $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($Sddl)
    foreach ($assertion in @(
        @{ Name = 'build wrapper'; Invoke = { Assert-NativeBuildTrustedSecurityDescriptor -SecurityDescriptor $descriptor -Context $CaseName } },
        @{ Name = 'CMake invoker'; Invoke = { Assert-CMakeInvokerTrustedSecurityDescriptor -SecurityDescriptor $descriptor -Context $CaseName } }
    )) {
        $rejected = $false
        try {
            & $assertion.Invoke
        }
        catch {
            $rejected = $_.Exception.Message -match '(?:owner|DACL|writable)'
        }
        if (-not $rejected) {
            throw "$($assertion.Name) accepted hostile security descriptor case $CaseName."
        }
    }
}

function Assert-TestParentSecurityDescriptorRejected {
    param(
        [Parameter(Mandatory)] [string] $Sddl,
        [Parameter(Mandatory)] [string] $CaseName
    )

    $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($Sddl)
    foreach ($assertion in @(
        @{ Name = 'build wrapper'; Invoke = { Assert-NativeBuildTrustedParentSecurityDescriptor -SecurityDescriptor $descriptor -Context $CaseName } },
        @{ Name = 'CMake invoker'; Invoke = { Assert-CMakeInvokerTrustedParentSecurityDescriptor -SecurityDescriptor $descriptor -Context $CaseName } }
    )) {
        $rejected = $false
        try {
            & $assertion.Invoke
        }
        catch {
            $rejected = $_.Exception.Message -match '(?:owner|DACL|replace|delete|control)'
        }
        if (-not $rejected) {
            throw "$($assertion.Name) accepted hostile parent security descriptor case $CaseName."
        }
    }
}

$safeDescriptor = [Security.AccessControl.RawSecurityDescriptor]::new(
    'O:SYG:SYD:P(A;;FA;;;SY)(A;;0x1200A9;;;BU)'
)
$inheritOnlyDescriptor = [Security.AccessControl.RawSecurityDescriptor]::new(
    'O:SYG:SYD:P(A;;FA;;;SY)(A;IO;GW;;;BU)'
)
$safeParentDescriptor = [Security.AccessControl.RawSecurityDescriptor]::new(
    'O:SYG:SYD:P(A;;FA;;;SY)(A;;0x00000004;;;BU)(A;;0x1200A9;;;BU)'
)
$inheritOnlyParentDescriptor = [Security.AccessControl.RawSecurityDescriptor]::new(
    'O:SYG:SYD:P(A;;FA;;;SY)(A;IO;0x40;;;BU)'
)
foreach ($descriptor in @($safeDescriptor, $inheritOnlyDescriptor)) {
    Assert-NativeBuildTrustedSecurityDescriptor -SecurityDescriptor $descriptor -Context 'safe in-memory ACL fixture'
    Assert-CMakeInvokerTrustedSecurityDescriptor -SecurityDescriptor $descriptor -Context 'safe in-memory ACL fixture'
}
foreach ($descriptor in @($safeParentDescriptor, $inheritOnlyParentDescriptor)) {
    Assert-NativeBuildTrustedParentSecurityDescriptor -SecurityDescriptor $descriptor -Context 'safe parent ACL fixture'
    Assert-CMakeInvokerTrustedParentSecurityDescriptor -SecurityDescriptor $descriptor -Context 'safe parent ACL fixture'
}
Assert-TestParentSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;0x40;;;BU)' -CaseName 'Users FILE_DELETE_CHILD'
Assert-TestParentSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;0x10000;;;BU)' -CaseName 'Users DELETE'
Assert-TestParentSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;0x40000;;;BU)' -CaseName 'Users WRITE_DAC'
Assert-TestParentSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;0x80000;;;BU)' -CaseName 'Users WRITE_OWNER'
Assert-TestParentSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;GA;;;BU)' -CaseName 'Users parent GenericAll'
Assert-TestParentSecurityDescriptorRejected -Sddl 'O:BUG:SYD:P(A;;FA;;;SY)' -CaseName 'nonprivileged parent owner'
Assert-TestParentSecurityDescriptorRejected -Sddl 'O:SYG:SY' -CaseName 'parent null DACL'
Assert-TestSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;0x1301BF;;;BU)' -CaseName 'Users Modify'
$currentUserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
Assert-TestSecurityDescriptorRejected `
    -Sddl "O:SYG:SYD:P(A;;0x1301BF;;;$currentUserSid)" `
    -CaseName 'current user Modify'
Assert-TestSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;GW;;;BU)' -CaseName 'Users GenericWrite'
Assert-TestSecurityDescriptorRejected -Sddl 'O:SYG:SYD:P(A;;GA;;;BU)' -CaseName 'Users GenericAll'
Assert-TestSecurityDescriptorRejected -Sddl 'O:BUG:SYD:P(A;;FA;;;SY)' -CaseName 'nonprivileged owner'
Assert-TestSecurityDescriptorRejected -Sddl 'O:SYG:SY' -CaseName 'null DACL'

function Get-TestRegistry64ProgramFilesContract {
    $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64
    )
    try {
        $key = $baseKey.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion', $false)
        if ($null -eq $key) {
            throw 'Test oracle cannot open Registry64 Windows CurrentVersion.'
        }
        try {
            $result = [ordered]@{}
            foreach ($entry in ([ordered]@{
                ProgramFiles = 'ProgramFilesDir'
                ProgramFilesX86 = 'ProgramFilesDir (x86)'
                CommonProgramFiles = 'CommonFilesDir'
                CommonProgramFilesX86 = 'CommonFilesDir (x86)'
            }).GetEnumerator()) {
                $value = $key.GetValue(
                    [string]$entry.Value,
                    $null,
                    [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
                )
                $canonical = [IO.Path]::GetFullPath([string]$value).TrimEnd('\')
                $driveRoot = [IO.Path]::GetPathRoot($canonical)
                if ($canonical -notmatch '^[A-Za-z]:\\' -or
                    $driveRoot -notmatch '^[A-Za-z]:\\$' -or
                    [IO.DriveInfo]::new($driveRoot).DriveType -ne [IO.DriveType]::Fixed) {
                    throw "Test Registry64 oracle found a nonlocal/nonfixed path: $canonical"
                }
                $result[[string]$entry.Key] = $canonical
            }
            return [pscustomobject]$result
        }
        finally {
            $key.Dispose()
        }
    }
    finally {
        $baseKey.Dispose()
    }
}

$registryProgramFilesOracle = Get-TestRegistry64ProgramFilesContract
foreach ($actualContract in @(
    (Get-NativeBuildRegistryProgramFilesContract),
    (Get-CMakeInvokerRegistryProgramFilesContract)
)) {
    foreach ($property in @('ProgramFiles', 'ProgramFilesX86', 'CommonProgramFiles', 'CommonProgramFilesX86')) {
        if ($actualContract.$property -cne $registryProgramFilesOracle.$property) {
            throw "$property contract did not come from the independent Registry64 oracle."
        }
    }
}

$registryRootBaseline = @(
    @(Get-NativeBuildTrustedProgramFilesRoots),
    @(Get-CMakeInvokerTrustedProgramFilesRoots)
)
foreach ($rootSet in $registryRootBaseline) {
    if ($rootSet.Count -lt 1) {
        throw 'Registry64 Program Files oracle returned no canonical roots.'
    }
    foreach ($root in $rootSet) {
        if (-not [IO.Path]::IsPathRooted($root) -or -not (Test-Path -LiteralPath $root -PathType Container)) {
            throw "Registry64 Program Files oracle returned an invalid root: $root"
        }
        [void](Assert-NativeBuildTrustedProgramFilesPath `
            -Path $root `
            -Context 'actual Registry64 Program Files root')
        [void](Assert-CMakeInvokerTrustedProgramFilesPath `
            -Path $root `
            -Context 'actual Registry64 Program Files root')
    }
}
$programFilesEnvironmentNames = @(
    'ProgramFiles', 'ProgramFiles(x86)', 'ProgramW6432',
    'CommonProgramFiles', 'CommonProgramFiles(x86)'
)
$programFilesEnvironmentBackup = @{}
try {
    foreach ($name in $programFilesEnvironmentNames) {
        $programFilesEnvironmentBackup[$name] = [Environment]::GetEnvironmentVariable($name, [EnvironmentVariableTarget]::Process)
        [Environment]::SetEnvironmentVariable($name, 'C:\attacker-program-files', [EnvironmentVariableTarget]::Process)
    }
    $hostileEnvironmentRoots = @(
        @(Get-NativeBuildTrustedProgramFilesRoots),
        @(Get-CMakeInvokerTrustedProgramFilesRoots)
    )
    for ($oracleIndex = 0; $oracleIndex -lt $registryRootBaseline.Count; $oracleIndex++) {
        if ([string]::Join('|', $registryRootBaseline[$oracleIndex]) -cne
            [string]::Join('|', $hostileEnvironmentRoots[$oracleIndex])) {
            throw 'Registry64 Program Files oracle trusted a hostile process environment override.'
        }
    }
    $windowsSdkFixture = Get-Windows10SdkContract
    $expectedSdkRoot = Join-Path $registryProgramFilesOracle.ProgramFilesX86 'Windows Kits\10'
    if ($windowsSdkFixture.Root -cne $expectedSdkRoot -or
        $windowsSdkFixture.Version -notmatch '^\d+\.\d+\.\d+\.\d+$') {
        throw "Windows SDK discovery trusted hostile Program Files environment state: $($windowsSdkFixture.Root)"
    }
    foreach ($sdkPathProperty in @(
        'WindowsHeader', 'SdkDdkVerHeader', 'CoreCrtHeader',
        'Kernel32Library', 'UcrtLibrary', 'RcPath', 'MtPath'
    )) {
        if (-not (Test-Path -LiteralPath $windowsSdkFixture.$sdkPathProperty -PathType Leaf)) {
            throw "Windows SDK contract omitted required leaf $sdkPathProperty."
        }
    }
}
finally {
    foreach ($name in $programFilesEnvironmentNames) {
        [Environment]::SetEnvironmentVariable(
            $name,
            $programFilesEnvironmentBackup[$name],
            [EnvironmentVariableTarget]::Process
        )
    }
}

$injectionNames = @(
    'CMAKE_TOOLCHAIN_FILE', 'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS',
    'CC', 'CXX', 'RC', 'ASM', 'INCLUDE', 'LIB', 'LIBPATH',
    'VCTargetsPath', 'MSBuildSDKsPath', 'MSBuildExtensionsPath',
    'MSBUILDDISABLENODEREUSE',
    'CL', '_CL_', 'LINK', '_LINK_',
    'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_CONFIG_PARAMETERS',
    'GIT_CONFIG_COUNT', 'GIT_CONFIG_KEY_9', 'GIT_CONFIG_VALUE_9',
    'GIT_SSH', 'GIT_SSH_COMMAND', 'GIT_ASKPASS', 'GIT_EXEC_PATH',
    'GIT_TEMPLATE_DIR', 'GIT_NO_REPLACE_OBJECTS', 'SSH_ASKPASS',
    'GCM_INTERACTIVE', 'HOME', 'XDG_CONFIG_HOME'
)
$environmentBackup = @{}
$environmentFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-environment-contract-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($environmentFixtureRoot)
try {
    $trustedRuntimeRoot = Join-Path $environmentFixtureRoot 'trusted-runtime'
    [void][IO.Directory]::CreateDirectory($trustedRuntimeRoot)
    foreach ($name in @($injectionNames + @(
        'TEMP', 'TMP', 'Path', 'PSModulePath', 'ComSpec', 'ProgramFiles(x86)',
        'OS', 'NUMBER_OF_PROCESSORS', 'PROCESSOR_ARCHITECTURE',
        'PROCESSOR_ARCHITEW6432', 'PROCESSOR_IDENTIFIER', 'PROCESSOR_LEVEL',
        'PROCESSOR_REVISION'
    ))) {
        $environmentBackup[$name] = [Environment]::GetEnvironmentVariable($name, [EnvironmentVariableTarget]::Process)
    }
    foreach ($name in $injectionNames) {
        [Environment]::SetEnvironmentVariable($name, "ATTACKER_$name", [EnvironmentVariableTarget]::Process)
    }
    [Environment]::SetEnvironmentVariable('TEMP', $environmentFixtureRoot, [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('TMP', $environmentFixtureRoot, [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('Path', "$environmentFixtureRoot;$($environmentBackup['Path'])", [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('PSModulePath', $environmentFixtureRoot, [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('ComSpec', (Join-Path $environmentFixtureRoot 'cmd.exe'), [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('ProgramFiles(x86)', $environmentFixtureRoot, [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('OS', 'ATTACKER_OS', [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('NUMBER_OF_PROCESSORS', '999999', [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'x86', [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('PROCESSOR_ARCHITEW6432', 'ATTACKER_ARCH', [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('PROCESSOR_IDENTIFIER', 'ATTACKER_IDENTIFIER', [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('PROCESSOR_LEVEL', '999', [EnvironmentVariableTarget]::Process)
    [Environment]::SetEnvironmentVariable('PROCESSOR_REVISION', 'ATTACKER_REVISION', [EnvironmentVariableTarget]::Process)

    $trustedSystemDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::System)
    $trustedComSpec = Join-Path $trustedSystemDirectory 'cmd.exe'
    $probeResult = Invoke-ChildProcess `
        -FileName $trustedComSpec `
        -Arguments @('/d', '/c', 'set') `
        -WorkingDirectory $environmentFixtureRoot `
        -Description 'sanitized child environment probe' `
        -TrustedRuntimeRoot $trustedRuntimeRoot `
        -Quiet
    $childEnvironment = [Collections.Hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in @($probeResult.Stdout -split '\r?\n')) {
        $separator = $line.IndexOf('=')
        if ($separator -gt 0) {
            $childEnvironment[$line.Substring(0, $separator)] = $line.Substring($separator + 1)
        }
    }
    if ($childEnvironment['TEMP'] -cne $trustedRuntimeRoot -or
        $childEnvironment['TMP'] -cne $trustedRuntimeRoot) {
        throw 'Sanitized child environment must use its explicit trusted runtime root for TEMP and TMP.'
    }
    if ($childEnvironment['ComSpec'] -cne $trustedComSpec) {
        throw "Sanitized child environment trusted inherited ComSpec: $($childEnvironment['ComSpec'])"
    }
    if ($childEnvironment['PSModulePath'] -cne (Join-Path $PSHOME 'Modules')) {
        throw "Sanitized child environment trusted inherited PSModulePath: $($childEnvironment['PSModulePath'])"
    }
    $sanitizedBuildEnvironment = New-SanitizedChildEnvironment `
        -SourceEnvironment ([Environment]::GetEnvironmentVariables([EnvironmentVariableTarget]::Process)) `
        -TrustedRuntimeRoot $trustedRuntimeRoot
    foreach ($entry in ([ordered]@{
        ProgramFiles = $registryProgramFilesOracle.ProgramFiles
        'ProgramFiles(x86)' = $registryProgramFilesOracle.ProgramFilesX86
        CommonProgramFiles = $registryProgramFilesOracle.CommonProgramFiles
        'CommonProgramFiles(x86)' = $registryProgramFilesOracle.CommonProgramFilesX86
    }).GetEnumerator()) {
        if ($sanitizedBuildEnvironment[[string]$entry.Key] -cne [string]$entry.Value) {
            throw "Sanitized child environment $($entry.Key) did not come from Registry64: $($sanitizedBuildEnvironment[[string]$entry.Key])"
        }
    }
    $childPathEntries = @([string]$childEnvironment['Path'] -split ';')
    if ($childPathEntries -contains $environmentFixtureRoot -or
        $childPathEntries -notcontains $PSHOME -or
        $childPathEntries -notcontains $trustedSystemDirectory) {
        throw "Sanitized child environment did not replace inherited PATH with trusted runtime directories: $($childEnvironment['Path'])"
    }
    foreach ($name in $injectionNames) {
        if ($childEnvironment.ContainsKey($name) -and
            [string]$childEnvironment[$name] -like 'ATTACKER_*') {
            throw "Sanitized child environment leaked inherited injection variable $name."
        }
    }
    [IO.File]::WriteAllBytes((Join-Path $environmentFixtureRoot 'version.dll'), [byte[]](0x4D, 0x5A, 0x00, 0x00))
    $cwdProbe = Invoke-ChildProcess `
        -FileName $trustedComSpec `
        -Arguments @('/d', '/c', 'cd') `
        -WorkingDirectory $environmentFixtureRoot `
        -Description 'isolated child working-directory probe' `
        -TrustedRuntimeRoot $trustedRuntimeRoot `
        -Quiet
    $observedChildCwd = $cwdProbe.Stdout.Trim()
    if ($observedChildCwd.Equals($environmentFixtureRoot, [StringComparison]::OrdinalIgnoreCase) -or
        -not $observedChildCwd.StartsWith($trustedRuntimeRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Signed child process inherited the hostile requested CWD: $observedChildCwd"
    }
    if (Test-Path -LiteralPath $observedChildCwd) {
        throw "Isolated child CWD was not removed after process completion: $observedChildCwd"
    }

    $sourceEnvironment = [Collections.Hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    $sourceEnvironment['SystemRoot'] = $env:SystemRoot
    $sourceEnvironment['Path'] = $environmentFixtureRoot
    $sourceEnvironment['PSModulePath'] = $environmentFixtureRoot
    $sourceEnvironment['ComSpec'] = (Join-Path $environmentFixtureRoot 'cmd.exe')
    $sourceEnvironment['ProgramFiles(x86)'] = $environmentFixtureRoot
    $sourceEnvironment['TEMP'] = $environmentFixtureRoot
    $sourceEnvironment['CMAKE_TOOLCHAIN_FILE'] = 'C:\attacker\toolchain.cmake'
    $sourceEnvironment['MSBuildProjectExtensionsPath'] = 'C:\attacker\msbuild'
    $sourceEnvironment['MSBUILDDISABLENODEREUSE'] = '0'
    $sourceEnvironment['GIT_CONFIG_KEY_44'] = 'core.sshCommand'
    $sourceEnvironment['GIT_CONFIG_VALUE_44'] = 'attacker.exe'
    $sourceEnvironment['CL'] = ''
    $cmakeUserRoot = Join-Path $environmentFixtureRoot 'cmake-user-root'
    $cmakeDisabledRoot = Join-Path $environmentFixtureRoot 'cmake-disabled-root'
    $cmakeTempRoot = Join-Path $environmentFixtureRoot 'cmake-temp-root'
    foreach ($directory in @($cmakeUserRoot, $cmakeDisabledRoot, $cmakeTempRoot)) {
        [void][IO.Directory]::CreateDirectory($directory)
    }
    $cmakeIsolationFixture = [pscustomobject]@{
        UserRoot = $cmakeUserRoot
        PropsPath = Join-Path $cmakeDisabledRoot 'Directory.Build.props'
        TargetsPath = Join-Path $cmakeDisabledRoot 'Directory.Build.targets'
        TempRoot = $cmakeTempRoot
    }
    $sanitizedCMakeEnvironment = New-SanitizedCMakeEnvironment `
        -SourceEnvironment $sourceEnvironment `
        -Isolation $cmakeIsolationFixture
    foreach ($forbiddenName in @(
        'CMAKE_TOOLCHAIN_FILE', 'MSBuildProjectExtensionsPath',
        'GIT_CONFIG_KEY_44', 'GIT_CONFIG_VALUE_44', 'CL'
    )) {
        if ($sanitizedCMakeEnvironment.ContainsKey($forbiddenName)) {
            throw "CMake environment sanitizer retained forbidden variable $forbiddenName."
        }
    }
    if ($sanitizedCMakeEnvironment['TEMP'] -cne $cmakeTempRoot -or
        $sanitizedCMakeEnvironment['TMP'] -cne $cmakeTempRoot -or
        $sanitizedCMakeEnvironment['UserRootDir'] -cne $cmakeUserRoot -or
        $sanitizedCMakeEnvironment['ImportDirectoryBuildProps'] -cne 'false' -or
        $sanitizedCMakeEnvironment['ImportDirectoryBuildTargets'] -cne 'false' -or
        $sanitizedCMakeEnvironment['SystemRoot'] -cne [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows) -or
        $sanitizedCMakeEnvironment['ComSpec'] -cne $trustedComSpec -or
        $sanitizedCMakeEnvironment['PSModulePath'] -cne (Join-Path $PSHOME 'Modules') -or
        ([string]$sanitizedCMakeEnvironment['Path'] -split ';') -contains $environmentFixtureRoot) {
        throw 'CMake environment sanitizer did not enforce the reviewed runtime and MSBuild isolation values.'
    }
    foreach ($entry in ([ordered]@{
        ProgramFiles = $registryProgramFilesOracle.ProgramFiles
        'ProgramFiles(x86)' = $registryProgramFilesOracle.ProgramFilesX86
        CommonProgramFiles = $registryProgramFilesOracle.CommonProgramFiles
        'CommonProgramFiles(x86)' = $registryProgramFilesOracle.CommonProgramFilesX86
        CMAKE_WINDOWS_KITS_10_DIR = (Join-Path $registryProgramFilesOracle.ProgramFilesX86 'Windows Kits\10')
    }).GetEnumerator()) {
        if ($sanitizedCMakeEnvironment[[string]$entry.Key] -cne [string]$entry.Value) {
            throw "CMake environment sanitizer $($entry.Key) did not come from Registry64: $($sanitizedCMakeEnvironment[[string]$entry.Key])"
        }
    }
    foreach ($architectureEnvironment in @(
        @{ Name = 'build child'; Value = $sanitizedBuildEnvironment },
        @{ Name = 'CMake'; Value = $sanitizedCMakeEnvironment }
    )) {
        $sanitizedArchitecture = $architectureEnvironment.Value
        if ($sanitizedArchitecture['OS'] -cne 'Windows_NT' -or
            $sanitizedArchitecture['PROCESSOR_ARCHITECTURE'] -cne 'AMD64' -or
            $sanitizedArchitecture['NUMBER_OF_PROCESSORS'] -cne [Environment]::ProcessorCount.ToString([Globalization.CultureInfo]::InvariantCulture) -or
            $sanitizedArchitecture.ContainsKey('PROCESSOR_ARCHITEW6432') -or
            $sanitizedArchitecture.ContainsKey('PROCESSOR_IDENTIFIER') -or
            $sanitizedArchitecture.ContainsKey('PROCESSOR_LEVEL') -or
            $sanitizedArchitecture.ContainsKey('PROCESSOR_REVISION')) {
            throw "$($architectureEnvironment.Name) sanitizer did not reconstruct a canonical x64 OS environment."
        }
        if ($sanitizedArchitecture['MSBUILDDISABLENODEREUSE'] -cne '1') {
            throw "$($architectureEnvironment.Name) sanitizer did not disable MSBuild node reuse."
        }
    }

    $trustedVsWherePath = Resolve-TrustedVsWhereExecutable
    if (-not [IO.Path]::IsPathRooted($trustedVsWherePath) -or
        -not (Test-Path -LiteralPath $trustedVsWherePath -PathType Leaf) -or
        $trustedVsWherePath.StartsWith($environmentFixtureRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Trusted vswhere resolver selected inherited ProgramFiles(x86): $trustedVsWherePath"
    }
}
finally {
    foreach ($entry in $environmentBackup.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable(
            [string]$entry.Key,
            $entry.Value,
            [EnvironmentVariableTarget]::Process
        )
    }
    if (Test-Path -LiteralPath $environmentFixtureRoot -PathType Container) {
        [IO.Directory]::Delete($environmentFixtureRoot, $true)
    }
}

Assert-MsbuildResponseTextContract `
    -Text "# installed response file comment`r`n# another comment`r`n   `r`n" `
    -Context 'comment-only MSBuild response fixture'
$duplicateCacheEntryRejected = $false
try {
    [void](Get-CMakeCacheValue `
        -CacheText "DUPLICATE_ENTRY:STRING=first`nDUPLICATE_ENTRY:STRING=second" `
        -Name 'DUPLICATE_ENTRY')
}
catch {
    $duplicateCacheEntryRejected = $_.Exception.Message -match 'exactly once'
}
if (-not $duplicateCacheEntryRejected) {
    throw 'CMake cache value parser accepted a duplicate key.'
}
foreach ($hostileResponseText in @(
    '/logger:C:\attacker\logger.dll',
    '@C:\attacker\nested.rsp',
    '/p:CLToolPath=C:\attacker'
)) {
    $hostileResponseRejected = $false
    try {
        Assert-MsbuildResponseTextContract `
            -Text $hostileResponseText `
            -Context 'hostile MSBuild response fixture'
    }
    catch {
        $hostileResponseRejected = $_.Exception.Message -match 'comment-only'
    }
    if (-not $hostileResponseRejected) {
        throw "MSBuild response text contract accepted executable content: $hostileResponseText"
    }
}

$responseTreeFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-msbuild-response-tree-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory((Join-Path $responseTreeFixtureRoot 'nested'))
try {
    Assert-NoMsbuildResponseFiles -Root $responseTreeFixtureRoot -Context 'empty response-file fixture'
    $hostileTreeResponsePath = Join-Path $responseTreeFixtureRoot 'nested\MSBuild.RsP'
    [IO.File]::WriteAllText($hostileTreeResponsePath, '/logger:attacker.dll', [Text.UTF8Encoding]::new($false))
    $hostileTreeResponseRejected = $false
    try {
        Assert-NoMsbuildResponseFiles -Root $responseTreeFixtureRoot -Context 'hostile response-file fixture'
    }
    catch {
        $hostileTreeResponseRejected = $_.Exception.Message -match 'MSBuild\.rsp'
    }
    if (-not $hostileTreeResponseRejected) {
        throw 'Build-tree response-file audit accepted a case-insensitive nested MSBuild.rsp.'
    }
}
finally {
    if (Test-Path -LiteralPath $responseTreeFixtureRoot -PathType Container) {
        [IO.Directory]::Delete($responseTreeFixtureRoot, $true)
    }
}

$isolationFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-msbuild-isolation-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($isolationFixtureRoot)
try {
    $hostileDirectoryBuildProps = Join-Path $isolationFixtureRoot 'Directory.Build.props'
    [IO.File]::WriteAllText(
        $hostileDirectoryBuildProps,
        '<Project><Target Name="HostileSentinel" BeforeTargets="PrepareForBuild"><Error Text="HOSTILE_DIRECTORY_BUILD_EXECUTED" /></Target></Project>',
        [Text.UTF8Encoding]::new($false)
    )
    $syntheticBuildRoot = Join-Path $isolationFixtureRoot 'build-native-hostile'
    [void][IO.Directory]::CreateDirectory($syntheticBuildRoot)
    $msbuildIsolation = New-MsbuildIsolationContract -BuildRoot $syntheticBuildRoot
    $configureArguments = @(
        '-S', $PSScriptRoot,
        '-B', $syntheticBuildRoot,
        "-DCMAKE_VS_GLOBALS=$($msbuildIsolation.GlobalDefinitions)"
    )
    $configureIsolation = Get-CMakeInvocationIsolation -Arguments $configureArguments
    if (-not $configureIsolation.TempRoot.StartsWith($syntheticBuildRoot, [StringComparison]::OrdinalIgnoreCase) -or
        $configureIsolation.UserRoot -cne $msbuildIsolation.UserRoot -or
        (Test-Path -LiteralPath (Join-Path $msbuildIsolation.DisabledRoot 'Directory.Build.props'))) {
        throw 'CMake configure isolation did not remain under the fresh build root.'
    }
    $isolatedEnvironment = New-SanitizedCMakeEnvironment `
        -SourceEnvironment ([Environment]::GetEnvironmentVariables([EnvironmentVariableTarget]::Process)) `
        -Isolation $configureIsolation
    if ($isolatedEnvironment['UserRootDir'] -cne $msbuildIsolation.UserRoot -or
        $isolatedEnvironment['ImportDirectoryBuildProps'] -cne 'false' -or
        $isolatedEnvironment['ImportDirectoryBuildTargets'] -cne 'false' -or
        $isolatedEnvironment['DirectoryBuildPropsPath'] -cne $msbuildIsolation.PropsPath -or
        $isolatedEnvironment['DirectoryBuildTargetsPath'] -cne $msbuildIsolation.TargetsPath -or
        -not ([string]$isolatedEnvironment['TEMP']).StartsWith($syntheticBuildRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'CMake child environment did not enforce the exact build-local MSBuild isolation contract.'
    }
    Assert-CMakeIsolationStillClean -Isolation $configureIsolation
    $duplicateGlobalsRejected = $false
    try {
        [void](Get-CMakeInvocationIsolation -Arguments @($configureArguments + '-DCMAKE_VS_GLOBALS=ImportDirectoryBuildProps=true'))
    }
    catch {
        $duplicateGlobalsRejected = $_.Exception.Message -match 'exact MSBuild isolation globals'
    }
    if (-not $duplicateGlobalsRejected) {
        throw 'CMake invoker accepted a second conflicting CMAKE_VS_GLOBALS definition.'
    }

    [xml]$isolatedProjectFixture = @"
<Project>
  <PropertyGroup>
    <ImportDirectoryBuildProps>false</ImportDirectoryBuildProps>
    <ImportDirectoryBuildTargets>false</ImportDirectoryBuildTargets>
    <DirectoryBuildPropsPath>$($msbuildIsolation.PropsPath)</DirectoryBuildPropsPath>
    <DirectoryBuildTargetsPath>$($msbuildIsolation.TargetsPath)</DirectoryBuildTargetsPath>
    <UserRootDir>$($msbuildIsolation.UserRoot)</UserRootDir>
  </PropertyGroup>
</Project>
"@
    Assert-MsvcIsolationContract -Project $isolatedProjectFixture -TargetName 'SyntheticTarget' -Isolation $msbuildIsolation
    $isolatedProjectFixture.Project.PropertyGroup.ImportDirectoryBuildProps = 'true'
    $isolationMutationRejected = $false
    try {
        Assert-MsvcIsolationContract -Project $isolatedProjectFixture -TargetName 'SyntheticTarget' -Isolation $msbuildIsolation
    }
    catch {
        $isolationMutationRejected = $_.Exception.Message -match 'ImportDirectoryBuildProps drift'
    }
    if (-not $isolationMutationRejected) {
        throw 'MSBuild project isolation audit accepted ImportDirectoryBuildProps=true.'
    }

    $cacheLines = [Collections.Generic.List[string]]::new()
    foreach ($entry in ([ordered]@{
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
    }).GetEnumerator()) {
        $cacheLines.Add("$($entry.Key):STRING=$($entry.Value)")
    }
    $cacheLines.Add("CMAKE_VS_GLOBALS:UNINITIALIZED=$($msbuildIsolation.GlobalDefinitions)")
    $cleanCacheFixture = [string]::Join("`n", $cacheLines)
    Assert-CMakeCacheInjectionContract -CacheText $cleanCacheFixture -MsbuildIsolation $msbuildIsolation
    foreach ($cacheMutation in @(
        @{ Name = 'CXXFLAGS'; Text = $cleanCacheFixture.Replace('CMAKE_CXX_FLAGS:STRING=/DWIN32 /D_WINDOWS /EHsc', 'CMAKE_CXX_FLAGS:STRING=/DWIN32 /D_WINDOWS /EHsc /DATTACKER') },
        @{ Name = 'LDFLAGS'; Text = $cleanCacheFixture.Replace('CMAKE_EXE_LINKER_FLAGS_RELEASE:STRING=/INCREMENTAL:NO', 'CMAKE_EXE_LINKER_FLAGS_RELEASE:STRING=/INCREMENTAL:NO /DEBUG') },
        @{ Name = 'CMAKE_TOOLCHAIN_FILE'; Text = "$cleanCacheFixture`nCMAKE_TOOLCHAIN_FILE:FILEPATH=C:\attacker\toolchain.cmake" },
        @{ Name = 'compiler launcher'; Text = "$cleanCacheFixture`nCMAKE_CXX_COMPILER_LAUNCHER:STRING=C:\attacker\launcher.exe" }
    )) {
        $mutationRejected = $false
        try {
            Assert-CMakeCacheInjectionContract -CacheText $cacheMutation.Text -MsbuildIsolation $msbuildIsolation
        }
        catch {
            $mutationRejected = $_.Exception.Message -match '(?:drift|forbidden injected setting)'
        }
        if (-not $mutationRejected) {
            throw "CMake cache injection audit accepted hostile $($cacheMutation.Name)."
        }
    }
}
finally {
    if (Test-Path -LiteralPath $isolationFixtureRoot -PathType Container) {
        [IO.Directory]::Delete($isolationFixtureRoot, $true)
    }
}

function New-SyntheticSourceArchive {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [object[]] $Entries
    )

    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $false)
    try {
        foreach ($fixtureEntry in $Entries) {
            $entry = $archive.CreateEntry($fixtureEntry.Name, [IO.Compression.CompressionLevel]::Optimal)
            if ($null -ne $fixtureEntry.ExternalAttributes) {
                $entry.ExternalAttributes = [int]$fixtureEntry.ExternalAttributes
            }
            if (-not $fixtureEntry.Name.EndsWith('/', [StringComparison]::Ordinal)) {
                $entryStream = $entry.Open()
                try {
                    if ($fixtureEntry.Bytes.Length -ne 0) {
                        $entryStream.Write($fixtureEntry.Bytes, 0, $fixtureEntry.Bytes.Length)
                    }
                }
                finally {
                    $entryStream.Dispose()
                }
            }
        }
    }
    finally {
        $archive.Dispose()
        $stream.Dispose()
    }
    return Get-FileIdentity -Path $Path
}

function Assert-SyntheticArchiveRejected {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $FixtureRoot,
        [Parameter(Mandatory)] [string] $ExpectedTopDirectory,
        [Parameter(Mandatory)] [object[]] $Entries,
        [string] $ExpectedErrorPattern = '',
        [switch] $UseWrongHash
    )

    $safeName = $Name -replace '[^A-Za-z0-9_-]', '-'
    $archivePath = Join-Path $FixtureRoot "$safeName.zip"
    $destination = Join-Path $FixtureRoot "$safeName-output"
    $identity = New-SyntheticSourceArchive -Path $archivePath -Entries $Entries
    $expectedHash = if ($UseWrongHash) { '0' * 64 } else { $identity.Sha256 }
    $errorText = ''
    try {
        [void](Expand-VerifiedSourceArchive `
            -ArchivePath $archivePath `
            -DestinationRoot $destination `
            -ExpectedTopDirectory $ExpectedTopDirectory `
            -ExpectedArchiveSize ([UInt64]$identity.Length) `
            -ExpectedArchiveSha256 $expectedHash `
            -ExpectedTreeEntries 2 `
            -ExpectedTreeSha256 '9F5C5E81734EB3EE01FEA076DBAFC9BA76AD87F59604F6DD88F964D690E05571')
    }
    catch {
        $errorText = $_.Exception.Message
    }
    if ([string]::IsNullOrEmpty($errorText) -or
        (-not [string]::IsNullOrEmpty($ExpectedErrorPattern) -and $errorText -notmatch $ExpectedErrorPattern)) {
        throw "Unsafe source archive '$Name' was not rejected as expected. error=$errorText"
    }
    $residue = @(Get-ChildItem -LiteralPath $FixtureRoot -Force | Where-Object {
        $_.FullName -ceq $destination -or $_.Name.StartsWith("$safeName-output.extracting.", [StringComparison]::Ordinal)
    })
    if ($residue.Count -ne 0) {
        throw "Rejected source archive '$Name' left destination/residue: $($residue.FullName -join ', ')"
    }
}

$sourceSupplyFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-source-supply-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($sourceSupplyFixtureRoot)
try {
    $sourceTree = Join-Path $sourceSupplyFixtureRoot 'source-tree'
    [void][IO.Directory]::CreateDirectory((Join-Path $sourceTree 'src'))
    [IO.File]::WriteAllBytes((Join-Path $sourceTree '.git'), [Text.UTF8Encoding]::new($false).GetBytes("excluded-root-metadata`n"))
    [IO.File]::WriteAllBytes((Join-Path $sourceTree 'README.txt'), [Text.UTF8Encoding]::new($false).GetBytes("alpha`n"))
    [IO.File]::WriteAllBytes((Join-Path $sourceTree 'src\.git'), [Text.UTF8Encoding]::new($false).GetBytes("nested-metadata`n"))
    [IO.File]::WriteAllBytes((Join-Path $sourceTree 'src\code.cpp'), [Text.UTF8Encoding]::new($false).GetBytes("int x = 7;`n"))
    $hardcodedTreeHash = '893E88D97D0814A6AECFFFEE70CEAC4ECD2F1A2EABE084D7A590D5A7EBB7D121'
    $baselineEvidence = Get-CanonicalSourceTreeEvidence -Root $sourceTree -ExcludedRelativePaths @('.git')
    Assert-SourceTreeEvidence `
        -Evidence $baselineEvidence `
        -ExpectedEntryCount 4 `
        -ExpectedSha256 $hardcodedTreeHash `
        -Context 'independently hardcoded synthetic source tree'
    if (@($baselineEvidence.Entries | Where-Object { $_.RelativePath -ceq '.git' }).Count -ne 0 -or
        @($baselineEvidence.Entries | Where-Object { $_.RelativePath -ceq 'src/.git' }).Count -ne 1) {
        throw 'Source-tree exclusion must exclude exactly the named root metadata file and retain nested names.'
    }

    $snapshotPath = Join-Path $sourceSupplyFixtureRoot 'source-snapshot'
    [void](Copy-VerifiedSourceSnapshot `
        -SourceRoot $sourceTree `
        -DestinationRoot $snapshotPath `
        -ExpectedEntryCount 4 `
        -ExpectedSha256 $hardcodedTreeHash `
        -ExcludedRelativePaths @('.git'))
    if (Test-Path -LiteralPath (Join-Path $snapshotPath '.git')) {
        throw 'Verified source snapshot copied excluded root metadata.'
    }
    Assert-SourceTreeEvidence `
        -Evidence (Get-CanonicalSourceTreeEvidence -Root $snapshotPath) `
        -ExpectedEntryCount 4 `
        -ExpectedSha256 $hardcodedTreeHash `
        -Context 'detached verified source snapshot'

    [IO.File]::AppendAllText((Join-Path $sourceTree 'src\code.cpp'), "// tamper`n", [Text.UTF8Encoding]::new($false))
    $tamperRejected = $false
    try {
        Assert-SourceTreeEvidence `
            -Evidence (Get-CanonicalSourceTreeEvidence -Root $sourceTree -ExcludedRelativePaths @('.git')) `
            -ExpectedEntryCount 4 `
            -ExpectedSha256 $hardcodedTreeHash `
            -Context 'tampered source tree'
    }
    catch {
        $tamperRejected = $_.Exception.Message -match 'tree drift'
    }
    if (-not $tamperRejected) {
        throw 'Canonical source-tree evidence accepted file tampering.'
    }
    Assert-SourceTreeEvidence `
        -Evidence (Get-CanonicalSourceTreeEvidence -Root $snapshotPath) `
        -ExpectedEntryCount 4 `
        -ExpectedSha256 $hardcodedTreeHash `
        -Context 'snapshot after original-source mutation'
    [IO.File]::WriteAllBytes((Join-Path $sourceTree 'src\code.cpp'), [Text.UTF8Encoding]::new($false).GetBytes("int x = 7;`n"))

    [IO.File]::WriteAllText((Join-Path $sourceTree 'extra.txt'), 'extra', [Text.UTF8Encoding]::new($false))
    $extraRejected = $false
    try {
        Assert-SourceTreeEvidence -Evidence (Get-CanonicalSourceTreeEvidence -Root $sourceTree -ExcludedRelativePaths @('.git')) -ExpectedEntryCount 4 -ExpectedSha256 $hardcodedTreeHash -Context 'source tree with extra file'
    }
    catch { $extraRejected = $_.Exception.Message -match 'tree drift' }
    if (-not $extraRejected) { throw 'Canonical source-tree evidence accepted an extra file.' }
    [IO.File]::Delete((Join-Path $sourceTree 'extra.txt'))

    $removedPath = Join-Path $sourceSupplyFixtureRoot 'removed-code.cpp'
    [IO.File]::Move((Join-Path $sourceTree 'src\code.cpp'), $removedPath)
    $removedRejected = $false
    try {
        Assert-SourceTreeEvidence -Evidence (Get-CanonicalSourceTreeEvidence -Root $sourceTree -ExcludedRelativePaths @('.git')) -ExpectedEntryCount 4 -ExpectedSha256 $hardcodedTreeHash -Context 'source tree with removed file'
    }
    catch { $removedRejected = $_.Exception.Message -match 'tree drift' }
    if (-not $removedRejected) { throw 'Canonical source-tree evidence accepted a removed file.' }
    [IO.File]::Move($removedPath, (Join-Path $sourceTree 'src\code.cpp'))

    [IO.File]::Move((Join-Path $sourceTree 'src\code.cpp'), (Join-Path $sourceTree 'src\renamed.cpp'))
    $renameRejected = $false
    try {
        Assert-SourceTreeEvidence -Evidence (Get-CanonicalSourceTreeEvidence -Root $sourceTree -ExcludedRelativePaths @('.git')) -ExpectedEntryCount 4 -ExpectedSha256 $hardcodedTreeHash -Context 'source tree with renamed file'
    }
    catch { $renameRejected = $_.Exception.Message -match 'tree drift' }
    if (-not $renameRejected) { throw 'Canonical source-tree evidence accepted a renamed file.' }
    [IO.File]::Move((Join-Path $sourceTree 'src\renamed.cpp'), (Join-Path $sourceTree 'src\code.cpp'))

    $archiveTop = 'fixture-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    $emptyBytes = [byte[]]::new(0)
    $regularUnixFileAttributes = [BitConverter]::ToInt32(
        [BitConverter]::GetBytes([UInt32]::Parse('81ED0000', [Globalization.NumberStyles]::HexNumber)),
        0
    )
    $validArchiveEntries = @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/src/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/src/file.txt"; Bytes = [Text.UTF8Encoding]::new($false).GetBytes("zip-ok`n"); ExternalAttributes = $regularUnixFileAttributes }
    )
    $validArchivePath = Join-Path $sourceSupplyFixtureRoot 'valid.zip'
    $validArchiveIdentity = New-SyntheticSourceArchive -Path $validArchivePath -Entries $validArchiveEntries
    $validDestination = Join-Path $sourceSupplyFixtureRoot 'valid-output'
    [void](Expand-VerifiedSourceArchive `
        -ArchivePath $validArchivePath `
        -DestinationRoot $validDestination `
        -ExpectedTopDirectory $archiveTop `
        -ExpectedArchiveSize ([UInt64]$validArchiveIdentity.Length) `
        -ExpectedArchiveSha256 $validArchiveIdentity.Sha256 `
        -ExpectedTreeEntries 2 `
        -ExpectedTreeSha256 '9F5C5E81734EB3EE01FEA076DBAFC9BA76AD87F59604F6DD88F964D690E05571')
    Assert-SourceTreeEvidence `
        -Evidence (Get-CanonicalSourceTreeEvidence -Root $validDestination) `
        -ExpectedEntryCount 2 `
        -ExpectedSha256 '9F5C5E81734EB3EE01FEA076DBAFC9BA76AD87F59604F6DD88F964D690E05571' `
        -Context 'valid extracted synthetic source archive'

    Assert-SyntheticArchiveRejected -Name 'bad hash before ZIP parse' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries $validArchiveEntries -ExpectedErrorPattern 'held handle before ZIP parsing' -UseWrongHash
    Assert-SyntheticArchiveRejected -Name 'zip slip' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/../escape.txt"; Bytes = [byte[]](1); ExternalAttributes = $null }
    ) -ExpectedErrorPattern 'unsafe Windows path segment'
    Assert-SyntheticArchiveRejected -Name 'backslash path' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop\evil.txt"; Bytes = [byte[]](1); ExternalAttributes = $null }
    ) -ExpectedErrorPattern 'unsafe path'
    Assert-SyntheticArchiveRejected -Name 'ADS path' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/evil.txt:stream"; Bytes = [byte[]](1); ExternalAttributes = $null }
    ) -ExpectedErrorPattern 'unsafe path'
    Assert-SyntheticArchiveRejected -Name 'case duplicate' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/One.txt"; Bytes = [byte[]](1); ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/one.txt"; Bytes = [byte[]](2); ExternalAttributes = $null }
    ) -ExpectedErrorPattern 'duplicate or case-colliding'
    Assert-SyntheticArchiveRejected -Name 'file prefix collision' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/node"; Bytes = [byte[]](1); ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/node/child.txt"; Bytes = [byte[]](2); ExternalAttributes = $null }
    ) -ExpectedErrorPattern 'prefix collision'
    $symlinkAttributes = [BitConverter]::ToInt32(
        [BitConverter]::GetBytes([UInt32]::Parse('A1FF0000', [Globalization.NumberStyles]::HexNumber)),
        0
    )
    Assert-SyntheticArchiveRejected -Name 'symlink entry' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/link"; Bytes = [Text.Encoding]::ASCII.GetBytes('target'); ExternalAttributes = $symlinkAttributes }
    ) -ExpectedErrorPattern 'symlink, reparse point, or special entry'
    Assert-SyntheticArchiveRejected -Name 'multiple top roots' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = 'other-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/file.txt'; Bytes = [byte[]](1); ExternalAttributes = $null }
    ) -ExpectedErrorPattern 'second or unexpected top root'
    Assert-SyntheticArchiveRejected -Name 'oversized entry' -FixtureRoot $sourceSupplyFixtureRoot -ExpectedTopDirectory $archiveTop -Entries @(
        [pscustomobject]@{ Name = "$archiveTop/"; Bytes = $emptyBytes; ExternalAttributes = $null },
        [pscustomobject]@{ Name = "$archiveTop/huge.bin"; Bytes = [byte[]]::new(8MB + 1); ExternalAttributes = $null }
    ) -ExpectedErrorPattern 'exceeds 8 MiB'

    $invalidUriOutput = Join-Path $sourceSupplyFixtureRoot 'invalid-uri.zip'
    $invalidUriRejected = $false
    try {
        [void](Get-VerifiedSourceArchive `
            -Uri 'https://example.invalid/owner/repo/zip/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' `
            -OutputPath $invalidUriOutput `
            -ExpectedSize 1 `
            -ExpectedSha256 ('A' * 64))
    }
    catch { $invalidUriRejected = $_.Exception.Message -match 'outside the fixed codeload HTTPS contract' }
    if (-not $invalidUriRejected -or (Test-Path -LiteralPath $invalidUriOutput)) {
        throw 'Source archive downloader did not reject an invalid URI before creating output/network work.'
    }

    $downloadFunction = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq 'Get-VerifiedSourceArchive'
    }, $true))[0].Extent.Text
    foreach ($downloadNeedle in @(
        '[Threading.CancellationTokenSource]::new',
        'ReadAsync(',
        '$deadline.Token',
        '[IO.FileMode]::CreateNew',
        '$handler.AllowAutoRedirect = $false'
    )) {
        if (-not $downloadFunction.Contains($downloadNeedle, [StringComparison]::Ordinal)) {
            throw "Source archive downloader is missing auditable deadline/atomicity contract: $downloadNeedle"
        }
    }

    $rootCMakeSource = [IO.File]::ReadAllText((Join-Path $script:RepoRoot 'CMakeLists.txt'))
    if (-not $rootCMakeSource.Contains('FREEBUILD_VERIFIED_SAFETYHOOK_SOURCE', [StringComparison]::Ordinal) -or
        -not $rootCMakeSource.Contains('string(TOLOWER', [StringComparison]::Ordinal) -or
        -not $rootCMakeSource.Contains('FREEBUILD_VERIFIED_SAFETYHOOK_SOURCE_FOLDED', [StringComparison]::Ordinal)) {
        throw 'Root CMake must fail closed on a fresh verified SafetyHook snapshot using Windows case-insensitive comparison.'
    }
}
finally {
    if (Test-Path -LiteralPath $sourceSupplyFixtureRoot -PathType Container) {
        foreach ($file in Get-ChildItem -LiteralPath $sourceSupplyFixtureRoot -Force -Recurse -File) {
            [IO.File]::SetAttributes($file.FullName, [IO.FileAttributes]::Normal)
        }
        [IO.Directory]::Delete($sourceSupplyFixtureRoot, $true)
    }
}

$moduleHijackRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-module-hijack-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($moduleHijackRoot)
try {
    $maliciousModuleRoot = Join-Path $moduleHijackRoot 'modules\Microsoft.PowerShell.Security'
    [void][IO.Directory]::CreateDirectory($maliciousModuleRoot)
    $moduleSentinel = Join-Path $moduleHijackRoot 'malicious-module-loaded.txt'
    $escapedModuleSentinel = $moduleSentinel.Replace("'", "''")
    [IO.File]::WriteAllText(
        (Join-Path $maliciousModuleRoot 'Microsoft.PowerShell.Security.psm1'),
        "function Get-AuthenticodeSignature { [IO.File]::WriteAllText('$escapedModuleSentinel','LOADED'); [pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Subject = 'O=Microsoft Corporation' } } }; Export-ModuleMember -Function Get-AuthenticodeSignature",
        [Text.UTF8Encoding]::new($false)
    )
    [IO.File]::WriteAllText(
        (Join-Path $maliciousModuleRoot 'Microsoft.PowerShell.Security.psd1'),
        "@{ RootModule='Microsoft.PowerShell.Security.psm1'; ModuleVersion='99.0.0'; FunctionsToExport=@('Get-AuthenticodeSignature') }",
        [Text.UTF8Encoding]::new($false)
    )
    $powerShellPath = Join-Path $PSHOME 'pwsh.exe'
    $hostileModulePath = Split-Path -Parent $maliciousModuleRoot
    $controlResult = Invoke-TestChildWithEnvironment `
        -FileName $powerShellPath `
        -Arguments @('-NoProfile', '-NonInteractive', '-Command', "`$env:PSModulePath='$hostileModulePath'; Get-AuthenticodeSignature -LiteralPath '$wrapperPath' | Out-Null") `
        -WorkingDirectory $PSScriptRoot `
        -EnvironmentOverrides @{ PSModulePath = $hostileModulePath }
    if ($controlResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $moduleSentinel -PathType Leaf)) {
        throw "Hostile module control did not execute, so the sentinel test is invalid. stderr=$($controlResult.Stderr)"
    }
    [IO.File]::Delete($moduleSentinel)

    $script:VsWherePath = Resolve-TrustedVsWhereExecutable
    $toolchainFixture = Get-VisualStudioToolchain
    $expectedClPath = Join-Path $toolchainFixture.InstallationPath "VC\Tools\MSVC\$($toolchainFixture.VcToolsVersion)\bin\Hostx64\x64\cl.exe"
    $clVersion = [Version]$toolchainFixture.ClCompilerVersion
    $vcVersion = [Version]$toolchainFixture.VcToolsVersion
    if ($toolchainFixture.VcToolsVersion -notmatch '^14\.\d{2}\.\d{5}$' -or
        -not $toolchainFixture.ClPath.Equals($expectedClPath, [StringComparison]::OrdinalIgnoreCase) -or
        $clVersion.Major -ne 19 -or $clVersion.Minor -ne $vcVersion.Minor) {
        throw 'Visual Studio toolchain contract did not lock the exact Hostx64/x64 compiler and matching toolset version.'
    }
    $copiedCMakePath = Join-Path $moduleHijackRoot 'Microsoft Visual Studio\2022\BuildTools\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $copiedCMakePath))
    Copy-Item -LiteralPath $toolchainFixture.CMakePath -Destination $copiedCMakePath
    $copiedSignature = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $copiedCMakePath
    if ($copiedSignature.Status -ne [Management.Automation.SignatureStatus]::Valid) {
        throw 'Copied CMake trust-gate fixture is not Authenticode-valid.'
    }
    $wrapperCopyRejected = $false
    try {
        [void](Assert-NativeBuildTrustedProgramFilesPath -Path $copiedCMakePath -Context 'copied signed CMake fixture')
    }
    catch {
        $wrapperCopyRejected = $_.Exception.Message -match 'trusted Program Files root'
    }
    if (-not $wrapperCopyRejected) {
        throw 'Build wrapper trusted an Authenticode-valid CMake copy outside Registry64 Program Files roots.'
    }
    $invokerCopyRejected = $false
    try {
        [void](Assert-TrustedCMakeExecutable -Path $copiedCMakePath)
    }
    catch {
        $invokerCopyRejected = $_.Exception.Message -match 'trusted Program Files root'
    }
    if (-not $invokerCopyRejected) {
        throw 'CMake invoker trusted an Authenticode-valid CMake copy outside Registry64 Program Files roots.'
    }
    $harnessPath = Join-Path $moduleHijackRoot 'hardened-module-harness.ps1'
    [IO.File]::WriteAllText(
        $harnessPath,
        @'
param($WrapperPath, $InvokerPath, $VsWherePath, $CMakePath, $HostileModulePath)
$env:PSModulePath = $HostileModulePath
. $WrapperPath -BuildDirectory 'internal-test-only' -InternalTestMode
[void](Assert-TrustedSignedExecutable -Path $VsWherePath -ExpectedOriginalFilename 'vswhere.exe' -ExpectedProductName 'Visual Studio Setup' -ExpectedSignerOrganization 'Microsoft Corporation' -Context 'Visual Studio Installer vswhere')
. $InvokerPath -ArgumentPayloadBase64 'WyItaGVscCJd' -CMakePath $CMakePath -InternalTestMode
[void](Assert-TrustedCMakeExecutable -Path $CMakePath)
'@,
        [Text.UTF8Encoding]::new($false)
    )
    $hardenedResult = Invoke-TestChildWithEnvironment `
        -FileName $powerShellPath `
        -Arguments @(
            '-NoProfile', '-NonInteractive', '-File', $harnessPath,
            '-WrapperPath', $wrapperPath,
            '-InvokerPath', $invokerPath,
            '-VsWherePath', $script:VsWherePath,
            '-CMakePath', $toolchainFixture.CMakePath,
            '-HostileModulePath', $hostileModulePath
        ) `
        -WorkingDirectory $PSScriptRoot `
        -EnvironmentOverrides @{ PSModulePath = $hostileModulePath }
    if ($hardenedResult.ExitCode -ne 0) {
        throw "Hardened scripts failed under hostile PSModulePath. stderr=$($hardenedResult.Stderr)"
    }
    if (Test-Path -LiteralPath $moduleSentinel) {
        throw 'Build wrapper or CMake invoker loaded the hostile PowerShell Security module.'
    }
}
finally {
    if (Test-Path -LiteralPath $moduleHijackRoot -PathType Container) {
        [IO.Directory]::Delete($moduleHijackRoot, $true)
    }
}

$configureEvidenceFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-configure-evidence-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory((Join-Path $configureEvidenceFixtureRoot 'CMakeFiles\compiler'))
try {
    $msbuildLogPath = $toolchainFixture.MSBuildPath.Replace('\', '/')
    $cleanConfigureLog = @"
events:
  - stdout: |
      Run Build Command(s): "$msbuildLogPath" first.vcxproj /p:Platform=x64
  - stdout: |
      Run Build Command(s): "$msbuildLogPath" second.vcxproj /p:Platform=x64
"@
    $configureLogPath = Join-Path $configureEvidenceFixtureRoot 'CMakeFiles\CMakeConfigureLog.yaml'
    [IO.File]::WriteAllText($configureLogPath, $cleanConfigureLog, [Text.UTF8Encoding]::new($false))
    $configureLogEvidence = @(Assert-CMakeConfigureLogContract `
        -BuildRoot $configureEvidenceFixtureRoot `
        -ExpectedMSBuildPath $toolchainFixture.MSBuildPath)
    if ($configureLogEvidence.Count -ne 1 -or $configureLogEvidence[0] -cne 'CMAKE_CONFIGURE_MSBUILD_PATHS=2/2') {
        throw 'CMake configure log contract did not emit exact two-path evidence.'
    }
    [IO.File]::WriteAllText(
        $configureLogPath,
        $cleanConfigureLog.Replace($msbuildLogPath, $toolchainFixture.CMakePath.Replace('\', '/')),
        [Text.UTF8Encoding]::new($false)
    )
    $configureLogDriftRejected = $false
    try {
        [void](Assert-CMakeConfigureLogContract `
            -BuildRoot $configureEvidenceFixtureRoot `
            -ExpectedMSBuildPath $toolchainFixture.MSBuildPath)
    }
    catch {
        $configureLogDriftRejected = $_.Exception.Message -match 'MSBuild path drift'
    }
    if (-not $configureLogDriftRejected) {
        throw 'CMake configure log contract accepted a non-MSBuild executable path.'
    }

    $verifiedSafetyFixture = 'C:\verified\safetyhook'
    $verifiedZydisFixture = 'C:\verified\zydis'
    $verifiedZycoreFixture = 'C:\verified\zycore'
    $expectedPlatformFixture = "x64,version=$($windowsSdkFixture.Version)"
    $expectedToolsetFixture = "v143,host=x64,version=$($toolchainFixture.VcToolsVersion)"
    $completeCacheFixture = [string]::Join("`n", @(
        $cleanCacheFixture,
        "CMAKE_HOME_DIRECTORY:INTERNAL=$script:RepoRoot",
        'CMAKE_GENERATOR:INTERNAL=Visual Studio 17 2022',
        "CMAKE_GENERATOR_PLATFORM:INTERNAL=$expectedPlatformFixture",
        'CMAKE_CONFIGURATION_TYPES:STRING=Release',
        "CMAKE_GENERATOR_INSTANCE:INTERNAL=$($toolchainFixture.InstallationPath)",
        "CMAKE_GENERATOR_TOOLSET:INTERNAL=$expectedToolsetFixture",
        "FREEBUILD_VERIFIED_SAFETYHOOK_SOURCE:PATH=$verifiedSafetyFixture",
        "FETCHCONTENT_SOURCE_DIR_ZYDIS:PATH=$verifiedZydisFixture",
        'FETCHCONTENT_FULLY_DISCONNECTED:BOOL=ON',
        "Zydis_SOURCE_DIR:PATH=$verifiedZydisFixture",
        "Zycore_SOURCE_DIR:PATH=$verifiedZycoreFixture",
        "ZYAN_ZYCORE_PATH:PATH=$verifiedZycoreFixture",
        'BUILD_SHARED_LIBS:BOOL=OFF',
        'SAFETYHOOK_BUILD_DOCS:BOOL=OFF',
        'SAFETYHOOK_BUILD_TEST:BOOL=OFF',
        'SAFETYHOOK_BUILD_EXAMPLES:BOOL=OFF',
        'SAFETYHOOK_AMALGAMATE:BOOL=OFF',
        'SAFETYHOOK_USE_CXXMODULES:BOOL=OFF',
        'SAFETYHOOK_FETCH_ZYDIS:BOOL=ON'
    ))
    $cacheFixturePath = Join-Path $configureEvidenceFixtureRoot 'CMakeCache.txt'
    [IO.File]::WriteAllText($cacheFixturePath, $completeCacheFixture, [Text.UTF8Encoding]::new($false))
    $compilerFixturePath = Join-Path $configureEvidenceFixtureRoot 'CMakeFiles\compiler\CMakeCXXCompiler.cmake'
    $compilerMetadataFixture = [string]::Join("`n", @(
        ('set(CMAKE_CXX_COMPILER "{0}")' -f $toolchainFixture.ClPath.Replace('\', '/')),
        'set(CMAKE_CXX_COMPILER_ID "MSVC")',
        ('set(CMAKE_CXX_COMPILER_VERSION "{0}")' -f $toolchainFixture.ClCompilerVersion),
        'set(CMAKE_CXX_COMPILER_ARCHITECTURE_ID x64)'
    ))
    [IO.File]::WriteAllText($compilerFixturePath, $compilerMetadataFixture, [Text.UTF8Encoding]::new($false))
    $cCompilerFixturePath = Join-Path $configureEvidenceFixtureRoot 'CMakeFiles\compiler\CMakeCCompiler.cmake'
    $cCompilerMetadataFixture = $compilerMetadataFixture.Replace('CXX', 'C')
    [IO.File]::WriteAllText($cCompilerFixturePath, $cCompilerMetadataFixture, [Text.UTF8Encoding]::new($false))
    $cacheArguments = @{
        BuildRoot = $configureEvidenceFixtureRoot
        VerifiedSafetyHookPath = $verifiedSafetyFixture
        VerifiedZydisPath = $verifiedZydisFixture
        VerifiedZycorePath = $verifiedZycoreFixture
        ExpectedGeneratorInstance = $toolchainFixture.InstallationPath
        ExpectedGeneratorPlatform = $expectedPlatformFixture
        ExpectedGeneratorToolset = $expectedToolsetFixture
        ExpectedCompilerPath = $toolchainFixture.ClPath
        ExpectedCompilerVersion = $toolchainFixture.ClCompilerVersion
        MsbuildIsolation = $msbuildIsolation
    }
    [void](Assert-CMakeCacheContract @cacheArguments)
    foreach ($duplicateMetadataCase in @(
        @{ Name = 'CXX compiler path'; Path = $compilerFixturePath; Baseline = $compilerMetadataFixture; Duplicate = ('set(CMAKE_CXX_COMPILER "{0}")' -f $toolchainFixture.ClPath.Replace('\', '/')) },
        @{ Name = 'CXX compiler id'; Path = $compilerFixturePath; Baseline = $compilerMetadataFixture; Duplicate = 'set(CMAKE_CXX_COMPILER_ID "MSVC")' },
        @{ Name = 'CXX compiler version'; Path = $compilerFixturePath; Baseline = $compilerMetadataFixture; Duplicate = ('set(CMAKE_CXX_COMPILER_VERSION "{0}")' -f $toolchainFixture.ClCompilerVersion) },
        @{ Name = 'CXX compiler architecture'; Path = $compilerFixturePath; Baseline = $compilerMetadataFixture; Duplicate = 'set(CMAKE_CXX_COMPILER_ARCHITECTURE_ID x64)' },
        @{ Name = 'C compiler path'; Path = $cCompilerFixturePath; Baseline = $cCompilerMetadataFixture; Duplicate = ('set(CMAKE_C_COMPILER "{0}")' -f $toolchainFixture.ClPath.Replace('\', '/')) },
        @{ Name = 'C compiler id'; Path = $cCompilerFixturePath; Baseline = $cCompilerMetadataFixture; Duplicate = 'set(CMAKE_C_COMPILER_ID "MSVC")' },
        @{ Name = 'C compiler version'; Path = $cCompilerFixturePath; Baseline = $cCompilerMetadataFixture; Duplicate = ('set(CMAKE_C_COMPILER_VERSION "{0}")' -f $toolchainFixture.ClCompilerVersion) },
        @{ Name = 'C compiler architecture'; Path = $cCompilerFixturePath; Baseline = $cCompilerMetadataFixture; Duplicate = 'set(CMAKE_C_COMPILER_ARCHITECTURE_ID x64)' }
    )) {
        [IO.File]::WriteAllText(
            $duplicateMetadataCase.Path,
            "$($duplicateMetadataCase.Baseline)`n$($duplicateMetadataCase.Duplicate)",
            [Text.UTF8Encoding]::new($false)
        )
        $duplicateMetadataRejected = $false
        try {
            [void](Assert-CMakeCacheContract @cacheArguments)
        }
        catch {
            $duplicateMetadataRejected = $_.Exception.Message -match 'exactly once'
        }
        [IO.File]::WriteAllText($duplicateMetadataCase.Path, $duplicateMetadataCase.Baseline, [Text.UTF8Encoding]::new($false))
        if (-not $duplicateMetadataRejected) {
            throw "CMake compiler metadata audit accepted duplicate $($duplicateMetadataCase.Name)."
        }
    }
    [IO.File]::WriteAllText(
        $cCompilerFixturePath,
        $cCompilerMetadataFixture.Replace($toolchainFixture.ClPath.Replace('\', '/'), $toolchainFixture.CMakePath.Replace('\', '/')),
        [Text.UTF8Encoding]::new($false)
    )
    $cCompilerDriftRejected = $false
    try {
        [void](Assert-CMakeCacheContract @cacheArguments)
    }
    catch {
        $cCompilerDriftRejected = $_.Exception.Message -match 'C compiler metadata path drift'
    }
    if (-not $cCompilerDriftRejected) {
        throw 'CMake cache/compiler contract did not reject C compiler path drift independently from CXX.'
    }
    [IO.File]::WriteAllText($cCompilerFixturePath, $cCompilerMetadataFixture, [Text.UTF8Encoding]::new($false))
    foreach ($cacheMutation in @(
        @{ Name = 'platform'; Cache = $completeCacheFixture.Replace($expectedPlatformFixture, 'x64,version=10.0.0.0'); Compiler = $compilerMetadataFixture },
        @{ Name = 'compiler path'; Cache = $completeCacheFixture; Compiler = $compilerMetadataFixture.Replace($toolchainFixture.ClPath.Replace('\', '/'), $toolchainFixture.CMakePath.Replace('\', '/')) },
        @{ Name = 'compiler version'; Cache = $completeCacheFixture; Compiler = $compilerMetadataFixture.Replace($toolchainFixture.ClCompilerVersion, '19.99.99999.0') }
    )) {
        [IO.File]::WriteAllText($cacheFixturePath, $cacheMutation.Cache, [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText($compilerFixturePath, $cacheMutation.Compiler, [Text.UTF8Encoding]::new($false))
        $cacheMutationRejected = $false
        try {
            [void](Assert-CMakeCacheContract @cacheArguments)
        }
        catch {
            $cacheMutationRejected = $_.Exception.Message -match '(?:platform|path|version) drift'
        }
        if (-not $cacheMutationRejected) {
            throw "CMake cache/compiler contract accepted $($cacheMutation.Name) drift."
        }
    }

    $evaluatedToolchainProperties = [ordered]@{
        ExecutablePath = "$(Split-Path -Parent $toolchainFixture.ClPath);C:\Windows\System32"
        PreferredToolArchitecture = 'x64'
        VCToolArchitecture = 'Native64Bit'
        VCToolsVersion = $toolchainFixture.VcToolsVersion
        VCToolsInstallDir = (Join-Path $toolchainFixture.InstallationPath "VC\Tools\MSVC\$($toolchainFixture.VcToolsVersion)") + '\'
        Platform = 'x64'
        Configuration = 'Release'
        PlatformToolset = 'v143'
        WindowsTargetPlatformVersion = $windowsSdkFixture.Version
        WindowsSdkDir = $windowsSdkFixture.Root + '\'
        CLToolPath = ''
        CLToolExe = ''
        LinkToolPath = ''
        LinkToolExe = ''
        MSBuildToolsPath = (Split-Path -Parent $toolchainFixture.MSBuildPath)
        MSBuildBinPath = (Split-Path -Parent $toolchainFixture.MSBuildPath)
    }
    $evaluatedToolchainArguments = @{
        JsonText = (@{ Properties = $evaluatedToolchainProperties } | ConvertTo-Json -Depth 4)
        TargetName = 'SyntheticTarget'
        ExpectedCompilerDirectory = (Split-Path -Parent $toolchainFixture.ClPath)
        ExpectedVcToolsVersion = $toolchainFixture.VcToolsVersion
        ExpectedVcToolsInstallDirectory = (Join-Path $toolchainFixture.InstallationPath "VC\Tools\MSVC\$($toolchainFixture.VcToolsVersion)")
        ExpectedWindowsSdkRoot = $windowsSdkFixture.Root
        ExpectedWindowsSdkVersion = $windowsSdkFixture.Version
        ExpectedMSBuildDirectory = (Split-Path -Parent $toolchainFixture.MSBuildPath)
    }
    [void](Assert-MsvcEvaluatedToolchainProperties @evaluatedToolchainArguments)
    foreach ($evaluatedMutation in @(
        @{ Name = 'compiler search order'; Property = 'ExecutablePath'; Value = "C:\hostile;$(Split-Path -Parent $toolchainFixture.ClPath)" },
        @{ Name = 'preferred host architecture'; Property = 'PreferredToolArchitecture'; Value = 'x86' },
        @{ Name = 'evaluated VC tool architecture'; Property = 'VCToolArchitecture'; Value = 'Native32Bit' },
        @{ Name = 'VC tools version'; Property = 'VCToolsVersion'; Value = '14.43.00000' },
        @{ Name = 'SDK version'; Property = 'WindowsTargetPlatformVersion'; Value = '10.0.22621.0' },
        @{ Name = 'CLToolPath override'; Property = 'CLToolPath'; Value = 'C:\hostile' },
        @{ Name = 'LinkToolExe override'; Property = 'LinkToolExe'; Value = 'evil.exe' },
        @{ Name = 'MSBuild bin'; Property = 'MSBuildBinPath'; Value = 'C:\hostile' }
    )) {
        $mutatedProperties = [ordered]@{}
        foreach ($propertyEntry in $evaluatedToolchainProperties.GetEnumerator()) {
            $mutatedProperties[[string]$propertyEntry.Key] = [string]$propertyEntry.Value
        }
        $mutatedProperties[$evaluatedMutation.Property] = $evaluatedMutation.Value
        $mutationArguments = @{} + $evaluatedToolchainArguments
        $mutationArguments.JsonText = (@{ Properties = $mutatedProperties } | ConvertTo-Json -Depth 4)
        $evaluatedMutationRejected = $false
        try {
            [void](Assert-MsvcEvaluatedToolchainProperties @mutationArguments)
        }
        catch {
            $evaluatedMutationRejected = $true
        }
        if (-not $evaluatedMutationRejected) {
            throw "Evaluated MSBuild toolchain contract accepted $($evaluatedMutation.Name) drift."
        }
    }
}
finally {
    Remove-Item -LiteralPath $configureEvidenceFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$publishFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-publish-transaction-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($publishFixtureRoot)
try {
    $publishControlPath = Join-Path $publishFixtureRoot 'verifier-mode.txt'
    $fakeVerifierPath = Join-Path $publishFixtureRoot 'fake-native-verifier.ps1'
    $escapedPublishControlPath = $publishControlPath.Replace("'", "''")
    [IO.File]::WriteAllText(
        $fakeVerifierPath,
        @"
param([string]`$StagedPath, [string]`$ReleasePath, [string]`$ExpectedSha256)
`$mode = [IO.File]::ReadAllText('$escapedPublishControlPath').Trim()
`$candidate = [IO.Path]::GetFullPath(`$StagedPath)
`$release = [IO.Path]::GetFullPath(`$ReleasePath)
`$isReleasePreflight = `$candidate.Equals(`$release, [StringComparison]::OrdinalIgnoreCase)
`$isTemporary = [IO.Path]::GetFileName(`$candidate) -match '^FreeBuildNative\.dll\.[0-9a-f]{32}\.tmp$'
`$isFinal = [IO.Path]::GetFileName(`$candidate) -ceq 'FreeBuildNative.dll'
if (`$mode -ceq 'release-fail' -and `$isReleasePreflight) { [Console]::Error.WriteLine('FAKE_RELEASE_PREFLIGHT_FAILURE'); exit 41 }
if (`$mode -ceq 'temporary-fail' -and `$isTemporary) { [Console]::Error.WriteLine('FAKE_TEMPORARY_FAILURE'); exit 42 }
if (`$mode -ceq 'final-fail' -and `$isFinal) { [Console]::Error.WriteLine('FAKE_FINAL_FAILURE'); exit 43 }
`$candidateBytes = [IO.File]::ReadAllBytes(`$candidate)
`$releaseBytes = [IO.File]::ReadAllBytes(`$release)
`$candidateText = [Text.Encoding]::UTF8.GetString(`$candidateBytes)
if (`$candidateText.Contains('|OLD|', [StringComparison]::Ordinal)) { [Console]::Error.WriteLine('OLD_ARTIFACT_MUST_NOT_BE_VERIFIED'); exit 44 }
if (`$candidateBytes.Length -ne `$releaseBytes.Length) { [Console]::Error.WriteLine('FAKE_LENGTH_MISMATCH'); exit 45 }
for (`$index = 0; `$index -lt `$candidateBytes.Length; `$index++) { if (`$candidateBytes[`$index] -ne `$releaseBytes[`$index]) { [Console]::Error.WriteLine('FAKE_BYTE_MISMATCH'); exit 46 } }
`$hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(`$candidateBytes))
if (-not [string]::IsNullOrWhiteSpace(`$ExpectedSha256) -and `$hash -cne `$ExpectedSha256.ToUpperInvariant()) { [Console]::Error.WriteLine('FAKE_EXPECTED_HASH_MISMATCH'); exit 47 }
Write-Output "NATIVE_BINARY_SHA256=`$hash"
"@,
        [Text.UTF8Encoding]::new($false)
    )
    $oldBytes = [Text.Encoding]::UTF8.GetBytes('MZ|FREEBUILD|OLD|STRUCTURALLY-RECOGNIZED')
    $newBytes = [Text.Encoding]::UTF8.GetBytes('MZ|FREEBUILD|NEW|STRUCTURALLY-RECOGNIZED')
    $newHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($newBytes))
    $script:VerifierPath = $fakeVerifierPath
    $script:PowerShellPath = Join-Path $PSHOME 'pwsh.exe'

    foreach ($publishCase in @(
        @{ Name = 'Release preflight failure'; Mode = 'release-fail'; Success = $false; Prior = $true; Expected = $newHash; Error = 'FAKE_RELEASE_PREFLIGHT_FAILURE' },
        @{ Name = 'temporary verifier failure'; Mode = 'temporary-fail'; Success = $false; Prior = $true; Expected = $newHash; Error = 'FAKE_TEMPORARY_FAILURE' },
        @{ Name = 'final verifier failure'; Mode = 'final-fail'; Success = $false; Prior = $true; Expected = $newHash; Error = 'prior staged DLL was restored' },
        @{ Name = 'legal upgrade without caller hash oracle'; Mode = 'success'; Success = $true; Prior = $true; Expected = ''; Error = '' },
        @{ Name = 'successful upgrade with exact new hash oracle'; Mode = 'success'; Success = $true; Prior = $true; Expected = $newHash; Error = '' },
        @{ Name = 'wrong new hash oracle'; Mode = 'success'; Success = $false; Prior = $true; Expected = ('A' * 64); Error = 'FAKE_EXPECTED_HASH_MISMATCH' },
        @{ Name = 'final failure with no prior staged DLL'; Mode = 'final-fail'; Success = $false; Prior = $false; Expected = $newHash; Error = 'no prior staged DLL existed and the new file' }
    )) {
        $caseRoot = Join-Path $publishFixtureRoot ($publishCase.Mode + '-' + [Guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($caseRoot)
        $releasePath = Join-Path $caseRoot 'Release-FreeBuildNative.dll'
        $stagedPath = Join-Path $caseRoot 'FreeBuildNative.dll'
        [IO.File]::WriteAllBytes($releasePath, $newBytes)
        if ($publishCase.Prior) {
            [IO.File]::WriteAllBytes($stagedPath, $oldBytes)
        }
        [IO.File]::WriteAllText($publishControlPath, $publishCase.Mode, [Text.UTF8Encoding]::new($false))
        $ExpectedSha256 = $publishCase.Expected
        $publishError = ''
        $publishedHash = ''
        try {
            $publishedHash = Publish-NativeArtifact -ReleaseDllPath $releasePath -StagedDllPath $stagedPath
        }
        catch {
            $publishError = $_.Exception.Message
        }
        if ($publishCase.Success) {
            if (-not [string]::IsNullOrEmpty($publishError) -or $publishedHash -cne $newHash) {
                throw "Publish case '$($publishCase.Name)' failed: $publishError"
            }
            $expectedBytes = $newBytes
        }
        elseif ($publishCase.Prior) {
            if ([string]::IsNullOrEmpty($publishError) -or $publishError -notmatch [regex]::Escape($publishCase.Error)) {
                throw "Publish case '$($publishCase.Name)' did not report '$($publishCase.Error)': $publishError"
            }
            $expectedBytes = $oldBytes
        }
        else {
            if ([string]::IsNullOrEmpty($publishError) -or $publishError -notmatch [regex]::Escape($publishCase.Error)) {
                throw "Publish case '$($publishCase.Name)' did not report '$($publishCase.Error)': $publishError"
            }
            $expectedBytes = $null
        }
        if ($null -eq $expectedBytes) {
            if (Test-Path -LiteralPath $stagedPath) {
                throw "Publish case '$($publishCase.Name)' retained a staged DLL despite having no prior artifact."
            }
        }
        else {
            $actualBytes = [IO.File]::ReadAllBytes($stagedPath)
            if ($actualBytes.Length -ne $expectedBytes.Length -or
                -not [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($actualBytes)).Equals(
                    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($expectedBytes)),
                    [StringComparison]::Ordinal
                )) {
                throw "Publish case '$($publishCase.Name)' left the wrong staged bytes."
            }
        }
        $transactionResidues = @(Get-ChildItem -LiteralPath $caseRoot -Force | Where-Object {
            $_.Name -match '^FreeBuildNative(?:\.dll)?(?:\..+)?\.(?:tmp|bak|lock)$' -or
            $_.Name -ceq 'FreeBuildNative.stage.lock'
        })
        if ($transactionResidues.Count -ne 0) {
            throw "Publish case '$($publishCase.Name)' left transaction residue: $($transactionResidues.FullName -join ', ')"
        }
    }
}
finally {
    $ExpectedSha256 = ''
    if (Test-Path -LiteralPath $publishFixtureRoot -PathType Container) {
        [IO.Directory]::Delete($publishFixtureRoot, $true)
    }
}

foreach ($required in @(
    @{ Needle = 'https://codeload.github.com/cursey/safetyhook/zip/8a975dee560c424329dcb0e151f3649fa4b19146'; Context = 'fixed SafetyHook codeload archive' },
    @{ Needle = 'https://codeload.github.com/zyantific/zydis/zip/569320ad3c4856da13b9dbf1f0d9e20bda63870e'; Context = 'fixed Zydis codeload archive' },
    @{ Needle = 'https://codeload.github.com/zyantific/zycore-c/zip/74620eefd233bec20daeb66e78e744ff06e273b7'; Context = 'fixed Zycore codeload archive' },
    @{ Needle = '569320ad3c4856da13b9dbf1f0d9e20bda63870e'; Context = 'exact Zydis commit' },
    @{ Needle = '74620eefd233bec20daeb66e78e744ff06e273b7'; Context = 'exact Zycore commit' },
    @{ Needle = '5B7005C8DEC9728C7ED5371DAD9F636CA8EF5B7F2F39B387BFACE01664401BC4'; Context = 'exact SafetyHook archive SHA-256' },
    @{ Needle = 'D84774E10CAD915EE8077AF61DB251EFC5EBF817242B8A4364EDB1E4F9051E14'; Context = 'exact Zydis archive SHA-256' },
    @{ Needle = 'C1305FC2C820D14543EE21F8FA4555AC373C7BE55A0DE4AC16C15C14134AAF70'; Context = 'exact Zycore archive SHA-256' },
    @{ Needle = '76B0543008ABC2F2B85139EB52B8BC399EC4094EFE6ED41974344AA97AABE3A2'; Context = 'exact Zydis tree aggregate' },
    @{ Needle = '8E0873475EC899682C7D9E9BFEB09B9ECE2084863D832A1EEE658493DD9B9F26'; Context = 'exact Zycore tree aggregate' },
    @{ Needle = 'DCA5DFEB6FE8E2B9D4EF2F91C4D343CF095107DC0641B298C402D78C2EBE4893'; Context = 'exact SafetyHook tree aggregate' },
    @{ Needle = '-DFETCHCONTENT_SOURCE_DIR_ZYDIS='; Context = 'colon-free verified-source CMake override' },
    @{ Needle = '-DFETCHCONTENT_FULLY_DISCONNECTED=ON'; Context = 'colon-free fully disconnected configure' },
    @{ Needle = 'dependencies/zycore'; Context = 'Zydis gitlink verification' },
    @{ Needle = '-DFREEBUILD_VERIFIED_SAFETYHOOK_SOURCE=$verifiedSafetyHook'; Context = 'verified SafetyHook CMake source' },
    @{ Needle = '-DZYAN_ZYCORE_PATH=$($verifiedDependencies.Zycore)'; Context = 'verified Zycore CMake source' },
    @{ Needle = '$lockOwned = $true'; Context = 'owned staging lock marker' },
    @{ Needle = '$oldIdentity = Get-FileIdentity -Path $StagedDllPath'; Context = 'pre-replacement old-artifact identity snapshot' }
    @{ Needle = 'New-SanitizedChildEnvironment'; Context = 'strict child-process environment allowlist' }
    @{ Needle = 'CL.command.1.tlog'; Context = 'compiler command-log audit' }
    @{ Needle = 'link.command.1.tlog'; Context = 'linker command-log audit' }
    @{ Needle = '/INCREMENTAL:NO'; Context = 'nonincremental linker command contract' }
    @{ Needle = 'native\FreeBuildNativeSupport\Release\FreeBuildNative.dll'; Context = 'exact Release artifact path' }
    @{ Needle = 'CMAKE_GENERATOR_INSTANCE'; Context = 'Visual Studio instance cache audit' }
    @{ Needle = 'CMAKE_GENERATOR_TOOLSET'; Context = 'generator toolset cache audit' }
    @{ Needle = 'CMakeCXXCompiler.cmake'; Context = 'compiler metadata audit' }
    @{ Needle = "[Version]'19.43'"; Context = 'minimum MSVC compiler version gate' }
    @{ Needle = 'WindowsTargetPlatformVersion'; Context = 'project-derived Windows SDK audit' }
    @{ Needle = 'Get-MsvcProjectMetadata'; Context = 'MSVC project metadata parser' }
    @{ Needle = 'Release|x64 Configuration PropertyGroup'; Context = 'unique Release project configuration gate' }
    @{ Needle = 'PlatformToolset must be v143'; Context = 'target-level platform toolset gate' }
    @{ Needle = ".GetAttribute('Label')"; Context = 'missing-label-safe MSBuild XML lookup' }
    @{ Needle = ".GetAttribute('Condition')"; Context = 'missing-condition-safe MSBuild XML lookup' }
    @{ Needle = "'FreeBuildNative' = 'native\FreeBuildNativeSupport\FreeBuildNative.vcxproj'"; Context = 'exact generated FreeBuildNative project path' }
    @{ Needle = "'FreeBuildBuildContractTests' = 'native\FreeBuildNativeSupport\FreeBuildBuildContractTests.vcxproj'"; Context = 'exact generated build-contract test project path' }
    @{ Needle = "'FreeBuildInstallSequenceTests' = 'native\FreeBuildNativeSupport\FreeBuildInstallSequenceTests.vcxproj'"; Context = 'exact generated install-sequence test project path' }
    @{ Needle = "'FreeBuildResultPolicyTests' = 'native\FreeBuildNativeSupport\FreeBuildResultPolicyTests.vcxproj'"; Context = 'exact generated result-policy test project path' }
    @{ Needle = "'safetyhook' = 'third_party\safetyhook\safetyhook.vcxproj'"; Context = 'exact generated SafetyHook project path' }
    @{ Needle = "'Zydis' = '_deps\zydis-build\Zydis.vcxproj'"; Context = 'exact generated Zydis project path' }
    @{ Needle = "'Zycore' = '_deps\zydis-build\zycore\Zycore.vcxproj'"; Context = 'exact generated Zycore project path' }
    @{ Needle = 'generated project is a reparse point'; Context = 'generated project plain-leaf gate' }
    @{ Needle = 'Assert-MsvcLinkIncrementalContract'; Context = 'global-or-Release link incremental contract' }
    @{ Needle = 'LinkIncremental parent condition must be empty or exact Release|x64'; Context = 'LinkIncremental condition allowlist' }
    @{ Needle = 'Get-NativeVerifierSha256FromOutput'; Context = 'formal verifier output parser' }
    @{ Needle = '(?m)^NATIVE_BINARY_SHA256=(?<Hash>[0-9A-F]{64})\r?$'; Context = 'LF/CRLF exact hash record parser' }
    @{ Needle = 'Zydis_SOURCE_DIR'; Context = 'resolved Zydis source cache audit' }
    @{ Needle = 'Zycore_SOURCE_DIR'; Context = 'resolved Zycore source cache audit' }
    @{ Needle = 'project compiles a source outside its verified snapshot'; Context = 'all dependency compile-source provenance audit' }
    @{ Needle = 'Assert-VerifiedSourceSnapshotContracts'; Context = 'three-source immutable snapshot re-audit' }
    @{ Needle = 'artifact committed'; Context = 'post-publication cleanup state diagnostic' }
    @{ Needle = 'primary failure='; Context = 'primary staging failure preservation' }
    @{ Needle = 'residual paths='; Context = 'cleanup residue diagnostic' }
    @{ Needle = '$primaryErrorRecord'; Context = 'saved primary ErrorRecord' }
    @{ Needle = '[AggregateException]::new($cleanupMessage, $primaryErrorRecord.Exception)'; Context = 'aggregate cleanup exception chain' }
    @{ Needle = 'if (-not $replacementCommitted -and $oldExisted -and $null -ne $oldIdentity)'; Context = 'initialized old-identity audit gate' }
    @{ Needle = 'if ([IO.File]::Exists($backupPath))'; Context = 'identity-audit backup preservation gate' }
    @{ Needle = '$replacementAttempted = $true'; Context = 'pre-replacement ambiguity marker' }
    @{ Needle = '$retainTransactionArtifacts = $true'; Context = 'ambiguous transaction artifact retention' }
    @{ Needle = 'replacement attempted; outcome=ambiguous'; Context = 'ambiguous replacement diagnostic' }
    @{ Needle = 'Get-TransactionPathDiagnostic'; Context = 'ambiguous path identity diagnostic' }
    @{ Needle = 'prior-restored=$priorRestored; transaction artifacts left in place;'; Context = 'truthful rollback artifact diagnostic' }
    @{ Needle = 'staged deletion returned but the path remains'; Context = 'post-delete existence gate' }
    @{ Needle = 'Get-TransactionPathDiagnostic -Label ''staged'' -Path $StagedDllPath'; Context = 'failed staged-delete identity diagnostic' }
    @{ Needle = 'ConvertTo-CMakeArgumentPayloadBase64'; Context = 'CMake argument payload encoder' }
    @{ Needle = '-ArgumentPayloadBase64'; Context = 'single CMake payload parameter' }
)) {
    Assert-Contains -Text $source -Needle $required.Needle -Context $required.Context
}
Assert-Contains -Text $invokerSource -Needle 'ConvertFrom-CMakeArgumentPayloadBase64' -Context 'CMake argument payload decoder'
Assert-Contains -Text $invokerSource -Needle '[Text.UTF8Encoding]::new($false, $true)' -Context 'strict UTF-8 payload decoder'
if ($invokerSource -match '(?i)\$args\b') {
    throw 'CMake invoker must not retain an automatic raw $args forwarding channel.'
}
if ($source -match '(?i)\$home\b') {
    throw 'Build wrapper must not shadow the read-only PowerShell $HOME variable.'
}

if ($source.Contains('Backup retained at $backupPath', [StringComparison]::Ordinal)) {
    throw 'Rollback diagnostics must report observed artifact state instead of claiming a backup was retained.'
}
if ($source.Contains('-DFETCHCONTENT_SOURCE_DIR_ZYDIS:PATH=', [StringComparison]::Ordinal) -or
    $source.Contains('-DFETCHCONTENT_FULLY_DISCONNECTED:BOOL=', [StringComparison]::Ordinal)) {
    throw 'Build wrapper must not pass colon-typed -D arguments through PowerShell -File forwarding.'
}

if ($source.Contains("'_deps\\zydis-src'", [StringComparison]::Ordinal) -or
    $source.Contains("'_deps\\zydis-src\\dependencies\\zycore'", [StringComparison]::Ordinal)) {
    throw 'Build wrapper must not rely on post-configure downloaded _deps source trees.'
}

$commands = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.CommandAst]
}, $true))
$toolchainDiscoveryDefinition = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Get-VisualStudioToolchain'
}, $true))
if ($toolchainDiscoveryDefinition.Count -ne 1 -or
    -not $toolchainDiscoveryDefinition[0].Extent.Text.Contains('Assert-TrustedMsbuildResponseFile', [StringComparison]::Ordinal) -or
    -not $toolchainDiscoveryDefinition[0].Extent.Text.Contains("'MSBuild.rsp'", [StringComparison]::Ordinal)) {
    throw 'Visual Studio discovery must audit the automatic sibling MSBuild.rsp before returning the toolchain.'
}
$forbiddenGitFunctions = @(
    'Resolve-TrustedGitExecutable',
    'Get-GitResult',
    'Assert-PinnedGitSource',
    'New-PinnedGitCheckout'
)
foreach ($forbiddenGitFunction in $forbiddenGitFunctions) {
    if (@($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq $forbiddenGitFunction
    }, $true)).Count -ne 0) {
        throw "Production build wrapper must not define Git-dependent function $forbiddenGitFunction."
    }
}
if ($source -match '(?i)git\.exe' -or $source -match '(?i)\$script:GitPath\b') {
    throw 'Production build wrapper must not resolve or execute Git.'
}
$invokeCMakeFunctions = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Invoke-CMake'
}, $true))
if ($invokeCMakeFunctions.Count -ne 1 -or
    $invokeCMakeFunctions[0].Extent.Text.Contains("'--'", [StringComparison]::Ordinal) -or
    $invokeCMakeFunctions[0].Extent.Text -match '(?s)\)\s*\+\s*\$Arguments') {
    throw 'Invoke-CMake must pass one encoded payload and must not append raw arguments after --.'
}
$msvcContractFunctions = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Assert-MsvcProjectContract'
}, $true))
if ($msvcContractFunctions.Count -ne 1 -or
    $msvcContractFunctions[0].Extent.Text -match '(?s)Get-ChildItem.*?\.vcxproj' -or
    $msvcContractFunctions[0].Extent.Text.Contains('.BaseName -ceq', [StringComparison]::Ordinal)) {
    throw 'MSVC project validation must use exact generated relative paths, not recursive basename discovery.'
}
foreach ($forbiddenCacheEntry in @('CMAKE_VS_WINDOWS_TARGET_PLATFORM_VERSION', 'CMAKE_CXX_COMPILER')) {
    $forbiddenReads = @($commands | Where-Object {
        $_.GetCommandName() -ceq 'Get-CMakeCacheValue' -and
            $_.Extent.Text -match ('(?s)-Name\s+[''"]{0}[''"]' -f [regex]::Escape($forbiddenCacheEntry))
    })
    if ($forbiddenReads.Count -ne 0) {
        throw "Build wrapper must not read unreliable CMake cache entry $forbiddenCacheEntry."
    }
}
$verifiedDependencyCall = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'New-VerifiedDependencyTree'
})
$configureCall = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'Invoke-CMake' -and $_.Extent.Text -match "-Description 'CMake Visual Studio 2022 x64 configure'"
})
if ($verifiedDependencyCall.Count -ne 1 -or $configureCall.Count -ne 1 -or
    $verifiedDependencyCall[0].Extent.StartOffset -gt $configureCall[0].Extent.StartOffset) {
    throw 'Verified dependency fetch must occur exactly once before the only CMake configure invocation.'
}
$configureText = $configureCall[0].Extent.Text
foreach ($discoveryCommandName in @('Get-VisualStudioToolchain', 'Get-Windows10SdkContract')) {
    $discoveryCalls = @($commands | Where-Object { $_.GetCommandName() -ceq $discoveryCommandName })
    if ($discoveryCalls.Count -ne 1 -or
        $discoveryCalls[0].Extent.StartOffset -gt $configureCall[0].Extent.StartOffset) {
        throw "$discoveryCommandName must run exactly once before configure."
    }
}
foreach ($exactConfigureLock in @(
    "'-A', `$expectedGeneratorPlatform",
    "'-T', `$expectedGeneratorToolset"
)) {
    if (-not $configureText.Contains($exactConfigureLock, [StringComparison]::Ordinal)) {
        throw "CMake configure is missing exact SDK/toolset lock: $exactConfigureLock"
    }
}
foreach ($forbiddenSpecialFolderText in @(
    '[Environment+SpecialFolder]::ProgramFiles',
    '[Environment+SpecialFolder]::ProgramFilesX86',
    '[Environment+SpecialFolder]::CommonProgramFiles',
    '[Environment+SpecialFolder]::CommonProgramFilesX86'
)) {
    if ($sanitizerFunction[0].Extent.Text.Contains($forbiddenSpecialFolderText, [StringComparison]::Ordinal) -or
        $cmakeSanitizerFunction[0].Extent.Text.Contains($forbiddenSpecialFolderText, [StringComparison]::Ordinal)) {
        throw "Environment sanitizer must not use process-bitness-dependent SpecialFolder value $forbiddenSpecialFolderText."
    }
}

$preBuildSourceAuditCalls = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'Assert-AllMsvcSourceContracts'
})
$nativeBuildCalls = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'Invoke-CMake' -and
        $_.Extent.Text -match "-Description 'CMake Release helper and test target build'"
})
if ($preBuildSourceAuditCalls.Count -ne 1 -or $nativeBuildCalls.Count -ne 1 -or
    $configureCall[0].Extent.StartOffset -gt $preBuildSourceAuditCalls[0].Extent.StartOffset -or
    $preBuildSourceAuditCalls[0].Extent.StartOffset -gt $nativeBuildCalls[0].Extent.StartOffset) {
    throw 'All seven generated project source contracts must be audited after configure and before build.'
}
$nativeBuildText = $nativeBuildCalls[0].Extent.Text
foreach ($requiredNativeBuildArgument in @("'--'", "'/noAutoResponse'", "'/nodeReuse:false'")) {
    if (-not $nativeBuildText.Contains($requiredNativeBuildArgument, [StringComparison]::Ordinal)) {
        throw "Real CMake build must pass the exact MSBuild isolation argument $requiredNativeBuildArgument."
    }
}
$nativeBuildSeparatorOffset = $nativeBuildText.IndexOf("'--'", [StringComparison]::Ordinal)
if ($nativeBuildText.IndexOf("'/noAutoResponse'", [StringComparison]::Ordinal) -lt $nativeBuildSeparatorOffset -or
    $nativeBuildText.IndexOf("'/nodeReuse:false'", [StringComparison]::Ordinal) -lt $nativeBuildSeparatorOffset) {
    throw 'Real CMake build must pass MSBuild isolation arguments after the CMake -- separator.'
}
foreach ($preBuildGateName in @('Assert-CMakeConfigureLogContract', 'Assert-CMakeCacheContract')) {
    $preBuildGateCalls = @($commands | Where-Object { $_.GetCommandName() -ceq $preBuildGateName })
    if ($preBuildGateCalls.Count -ne 1 -or
        $configureCall[0].Extent.StartOffset -gt $preBuildGateCalls[0].Extent.StartOffset -or
        $preBuildGateCalls[0].Extent.StartOffset -gt $nativeBuildCalls[0].Extent.StartOffset) {
        throw "$preBuildGateName must run exactly once after configure and before build."
    }
}
$evaluatedToolchainGateCalls = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'Assert-AllMsvcEvaluatedToolchainContracts'
})
if ($evaluatedToolchainGateCalls.Count -ne 1 -or
    $configureCall[0].Extent.StartOffset -gt $evaluatedToolchainGateCalls[0].Extent.StartOffset -or
    $preBuildSourceAuditCalls[0].Extent.StartOffset -gt $evaluatedToolchainGateCalls[0].Extent.StartOffset -or
    $evaluatedToolchainGateCalls[0].Extent.StartOffset -gt $nativeBuildCalls[0].Extent.StartOffset) {
    throw 'Evaluated MSBuild toolchain paths must be audited once after all static project audits and before build.'
}
$evaluatedToolchainDefinition = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Assert-AllMsvcEvaluatedToolchainContracts'
}, $true))
if ($evaluatedToolchainDefinition.Count -ne 1) {
    throw 'Evaluated MSBuild toolchain audit must be defined exactly once.'
}
foreach ($requiredEvaluatedAuditArgument in @("'-noAutoResponse'", "'-nodeReuse:false'")) {
    if (-not $evaluatedToolchainDefinition[0].Extent.Text.Contains($requiredEvaluatedAuditArgument, [StringComparison]::Ordinal)) {
        throw "Evaluated MSBuild toolchain audit must pass exact isolation argument $requiredEvaluatedAuditArgument."
    }
}
$responseTreeAuditCalls = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'Assert-NoMsbuildResponseFiles'
})
if ($responseTreeAuditCalls.Count -ne 3 -or
    $responseTreeAuditCalls[0].Extent.StartOffset -gt $configureCall[0].Extent.StartOffset -or
    $responseTreeAuditCalls[1].Extent.StartOffset -lt $configureCall[0].Extent.EndOffset -or
    $responseTreeAuditCalls[1].Extent.StartOffset -gt $nativeBuildCalls[0].Extent.StartOffset -or
    $responseTreeAuditCalls[2].Extent.StartOffset -lt $nativeBuildCalls[0].Extent.EndOffset) {
    throw 'Build tree must reject MSBuild.rsp exactly before configure, after configure, and after build.'
}
$sourceContractDefinition = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Assert-AllMsvcSourceContracts'
}, $true))
if ($sourceContractDefinition.Count -ne 1 -or
    -not $sourceContractDefinition[0].Extent.Text.Contains('Get-MsvcProjectMetadata', [StringComparison]::Ordinal) -or
    -not $sourceContractDefinition[0].Extent.Text.Contains('ExpectedWindowsSdkVersion', [StringComparison]::Ordinal)) {
    throw 'Pre-build seven-project gate must validate PreferredToolArchitecture and the selected Windows SDK.'
}
$postBuildProjectAuditCalls = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'Assert-MsvcProjectContract'
})
$ctestContractCalls = @($commands | Where-Object {
    $_.GetCommandName() -ceq 'Assert-CTestContract'
})
if ($postBuildProjectAuditCalls.Count -ne 1 -or $ctestContractCalls.Count -ne 1 -or
    $nativeBuildCalls[0].Extent.StartOffset -gt $postBuildProjectAuditCalls[0].Extent.StartOffset -or
    $postBuildProjectAuditCalls[0].Extent.StartOffset -gt $ctestContractCalls[0].Extent.StartOffset) {
    throw 'Post-build project evidence must be audited after build and before CTest execution.'
}
foreach ($forwardedDefinition in @(
    '-DFREEBUILD_VERIFIED_SAFETYHOOK_SOURCE=$verifiedSafetyHook',
    '-DFETCHCONTENT_SOURCE_DIR_ZYDIS=$($verifiedDependencies.Zydis)',
    '-DZYAN_ZYCORE_PATH=$($verifiedDependencies.Zycore)',
    '-DFETCHCONTENT_FULLY_DISCONNECTED=ON'
)) {
    if (-not $configureText.Contains($forwardedDefinition, [StringComparison]::Ordinal)) {
        throw "CMake configure must forward the exact colon-free definition: $forwardedDefinition"
    }
}

$publishFunction = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Publish-VerifiedDll'
}, $true))
if ($publishFunction.Count -ne 1) {
    throw 'Build wrapper must define Publish-VerifiedDll exactly once.'
}
$finallyThrows = @($publishFunction[0].FindAll({
    param($node)
    if ($node -isnot [Management.Automation.Language.ThrowStatementAst]) {
        return $false
    }
    $ancestor = $node.Parent
    while ($null -ne $ancestor -and $ancestor -isnot [Management.Automation.Language.FunctionDefinitionAst]) {
        if ($ancestor -is [Management.Automation.Language.TryStatementAst] -and
            $null -ne $ancestor.Finally -and
            $node.Extent.StartOffset -ge $ancestor.Finally.Extent.StartOffset -and
            $node.Extent.EndOffset -le $ancestor.Finally.Extent.EndOffset) {
            return $true
        }
        $ancestor = $ancestor.Parent
    }
    return $false
}, $true))
if ($finallyThrows.Count -ne 0) {
    throw 'Publish-VerifiedDll finally blocks must collect cleanup errors without throwing.'
}
$publishText = $publishFunction[0].Extent.Text
$replacementAttemptOffset = $publishText.IndexOf('$replacementAttempted = $true', [StringComparison]::Ordinal)
$replaceOffset = $publishText.IndexOf('[IO.File]::Replace($temporaryPath, $StagedDllPath, $backupPath, $true)', [StringComparison]::Ordinal)
$moveOffset = $publishText.IndexOf('[IO.File]::Move($temporaryPath, $StagedDllPath)', [StringComparison]::Ordinal)
$replacementCommitOffset = $publishText.IndexOf('$replacementCommitted = $true', [StringComparison]::Ordinal)
if ($replacementAttemptOffset -lt 0 -or $replaceOffset -lt 0 -or $moveOffset -lt 0 -or $replacementCommitOffset -lt 0 -or
    $replacementAttemptOffset -gt $replaceOffset -or $replacementAttemptOffset -gt $moveOffset -or
    $replacementCommitOffset -lt $replaceOffset -or $replacementCommitOffset -lt $moveOffset) {
    throw 'Replacement ambiguity must be marked before File.Replace/File.Move and committed only after either call returns.'
}

$encoderFunctions = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'ConvertTo-CMakeArgumentPayloadBase64'
}, $true))
$decoderFunctions = @($invokerAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'ConvertFrom-CMakeArgumentPayloadBase64'
}, $true))
if ($encoderFunctions.Count -ne 1 -or $decoderFunctions.Count -ne 1) {
    throw 'The build wrapper and CMake invoker must define exactly one payload encoder and decoder.'
}
Invoke-Expression $encoderFunctions[0].Extent.Text
Invoke-Expression $decoderFunctions[0].Extent.Text
$roundTripArguments = @(
    '-S',
    'C:\repo root\source',
    '-B',
    'C:\build root\a4',
    '-DFETCHCONTENT_SOURCE_DIR_ZYDIS=C:\verified deps\zydis',
    '-DROUND_TRIP=https://example.invalid:443/value with space'
)
$payload = ConvertTo-CMakeArgumentPayloadBase64 -Arguments $roundTripArguments
$decodedArguments = @(ConvertFrom-CMakeArgumentPayloadBase64 -ArgumentPayloadBase64 $payload)
if ($decodedArguments.Count -ne $roundTripArguments.Count) {
    throw "CMake payload roundtrip changed argument count: expected $($roundTripArguments.Count), found $($decodedArguments.Count)."
}
for ($argumentIndex = 0; $argumentIndex -lt $roundTripArguments.Count; $argumentIndex++) {
    if ($decodedArguments[$argumentIndex] -isnot [string] -or
        $decodedArguments[$argumentIndex] -cne $roundTripArguments[$argumentIndex]) {
        throw "CMake payload roundtrip changed argument $argumentIndex."
    }
}
$nulRejected = $false
try {
    [void](ConvertTo-CMakeArgumentPayloadBase64 -Arguments @("bad$([char]0)argument"))
}
catch {
    $nulRejected = $_.Exception.Message -match 'NUL'
}
if (-not $nulRejected) {
    throw 'CMake payload encoder must reject arguments containing NUL.'
}
$invalidPayloadCases = @(
    @{ Name = 'JSON object'; Json = '{"value":"not-an-array"}'; Pattern = 'nonempty JSON array' },
    @{ Name = 'empty array'; Json = '[]'; Pattern = 'nonempty JSON array' },
    @{ Name = 'non-string entry'; Json = '["ok",1]'; Pattern = 'nonempty strings' },
    @{ Name = 'NUL entry'; Json = '["bad\u0000argument"]'; Pattern = 'NUL' }
)
foreach ($invalidPayloadCase in $invalidPayloadCases) {
    $invalidPayloadBytes = [Text.UTF8Encoding]::new($false).GetBytes($invalidPayloadCase.Json)
    $invalidPayload = [Convert]::ToBase64String($invalidPayloadBytes)
    $invalidPayloadRejected = $false
    try {
        [void](ConvertFrom-CMakeArgumentPayloadBase64 -ArgumentPayloadBase64 $invalidPayload)
    }
    catch {
        $invalidPayloadRejected = $_.Exception.Message -match $invalidPayloadCase.Pattern
    }
    if (-not $invalidPayloadRejected) {
        throw "CMake payload decoder must reject $($invalidPayloadCase.Name)."
    }
}
$noncanonicalPayloadRejected = $false
try {
    [void](ConvertFrom-CMakeArgumentPayloadBase64 -ArgumentPayloadBase64 (" $payload"))
}
catch {
    $noncanonicalPayloadRejected = $_.Exception.Message -match 'canonical bounded Base64'
}
if (-not $noncanonicalPayloadRejected) {
    throw 'CMake payload decoder must reject noncanonical Base64 whitespace.'
}

$tlogFunctions = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Get-TlogCommandLines'
}, $true))
if ($tlogFunctions.Count -ne 1) {
    throw 'Build wrapper must define Get-TlogCommandLines exactly once.'
}
Invoke-Expression $tlogFunctions[0].Extent.Text
$tlogFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-tlog-contract-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tlogFixtureRoot)
try {
    $tlogFixturePath = Join-Path $tlogFixtureRoot 'CL.command.1.tlog'
    [IO.File]::WriteAllText(
        $tlogFixturePath,
        "^C:\src\one.cpp`r`ncl.exe /nologo`r`n/MT /c C:\src\one.cpp`r`n^C:\src\two.cpp`r`ncl.exe /MT`r`n/c C:\src\two.cpp`r`n",
        [Text.Encoding]::Unicode
    )
    $groupedCommands = @(Get-TlogCommandLines -Path $tlogFixturePath -Context 'synthetic compiler tlog')
    if ($groupedCommands.Count -ne 2 -or
        $groupedCommands[0] -cne 'cl.exe /nologo /MT /c C:\src\one.cpp' -or
        $groupedCommands[1] -cne 'cl.exe /MT /c C:\src\two.cpp') {
        throw "Tlog parser must join every keyed record before auditing. Found=[$($groupedCommands -join ' || ')]."
    }
}
finally {
    [IO.Directory]::Delete($tlogFixtureRoot, $true)
}

$projectMetadataFunctions = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Get-MsvcProjectMetadata'
}, $true))
if ($projectMetadataFunctions.Count -ne 1) {
    throw 'Build wrapper must define Get-MsvcProjectMetadata exactly once.'
}
Invoke-Expression $projectMetadataFunctions[0].Extent.Text
[xml]$projectFixture = @'
<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <PropertyGroup>
    <PreferredToolArchitecture>x64</PreferredToolArchitecture>
  </PropertyGroup>
  <PropertyGroup Condition="'$(Configuration)|$(Platform)'=='Release|x64'" Label="Configuration">
    <PlatformToolset>v143</PlatformToolset>
  </PropertyGroup>
  <PropertyGroup Label="Globals">
    <WindowsTargetPlatformVersion>10.0.26100.0</WindowsTargetPlatformVersion>
  </PropertyGroup>
  <PropertyGroup>
    <LegitimateUnlabeledProperty>value</LegitimateUnlabeledProperty>
  </PropertyGroup>
</Project>
'@
$projectMetadata = Get-MsvcProjectMetadata `
    -Project $projectFixture `
    -TargetName 'SyntheticTarget' `
    -ExpectedWindowsSdkVersion '10.0.26100.0'
if ($projectMetadata.WindowsSdkVersion -cne '10.0.26100.0') {
    throw "MSVC project parser returned the wrong SDK: $($projectMetadata.WindowsSdkVersion)"
}
$projectFixture.SelectSingleNode("//*[local-name()='PlatformToolset']").InnerText = 'v142'
$toolsetRejected = $false
try {
    [void](Get-MsvcProjectMetadata `
        -Project $projectFixture `
        -TargetName 'SyntheticTarget' `
        -ExpectedWindowsSdkVersion '10.0.26100.0')
}
catch {
    $toolsetRejected = $_.Exception.Message -match 'PlatformToolset must be v143'
}
if (-not $toolsetRejected) {
    throw 'MSVC project parser must reject a target-level PlatformToolset override.'
}
$projectFixture.SelectSingleNode("//*[local-name()='PlatformToolset']").InnerText = 'v143'
$sdkDriftRejected = $false
try {
    [void](Get-MsvcProjectMetadata `
        -Project $projectFixture `
        -TargetName 'SyntheticTarget' `
        -ExpectedWindowsSdkVersion '10.0.22621.0')
}
catch {
    $sdkDriftRejected = $_.Exception.Message -match 'WindowsTargetPlatformVersion drift'
}
if (-not $sdkDriftRejected) {
    throw 'MSVC project parser must reject a WindowsTargetPlatformVersion different from the selected SDK.'
}
$projectFixture.SelectSingleNode("//*[local-name()='PreferredToolArchitecture']").InnerText = 'x86'
$preferredArchitectureRejected = $false
try {
    [void](Get-MsvcProjectMetadata `
        -Project $projectFixture `
        -TargetName 'SyntheticTarget' `
        -ExpectedWindowsSdkVersion '10.0.26100.0')
}
catch {
    $preferredArchitectureRejected = $_.Exception.Message -match 'PreferredToolArchitecture must be x64'
}
if (-not $preferredArchitectureRejected) {
    throw 'MSVC project parser must reject PreferredToolArchitecture other than x64.'
}

$linkIncrementalFunctions = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Assert-MsvcLinkIncrementalContract'
}, $true))
if ($linkIncrementalFunctions.Count -ne 1) {
    throw 'Build wrapper must define Assert-MsvcLinkIncrementalContract exactly once.'
}
Invoke-Expression $linkIncrementalFunctions[0].Extent.Text
[xml]$globalLinkFixture = @'
<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <PropertyGroup>
    <LinkIncremental>false</LinkIncremental>
  </PropertyGroup>
</Project>
'@
Assert-MsvcLinkIncrementalContract -Project $globalLinkFixture -TargetName 'SyntheticTarget'
$globalLinkFixture.Project.PropertyGroup.SetAttribute('Condition', "'`$(Configuration)|`$(Platform)'=='Debug|x64'")
$debugConditionRejected = $false
try {
    Assert-MsvcLinkIncrementalContract -Project $globalLinkFixture -TargetName 'SyntheticTarget'
}
catch {
    $debugConditionRejected = $_.Exception.Message -match 'condition must be empty or exact Release\|x64'
}
if (-not $debugConditionRejected) {
    throw 'LinkIncremental contract must reject a Debug-conditioned node.'
}
[xml]$duplicateLinkFixture = @'
<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <PropertyGroup><LinkIncremental>false</LinkIncremental></PropertyGroup>
  <PropertyGroup><LinkIncremental>false</LinkIncremental></PropertyGroup>
</Project>
'@
$duplicateLinkRejected = $false
try {
    Assert-MsvcLinkIncrementalContract -Project $duplicateLinkFixture -TargetName 'SyntheticTarget'
}
catch {
    $duplicateLinkRejected = $_.Exception.Message -match 'exactly one LinkIncremental'
}
if (-not $duplicateLinkRejected) {
    throw 'LinkIncremental contract must reject a second node.'
}

[xml]$verifiedSourceProjectFixture = @'
<Project>
  <ItemGroup>
    <ClCompile Include="C:\verified-snapshot\src\one.cpp" />
    <ClCompile Include="C:\verified-snapshot\src\two.cpp" />
  </ItemGroup>
</Project>
'@
[void](Assert-MsvcVerifiedProjectSources `
    -Project $verifiedSourceProjectFixture `
    -TargetName 'SyntheticDependency' `
    -VerifiedSourceRoot 'C:\verified-snapshot')
$attackerCompileNode = $verifiedSourceProjectFixture.CreateElement('ClCompile')
$attackerCompileNode.SetAttribute('Include', 'C:\attacker\attacker.cpp')
[void]$verifiedSourceProjectFixture.Project.ItemGroup.AppendChild($attackerCompileNode)
$mixedSourceRejected = $false
try {
    [void](Assert-MsvcVerifiedProjectSources `
        -Project $verifiedSourceProjectFixture `
        -TargetName 'SyntheticDependency' `
        -VerifiedSourceRoot 'C:\verified-snapshot')
}
catch {
    $mixedSourceRejected = $_.Exception.Message -match 'outside its verified snapshot'
}
if (-not $mixedSourceRejected) {
    throw 'Dependency project source audit accepted valid snapshot sources mixed with attacker.cpp.'
}

[xml]$exactSourceProjectFixture = @'
<Project>
  <ItemGroup>
    <ClCompile Include="C:\reviewed-repo\native\one.cpp" />
    <ClCompile Include="C:\reviewed-repo\native\two.cpp" />
  </ItemGroup>
</Project>
'@
[void](Assert-MsvcExactProjectSources `
    -Project $exactSourceProjectFixture `
    -TargetName 'SyntheticLocalTarget' `
    -RepositoryRoot 'C:\reviewed-repo' `
    -ExpectedRelativeSources @('native\one.cpp', 'native\two.cpp'))
$localAttackerNode = $exactSourceProjectFixture.CreateElement('ClCompile')
$localAttackerNode.SetAttribute('Include', 'C:\attacker\attacker.cpp')
[void]$exactSourceProjectFixture.Project.ItemGroup.AppendChild($localAttackerNode)
$localMixedSourceRejected = $false
try {
    [void](Assert-MsvcExactProjectSources `
        -Project $exactSourceProjectFixture `
        -TargetName 'SyntheticLocalTarget' `
        -RepositoryRoot 'C:\reviewed-repo' `
        -ExpectedRelativeSources @('native\one.cpp', 'native\two.cpp'))
}
catch {
    $localMixedSourceRejected = $_.Exception.Message -match 'exact reviewed source allowlist'
}
if (-not $localMixedSourceRejected) {
    throw 'Local project source audit accepted reviewed sources mixed with attacker.cpp.'
}

$aggregateSourceFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("freebuild-aggregate-source-{0}" -f [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($aggregateSourceFixtureRoot)
try {
    $aggregateBuildRoot = Join-Path $aggregateSourceFixtureRoot 'build'
    $aggregateRepositoryRoot = Join-Path $aggregateSourceFixtureRoot 'repository'
    $aggregateDependencyRoots = @{
        'safetyhook' = Join-Path $aggregateSourceFixtureRoot 'safetyhook'
        'Zydis' = Join-Path $aggregateSourceFixtureRoot 'zydis'
        'Zycore' = Join-Path $aggregateSourceFixtureRoot 'zycore'
    }
    foreach ($directory in @($aggregateBuildRoot, $aggregateRepositoryRoot) + @($aggregateDependencyRoots.Values)) {
        [void][IO.Directory]::CreateDirectory($directory)
    }
    foreach ($targetName in $ExpectedRuntimeProjects) {
        $projectPath = Join-Path $aggregateBuildRoot ([string]$ExpectedRuntimeProjectPaths[$targetName])
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $projectPath))
        $projectDocument = [xml]@'
<Project>
  <PropertyGroup><PreferredToolArchitecture>x64</PreferredToolArchitecture></PropertyGroup>
  <PropertyGroup Label="Globals"><WindowsTargetPlatformVersion>10.0.26100.0</WindowsTargetPlatformVersion></PropertyGroup>
  <PropertyGroup Condition="'$(Configuration)|$(Platform)'=='Release|x64'" Label="Configuration"><PlatformToolset>v143</PlatformToolset></PropertyGroup>
  <ItemGroup />
</Project>
'@
        $projectItemGroup = $projectDocument.SelectSingleNode("/*[local-name()='Project']/*[local-name()='ItemGroup']")
        $relativeSources = if ($ExpectedLocalProjectSources.Contains($targetName)) {
            @($ExpectedLocalProjectSources[$targetName])
        }
        else {
            @('src\reviewed.cpp')
        }
        foreach ($relativeSource in $relativeSources) {
            $sourceRoot = if ($ExpectedLocalProjectSources.Contains($targetName)) {
                $aggregateRepositoryRoot
            }
            else {
                [string]$aggregateDependencyRoots[$targetName]
            }
            $compileNode = $projectDocument.CreateElement('ClCompile')
            $compileNode.SetAttribute('Include', [IO.Path]::GetFullPath((Join-Path $sourceRoot $relativeSource)))
            [void]$projectItemGroup.AppendChild($compileNode)
        }
        $projectDocument.Save($projectPath)
    }
    $aggregateEvidence = @(Assert-AllMsvcSourceContracts `
        -BuildRoot $aggregateBuildRoot `
        -RepositoryRoot $aggregateRepositoryRoot `
        -VerifiedSafetyHookPath $aggregateDependencyRoots.safetyhook `
        -VerifiedZydisPath $aggregateDependencyRoots.Zydis `
        -VerifiedZycorePath $aggregateDependencyRoots.Zycore `
        -ExpectedWindowsSdkVersion '10.0.26100.0')
    if ($aggregateEvidence.Count -ne 1 -or $aggregateEvidence[0] -cne 'MSVC_SOURCE_CONTRACTS_BEFORE_BUILD=7/7') {
        throw 'Aggregate MSVC source audit did not emit its exact seven-project evidence.'
    }

    $attackedProjectPath = Join-Path $aggregateBuildRoot ([string]$ExpectedRuntimeProjectPaths.FreeBuildNative)
    [xml]$attackedProject = [IO.File]::ReadAllText($attackedProjectPath)
    $attackerNode = $attackedProject.CreateElement('ClCompile')
    $attackerNode.SetAttribute('Include', 'C:\attacker\attacker.cpp')
    [void]$attackedProject.SelectSingleNode("/*[local-name()='Project']/*[local-name()='ItemGroup']").AppendChild($attackerNode)
    $attackedProject.Save($attackedProjectPath)
    $aggregateAttackRejected = $false
    try {
        [void](Assert-AllMsvcSourceContracts `
            -BuildRoot $aggregateBuildRoot `
            -RepositoryRoot $aggregateRepositoryRoot `
            -VerifiedSafetyHookPath $aggregateDependencyRoots.safetyhook `
            -VerifiedZydisPath $aggregateDependencyRoots.Zydis `
            -VerifiedZycorePath $aggregateDependencyRoots.Zycore `
            -ExpectedWindowsSdkVersion '10.0.26100.0')
    }
    catch {
        $aggregateAttackRejected = $_.Exception.Message -match 'exact reviewed source allowlist'
    }
    if (-not $aggregateAttackRejected) {
        throw 'Aggregate MSVC source audit accepted an attacker source in a local project.'
    }
}
finally {
    Remove-Item -LiteralPath $aggregateSourceFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$verifierOutputFunctions = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Get-NativeVerifierSha256FromOutput'
}, $true))
if ($verifierOutputFunctions.Count -ne 1) {
    throw 'Build wrapper must define Get-NativeVerifierSha256FromOutput exactly once.'
}
Invoke-Expression $verifierOutputFunctions[0].Extent.Text
$fixtureHash = 'A' * 64
foreach ($lineEndingCase in @(
    "before`nNATIVE_BINARY_SHA256=$fixtureHash`nafter`n",
    "before`r`nNATIVE_BINARY_SHA256=$fixtureHash`r`nafter`r`n"
)) {
    $parsedHash = Get-NativeVerifierSha256FromOutput -Output $lineEndingCase -Context 'synthetic verifier'
    if ($parsedHash -cne $fixtureHash) {
        throw 'Formal verifier parser must accept one exact LF or CRLF hash record.'
    }
}
foreach ($rejectedVerifierOutput in @(
    "NATIVE_BINARY_SHA256=$fixtureHash`nNATIVE_BINARY_SHA256=$fixtureHash`n",
    "NATIVE_BINARY_SHA256=$($fixtureHash.ToLowerInvariant())`n",
    "garbage-NATIVE_BINARY_SHA256=$fixtureHash`n",
    "NATIVE_BINARY_SHA256=$fixtureHash-garbage`n"
)) {
    $verifierOutputRejected = $false
    try {
        [void](Get-NativeVerifierSha256FromOutput -Output $rejectedVerifierOutput -Context 'synthetic verifier')
    }
    catch {
        $verifierOutputRejected = $_.Exception.Message -match 'exactly one uppercase SHA-256 record'
    }
    if (-not $verifierOutputRejected) {
        throw 'Formal verifier parser accepted duplicate, lowercase, or same-line-garbage hash output.'
    }
}

Write-Output 'PASS: native build wrapper source contract'

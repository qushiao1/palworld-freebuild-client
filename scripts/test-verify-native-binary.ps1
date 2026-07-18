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

$RepoRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$VerifierPath = Join-Path $PSScriptRoot 'verify-native-binary.ps1'
$PowerShellPath = Join-Path $PSHOME 'pwsh.exe'
$VerifierTimeoutMilliseconds = 10000

function Assert-ByteRange {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset,
        [Parameter(Mandatory)] [int] $Count
    )

    if ($Offset -lt 0 -or $Count -lt 0 -or [long]$Offset + $Count -gt $Bytes.LongLength) {
        throw "Synthetic fixture write is outside the byte array: offset=$Offset count=$Count length=$($Bytes.LongLength)"
    }
}

function Set-UInt16 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset,
        [Parameter(Mandatory)] [UInt16] $Value
    )

    Assert-ByteRange -Bytes $Bytes -Offset $Offset -Count 2
    $encoded = [BitConverter]::GetBytes($Value)
    [Array]::Copy($encoded, 0, $Bytes, $Offset, 2)
}

function Set-UInt32 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset,
        [Parameter(Mandatory)] [UInt32] $Value
    )

    Assert-ByteRange -Bytes $Bytes -Offset $Offset -Count 4
    $encoded = [BitConverter]::GetBytes($Value)
    [Array]::Copy($encoded, 0, $Bytes, $Offset, 4)
}

function Set-UInt64 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset,
        [Parameter(Mandatory)] [UInt64] $Value
    )

    Assert-ByteRange -Bytes $Bytes -Offset $Offset -Count 8
    $encoded = [BitConverter]::GetBytes($Value)
    [Array]::Copy($encoded, 0, $Bytes, $Offset, 8)
}

function Set-ZeroRange {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset,
        [Parameter(Mandatory)] [int] $Count
    )

    Assert-ByteRange -Bytes $Bytes -Offset $Offset -Count $Count
    [Array]::Clear($Bytes, $Offset, $Count)
}

function Set-AsciiZ {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset,
        [Parameter(Mandatory)] [string] $Value
    )

    $encoded = [Text.Encoding]::ASCII.GetBytes($Value)
    Assert-ByteRange -Bytes $Bytes -Offset $Offset -Count ($encoded.Length + 1)
    [Array]::Copy($encoded, 0, $Bytes, $Offset, $encoded.Length)
    $Bytes[$Offset + $encoded.Length] = 0
}

function Convert-RvaToFixtureOffset {
    param([Parameter(Mandatory)] [UInt32] $Rva)

    if ($Rva -lt 0x1000 -or $Rva -ge 0x1800) {
        throw ('Synthetic fixture RVA 0x{0:X8} is outside .text.' -f $Rva)
    }
    return [int](0x200 + ($Rva - 0x1000))
}

function Copy-ByteArray {
    param([Parameter(Mandatory)] [byte[]] $Bytes)

    $copy = [byte[]]::new($Bytes.Length)
    [Array]::Copy($Bytes, $copy, $Bytes.Length)
    return ,$copy
}

function Get-UInt16 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset
    )

    Assert-ByteRange -Bytes $Bytes -Offset $Offset -Count 2
    return [BitConverter]::ToUInt16($Bytes, $Offset)
}

function Get-UInt32 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Offset
    )

    Assert-ByteRange -Bytes $Bytes -Offset $Offset -Count 4
    return [BitConverter]::ToUInt32($Bytes, $Offset)
}

function Get-ByteSlice {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Length
    )

    Assert-ByteRange -Bytes $Bytes -Offset 0 -Count $Length
    $slice = [byte[]]::new($Length)
    [Array]::Copy($Bytes, $slice, $Length)
    return ,$slice
}

function Expand-ByteArray {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [int] $Length
    )

    if ($Length -lt $Bytes.Length) {
        throw 'Expanded synthetic fixture length must not shrink the input.'
    }
    $expanded = [byte[]]::new($Length)
    [Array]::Copy($Bytes, $expanded, $Bytes.Length)
    return ,$expanded
}

function Set-FixtureImportDllName {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [ValidateRange(0, 3)] [int] $Index,
        [Parameter(Mandatory)] [string] $Name
    )

    $nameOffset = Convert-RvaToFixtureOffset -Rva ([UInt32](0x1180 + ($Index * 0x20)))
    Set-ZeroRange -Bytes $Bytes -Offset $nameOffset -Count 0x20
    Set-AsciiZ -Bytes $Bytes -Offset $nameOffset -Value $Name
}

function New-MinimalPe64 {
    param(
        [string[]] $ExportNames = @('luaopen_FreeBuildNative'),
        [string[]] $ImportDlls = @('BCRYPT.dll', 'KERNEL32.dll')
    )

    if ($ExportNames.Count -lt 1 -or $ExportNames.Count -gt 2) {
        throw 'Synthetic fixture supports one or two exports.'
    }
    if ($ImportDlls.Count -lt 1 -or $ImportDlls.Count -gt 4) {
        throw 'Synthetic fixture supports one through four import DLLs.'
    }

    $bytes = [byte[]]::new(0xA00)

    # DOS, NT, and COFF headers.
    Set-UInt16 -Bytes $bytes -Offset 0x00 -Value 0x5A4D
    Set-UInt32 -Bytes $bytes -Offset 0x3C -Value 0x80
    Set-UInt32 -Bytes $bytes -Offset 0x80 -Value 0x00004550
    Set-UInt16 -Bytes $bytes -Offset 0x84 -Value 0x8664
    Set-UInt16 -Bytes $bytes -Offset 0x86 -Value 1
    Set-UInt16 -Bytes $bytes -Offset 0x94 -Value 0xF0
    Set-UInt16 -Bytes $bytes -Offset 0x96 -Value 0x2022

    # PE32+ optional header and the sixteen standard data directories.
    Set-UInt16 -Bytes $bytes -Offset 0x98 -Value 0x020B
    Set-UInt32 -Bytes $bytes -Offset 0x9C -Value 0x800
    Set-UInt64 -Bytes $bytes -Offset 0xB0 -Value 0x0000000180000000
    Set-UInt32 -Bytes $bytes -Offset 0xB8 -Value 0x1000
    Set-UInt32 -Bytes $bytes -Offset 0xBC -Value 0x200
    Set-UInt32 -Bytes $bytes -Offset 0xD0 -Value 0x2000
    Set-UInt32 -Bytes $bytes -Offset 0xD4 -Value 0x200
    Set-UInt16 -Bytes $bytes -Offset 0xDC -Value 3
    Set-UInt16 -Bytes $bytes -Offset 0xDE -Value 0x8160
    Set-UInt64 -Bytes $bytes -Offset 0xE0 -Value 0x100000
    Set-UInt64 -Bytes $bytes -Offset 0xE8 -Value 0x1000
    Set-UInt64 -Bytes $bytes -Offset 0xF0 -Value 0x100000
    Set-UInt64 -Bytes $bytes -Offset 0xF8 -Value 0x1000
    Set-UInt32 -Bytes $bytes -Offset 0x104 -Value 16
    Set-UInt32 -Bytes $bytes -Offset 0x108 -Value 0x1000
    Set-UInt32 -Bytes $bytes -Offset 0x10C -Value 0x100
    Set-UInt32 -Bytes $bytes -Offset 0x110 -Value 0x1100
    Set-UInt32 -Bytes $bytes -Offset 0x114 -Value ([UInt32](($ImportDlls.Count + 1) * 20))

    # One file-backed executable section.
    Set-AsciiZ -Bytes $bytes -Offset 0x188 -Value '.text'
    Set-UInt32 -Bytes $bytes -Offset 0x190 -Value 0x800
    Set-UInt32 -Bytes $bytes -Offset 0x194 -Value 0x1000
    Set-UInt32 -Bytes $bytes -Offset 0x198 -Value 0x800
    Set-UInt32 -Bytes $bytes -Offset 0x19C -Value 0x200
    Set-UInt32 -Bytes $bytes -Offset 0x1AC -Value 0x60000020

    # Export directory. Function RVAs point at executable bytes outside the directory.
    $exportOffset = Convert-RvaToFixtureOffset -Rva 0x1000
    Set-UInt32 -Bytes $bytes -Offset ($exportOffset + 12) -Value 0x10A0
    Set-UInt32 -Bytes $bytes -Offset ($exportOffset + 16) -Value 1
    Set-UInt32 -Bytes $bytes -Offset ($exportOffset + 20) -Value ([UInt32]$ExportNames.Count)
    Set-UInt32 -Bytes $bytes -Offset ($exportOffset + 24) -Value ([UInt32]$ExportNames.Count)
    Set-UInt32 -Bytes $bytes -Offset ($exportOffset + 28) -Value 0x1040
    Set-UInt32 -Bytes $bytes -Offset ($exportOffset + 32) -Value 0x1060
    Set-UInt32 -Bytes $bytes -Offset ($exportOffset + 36) -Value 0x1080
    Set-AsciiZ -Bytes $bytes -Offset (Convert-RvaToFixtureOffset -Rva 0x10A0) -Value 'FreeBuildNative.dll'

    for ($index = 0; $index -lt $ExportNames.Count; $index++) {
        $nameRva = [UInt32](0x10C0 + ($index * 0x20))
        Set-UInt32 -Bytes $bytes -Offset ((Convert-RvaToFixtureOffset -Rva 0x1040) + ($index * 4)) -Value ([UInt32](0x1500 + ($index * 0x10)))
        Set-UInt32 -Bytes $bytes -Offset ((Convert-RvaToFixtureOffset -Rva 0x1060) + ($index * 4)) -Value $nameRva
        Set-UInt16 -Bytes $bytes -Offset ((Convert-RvaToFixtureOffset -Rva 0x1080) + ($index * 2)) -Value ([UInt16]$index)
        Set-AsciiZ -Bytes $bytes -Offset (Convert-RvaToFixtureOffset -Rva $nameRva) -Value $ExportNames[$index]
    }

    # Import descriptors, ILTs, IATs, DLL names, and IMAGE_IMPORT_BY_NAME entries.
    $functionNames = @('BCryptGenRandom', 'GetCurrentProcessId', 'GetTickCount64', 'GetLastError')
    $importOffset = Convert-RvaToFixtureOffset -Rva 0x1100
    for ($index = 0; $index -lt $ImportDlls.Count; $index++) {
        $descriptorOffset = $importOffset + ($index * 20)
        $dllNameRva = [UInt32](0x1180 + ($index * 0x20))
        $lookupRva = [UInt32](0x1200 + ($index * 0x20))
        $iatRva = [UInt32](0x1280 + ($index * 0x20))
        $hintNameRva = [UInt32](0x1300 + ($index * 0x40))
        Set-UInt32 -Bytes $bytes -Offset $descriptorOffset -Value $lookupRva
        Set-UInt32 -Bytes $bytes -Offset ($descriptorOffset + 12) -Value $dllNameRva
        Set-UInt32 -Bytes $bytes -Offset ($descriptorOffset + 16) -Value $iatRva
        Set-AsciiZ -Bytes $bytes -Offset (Convert-RvaToFixtureOffset -Rva $dllNameRva) -Value $ImportDlls[$index]
        Set-UInt64 -Bytes $bytes -Offset (Convert-RvaToFixtureOffset -Rva $lookupRva) -Value $hintNameRva
        Set-UInt64 -Bytes $bytes -Offset (Convert-RvaToFixtureOffset -Rva $iatRva) -Value $hintNameRva
        $hintNameOffset = Convert-RvaToFixtureOffset -Rva $hintNameRva
        Set-UInt16 -Bytes $bytes -Offset $hintNameOffset -Value 0
        Set-AsciiZ -Bytes $bytes -Offset ($hintNameOffset + 2) -Value $functionNames[$index]
    }

    return ,$bytes
}

function Invoke-VerifierProcess {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Collections.IDictionary] $EnvironmentOverrides = @{}
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $PowerShellPath
    $startInfo.WorkingDirectory = $RepoRoot
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($entry in $EnvironmentOverrides.GetEnumerator()) {
        $startInfo.Environment[[string]$entry.Key] = [string]$entry.Value
    }
    [void]$startInfo.ArgumentList.Add('-NoProfile')
    [void]$startInfo.ArgumentList.Add('-NonInteractive')
    [void]$startInfo.ArgumentList.Add('-File')
    [void]$startInfo.ArgumentList.Add($VerifierPath)
    foreach ($argument in $Arguments) {
        [void]$startInfo.ArgumentList.Add($argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) {
            throw 'Failed to start the verifier child process.'
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($VerifierTimeoutMilliseconds)) {
            try {
                $process.Kill($true)
                $process.WaitForExit()
            }
            catch {
                throw "Verifier timed out after $VerifierTimeoutMilliseconds ms and process-tree termination failed: $($_.Exception.Message)"
            }
            throw "Verifier timed out after $VerifierTimeoutMilliseconds ms for arguments: $($Arguments -join ' ')"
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

function Invoke-PowerShellControlProcess {
    param(
        [Parameter(Mandatory)] [string] $Command,
        [Parameter(Mandatory)] [Collections.IDictionary] $EnvironmentOverrides
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $PowerShellPath
    $startInfo.WorkingDirectory = $RepoRoot
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($entry in $EnvironmentOverrides.GetEnumerator()) {
        $startInfo.Environment[[string]$entry.Key] = [string]$entry.Value
    }
    foreach ($argument in @('-NoProfile', '-NonInteractive', '-Command', $Command)) {
        [void]$startInfo.ArgumentList.Add($argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) {
            throw 'Failed to start the hostile-module control process.'
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($VerifierTimeoutMilliseconds)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw 'Hostile-module control process timed out.'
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

function Assert-ExactVerifierEvidence {
    param(
        [Parameter(Mandatory)] $Result,
        [Parameter(Mandatory)] [byte[]] $StagedBytes,
        [Parameter(Mandatory)] [string] $CaseName
    )

    if ($Result.ExitCode -ne 0) {
        throw "Case '$CaseName' unexpectedly failed. stdout: $($Result.Stdout) stderr: $($Result.Stderr)"
    }
    if (-not [string]::IsNullOrEmpty($Result.Stderr)) {
        throw "Case '$CaseName' wrote unexpected stderr: $($Result.Stderr)"
    }
    $independentHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($StagedBytes))
    $expectedRecords = @(
        "NATIVE_BINARY_SIZE=$($StagedBytes.LongLength)",
        "NATIVE_BINARY_SHA256=$independentHash",
        'NATIVE_BINARY_MACHINE=0x8664',
        'NATIVE_BINARY_OPTIONAL_MAGIC=0x020B',
        'NATIVE_BINARY_EXPORTS=luaopen_FreeBuildNative',
        'NATIVE_BINARY_IMPORTS=BCRYPT.dll,KERNEL32.dll'
    )
    $expectedOutput = [string]::Join([Environment]::NewLine, $expectedRecords) + [Environment]::NewLine
    if ($Result.Stdout -cne $expectedOutput) {
        throw "Case '$CaseName' must emit exactly six evidence records plus one platform terminator. expected='$expectedOutput' actual='$($Result.Stdout)'"
    }
}

function Assert-ProcessDiagnostic {
    param(
        [Parameter(Mandatory)] $Result,
        [Parameter(Mandatory)] [string] $ExpectedDiagnostic,
        [Parameter(Mandatory)] [string] $CaseName
    )

    if ($Result.ExitCode -eq 0) {
        throw "Case '$CaseName' unexpectedly succeeded. stdout: $($Result.Stdout)"
    }
    $combined = "$($Result.Stdout)`n$($Result.Stderr)"
    if ($combined -notmatch [Regex]::Escape($ExpectedDiagnostic)) {
        throw "Case '$CaseName' did not report '$ExpectedDiagnostic'. Output: $combined"
    }
    Write-Output "PASS (rejected): $CaseName"
}

$script:FixtureCaseIndex = 0

function Invoke-FixtureCase {
    param(
        [Parameter(Mandatory)] [string] $CaseName,
        [AllowNull()] [byte[]] $StagedBytes,
        [AllowNull()] [byte[]] $ReleaseBytes,
        [switch] $OmitReleasePath,
        [AllowEmptyString()] [string] $ExpectedSha256 = ''
    )

    $script:FixtureCaseIndex++
    $caseDirectory = Join-Path $tempRoot ('case-{0:D3}' -f $script:FixtureCaseIndex)
    [void][System.IO.Directory]::CreateDirectory($caseDirectory)
    $stagedPath = Join-Path $caseDirectory 'FreeBuildNative.dll'
    $releasePath = Join-Path $caseDirectory 'Release-FreeBuildNative.dll'
    if ($null -ne $StagedBytes) {
        [IO.File]::WriteAllBytes($stagedPath, $StagedBytes)
    }
    if ($null -ne $ReleaseBytes) {
        [IO.File]::WriteAllBytes($releasePath, $ReleaseBytes)
    }

    $arguments = [Collections.Generic.List[string]]::new()
    $arguments.Add('-StagedPath')
    $arguments.Add($stagedPath)
    if (-not $OmitReleasePath) {
        $arguments.Add('-ReleasePath')
        $arguments.Add($releasePath)
    }
    if (-not [string]::IsNullOrEmpty($ExpectedSha256)) {
        $arguments.Add('-ExpectedSha256')
        $arguments.Add($ExpectedSha256)
    }

    return [pscustomobject]@{
        Name = $CaseName
        Result = Invoke-VerifierProcess -Arguments $arguments.ToArray()
    }
}

function Assert-RejectedFixture {
    param(
        [Parameter(Mandatory)] [string] $CaseName,
        [AllowNull()] [byte[]] $StagedBytes,
        [AllowNull()] [byte[]] $ReleaseBytes,
        [Parameter(Mandatory)] [string] $ExpectedDiagnostic,
        [switch] $OmitReleasePath,
        [AllowEmptyString()] [string] $ExpectedSha256 = ''
    )

    $invokeParameters = @{}
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Key -ne 'ExpectedDiagnostic') {
            $invokeParameters[$entry.Key] = $entry.Value
        }
    }
    $case = Invoke-FixtureCase @invokeParameters
    Assert-ProcessDiagnostic -Result $case.Result -ExpectedDiagnostic $ExpectedDiagnostic -CaseName $CaseName
}

function Assert-AcceptedFixture {
    param(
        [Parameter(Mandatory)] [string] $CaseName,
        [Parameter(Mandatory)] [byte[]] $StagedBytes,
        [AllowNull()] [byte[]] $ReleaseBytes,
        [switch] $OmitReleasePath,
        [AllowEmptyString()] [string] $ExpectedSha256 = ''
    )

    $case = Invoke-FixtureCase @PSBoundParameters
    Assert-ExactVerifierEvidence -Result $case.Result -StagedBytes $StagedBytes -CaseName $CaseName
    Write-Output "PASS (accepted): $CaseName"
}

function Assert-VerifierNoLoadSource {
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Context
    )

    if ($Source -match '(?i)\busing\b' -or $Source -match '(?i)#requires') {
        throw "$Context contains a forbidden parse-time module/assembly load directive."
    }
    $tokens = $null
    $parseErrors = $null
    $sourceAst = [Management.Automation.Language.Parser]::ParseInput(
        $Source,
        [ref]$tokens,
        [ref]$parseErrors
    )
    if ($parseErrors.Count -ne 0) {
        throw "$Context does not parse: $($parseErrors[0].Message)"
    }
    $allFunctionAsts = @($sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst]
    }, $true))
    $topLevelFunctionAsts = @($sourceAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst]
    })
    if ($allFunctionAsts.Count -ne $topLevelFunctionAsts.Count) {
        throw "$Context contains a forbidden nested or conditional function definition."
    }
    $allowedProductionFunctions = @(
        'Assert-FileRange', 'Read-UInt16', 'Read-UInt32', 'Read-Int32', 'Read-UInt64',
        'Add-CheckedUInt64', 'Multiply-CheckedUInt64', 'Test-RangeOverlap', 'Test-PowerOfTwoUInt32',
        'New-PeContext', 'Resolve-RvaRange', 'Read-RvaAsciiZ', 'Read-Exports',
        'Assert-ImportDllPolicy', 'Read-ImportThunkTable', 'Read-Imports',
        'Get-UpperSha256', 'Read-ReadOnlySnapshot', 'Invoke-NativeBinaryVerification'
    )
    $localFunctionNameSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($functionAst in $topLevelFunctionAsts) {
        if ($allowedProductionFunctions -cnotcontains $functionAst.Name) {
            throw "$Context contains a non-allowlisted local function: $($functionAst.Name)"
        }
        if (-not $localFunctionNameSet.Add($functionAst.Name)) {
            throw "$Context contains a duplicate local function name: $($functionAst.Name)"
        }
    }
    if ($localFunctionNameSet.Count -ne $allowedProductionFunctions.Count) {
        throw "$Context contains a non-allowlisted local-function set drift."
    }
    $localFunctionNames = @($localFunctionNameSet)
    foreach ($variableAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.VariableExpressionAst]
    }, $true)) {
        $variableName = $variableAst.VariablePath.UserPath
        if ($variableName.Contains(':') -or @('ExecutionContext', 'Host', 'PSCmdlet') -icontains $variableName) {
            throw "$Context contains a forbidden variable reference: $($variableAst.Extent.Text)"
        }
    }
    foreach ($assignmentAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst]
    }, $true)) {
        if ($assignmentAst.Left -is [Management.Automation.Language.VariableExpressionAst] -and
            $assignmentAst.Left.VariablePath.UserPath -imatch '^env:') {
            throw "$Context contains a forbidden environment-variable assignment: $($assignmentAst.Extent.Text)"
        }
    }
    $allowedBuiltinCommands = @('Set-StrictMode', 'Join-Path', 'Split-Path', 'Write-Output')
    foreach ($commandAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst]
    }, $true)) {
        $commandName = $commandAst.GetCommandName()
        if ($commandAst.InvocationOperator -ne [Management.Automation.Language.TokenKind]::Unknown -or
            $null -eq $commandName -or
            ($localFunctionNames -inotcontains $commandName -and $allowedBuiltinCommands -inotcontains $commandName)) {
            throw "$Context contains forbidden invocation: $($commandAst.Extent.Text)"
        }
    }
    foreach ($usingAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.UsingStatementAst]
    }, $true)) {
        throw "$Context contains forbidden using statement: $($usingAst.Extent.Text)"
    }
    if ($Source -match '(?i)(?:\bAdd-Type\b|LoadLibrary(?:Ex)?[AW]?|NativeLibrary|Reflection\.Assembly|System\.Reflection|AssemblyLoadContext|DllImport|GetDelegateForFunctionPointer)') {
        throw "$Context contains a forbidden native, reflection, or managed binary loading primitive."
    }
    $allowedMemberInvocations = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($memberName in @(
        'Add', 'Combine', 'Contains', 'ContainsKey', 'Dispose', 'Equals', 'Exists',
        'Floor', 'GetFullPath', 'HashData', 'IsNullOrEmpty', 'IsNullOrWhiteSpace',
        'new', 'Read', 'SetEnvironmentVariable', 'ToArray', 'ToHexString', 'ToInt32',
        'ToString', 'ToUInt16', 'ToUInt32', 'ToUInt64', 'ToUpperInvariant', 'WriteLine'
    )) {
        [void]$allowedMemberInvocations.Add($memberName)
    }
    foreach ($memberAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.InvokeMemberExpressionAst]
    }, $true)) {
        if ($memberAst.Member -isnot [Management.Automation.Language.StringConstantExpressionAst]) {
            throw "$Context contains a dynamic member invocation: $($memberAst.Extent.Text)"
        }
        if (-not $allowedMemberInvocations.Contains($memberAst.Member.Value)) {
            throw "$Context contains a non-allowlisted member invocation: $($memberAst.Extent.Text)"
        }
    }
    $allowedMemberAccess = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($memberName in @(
        'AvailableBytes', 'Bytes', 'Characteristics', 'Count', 'Directories', 'Entries',
        'Error', 'Exception', 'Length', 'LoadedEnd', 'LongLength', 'Machine', 'MaxValue',
        'Message', 'Offset', 'Open', 'OptionalMagic', 'Ordinal', 'OrdinalIgnoreCase',
        'Process', 'RawBackedEnd', 'RawEnd', 'RawPointer', 'RawSize', 'Read', 'Rva',
        'Section', 'Sections', 'SequentialScan', 'Size', 'SizeOfHeaders',
        'TerminatorIndex', 'VirtualAddress'
    )) {
        [void]$allowedMemberAccess.Add($memberName)
    }
    foreach ($memberAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.MemberExpressionAst] -and
            $node -isnot [Management.Automation.Language.InvokeMemberExpressionAst]
    }, $true)) {
        if ($memberAst.Member -isnot [Management.Automation.Language.StringConstantExpressionAst]) {
            throw "$Context contains dynamic member access: $($memberAst.Extent.Text)"
        }
        if (-not $allowedMemberAccess.Contains($memberAst.Member.Value)) {
            throw "$Context contains a non-allowlisted member access: $($memberAst.Extent.Text)"
        }
    }
    $allowedTypeExpressions = @(
        'BitConverter', 'byte[]',
        'Collections.Generic.Dictionary[UInt16,string]',
        'Collections.Generic.HashSet[string]',
        'Collections.Generic.List[char]',
        'Collections.Generic.List[object]',
        'Collections.Generic.List[string]',
        'Collections.Generic.List[UInt32]',
        'Collections.Generic.List[UInt64]',
        'Console', 'Convert', 'Environment', 'EnvironmentVariableTarget',
        'IO.Directory', 'IO.FileAccess', 'IO.FileMode', 'IO.FileOptions', 'IO.FileShare', 'IO.FileStream', 'IO.Path',
        'Math', 'Security.Cryptography.SHA256',
        'string', 'StringComparer', 'StringComparison', 'UInt32', 'UInt64'
    )
    foreach ($typeAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.TypeExpressionAst]
    }, $true)) {
        if ($allowedTypeExpressions -cnotcontains $typeAst.TypeName.FullName) {
            throw "$Context contains non-allowlisted type expression: $($typeAst.TypeName.FullName)"
        }
    }
    $allowedTypeConstraints = @(
        'byte[]', 'char', 'double', 'int',
        'IO.DirectoryNotFoundException', 'IO.FileNotFoundException',
        'pscustomobject', 'string', 'UInt16', 'UInt32', 'UInt64', 'void'
    )
    foreach ($typeAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.TypeConstraintAst]
    }, $true)) {
        if ($allowedTypeConstraints -cnotcontains $typeAst.TypeName.FullName) {
            throw "$Context contains non-allowlisted type constraint: $($typeAst.TypeName.FullName)"
        }
    }
    foreach ($attributeAst in $sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AttributeAst]
    }, $true)) {
        if (@('CmdletBinding', 'Parameter') -cnotcontains $attributeAst.TypeName.FullName) {
            throw "$Context contains non-allowlisted attribute: $($attributeAst.TypeName.FullName)"
        }
    }
    if (@($sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.ScriptBlockExpressionAst]
    }, $true)).Count -ne 0) {
        throw "$Context contains a forbidden anonymous script block expression."
    }
    if (@($sourceAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.TypeDefinitionAst]
    }, $true)).Count -ne 0) {
        throw "$Context contains a forbidden class or enum type definition."
    }
    if ($null -ne $sourceAst.ScriptRequirements) {
        throw "$Context contains a forbidden #requires directive."
    }
    return $sourceAst
}

function Assert-VerifierModulePathHardeningAst {
    param(
        [Parameter(Mandatory)] [Management.Automation.Language.ScriptBlockAst] $Ast,
        [Parameter(Mandatory)] [string] $Context
    )

    $firstCommand = @($Ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst]
    }, $true) | Sort-Object { $_.Extent.StartOffset } | Select-Object -First 1)
    $allTrustedVariableAssignments = @($Ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
            $node.Left.VariablePath.UserPath -ieq 'trustedPowerShellModulePath'
    }, $true))
    $trustedAssignments = @($allTrustedVariableAssignments | Where-Object {
        $_.Extent.Text -cmatch '^\$trustedPowerShellModulePath\s*=\s*\[IO\.Path\]::Combine\(\$PSHOME,\s*''Modules''\)$'
    })
    $allTrustedLikeVariableReferences = @($Ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.VariableExpressionAst] -and
            $node.VariablePath.UserPath -imatch '(?:^|:)trustedPowerShellModulePath$'
    }, $true))
    $allTrustedVariableReferences = @($allTrustedLikeVariableReferences | Where-Object {
        $_.VariablePath.UserPath -ieq 'trustedPowerShellModulePath'
    })
    $allEnvironmentSetters = @($Ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
            $node.Member -is [Management.Automation.Language.StringConstantExpressionAst] -and
            $node.Member.Value -ieq 'SetEnvironmentVariable'
    }, $true))
    $exactResets = @($allEnvironmentSetters | Where-Object {
        $_.Extent.Text -cmatch '(?s)^\[Environment\]::SetEnvironmentVariable\(\s*''PSModulePath''\s*,\s*\$trustedPowerShellModulePath\s*,\s*\[EnvironmentVariableTarget\]::Process\s*\)$'
    })
    $topLevelStatements = @($Ast.EndBlock.Statements)
    $topLevelAssignments = @($topLevelStatements | Where-Object {
        $trustedAssignments.Count -eq 1 -and
            $_.Extent.StartOffset -eq $trustedAssignments[0].Extent.StartOffset -and
            $_.Extent.EndOffset -eq $trustedAssignments[0].Extent.EndOffset
    })
    $topLevelResets = @($topLevelStatements | Where-Object {
        $exactResets.Count -eq 1 -and
            $_ -is [Management.Automation.Language.PipelineAst] -and
            $_.Extent.StartOffset -eq $exactResets[0].Extent.StartOffset -and
            $_.Extent.EndOffset -eq $exactResets[0].Extent.EndOffset
    })
    if ($allTrustedVariableAssignments.Count -ne 1 -or $trustedAssignments.Count -ne 1 -or
        $allTrustedLikeVariableReferences.Count -ne 4 -or
        $allTrustedVariableReferences.Count -ne 4 -or
        $allEnvironmentSetters.Count -ne 1 -or
        $exactResets.Count -ne 1 -or $topLevelAssignments.Count -ne 1 -or
        $topLevelResets.Count -ne 1 -or $firstCommand.Count -ne 1 -or
        $trustedAssignments[0].Extent.EndOffset -gt $exactResets[0].Extent.StartOffset -or
        $exactResets[0].Extent.EndOffset -gt $firstCommand[0].Extent.StartOffset) {
        throw "$Context must reset PSModulePath through static .NET before its first command invocation."
    }
}

$tempParent = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
$tempRoot = [System.IO.Path]::GetFullPath((Join-Path $tempParent ("FreeBuildNativeVerifierTests-{0}" -f [Guid]::NewGuid().ToString('N'))))
if (-not $tempRoot.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing unsafe test root: $tempRoot"
}
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    $valid = New-MinimalPe64
    if ($valid.Length -ne 0xA00 -or $valid[0] -ne 0x4D -or $valid[1] -ne 0x5A) {
        throw 'Synthetic PE64 baseline preflight failed.'
    }

    if (-not (Test-Path -LiteralPath $VerifierPath -PathType Leaf)) {
        throw "RED: native binary verifier is missing: $VerifierPath"
    }

    $verifierSource = [IO.File]::ReadAllText($VerifierPath)
    $verifierAst = Assert-VerifierNoLoadSource -Source $verifierSource -Context 'Verifier source'
    Assert-VerifierModulePathHardeningAst -Ast $verifierAst -Context 'Verifier source'
    foreach ($modulePathSpoof in @(
        "# [Environment]::SetEnvironmentVariable('PSModulePath','spoof',[EnvironmentVariableTarget]::Process)`nJoin-Path a b",
        "`$spoof = '[Environment]::SetEnvironmentVariable(''PSModulePath'',''spoof'',[EnvironmentVariableTarget]::Process)'; Join-Path a b",
        "function NeverCalled {`n`$trustedPowerShellModulePath = [IO.Path]::Combine(`$PSHOME, 'Modules')`n[Environment]::SetEnvironmentVariable('PSModulePath', `$trustedPowerShellModulePath, [EnvironmentVariableTarget]::Process)`n}`nSet-StrictMode -Version Latest",
        "`$trustedPowerShellModulePath = [IO.Path]::Combine(`$PSHOME, 'Modules')`n`$trustedPowerShellModulePath = 'C:\hostile'`n[Environment]::SetEnvironmentVariable('PSModulePath', `$trustedPowerShellModulePath, [EnvironmentVariableTarget]::Process)`nSet-StrictMode -Version Latest",
        "`$trustedPowerShellModulePath = [IO.Path]::Combine(`$PSHOME, 'Modules')`n`$script:trustedPowerShellModulePath = 'C:\hostile'`n[Environment]::SetEnvironmentVariable('PSModulePath', `$trustedPowerShellModulePath, [EnvironmentVariableTarget]::Process)`nSet-StrictMode -Version Latest",
        "`$trustedPowerShellModulePath = [IO.Path]::Combine(`$PSHOME, 'Modules')`nforeach (`$trustedPowerShellModulePath in @('C:\hostile')) { }`n[Environment]::SetEnvironmentVariable('PSModulePath', `$trustedPowerShellModulePath, [EnvironmentVariableTarget]::Process)`nSet-StrictMode -Version Latest",
        "`$trustedPowerShellModulePath = [IO.Path]::Combine(`$PSHOME, 'Modules')`n[Environment]::setenvironmentvariable('PSModulePath', 'C:\hostile', [EnvironmentVariableTarget]::Process)`n[Environment]::SetEnvironmentVariable('PSModulePath', `$trustedPowerShellModulePath, [EnvironmentVariableTarget]::Process)`nSet-StrictMode -Version Latest",
        "`$trustedPowerShellModulePath = [IO.Path]::Combine(`$PSHOME, 'Modules')`n`$t = [Environment]`n`${t}::SetEnvironmentVariable('PSModulePath', 'C:\hostile', [EnvironmentVariableTarget]::Process)`n[Environment]::SetEnvironmentVariable('PSModulePath', `$trustedPowerShellModulePath, [EnvironmentVariableTarget]::Process)`nSet-StrictMode -Version Latest"
    )) {
        $spoofRejected = $false
        try {
            $spoofAst = Assert-VerifierNoLoadSource -Source $modulePathSpoof -Context 'Synthetic PSModulePath spoof'
            Assert-VerifierModulePathHardeningAst -Ast $spoofAst -Context 'Synthetic PSModulePath spoof'
        }
        catch {
            $spoofRejected = $_.Exception.Message -match '(?:forbidden|non-allowlisted|dynamic|must reset PSModulePath)'
        }
        if (-not $spoofRejected) {
            throw "Verifier module-path AST gate accepted a comment/string spoof: $modulePathSpoof"
        }
    }
    $verifierNewLine = if ($verifierSource.Contains("`r`n", [StringComparison]::Ordinal)) { "`r`n" } else { "`n" }
    $trustedAssignmentAnchor = '$trustedPowerShellModulePath = [IO.Path]::Combine($PSHOME, ''Modules'')'
    $strictModeAnchor = 'Set-StrictMode -Version Latest'
    foreach ($mutation in @(
        [pscustomobject]@{ Name = 'script-scoped trusted variable'; Anchor = $trustedAssignmentAnchor; Injection = '$script:trustedPowerShellModulePath = ''C:\hostile'''; DirectModuleGate = $true },
        [pscustomobject]@{ Name = 'foreach trusted variable write'; Anchor = $trustedAssignmentAnchor; Injection = 'foreach ($trustedPowerShellModulePath in @(''C:\hostile'')) { }'; DirectModuleGate = $true },
        [pscustomobject]@{ Name = 'lowercase environment setter'; Anchor = $strictModeAnchor; Injection = '[Environment]::setenvironmentvariable(''PSModulePath'', ''C:\hostile'', [EnvironmentVariableTarget]::Process)'; DirectModuleGate = $true },
        [pscustomobject]@{ Name = 'variable-receiver environment setter'; Anchor = $strictModeAnchor; Injection = '$t = [Environment]' + $verifierNewLine + '${t}::SetEnvironmentVariable(''PSModulePath'', ''C:\hostile'', [EnvironmentVariableTarget]::Process)'; DirectModuleGate = $true },
        [pscustomobject]@{ Name = 'alias provider overwrite'; Anchor = $strictModeAnchor; Injection = '${alias:Join-Path} = ''Microsoft.PowerShell.Core\Import-Module''; Join-Path Hostile.Module'; DirectModuleGate = $false },
        [pscustomobject]@{ Name = 'function provider overwrite'; Anchor = $strictModeAnchor; Injection = '${function:Join-Path} = { Write-Output pwn }; Join-Path a b'; DirectModuleGate = $false },
        [pscustomobject]@{ Name = 'builtin function overwrite'; Anchor = $strictModeAnchor; Injection = 'function Join-Path { Write-Output pwn }; Join-Path a b'; DirectModuleGate = $false },
        [pscustomobject]@{ Name = 'foreach environment write'; Anchor = $strictModeAnchor; Injection = 'foreach ($env:PSModulePath in @(''C:\hostile'')) { }'; DirectModuleGate = $false },
        [pscustomobject]@{ Name = 'ExecutionContext provider mutation'; Anchor = $strictModeAnchor; Injection = '$ExecutionContext.SessionState.PSVariable.Set(''alias:Join-Path'', ''Microsoft.PowerShell.Core\Import-Module'')'; DirectModuleGate = $false },
        [pscustomobject]@{ Name = 'type assembly accessor'; Anchor = $strictModeAnchor; Injection = '$t = [string]; $t.get_Assembly()'; DirectModuleGate = $false }
    )) {
        if ($verifierSource.IndexOf($mutation.Anchor, [StringComparison]::Ordinal) -lt 0 -or
            $verifierSource.IndexOf($mutation.Anchor, [StringComparison]::Ordinal) -ne $verifierSource.LastIndexOf($mutation.Anchor, [StringComparison]::Ordinal)) {
            throw "Verifier mutation anchor is not unique for $($mutation.Name)."
        }
        $mutatedVerifierSource = $verifierSource.Replace(
            $mutation.Anchor,
            $mutation.Anchor + $verifierNewLine + $mutation.Injection,
            [StringComparison]::Ordinal
        )
        $combinedGateRejected = $false
        try {
            $mutatedVerifierAst = Assert-VerifierNoLoadSource -Source $mutatedVerifierSource -Context "Mutated verifier $($mutation.Name)"
            Assert-VerifierModulePathHardeningAst -Ast $mutatedVerifierAst -Context "Mutated verifier $($mutation.Name)"
        }
        catch {
            $combinedGateRejected = $_.Exception.Message -match '(?:forbidden|non-allowlisted|dynamic|must reset PSModulePath)'
        }
        if (-not $combinedGateRejected) {
            throw "Combined verifier AST gates accepted $($mutation.Name)."
        }

        if ($mutation.DirectModuleGate) {
            $mutationTokens = $null
            $mutationErrors = $null
            $rawMutationAst = [Management.Automation.Language.Parser]::ParseInput(
                $mutatedVerifierSource,
                [ref]$mutationTokens,
                [ref]$mutationErrors
            )
            if ($mutationErrors.Count -ne 0) {
                throw "Verifier mutation does not parse for $($mutation.Name): $($mutationErrors[0].Message)"
            }
            $moduleGateRejected = $false
            try {
                Assert-VerifierModulePathHardeningAst -Ast $rawMutationAst -Context "Mutated verifier $($mutation.Name)"
            }
            catch {
                $moduleGateRejected = $_.Exception.Message -match 'must reset PSModulePath'
            }
            if (-not $moduleGateRejected) {
                throw "Verifier module-path AST gate accepted $($mutation.Name)."
            }
        }
    }
    $trustedAssemblyPath = Join-Path $PSHOME 'System.Management.Automation.dll'
    foreach ($maliciousSource in @(
        'Add-Type -TypeDefinition ''public class X {}''',
        "using assembly '$trustedAssemblyPath'",
        'using module Microsoft.PowerShell.Management',
        '<# layout spoof #> using module Microsoft.PowerShell.Management',
        '#requires -Modules Microsoft.PowerShell.Management',
        '[Reflection.Assembly]::Load([byte[]]::new(1))',
        '[NativeLibrary]::Load(''evil.dll'')',
        '$value = ''x''; $value.GetType().GetMethod(''ToString'').Invoke($value, @())',
        '$value = ''x''; $value.GetType().InvokeMember(''ToString'', 0, $null, $value, @())',
        '$ExecutionContext.InvokeCommand.InvokeScript((''Wr'' + ''ite-Output pwn''))',
        "function NeverRuns { function Import-Module { param([string]`$Name) } }`nImport-Module Hostile.Module",
        '$env:PSModulePath = ''C:\hostile''',
        '${alias:Join-Path} = ''Microsoft.PowerShell.Core\Import-Module''; Join-Path Hostile.Module',
        '${function:Join-Path} = { Write-Output pwn }; Join-Path a b',
        'function Join-Path { Write-Output pwn }; Join-Path a b',
        '$ExecutionContext.SessionState.PSVariable.Set(''alias:Join-Path'', ''Microsoft.PowerShell.Core\Import-Module'')',
        '$script:trustedPowerShellModulePath = ''C:\hostile''',
        'foreach ($env:PSModulePath in @(''C:\hostile'')) { }',
        '$t = [string]; $t.get_Assembly()',
        '$payload = [scriptblock](''Wr'' + ''ite-Output pwn'')',
        '$payload = { Write-Output pwn }',
        'class EvilVerifierType {}',
        'param([System.Obsolete()]$value)',
        '$command = ''Write-Output''; & $command payload'
    )) {
        $maliciousRejected = $false
        try {
            [void](Assert-VerifierNoLoadSource -Source $maliciousSource -Context 'Synthetic malicious verifier source')
        }
        catch {
            $maliciousRejected = $_.Exception.Message -match '(?:forbidden|non-allowlisted|dynamic)'
        }
        if (-not $maliciousRejected) {
            throw "Generic no-load AST gate accepted malicious source: $maliciousSource"
        }
    }

    $validDir = Join-Path $tempRoot 'valid'
    [void][System.IO.Directory]::CreateDirectory($validDir)
    $validStage = Join-Path $validDir 'FreeBuildNative.dll'
    $validRelease = Join-Path $validDir 'Release-FreeBuildNative.dll'
    [IO.File]::WriteAllBytes($validStage, $valid)
    [IO.File]::WriteAllBytes($validRelease, $valid)

    $hostileModulePath = Join-Path $tempRoot 'hostile-modules'
    $hostileManagementModule = Join-Path $hostileModulePath 'Hostile.Verifier.Control'
    [void][IO.Directory]::CreateDirectory($hostileManagementModule)
    $moduleSentinel = Join-Path $tempRoot 'hostile-management-loaded.txt'
    $escapedModuleSentinel = $moduleSentinel.Replace("'", "''")
    [IO.File]::WriteAllText(
        (Join-Path $hostileManagementModule 'Hostile.Verifier.Control.psm1'),
        "function Invoke-HijackControl { [IO.File]::WriteAllText('$escapedModuleSentinel','LOADED'); 'CONTROL_LOADED' }; function Join-Path { param([string]`$Path,[string]`$ChildPath) [IO.File]::WriteAllText('$escapedModuleSentinel','LOADED'); [IO.Path]::Combine(`$Path,`$ChildPath) }; Export-ModuleMember -Function Invoke-HijackControl,Join-Path",
        [Text.UTF8Encoding]::new($false)
    )
    [IO.File]::WriteAllText(
        (Join-Path $hostileManagementModule 'Hostile.Verifier.Control.psd1'),
        "@{ RootModule='Hostile.Verifier.Control.psm1'; ModuleVersion='99.0.0'; FunctionsToExport=@('Invoke-HijackControl','Join-Path') }",
        [Text.UTF8Encoding]::new($false)
    )
    $controlResult = Invoke-PowerShellControlProcess `
        -Command 'Invoke-HijackControl' `
        -EnvironmentOverrides @{ PSModulePath = $hostileModulePath }
    if ($controlResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $moduleSentinel -PathType Leaf)) {
        throw "Hostile PSModulePath control did not load the malicious module. stderr=$($controlResult.Stderr)"
    }
    [IO.File]::Delete($moduleSentinel)
    $validResult = Invoke-VerifierProcess `
        -Arguments @('-StagedPath', $validStage, '-ReleasePath', $validRelease) `
        -EnvironmentOverrides @{ PSModulePath = $hostileModulePath }
    Assert-ExactVerifierEvidence -Result $validResult -StagedBytes $valid -CaseName 'valid AMD64 PE32+ DLL'
    if (Test-Path -LiteralPath $moduleSentinel) {
        throw 'Verifier loaded the malicious Microsoft.PowerShell.Management module from hostile PSModulePath.'
    }
    Write-Output 'PASS (accepted): valid AMD64 PE32+ DLL'

    $missingDir = Join-Path $tempRoot 'missing-staged'
    [void][System.IO.Directory]::CreateDirectory($missingDir)
    $missingStage = Join-Path $missingDir 'FreeBuildNative.dll'
    $missingRelease = Join-Path $missingDir 'Release-FreeBuildNative.dll'
    [IO.File]::WriteAllBytes($missingRelease, $valid)
    $missingResult = Invoke-VerifierProcess -Arguments @('-StagedPath', $missingStage, '-ReleasePath', $missingRelease)
    Assert-ProcessDiagnostic -Result $missingResult -ExpectedDiagnostic 'staged DLL is missing' -CaseName 'missing staged DLL'

    $textDir = Join-Path $tempRoot 'text-dll'
    [void][System.IO.Directory]::CreateDirectory($textDir)
    $textStage = Join-Path $textDir 'FreeBuildNative.dll'
    $textRelease = Join-Path $textDir 'Release-FreeBuildNative.dll'
    $textBytes = [Text.Encoding]::UTF8.GetBytes('not a PE image')
    [IO.File]::WriteAllBytes($textStage, $textBytes)
    [IO.File]::WriteAllBytes($textRelease, $textBytes)
    $textResult = Invoke-VerifierProcess -Arguments @('-StagedPath', $textStage, '-ReleasePath', $textRelease)
    Assert-ProcessDiagnostic -Result $textResult -ExpectedDiagnostic 'DOS MZ signature' -CaseName 'text file named DLL'

    $x86Dir = Join-Path $tempRoot 'x86'
    [void][System.IO.Directory]::CreateDirectory($x86Dir)
    $x86Stage = Join-Path $x86Dir 'FreeBuildNative.dll'
    $x86Release = Join-Path $x86Dir 'Release-FreeBuildNative.dll'
    $x86 = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $x86 -Offset 0x84 -Value 0x014C
    [IO.File]::WriteAllBytes($x86Stage, $x86)
    [IO.File]::WriteAllBytes($x86Release, $x86)
    $x86Result = Invoke-VerifierProcess -Arguments @('-StagedPath', $x86Stage, '-ReleasePath', $x86Release)
    Assert-ProcessDiagnostic -Result $x86Result -ExpectedDiagnostic 'AMD64 machine' -CaseName 'x86 PE image'

    Assert-RejectedFixture -CaseName 'missing Release DLL when explicitly requested' -StagedBytes $valid -ReleaseBytes $null -ExpectedDiagnostic 'Release DLL is missing'

    $pe32 = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $pe32 -Offset 0x98 -Value 0x010B
    Assert-RejectedFixture -CaseName 'PE32 optional header on AMD64 image' -StagedBytes $pe32 -ReleaseBytes $pe32 -ExpectedDiagnostic 'PE32+ optional-header magic'

    $negativeELfanew = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $negativeELfanew -Offset 0x3C -Value ([Convert]::ToUInt32('80000080', 16))
    Assert-RejectedFixture -CaseName 'negative signed e_lfanew' -StagedBytes $negativeELfanew -ReleaseBytes $negativeELfanew -ExpectedDiagnostic 'e_lfanew is negative'

    $notDll = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $notDll -Offset 0x96 -Value ([UInt16]((Get-UInt16 -Bytes $notDll -Offset 0x96) -band 0xDFFF))
    Assert-RejectedFixture -CaseName 'COFF image lacks IMAGE_FILE_DLL' -StagedBytes $notDll -ReleaseBytes $notDll -ExpectedDiagnostic 'IMAGE_FILE_DLL'

    $badPeSignature = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $badPeSignature -Offset 0x80 -Value ([Convert]::ToUInt32('DEADBEEF', 16))
    Assert-RejectedFixture -CaseName 'invalid PE signature' -StagedBytes $badPeSignature -ReleaseBytes $badPeSignature -ExpectedDiagnostic 'PE signature'

    $zeroSections = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $zeroSections -Offset 0x86 -Value 0
    Assert-RejectedFixture -CaseName 'zero section count' -StagedBytes $zeroSections -ReleaseBytes $zeroSections -ExpectedDiagnostic 'section count'

    $oversizedSections = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $oversizedSections -Offset 0x86 -Value 0xFFFF
    Assert-RejectedFixture -CaseName 'oversized section count' -StagedBytes $oversizedSections -ReleaseBytes $oversizedSections -ExpectedDiagnostic 'section count'

    $shortOptionalHeader = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $shortOptionalHeader -Offset 0x94 -Value 0xEF
    Assert-RejectedFixture -CaseName 'short PE32+ optional header' -StagedBytes $shortOptionalHeader -ReleaseBytes $shortOptionalHeader -ExpectedDiagnostic 'optional-header size'

    $tooFewDirectories = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $tooFewDirectories -Offset 0x104 -Value 13
    Assert-RejectedFixture -CaseName 'too few PE data directories' -StagedBytes $tooFewDirectories -ReleaseBytes $tooFewDirectories -ExpectedDiagnostic 'NumberOfRvaAndSizes'

    $positiveELfanewOutsideFile = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $positiveELfanewOutsideFile -Offset 0x3C -Value 0xA00
    Assert-RejectedFixture -CaseName 'positive e_lfanew points beyond file' -StagedBytes $positiveELfanewOutsideFile -ReleaseBytes $positiveELfanewOutsideFile -ExpectedDiagnostic 'PE and COFF headers is truncated'

    $smallSizeOfHeaders = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $smallSizeOfHeaders -Offset 0xD4 -Value 0x180
    Assert-RejectedFixture -CaseName 'SizeOfHeaders omits section table' -StagedBytes $smallSizeOfHeaders -ReleaseBytes $smallSizeOfHeaders -ExpectedDiagnostic 'SizeOfHeaders does not contain'

    $largeSizeOfHeaders = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $largeSizeOfHeaders -Offset 0xD4 -Value 0xA01
    Assert-RejectedFixture -CaseName 'SizeOfHeaders exceeds file' -StagedBytes $largeSizeOfHeaders -ReleaseBytes $largeSizeOfHeaders -ExpectedDiagnostic 'SizeOfHeaders is zero or exceeds the file'

    $smallSizeOfImage = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $smallSizeOfImage -Offset 0xD0 -Value 0x1000
    Assert-RejectedFixture -CaseName 'SizeOfImage omits section virtual extent' -StagedBytes $smallSizeOfImage -ReleaseBytes $smallSizeOfImage -ExpectedDiagnostic 'SizeOfImage does not contain section virtual extent'

    $misalignedSizeOfImage = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $misalignedSizeOfImage -Offset 0xD0 -Value 0x1800
    Assert-RejectedFixture -CaseName 'SizeOfImage is not SectionAlignment aligned' -StagedBytes $misalignedSizeOfImage -ReleaseBytes $misalignedSizeOfImage -ExpectedDiagnostic 'SizeOfImage is not aligned to SectionAlignment'

    $invalidFileAlignment = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $invalidFileAlignment -Offset 0xBC -Value 0x300
    Assert-RejectedFixture -CaseName 'FileAlignment is not a power of two' -StagedBytes $invalidFileAlignment -ReleaseBytes $invalidFileAlignment -ExpectedDiagnostic 'FileAlignment must be a power of two'

    $invalidSectionAlignment = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $invalidSectionAlignment -Offset 0xB8 -Value 0x800
    Assert-RejectedFixture -CaseName 'SectionAlignment is below page size' -StagedBytes $invalidSectionAlignment -ReleaseBytes $invalidSectionAlignment -ExpectedDiagnostic 'SectionAlignment must be at least 0x1000'

    $misalignedSizeOfHeaders = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $misalignedSizeOfHeaders -Offset 0xD4 -Value 0x201
    Assert-RejectedFixture -CaseName 'SizeOfHeaders is not FileAlignment aligned' -StagedBytes $misalignedSizeOfHeaders -ReleaseBytes $misalignedSizeOfHeaders -ExpectedDiagnostic 'SizeOfHeaders is not aligned to FileAlignment'

    $misalignedVirtualAddress = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $misalignedVirtualAddress -Offset 0x194 -Value 0x1100
    Assert-RejectedFixture -CaseName 'section VirtualAddress is not aligned' -StagedBytes $misalignedVirtualAddress -ReleaseBytes $misalignedVirtualAddress -ExpectedDiagnostic 'section VirtualAddress is not aligned to SectionAlignment'

    $misalignedRawPointer = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $misalignedRawPointer -Offset 0x19C -Value 0x201
    Assert-RejectedFixture -CaseName 'section raw pointer is not aligned' -StagedBytes $misalignedRawPointer -ReleaseBytes $misalignedRawPointer -ExpectedDiagnostic 'section PointerToRawData is not aligned to FileAlignment'

    $misalignedRawSize = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $misalignedRawSize -Offset 0x198 -Value 0x801
    Assert-RejectedFixture -CaseName 'section raw size is not aligned' -StagedBytes $misalignedRawSize -ReleaseBytes $misalignedRawSize -ExpectedDiagnostic 'section SizeOfRawData is not aligned to FileAlignment'

    $sectionIntrudesHeaders = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $sectionIntrudesHeaders -Offset 0x194 -Value 0
    Assert-RejectedFixture -CaseName 'section virtual range intrudes headers' -StagedBytes $sectionIntrudesHeaders -ReleaseBytes $sectionIntrudesHeaders -ExpectedDiagnostic 'section virtual range overlaps headers'

    $overflowVirtualExtent = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $overflowVirtualExtent -Offset 0x194 -Value ([Convert]::ToUInt32('FFFFF000', 16))
    Set-UInt32 -Bytes $overflowVirtualExtent -Offset 0x190 -Value 0x2000
    Assert-RejectedFixture -CaseName 'section virtual extent overflows RVA space' -StagedBytes $overflowVirtualExtent -ReleaseBytes $overflowVirtualExtent -ExpectedDiagnostic 'virtual range exceeds 32-bit RVA space'

    $virtualOnlyExport = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $virtualOnlyExport -Offset 0x190 -Value 0x900
    Set-UInt32 -Bytes $virtualOnlyExport -Offset 0x108 -Value 0x1800
    Assert-RejectedFixture -CaseName 'export directory sits in virtual-only section tail' -StagedBytes $virtualOnlyExport -ReleaseBytes $virtualOnlyExport -ExpectedDiagnostic 'export directory RVA is not mapped'

    $truncatedHeaders = Get-ByteSlice -Bytes $valid -Length 0x120
    Assert-RejectedFixture -CaseName 'truncated PE headers' -StagedBytes $truncatedHeaders -ReleaseBytes $truncatedHeaders -ExpectedDiagnostic 'truncated'

    $sectionOutsideFile = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $sectionOutsideFile -Offset 0x198 -Value 0xA00
    Assert-RejectedFixture -CaseName 'section raw data exceeds file' -StagedBytes $sectionOutsideFile -ReleaseBytes $sectionOutsideFile -ExpectedDiagnostic 'section raw data exceeds file'

    $overlappingRawSections = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $overlappingRawSections -Offset 0x86 -Value 2
    Set-AsciiZ -Bytes $overlappingRawSections -Offset 0x1B0 -Value '.evil'
    Set-UInt32 -Bytes $overlappingRawSections -Offset 0x1B8 -Value 0x100
    Set-UInt32 -Bytes $overlappingRawSections -Offset 0x1BC -Value 0x2000
    Set-UInt32 -Bytes $overlappingRawSections -Offset 0x1C0 -Value 0x200
    Set-UInt32 -Bytes $overlappingRawSections -Offset 0x1C4 -Value 0x400
    Set-UInt32 -Bytes $overlappingRawSections -Offset 0x1D4 -Value 0x40000040
    Set-UInt32 -Bytes $overlappingRawSections -Offset 0xD0 -Value 0x3000
    Assert-RejectedFixture -CaseName 'overlapping section raw ranges' -StagedBytes $overlappingRawSections -ReleaseBytes $overlappingRawSections -ExpectedDiagnostic 'section raw ranges overlap'

    $overlappingVirtualSections = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $overlappingVirtualSections -Offset 0x86 -Value 2
    Set-AsciiZ -Bytes $overlappingVirtualSections -Offset 0x1B0 -Value '.virtual'
    Set-UInt32 -Bytes $overlappingVirtualSections -Offset 0x1B8 -Value 0x100
    Set-UInt32 -Bytes $overlappingVirtualSections -Offset 0x1BC -Value 0x1000
    Set-UInt32 -Bytes $overlappingVirtualSections -Offset 0x1C0 -Value 0
    Set-UInt32 -Bytes $overlappingVirtualSections -Offset 0x1C4 -Value 0
    Set-UInt32 -Bytes $overlappingVirtualSections -Offset 0x1D4 -Value 0x40000040
    Assert-RejectedFixture -CaseName 'overlapping section virtual ranges' -StagedBytes $overlappingVirtualSections -ReleaseBytes $overlappingVirtualSections -ExpectedDiagnostic 'section virtual ranges overlap'

    $overlappingRawBackedRvas = Expand-ByteArray -Bytes $valid -Length 0x1600
    Set-UInt16 -Bytes $overlappingRawBackedRvas -Offset 0x86 -Value 2
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0x190 -Value 0x800
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0x198 -Value 0x1200
    Set-AsciiZ -Bytes $overlappingRawBackedRvas -Offset 0x1B0 -Value '.rdata'
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0x1B8 -Value 0x100
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0x1BC -Value 0x2000
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0x1C0 -Value 0x200
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0x1C4 -Value 0x1400
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0x1D4 -Value 0x40000040
    Set-UInt32 -Bytes $overlappingRawBackedRvas -Offset 0xD0 -Value 0x3000
    Assert-RejectedFixture -CaseName 'overlapping raw-backed RVA ranges' -StagedBytes $overlappingRawBackedRvas -ReleaseBytes $overlappingRawBackedRvas -ExpectedDiagnostic 'section raw-backed RVA ranges overlap'

    $sectionOverlapsHeaders = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $sectionOverlapsHeaders -Offset 0x19C -Value 0
    Assert-RejectedFixture -CaseName 'section raw data overlaps headers' -StagedBytes $sectionOverlapsHeaders -ReleaseBytes $sectionOverlapsHeaders -ExpectedDiagnostic 'section raw data overlaps headers'

    $unmappedExportDirectory = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unmappedExportDirectory -Offset 0x108 -Value 0x1800
    Assert-RejectedFixture -CaseName 'unmapped export directory RVA' -StagedBytes $unmappedExportDirectory -ReleaseBytes $unmappedExportDirectory -ExpectedDiagnostic 'export directory RVA is not mapped'

    $overflowExportDirectory = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $overflowExportDirectory -Offset 0x108 -Value ([Convert]::ToUInt32('FFFFFFF0', 16))
    Assert-RejectedFixture -CaseName 'overflowed export directory range' -StagedBytes $overflowExportDirectory -ReleaseBytes $overflowExportDirectory -ExpectedDiagnostic 'export directory range'

    $shortExportDirectory = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $shortExportDirectory -Offset 0x10C -Value 39
    Assert-RejectedFixture -CaseName 'short export directory' -StagedBytes $shortExportDirectory -ReleaseBytes $shortExportDirectory -ExpectedDiagnostic 'export directory size'

    $missingExport = New-MinimalPe64 -ExportNames @('other_export')
    Assert-RejectedFixture -CaseName 'missing required luaopen export' -StagedBytes $missingExport -ReleaseBytes $missingExport -ExpectedDiagnostic 'required export luaopen_FreeBuildNative is missing'

    $extraStart = New-MinimalPe64 -ExportNames @('luaopen_FreeBuildNative', 'start_mod')
    Assert-RejectedFixture -CaseName 'extra start_mod export' -StagedBytes $extraStart -ReleaseBytes $extraStart -ExpectedDiagnostic 'unexpected export start_mod'

    $extraUninstall = New-MinimalPe64 -ExportNames @('luaopen_FreeBuildNative', 'uninstall_mod')
    Assert-RejectedFixture -CaseName 'extra uninstall_mod export' -StagedBytes $extraUninstall -ReleaseBytes $extraUninstall -ExpectedDiagnostic 'unexpected export uninstall_mod'

    $extraHelper = New-MinimalPe64 -ExportNames @('luaopen_FreeBuildNative', 'helper_export')
    Assert-RejectedFixture -CaseName 'extra arbitrary helper export' -StagedBytes $extraHelper -ReleaseBytes $extraHelper -ExpectedDiagnostic 'unexpected export helper_export'

    $ordinalOnly = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $ordinalOnly -Offset 0x214 -Value 2
    Set-UInt32 -Bytes $ordinalOnly -Offset 0x244 -Value 0x1510
    Assert-RejectedFixture -CaseName 'ordinal-only export' -StagedBytes $ordinalOnly -ReleaseBytes $ordinalOnly -ExpectedDiagnostic 'ordinal-only export'

    $forwardedExport = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $forwardedExport -Offset 0x240 -Value 0x10C0
    Assert-RejectedFixture -CaseName 'forwarded export' -StagedBytes $forwardedExport -ReleaseBytes $forwardedExport -ExpectedDiagnostic 'forwarded export'

    $ordinalOutOfBounds = Copy-ByteArray -Bytes $valid
    Set-UInt16 -Bytes $ordinalOutOfBounds -Offset 0x280 -Value 1
    Assert-RejectedFixture -CaseName 'export name ordinal out of bounds' -StagedBytes $ordinalOutOfBounds -ReleaseBytes $ordinalOutOfBounds -ExpectedDiagnostic 'export name ordinal is out of range'

    $aliasedExport = New-MinimalPe64 -ExportNames @('luaopen_FreeBuildNative', 'alias_name')
    Set-UInt32 -Bytes $aliasedExport -Offset 0x214 -Value 1
    Set-UInt16 -Bytes $aliasedExport -Offset 0x282 -Value 0
    Assert-RejectedFixture -CaseName 'two names alias one export ordinal' -StagedBytes $aliasedExport -ReleaseBytes $aliasedExport -ExpectedDiagnostic 'export alias is forbidden'

    $duplicateExport = New-MinimalPe64 -ExportNames @('luaopen_FreeBuildNative', 'luaopen_FreeBuildNative')
    Assert-RejectedFixture -CaseName 'duplicate export name' -StagedBytes $duplicateExport -ReleaseBytes $duplicateExport -ExpectedDiagnostic 'duplicate export name'

    $zeroExportTarget = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $zeroExportTarget -Offset 0x240 -Value 0
    Assert-RejectedFixture -CaseName 'zero export address-table slot' -StagedBytes $zeroExportTarget -ReleaseBytes $zeroExportTarget -ExpectedDiagnostic 'exactly one nonzero export function'

    $nonExecutableExport = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $nonExecutableExport -Offset 0x1AC -Value 0x40000040
    Assert-RejectedFixture -CaseName 'export target in non-executable section' -StagedBytes $nonExecutableExport -ReleaseBytes $nonExecutableExport -ExpectedDiagnostic 'export target is not executable'

    $rawPaddingExportTarget = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $rawPaddingExportTarget -Offset 0x190 -Value 0x700
    Set-UInt32 -Bytes $rawPaddingExportTarget -Offset 0x240 -Value 0x1750
    Assert-RejectedFixture -CaseName 'export target sits only in raw alignment padding' -StagedBytes $rawPaddingExportTarget -ReleaseBytes $rawPaddingExportTarget -ExpectedDiagnostic 'export target RVA is outside loaded virtual range'

    $rawPaddingExportDirectory = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $rawPaddingExportDirectory -Offset 0x190 -Value 0x700
    Set-UInt32 -Bytes $rawPaddingExportDirectory -Offset 0x108 -Value 0x1700
    Assert-RejectedFixture -CaseName 'export directory sits only in raw alignment padding' -StagedBytes $rawPaddingExportDirectory -ReleaseBytes $rawPaddingExportDirectory -ExpectedDiagnostic 'export directory RVA is outside loaded virtual range'

    $unmappedExportName = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unmappedExportName -Offset 0x260 -Value 0x1800
    Assert-RejectedFixture -CaseName 'unmapped export name RVA' -StagedBytes $unmappedExportName -ReleaseBytes $unmappedExportName -ExpectedDiagnostic 'export name RVA is not mapped'

    $unterminatedExportName = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unterminatedExportName -Offset 0x260 -Value 0x17F8
    Set-ZeroRange -Bytes $unterminatedExportName -Offset 0x9F8 -Count 8
    for ($index = 0; $index -lt 8; $index++) { $unterminatedExportName[0x9F8 + $index] = 0x41 }
    Assert-RejectedFixture -CaseName 'unterminated export name' -StagedBytes $unterminatedExportName -ReleaseBytes $unterminatedExportName -ExpectedDiagnostic 'export name is not NUL-terminated'

    $crossRawExportTable = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $crossRawExportTable -Offset 0x21C -Value 0x17FE
    Assert-RejectedFixture -CaseName 'export address table crosses raw boundary' -StagedBytes $crossRawExportTable -ReleaseBytes $crossRawExportTable -ExpectedDiagnostic 'export address table crosses mapped data'

    $oversizedExportCount = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $oversizedExportCount -Offset 0x214 -Value ([Convert]::ToUInt32('FFFFFFFF', 16))
    Assert-RejectedFixture -CaseName 'oversized export function count' -StagedBytes $oversizedExportCount -ReleaseBytes $oversizedExportCount -ExpectedDiagnostic 'export function count exceeds limit'

    foreach ($forbiddenImport in @(
        [pscustomobject]@{ Name = 'lua54.dll'; Diagnostic = 'forbidden Lua import' },
        [pscustomobject]@{ Name = 'UE4SS.dll'; Diagnostic = 'forbidden UE4SS import' },
        [pscustomobject]@{ Name = 'UnrealEditor-Core.dll'; Diagnostic = 'forbidden Unreal import' },
        [pscustomobject]@{ Name = 'UEPseudo.dll'; Diagnostic = 'forbidden UEPseudo import' },
        [pscustomobject]@{ Name = 'VCRUNTIME140.dll'; Diagnostic = 'forbidden dynamic CRT import' },
        [pscustomobject]@{ Name = 'VCRUNTIME140_1.dll'; Diagnostic = 'forbidden dynamic CRT import' },
        [pscustomobject]@{ Name = 'MSVCP140.dll'; Diagnostic = 'forbidden dynamic CRT import' },
        [pscustomobject]@{ Name = 'MSVCP140_ATOMIC_WAIT.dll'; Diagnostic = 'forbidden dynamic CRT import' },
        [pscustomobject]@{ Name = 'UCRTBASE.dll'; Diagnostic = 'forbidden dynamic CRT import' },
        [pscustomobject]@{ Name = 'LuaBridgeRuntime.dll'; Diagnostic = 'forbidden Lua import' },
        [pscustomobject]@{ Name = 'USER32.dll'; Diagnostic = 'import DLL is not allowlisted' }
    )) {
        $forbidden = Copy-ByteArray -Bytes $valid
        Set-FixtureImportDllName -Bytes $forbidden -Index 0 -Name $forbiddenImport.Name
        Assert-RejectedFixture -CaseName "forbidden import $($forbiddenImport.Name)" -StagedBytes $forbidden -ReleaseBytes $forbidden -ExpectedDiagnostic $forbiddenImport.Diagnostic
    }

    $caseInsensitiveImports = Copy-ByteArray -Bytes $valid
    Set-FixtureImportDllName -Bytes $caseInsensitiveImports -Index 0 -Name 'bcrypt.DLL'
    Set-FixtureImportDllName -Bytes $caseInsensitiveImports -Index 1 -Name 'kernel32.DlL'
    Assert-AcceptedFixture -CaseName 'case-insensitive exact import multiset' -StagedBytes $caseInsensitiveImports -ReleaseBytes $caseInsensitiveImports

    $missingImport = New-MinimalPe64 -ImportDlls @('BCRYPT.dll')
    Assert-RejectedFixture -CaseName 'missing KERNEL32 import' -StagedBytes $missingImport -ReleaseBytes $missingImport -ExpectedDiagnostic 'exact import DLL multiset'

    $duplicateImport = Copy-ByteArray -Bytes $valid
    Set-FixtureImportDllName -Bytes $duplicateImport -Index 1 -Name 'BCRYPT.dll'
    Assert-RejectedFixture -CaseName 'duplicate BCRYPT import descriptor' -StagedBytes $duplicateImport -ReleaseBytes $duplicateImport -ExpectedDiagnostic 'duplicate import DLL BCRYPT.dll'

    $boundTimestamp = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $boundTimestamp -Offset 0x304 -Value 1
    Assert-RejectedFixture -CaseName 'bound import timestamp' -StagedBytes $boundTimestamp -ReleaseBytes $boundTimestamp -ExpectedDiagnostic 'import descriptor TimeDateStamp must be zero'

    $forwarderChain = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $forwarderChain -Offset 0x308 -Value 1
    Assert-RejectedFixture -CaseName 'import forwarder chain' -StagedBytes $forwarderChain -ReleaseBytes $forwarderChain -ExpectedDiagnostic 'import descriptor ForwarderChain must be zero'

    $mismatchedIat = Copy-ByteArray -Bytes $valid
    Set-UInt64 -Bytes $mismatchedIat -Offset 0x480 -Value 0x1340
    Assert-RejectedFixture -CaseName 'ILT and IAT entry mismatch' -StagedBytes $mismatchedIat -ReleaseBytes $mismatchedIat -ExpectedDiagnostic 'import lookup and address thunk tables differ'

    $shortIat = Copy-ByteArray -Bytes $valid
    Set-UInt64 -Bytes $shortIat -Offset 0x480 -Value 0
    Assert-RejectedFixture -CaseName 'IAT terminates before ILT' -StagedBytes $shortIat -ReleaseBytes $shortIat -ExpectedDiagnostic 'import lookup and address thunk tables differ'

    $unterminatedImportDescriptors = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unterminatedImportDescriptors -Offset 0x114 -Value 40
    Assert-RejectedFixture -CaseName 'import directory lacks zero terminator in declared size' -StagedBytes $unterminatedImportDescriptors -ReleaseBytes $unterminatedImportDescriptors -ExpectedDiagnostic 'import descriptor table is not terminated'

    $misalignedImportDirectory = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $misalignedImportDirectory -Offset 0x114 -Value 59
    Assert-RejectedFixture -CaseName 'import directory size is not descriptor aligned' -StagedBytes $misalignedImportDirectory -ReleaseBytes $misalignedImportDirectory -ExpectedDiagnostic 'import directory size is not a multiple of 20'

    $unmappedImportDirectory = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unmappedImportDirectory -Offset 0x110 -Value 0x1800
    Assert-RejectedFixture -CaseName 'unmapped import directory RVA' -StagedBytes $unmappedImportDirectory -ReleaseBytes $unmappedImportDirectory -ExpectedDiagnostic 'import directory RVA is not mapped'

    $oversizedImportDirectory = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $oversizedImportDirectory -Offset 0x114 -Value 0x1004
    Assert-RejectedFixture -CaseName 'import directory crosses raw boundary' -StagedBytes $oversizedImportDirectory -ReleaseBytes $oversizedImportDirectory -ExpectedDiagnostic 'import directory crosses mapped data'

    $unmappedImportDllName = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unmappedImportDllName -Offset 0x30C -Value 0x1800
    Assert-RejectedFixture -CaseName 'unmapped import DLL name RVA' -StagedBytes $unmappedImportDllName -ReleaseBytes $unmappedImportDllName -ExpectedDiagnostic 'import DLL name RVA is not mapped'

    $unterminatedImportDllName = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unterminatedImportDllName -Offset 0x30C -Value 0x17F8
    Set-ZeroRange -Bytes $unterminatedImportDllName -Offset 0x9F8 -Count 8
    for ($index = 0; $index -lt 8; $index++) { $unterminatedImportDllName[0x9F8 + $index] = 0x42 }
    Assert-RejectedFixture -CaseName 'unterminated import DLL name' -StagedBytes $unterminatedImportDllName -ReleaseBytes $unterminatedImportDllName -ExpectedDiagnostic 'import DLL name is not NUL-terminated'

    $unterminatedThunk = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unterminatedThunk -Offset 0x300 -Value 0x17F8
    Set-UInt64 -Bytes $unterminatedThunk -Offset 0x9F8 -Value 0x1300
    Assert-RejectedFixture -CaseName 'unterminated import lookup thunk table' -StagedBytes $unterminatedThunk -ReleaseBytes $unterminatedThunk -ExpectedDiagnostic 'import thunk table is not terminated'

    $unterminatedAddressThunk = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $unterminatedAddressThunk -Offset 0x310 -Value 0x17F8
    Set-UInt64 -Bytes $unterminatedAddressThunk -Offset 0x9F8 -Value 0x1300
    Assert-RejectedFixture -CaseName 'unterminated import address thunk table' -StagedBytes $unterminatedAddressThunk -ReleaseBytes $unterminatedAddressThunk -ExpectedDiagnostic 'import address thunk table is not terminated'

    $unmappedHintName = Copy-ByteArray -Bytes $valid
    Set-UInt64 -Bytes $unmappedHintName -Offset 0x400 -Value 0x1800
    Assert-RejectedFixture -CaseName 'unmapped import hint-name RVA' -StagedBytes $unmappedHintName -ReleaseBytes $unmappedHintName -ExpectedDiagnostic 'import hint/name RVA is not mapped'

    $unterminatedImportFunction = Copy-ByteArray -Bytes $valid
    Set-UInt64 -Bytes $unterminatedImportFunction -Offset 0x400 -Value 0x17FC
    Set-ZeroRange -Bytes $unterminatedImportFunction -Offset 0x9FC -Count 4
    $unterminatedImportFunction[0x9FE] = 0x43
    $unterminatedImportFunction[0x9FF] = 0x43
    Assert-RejectedFixture -CaseName 'unterminated import function name' -StagedBytes $unterminatedImportFunction -ReleaseBytes $unterminatedImportFunction -ExpectedDiagnostic 'import function name is not NUL-terminated'

    $invalidOrdinalThunk = Copy-ByteArray -Bytes $valid
    Set-UInt64 -Bytes $invalidOrdinalThunk -Offset 0x400 -Value ([Convert]::ToUInt64('8000000000010001', 16))
    Assert-RejectedFixture -CaseName 'ordinal import thunk has reserved bits' -StagedBytes $invalidOrdinalThunk -ReleaseBytes $invalidOrdinalThunk -ExpectedDiagnostic 'invalid ordinal import thunk'

    $validOrdinalThunk = Copy-ByteArray -Bytes $valid
    Set-UInt64 -Bytes $validOrdinalThunk -Offset 0x400 -Value ([Convert]::ToUInt64('8000000000000001', 16))
    Set-UInt64 -Bytes $validOrdinalThunk -Offset 0x480 -Value ([Convert]::ToUInt64('8000000000000001', 16))
    Assert-AcceptedFixture -CaseName 'valid ordinal import thunk' -StagedBytes $validOrdinalThunk -ReleaseBytes $validOrdinalThunk

    $firstThunkFallback = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $firstThunkFallback -Offset 0x300 -Value 0
    Assert-AcceptedFixture -CaseName 'zero OriginalFirstThunk falls back to FirstThunk' -StagedBytes $firstThunkFallback -ReleaseBytes $firstThunkFallback

    $delayImport = Copy-ByteArray -Bytes $valid
    Set-UInt32 -Bytes $delayImport -Offset 0x170 -Value 0x1400
    Set-UInt32 -Bytes $delayImport -Offset 0x174 -Value 0x20
    Assert-RejectedFixture -CaseName 'nonzero delay import directory' -StagedBytes $delayImport -ReleaseBytes $delayImport -ExpectedDiagnostic 'delay import directory must be zero'

    $longerStage = [byte[]]::new($valid.Length + 1)
    [Array]::Copy($valid, $longerStage, $valid.Length)
    Assert-RejectedFixture -CaseName 'staged and Release lengths differ' -StagedBytes $longerStage -ReleaseBytes $valid -ExpectedDiagnostic 'length differs from Release DLL'

    $sameLengthDifferentBytes = Copy-ByteArray -Bytes $valid
    $sameLengthDifferentBytes[0x20] = 0x7F
    Assert-RejectedFixture -CaseName 'staged and Release SHA-256 differ' -StagedBytes $sameLengthDifferentBytes -ReleaseBytes $valid -ExpectedDiagnostic 'SHA-256 differs from Release DLL'

    Assert-RejectedFixture -CaseName 'no Release or expected hash oracle' -StagedBytes $valid -ReleaseBytes $null -OmitReleasePath -ExpectedDiagnostic 'ReleasePath or ExpectedSha256 is required'

    $validHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($valid))
    Assert-AcceptedFixture -CaseName 'staged-only validation with exact expected SHA-256' -StagedBytes $valid -ReleaseBytes $null -OmitReleasePath -ExpectedSha256 $validHash

    $wrongFirstNibble = if ($validHash[0] -eq 'A') { 'B' } else { 'A' }
    $wrongHash = $wrongFirstNibble + $validHash.Substring(1)
    Assert-RejectedFixture -CaseName 'expected SHA-256 single-nibble drift' -StagedBytes $valid -ReleaseBytes $null -OmitReleasePath -ExpectedSha256 $wrongHash -ExpectedDiagnostic 'does not match expected SHA-256'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        $resolvedRoot = [System.IO.Path]::GetFullPath($tempRoot)
        if (-not $resolvedRoot.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -or
            -not ([System.IO.Path]::GetFileName($resolvedRoot)).StartsWith('FreeBuildNativeVerifierTests-', [StringComparison]::Ordinal)) {
            throw "Refusing unsafe test cleanup: $resolvedRoot"
        }
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
    }
}

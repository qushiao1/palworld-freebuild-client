[CmdletBinding()]
param(
    [switch]$NativeRuntimeOnly,
    [switch]$ProbeLoaderOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$script:fixtureNativeArtifactContractOnly = $false

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-ThrowsLike {
    param(
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][string]$ExpectedPattern,
        [Parameter(Mandatory)][string]$Message
    )

    $observed = $false
    try {
        & $Action
    }
    catch {
        $observed = $_.Exception.Message -match $ExpectedPattern
    }
    Assert-True -Condition $observed -Message $Message
}

function Write-Utf8Text {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )
    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function Invoke-FixtureValidation {
    param(
        [Parameter(Mandatory)][string]$Root,
        [switch]$NativeArtifactContractOnly
    )

    $validatorArguments = @()
    if ($NativeArtifactContractOnly -or $script:fixtureNativeArtifactContractOnly) {
        $validatorArguments += '-NativeArtifactContractOnly'
    }
    $output = @(& pwsh -NoProfile -File (Join-Path $Root 'scripts\validate.ps1') @validatorArguments 2>&1)
    return [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Output = ($output | Out-String)
    }
}

function Assert-FixtureRejected {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ExpectedPattern,
        [switch]$NativeArtifactContractOnly
    )

    $result = Invoke-FixtureValidation `
        -Root $Root `
        -NativeArtifactContractOnly:$NativeArtifactContractOnly
    Assert-True -Condition ($result.ExitCode -ne 0) -Message "$Name must be rejected"
    Assert-True `
        -Condition ($result.Output -match $ExpectedPattern) `
        -Message "$Name produced the wrong diagnostic: $($result.Output.Trim())"
}

function Restore-NativeFixture {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$SourceText,
        [Parameter(Mandatory)][string]$SequencePath,
        [Parameter(Mandatory)][string]$SequenceText,
        [Parameter(Mandatory)][string]$PolicyPath,
        [Parameter(Mandatory)][string]$PolicyText,
        [Parameter(Mandatory)][string]$TestPath,
        [Parameter(Mandatory)][string]$TestText,
        [Parameter(Mandatory)][string]$CMakePath,
        [Parameter(Mandatory)][string]$CMakeText
    )

    Write-Utf8Text -Path $SourcePath -Text $SourceText
    Write-Utf8Text -Path $SequencePath -Text $SequenceText
    Write-Utf8Text -Path $PolicyPath -Text $PolicyText
    Write-Utf8Text -Path $TestPath -Text $TestText
    Write-Utf8Text -Path $CMakePath -Text $CMakeText
}

function Add-AcceptedMutation {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Failures,
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [string]$ExpectedPattern = ''
    )

    $result = Invoke-FixtureValidation -Root $Root
    if ($result.ExitCode -eq 0) {
        $Failures.Add("$Name (accepted)")
    }
    elseif (-not [string]::IsNullOrEmpty($ExpectedPattern) -and
            $result.Output -notmatch $ExpectedPattern) {
        $Failures.Add("$Name (wrong diagnostic: $($result.Output.Trim()))")
    }
}

function Edit-BalancedFunction {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$SignaturePattern,
        [Parameter(Mandatory)][string]$Context,
        [Parameter(Mandatory)][scriptblock]$Edit
    )

    $signature = [regex]::new($SignaturePattern)
    $matches = $signature.Matches($Text)
    Assert-True -Condition ($matches.Count -eq 1) -Message "fixture must find exactly one $Context signature"

    $openingBrace = $matches[0].Index + $matches[0].Length - 1
    $depth = 1
    $cursor = $openingBrace + 1
    $state = 'code'
    $escaped = $false
    while ($cursor -lt $Text.Length -and $depth -gt 0) {
        $character = $Text[$cursor]
        $next = if ($cursor + 1 -lt $Text.Length) { $Text[$cursor + 1] } else { [char]0 }
        switch ($state) {
            'line-comment' {
                if ($character -eq "`r" -or $character -eq "`n") {
                    $state = 'code'
                }
            }
            'block-comment' {
                if ($character -eq '*' -and $next -eq '/') {
                    $state = 'code'
                    $cursor++
                }
            }
            'string' {
                if ($escaped) {
                    $escaped = $false
                }
                elseif ($character -eq '\') {
                    $escaped = $true
                }
                elseif ($character -eq '"') {
                    $state = 'code'
                }
            }
            'character' {
                if ($escaped) {
                    $escaped = $false
                }
                elseif ($character -eq '\') {
                    $escaped = $true
                }
                elseif ($character -eq '''') {
                    $state = 'code'
                }
            }
            default {
                if ($character -eq '/' -and $next -eq '/') {
                    $state = 'line-comment'
                    $cursor++
                }
                elseif ($character -eq '/' -and $next -eq '*') {
                    $state = 'block-comment'
                    $cursor++
                }
                elseif ($character -eq '"') {
                    $state = 'string'
                }
                elseif ($character -eq '''') {
                    $state = 'character'
                }
                elseif ($character -eq '{') {
                    $depth++
                }
                elseif ($character -eq '}') {
                    $depth--
                }
            }
        }
        $cursor++
    }
    Assert-True -Condition ($depth -eq 0) -Message "fixture must find a balanced $Context body"

    $bodyStart = $openingBrace + 1
    $bodyLength = $cursor - $openingBrace - 2
    $body = $Text.Substring($bodyStart, $bodyLength)
    $editedBody = & $Edit $body
    return $Text.Substring(0, $bodyStart) + $editedBody + $Text.Substring($bodyStart + $bodyLength)
}

function Edit-TestFunction {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Edit
    )

    return Edit-BalancedFunction `
        -Text $Text `
        -SignaturePattern ("(?m)^void\s+{0}\s*\(\s*\)\s*\r?\n\s*\{{" -f [regex]::Escape($Name)) `
        -Context $Name `
        -Edit $Edit
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("pal-freebuild-validate-{0}" -f [guid]::NewGuid().ToString('N'))
$resolvedTempParent = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
$resolvedTempRoot = [System.IO.Path]::GetFullPath($tempRoot)
if (-not $resolvedTempRoot.StartsWith($resolvedTempParent, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing unsafe fixture path: $resolvedTempRoot"
}

try {
    [void](New-Item -ItemType Directory -Path $resolvedTempRoot)
    Copy-Item -LiteralPath (Join-Path $repositoryRoot 'src') -Destination $resolvedTempRoot -Recurse
    Copy-Item -LiteralPath (Join-Path $repositoryRoot 'tests') -Destination $resolvedTempRoot -Recurse
    Copy-Item -LiteralPath (Join-Path $repositoryRoot 'native') -Destination $resolvedTempRoot -Recurse
    [void](New-Item -ItemType Directory -Path (Join-Path $resolvedTempRoot 'scripts'))
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'validate.ps1') -Destination (Join-Path $resolvedTempRoot 'scripts\validate.ps1')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'verify-native-binary.ps1') -Destination (Join-Path $resolvedTempRoot 'scripts\verify-native-binary.ps1')

    $nativeSourcePath = Join-Path $resolvedTempRoot 'native\FreeBuildNativeSupport\src\FreeBuildNative.cpp'
    $nativeSequencePath = Join-Path $resolvedTempRoot 'native\FreeBuildNativeSupport\include\FreeBuildNativeSupport\InstallSequence.hpp'
    $resultPolicyPath = Join-Path $resolvedTempRoot 'native\FreeBuildNativeSupport\include\FreeBuildNativeSupport\ResultPolicy.hpp'
    $nativeSequenceTestPath = Join-Path $resolvedTempRoot 'native\FreeBuildNativeSupport\tests\InstallSequenceTests.cpp'
    $nativeCmakePath = Join-Path $resolvedTempRoot 'native\FreeBuildNativeSupport\CMakeLists.txt'
    $nativeSource = [System.IO.File]::ReadAllText($nativeSourcePath)
    $nativeSequence = [System.IO.File]::ReadAllText($nativeSequencePath)
    $resultPolicy = [System.IO.File]::ReadAllText($resultPolicyPath)
    $nativeSequenceTests = [System.IO.File]::ReadAllText($nativeSequenceTestPath)
    $nativeCmake = [System.IO.File]::ReadAllText($nativeCmakePath)
    Assert-True `
        -Condition ($nativeCmake.Contains('target_link_options(FreeBuildNative PRIVATE /Brepro)')) `
        -Message 'native CMake fixture must explicitly enable /Brepro for FreeBuildNative'

    $contractFixturePath = Join-Path $resolvedTempRoot 'tests\expected-settings.json'
    $nativeDllFixturePath = Join-Path $resolvedTempRoot 'src\Probe\FreeBuildProbe\Scripts\FreeBuildNative.dll'
    $nativeScriptDirectory = Split-Path -Parent $nativeDllFixturePath
    $extraDllFixturePath = Join-Path $nativeScriptDirectory 'UnexpectedNative.dll'
    $transactionTempFixturePath = "$nativeDllFixturePath.fixture.tmp"
    $transactionLockFixturePath = Join-Path $nativeScriptDirectory 'FreeBuildNative.stage.lock'
    $nestedMetadataParent = Join-Path $resolvedTempRoot 'src\Probe\nested-metadata'
    $nestedGitDirectory = Join-Path $nestedMetadataParent '.git'
    $nestedWorktreesDirectory = Join-Path $nestedMetadataParent '.worktrees'
    $contractFixtureText = [IO.File]::ReadAllText($contractFixturePath)
    $nativeDllFixtureBytes = [IO.File]::ReadAllBytes($nativeDllFixturePath)
    $restoreNativeRuntimeFixture = {
        [IO.File]::WriteAllText($contractFixturePath, $contractFixtureText, [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllBytes($nativeDllFixturePath, $nativeDllFixtureBytes)
        foreach ($fixtureResidue in @($extraDllFixturePath, $transactionTempFixturePath, $transactionLockFixturePath)) {
            [IO.File]::Delete($fixtureResidue)
        }
        if ([IO.Directory]::Exists($nestedMetadataParent)) {
            [IO.Directory]::Delete($nestedMetadataParent, $true)
        }
    }
    $writeNativeRuntimeMutation = {
        param([Parameter(Mandatory)][scriptblock]$Mutation)
        $mutatedContract = $contractFixtureText | ConvertFrom-Json
        & $Mutation $mutatedContract.nativeRuntime
        [IO.File]::WriteAllText(
            $contractFixturePath,
            ($mutatedContract | ConvertTo-Json -Depth 20),
            [Text.UTF8Encoding]::new($false))
    }

    $validatorFixtureSource = [IO.File]::ReadAllText((Join-Path $resolvedTempRoot 'scripts\validate.ps1'))
    $validatorTokens = $null
    $validatorParseErrors = $null
    $validatorAst = [Management.Automation.Language.Parser]::ParseInput(
        $validatorFixtureSource,
        [ref]$validatorTokens,
        [ref]$validatorParseErrors)
    Assert-True -Condition ($validatorParseErrors.Count -eq 0) -Message 'validator fixture must parse for read-lock contract tests'
    $isolatedValidatorFunctions = @($validatorAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -in @(
                'Get-NativeRuntimeFileEvidence',
                'Invoke-WithNativeRuntimeReadLock',
                'Assert-NativeRuntimeVerifierOutput',
                'Assert-ProbeNativeLoaderContract'
            )
    }, $true))
    Assert-True -Condition ($isolatedValidatorFunctions.Count -eq 4) -Message 'validator must define evidence, read-lock, verifier-output, and probe-loader helpers exactly once'
    foreach ($isolatedValidatorFunction in $isolatedValidatorFunctions | Sort-Object { $_.Extent.StartOffset }) {
        Invoke-Expression $isolatedValidatorFunction.Extent.Text
    }

    $probeLoaderFixturePath = Join-Path $resolvedTempRoot 'src\Probe\FreeBuildProbe\Scripts\main.lua'
    $probeLoaderFixture = [IO.File]::ReadAllText($probeLoaderFixturePath)
    foreach ($loaderSafetyContract in @(
        'local readOk, statusText, readError, readCode = pcall(function()',
        'local closeOk, closeResult, closeError, closeCode = pcall(function()',
        'if statusText == nil then',
        'if closeResult == nil then',
        'local slashNativePath = string.gsub(nativePath, "\\", "/")',
        'local normalizedNativePath = string.lower(slashNativePath)',
        '/mods/nativemods/ue4ss/mods/freebuildprobe/scripts/freebuildnative%.dll$',
        'nativeSupportActive = loadNativeSupport()',
        'if matched == total and nativeSupportActive then'
    )) {
        Assert-True `
            -Condition $probeLoaderFixture.Contains($loaderSafetyContract) `
            -Message "probe loader fixture must contain safety contract: $loaderSafetyContract"
    }
    Assert-ProbeNativeLoaderContract -ProbeScript $probeLoaderFixture
    foreach ($probeLoaderMutation in @(
        @{
            Name = 'native module name drift'
            Text = $probeLoaderFixture.Replace(
                'package.searchpath("FreeBuildNative", package.cpath)',
                'package.searchpath("OtherNative", package.cpath)')
            Pattern = 'searchpath'
        },
        @{
            Name = 'native export name drift'
            Text = $probeLoaderFixture.Replace(
                'package.loadlib(nativePath, "luaopen_FreeBuildNative")',
                'package.loadlib(nativePath, "luaopen_OtherNative")')
            Pattern = 'loadlib'
        },
        @{
            Name = 'native path identity drift'
            Text = $probeLoaderFixture.Replace(
                '/mods/nativemods/ue4ss/mods/freebuildprobe/scripts/freebuildnative%.dll$',
                '/mods/other/scripts/freebuildnative%.dll$')
            Pattern = 'native path suffix'
        },
        @{
            Name = 'native initializer outside pcall'
            Text = $probeLoaderFixture.Replace(
                'local nativeCallOk, nativeCallError = pcall(nativeOpen)',
                'local nativeCallOk, nativeCallError = true, nativeOpen()')
            Pattern = 'pcall'
        },
        @{
            Name = 'status read loses method error tuple'
            Text = $probeLoaderFixture.Replace(
                'local readOk, statusText, readError, readCode = pcall(function()',
                'local readOk, statusText = pcall(function()')
            Pattern = 'status read tuple'
        },
        @{
            Name = 'status close loses method result tuple'
            Text = $probeLoaderFixture.Replace(
                'local closeOk, closeResult, closeError, closeCode = pcall(function()',
                'local closeOk, closeResult = pcall(function()')
            Pattern = 'status close tuple'
        },
        @{
            Name = 'nonthrowing status read failure ignored'
            Text = $probeLoaderFixture.Replace(
                'if statusText == nil then',
                'if false then')
            Pattern = 'status read result check'
        },
        @{
            Name = 'nonthrowing status close failure ignored'
            Text = $probeLoaderFixture.Replace(
                'if closeResult == nil then',
                'if false then')
            Pattern = 'status close result check'
        },
        @{
            Name = 'stale native status removal missing'
            Text = $probeLoaderFixture.Replace(
                'os.remove(nativeStatusPath)',
                'false, "removal disabled"')
            Pattern = 'stale status'
        },
        @{
            Name = 'native status mirror missing'
            Text = $probeLoaderFixture.Replace(
                'log("NATIVE_STATUS=" .. nativeStatus)',
                'log("NATIVE_STATUS_MISSING=" .. nativeStatus)')
            Pattern = 'status mirror'
        },
        @{
            Name = 'native loader startup order drift'
            Text = $probeLoaderFixture.Replace(
                "nativeSupportActive = loadNativeSupport()`nregisterHooks()`nscheduleAttempt()",
                "registerHooks()`nnativeSupportActive = loadNativeSupport()`nscheduleAttempt()")
            Pattern = 'before hook registration'
        },
        @{
            Name = 'native active result discarded'
            Text = $probeLoaderFixture.Replace(
                'nativeSupportActive = loadNativeSupport()',
                'loadNativeSupport()')
            Pattern = 'stored exactly once'
        },
        @{
            Name = 'readiness ignores native active result'
            Text = $probeLoaderFixture.Replace(
                'if matched == total and nativeSupportActive then',
                'if matched == total then')
            Pattern = 'readiness'
        },
        @{
            Name = 'extra package primitive'
            Text = $probeLoaderFixture + "`nlocal forbiddenPackageState = package.loaded`n"
            Pattern = 'unapproved package'
        }
    )) {
        Assert-True `
            -Condition ($probeLoaderMutation.Text -ne $probeLoaderFixture) `
            -Message "fixture mutation must create $($probeLoaderMutation.Name)"
        Assert-ThrowsLike `
            -Action { Assert-ProbeNativeLoaderContract -ProbeScript $probeLoaderMutation.Text } `
            -ExpectedPattern $probeLoaderMutation.Pattern `
            -Message "validator must reject $($probeLoaderMutation.Name)"
    }
    if ($ProbeLoaderOnly) {
        Write-Host 'PASS: probe native loader contract tests'
        return
    }

    $reviewedVerifierLines = [string[]]@(
        'NATIVE_BINARY_SIZE=532992',
        'NATIVE_BINARY_SHA256=fixture',
        'NATIVE_BINARY_MACHINE=0x8664',
        'NATIVE_BINARY_OPTIONAL_MAGIC=0x020B',
        'NATIVE_BINARY_EXPORTS=luaopen_FreeBuildNative',
        'NATIVE_BINARY_IMPORTS=BCRYPT.dll,KERNEL32.dll'
    )
    $reviewedVerifierOutput = [string]::Join("`n", $reviewedVerifierLines) + "`n"
    Assert-NativeRuntimeVerifierOutput `
        -Stdout $reviewedVerifierOutput `
        -Stderr '' `
        -ExpectedLines $reviewedVerifierLines
    Assert-ThrowsLike `
        -Action { Assert-NativeRuntimeVerifierOutput -Stdout $reviewedVerifierOutput -Stderr 'diagnostic' -ExpectedLines $reviewedVerifierLines } `
        -ExpectedPattern 'unexpected stderr' `
        -Message 'verifier protocol must reject non-empty stderr'
    Assert-ThrowsLike `
        -Action { Assert-NativeRuntimeVerifierOutput -Stdout $reviewedVerifierOutput -Stderr "`n" -ExpectedLines $reviewedVerifierLines } `
        -ExpectedPattern 'unexpected stderr' `
        -Message 'verifier protocol must reject whitespace-only stderr by exact length'
    Assert-ThrowsLike `
        -Action { Assert-NativeRuntimeVerifierOutput -Stdout ([string]::Join("`n", $reviewedVerifierLines[0..4]) + "`n") -Stderr '' -ExpectedLines $reviewedVerifierLines } `
        -ExpectedPattern 'six reviewed lines' `
        -Message 'verifier protocol must reject five stdout lines'
    Assert-ThrowsLike `
        -Action { Assert-NativeRuntimeVerifierOutput -Stdout ($reviewedVerifierOutput + "EXTRA=1`n") -Stderr '' -ExpectedLines $reviewedVerifierLines } `
        -ExpectedPattern 'six reviewed lines' `
        -Message 'verifier protocol must reject seven stdout lines'
    Assert-ThrowsLike `
        -Action { Assert-NativeRuntimeVerifierOutput -Stdout ($reviewedVerifierOutput + "`n") -Stderr '' -ExpectedLines $reviewedVerifierLines } `
        -ExpectedPattern 'six reviewed lines' `
        -Message 'verifier protocol must reject an extra empty stdout line'
    $readLockFixturePath = Join-Path $resolvedTempRoot 'native-read-lock-fixture.bin'
    [IO.File]::WriteAllBytes($readLockFixturePath, [byte[]](1, 2, 3, 4))
    $readLockResult = Invoke-WithNativeRuntimeReadLock `
        -Path $readLockFixturePath `
        -ExpectedSize 4 `
        -Action {
            param($stream, $evidence)
            $writerBlocked = $false
            try {
                $writer = [IO.FileStream]::new(
                    $stream.Name,
                    [IO.FileMode]::Open,
                    [IO.FileAccess]::Write,
                    [IO.FileShare]::ReadWrite)
                $writer.Dispose()
            }
            catch {
                $writerFailure = $_.Exception
                while ($null -ne $writerFailure.InnerException) {
                    $writerFailure = $writerFailure.InnerException
                }
                $writerBlocked = $writerFailure -is [IO.IOException] -or
                    $writerFailure -is [UnauthorizedAccessException]
            }
            return [pscustomobject]@{ WriterBlocked = $writerBlocked; Evidence = $evidence }
        }
    Assert-True -Condition $readLockResult.WriterBlocked -Message 'native read lock must deny a writer throughout the action'
    Assert-True -Condition ($readLockResult.Evidence.Size -eq 4) -Message 'native read lock must return evidence for the held stream'
    $writerAfterSuccess = [IO.FileStream]::new(
        $readLockFixturePath,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Write,
        [IO.FileShare]::None)
    $writerAfterSuccess.Dispose()
    $actionFailureObserved = $false
    try {
        [void](Invoke-WithNativeRuntimeReadLock `
            -Path $readLockFixturePath `
            -ExpectedSize 4 `
            -Action { param($stream, $evidence) throw 'synthetic locked action failure' })
    }
    catch {
        $actionFailureObserved = $_.Exception.Message -match 'synthetic locked action failure'
    }
    Assert-True -Condition $actionFailureObserved -Message 'native read lock helper must preserve action failures'
    $writerAfterFailure = [IO.FileStream]::new(
        $readLockFixturePath,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Write,
        [IO.FileShare]::None)
    $writerAfterFailure.Dispose()
    [IO.File]::Delete($readLockFixturePath)

    $script:fixtureNativeArtifactContractOnly = $true
    $nativeBaseline = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True `
        -Condition ($nativeBaseline.ExitCode -eq 0) `
        -Message "clean native runtime fixture must pass validation: $($nativeBaseline.Output)"

    & $restoreNativeRuntimeFixture
    [IO.File]::WriteAllBytes($extraDllFixturePath, $nativeDllFixtureBytes)
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'second DLL' -ExpectedPattern 'Only the exact native runtime DLL is allowed'

    & $restoreNativeRuntimeFixture
    [void][IO.Directory]::CreateDirectory($nestedGitDirectory)
    [IO.File]::WriteAllBytes((Join-Path $nestedGitDirectory 'evil.dll'), $nativeDllFixtureBytes)
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'nested .git DLL' -ExpectedPattern 'Only the exact native runtime DLL is allowed'

    & $restoreNativeRuntimeFixture
    [void][IO.Directory]::CreateDirectory($nestedWorktreesDirectory)
    [IO.File]::WriteAllBytes((Join-Path $nestedWorktreesDirectory 'evil.dll'), $nativeDllFixtureBytes)
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'nested .worktrees DLL' -ExpectedPattern 'Only the exact native runtime DLL is allowed'

    & $restoreNativeRuntimeFixture
    [IO.File]::Delete($nativeDllFixturePath)
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'missing native DLL' -ExpectedPattern 'Native runtime DLL is missing'

    & $restoreNativeRuntimeFixture
    $appendedDll = [byte[]]::new($nativeDllFixtureBytes.Length + 1)
    [Array]::Copy($nativeDllFixtureBytes, $appendedDll, $nativeDllFixtureBytes.Length)
    $appendedDll[$appendedDll.Length - 1] = 0xA5
    [IO.File]::WriteAllBytes($nativeDllFixturePath, $appendedDll)
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'appended native DLL' -ExpectedPattern 'Native runtime DLL size mismatch'

    & $restoreNativeRuntimeFixture
    $flippedDll = [byte[]]$nativeDllFixtureBytes.Clone()
    $flippedDll[512] = $flippedDll[512] -bxor 0x01
    [IO.File]::WriteAllBytes($nativeDllFixturePath, $flippedDll)
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'same-size native DLL byte flip' -ExpectedPattern 'Native runtime DLL SHA-256 mismatch'

    & $restoreNativeRuntimeFixture
    & $writeNativeRuntimeMutation { param($runtime) $runtime.sha256 = '8' + $runtime.sha256.Substring(1) }
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'contract uppercase SHA nibble drift' -ExpectedPattern 'nativeRuntime.sha256 must equal the reviewed native SHA-256'

    & $restoreNativeRuntimeFixture
    & $writeNativeRuntimeMutation { param($runtime) $runtime.sha256 = $runtime.sha256.ToLowerInvariant() }
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'contract lowercase SHA' -ExpectedPattern 'nativeRuntime.sha256 must be 64 uppercase hexadecimal characters'

    & $restoreNativeRuntimeFixture
    $topLevelCaseMutation = $contractFixtureText | ConvertFrom-Json
    $nativeRuntimeValue = $topLevelCaseMutation.PSObject.Properties['nativeRuntime'].Value
    $topLevelCaseMutation.PSObject.Properties.Remove('nativeRuntime')
    $topLevelCaseMutation | Add-Member -NotePropertyName 'NativeRuntime' -NotePropertyValue $nativeRuntimeValue
    [IO.File]::WriteAllText(
        $contractFixturePath,
        ($topLevelCaseMutation | ConvertTo-Json -Depth 20),
        [Text.UTF8Encoding]::new($false))
    Assert-FixtureRejected `
        -Root $resolvedTempRoot `
        -Name 'top-level NativeRuntime property casing drift' `
        -ExpectedPattern "property name must be exactly 'nativeRuntime'"

    foreach ($propertyCaseDrift in @(
        @{ Original = 'relativePath'; Mutated = 'RelativePath' },
        @{ Original = 'sha256'; Mutated = 'SHA256' }
    )) {
        & $restoreNativeRuntimeFixture
        $innerCaseMutation = $contractFixtureText | ConvertFrom-Json
        $runtimeObject = $innerCaseMutation.PSObject.Properties['nativeRuntime'].Value
        $originalProperty = $runtimeObject.PSObject.Properties |
            Where-Object { [string]::Equals($_.Name, $propertyCaseDrift.Original, [StringComparison]::Ordinal) }
        $originalValue = $originalProperty.Value
        $runtimeObject.PSObject.Properties.Remove($propertyCaseDrift.Original)
        $runtimeObject | Add-Member -NotePropertyName $propertyCaseDrift.Mutated -NotePropertyValue $originalValue
        [IO.File]::WriteAllText(
            $contractFixturePath,
            ($innerCaseMutation | ConvertTo-Json -Depth 20),
            [Text.UTF8Encoding]::new($false))
        Assert-FixtureRejected `
            -Root $resolvedTempRoot `
            -Name "inner $($propertyCaseDrift.Mutated) property casing drift" `
            -ExpectedPattern ("nativeRuntime has unexpected properties.*Missing=\[{0}\].*Extra=\[{1}\]" -f
                [regex]::Escape($propertyCaseDrift.Original),
                [regex]::Escape($propertyCaseDrift.Mutated))
    }

    & $restoreNativeRuntimeFixture
    & $writeNativeRuntimeMutation { param($runtime) $runtime | Add-Member -NotePropertyName unexpected -NotePropertyValue $true }
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'contract extra nativeRuntime field' -ExpectedPattern 'nativeRuntime has unexpected properties'

    foreach ($contractDrift in @(
        @{ Name = 'path'; Pattern = 'nativeRuntime.relativePath must equal the fixed native path'; Edit = { param($runtime) $runtime.relativePath = 'src/Probe/FreeBuildProbe/Scripts/Other.dll' } },
        @{ Name = 'size'; Pattern = 'nativeRuntime.size must be the reviewed Int64 size'; Edit = { param($runtime) $runtime.size = [Int64]532993 } },
        @{ Name = 'machine'; Pattern = 'nativeRuntime.machine must equal 0x8664'; Edit = { param($runtime) $runtime.machine = '0x014C' } },
        @{ Name = 'optional magic'; Pattern = 'nativeRuntime.optionalMagic must equal 0x020B'; Edit = { param($runtime) $runtime.optionalMagic = '0x010B' } },
        @{ Name = 'exports'; Pattern = 'nativeRuntime.exports must equal'; Edit = { param($runtime) $runtime.exports = @('start_mod') } },
        @{ Name = 'imports'; Pattern = 'nativeRuntime.imports must equal'; Edit = { param($runtime) $runtime.imports = @('KERNEL32.dll', 'BCRYPT.dll') } }
    )) {
        & $restoreNativeRuntimeFixture
        & $writeNativeRuntimeMutation $contractDrift.Edit
        Assert-FixtureRejected -Root $resolvedTempRoot -Name "contract $($contractDrift.Name) drift" -ExpectedPattern $contractDrift.Pattern
    }

    & $restoreNativeRuntimeFixture
    [IO.File]::WriteAllText($transactionTempFixturePath, 'transaction residue')
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'native transaction tmp residue' -ExpectedPattern 'Native staging transaction residue is forbidden'

    & $restoreNativeRuntimeFixture
    [IO.File]::WriteAllText($transactionLockFixturePath, 'transaction lock')
    Assert-FixtureRejected -Root $resolvedTempRoot -Name 'native transaction lock residue' -ExpectedPattern 'Native staging transaction residue is forbidden'

    & $restoreNativeRuntimeFixture
    $nativeRestoredBaseline = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True `
        -Condition ($nativeRestoredBaseline.ExitCode -eq 0) `
        -Message "restored native runtime fixture must pass validation: $($nativeRestoredBaseline.Output)"
    Write-Host 'PASS: native runtime validator mutation tests'
    $script:fixtureNativeArtifactContractOnly = $false
    if ($NativeRuntimeOnly) {
        return
    }

    foreach ($preflightName in @(
        'TestValidationFailure',
        'TestPinFailure',
        'TestFactoryFailure',
        'TestTrampolinePreparationFailure',
        'TestOriginalPublicationFailure',
        'TestEnableFailure',
        'TestSuccess',
        'TestRateLimit'
    )) {
        $preflightMutation = Edit-TestFunction `
            -Text $nativeSequenceTests `
            -Name $preflightName `
            -Edit { param($body) $body + "`n    static_cast<void>(0);`n" }
        Assert-True `
            -Condition ($preflightMutation -ne $nativeSequenceTests) `
            -Message "balanced helper preflight must edit $preflightName"
    }

    $probePath = Join-Path $resolvedTempRoot 'src\Probe\FreeBuildProbe\Scripts\main.lua'
    $probeScript = [System.IO.File]::ReadAllText($probePath)
    $callbackPattern = [regex]::new(
        '(?ms)(local function onBuildActionResult\(_, result\)\s+local actual = unwrapParameter\(result\)\s+log\(string\.format\("BUILD_ACTION result=%s", tostring\(actual\)\)\)\s*)(end)'
    )
    $mutatedProbe = $callbackPattern.Replace(
        $probeScript,
        {
            param($match)
            return $match.Groups[1].Value + "    return INSTALLABLE_RESULT`n" + $match.Groups[2].Value
        },
        1
    )
    Assert-True -Condition ($mutatedProbe -ne $probeScript) -Message 'fixture mutation must add a diagnostic return override'
    [System.IO.File]::WriteAllText($probePath, $mutatedProbe, [System.Text.UTF8Encoding]::new($false))

    $validationOutput = @(& pwsh -NoProfile -File (Join-Path $resolvedTempRoot 'scripts\validate.ps1') 2>&1)
    $validationExitCode = $LASTEXITCODE
    Assert-True -Condition ($validationExitCode -ne 0) -Message 'validator must reject a second return INSTALLABLE_RESULT override'
    Assert-True -Condition (($validationOutput | Out-String) -match 'exactly one client-gate return override') -Message 'validator must report the unique-return guardrail'

    $mutatedDiagnostic = $callbackPattern.Replace(
        $probeScript,
        {
            param($match)
            return $match.Groups[1].Value + "    return false`n" + $match.Groups[2].Value
        },
        1
    )
    Assert-True -Condition ($mutatedDiagnostic -ne $probeScript) -Message 'fixture mutation must add a valued diagnostic return'
    [System.IO.File]::WriteAllText($probePath, $mutatedDiagnostic, [System.Text.UTF8Encoding]::new($false))

    $diagnosticOutput = @(& pwsh -NoProfile -File (Join-Path $resolvedTempRoot 'scripts\validate.ps1') 2>&1)
    $diagnosticExitCode = $LASTEXITCODE
    Assert-True -Condition ($diagnosticExitCode -ne 0) -Message 'validator must reject valued returns from diagnostic callbacks'
    Assert-True -Condition (($diagnosticOutput | Out-String) -match 'diagnostic callbacks must not return values') -Message 'validator must report the diagnostic-return guardrail'

    $guardPattern = [regex]::new(
        '(?ms)(local function onClientGateResult\(_, result\).*?)(^[ \t]{8}return INSTALLABLE_RESULT\r?\n^[ \t]{4}end)(\r?\n^end\s*$)'
    )
    $unguardedProbe = $guardPattern.Replace(
        $probeScript,
        {
            param($match)
            return $match.Groups[1].Value + "    end`n    return INSTALLABLE_RESULT" + $match.Groups[3].Value
        },
        1
    )
    Assert-True -Condition ($unguardedProbe -ne $probeScript) -Message 'fixture mutation must move the client-gate return outside its result guard'
    [System.IO.File]::WriteAllText($probePath, $unguardedProbe, [System.Text.UTF8Encoding]::new($false))

    $guardOutput = @(& pwsh -NoProfile -File (Join-Path $resolvedTempRoot 'scripts\validate.ps1') 2>&1)
    $guardExitCode = $LASTEXITCODE
    Assert-True -Condition ($guardExitCode -ne 0) -Message 'validator must reject an unguarded client-gate return override'
    Assert-True -Condition (($guardOutput | Out-String) -match 'inside the FailLackSupportedLevel branch') -Message 'validator must report the guarded-return requirement'

    Write-Utf8Text -Path $probePath -Text $probeScript

    $exportPattern = [regex]::new(
        '(?ms)^extern\s+"C"\s+__declspec\s*\(\s*dllexport\s*\).*?^}\s*(?=^namespace\s*$)'
    )
    $disabledExport = $exportPattern.Replace(
        $nativeSource,
        { param($match) "#if 0`n#if true`n$($match.Value)#else`n#endif`n#else`n#endif`n" },
        1
    )
    Assert-True -Condition ($disabledExport -ne $nativeSource) -Message 'fixture mutation must disable the real native export'
    Write-Utf8Text -Path $nativeSourcePath -Text $disabledExport
    $disabledExportResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($disabledExportResult.ExitCode -ne 0) -Message 'validator must reject an export present only inside #if 0'

    $unknownConditionalExport = $exportPattern.Replace(
        $nativeSource,
        { param($match) "#if FREEBUILD_UNKNOWN_CONDITION`n$($match.Value)#endif`n" },
        1
    )
    Assert-True -Condition ($unknownConditionalExport -ne $nativeSource) -Message 'fixture mutation must place the native export behind an unknown condition'
    Write-Utf8Text -Path $nativeSourcePath -Text $unknownConditionalExport
    $unknownConditionalResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($unknownConditionalResult.ExitCode -ne 0) -Message 'validator must fail closed on an unknown active C++ condition'

    $translatePattern = [regex]::new(
        '(?m)^(?<Indent>[ \t]*)const auto translated = FreeBuild::TranslateInstallResult\(original\);\s*$'
    )
    $commentedTranslate = $translatePattern.Replace(
        $nativeSource,
        {
            param($match)
            $indent = $match.Groups['Indent'].Value
            return "$indent// const auto translated = FreeBuild::TranslateInstallResult(original);`n${indent}const auto translated = original;"
        },
        1
    )
    Assert-True -Condition ($commentedTranslate -ne $nativeSource) -Message 'fixture mutation must move TranslateInstallResult into a line comment'
    Write-Utf8Text -Path $nativeSourcePath -Text $commentedTranslate
    $commentedTranslateResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($commentedTranslateResult.ExitCode -ne 0) -Message 'validator must reject TranslateInstallResult present only in a comment'

    $splicedCommentTranslate = $translatePattern.Replace(
        $nativeSource,
        {
            param($match)
            $indent = $match.Groups['Indent'].Value
            return "$indent// compiler continues this comment across the splice \`n$($match.Value)`n${indent}const auto translated = original;"
        },
        1
    )
    Assert-True -Condition ($splicedCommentTranslate -ne $nativeSource) -Message 'fixture mutation must hide TranslateInstallResult behind a spliced line comment'
    Write-Utf8Text -Path $nativeSourcePath -Text $splicedCommentTranslate
    $splicedCommentResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($splicedCommentResult.ExitCode -ne 0) -Message 'validator must apply C++ line splicing before stripping line comments'

    $disabledPinPattern = [regex]::new(
        '(?ms)(\[\[nodiscard\]\]\s+bool Pin\(\) noexcept\s*\{\s*)(.*?)(^\s*}\s*$)'
    )
    $disabledPin = $disabledPinPattern.Replace(
        $nativeSource,
        {
            param($match)
            return $match.Groups[1].Value + "#if false`n" + $match.Groups[2].Value + "#endif`n        return false;`n" + $match.Groups[3].Value
        },
        1
    )
    Assert-True -Condition ($disabledPin -ne $nativeSource) -Message 'fixture mutation must disable the real PIN call'
    Write-Utf8Text -Path $nativeSourcePath -Text $disabledPin
    $disabledPinResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($disabledPinResult.ExitCode -ne 0) -Message 'validator must reject PIN present only inside #if false'

    $lifetimePattern = [regex]::new('static_cast<void>\(candidate_\.release\(\)\);')
    $stringOnlyLifetime = $lifetimePattern.Replace(
        $nativeSource,
        'constexpr auto lifetimeContractText = "candidate_.release()";',
        1
    )
    Assert-True -Condition ($stringOnlyLifetime -ne $nativeSource) -Message 'fixture mutation must move process-lifetime release into a normal string'
    Write-Utf8Text -Path $nativeSourcePath -Text $stringOnlyLifetime
    $stringOnlyLifetimeResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($stringOnlyLifetimeResult.ExitCode -ne 0) -Message 'validator must reject a lifetime release present only in a string'

    $quotedForbiddenInclude = "#include `"lua.h`"`n$nativeSource"
    Write-Utf8Text -Path $nativeSourcePath -Text $quotedForbiddenInclude
    $quotedForbiddenIncludeResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($quotedForbiddenIncludeResult.ExitCode -ne 0) -Message 'validator must reject a forbidden quoted include header'

    Write-Utf8Text -Path $nativeSourcePath -Text $nativeSource
    $pinSequencePattern = [regex]::new('(?m)^\s*if \(!operations\.Pin\(\)\)\s*$')
    $rawStringOnlyPin = $pinSequencePattern.Replace(
        $nativeSequence,
        "    constexpr auto pinContractText = R`"contract(if (!operations.Pin()))contract`";`n    /* if (!operations.Pin()) */`n    if (false)",
        1
    )
    Assert-True -Condition ($rawStringOnlyPin -ne $nativeSequence) -Message 'fixture mutation must move sequence PIN into a raw string and block comment'
    Write-Utf8Text -Path $nativeSequencePath -Text $rawStringOnlyPin
    $rawStringOnlyPinResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($rawStringOnlyPinResult.ExitCode -ne 0) -Message 'validator must reject a sequence PIN present only in a raw string and block comment'

    Write-Utf8Text -Path $nativeSequencePath -Text $nativeSequence
    $disabledTests = "#if 0`n$nativeSequenceTests`n#endif`nint main() { return 0; }`n"
    Write-Utf8Text -Path $nativeSequenceTestPath -Text $disabledTests
    $disabledTestsResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($disabledTestsResult.ExitCode -ne 0) -Message 'validator must reject failure-injection tests present only inside #if 0'

    Write-Utf8Text -Path $nativeSequenceTestPath -Text $nativeSequenceTests
    $mainCallsPattern = [regex]::new(
        '(?ms)(?<Calls>^[ \t]*TestValidationFailure\(\);[ \t]*\r?\n^[ \t]*TestPinFailure\(\);[ \t]*\r?\n^[ \t]*TestFactoryFailure\(\);[ \t]*\r?\n^[ \t]*TestTrampolinePreparationFailure\(\);[ \t]*\r?\n^[ \t]*TestOriginalPublicationFailure\(\);[ \t]*\r?\n^[ \t]*TestEnableFailure\(\);[ \t]*\r?\n^[ \t]*TestSuccess\(\);[ \t]*\r?\n^[ \t]*TestRateLimit\(\);)'
    )
    $runtimeDeadTests = $mainCallsPattern.Replace(
        $nativeSequenceTests,
        {
            param($match)
            $nestedCalls = [regex]::Replace($match.Groups['Calls'].Value, '(?m)^', '    ')
            return "    if (false)`n    {`n$nestedCalls`n    }"
        },
        1
    )
    Assert-True -Condition ($runtimeDeadTests -ne $nativeSequenceTests) -Message 'fixture mutation must make every injected failure test runtime-dead'
    Write-Utf8Text -Path $nativeSequenceTestPath -Text $runtimeDeadTests
    $runtimeDeadTestsResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($runtimeDeadTestsResult.ExitCode -ne 0) -Message 'validator must require failure tests as direct main-body statements'

    Write-Utf8Text -Path $nativeSequenceTestPath -Text $nativeSequenceTests
    $commentedCmake = ((($nativeCmake -split '\r?\n') | ForEach-Object { "# $_" }) -join "`n") + @'

#[=[ add_library(FreeBuildNative SHARED src/FreeBuildNative.cpp src/BuildContract.cpp) ]=]#
set(contract_spoof "target_link_libraries(FreeBuildNative PRIVATE safetyhook bcrypt) add_executable(FreeBuildInstallSequenceTests tests/InstallSequenceTests.cpp)")
'@
    Write-Utf8Text -Path $nativeCmakePath -Text $commentedCmake
    $commentedCmakeResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($commentedCmakeResult.ExitCode -ne 0) -Message 'validator must reject CMake commands present only in comments'

    $deadFunctionCmake = "function(dead_contract)`n$nativeCmake`nendfunction()`n"
    Write-Utf8Text -Path $nativeCmakePath -Text $deadFunctionCmake
    $deadFunctionResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($deadFunctionResult.ExitCode -ne 0) -Message 'validator must reject required CMake commands inside an uncalled function'

    Write-Utf8Text -Path $nativeCmakePath -Text $nativeCmake
    $legalForbiddenText = $nativeSource + @'

/* VirtualProtect WriteProcessMemory create_inline start_mod DllMain */
constexpr auto ignoredForbiddenNames = "lua_gettop UE4SS Unreal FreeLibrary with escaped quote \" and slash \\";
constexpr char ignoredEscapedQuote = '\'';
'@
    Write-Utf8Text -Path $nativeSourcePath -Text $legalForbiddenText
    $legalForbiddenResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($legalForbiddenResult.ExitCode -eq 0) -Message "validator must ignore forbidden names in legal comments and strings: $($legalForbiddenResult.Output)"

    Write-Utf8Text -Path $nativeSourcePath -Text $nativeSource
    $legalCmakeComment = $nativeCmake + @'

#[=[ Lua UE4SS Unreal UEPseudo and add_library(fake SHARED fake.cpp) are bracket-comment text only. ]=]#
'@
    Write-Utf8Text -Path $nativeCmakePath -Text $legalCmakeComment
    $legalCmakeResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($legalCmakeResult.ExitCode -eq 0) -Message "validator must ignore forbidden CMake names in comments: $($legalCmakeResult.Output)"

    $strictMutationFailures = [System.Collections.Generic.List[string]]::new()
    $restoreNativeFixture = {
        Restore-NativeFixture `
            -SourcePath $nativeSourcePath -SourceText $nativeSource `
            -SequencePath $nativeSequencePath -SequenceText $nativeSequence `
            -PolicyPath $resultPolicyPath -PolicyText $resultPolicy `
            -TestPath $nativeSequenceTestPath -TestText $nativeSequenceTests `
            -CMakePath $nativeCmakePath -CMakeText $nativeCmake
    }

    $strictExportSignaturePattern = [regex]::new(
        '(?ms)^extern\s+"C"\s+__declspec\s*\(\s*dllexport\s*\)\s*\r?\nint\s+__cdecl\s+luaopen_FreeBuildNative\s*\(\s*lua_State\s*\*\s*\)\s*noexcept(?=\r?\n\{)'
    )
    & $restoreNativeFixture
    $nonCLinkage = $nativeSource.Replace(
        'extern "C" __declspec(dllexport)',
        'extern __declspec(dllexport)')
    Assert-True -Condition ($nonCLinkage -ne $nativeSource) -Message 'fixture mutation must change the exported initializer language linkage'
    Write-Utf8Text -Path $nativeSourcePath -Text $nonCLinkage
    Add-AcceptedMutation `
        -Failures $strictMutationFailures `
        -Root $resolvedTempRoot `
        -Name 'non-C exported initializer linkage' `
        -ExpectedPattern 'C-linkage|extern "C"'

    & $restoreNativeFixture
    $prefixedCLinkage = $nativeSource.Replace(
        'extern "C" __declspec(dllexport)',
        'extern u8"C" __declspec(dllexport)')
    Assert-True -Condition ($prefixedCLinkage -ne $nativeSource) -Message 'fixture mutation must prefix the exported initializer linkage literal'
    Write-Utf8Text -Path $nativeSourcePath -Text $prefixedCLinkage
    Add-AcceptedMutation `
        -Failures $strictMutationFailures `
        -Root $resolvedTempRoot `
        -Name 'prefixed C-linkage literal' `
        -ExpectedPattern 'exact extern "C"'

    & $restoreNativeFixture
    $macroExport = $strictExportSignaturePattern.Replace(
        $nativeSource,
        "#define FREEBUILD_EXPORTED_INITIALIZER extern `"C`" __declspec(dllexport) int __cdecl luaopen_FreeBuildNative(lua_State*) noexcept`nFREEBUILD_EXPORTED_INITIALIZER",
        1
    )
    Assert-True -Condition ($macroExport -ne $nativeSource) -Message 'fixture mutation must express the export signature only through a macro'
    Write-Utf8Text -Path $nativeSourcePath -Text $macroExport
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'macro-only export signature' -ExpectedPattern 'forbidden preprocessor directive #define'

    & $restoreNativeFixture
    $digraphMacroExport = $strictExportSignaturePattern.Replace(
        $nativeSource,
        "%:define FREEBUILD_EXPORTED_INITIALIZER extern `"C`" __declspec(dllexport) int __cdecl luaopen_FreeBuildNative(lua_State*) noexcept`nFREEBUILD_EXPORTED_INITIALIZER",
        1
    )
    Assert-True -Condition ($digraphMacroExport -ne $nativeSource) -Message 'fixture mutation must express the export signature through a %:define digraph'
    Write-Utf8Text -Path $nativeSourcePath -Text $digraphMacroExport
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'digraph macro-only export signature' -ExpectedPattern 'forbidden preprocessor digraph %:'

    & $restoreNativeFixture
    $macroGate = $pinSequencePattern.Replace(
        $nativeSequence,
        "#define FREEBUILD_PIN_GATE if (!operations.Pin())`n    FREEBUILD_PIN_GATE",
        1
    )
    Assert-True -Condition ($macroGate -ne $nativeSequence) -Message 'fixture mutation must express the PIN gate only through a macro'
    Write-Utf8Text -Path $nativeSequencePath -Text $macroGate
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'macro-only install gate' -ExpectedPattern 'forbidden preprocessor directive #define'

    & $restoreNativeFixture
    $noOpTestMacro = [regex]::Replace(
        $nativeSequenceTests,
        '(?m)^int main\(\)',
        "#define TestValidationFailure() ((void)0)`nint main()",
        1
    )
    Assert-True -Condition ($noOpTestMacro -ne $nativeSequenceTests) -Message 'fixture mutation must macro-replace one main test call with a no-op'
    Write-Utf8Text -Path $nativeSequenceTestPath -Text $noOpTestMacro
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'no-op test-call macro' -ExpectedPattern 'forbidden preprocessor directive #define'

    foreach ($directiveWhitespaceCase in @(
        @{ Name = 'VT-prefixed no-op test macro'; Prefix = [string][char]0x0B },
        @{ Name = 'FF-prefixed no-op test macro'; Prefix = [string][char]0x0C }
    )) {
        & $restoreNativeFixture
        $whitespaceMacro = [regex]::Replace(
            $nativeSequenceTests,
            '(?m)^int main\(\)',
            ($directiveWhitespaceCase.Prefix + "#define TestValidationFailure() ((void)0)`nint main()"),
            1
        )
        Assert-True -Condition ($whitespaceMacro -ne $nativeSequenceTests) -Message "fixture mutation must create $($directiveWhitespaceCase.Name)"
        Write-Utf8Text -Path $nativeSequenceTestPath -Text $whitespaceMacro
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $directiveWhitespaceCase.Name `
            -ExpectedPattern 'forbidden preprocessor directive #define'
    }

    & $restoreNativeFixture
    $unusedPinGate = $pinSequencePattern.Replace($nativeSequence, '    if (false)', 1)
    $unusedPinGate = $unusedPinGate.Replace(
        '[[nodiscard]] constexpr bool ShouldLogConversionCount',
        "template <InstallOperations Operations>`nvoid UnusedPinGate(Operations& operations)`n{`n    if (!operations.Pin()) {}`n}`n`n[[nodiscard]] constexpr bool ShouldLogConversionCount"
    )
    Assert-True -Condition ($unusedPinGate -ne $nativeSequence) -Message 'fixture mutation must move the PIN gate into an unused helper'
    Write-Utf8Text -Path $nativeSequencePath -Text $unusedPinGate
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'install gate in unused helper' -ExpectedPattern 'RunInstallSequence must keep the exact'

    & $restoreNativeFixture
    $unusedTranslate = $translatePattern.Replace(
        $nativeSource,
        { param($match) $match.Groups['Indent'].Value + 'const auto translated = original;' },
        1
    )
    $unusedTranslate = $unusedTranslate.Replace(
        'class InstallationOperations',
        "[[nodiscard]] std::uint8_t UnusedTranslateContract(std::uint8_t original) noexcept`n{`n    return FreeBuild::TranslateInstallResult(original);`n}`n`nclass InstallationOperations"
    )
    Assert-True -Condition ($unusedTranslate -ne $nativeSource) -Message 'fixture mutation must move TranslateInstallResult into an unused helper'
    Write-Utf8Text -Path $nativeSourcePath -Text $unusedTranslate
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'translation call in unused helper' -ExpectedPattern 'HookedInstallCheck must'

    & $restoreNativeFixture
    $unusedValidationContract = $nativeSequenceTests.Replace(
        'FakeOperations operations{FailurePoint::Validation};',
        'FakeOperations operations{FailurePoint::None};'
    )
    $unusedValidationContract = $unusedValidationContract.Replace(
        'int main()',
        "void UnusedValidationContract()`n{`n    FakeOperations operations{FailurePoint::Validation};`n    static_cast<void>(operations);`n}`n`nint main()"
    )
    Assert-True -Condition ($unusedValidationContract -ne $nativeSequenceTests) -Message 'fixture mutation must move validation failure setup into an unused helper'
    Write-Utf8Text -Path $nativeSequenceTestPath -Text $unusedValidationContract
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'test contract in unused helper' -ExpectedPattern 'TestValidationFailure must directly assert'

    & $restoreNativeFixture
    $sequenceOrderPattern = [regex]::new(
        '(?ms)(?<Prepare>^[ \t]*if \(!operations\.PrepareTrampoline\(\)\).*?^[ \t]*}\r?\n)(?<Publish>^[ \t]*if \(!operations\.PublishOriginal\(\)\).*?^[ \t]*}\r?\n)'
    )
    $reorderedSequence = $sequenceOrderPattern.Replace(
        $nativeSequence,
        { param($match) $match.Groups['Publish'].Value + $match.Groups['Prepare'].Value },
        1
    )
    Assert-True -Condition ($reorderedSequence -ne $nativeSequence) -Message 'fixture mutation must reorder preparation and publication gates'
    Write-Utf8Text -Path $nativeSequencePath -Text $reorderedSequence
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'reordered install gates' -ExpectedPattern 'RunInstallSequence must keep the exact'

    $exportBodyPattern = [regex]::new(
        '(?ms)(?<Prefix>^extern\s+"C"\s+__declspec\s*\(\s*dllexport\s*\)\s*\r?\nint\s+__cdecl\s+luaopen_FreeBuildNative\s*\(\s*lua_State\s*\*\s*\)\s*noexcept\s*\r?\n\{\r?\n)(?<Body>.*?)(?<Suffix>^\}\s*$)'
    )
    foreach ($initializerCase in @(
        @{
            Name = 'initializer call_once only in unused helper'
            Edit = {
                param($body)
                $body.Replace('std::call_once(once, [] {', 'UnusedCallOnce(once, [] {')
            }
            Decoy = "`nvoid UnusedInitializerCallOnce()`n{`n    std::once_flag once;`n    std::call_once(once, [] {});`n}`n"
        },
        @{
            Name = 'initializer catch-all only in unused helper'
            Edit = {
                param($body)
                [regex]::Replace($body, 'catch\s*\(\.\.\.\)', 'catch (const std::exception&)', 1)
            }
            Decoy = "`nvoid UnusedInitializerCatch()`n{`n    try {}`n    catch (...) {}`n}`n"
        },
        @{
            Name = 'initializer status replay only in unused helper'
            Edit = {
                param($body)
                $body.Replace('ReplayStatusLogLocked();', 'StoreTerminalFailure();')
            }
            Decoy = "`nvoid UnusedInitializerReplay()`n{`n    ReplayStatusLogLocked();`n}`n"
        }
    )) {
        & $restoreNativeFixture
        $mutatedInitializer = $exportBodyPattern.Replace(
            $nativeSource,
            {
                param($match)
                $edited = & $initializerCase.Edit $match.Groups['Body'].Value
                return $match.Groups['Prefix'].Value + $edited + $match.Groups['Suffix'].Value
            },
            1)
        $mutatedInitializer += $initializerCase.Decoy
        Assert-True -Condition ($mutatedInitializer -ne $nativeSource) -Message "fixture mutation must create $($initializerCase.Name)"
        Write-Utf8Text -Path $nativeSourcePath -Text $mutatedInitializer
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $initializerCase.Name `
            -ExpectedPattern 'Native exported initializer must keep the exact'
    }

    foreach ($productionCase in @(
        @{
            Name = 'production Validate early success'
            Function = 'Validate'
            Pattern = '(?m)\[\[nodiscard\]\]\s+bool\s+Validate\s*\(\s*\)\s*noexcept\s*\{'
            Edit = { param($body) "`n        return true;" + $body }
        },
        @{
            Name = 'production Pin early success'
            Function = 'Pin'
            Pattern = '(?m)\[\[nodiscard\]\]\s+bool\s+Pin\s*\(\s*\)\s*noexcept\s*\{'
            Edit = { param($body) "`n        return true;" + $body }
        },
        @{
            Name = 'production Initialize bypasses sequence'
            Function = 'InitializeNativeSupport'
            Pattern = '(?m)\bvoid\s+InitializeNativeSupport\s*\(\s*\)\s*\{'
            Edit = {
                param($body)
                "`n    StoreTerminalStatus(FreeBuild::NativeStatus::HookActive);`n"
            }
        },
        @{
            Name = 'production ModuleAddress wrong anchor'
            Function = 'ModuleAddress'
            Pattern = '(?m)\[\[nodiscard\]\]\s+LPCWSTR\s+ModuleAddress\s*\(\s*\)\s*noexcept\s*\{'
            Edit = {
                param($body)
                $body.Replace(
                    'return reinterpret_cast<LPCWSTR>(&moduleAddressAnchor);',
                    'return reinterpret_cast<LPCWSTR>(GetModuleHandleW(nullptr));')
            }
        }
    )) {
        & $restoreNativeFixture
        $productionMutation = Edit-BalancedFunction `
            -Text $nativeSource `
            -SignaturePattern $productionCase.Pattern `
            -Context $productionCase.Function `
            -Edit $productionCase.Edit
        Assert-True -Condition ($productionMutation -ne $nativeSource) -Message "fixture mutation must create $($productionCase.Name)"
        Write-Utf8Text -Path $nativeSourcePath -Text $productionMutation
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $productionCase.Name `
            -ExpectedPattern "Production $($productionCase.Function) must match"
    }

    & $restoreNativeFixture
    $resultPolicyMutation = Edit-BalancedFunction `
        -Text $resultPolicy `
        -SignaturePattern '(?m)\[\[nodiscard\]\]\s+constexpr\s+std::uintptr_t\s+RaiseZeroConnectivitySupportLevel\s*\(\s*std::uintptr_t\s+value\s*\)\s*noexcept\s*\{' `
        -Context 'RaiseZeroConnectivitySupportLevel' `
        -Edit { param($body) "`n    return value;" + $body }
    Assert-True -Condition ($resultPolicyMutation -ne $resultPolicy) -Message 'fixture mutation must bypass the connectivity support policy'
    Write-Utf8Text -Path $resultPolicyPath -Text $resultPolicyMutation
    Add-AcceptedMutation `
        -Failures $strictMutationFailures `
        -Root $resolvedTempRoot `
        -Name 'result policy connectivity helper bypass' `
        -ExpectedPattern 'Result policy RaiseZeroConnectivitySupportLevel must match'

    & $restoreNativeFixture
    $anchorDeclarationMutation = $nativeSource.Replace(
        'constinit std::byte moduleAddressAnchor{};',
        'constinit std::byte moduleAddressAnchor;')
    Assert-True -Condition ($anchorDeclarationMutation -ne $nativeSource) -Message 'fixture mutation must drift the exact module anchor declaration'
    Write-Utf8Text -Path $nativeSourcePath -Text $anchorDeclarationMutation
    Add-AcceptedMutation `
        -Failures $strictMutationFailures `
        -Root $resolvedTempRoot `
        -Name 'production module anchor declaration drift' `
        -ExpectedPattern 'Production ModuleAddress must use exactly one reviewed constinit'

    foreach ($helperCase in @(
        @{
            Name = 'test Fail exits successfully'
            Function = 'Fail'
            Pattern = '(?m)\[\[noreturn\]\]\s+void\s+Fail\s*\(\s*std::string_view\s+message\s*\)\s*\{'
            From = 'std::exit(EXIT_FAILURE);'
            To = 'std::exit(EXIT_SUCCESS);'
        },
        @{
            Name = 'test Require no-op failure branch'
            Function = 'Require'
            Pattern = '(?m)\bvoid\s+Require\s*\(\s*bool\s+condition\s*,\s*std::string_view\s+message\s*\)\s*\{'
            From = 'Fail(message);'
            To = 'return;'
        },
        @{
            Name = 'test RequireCalls no-op mismatch branch'
            Function = 'RequireCalls'
            Pattern = '(?m)\bvoid\s+RequireCalls\s*\(\s*const\s+FakeOperations\s*&\s*operations\s*,\s*std::initializer_list\s*<\s*std::string_view\s*>\s*expected\s*,\s*std::string_view\s+context\s*\)\s*\{'
            From = 'Fail(context);'
            To = 'return;'
        }
    )) {
        & $restoreNativeFixture
        $helperMutation = Edit-BalancedFunction `
            -Text $nativeSequenceTests `
            -SignaturePattern $helperCase.Pattern `
            -Context $helperCase.Function `
            -Edit { param($body) $body.Replace($helperCase.From, $helperCase.To) }
        Assert-True -Condition ($helperMutation -ne $nativeSequenceTests) -Message "fixture mutation must create $($helperCase.Name)"
        Write-Utf8Text -Path $nativeSequenceTestPath -Text $helperMutation
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $helperCase.Name `
            -ExpectedPattern "Native test helper $($helperCase.Function) must match"
    }

    $scenarioMutationSpecs = @(
        [pscustomobject]@{
            Name = 'TestValidationFailure'; Failure = 'Validation'; Status = 'UnsupportedBuild'; MutatedStatus = 'HookActive'
            Calls = '{"validate"}'; MutatedCalls = '{"pin"}'
            State = '!operations.candidate && !operations.originalPublished && !operations.active'
        },
        [pscustomobject]@{
            Name = 'TestPinFailure'; Failure = 'Pin'; Status = 'PinFailed'; MutatedStatus = 'HookActive'
            Calls = '{"validate", "pin"}'; MutatedCalls = '{"pin", "validate"}'
            State = '!operations.candidate && !operations.originalPublished && !operations.active'
        },
        [pscustomobject]@{
            Name = 'TestFactoryFailure'; Failure = 'Factory'; Status = 'HookFailed'; MutatedStatus = 'HookActive'
            Calls = '{"validate", "pin", "factory"}'; MutatedCalls = '{"pin", "validate", "factory"}'
            State = '!operations.candidate && !operations.originalPublished && !operations.active'
        },
        [pscustomobject]@{
            Name = 'TestTrampolinePreparationFailure'; Failure = 'Prepare'; Status = 'HookFailed'; MutatedStatus = 'HookActive'
            Calls = '{"validate", "pin", "factory", "prepare", "discard"}'; MutatedCalls = '{"pin", "validate", "factory", "prepare", "discard"}'
            State = '!operations.candidate && !operations.originalPublished && !operations.active'
        },
        [pscustomobject]@{
            Name = 'TestOriginalPublicationFailure'; Failure = 'Publish'; Status = 'HookFailed'; MutatedStatus = 'HookActive'
            Calls = '{"validate", "pin", "factory", "prepare", "publish", "discard"}'; MutatedCalls = '{"pin", "validate", "factory", "prepare", "publish", "discard"}'
            State = '!operations.candidate && !operations.originalPublished && !operations.active'
        },
        [pscustomobject]@{
            Name = 'TestEnableFailure'; Failure = 'Enable'; Status = 'HookFailed'; MutatedStatus = 'HookActive'
            Calls = '{"validate", "pin", "factory", "prepare", "publish", "enable", "clear", "discard"}'; MutatedCalls = '{"pin", "validate", "factory", "prepare", "publish", "enable", "clear", "discard"}'
            State = '!operations.candidate && !operations.originalPublished && !operations.active'
        },
        [pscustomobject]@{
            Name = 'TestSuccess'; Failure = ''; Status = 'HookActive'; MutatedStatus = 'HookFailed'
            Calls = '{"validate", "pin", "factory", "prepare", "publish", "enable", "commit"}'; MutatedCalls = '{"pin", "validate", "factory", "prepare", "publish", "enable", "commit"}'
            State = '!operations.candidate && operations.originalPublished && operations.active'
        }
    )
    foreach ($scenarioSpec in $scenarioMutationSpecs) {
        & $restoreNativeFixture
        $failureMutation = Edit-TestFunction `
            -Text $nativeSequenceTests `
            -Name $scenarioSpec.Name `
            -Edit {
                param($body)
                if ([string]::IsNullOrEmpty($scenarioSpec.Failure)) {
                    return $body.Replace(
                        'FakeOperations operations;',
                        'FakeOperations operations{FailurePoint::Validation};')
                }
                return $body.Replace(
                    "FailurePoint::$($scenarioSpec.Failure)",
                    'FailurePoint::None')
            }
        if (-not [string]::IsNullOrEmpty($scenarioSpec.Failure)) {
            $failureMutation += "`nvoid Unused$($scenarioSpec.Name)FailurePoint()`n{`n    static_cast<void>(FailurePoint::$($scenarioSpec.Failure));`n}`n"
        }
        Assert-True -Condition ($failureMutation -ne $nativeSequenceTests) -Message "fixture must break $($scenarioSpec.Name) failure point"
        Write-Utf8Text -Path $nativeSequenceTestPath -Text $failureMutation
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name "$($scenarioSpec.Name) local failure point" `
            -ExpectedPattern "Native install scenario $($scenarioSpec.Name)"

        & $restoreNativeFixture
        $statusMutation = Edit-TestFunction `
            -Text $nativeSequenceTests `
            -Name $scenarioSpec.Name `
            -Edit {
                param($body)
                $body.Replace(
                    "NativeStatus::$($scenarioSpec.Status)",
                    "NativeStatus::$($scenarioSpec.MutatedStatus)")
            }
        Assert-True -Condition ($statusMutation -ne $nativeSequenceTests) -Message "fixture must break $($scenarioSpec.Name) status"
        Write-Utf8Text -Path $nativeSequenceTestPath -Text $statusMutation
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name "$($scenarioSpec.Name) local status" `
            -ExpectedPattern "Native install scenario $($scenarioSpec.Name)"

        & $restoreNativeFixture
        $callMutation = Edit-TestFunction `
            -Text $nativeSequenceTests `
            -Name $scenarioSpec.Name `
            -Edit {
                param($body)
                $body.Replace($scenarioSpec.Calls, $scenarioSpec.MutatedCalls)
            }
        Assert-True -Condition ($callMutation -ne $nativeSequenceTests) -Message "fixture must break $($scenarioSpec.Name) call order"
        Write-Utf8Text -Path $nativeSequenceTestPath -Text $callMutation
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name "$($scenarioSpec.Name) local call order" `
            -ExpectedPattern "Native install scenario $($scenarioSpec.Name)"

        & $restoreNativeFixture
        $stateMutation = Edit-TestFunction `
            -Text $nativeSequenceTests `
            -Name $scenarioSpec.Name `
            -Edit {
                param($body)
                $body.Replace($scenarioSpec.State, 'true')
            }
        Assert-True -Condition ($stateMutation -ne $nativeSequenceTests) -Message "fixture must break $($scenarioSpec.Name) terminal state"
        Write-Utf8Text -Path $nativeSequenceTestPath -Text $stateMutation
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name "$($scenarioSpec.Name) local terminal state" `
            -ExpectedPattern "Native install scenario $($scenarioSpec.Name)"
    }

    foreach ($rateCase in @(
        @{ Name = 'rate-limit required milestone'; From = '100ULL, 1000ULL'; To = '101ULL, 1000ULL' },
        @{ Name = 'rate-limit rejected milestone'; From = '99ULL, 101ULL'; To = '99ULL, 100ULL' }
    )) {
        & $restoreNativeFixture
        $rateMutation = Edit-TestFunction `
            -Text $nativeSequenceTests `
            -Name 'TestRateLimit' `
            -Edit { param($body) $body.Replace($rateCase.From, $rateCase.To) }
        Assert-True -Condition ($rateMutation -ne $nativeSequenceTests) -Message "fixture must break $($rateCase.Name)"
        Write-Utf8Text -Path $nativeSequenceTestPath -Text $rateMutation
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $rateCase.Name `
            -ExpectedPattern 'TestRateLimit must directly assert'
    }

    & $restoreNativeFixture
    $headerStatusSpoof = $nativeSource.Replace(
        '[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE',
        '[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_FAILED'
    )
    $headerStatusSpoof = "#include `"[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`"`n$headerStatusSpoof"
    Write-Utf8Text -Path $nativeSourcePath -Text $headerStatusSpoof
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'required status text only in quoted include header' -ExpectedPattern 'missing required string literal: NATIVE_STATUS=HOOK_ACTIVE'

    & $restoreNativeFixture
    $lockedHash = '2FF94A03BC777661BE100249B4940242F70661D890C6B8F8ACA4D6DCE79EE5A5'
    $headerHashSpoof = $nativeSource.Replace($lockedHash, ('0' * 64))
    $headerHashSpoof = "#include <$lockedHash>`n$headerHashSpoof"
    Write-Utf8Text -Path $nativeSourcePath -Text $headerHashSpoof
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'required hash text only in angle include header' -ExpectedPattern 'missing required string literal:[\s\S]*2FF94A03'

    foreach ($lineEndingCase in @(
        @{ Name = 'raw literal with LF'; Eol = "`n" },
        @{ Name = 'raw literal with CRLF'; Eol = "`r`n" }
    )) {
        & $restoreNativeFixture
        $rawLiteral = 'constexpr auto forbiddenRawContract = R"dialect(' +
            $lineEndingCase.Eol + 'candidate_.release()' +
            $lineEndingCase.Eol + ')dialect";' + $lineEndingCase.Eol
        Write-Utf8Text -Path $nativeSourcePath -Text ($nativeSource + $lineEndingCase.Eol + $rawLiteral)
        Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name $lineEndingCase.Name -ExpectedPattern 'raw string literal'
    }

    foreach ($spliceCase in @(
        @{ Name = 'line splice with LF'; Eol = "`n" },
        @{ Name = 'line splice with CRLF'; Eol = "`r`n" },
        @{ Name = 'line splice with CR'; Eol = "`r" }
    )) {
        & $restoreNativeFixture
        $splice = '// strict dialect splice \' + $spliceCase.Eol + '// continued' + $spliceCase.Eol
        Write-Utf8Text -Path $nativeSourcePath -Text ($nativeSource + $spliceCase.Eol + $splice)
        Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name $spliceCase.Name -ExpectedPattern 'backslash-newline splice'
    }

    & $restoreNativeFixture
    Write-Utf8Text -Path $nativeSourcePath -Text ($nativeSource + "`rstatic_assert(true);`n")
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'C++ bare CR line ending' -ExpectedPattern 'forbidden bare CR line ending'

    foreach ($directiveCase in @(
        @{ Name = 'mixed-case #if True'; Text = "#if True`nstatic_assert(true);`n#endif`n" },
        @{ Name = 'mixed-case #elif True'; Text = "#if false`n#elif True`nstatic_assert(true);`n#endif`n" },
        @{ Name = '#line directive'; Text = "#line 1 `"FreeBuildNative.cpp`"`n" },
        @{ Name = '#include_next directive'; Text = "#include_next <vector>`n" },
        @{ Name = '#undef directive'; Text = "#undef NOMINMAX`n" },
        @{ Name = '#ifdef directive'; Text = "#ifdef NOMINMAX`n#endif`n" },
        @{ Name = '#ifndef directive'; Text = "#ifndef NOMINMAX`n#endif`n" },
        @{ Name = 'non-allowlisted include'; Text = "#include <map>`n" },
        @{ Name = '#pragma once outside header'; Text = "#pragma once`n" }
    )) {
        & $restoreNativeFixture
        Write-Utf8Text -Path $nativeSourcePath -Text ($directiveCase.Text + $nativeSource)
        Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name $directiveCase.Name -ExpectedPattern '(forbidden preprocessor directive|include allowlist mismatch|must not contain #pragma once)'
    }

    & $restoreNativeFixture
    $commentedDirectives = $nativeSource + @'

// #define FREEBUILD_COMMENT_ONLY 1
/*
#if true
#undef FREEBUILD_COMMENT_ONLY
#endif
*/
'@
    Write-Utf8Text -Path $nativeSourcePath -Text $commentedDirectives
    $commentedDirectiveResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($commentedDirectiveResult.ExitCode -eq 0) -Message "validator must ignore directives in comments: $($commentedDirectiveResult.Output)"

    foreach ($pragmaCase in @(
        @{
            Name = 'missing header pragma once'
            Text = [regex]::Replace($nativeSequence, '(?m)^#pragma once\r?\n', '', 1)
            Pattern = 'exactly one #pragma once directive; found 0'
        },
        @{
            Name = 'duplicate header pragma once'
            Text = "#pragma once`n$nativeSequence"
            Pattern = 'exactly one #pragma once directive; found 2'
        },
        @{
            Name = 'header pragma once after include'
            Text = [regex]::Replace(
                $nativeSequence,
                '(?m)^#pragma once\r?\n\r?\n#include <concepts>',
                "#include <concepts>`n#pragma once",
                1)
            Pattern = 'first preprocessor directive'
        }
    )) {
        & $restoreNativeFixture
        Assert-True -Condition ($pragmaCase.Text -ne $nativeSequence) -Message "fixture mutation must create $($pragmaCase.Name)"
        Write-Utf8Text -Path $nativeSequencePath -Text $pragmaCase.Text
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $pragmaCase.Name `
            -ExpectedPattern $pragmaCase.Pattern
    }

    $nativeLibraryPattern = [regex]::new(
        '(?ms)^add_library\(\s*FreeBuildNative\s+SHARED\s+src/FreeBuildNative\.cpp\s+src/BuildContract\.cpp\)\s*$'
    )
    $cmakeScopes = @(
        @{ Name = 'CMake bracket-comment command'; Pattern = 'exact reviewed command'; Wrap = { param($command) "#[=[$command]=]#" } },
        @{ Name = 'CMake quoted-argument command'; Pattern = 'exact reviewed command'; Wrap = { param($command) "set(contract_decoy `"$command`")" } },
        @{ Name = 'CMake bracket-argument command'; Pattern = 'exact reviewed command'; Wrap = { param($command) "set(contract_decoy [=[$command]=])" } },
        @{ Name = 'CMake function scope'; Pattern = 'Control-flow commands'; Wrap = { param($command) "function(dead_contract)`n$command`nendfunction()" } },
        @{ Name = 'CMake macro scope'; Pattern = 'Control-flow commands'; Wrap = { param($command) "macro(dead_contract)`n$command`nendmacro()" } },
        @{ Name = 'CMake false conditional'; Pattern = 'Control-flow commands'; Wrap = { param($command) "if(FALSE)`n$command`nendif()" } },
        @{ Name = 'CMake empty foreach'; Pattern = 'Control-flow commands'; Wrap = { param($command) "foreach(dead IN ITEMS)`n$command`nendforeach()" } },
        @{ Name = 'CMake false while'; Pattern = 'Control-flow commands'; Wrap = { param($command) "while(FALSE)`n$command`nendwhile()" } },
        @{ Name = 'CMake block scope'; Pattern = 'Control-flow commands'; Wrap = { param($command) "block()`n$command`nendblock()" } }
    )
    foreach ($scopeCase in $cmakeScopes) {
        & $restoreNativeFixture
        $scopedCmake = $nativeLibraryPattern.Replace(
            $nativeCmake,
            { param($match) & $scopeCase.Wrap $match.Value },
            1
        )
        Assert-True -Condition ($scopedCmake -ne $nativeCmake) -Message "fixture mutation must create $($scopeCase.Name)"
        Write-Utf8Text -Path $nativeCmakePath -Text $scopedCmake
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $scopeCase.Name `
            -ExpectedPattern $scopeCase.Pattern
    }

    & $restoreNativeFixture
    Write-Utf8Text -Path $nativeCmakePath -Text ("return()`n" + $nativeCmake)
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'CMake top-level return' -ExpectedPattern 'Control-flow commands'

    & $restoreNativeFixture
    Write-Utf8Text `
        -Path $nativeCmakePath `
        -Text ($nativeCmake + "`n# CR-only comment must not hide the next command`rmessage(STATUS hidden_contract)`n")
    Add-AcceptedMutation -Failures $strictMutationFailures -Root $resolvedTempRoot -Name 'CMake bare CR comment boundary' -ExpectedPattern 'forbidden bare CR line ending'

    foreach ($cmakeMutation in @(
        @{
            Name = 'CMake unexpected command'
            Text = $nativeCmake + "`nmessage(STATUS FreeBuildContract)`n"
        },
        @{
            Name = 'CMake unexpected target'
            Text = $nativeCmake + "`nadd_library(UnexpectedFreeBuildTarget STATIC src/BuildContract.cpp)`n"
        },
        @{
            Name = 'CMake duplicate native link command'
            Text = $nativeCmake + "`ntarget_link_libraries(FreeBuildNative PRIVATE safetyhook bcrypt)`n"
        },
        @{
            Name = 'CMake extra native source'
            Text = $nativeCmake.Replace(
                'src/FreeBuildNative.cpp' + "`n" + '    src/BuildContract.cpp)',
                'src/FreeBuildNative.cpp' + "`n" + '    src/BuildContract.cpp' + "`n" + '    src/Unexpected.cpp)')
        },
        @{
            Name = 'CMake extra native link library'
            Text = $nativeCmake.Replace(
                'target_link_libraries(FreeBuildNative PRIVATE safetyhook bcrypt)',
                'target_link_libraries(FreeBuildNative PRIVATE safetyhook bcrypt user32)')
        }
    )) {
        & $restoreNativeFixture
        Assert-True -Condition ($cmakeMutation.Text -ne $nativeCmake) -Message "fixture mutation must create $($cmakeMutation.Name)"
        Write-Utf8Text -Path $nativeCmakePath -Text $cmakeMutation.Text
        Add-AcceptedMutation `
            -Failures $strictMutationFailures `
            -Root $resolvedTempRoot `
            -Name $cmakeMutation.Name `
            -ExpectedPattern 'exact reviewed command and target multiset'
    }

    & $restoreNativeFixture
    $withoutBrepro = $nativeCmake.Replace(
        'target_link_options(FreeBuildNative PRIVATE /Brepro)' + "`n",
        '')
    Assert-True -Condition ($withoutBrepro -ne $nativeCmake) -Message 'fixture mutation must remove the /Brepro link option'
    Write-Utf8Text -Path $nativeCmakePath -Text $withoutBrepro
    Add-AcceptedMutation `
        -Failures $strictMutationFailures `
        -Root $resolvedTempRoot `
        -Name 'CMake missing /Brepro link option' `
        -ExpectedPattern 'exact reviewed command and target multiset'

    & $restoreNativeFixture
    $caseInsensitiveCmake = [regex]::Replace(
        $nativeCmake,
        '(?m)^(?<Name>[a-z_]+)(?=\s*\()',
        { param($match) $match.Groups['Name'].Value.ToUpperInvariant() }
    )
    Write-Utf8Text -Path $nativeCmakePath -Text $caseInsensitiveCmake
    $caseInsensitiveCmakeResult = Invoke-FixtureValidation -Root $resolvedTempRoot
    Assert-True -Condition ($caseInsensitiveCmakeResult.ExitCode -eq 0) -Message "validator must treat real CMake command names case-insensitively: $($caseInsensitiveCmakeResult.Output)"

    & $restoreNativeFixture
    Assert-True `
        -Condition ($strictMutationFailures.Count -eq 0) `
        -Message ("validator accepted strict-dialect mutations: " + [string]::Join(', ', $strictMutationFailures))

    Write-Host 'PASS: validator mutation tests'
}
finally {
    if (Test-Path -LiteralPath $resolvedTempRoot) {
        Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force
    }
}

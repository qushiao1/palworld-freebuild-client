[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Equal {
    param(
        [AllowNull()]$Actual,
        [AllowNull()]$Expected,
        [Parameter(Mandatory)][string]$Message
    )
    if ($Actual -ne $Expected) {
        throw "Assertion failed: $Message. Expected='$Expected'; Actual='$Actual'."
    }
}

function Invoke-ChildPowerShell {
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$ScriptArguments = @()
    )

    $output = @(& pwsh -NoProfile -File $ScriptPath @ScriptArguments 2>&1)
    return [PSCustomObject]@{
        ExitCode = $LASTEXITCODE
        Output = ($output | Out-String).Trim()
    }
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Value
    )
    $parent = Split-Path -Parent $Path
    [void](New-Item -ItemType Directory -Path $parent -Force)
    $Value | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8NoBOM
}

function Get-Sha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-TestTreeFingerprint {
    param([Parameter(Mandatory)][string]$Root)

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        return '[]'
    }
    $rootFull = [System.IO.Path]::GetFullPath($Root)
    $records = @(Get-ChildItem -LiteralPath $rootFull -Recurse -Force | ForEach-Object {
        $relativePath = [System.IO.Path]::GetRelativePath($rootFull, $_.FullName).Replace('\', '/')
        if ($_.PSIsContainer) {
            [PSCustomObject]@{ kind = 'directory'; relativePath = $relativePath; length = 0; sha256 = '' }
        }
        else {
            [PSCustomObject]@{
                kind = 'file'
                relativePath = $relativePath
                length = [Int64]$_.Length
                sha256 = Get-Sha256 -Path $_.FullName
            }
        }
    } | Sort-Object kind, relativePath)
    return ($records | ConvertTo-Json -Depth 4 -Compress)
}

function Add-TestFaultHooks {
    param(
        [Parameter(Mandatory)][string]$InstallScriptPath,
        [Parameter(Mandatory)][string]$UninstallScriptPath
    )

    $installText = Get-Content -LiteralPath $InstallScriptPath -Raw
    $sourceAnchorNeedle = '    -SourceProbe $sourceProbe'
    $sourceAnchorHook = @'
if ($env:FREEBUILD_TEST_TRY_REPLACE_NATIVE_SOURCE -eq '1') {
    $testSourceSwap = $nativeRuntimeContract.sourcePath + '.anchor-test-swapped'
    $testSourceWasReplaceable = $false
    try {
        Move-Item -LiteralPath $nativeRuntimeContract.sourcePath -Destination $testSourceSwap
        $testSourceWasReplaceable = $true
    }
    catch {
        $testSourceWasReplaceable = $false
    }
    if ($testSourceWasReplaceable) {
        Move-Item -LiteralPath $testSourceSwap -Destination $nativeRuntimeContract.sourcePath
        throw 'Native source remained replaceable after contract validation.'
    }
}
'@
    Assert-Equal ([regex]::Matches($installText, [regex]::Escape($sourceAnchorNeedle))).Count 1 'TEMP install source-anchor marker must be unique'
    $installText = $installText.Replace($sourceAnchorNeedle, $sourceAnchorNeedle + "`r`n" + $sourceAnchorHook.TrimEnd())

    $parentAnchorNeedle = '$operations = [System.Collections.Generic.List[object]]::new()'
    $parentAnchorHook = @'
if ($env:FREEBUILD_TEST_TRY_RENAME_STABLE_PARENT -eq '1') {
    $testStableParent = Split-Path -Parent $probeDestination
    $testStableParentSwap = $testStableParent + '.anchor-test-swapped'
    $testStableParentWasReplaceable = $false
    try {
        Move-Item -LiteralPath $testStableParent -Destination $testStableParentSwap
        $testStableParentWasReplaceable = $true
    }
    catch {
        $testStableParentWasReplaceable = $false
    }
    # If Windows permits the rename despite the no-delete-share handle, leave the
    # directory moved so the production handle final-path recheck must fail closed.
}
'@
    Assert-Equal ([regex]::Matches($installText, [regex]::Escape($parentAnchorNeedle))).Count 1 'TEMP install parent-anchor marker must be unique'
    $installText = $installText.Replace($parentAnchorNeedle, $parentAnchorNeedle + "`r`n" + $parentAnchorHook.TrimEnd())

    $pinnedReturnNeedle = '    Assert-SnapshotsEqual -Expected (Get-TreeSnapshot -Root $Source) -Actual (Get-TreeSnapshot -Root $Destination) -Label $Label'
    $pinnedReturnHook = @'
    if ($null -ne $PinnedFile -and $env:FREEBUILD_TEST_FAIL_PINNED_COPY_BEFORE_RETURN -eq '1') {
        throw 'Injected pinned-copy failure before handle ownership transfer.'
    }
'@
    Assert-Equal ([regex]::Matches($installText, [regex]::Escape($pinnedReturnNeedle))).Count 1 'TEMP install pinned-return marker must be unique'
    $installText = $installText.Replace($pinnedReturnNeedle, $pinnedReturnHook.TrimEnd() + "`r`n" + $pinnedReturnNeedle)

    $deploymentNeedle = '            $deployedNativeHandle = $copyResult'
    $deploymentHook = @'
        if ($env:FREEBUILD_TEST_CORRUPT_NATIVE_AFTER_DEPLOY -eq $specification.name -and
            $specification.name -ceq 'FreeBuildProbe') {
            if ($null -ne $deployedNativeHandle) {
                $deployedNativeHandle.Dispose()
                $deployedNativeHandle = $null
            }
            $testNativePath = Join-Path $specification.destination 'Scripts\FreeBuildNative.dll'
            $testNativeBytes = [System.IO.File]::ReadAllBytes($testNativePath)
            $testNativeBytes[0] = [byte]($testNativeBytes[0] -bxor 1)
            [System.IO.File]::WriteAllBytes($testNativePath, $testNativeBytes)
        }
'@
    Assert-Equal ([regex]::Matches($installText, [regex]::Escape($deploymentNeedle))).Count 1 'TEMP install hook deployment marker must be unique'
    $installText = $installText.Replace($deploymentNeedle, $deploymentNeedle + "`r`n" + $deploymentHook.TrimEnd())

    $installLoopEndNeedle = '    $installations = @($operations | ForEach-Object {'
    Assert-Equal ([regex]::Matches($installText, [regex]::Escape($installLoopEndNeedle))).Count 1 'TEMP install hook loop-end marker must be unique'
    $installFailureHook = @'
    if ($env:FREEBUILD_TEST_FAIL_INSTALL_AFTER_DEPLOY -eq $specification.name) {
        throw "Injected install post-deploy failure for $($specification.name)."
    }
'@
    $installText = $installText.Replace(
        $installLoopEndNeedle,
        $installFailureHook.TrimEnd() + "`r`n" + $installLoopEndNeedle
    )

    $rollbackNeedle = '            Copy-DirectoryVerified -Source $operation.backupPath -Destination $operation.destination -Label "$($operation.name) rollback restore"'
    $rollbackHook = @'
            if ($env:FREEBUILD_TEST_FAIL_INSTALL_ROLLBACK -eq $operation.name) {
                throw "Injected install rollback failure for $($operation.name)."
            }
'@
    Assert-Equal ([regex]::Matches($installText, [regex]::Escape($rollbackNeedle))).Count 1 'TEMP install hook rollback marker must be unique'
    $installText = $installText.Replace($rollbackNeedle, $rollbackHook.TrimEnd() + "`r`n" + $rollbackNeedle)
    Set-Content -LiteralPath $InstallScriptPath -Value $installText -Encoding utf8NoBOM

    $uninstallText = Get-Content -LiteralPath $UninstallScriptPath -Raw
    $uninstallParentAnchorNeedle = '$transactionRootHandle = $null'
    $uninstallParentAnchorHook = @'
if ($env:FREEBUILD_TEST_TRY_RENAME_UNINSTALL_STABLE_PARENT -eq '1') {
    $testUninstallStableParent = Split-Path -Parent ([string]$expectedDestinationByName['FreeBuildProbe'])
    $testUninstallStableParentSwap = $testUninstallStableParent + '.anchor-test-swapped'
    try {
        Move-Item -LiteralPath $testUninstallStableParent -Destination $testUninstallStableParentSwap
    }
    catch {
        # The no-delete-share handle blocked the rename, which is also safe.
    }
}
'@
    Assert-Equal ([regex]::Matches($uninstallText, [regex]::Escape($uninstallParentAnchorNeedle))).Count 1 'TEMP uninstall parent-anchor marker must be unique'
    $uninstallText = $uninstallText.Replace(
        $uninstallParentAnchorNeedle,
        $uninstallParentAnchorNeedle + "`r`n" + $uninstallParentAnchorHook.TrimEnd()
    )

    $stashNeedle = '        Assert-SnapshotsEqual -Expected $expectedDeployed -Actual $actualStash -Label "$targetName transaction stash"'
    $stashHook = @'
        if ($env:FREEBUILD_TEST_FAIL_STASH_VERIFY -eq $targetName) {
            throw "Injected uninstall stash-verification failure for $targetName."
        }
'@
    Assert-Equal ([regex]::Matches($uninstallText, [regex]::Escape($stashNeedle))).Count 1 'TEMP uninstall hook stash marker must be unique'
    $uninstallText = $uninstallText.Replace($stashNeedle, $stashHook.TrimEnd() + "`r`n" + $stashNeedle)

    $restoreNeedle = '        if ([bool]$installation.existedBefore) {'
    $restoreHook = @'
        if ($env:FREEBUILD_TEST_FAIL_RESTORE -eq $targetName) {
            throw "Injected uninstall restore failure for $targetName."
        }
'@
    Assert-Equal ([regex]::Matches($uninstallText, [regex]::Escape($restoreNeedle))).Count 1 'TEMP uninstall hook restore marker must be unique'
    $uninstallText = $uninstallText.Replace($restoreNeedle, $restoreHook.TrimEnd() + "`r`n" + $restoreNeedle)
    Set-Content -LiteralPath $UninstallScriptPath -Value $uninstallText -Encoding utf8NoBOM
}

$productionRepositoryRoot = Split-Path -Parent $PSScriptRoot
$repositoryRoot = $productionRepositoryRoot
$installScript = Join-Path $PSScriptRoot 'install.ps1'
$uninstallScript = Join-Path $PSScriptRoot 'uninstall.ps1'
foreach ($requiredScript in @($installScript, $uninstallScript)) {
    if (-not (Test-Path -LiteralPath $requiredScript -PathType Leaf)) {
        throw "Required production script is missing (expected RED before implementation): $requiredScript"
    }
}
foreach ($productionScript in @($installScript, $uninstallScript)) {
    $productionScriptText = Get-Content -LiteralPath $productionScript -Raw
    Assert-True ($productionScriptText -notmatch 'FREEBUILD_TEST_') "production script must not contain test fault-injection switches: $productionScript"
}

$testId = "palworld-freebuild-$([guid]::NewGuid().ToString('N'))"
$temporaryRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd(
    [System.IO.Path]::DirectorySeparatorChar,
    [System.IO.Path]::AltDirectorySeparatorChar
)
$fixtureRoot = Join-Path $temporaryRoot $testId

try {
    $packageRoot = Join-Path $fixtureRoot 'package'
    [void](New-Item -ItemType Directory -Path (Join-Path $packageRoot 'scripts') -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $packageRoot 'tests') -Force)
    Copy-Item -LiteralPath (Join-Path $productionRepositoryRoot 'src') -Destination (Join-Path $packageRoot 'src') -Recurse
    Copy-Item -LiteralPath (Join-Path $productionRepositoryRoot 'scripts\install.ps1') -Destination (Join-Path $packageRoot 'scripts\install.ps1')
    Copy-Item -LiteralPath (Join-Path $productionRepositoryRoot 'scripts\uninstall.ps1') -Destination (Join-Path $packageRoot 'scripts\uninstall.ps1')
    Copy-Item -LiteralPath (Join-Path $productionRepositoryRoot 'tests\expected-settings.json') -Destination (Join-Path $packageRoot 'tests\expected-settings.json')
    $repositoryRoot = $packageRoot
    $installScript = Join-Path $packageRoot 'scripts\install.ps1'
    $uninstallScript = Join-Path $packageRoot 'scripts\uninstall.ps1'
    Add-TestFaultHooks -InstallScriptPath $installScript -UninstallScriptPath $uninstallScript

    # Missing prerequisites must fail before any prototype state is written.
    $incompleteGameRoot = Join-Path $fixtureRoot 'incomplete\Palworld'
    [void](New-Item -ItemType Directory -Path $incompleteGameRoot -Force)
    $incompleteResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @(
        '-GameRoot', $incompleteGameRoot
    )
    Assert-True ($incompleteResult.ExitCode -ne 0) 'install must reject an incomplete game tree'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $incompleteGameRoot 'Mods\.freebuild-prototype'))) 'failed preflight must not write install state'

    # Complete Steam-shaped fixture with exact versions and deployed package roots.
    $steamAppsRoot = Join-Path $fixtureRoot 'Steam\steamapps'
    $gameRoot = Join-Path $steamAppsRoot 'common\Palworld'
    $modsRoot = Join-Path $gameRoot 'Mods'
    $ue4ssRoot = Join-Path $modsRoot 'NativeMods\UE4SS'
    $palSchemaRoot = Join-Path $ue4ssRoot 'Mods\PalSchema'
    [void](New-Item -ItemType Directory -Path (Join-Path $gameRoot 'Pal\Binaries\Win64') -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $palSchemaRoot 'mods') -Force)
    Set-Content -LiteralPath (Join-Path $gameRoot 'Pal\Binaries\Win64\Palworld-Win64-Shipping.exe') -Value 'fixture-exe' -Encoding utf8NoBOM
    Set-Content -LiteralPath (Join-Path $steamAppsRoot 'appmanifest_1623730.acf') -Value @'
"AppState"
{
    "appid" "1623730"
    "buildid" "24181527"
}
'@ -Encoding utf8NoBOM

    $palSchemaInfo = [ordered]@{ PackageName = 'PalSchema'; Version = '0.6.0' }
    $ue4ssInfo = [ordered]@{ PackageName = 'UE4SSExperimentalPW'; Version = 'experimental-palworld-5' }
    Write-JsonFile -Path (Join-Path $modsRoot 'ManagedMods\PalSchema\Info.json') -Value $palSchemaInfo
    Write-JsonFile -Path (Join-Path $modsRoot 'ManagedMods\UE4SSExperimentalPW\Info.json') -Value $ue4ssInfo
    Write-JsonFile -Path (Join-Path $ue4ssRoot 'Info.json') -Value $ue4ssInfo
    Write-JsonFile -Path (Join-Path $palSchemaRoot 'Info.json') -Value $palSchemaInfo

    # Sentinels cover every global file the prototype promises not to edit.
    $sentinels = @(
        (Join-Path $modsRoot 'PalModSettings.ini'),
        (Join-Path $ue4ssRoot 'Mods\mods.txt'),
        (Join-Path $ue4ssRoot 'Mods\mods.json')
    )
    foreach ($sentinel in $sentinels) {
        $parent = Split-Path -Parent $sentinel
        [void](New-Item -ItemType Directory -Path $parent -Force)
        Set-Content -LiteralPath $sentinel -Value "sentinel:$([System.IO.Path]::GetFileName($sentinel))" -Encoding utf8NoBOM
    }
    $sentinelHashes = @{}
    foreach ($sentinel in $sentinels) {
        $sentinelHashes[$sentinel] = Get-Sha256 -Path $sentinel
    }

    $palDestination = Join-Path $palSchemaRoot 'mods\FreeBuildClient'
    $probeDestination = Join-Path $ue4ssRoot 'Mods\FreeBuildProbe'

    # The nativeRuntime contract must be a JSON object, not a shape-compatible array.
    $contractPath = Join-Path $repositoryRoot 'tests\expected-settings.json'
    $originalContractText = Get-Content -LiteralPath $contractPath -Raw
    $arrayContract = $originalContractText | ConvertFrom-Json
    $arrayContract.nativeRuntime = @($arrayContract.nativeRuntime)
    $gameBeforeContractShapeTest = Get-TestTreeFingerprint -Root $gameRoot
    try {
        Write-JsonFile -Path $contractPath -Value $arrayContract
        $arrayContractResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        Set-Content -LiteralPath $contractPath -Value $originalContractText -Encoding utf8NoBOM
    }
    Assert-True ($arrayContractResult.ExitCode -ne 0) 'install must reject nativeRuntime when it is a JSON array'
    Assert-True ($arrayContractResult.Output -match 'nativeRuntime.*object|object.*nativeRuntime') "nativeRuntime object rejection must be explicit. Output: $($arrayContractResult.Output)"
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $gameBeforeContractShapeTest 'malformed nativeRuntime contract changed the game tree'

    # Idempotence is clean only when both state and transaction roots are absent.
    $stateRoot = Join-Path $modsRoot '.freebuild-prototype'
    [void](New-Item -ItemType Directory -Path $stateRoot)
    Set-Content -LiteralPath (Join-Path $stateRoot 'orphan.tmp') -Value 'orphan-state' -Encoding utf8NoBOM
    $orphanStateResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($orphanStateResult.ExitCode -ne 0) 'uninstall must reject state residue when no manifest exists'
    Assert-True ($orphanStateResult.Output -match 'residue|state') "state residue rejection must be explicit. Output: $($orphanStateResult.Output)"
    Remove-Item -LiteralPath $stateRoot -Recurse -Force

    $transactionResidue = Join-Path $modsRoot '.freebuild-uninstall\orphan-transaction'
    [void](New-Item -ItemType Directory -Path $transactionResidue -Force)
    Set-Content -LiteralPath (Join-Path $transactionResidue 'orphan.tmp') -Value 'orphan-transaction' -Encoding utf8NoBOM
    $orphanTransactionResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($orphanTransactionResult.ExitCode -ne 0) 'uninstall must reject transaction residue when no manifest exists'
    Assert-True ($orphanTransactionResult.Output -match 'residue|transaction') "transaction residue rejection must be explicit. Output: $($orphanTransactionResult.Output)"
    $treeBeforeOrphanTransactionInstall = Get-TestTreeFingerprint -Root $gameRoot
    $orphanTransactionInstallResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($orphanTransactionInstallResult.ExitCode -ne 0) 'install must reject uninstall transaction residue'
    Assert-True ($orphanTransactionInstallResult.Output -match 'residue|transaction') "install transaction-residue rejection must be explicit. Output: $($orphanTransactionInstallResult.Output)"
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $treeBeforeOrphanTransactionInstall 'install transaction-residue rejection changed the fixture'
    Remove-Item -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall') -Recurse -Force

    # A non-directory collision must be refused without deleting the existing file.
    Set-Content -LiteralPath $palDestination -Value 'pre-existing-path-collision' -Encoding utf8NoBOM
    $collisionHash = Get-Sha256 -Path $palDestination
    $pathCollisionResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($pathCollisionResult.ExitCode -ne 0) 'install must reject a file at a directory destination'
    Assert-True (Test-Path -LiteralPath $palDestination -PathType Leaf) 'path-collision rejection must not delete the existing file'
    Assert-Equal (Get-Sha256 -Path $palDestination) $collisionHash 'path-collision rejection changed the existing file'
    Remove-Item -LiteralPath $palDestination -Force

    # A junction below Mods must never redirect recursive operations outside Mods.
    $junctionTarget = Join-Path $fixtureRoot 'junction-target-outside-mods'
    [void](New-Item -ItemType Directory -Path $junctionTarget -Force)
    $junctionSentinel = Join-Path $junctionTarget 'outside-sentinel.txt'
    Set-Content -LiteralPath $junctionSentinel -Value 'outside-must-not-change' -Encoding utf8NoBOM
    $junctionSentinelHash = Get-Sha256 -Path $junctionSentinel
    [void](New-Item -ItemType Junction -Path $palDestination -Target $junctionTarget)
    $junctionResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($junctionResult.ExitCode -ne 0) 'install must reject a junction in a recursive destination path'
    Assert-True ($junctionResult.Output -match 'reparse|junction|symbolic') "junction rejection must be clear. Output: $($junctionResult.Output)"
    Assert-Equal (Get-Sha256 -Path $junctionSentinel) $junctionSentinelHash 'junction rejection changed data outside Mods'
    if (Test-Path -LiteralPath $palDestination) {
        Remove-Item -LiteralPath $palDestination -Force
    }

    [void](New-Item -ItemType Directory -Path $palDestination -Force)
    [void](New-Item -ItemType Directory -Path $probeDestination -Force)

    # Nested reparse points are just as dangerous as a junction at the root.
    $nestedJunctionTarget = Join-Path $fixtureRoot 'nested-junction-target-outside-mods'
    [void](New-Item -ItemType Directory -Path $nestedJunctionTarget -Force)
    $nestedJunctionSentinel = Join-Path $nestedJunctionTarget 'nested-outside-sentinel.txt'
    Set-Content -LiteralPath $nestedJunctionSentinel -Value 'nested-outside-must-not-change' -Encoding utf8NoBOM
    $nestedJunctionSentinelHash = Get-Sha256 -Path $nestedJunctionSentinel
    $nestedJunction = Join-Path $palDestination 'nested-junction'
    [void](New-Item -ItemType Junction -Path $nestedJunction -Target $nestedJunctionTarget)
    $nestedJunctionResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($nestedJunctionResult.ExitCode -ne 0) 'install must reject a nested junction inside a recursive destination tree'
    Assert-True ($nestedJunctionResult.Output -match 'reparse|junction|symbolic') "nested-junction rejection must be clear. Output: $($nestedJunctionResult.Output)"
    Assert-Equal (Get-Sha256 -Path $nestedJunctionSentinel) $nestedJunctionSentinelHash 'nested-junction rejection changed data outside Mods'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-prototype\install-manifest.json'))) 'nested-junction rejection must not write state'
    Remove-Item -LiteralPath $nestedJunction -Force

    $priorPalPath = Join-Path $palDestination 'prior-pal.txt'
    $priorProbePath = Join-Path $probeDestination 'prior-probe.txt'
    $priorHiddenPath = Join-Path $probeDestination 'prior-hidden.txt'
    $priorNativePath = Join-Path $probeDestination 'Scripts\FreeBuildNative.dll'
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $priorNativePath) -Force)
    Set-Content -LiteralPath $priorPalPath -Value 'prior-pal-content' -Encoding utf8NoBOM
    Set-Content -LiteralPath $priorProbePath -Value 'prior-probe-content' -Encoding utf8NoBOM
    Set-Content -LiteralPath $priorHiddenPath -Value 'prior-hidden-content' -Encoding utf8NoBOM
    [System.IO.File]::SetAttributes($priorHiddenPath, [System.IO.FileAttributes]::Hidden)
    [System.IO.File]::WriteAllBytes(
        $priorNativePath,
        [Text.UTF8Encoding]::new($false).GetBytes('pre-existing-native-sentinel')
    )
    $priorPalHash = Get-Sha256 -Path $priorPalPath
    $priorProbeHash = Get-Sha256 -Path $priorProbePath
    $priorHiddenBytes = [System.IO.File]::ReadAllBytes($priorHiddenPath)
    $priorHiddenHash = Get-Sha256 -Path $priorHiddenPath
    $priorNativeBytes = [System.IO.File]::ReadAllBytes($priorNativePath)
    $priorNativeHash = Get-Sha256 -Path $priorNativePath

    $sourceNativeDll = Join-Path $repositoryRoot 'src\Probe\FreeBuildProbe\Scripts\FreeBuildNative.dll'
    $sourceNativeBytes = [System.IO.File]::ReadAllBytes($sourceNativeDll)
    foreach ($nativeSourceCase in @(
        @{ Name = 'missing'; Diagnostic = 'native.*missing'; Mutate = {
            [System.IO.File]::Delete($sourceNativeDll)
        } },
        @{ Name = 'size mismatch'; Diagnostic = 'native.*size'; Mutate = {
            $oversized = [byte[]]::new($sourceNativeBytes.Length + 1)
            [Array]::Copy($sourceNativeBytes, $oversized, $sourceNativeBytes.Length)
            $oversized[$oversized.Length - 1] = 0xA5
            [System.IO.File]::WriteAllBytes($sourceNativeDll, $oversized)
        } },
        @{ Name = 'same-size SHA mismatch'; Diagnostic = 'native.*SHA-256'; Mutate = {
            $mutated = [byte[]]$sourceNativeBytes.Clone()
            $mutated[0] = [byte]($mutated[0] -bxor 1)
            [System.IO.File]::WriteAllBytes($sourceNativeDll, $mutated)
        } }
    )) {
        $gameTreeBeforeNativePreflight = Get-TestTreeFingerprint -Root $gameRoot
        try {
            & $nativeSourceCase.Mutate
            $nativePreflightResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
        }
        finally {
            [System.IO.File]::WriteAllBytes($sourceNativeDll, $sourceNativeBytes)
        }
        Assert-True ($nativePreflightResult.ExitCode -ne 0) "install must reject $($nativeSourceCase.Name) source native runtime"
        Assert-True ($nativePreflightResult.Output -match $nativeSourceCase.Diagnostic) "$($nativeSourceCase.Name) native rejection must be explicit. Output: $($nativePreflightResult.Output)"
        Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $gameTreeBeforeNativePreflight "$($nativeSourceCase.Name) native preflight changed the game tree"
        foreach ($forbiddenStateLeaf in @('.freebuild-prototype', '.freebuild-backups', '.freebuild-uninstall')) {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot $forbiddenStateLeaf))) "$($nativeSourceCase.Name) native preflight created $forbiddenStateLeaf"
        }
    }

    # A different PalSchema mod targeting the same fields must block installation.
    $conflictPath = Join-Path $palSchemaRoot 'mods\ConflictingMod\blueprints\conflict.json'
    Write-JsonFile -Path $conflictPath -Value ([ordered]@{
        BP_PalGameSetting_C = [ordered]@{ BuildingMaxZ = 123.0 }
    })
    $conflictResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($conflictResult.ExitCode -ne 0) 'install must reject conflicting PalSchema fields'
    Assert-True ($conflictResult.Output -match 'conflict') "conflict rejection must be clear. Output: $($conflictResult.Output)"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-prototype\install-manifest.json'))) 'conflict rejection must not write state'
    Remove-Item -LiteralPath (Join-Path $palSchemaRoot 'mods\ConflictingMod') -Recurse -Force

    $nativeAnchorTreeBefore = Get-TestTreeFingerprint -Root $gameRoot
    $previousNativeAnchorFault = $env:FREEBUILD_TEST_TRY_REPLACE_NATIVE_SOURCE
    try {
        $env:FREEBUILD_TEST_TRY_REPLACE_NATIVE_SOURCE = '1'
        $nativeAnchorInstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_TRY_REPLACE_NATIVE_SOURCE = $previousNativeAnchorFault
    }
    Assert-Equal $nativeAnchorInstall.ExitCode 0 "native source must be held by a no-delete-share handle: $($nativeAnchorInstall.Output)"
    $nativeAnchorUninstall = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $nativeAnchorUninstall.ExitCode 0 "native source anchor setup uninstall failed: $($nativeAnchorUninstall.Output)"
    if (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-backups')) {
        Remove-Item -LiteralPath (Join-Path $modsRoot '.freebuild-backups') -Recurse -Force
    }
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $nativeAnchorTreeBefore 'native source anchor probe did not restore the fixture'

    $parentAnchorTreeBefore = Get-TestTreeFingerprint -Root $gameRoot
    $stableParent = Split-Path -Parent $probeDestination
    $stableParentSwap = $stableParent + '.anchor-test-swapped'
    $previousParentAnchorFault = $env:FREEBUILD_TEST_TRY_RENAME_STABLE_PARENT
    try {
        $env:FREEBUILD_TEST_TRY_RENAME_STABLE_PARENT = '1'
        $parentAnchorInstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_TRY_RENAME_STABLE_PARENT = $previousParentAnchorFault
    }
    if (Test-Path -LiteralPath $stableParentSwap -PathType Container) {
        Assert-True (-not (Test-Path -LiteralPath $stableParent)) 'stable parent swap must not leave an attacker-controlled replacement at the original path'
        Move-Item -LiteralPath $stableParentSwap -Destination $stableParent
        Assert-True ($parentAnchorInstall.ExitCode -ne 0) 'a renamed stable parent must make install fail closed before game writes'
        Assert-True ($parentAnchorInstall.Output -match 'stable directory anchor.*final handle path mismatch') "stable parent replacement rejection must be explicit. Output: $($parentAnchorInstall.Output)"
    }
    else {
        Assert-Equal $parentAnchorInstall.ExitCode 0 "stable parent rename was blocked but install failed: $($parentAnchorInstall.Output)"
        $parentAnchorUninstall = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
        Assert-Equal $parentAnchorUninstall.ExitCode 0 "stable parent anchor setup uninstall failed: $($parentAnchorUninstall.Output)"
        if (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-backups')) {
            Remove-Item -LiteralPath (Join-Path $modsRoot '.freebuild-backups') -Recurse -Force
        }
    }
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $parentAnchorTreeBefore 'stable parent anchor probe changed the fixture'

    $pinnedLeakTreeBefore = Get-TestTreeFingerprint -Root $gameRoot
    $previousPinnedReturnFault = $env:FREEBUILD_TEST_FAIL_PINNED_COPY_BEFORE_RETURN
    try {
        $env:FREEBUILD_TEST_FAIL_PINNED_COPY_BEFORE_RETURN = '1'
        $pinnedReturnFailure = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_FAIL_PINNED_COPY_BEFORE_RETURN = $previousPinnedReturnFault
    }
    Assert-True ($pinnedReturnFailure.ExitCode -ne 0) 'injected pinned-copy pre-return failure must make install fail'
    Assert-True ($pinnedReturnFailure.Output -match 'pinned-copy') "pinned-copy pre-return failure must remain visible. Output: $($pinnedReturnFailure.Output)"
    Assert-True ($pinnedReturnFailure.Output -notmatch 'rollback was incomplete') "pinned-copy pre-return failure leaked a handle into rollback. Output: $($pinnedReturnFailure.Output)"
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $pinnedLeakTreeBefore 'pinned-copy pre-return failure did not restore the exact fixture'

    $gameTreeBeforeNativeDeploymentCorruption = Get-TestTreeFingerprint -Root $gameRoot
    $previousNativeCorruptionFault = $env:FREEBUILD_TEST_CORRUPT_NATIVE_AFTER_DEPLOY
    try {
        $env:FREEBUILD_TEST_CORRUPT_NATIVE_AFTER_DEPLOY = 'FreeBuildProbe'
        $corruptedNativeInstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_CORRUPT_NATIVE_AFTER_DEPLOY = $previousNativeCorruptionFault
    }
    Assert-True ($corruptedNativeInstall.ExitCode -ne 0) 'post-copy native corruption must make install fail'
    Assert-True ($corruptedNativeInstall.Output -match 'native.*SHA-256') "post-copy native corruption must be caught by the native contract. Output: $($corruptedNativeInstall.Output)"
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $gameTreeBeforeNativeDeploymentCorruption 'post-copy native corruption did not roll back the exact game tree'
    foreach ($forbiddenStateLeaf in @('.freebuild-prototype', '.freebuild-backups', '.freebuild-uninstall')) {
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot $forbiddenStateLeaf))) "post-copy native corruption left $forbiddenStateLeaf"
    }

    # A rollback failure for one root must not prevent best-effort restoration of the other root.
    $gameTreeBeforeIncompleteRollback = Get-TestTreeFingerprint -Root $gameRoot
    $previousInstallFault = $env:FREEBUILD_TEST_FAIL_INSTALL_AFTER_DEPLOY
    $previousRollbackFault = $env:FREEBUILD_TEST_FAIL_INSTALL_ROLLBACK
    try {
        $env:FREEBUILD_TEST_FAIL_INSTALL_AFTER_DEPLOY = 'FreeBuildProbe'
        $env:FREEBUILD_TEST_FAIL_INSTALL_ROLLBACK = 'FreeBuildProbe'
        $incompleteRollbackInstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_FAIL_INSTALL_AFTER_DEPLOY = $previousInstallFault
        $env:FREEBUILD_TEST_FAIL_INSTALL_ROLLBACK = $previousRollbackFault
    }
    Assert-True ($incompleteRollbackInstall.ExitCode -ne 0) 'a rollback restore fault must make install fail'
    Assert-True ($incompleteRollbackInstall.Output -match 'post-deploy') "rollback failure must retain the original install error. Output: $($incompleteRollbackInstall.Output)"
    Assert-True ($incompleteRollbackInstall.Output -match 'rollback.*incomplete|incomplete.*rollback') "rollback failure must be reported as incomplete. Output: $($incompleteRollbackInstall.Output)"
    Assert-True (Test-Path -LiteralPath $priorPalPath -PathType Leaf) 'Client must still be restored when Probe rollback fails'
    Assert-Equal (Get-Sha256 -Path $priorPalPath) $priorPalHash 'best-effort rollback did not restore the Client root'
    $recoveryBackupBase = Join-Path $modsRoot '.freebuild-backups'
    $recoveryBackupRoots = @(Get-ChildItem -LiteralPath $recoveryBackupBase -Directory -Force)
    Assert-Equal $recoveryBackupRoots.Count 1 'incomplete rollback must retain exactly one recovery backup root'
    foreach ($recoveryTarget in @(
        @{ Name = 'FreeBuildClient'; Destination = $palDestination },
        @{ Name = 'FreeBuildProbe'; Destination = $probeDestination }
    )) {
        if (Test-Path -LiteralPath $recoveryTarget.Destination) {
            Remove-Item -LiteralPath $recoveryTarget.Destination -Recurse -Force
        }
        Copy-Item -LiteralPath (Join-Path $recoveryBackupRoots[0].FullName $recoveryTarget.Name) -Destination $recoveryTarget.Destination -Recurse
    }
    Remove-Item -LiteralPath $recoveryBackupBase -Recurse -Force
    if (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-prototype')) {
        Remove-Item -LiteralPath (Join-Path $modsRoot '.freebuild-prototype') -Recurse -Force
    }
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $gameTreeBeforeIncompleteRollback 'test recovery after incomplete rollback did not restore the fixture'

    $gameTreeBeforeInstallRollback = Get-TestTreeFingerprint -Root $gameRoot
    $previousInstallFault = $env:FREEBUILD_TEST_FAIL_INSTALL_AFTER_DEPLOY
    try {
        $env:FREEBUILD_TEST_FAIL_INSTALL_AFTER_DEPLOY = 'FreeBuildProbe'
        $faultedInstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_FAIL_INSTALL_AFTER_DEPLOY = $previousInstallFault
    }
    Assert-True ($faultedInstall.ExitCode -ne 0) 'injected post-deploy install failure must make install fail'
    Assert-True ($faultedInstall.Output -match 'injected') "install rollback fault must be explicit. Output: $($faultedInstall.Output)"
    Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $gameTreeBeforeInstallRollback 'post-deploy install failure did not restore the exact game tree'
    foreach ($forbiddenStateLeaf in @('.freebuild-prototype', '.freebuild-backups', '.freebuild-uninstall')) {
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot $forbiddenStateLeaf))) "post-deploy install failure left $forbiddenStateLeaf"
    }
    Assert-Equal (Get-Sha256 -Path $priorNativePath) $priorNativeHash 'install rollback did not restore the prior native DLL sentinel'

    $installResult = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $installResult.ExitCode 0 "complete fixture install failed: $($installResult.Output)"

    $manifestPath = Join-Path $modsRoot '.freebuild-prototype\install-manifest.json'
    Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'install manifest must exist'
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    Assert-True (($manifest.schemaVersion -is [Int64]) -or ($manifest.schemaVersion -is [Int32])) 'manifest schemaVersion must be a JSON integer'
    Assert-Equal ([Int64]$manifest.schemaVersion) 2 'new installs must use manifest schema 2'
    Assert-True ($manifest.contractId -is [string]) 'schema-2 contractId must be a JSON string'
    Assert-Equal ([string]$manifest.contractId) 'freebuild-native-runtime/24181527/v1' 'schema-2 contractId must be fixed'
    Assert-Equal @($manifest.installations).Count 2 'manifest must describe both installed directories'
    Assert-Equal ((@($manifest.installations.name | Sort-Object) -join ',')) 'FreeBuildClient,FreeBuildProbe' 'manifest target set must be exact'
    foreach ($installation in @($manifest.installations)) {
        Assert-True ([bool]$installation.existedBefore) 'fixture destinations must be recorded as pre-existing'
        Assert-True (Test-Path -LiteralPath ([string]$installation.backupPath) -PathType Container) 'recorded backup directory must exist'
    }

    $sourcePatch = Join-Path $repositoryRoot 'src\PalSchema\FreeBuildClient\blueprints\pal_game_setting.jsonc'
    $sourceLua = Join-Path $repositoryRoot 'src\Probe\FreeBuildProbe\Scripts\main.lua'
    $nativeContract = (Get-Content -LiteralPath (Join-Path $repositoryRoot 'tests\expected-settings.json') -Raw | ConvertFrom-Json).nativeRuntime
    $deployedPatch = Join-Path $palDestination 'blueprints\pal_game_setting.jsonc'
    $deployedLua = Join-Path $probeDestination 'Scripts\main.lua'
    $deployedNative = Join-Path $probeDestination 'Scripts\FreeBuildNative.dll'
    $probeInstallation = @($manifest.installations | Where-Object { [string]$_.name -ceq 'FreeBuildProbe' })
    Assert-Equal $probeInstallation.Count 1 'manifest must contain exactly one FreeBuildProbe installation'
    $nativeFileRecords = @($probeInstallation[0].files | Where-Object {
        ([string]$_.relativePath).Replace('\', '/') -ceq 'Scripts/FreeBuildNative.dll'
    })
    Assert-Equal $nativeFileRecords.Count 1 'manifest must contain exactly one native runtime file record'
    Assert-Equal ([string]$nativeFileRecords[0].sourceSha256) ([string]$nativeContract.sha256) 'manifest native source hash must match contract'
    Assert-Equal ([string]$nativeFileRecords[0].deployedSha256) ([string]$nativeContract.sha256) 'manifest native deployed hash must match contract'
    Assert-Equal (Get-Sha256 -Path $deployedNative) ([string]$nativeContract.sha256) 'deployed native hash must match contract'
    Assert-Equal (Get-Item -LiteralPath $deployedNative).Length ([Int64]$nativeContract.size) 'deployed native size must match contract'
    $probeBackupNative = Join-Path ([string]$probeInstallation[0].backupPath) 'Scripts\FreeBuildNative.dll'
    Assert-Equal (Get-Sha256 -Path $probeBackupNative) $priorNativeHash 'probe backup must preserve the prior native DLL sentinel'
    $priorNativeRecords = @($probeInstallation[0].priorFiles | Where-Object {
        ([string]$_.relativePath).Replace('\', '/') -ceq 'Scripts/FreeBuildNative.dll'
    })
    Assert-Equal $priorNativeRecords.Count 1 'manifest priorFiles must contain the prior native DLL sentinel'
    Assert-Equal ([string]$priorNativeRecords[0].sha256) $priorNativeHash 'manifest prior native hash must match the sentinel'
    $priorHiddenRecords = @($probeInstallation[0].priorFiles | Where-Object {
        ([string]$_.relativePath).Replace('\', '/') -ceq 'prior-hidden.txt'
    })
    Assert-Equal $priorHiddenRecords.Count 1 'manifest priorFiles must include a hidden pre-existing file'
    Assert-Equal ([string]$priorHiddenRecords[0].sha256) $priorHiddenHash 'manifest hidden prior hash must match the sentinel'
    $probeBackupHidden = Join-Path ([string]$probeInstallation[0].backupPath) 'prior-hidden.txt'
    Assert-Equal (Get-Sha256 -Path $probeBackupHidden) $priorHiddenHash 'backup must preserve the hidden prior file'
    Assert-Equal (Get-Sha256 -Path $deployedPatch) (Get-Sha256 -Path $sourcePatch) 'deployed PalSchema patch hash must match source'
    Assert-Equal (Get-Sha256 -Path $deployedLua) (Get-Sha256 -Path $sourceLua) 'deployed Lua probe hash must match source'
    Assert-True (-not (Test-Path -LiteralPath $priorPalPath)) 'install must replace, not merge, the PalSchema destination'
    Assert-True (-not (Test-Path -LiteralPath $priorProbePath)) 'install must replace, not merge, the probe destination'
    foreach ($sentinel in $sentinels) {
        Assert-Equal (Get-Sha256 -Path $sentinel) $sentinelHashes[$sentinel] "install changed sentinel $sentinel"
    }

    $deployedNativeBytes = [System.IO.File]::ReadAllBytes($deployedNative)
    $tamperedDeployedBytes = [byte[]]$deployedNativeBytes.Clone()
    $tamperedDeployedBytes[0] = [byte]($tamperedDeployedBytes[0] -bxor 1)
    try {
        [System.IO.File]::WriteAllBytes($deployedNative, $tamperedDeployedBytes)
        $tamperedDeployedResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        [System.IO.File]::WriteAllBytes($deployedNative, $deployedNativeBytes)
    }
    Assert-True ($tamperedDeployedResult.ExitCode -ne 0) 'uninstall must reject a same-size tampered deployed native DLL'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'deployed native tamper rejection must occur before transaction writes'
    Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'deployed native tamper rejection must preserve the manifest'

    $probeBackupNativeBytes = [System.IO.File]::ReadAllBytes($probeBackupNative)
    $tamperedBackupBytes = [byte[]]$probeBackupNativeBytes.Clone()
    $tamperedBackupBytes[0] = [byte]($tamperedBackupBytes[0] -bxor 1)
    try {
        [System.IO.File]::WriteAllBytes($probeBackupNative, $tamperedBackupBytes)
        $tamperedBackupResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        [System.IO.File]::WriteAllBytes($probeBackupNative, $probeBackupNativeBytes)
    }
    Assert-True ($tamperedBackupResult.ExitCode -ne 0) 'uninstall must reject a same-size tampered backup native DLL sentinel'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'backup native tamper rejection must occur before transaction writes'
    Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'backup native tamper rejection must preserve the manifest'

    try {
        $tamperedHiddenBytes = [Text.UTF8Encoding]::new($false).GetBytes('tampered-hidden-backup')
        $hiddenTamperStream = [System.IO.FileStream]::new(
            $probeBackupHidden,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
        try {
            $hiddenTamperStream.SetLength(0)
            $hiddenTamperStream.Write($tamperedHiddenBytes, 0, $tamperedHiddenBytes.Length)
            $hiddenTamperStream.Flush($true)
        }
        finally {
            $hiddenTamperStream.Dispose()
        }
        $tamperedHiddenBackupResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $hiddenRestoreStream = [System.IO.FileStream]::new(
            $probeBackupHidden,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
        try {
            $hiddenRestoreStream.SetLength(0)
            $hiddenRestoreStream.Write($priorHiddenBytes, 0, $priorHiddenBytes.Length)
            $hiddenRestoreStream.Flush($true)
        }
        finally {
            $hiddenRestoreStream.Dispose()
        }
        [System.IO.File]::SetAttributes($probeBackupHidden, [System.IO.FileAttributes]::Hidden)
    }
    Assert-True ($tamperedHiddenBackupResult.ExitCode -ne 0) 'uninstall must reject a tampered hidden backup file'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'hidden backup tamper rejection must occur before transaction writes'

    $hiddenExtraPath = Join-Path $probeDestination 'hidden-untracked.bin'
    try {
        [System.IO.File]::WriteAllBytes($hiddenExtraPath, [byte[]](0x13, 0x37))
        [System.IO.File]::SetAttributes($hiddenExtraPath, [System.IO.FileAttributes]::Hidden)
        $hiddenExtraResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        Remove-Item -LiteralPath $hiddenExtraPath -Force -ErrorAction SilentlyContinue
    }
    Assert-True ($hiddenExtraResult.ExitCode -ne 0) 'uninstall must reject an untracked hidden deployed file'
    Assert-True ($hiddenExtraResult.Output -match 'hash|tree|snapshot') "hidden deployed-file rejection must be explicit. Output: $($hiddenExtraResult.Output)"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'hidden deployed-file rejection must occur before transaction writes'

    # A tampered manifest that repeats one allowed target must be rejected pre-mutation.
    $originalManifestText = Get-Content -LiteralPath $manifestPath -Raw

    $typeTamperSteamApps = Join-Path $fixtureRoot 'type-tamper\Steam\steamapps'
    $typeTamperGameRoot = Join-Path $typeTamperSteamApps 'common\Palworld'
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $typeTamperGameRoot) -Force)
    Copy-Item -LiteralPath $gameRoot -Destination $typeTamperGameRoot -Recurse
    Copy-Item -LiteralPath (Join-Path $steamAppsRoot 'appmanifest_1623730.acf') -Destination (Join-Path $typeTamperSteamApps 'appmanifest_1623730.acf')
    $typeTamperManifestPath = Join-Path $typeTamperGameRoot 'Mods\.freebuild-prototype\install-manifest.json'
    $typeTamperManifest = Get-Content -LiteralPath $typeTamperManifestPath -Raw | ConvertFrom-Json
    $typeTamperManifest.gameRoot = $typeTamperGameRoot
    foreach ($typeTamperInstallation in @($typeTamperManifest.installations)) {
        $typeTamperInstallation.destinationPath = ([string]$typeTamperInstallation.destinationPath).Replace($gameRoot, $typeTamperGameRoot)
        if ($null -ne $typeTamperInstallation.backupPath) {
            $typeTamperInstallation.backupPath = ([string]$typeTamperInstallation.backupPath).Replace($gameRoot, $typeTamperGameRoot)
        }
    }
    $typeTamperClient = @($typeTamperManifest.installations | Where-Object { [string]$_.name -ceq 'FreeBuildClient' })[0]
    $typeTamperClient.existedBefore = [Int64]0
    $typeTamperClient.backupPath = $null
    $typeTamperManifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $typeTamperManifestPath -Encoding utf8NoBOM
    $typeTamperResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $typeTamperGameRoot)
    Assert-True ($typeTamperResult.ExitCode -ne 0) 'uninstall must reject a non-boolean existedBefore value'
    Assert-True ($typeTamperResult.Output -match 'boolean|JSON Boolean') "existedBefore type rejection must be explicit. Output: $($typeTamperResult.Output)"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $typeTamperGameRoot 'Mods\.freebuild-uninstall'))) 'manifest type rejection must occur before transaction writes'
    Assert-True (Test-Path -LiteralPath $typeTamperManifestPath -PathType Leaf) 'manifest type rejection must preserve the manifest'
    Remove-Item -LiteralPath (Join-Path $fixtureRoot 'type-tamper') -Recurse -Force

    $nameTraversalManifest = $originalManifestText | ConvertFrom-Json
    $nameTraversalManifest.installations[0].name = '..\..\tampered-stash'
    $nameTraversalManifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $manifestPath -Encoding utf8NoBOM
    $nameTraversalResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($nameTraversalResult.ExitCode -ne 0) 'uninstall must reject a manifest name containing path traversal'
    Assert-True (Test-Path -LiteralPath $deployedPatch -PathType Leaf) 'name-traversal rejection must not remove the PalSchema deployment'
    Assert-True (Test-Path -LiteralPath $deployedLua -PathType Leaf) 'name-traversal rejection must not remove the probe deployment'
    Set-Content -LiteralPath $manifestPath -Value $originalManifestText -Encoding utf8NoBOM

    $duplicateManifest = $originalManifestText | ConvertFrom-Json
    $duplicateManifest.installations = @($duplicateManifest.installations[0], $duplicateManifest.installations[0])
    $duplicateManifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $manifestPath -Encoding utf8NoBOM
    $duplicateTargetResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($duplicateTargetResult.ExitCode -ne 0) 'uninstall must reject a manifest with duplicate allowed destinations'
    Assert-True (Test-Path -LiteralPath $deployedPatch -PathType Leaf) 'tampered-manifest rejection must not remove the PalSchema deployment'
    Assert-True (Test-Path -LiteralPath $deployedLua -PathType Leaf) 'tampered-manifest rejection must not remove the probe deployment'
    Set-Content -LiteralPath $manifestPath -Value $originalManifestText -Encoding utf8NoBOM

    $cooperativeTamperManifest = $originalManifestText | ConvertFrom-Json
    $cooperativeProbe = @($cooperativeTamperManifest.installations | Where-Object { [string]$_.name -ceq 'FreeBuildProbe' })[0]
    $cooperativeNativeRecord = @($cooperativeProbe.files | Where-Object {
        ([string]$_.relativePath).Replace('\', '/') -ceq 'Scripts/FreeBuildNative.dll'
    })[0]
    $cooperativeTamperHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($tamperedDeployedBytes))
    $cooperativeNativeRecord.sourceSha256 = $cooperativeTamperHash
    $cooperativeNativeRecord.deployedSha256 = $cooperativeTamperHash
    try {
        [System.IO.File]::WriteAllBytes($deployedNative, $tamperedDeployedBytes)
        $cooperativeTamperManifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $manifestPath -Encoding utf8NoBOM
        $cooperativeTamperResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
            [System.IO.File]::WriteAllBytes($deployedNative, $deployedNativeBytes)
            Set-Content -LiteralPath $manifestPath -Value $originalManifestText -Encoding utf8NoBOM
        }
    }
    Assert-True ($cooperativeTamperResult.ExitCode -ne 0) 'uninstall must reject coordinated native DLL and manifest hash tampering'
    Assert-True ($cooperativeTamperResult.Output -match 'native.*contract|contract.*native') "coordinated native tamper rejection must cite the contract. Output: $($cooperativeTamperResult.Output)"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'coordinated native tamper rejection must occur before transaction writes'
    Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'coordinated native tamper rejection must preserve the manifest'

    $runtimeStatusPath = Join-Path $probeDestination 'Scripts\FreeBuildNative.status.log'
    $ascii = [Text.ASCIIEncoding]::new()
    $invalidRuntimeStatusCases = @(
        @{ Name = 'LF-only'; Diagnostic = 'CRLF'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`n") },
        @{ Name = 'unknown status'; Diagnostic = 'NATIVE_STATUS'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=UNKNOWN`r`n") },
        @{ Name = 'arbitrary second line'; Diagnostic = 'line|warning|NATIVE_GATE|NATIVE_CONNECTIVITY|NATIVE_AUTH'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`nnot-allowlisted`r`n") },
        @{ Name = 'zero gate count'; Diagnostic = 'count|positive'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n[FreeBuildNativeSupport] NATIVE_GATE original=25 override=60 count=0`r`n") },
        @{ Name = 'zero connectivity count'; Diagnostic = 'count|positive'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n[FreeBuildNativeSupport] NATIVE_CONNECTIVITY original=0 override=1 count=0`r`n") },
        @{ Name = 'non-milestone gate count'; Diagnostic = 'NATIVE_GATE|count'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n[FreeBuildNativeSupport] NATIVE_GATE original=25 override=60 count=1001`r`n") },
        @{ Name = 'non-milestone connectivity count'; Diagnostic = 'NATIVE_CONNECTIVITY|count'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n[FreeBuildNativeSupport] NATIVE_CONNECTIVITY original=0 override=1 count=2`r`n") },
        @{ Name = 'invalid overlap boolean'; Diagnostic = 'NATIVE_AUTH'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n[FreeBuildNativeSupport] NATIVE_AUTH_OVERLAP before=2 after=0 count=1`r`n") },
        @{ Name = 'unbounded diagnostic count'; Diagnostic = 'NATIVE_AUTH'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n[FreeBuildNativeSupport] NATIVE_AUTH_FINAL result=60 count=2`r`n") },
        @{ Name = 'out-of-range final result'; Diagnostic = 'NATIVE_AUTH'; Bytes = $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n[FreeBuildNativeSupport] NATIVE_AUTH_FINAL result=256 count=1`r`n") },
        @{ Name = 'non-ASCII'; Diagnostic = 'ASCII'; Bytes = [byte[]](0xFF, 0x0D, 0x0A) },
        @{ Name = 'oversized'; Diagnostic = '16384|size'; Bytes = [byte[]]::new(16385) }
    )
    foreach ($invalidRuntimeStatusCase in $invalidRuntimeStatusCases) {
        [System.IO.File]::WriteAllBytes($runtimeStatusPath, $invalidRuntimeStatusCase.Bytes)
        $invalidRuntimeStatusResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
        Assert-True ($invalidRuntimeStatusResult.ExitCode -ne 0) "uninstall must reject $($invalidRuntimeStatusCase.Name) runtime status log"
        Assert-True ($invalidRuntimeStatusResult.Output -match $invalidRuntimeStatusCase.Diagnostic) "$($invalidRuntimeStatusCase.Name) runtime status rejection must be explicit. Output: $($invalidRuntimeStatusResult.Output)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) "$($invalidRuntimeStatusCase.Name) runtime status rejection must precede transaction writes"
        Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) "$($invalidRuntimeStatusCase.Name) runtime status rejection must preserve manifest"
        Remove-Item -LiteralPath $runtimeStatusPath -Force
    }

    [System.IO.File]::WriteAllBytes(
        $runtimeStatusPath,
        $ascii.GetBytes("[FreeBuildNativeSupport] NATIVE_STATUS=UNKNOWN`r`n")
    )
    [System.IO.File]::SetAttributes($runtimeStatusPath, [System.IO.FileAttributes]::Hidden)
    $hiddenInvalidRuntimeStatusResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($hiddenInvalidRuntimeStatusResult.ExitCode -ne 0) 'uninstall must validate a hidden runtime status log before excluding it from the static tree'
    Assert-True ($hiddenInvalidRuntimeStatusResult.Output -match 'NATIVE_STATUS') "hidden runtime-status rejection must cite its invalid status. Output: $($hiddenInvalidRuntimeStatusResult.Output)"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'hidden runtime-status rejection must precede transaction writes'
    Remove-Item -LiteralPath $runtimeStatusPath -Force

    $validRuntimeStatusBytes = $ascii.GetBytes(
        "[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE`r`n" +
        "[FreeBuildNativeSupport] NATIVE_WARNING=TARGET_CACHE_FLUSH_FAILED`r`n" +
        "[FreeBuildNativeSupport] NATIVE_GATE original=25 override=60 count=1`r`n" +
        "[FreeBuildNativeSupport] NATIVE_GATE original=25 override=60 count=100`r`n" +
        "[FreeBuildNativeSupport] NATIVE_GATE original=25 override=60 count=2000`r`n" +
        "[FreeBuildNativeSupport] NATIVE_CONNECTIVITY original=0 override=1 count=1`r`n" +
        "[FreeBuildNativeSupport] NATIVE_CONNECTIVITY original=0 override=1 count=1000`r`n" +
        "[FreeBuildNativeSupport] NATIVE_AUTH_OVERLAP before=1 after=0 count=1`r`n" +
        "[FreeBuildNativeSupport] NATIVE_AUTH_FINAL result=60 count=1`r`n"
    )
    [System.IO.File]::WriteAllBytes($runtimeStatusPath, $validRuntimeStatusBytes)
    $validRuntimeStatusHash = Get-Sha256 -Path $runtimeStatusPath

    $uninstallParentAnchorTreeBefore = Get-TestTreeFingerprint -Root $gameRoot
    $uninstallStableParent = Split-Path -Parent $probeDestination
    $uninstallStableParentSwap = $uninstallStableParent + '.anchor-test-swapped'
    $previousUninstallParentAnchorFault = $env:FREEBUILD_TEST_TRY_RENAME_UNINSTALL_STABLE_PARENT
    try {
        $env:FREEBUILD_TEST_TRY_RENAME_UNINSTALL_STABLE_PARENT = '1'
        $uninstallParentAnchorResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_TRY_RENAME_UNINSTALL_STABLE_PARENT = $previousUninstallParentAnchorFault
    }
    if (Test-Path -LiteralPath $uninstallStableParentSwap -PathType Container) {
        Assert-True (-not (Test-Path -LiteralPath $uninstallStableParent)) 'uninstall parent swap must not leave an attacker-controlled replacement at the original path'
        Move-Item -LiteralPath $uninstallStableParentSwap -Destination $uninstallStableParent
        Assert-True ($uninstallParentAnchorResult.ExitCode -ne 0) 'a renamed stable parent must make uninstall fail closed before transaction writes'
        Assert-True ($uninstallParentAnchorResult.Output -match 'stable directory anchor.*final handle path mismatch') "uninstall stable parent replacement rejection must be explicit. Output: $($uninstallParentAnchorResult.Output)"
        Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'uninstall stable parent replacement must preserve the manifest'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'uninstall stable parent replacement must be rejected before transaction writes'
        Assert-Equal (Get-TestTreeFingerprint -Root $gameRoot) $uninstallParentAnchorTreeBefore 'uninstall stable parent rejection changed the fixture'
    }
    else {
        Assert-Equal $uninstallParentAnchorResult.ExitCode 0 "uninstall stable parent rename was blocked but uninstall failed: $($uninstallParentAnchorResult.Output)"
        $uninstallParentAnchorReinstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
        Assert-Equal $uninstallParentAnchorReinstall.ExitCode 0 "uninstall stable parent probe reinstall failed: $($uninstallParentAnchorReinstall.Output)"
        [System.IO.File]::WriteAllBytes($runtimeStatusPath, $validRuntimeStatusBytes)
    }

    # A stash-verification failure occurs after Move-Item and must still roll back.
    $previousStashFault = $env:FREEBUILD_TEST_FAIL_STASH_VERIFY
    try {
        $env:FREEBUILD_TEST_FAIL_STASH_VERIFY = 'FreeBuildProbe'
        $stashFaultedUninstall = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_FAIL_STASH_VERIFY = $previousStashFault
    }
    Assert-True ($stashFaultedUninstall.ExitCode -ne 0) 'injected stash-verification failure must make uninstall fail'
    Assert-True ($stashFaultedUninstall.Output -match 'injected') "stash fault must be explicit. Output: $($stashFaultedUninstall.Output)"
    Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'stash-verification failure must preserve manifest'
    Assert-Equal (Get-Sha256 -Path $deployedPatch) (Get-Sha256 -Path $sourcePatch) 'stash-verification failure must roll back the PalSchema deployment'
    Assert-Equal (Get-Sha256 -Path $deployedLua) (Get-Sha256 -Path $sourceLua) 'stash-verification failure must roll back the probe deployment'
    Assert-Equal (Get-Sha256 -Path $runtimeStatusPath) $validRuntimeStatusHash 'stash-verification rollback must preserve the validated runtime status log'

    # Inject a failure on the second restore and require a full transactional rollback.
    $previousFaultInjection = $env:FREEBUILD_TEST_FAIL_RESTORE
    try {
        $env:FREEBUILD_TEST_FAIL_RESTORE = 'FreeBuildClient'
        $faultedUninstall = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    }
    finally {
        $env:FREEBUILD_TEST_FAIL_RESTORE = $previousFaultInjection
    }
    Assert-True ($faultedUninstall.ExitCode -ne 0) 'injected second-restore failure must make uninstall fail'
    Assert-True ($faultedUninstall.Output -match 'injected') "fault-injection failure must be explicit. Output: $($faultedUninstall.Output)"
    Assert-True (Test-Path -LiteralPath $manifestPath -PathType Leaf) 'failed uninstall must preserve manifest for retry'
    Assert-Equal (Get-Sha256 -Path $deployedPatch) (Get-Sha256 -Path $sourcePatch) 'failed uninstall must roll back the PalSchema deployment'
    Assert-Equal (Get-Sha256 -Path $deployedLua) (Get-Sha256 -Path $sourceLua) 'failed uninstall must roll back the probe deployment'
    Assert-Equal (Get-Sha256 -Path $runtimeStatusPath) $validRuntimeStatusHash 'failed uninstall rollback must preserve the validated runtime status log'
    Assert-True (-not (Test-Path -LiteralPath $priorPalPath)) 'failed uninstall rollback must not leave prior PalSchema content active'
    Assert-True (-not (Test-Path -LiteralPath $priorProbePath)) 'failed uninstall rollback must not leave prior probe content active'

    $uninstallResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $uninstallResult.ExitCode 0 "uninstall failed: $($uninstallResult.Output)"
    Assert-True (-not (Test-Path -LiteralPath $manifestPath)) 'uninstall must remove install manifest'
    Assert-True (Test-Path -LiteralPath $priorPalPath -PathType Leaf) 'uninstall must restore prior PalSchema destination'
    Assert-True (Test-Path -LiteralPath $priorProbePath -PathType Leaf) 'uninstall must restore prior probe destination'
    Assert-Equal (Get-Sha256 -Path $priorPalPath) $priorPalHash 'restored PalSchema file differs byte-for-byte'
    Assert-Equal (Get-Sha256 -Path $priorProbePath) $priorProbeHash 'restored probe file differs byte-for-byte'
    Assert-True (Test-Path -LiteralPath $priorHiddenPath -PathType Leaf) 'uninstall must restore the hidden prior file'
    Assert-Equal (Get-Sha256 -Path $priorHiddenPath) $priorHiddenHash 'restored hidden prior file differs byte-for-byte'
    Assert-True (-not (Test-Path -LiteralPath $deployedPatch)) 'prototype patch must be absent after restoration'
    Assert-True (-not (Test-Path -LiteralPath $deployedLua)) 'prototype Lua must be absent after restoration'
    Assert-True (-not (Test-Path -LiteralPath $runtimeStatusPath)) 'schema-2 runtime status log must be removed with the committed stash'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-backups'))) 'successful uninstall must remove manifest-owned backup residue'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'successful uninstall must remove transaction residue'
    foreach ($sentinel in $sentinels) {
        Assert-Equal (Get-Sha256 -Path $sentinel) $sentinelHashes[$sentinel] "uninstall changed sentinel $sentinel"
    }

    $secondUninstall = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $secondUninstall.ExitCode 0 'uninstall must be idempotent when no manifest exists'
    Assert-True ($secondUninstall.Output -match 'nothing installed|not installed') 'idempotent uninstall should explain that nothing is installed'

    # Existing but empty destinations still need a valid backup and empty restoration.
    Remove-Item -LiteralPath $priorPalPath -Force
    Remove-Item -LiteralPath $priorProbePath -Force
    Remove-Item -LiteralPath $priorHiddenPath -Force
    Remove-Item -LiteralPath $priorNativePath -Force
    Remove-Item -LiteralPath (Split-Path -Parent $priorNativePath) -Force
    $emptyInstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $emptyInstall.ExitCode 0 "install with empty prior directories failed: $($emptyInstall.Output)"
    $legacyTransitionManifestPath = Join-Path $modsRoot '.freebuild-prototype\install-manifest.json'
    $legacyTransitionManifest = Get-Content -LiteralPath $legacyTransitionManifestPath -Raw | ConvertFrom-Json
    $legacyTransitionManifest.schemaVersion = [Int64]1
    $legacyTransitionManifest.PSObject.Properties.Remove('contractId')
    $legacyTransitionManifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $legacyTransitionManifestPath -Encoding utf8NoBOM
    $legacyRuntimeStatusPath = Join-Path $probeDestination 'Scripts\FreeBuildNative.status.log'
    [System.IO.File]::WriteAllBytes($legacyRuntimeStatusPath, $validRuntimeStatusBytes)
    $legacyRuntimeStatusResult = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-True ($legacyRuntimeStatusResult.ExitCode -ne 0) 'legacy schema-1 uninstall must not exclude a runtime status log'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $modsRoot '.freebuild-uninstall'))) 'legacy runtime status rejection must precede transaction writes'
    Remove-Item -LiteralPath $legacyRuntimeStatusPath -Force

    $emptyUninstall = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $emptyUninstall.ExitCode 0 "uninstall with empty prior directories failed: $($emptyUninstall.Output)"
    Assert-True (Test-Path -LiteralPath $palDestination -PathType Container) 'empty prior PalSchema directory must be restored'
    Assert-True (Test-Path -LiteralPath $probeDestination -PathType Container) 'empty prior probe directory must be restored'
    Assert-Equal @(Get-ChildItem -LiteralPath $palDestination -Force).Count 0 'restored PalSchema directory must remain empty'
    Assert-Equal @(Get-ChildItem -LiteralPath $probeDestination -Force).Count 0 'restored probe directory must remain empty'

    # Real legacy schema 1 used null priorFiles for new roots and had no native DLL record.
    Remove-Item -LiteralPath $palDestination -Force
    Remove-Item -LiteralPath $probeDestination -Force
    $legacyShapeInstall = Invoke-ChildPowerShell -ScriptPath $installScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $legacyShapeInstall.ExitCode 0 "legacy-shape setup install failed: $($legacyShapeInstall.Output)"
    $legacyShapeManifestPath = Join-Path $modsRoot '.freebuild-prototype\install-manifest.json'
    $legacyShapeManifest = Get-Content -LiteralPath $legacyShapeManifestPath -Raw | ConvertFrom-Json
    $legacyShapeManifest.schemaVersion = [Int64]1
    $legacyShapeManifest.PSObject.Properties.Remove('contractId')
    foreach ($legacyShapeInstallation in @($legacyShapeManifest.installations)) {
        Assert-True (-not [bool]$legacyShapeInstallation.existedBefore) 'legacy-shape setup roots must be new'
        $legacyShapeInstallation.priorFiles = $null
    }
    $legacyShapeProbe = @($legacyShapeManifest.installations | Where-Object { [string]$_.name -ceq 'FreeBuildProbe' })[0]
    $legacyShapeProbe.files = @($legacyShapeProbe.files | Where-Object {
        ([string]$_.relativePath).Replace('\', '/') -cne 'Scripts/FreeBuildNative.dll'
    })
    Remove-Item -LiteralPath (Join-Path $probeDestination 'Scripts\FreeBuildNative.dll') -Force
    $legacyShapeManifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $legacyShapeManifestPath -Encoding utf8NoBOM
    $legacyShapeUninstall = Invoke-ChildPowerShell -ScriptPath $uninstallScript -ScriptArguments @('-GameRoot', $gameRoot)
    Assert-Equal $legacyShapeUninstall.ExitCode 0 "restricted real schema-1 legacy uninstall failed: $($legacyShapeUninstall.Output)"
    Assert-True (-not (Test-Path -LiteralPath $palDestination)) 'legacy uninstall must remove a newly installed Client root'
    Assert-True (-not (Test-Path -LiteralPath $probeDestination)) 'legacy uninstall must remove a newly installed Probe root'

    Write-Host 'PASS: install/uninstall fixture tests'
}
finally {
    if (Test-Path -LiteralPath $fixtureRoot) {
        $resolvedFixture = [System.IO.Path]::GetFullPath($fixtureRoot)
        $temporaryPrefix = $temporaryRoot + [System.IO.Path]::DirectorySeparatorChar
        if (-not $resolvedFixture.StartsWith($temporaryPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or
            [System.IO.Path]::GetFileName($resolvedFixture) -ne $testId) {
            throw "Refusing unsafe fixture cleanup path: $resolvedFixture"
        }
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

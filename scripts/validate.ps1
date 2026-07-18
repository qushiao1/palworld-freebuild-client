[CmdletBinding()]
param(
    [switch]$NativeArtifactContractOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Remove-JsonComments {
    param([Parameter(Mandatory)][string]$Text)

    $result = [System.Text.StringBuilder]::new($Text.Length)
    $inString = $false
    $escaped = $false
    $inLineComment = $false
    $inBlockComment = $false

    for ($index = 0; $index -lt $Text.Length; $index++) {
        $character = $Text[$index]
        $next = if ($index + 1 -lt $Text.Length) { $Text[$index + 1] } else { [char]0 }

        if ($inLineComment) {
            if ($character -eq "`r" -or $character -eq "`n") {
                $inLineComment = $false
                [void]$result.Append($character)
            }
            continue
        }

        if ($inBlockComment) {
            if ($character -eq '*' -and $next -eq '/') {
                $inBlockComment = $false
                $index++
            }
            continue
        }

        if ($inString) {
            [void]$result.Append($character)
            if ($escaped) {
                $escaped = $false
            }
            elseif ($character -eq '\') {
                $escaped = $true
            }
            elseif ($character -eq '"') {
                $inString = $false
            }
            continue
        }

        if ($character -eq '"') {
            $inString = $true
            [void]$result.Append($character)
        }
        elseif ($character -eq '/' -and $next -eq '/') {
            $inLineComment = $true
            [void]$result.Append(' ')
            $index++
        }
        elseif ($character -eq '/' -and $next -eq '*') {
            $inBlockComment = $true
            [void]$result.Append(' ')
            $index++
        }
        else {
            [void]$result.Append($character)
        }
    }

    if ($inBlockComment) {
        throw 'JSONC contains an unterminated block comment.'
    }

    return $result.ToString()
}

function Test-TextAt {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][int]$Index,
        [Parameter(Mandatory)][string]$Value
    )

    return $Index -ge 0 -and $Index + $Value.Length -le $Text.Length -and
        [string]::CompareOrdinal($Text, $Index, $Value, 0, $Value.Length) -eq 0
}

function Add-BlankedRange {
    param(
        [Parameter(Mandatory)][System.Text.StringBuilder]$Builder,
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][int]$Start,
        [Parameter(Mandatory)][int]$Length
    )

    for ($offset = 0; $offset -lt $Length; $offset++) {
        $character = $Text[$Start + $offset]
        if ($character -eq "`r" -or $character -eq "`n") {
            [void]$Builder.Append($character)
        }
        else {
            [void]$Builder.Append(' ')
        }
    }
}

function Test-CppTokenBoundary {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][int]$Index
    )

    if ($Index -eq 0) {
        return $true
    }
    $previous = $Text[$Index - 1]
    return $previous -ne '_' -and -not [char]::IsLetterOrDigit($previous)
}

function Get-CppTokenViews {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Context
    )

    if ([regex]::IsMatch($Text, '\\(?:\r\n|\n|\r)')) {
        throw "$Context contains a forbidden backslash-newline splice."
    }
    if ([regex]::IsMatch($Text, '\r(?!\n)')) {
        throw "$Context contains a forbidden bare CR line ending; use LF or CRLF."
    }
    if ($Text.Contains('__FREEBUILD_VALIDATOR_INCLUDE_')) {
        throw "$Context contains a reserved validator marker."
    }

    $code = [System.Text.StringBuilder]::new($Text.Length)
    $markedCode = [System.Text.StringBuilder]::new($Text.Length)
    $lineProbe = [System.Text.StringBuilder]::new(128)
    $strings = [System.Collections.Generic.List[string]]::new()
    $literalPrefixes = [System.Collections.Generic.List[string]]::new()
    $includeHeaders = [System.Collections.Generic.List[string]]::new()
    $rawPrefixes = @('u8R"', 'uR"', 'UR"', 'LR"', 'R"')
    $stringPrefixes = @('u8"', 'u"', 'U"', 'L"', '"')
    $characterPrefixes = @('u8''', 'u''', 'U''', 'L''', '''')
    $index = 0

    while ($index -lt $Text.Length) {
        $character = $Text[$index]
        $nextCharacter = if ($index + 1 -lt $Text.Length) { $Text[$index + 1] } else { [char]0 }
        if ($character -eq '/' -and $nextCharacter -eq '/') {
            $end = $Text.IndexOf("`n", $index + 2)
            if ($end -lt 0) {
                $end = $Text.Length
            }
            Add-BlankedRange -Builder $code -Text $Text -Start $index -Length ($end - $index)
            Add-BlankedRange -Builder $markedCode -Text $Text -Start $index -Length ($end - $index)
            $index = $end
            continue
        }
        if ($character -eq '/' -and $nextCharacter -eq '*') {
            $close = $Text.IndexOf('*/', $index + 2, [System.StringComparison]::Ordinal)
            if ($close -lt 0) {
                throw "$Context contains an unterminated block comment."
            }
            $length = $close + 2 - $index
            Add-BlankedRange -Builder $code -Text $Text -Start $index -Length $length
            Add-BlankedRange -Builder $markedCode -Text $Text -Start $index -Length $length
            if ($Text.Substring($index, $length) -match '[\r\n]') {
                [void]$lineProbe.Clear()
            }
            elseif ($lineProbe.Length -lt 128) {
                [void]$lineProbe.Append(' ')
            }
            $index += $length
            continue
        }

        $couldStartLiteral = $character -eq 'u' -or $character -eq 'U' -or
            $character -eq 'L' -or $character -eq 'R' -or
            $character -eq '"' -or $character -eq "'"
        $rawPrefix = $null
        if ($couldStartLiteral) {
            foreach ($prefix in $rawPrefixes) {
                if ((Test-CppTokenBoundary -Text $Text -Index $index) -and
                    (Test-TextAt -Text $Text -Index $index -Value $prefix)) {
                    $rawPrefix = $prefix
                    break
                }
            }
        }
        if ($null -ne $rawPrefix) {
            throw "$Context contains a raw string literal, which is outside the reviewed fixed-source dialect."
        }

        $literalPrefix = $null
        $isCharacter = $false
        if ($couldStartLiteral) {
            foreach ($prefix in $stringPrefixes) {
                $needsBoundary = $prefix.Length -gt 1
                if ((-not $needsBoundary -or (Test-CppTokenBoundary -Text $Text -Index $index)) -and
                    (Test-TextAt -Text $Text -Index $index -Value $prefix)) {
                    $literalPrefix = $prefix
                    break
                }
            }
        }
        if ($couldStartLiteral -and $null -eq $literalPrefix) {
            foreach ($prefix in $characterPrefixes) {
                $needsBoundary = $prefix.Length -gt 1
                if ((-not $needsBoundary -or (Test-CppTokenBoundary -Text $Text -Index $index)) -and
                    (Test-TextAt -Text $Text -Index $index -Value $prefix)) {
                    $literalPrefix = $prefix
                    $isCharacter = $true
                    break
                }
            }
        }
        if ($null -ne $literalPrefix) {
            $quote = if ($isCharacter) { '''' } else { '"' }
            $contentStart = $index + $literalPrefix.Length
            $cursor = $contentStart
            $closed = $false
            while ($cursor -lt $Text.Length) {
                $character = $Text[$cursor]
                if ($character -eq "`r" -or $character -eq "`n") {
                    throw "$Context contains a newline in an ordinary literal."
                }
                if ($character -eq '\') {
                    $cursor += 2
                    continue
                }
                if ($character -eq $quote) {
                    $closed = $true
                    break
                }
                $cursor++
            }
            if (-not $closed) {
                throw "$Context contains an unterminated ordinary literal."
            }
            $content = $Text.Substring($contentStart, $cursor - $contentStart)
            $length = $cursor + 1 - $index
            $isIncludeHeader = -not $isCharacter -and $literalPrefix -eq '"' -and
                $lineProbe.ToString() -match '^\s*#\s*include\s*$'
            if ($isIncludeHeader) {
                $includeIndex = $includeHeaders.Count
                $includeHeaders.Add($content)
                $marker = "<__FREEBUILD_VALIDATOR_INCLUDE_${includeIndex}__>"
                [void]$code.Append($marker)
                [void]$markedCode.Append($marker)
                if ($lineProbe.Length + $marker.Length -le 128) {
                    [void]$lineProbe.Append($marker)
                }
            }
            else {
                Add-BlankedRange -Builder $code -Text $Text -Start $index -Length $length
                if ($isCharacter) {
                    Add-BlankedRange -Builder $markedCode -Text $Text -Start $index -Length $length
                }
                else {
                    $stringIndex = $strings.Count
                    $strings.Add($content)
                    $literalPrefixes.Add($literalPrefix)
                    [void]$markedCode.Append("@{S:${stringIndex}}@")
                }
            }
            $index += $length
            continue
        }

        [void]$code.Append($character)
        [void]$markedCode.Append($character)
        if ($character -eq "`r" -or $character -eq "`n") {
            [void]$lineProbe.Clear()
        }
        elseif ($lineProbe.Length -lt 128) {
            [void]$lineProbe.Append($character)
        }
        $index++
    }

    return [pscustomobject]@{
        Code = $code.ToString()
        MarkedCode = $markedCode.ToString()
        Strings = $strings.ToArray()
        LiteralPrefixes = $literalPrefixes.ToArray()
        IncludeHeaders = $includeHeaders.ToArray()
    }
}

function Assert-StrictCppDialect {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Context,
        [Parameter(Mandatory)][string[]]$AllowedIncludes,
        [switch]$RequirePragmaOnce
    )

    $views = Get-CppTokenViews -Text $Text -Context $Context
    if ($views.Code.Contains('%:')) {
        throw "$Context contains forbidden preprocessor digraph %:."
    }
    $actualIncludes = [System.Collections.Generic.List[string]]::new()
    $pragmaOnceCount = 0
    $pragmaOnceOrdinal = -1
    $directiveLines = [regex]::Matches($views.Code, '(?m)^[^\S\r\n]*#(?<Body>[^\r\n]*)')
    for ($directiveOrdinal = 0; $directiveOrdinal -lt $directiveLines.Count; $directiveOrdinal++) {
        $directiveLine = $directiveLines[$directiveOrdinal]
        $directive = [regex]::Match(
            $directiveLine.Groups['Body'].Value,
            '^\s*(?<Name>[A-Za-z_][A-Za-z0-9_]*)\b(?<Rest>.*)$')
        if (-not $directive.Success) {
            throw "$Context contains a malformed preprocessor directive."
        }

        $name = $directive.Groups['Name'].Value
        $rest = $directive.Groups['Rest'].Value
        if ($name -eq 'include') {
            $headerMatch = [regex]::Match($rest, '^\s*<(?<Header>[^>\r\n]+)>\s*$')
            if (-not $headerMatch.Success) {
                throw "$Context contains a non-literal or malformed #include directive."
            }
            $header = $headerMatch.Groups['Header'].Value
            $marker = [regex]::Match($header, '^__FREEBUILD_VALIDATOR_INCLUDE_(?<Index>\d+)__$')
            if ($marker.Success) {
                $includeIndex = [int]$marker.Groups['Index'].Value
                if ($includeIndex -lt 0 -or $includeIndex -ge $views.IncludeHeaders.Count) {
                    throw "$Context contains an invalid quoted-include marker."
                }
                $header = $views.IncludeHeaders[$includeIndex]
            }
            $actualIncludes.Add($header)
            continue
        }
        if ($name -eq 'pragma' -and $rest -match '^\s+once\s*$') {
            if (-not $RequirePragmaOnce) {
                throw "$Context must not contain #pragma once."
            }
            $pragmaOnceCount++
            $pragmaOnceOrdinal = $directiveOrdinal
            continue
        }
        throw "$Context contains forbidden preprocessor directive #$name."
    }

    if ($RequirePragmaOnce -and $pragmaOnceCount -ne 1) {
        throw "$Context must contain exactly one #pragma once directive; found $pragmaOnceCount."
    }
    if ($RequirePragmaOnce -and $pragmaOnceOrdinal -ne 0) {
        throw "$Context must keep #pragma once as its first preprocessor directive."
    }
    if ($actualIncludes.Count -ne $AllowedIncludes.Count) {
        throw "$Context include allowlist mismatch: expected $($AllowedIncludes.Count), found $($actualIncludes.Count)."
    }
    for ($includeIndex = 0; $includeIndex -lt $AllowedIncludes.Count; $includeIndex++) {
        if ($actualIncludes[$includeIndex] -cne $AllowedIncludes[$includeIndex]) {
            throw "$Context include allowlist mismatch at index ${includeIndex}: expected '$($AllowedIncludes[$includeIndex])', found '$($actualIncludes[$includeIndex])'."
        }
    }
    return $views
}

function Get-CppFunctionRegion {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$SignaturePattern,
        [Parameter(Mandatory)][string]$Context
    )

    $definitions = [regex]::Matches($Code, $SignaturePattern)
    if ($definitions.Count -ne 1) {
        throw "$Context must contain exactly one matching function definition; found $($definitions.Count)."
    }

    $openingBrace = $definitions[0].Index + $definitions[0].Length - 1
    if ($openingBrace -lt 0 -or $Code[$openingBrace] -ne '{') {
        throw "$Context function signature must end at its opening brace."
    }

    $depth = 1
    $cursor = $openingBrace + 1
    while ($cursor -lt $Code.Length -and $depth -gt 0) {
        if ($Code[$cursor] -eq '{') {
            $depth++
        }
        elseif ($Code[$cursor] -eq '}') {
            $depth--
        }
        $cursor++
    }
    if ($depth -ne 0) {
        throw "$Context contains an unterminated function body."
    }

    $bodyStart = $openingBrace + 1
    $bodyLength = $cursor - $openingBrace - 2
    return [pscustomobject]@{
        Body = $Code.Substring($bodyStart, $bodyLength)
        Start = $bodyStart
        Length = $bodyLength
    }
}

function Get-CppFunctionBody {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$SignaturePattern,
        [Parameter(Mandatory)][string]$Context
    )

    return (Get-CppFunctionRegion -Code $Code -SignaturePattern $SignaturePattern -Context $Context).Body
}

function Get-NormalizedCppFunctionHash {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$SignaturePattern,
        [Parameter(Mandatory)][string]$Context
    )

    $body = Get-CppFunctionBody -Code $Code -SignaturePattern $SignaturePattern -Context $Context
    $normalized = [regex]::Replace($body, '\s+', '')
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($normalized)
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes))
}

function Get-CMakeCodeView {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Context
    )

    if ([regex]::IsMatch($Text, '\r(?!\n)')) {
        throw "$Context contains a forbidden bare CR line ending; use LF or CRLF."
    }

    $code = [System.Text.StringBuilder]::new($Text.Length)
    $index = 0
    while ($index -lt $Text.Length) {
        if ($Text[$index] -eq '#') {
            $bracket = if ($index + 1 -lt $Text.Length) {
                [regex]::Match($Text.Substring($index + 1), '^\[(?<Equals>=*)\[')
            }
            else { $null }
            if ($null -ne $bracket -and $bracket.Success) {
                $closing = "]$($bracket.Groups['Equals'].Value)]"
                $contentStart = $index + 1 + $bracket.Length
                $close = $Text.IndexOf($closing, $contentStart, [System.StringComparison]::Ordinal)
                if ($close -lt 0) {
                    throw "$Context contains an unterminated bracket comment."
                }
                $length = $close + $closing.Length - $index
                Add-BlankedRange -Builder $code -Text $Text -Start $index -Length $length
                $index += $length
                continue
            }
            $end = $Text.IndexOf("`n", $index + 1)
            if ($end -lt 0) {
                $end = $Text.Length
            }
            Add-BlankedRange -Builder $code -Text $Text -Start $index -Length ($end - $index)
            $index = $end
            continue
        }
        if ($Text[$index] -eq '"') {
            $cursor = $index + 1
            $closed = $false
            while ($cursor -lt $Text.Length) {
                if ($Text[$cursor] -eq '\') {
                    $cursor += 2
                    continue
                }
                if ($Text[$cursor] -eq '"') {
                    $closed = $true
                    break
                }
                $cursor++
            }
            if (-not $closed) {
                throw "$Context contains an unterminated quoted argument."
            }
            $length = $cursor + 1 - $index
            Add-BlankedRange -Builder $code -Text $Text -Start $index -Length $length
            $index += $length
            continue
        }
        if ($Text[$index] -eq '[') {
            $bracket = [regex]::Match($Text.Substring($index), '^\[(?<Equals>=*)\[')
            if ($bracket.Success) {
                $closing = "]$($bracket.Groups['Equals'].Value)]"
                $contentStart = $index + $bracket.Length
                $close = $Text.IndexOf($closing, $contentStart, [System.StringComparison]::Ordinal)
                if ($close -lt 0) {
                    throw "$Context contains an unterminated bracket argument."
                }
                $length = $close + $closing.Length - $index
                Add-BlankedRange -Builder $code -Text $Text -Start $index -Length $length
                $index += $length
                continue
            }
        }
        [void]$code.Append($Text[$index])
        $index++
    }
    return $code.ToString()
}

function Get-CMakeCommands {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Context
    )

    $code = Get-CMakeCodeView -Text $Text -Context $Context
    $commands = [System.Collections.Generic.List[object]]::new()
    $index = 0
    while ($index -lt $code.Length) {
        if ($code[$index] -notmatch '[A-Za-z_]') {
            $index++
            continue
        }
        $nameStart = $index
        while ($index -lt $code.Length -and $code[$index] -match '[A-Za-z0-9_]') {
            $index++
        }
        $name = $code.Substring($nameStart, $index - $nameStart)
        $cursor = $index
        while ($cursor -lt $code.Length -and [char]::IsWhiteSpace($code[$cursor])) {
            $cursor++
        }
        if ($cursor -ge $code.Length -or $code[$cursor] -ne '(') {
            continue
        }

        $depth = 1
        $bodyStart = $cursor + 1
        $cursor++
        while ($cursor -lt $code.Length -and $depth -gt 0) {
            if ($code[$cursor] -eq '(') {
                $depth++
            }
            elseif ($code[$cursor] -eq ')') {
                $depth--
            }
            $cursor++
        }
        if ($depth -ne 0) {
            throw "$Context contains an unterminated CMake command '$name'."
        }
        $commands.Add([pscustomobject]@{
            Name = $name.ToLowerInvariant()
            Body = $code.Substring($bodyStart, $cursor - $bodyStart - 1)
        })
        $index = $cursor
    }
    return $commands.ToArray()
}

function Get-PropertyNames {
    param([Parameter(Mandatory)]$Object)
    return @($Object.PSObject.Properties.Name)
}

function Assert-ExactProperties {
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string[]]$Expected,
        [Parameter(Mandatory)][string]$Context
    )

    $actual = @(Get-PropertyNames -Object $Object)
    $missing = [Collections.Generic.List[string]]::new()
    foreach ($expectedName in $Expected) {
        $found = $false
        foreach ($actualName in $actual) {
            if ([string]::Equals($expectedName, $actualName, [StringComparison]::Ordinal)) {
                $found = $true
                break
            }
        }
        if (-not $found) {
            $missing.Add($expectedName)
        }
    }
    $extra = [Collections.Generic.List[string]]::new()
    foreach ($actualName in $actual) {
        $found = $false
        foreach ($expectedName in $Expected) {
            if ([string]::Equals($actualName, $expectedName, [StringComparison]::Ordinal)) {
                $found = $true
                break
            }
        }
        if (-not $found) {
            $extra.Add($actualName)
        }
    }
    if ($missing.Count -gt 0 -or $extra.Count -gt 0) {
        throw "$Context has unexpected properties. Missing=[$($missing -join ', ')]; Extra=[$($extra -join ', ')]."
    }
}

function Get-ExactProperty {
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Context
    )

    $ordinalMatches = @($Object.PSObject.Properties | Where-Object {
        [string]::Equals($_.Name, $Name, [StringComparison]::Ordinal)
    })
    $caseInsensitiveMatches = @($Object.PSObject.Properties | Where-Object {
        [string]::Equals($_.Name, $Name, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($ordinalMatches.Count -ne 1 -or $caseInsensitiveMatches.Count -ne 1) {
        throw "$Context property name must be exactly '$Name'."
    }
    return $ordinalMatches[0]
}

function Assert-NumericEqual {
    param(
        [Parameter(Mandatory)]$Actual,
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)][string]$Context
    )

    if ($Actual -isnot [System.ValueType] -or $Actual -is [bool]) {
        throw "$Context must be numeric; got '$($Actual.GetType().FullName)'."
    }

    if ([decimal]$Actual -ne [decimal]$Expected) {
        throw "$Context expected $Expected but found $Actual."
    }
}

function Get-LuaTopLevelFunctionBody {
    param(
        [Parameter(Mandatory)][string]$Script,
        [Parameter(Mandatory)][string]$Name
    )

    # This fixed probe keeps top-level function declarations and their closing
    # `end` at column zero; nested blocks are indented. Anchor both boundaries so
    # a guardrail cannot silently drift into a later callback body.
    $escapedName = [regex]::Escape($Name)
    $pattern = "(?ms)^local function $escapedName\([^\r\n]*\)\r?\n(?<Body>.*?)(?=^end\s*$)^end\s*$"
    $matches = [regex]::Matches($Script, $pattern)
    if ($matches.Count -ne 1) {
        throw "Probe must define exactly one top-level Lua function '$Name'; found $($matches.Count)."
    }
    return $matches[0].Groups['Body'].Value
}

function Assert-ExactStringArray {
    param(
        [Parameter(Mandatory)][AllowNull()]$Actual,
        [Parameter(Mandatory)][string[]]$Expected,
        [Parameter(Mandatory)][string]$Context
    )

    if ($Actual -isnot [array] -or $Actual.Count -ne $Expected.Count) {
        throw "$Context must equal [$($Expected -join ',')]."
    }
    for ($index = 0; $index -lt $Expected.Count; $index++) {
        if ($Actual[$index] -isnot [string] -or $Actual[$index] -cne $Expected[$index]) {
            throw "$Context must equal [$($Expected -join ',')]."
        }
    }
}

function Assert-ProbeNativeLoaderContract {
    param([Parameter(Mandatory)][string]$ProbeScript)

    $exactContracts = @(
        @('package.searchpath("FreeBuildNative", package.cpath)', 'searchpath'),
        @('package.loadlib(nativePath, "luaopen_FreeBuildNative")', 'loadlib'),
        @('local nativeCallOk, nativeCallError = pcall(nativeOpen)', 'pcall'),
        @('os.remove(nativeStatusPath)', 'stale status removal'),
        @('local readOk, statusText, readError, readCode = pcall(function()', 'status read tuple'),
        @('local closeOk, closeResult, closeError, closeCode = pcall(function()', 'status close tuple'),
        @('statusFile:read("*a")', 'status read'),
        @('statusFile:close()', 'status close'),
        @('if statusText == nil then', 'status read result check'),
        @('if closeResult == nil then', 'status close result check'),
        @('local slashNativePath = string.gsub(nativePath, "\\", "/")', 'native path slash normalization'),
        @('local normalizedNativePath = string.lower(slashNativePath)', 'native path case normalization'),
        @('/mods/nativemods/ue4ss/mods/freebuildprobe/scripts/freebuildnative%.dll$', 'native path suffix'),
        @('elseif staleStatusCode ~= FILE_NOT_FOUND_ERROR_CODE then', 'stale status error gate'),
        @('log("NATIVE_STATUS=" .. nativeStatus)', 'status mirror'),
        @('FreeBuildNative.status.log', 'status filename')
    )
    foreach ($exactContract in $exactContracts) {
        $count = [regex]::Matches(
            $ProbeScript,
            [regex]::Escape([string]$exactContract[0])
        ).Count
        if ($count -ne 1) {
            throw "Probe native loader $($exactContract[1]) contract must appear exactly once; found $count."
        }
    }

    if ([regex]::Matches($ProbeScript, '(?m)^local function loadNativeSupport\(\)\s*$').Count -ne 1) {
        throw 'Probe native loader function must be defined exactly once.'
    }
    if ([regex]::Matches($ProbeScript, '(?m)^nativeSupportActive = loadNativeSupport\(\)\s*$').Count -ne 1) {
        throw 'Probe native loader result must be stored exactly once.'
    }
    if ([regex]::Matches($ProbeScript, '\bnativeOpen\s*\(').Count -ne 0) {
        throw 'Probe native initializer must run only through pcall(nativeOpen), never as a direct call.'
    }

    $startupPattern = '(?m)^nativeSupportActive = loadNativeSupport\(\)\r?\nregisterHooks\(\)\r?\nscheduleAttempt\(\)\s*$'
    if ([regex]::Matches($ProbeScript, $startupPattern).Count -ne 1) {
        throw 'Probe native loader must run before hook registration and probing.'
    }

    if ([regex]::Matches($ProbeScript, '(?m)^local nativeSupportActive = false\s*$').Count -ne 1 -or
        [regex]::Matches($ProbeScript, '(?m)^\s*if matched == total and nativeSupportActive then\s*$').Count -ne 1 -or
        [regex]::Matches($ProbeScript, [regex]::Escape('log("STATUS=NATIVE_INACTIVE")')).Count -ne 1) {
        throw 'Probe readiness must require the stored native active result and report NATIVE_INACTIVE otherwise.'
    }
    if ([regex]::Matches($ProbeScript, '(?m)^\s*if matched == total then\s*$').Count -ne 0) {
        throw 'Probe readiness must not ignore nativeSupportActive.'
    }

    $searchOffset = $ProbeScript.IndexOf(
        'package.searchpath("FreeBuildNative", package.cpath)',
        [StringComparison]::Ordinal)
    $pathGuardOffset = $ProbeScript.IndexOf(
        '/mods/nativemods/ue4ss/mods/freebuildprobe/scripts/freebuildnative%.dll$',
        [StringComparison]::Ordinal)
    $removeOffset = $ProbeScript.IndexOf('os.remove(nativeStatusPath)', [StringComparison]::Ordinal)
    $loadOffset = $ProbeScript.IndexOf(
        'package.loadlib(nativePath, "luaopen_FreeBuildNative")',
        [StringComparison]::Ordinal)
    $callOffset = $ProbeScript.IndexOf(
        'local nativeCallOk, nativeCallError = pcall(nativeOpen)',
        [StringComparison]::Ordinal)
    $mirrorOffset = $ProbeScript.IndexOf(
        'log("NATIVE_STATUS=" .. nativeStatus)',
        [StringComparison]::Ordinal)
    if (-not ($searchOffset -lt $pathGuardOffset -and
        $pathGuardOffset -lt $removeOffset -and
        $removeOffset -lt $loadOffset -and
        $loadOffset -lt $callOffset -and
        $callOffset -lt $mirrorOffset)) {
        throw 'Probe native loader must search, bind the reviewed path, remove stale status, load, call under pcall, and mirror status in that order.'
    }

    if ([regex]::Matches($ProbeScript, '(?m)^local FILE_NOT_FOUND_ERROR_CODE = 2\s*$').Count -ne 1) {
        throw 'Probe native loader must distinguish a missing stale status file from other I/O failures.'
    }

    foreach ($statusValue in @('HOOK_ACTIVE', 'UNSUPPORTED_BUILD', 'PIN_FAILED', 'HOOK_FAILED')) {
        if ([regex]::Matches($ProbeScript, [regex]::Escape('["' + $statusValue + '"] = true')).Count -ne 1) {
            throw "Probe native loader must allow exactly the reviewed status $statusValue."
        }
    }

    $memberContracts = @(
        @{ Library = 'package'; Expected = @('cpath', 'loadlib', 'searchpath') },
        @{ Library = 'io'; Expected = @('open') },
        @{ Library = 'os'; Expected = @('remove') }
    )
    foreach ($memberContract in $memberContracts) {
        $actualMembers = @([regex]::Matches(
            $ProbeScript,
            ('\b{0}\s*[\.:]\s*(?<Member>[A-Za-z_]\w*)' -f [regex]::Escape($memberContract.Library))
        ) | ForEach-Object { $_.Groups['Member'].Value } | Sort-Object)
        $expectedMembers = @($memberContract.Expected | Sort-Object)
        if ([string]::Join(',', $actualMembers) -cne [string]::Join(',', $expectedMembers)) {
            throw "Probe native loader has unapproved $($memberContract.Library) members. Expected=$([string]::Join(',', $expectedMembers)); Actual=$([string]::Join(',', $actualMembers))."
        }
    }
    if ($ProbeScript -match '\bdebug\s*[\.:]') {
        throw 'Probe native loader has unapproved debug library access.'
    }
}

function Get-NativeRuntimeFileEvidence {
    param(
        [Parameter(Mandatory)][IO.FileStream]$Stream,
        [Parameter(Mandatory)][Int64]$ExpectedSize
    )

    if (-not $Stream.CanRead -or -not $Stream.CanSeek) {
        throw 'Native runtime evidence stream must be readable and seekable.'
    }
    $Stream.Position = 0
    $snapshotLength = $Stream.Length
    if ($snapshotLength -ne $ExpectedSize) {
        throw "Native runtime DLL size mismatch: expected $ExpectedSize, found $snapshotLength."
    }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [Convert]::ToHexString($sha256.ComputeHash($Stream))
        if ($Stream.Length -ne $snapshotLength) {
            throw 'Native runtime DLL length changed during the read-only hash snapshot.'
        }
        return [pscustomobject]@{
            Size = [Int64]$snapshotLength
            Sha256 = $hash
        }
    }
    finally {
        $sha256.Dispose()
    }
}

function Invoke-WithNativeRuntimeReadLock {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][Int64]$ExpectedSize,
        [Parameter(Mandatory)][scriptblock]$Action
    )

    $stream = $null
    try {
        $stream = [IO.FileStream]::new(
            $Path,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::Read,
            1MB,
            [IO.FileOptions]::SequentialScan)
        $evidence = Get-NativeRuntimeFileEvidence -Stream $stream -ExpectedSize $ExpectedSize
        return & $Action $stream $evidence
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Assert-RepositoryDeliverableEntries {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$AllowedNativeDllRelativePath,
        [Parameter(Mandatory)][string]$NativeStageRelativeDirectory
    )

    $forbiddenExtensions = @('.exe', '.pak', '.utoc', '.ucas')
    $entries = @(Get-ChildItem -LiteralPath $Root -Force -Recurse)
    foreach ($entry in $entries) {
        $relativePath = [IO.Path]::GetRelativePath($Root, $entry.FullName)
        $pathSegments = @($relativePath -split '[\\/]')
        $rootMetadataEntry = $pathSegments.Count -ne 0 -and (
            $pathSegments[0].Equals('.git', [StringComparison]::OrdinalIgnoreCase) -or
            $pathSegments[0].Equals('.worktrees', [StringComparison]::OrdinalIgnoreCase)
        )
        if ($rootMetadataEntry) {
            continue
        }
        $normalizedRelativePath = $relativePath.Replace('\', '/')
        if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Reparse points are forbidden in deliverables: $normalizedRelativePath"
        }
        $normalizedParent = [IO.Path]::GetDirectoryName($relativePath).Replace('\', '/')
        if ($normalizedParent.Equals($NativeStageRelativeDirectory, [StringComparison]::Ordinal) -and
            $entry.Name -match '^FreeBuildNative(?:\.dll)?(?:\..+)?\.(?:tmp|bak|lock)$') {
            throw "Native staging transaction residue is forbidden: $normalizedRelativePath"
        }
        if ($entry.PSIsContainer) {
            continue
        }
        $extension = $entry.Extension.ToLowerInvariant()
        if ($extension -eq '.dll') {
            if (-not $normalizedRelativePath.Equals($AllowedNativeDllRelativePath, [StringComparison]::Ordinal)) {
                throw "Only the exact native runtime DLL is allowed; found $normalizedRelativePath"
            }
            continue
        }
        if ($extension -in $forbiddenExtensions) {
            throw "Forbidden binary/archive in deliverables: $($entry.FullName)"
        }
    }
}

function Invoke-NativeRuntimeVerifier {
    param(
        [Parameter(Mandatory)][string]$VerifierPath,
        [Parameter(Mandatory)][string]$StagedPath,
        [Parameter(Mandatory)][string]$ExpectedSha256,
        [Parameter(Mandatory)][string[]]$ExpectedLines,
        [Parameter(Mandatory)][string]$WorkingDirectory
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = Join-Path $PSHOME 'pwsh.exe'
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($argument in @(
        '-NoProfile', '-NonInteractive', '-File', $VerifierPath,
        '-StagedPath', $StagedPath,
        '-ExpectedSha256', $ExpectedSha256
    )) {
        [void]$startInfo.ArgumentList.Add($argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) {
            throw 'Failed to start the native binary verifier.'
        }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw 'Native binary verifier timed out after 120 seconds.'
        }
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            throw "Native binary verifier failed with exit code $($process.ExitCode): $($stderr.Trim())"
        }
        Assert-NativeRuntimeVerifierOutput `
            -Stdout $stdout `
            -Stderr $stderr `
            -ExpectedLines $ExpectedLines
    }
    finally {
        $process.Dispose()
    }
}

function Assert-NativeRuntimeVerifierOutput {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Stdout,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Stderr,
        [Parameter(Mandatory)][string[]]$ExpectedLines
    )

    if ($ExpectedLines.Count -ne 6) {
        throw 'Native binary verifier protocol requires exactly six reviewed expected lines.'
    }
    if ($Stderr.Length -ne 0) {
        throw "Native binary verifier wrote unexpected stderr: $Stderr"
    }
    if ($Stdout -match '\r(?!\n)') {
        throw 'Native binary verifier output contains a bare CR.'
    }
    $normalizedOutput = $Stdout.Replace("`r`n", "`n")
    $expectedOutput = [string]::Join("`n", $ExpectedLines) + "`n"
    if (-not [string]::Equals($normalizedOutput, $expectedOutput, [StringComparison]::Ordinal)) {
        throw "Native binary verifier output did not equal the six reviewed lines: $normalizedOutput"
    }
}

function Read-JsonDocument {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$AllowComments
    )

    $text = Get-Content -LiteralPath $Path -Raw
    if ($AllowComments) {
        $text = Remove-JsonComments -Text $text
    }
    return $text | ConvertFrom-Json
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$contractPath = Join-Path $repositoryRoot 'tests\expected-settings.json'
$patchPath = Join-Path $repositoryRoot 'src\PalSchema\FreeBuildClient\blueprints\pal_game_setting.jsonc'

if (-not (Test-Path -LiteralPath $contractPath -PathType Leaf)) {
    throw "Expected settings contract is missing: $contractPath"
}

$contract = Read-JsonDocument -Path $contractPath
$reviewedNativeRelativePath = 'src/Probe/FreeBuildProbe/Scripts/FreeBuildNative.dll'
$reviewedNativeStageDirectory = 'src/Probe/FreeBuildProbe/Scripts'
$reviewedNativeSize = [Int64]542208
$reviewedNativeSha256 = '3552FAAFB3F38BC58D33E2A4D0181BD0B38C78C9E71DBB5BC3258F965974906D'
$reviewedNativeMachine = '0x8664'
$reviewedNativeOptionalMagic = '0x020B'
$reviewedNativeExports = [string[]]@('luaopen_FreeBuildNative')
$reviewedNativeImports = [string[]]@('BCRYPT.dll', 'KERNEL32.dll')

$nativeRuntimeProperty = Get-ExactProperty `
    -Object $contract `
    -Name 'nativeRuntime' `
    -Context 'Expected settings'
if ($null -eq $nativeRuntimeProperty.Value -or
    $nativeRuntimeProperty.Value -isnot [pscustomobject]) {
    throw 'Expected settings must contain a nativeRuntime object.'
}
$nativeRuntime = $nativeRuntimeProperty.Value
Assert-ExactProperties -Object $nativeRuntime -Expected @(
    'relativePath',
    'size',
    'sha256',
    'machine',
    'optionalMagic',
    'exports',
    'imports'
) -Context 'nativeRuntime'
$nativeRelativePath = (Get-ExactProperty -Object $nativeRuntime -Name 'relativePath' -Context 'nativeRuntime').Value
$nativeSize = (Get-ExactProperty -Object $nativeRuntime -Name 'size' -Context 'nativeRuntime').Value
$nativeSha256 = (Get-ExactProperty -Object $nativeRuntime -Name 'sha256' -Context 'nativeRuntime').Value
$nativeMachine = (Get-ExactProperty -Object $nativeRuntime -Name 'machine' -Context 'nativeRuntime').Value
$nativeOptionalMagic = (Get-ExactProperty -Object $nativeRuntime -Name 'optionalMagic' -Context 'nativeRuntime').Value
$nativeExports = (Get-ExactProperty -Object $nativeRuntime -Name 'exports' -Context 'nativeRuntime').Value
$nativeImports = (Get-ExactProperty -Object $nativeRuntime -Name 'imports' -Context 'nativeRuntime').Value
if ($nativeRelativePath -isnot [string] -or $nativeRelativePath -cne $reviewedNativeRelativePath) {
    throw "nativeRuntime.relativePath must equal the fixed native path $reviewedNativeRelativePath."
}
if ($nativeSize -isnot [Int64] -or $nativeSize -ne $reviewedNativeSize) {
    throw "nativeRuntime.size must be the reviewed Int64 size $reviewedNativeSize."
}
if ($nativeSha256 -isnot [string] -or $nativeSha256 -cnotmatch '^[0-9A-F]{64}$') {
    throw 'nativeRuntime.sha256 must be 64 uppercase hexadecimal characters.'
}
if ($nativeSha256 -cne $reviewedNativeSha256) {
    throw 'nativeRuntime.sha256 must equal the reviewed native SHA-256.'
}
if ($nativeMachine -isnot [string] -or $nativeMachine -cne $reviewedNativeMachine) {
    throw "nativeRuntime.machine must equal $reviewedNativeMachine."
}
if ($nativeOptionalMagic -isnot [string] -or $nativeOptionalMagic -cne $reviewedNativeOptionalMagic) {
    throw "nativeRuntime.optionalMagic must equal $reviewedNativeOptionalMagic."
}
Assert-ExactStringArray -Actual $nativeExports -Expected $reviewedNativeExports -Context 'nativeRuntime.exports'
Assert-ExactStringArray -Actual $nativeImports -Expected $reviewedNativeImports -Context 'nativeRuntime.imports'

$nativeDllPath = [IO.Path]::GetFullPath((Join-Path $repositoryRoot $reviewedNativeRelativePath))
if (-not (Test-Path -LiteralPath $nativeDllPath -PathType Leaf)) {
    throw "Native runtime DLL is missing: $nativeDllPath"
}
$nativeDllItem = Get-Item -LiteralPath $nativeDllPath -Force
if ($nativeDllItem.PSIsContainer -or
    ($nativeDllItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "Native runtime DLL must be a plain non-reparse leaf: $nativeDllPath"
}
Assert-RepositoryDeliverableEntries `
    -Root $repositoryRoot `
    -AllowedNativeDllRelativePath $reviewedNativeRelativePath `
    -NativeStageRelativeDirectory $reviewedNativeStageDirectory
$nativeVerifierPath = Join-Path $PSScriptRoot 'verify-native-binary.ps1'
if (-not (Test-Path -LiteralPath $nativeVerifierPath -PathType Leaf)) {
    throw "Native binary verifier is missing: $nativeVerifierPath"
}
$expectedNativeVerifierLines = [string[]]@(
    "NATIVE_BINARY_SIZE=$reviewedNativeSize",
    "NATIVE_BINARY_SHA256=$reviewedNativeSha256",
    "NATIVE_BINARY_MACHINE=$reviewedNativeMachine",
    "NATIVE_BINARY_OPTIONAL_MAGIC=$reviewedNativeOptionalMagic",
    "NATIVE_BINARY_EXPORTS=$($reviewedNativeExports -join ',')",
    "NATIVE_BINARY_IMPORTS=$($reviewedNativeImports -join ',')"
)
[void](Invoke-WithNativeRuntimeReadLock `
    -Path $nativeDllPath `
    -ExpectedSize $reviewedNativeSize `
    -Action {
        param($nativeReadLock, $nativeEvidence)
        if ($nativeEvidence.Sha256 -cne $reviewedNativeSha256) {
            throw "Native runtime DLL SHA-256 mismatch: expected $reviewedNativeSha256, found $($nativeEvidence.Sha256)."
        }
        Invoke-NativeRuntimeVerifier `
            -VerifierPath $nativeVerifierPath `
            -StagedPath $nativeDllPath `
            -ExpectedSha256 $reviewedNativeSha256 `
            -ExpectedLines $expectedNativeVerifierLines `
            -WorkingDirectory $repositoryRoot
        if ($nativeReadLock.Length -ne $reviewedNativeSize) {
            throw 'Native runtime DLL length changed while the verifier subprocess was running.'
        }
    })

if ($NativeArtifactContractOnly) {
    Write-Host 'PASS: native artifact contract only.'
    return
}

if (-not (Test-Path -LiteralPath $patchPath -PathType Leaf)) {
    throw "PalSchema patch is missing: $patchPath"
}

$patch = Read-JsonDocument -Path $patchPath -AllowComments
$className = [string]$contract.class
Assert-ExactProperties -Object $patch -Expected @($className) -Context 'Patch root'

$classPatch = $patch.PSObject.Properties[$className].Value
$scalarNames = @(Get-PropertyNames -Object $contract.settings)
$collisionProperty = [string]$contract.collisionScale.property
$expectedClassProperties = @($scalarNames + $collisionProperty)
Assert-ExactProperties -Object $classPatch -Expected $expectedClassProperties -Context $className

foreach ($name in $scalarNames) {
    $actualValue = $classPatch.PSObject.Properties[$name].Value
    $expectedValue = $contract.settings.PSObject.Properties[$name].Value.value
    Assert-NumericEqual -Actual $actualValue -Expected $expectedValue -Context "$className.$name"

    if ($contract.settings.PSObject.Properties[$name].Value.type -eq 'IntProperty' -and [decimal]$actualValue % 1 -ne 0) {
        throw "$className.$name must be an integer."
    }
}

$mapEntries = @($classPatch.PSObject.Properties[$collisionProperty].Value)
$expectedKeys = @(Get-PropertyNames -Object $contract.collisionScale.keys)
if ($mapEntries.Count -ne $expectedKeys.Count) {
    throw "$className.$collisionProperty must contain exactly $($expectedKeys.Count) entries; found $($mapEntries.Count)."
}

$seenKeys = @{}
foreach ($entry in $mapEntries) {
    Assert-ExactProperties -Object $entry -Expected @('Key', 'Value') -Context "$collisionProperty entry"
    $key = [string]$entry.Key
    if ($key -notin $expectedKeys) {
        throw "$collisionProperty contains unexpected key '$key'."
    }
    if ($seenKeys.ContainsKey($key)) {
        throw "$collisionProperty contains duplicate key '$key'."
    }
    $seenKeys[$key] = $true

    Assert-ExactProperties -Object $entry.Value -Expected @('X', 'Y', 'Z') -Context "$collisionProperty[$key]"
    foreach ($axis in @('X', 'Y', 'Z')) {
        $axisValue = $entry.Value.PSObject.Properties[$axis].Value
        Assert-NumericEqual -Actual $axisValue -Expected $contract.collisionScale.value -Context "$collisionProperty[$key].$axis"
        if ([decimal]$axisValue -le 0 -or [decimal]$axisValue -gt 1) {
            throw "$collisionProperty[$key].$axis must be in (0, 1]; found $axisValue."
        }
    }
}

$probeRoot = Join-Path $repositoryRoot 'src\Probe\FreeBuildProbe'
$probeMarkerPath = Join-Path $probeRoot 'enabled.txt'
$probeScriptPath = Join-Path $probeRoot 'Scripts\main.lua'
foreach ($requiredProbeFile in @($probeMarkerPath, $probeScriptPath)) {
    if (-not (Test-Path -LiteralPath $requiredProbeFile -PathType Leaf)) {
        throw "Required probe file is missing: $requiredProbeFile"
    }
}

$markerContent = Get-Content -LiteralPath $probeMarkerPath -Raw
if (-not [string]::IsNullOrWhiteSpace($markerContent)) {
    throw 'FreeBuildProbe/enabled.txt must contain only whitespace.'
}

$probeScript = Get-Content -LiteralPath $probeScriptPath -Raw
Assert-ProbeNativeLoaderContract -ProbeScript $probeScript
$runtimeExperiment = $contract.runtimeExperiment
Assert-ExactProperties -Object $runtimeExperiment -Expected @(
    'class',
    'objectPath',
    'property',
    'default',
    'value',
    'clientGateHookPath',
    'buildActionHookPath',
    'buildRequestHookPath',
    'warningHookPath',
    'authorityResultHookPath',
    'buildCompleteHookPath',
    'buildDisposeHookPath',
    'clientGateOverride',
    'resultCodes'
) -Context 'runtimeExperiment'
Assert-ExactProperties -Object $runtimeExperiment.clientGateOverride -Expected @(
    'from',
    'to'
) -Context 'runtimeExperiment.clientGateOverride'
Assert-ExactProperties -Object $runtimeExperiment.resultCodes -Expected @(
    'None',
    'FailLackSupportedLevel',
    'FailNotConnectToOther',
    'Success'
) -Context 'runtimeExperiment.resultCodes'
if ($runtimeExperiment.default -ne $false -or $runtimeExperiment.value -ne $true) {
    throw 'The support experiment must document a false -> true boolean transition.'
}
Assert-NumericEqual -Actual $runtimeExperiment.resultCodes.None -Expected 0 -Context 'None result code'
Assert-NumericEqual -Actual $runtimeExperiment.resultCodes.FailLackSupportedLevel -Expected 25 -Context 'FailLackSupportedLevel result code'
Assert-NumericEqual -Actual $runtimeExperiment.resultCodes.FailNotConnectToOther -Expected 26 -Context 'FailNotConnectToOther result code'
Assert-NumericEqual -Actual $runtimeExperiment.resultCodes.Success -Expected 60 -Context 'Success result code'
Assert-NumericEqual -Actual $runtimeExperiment.clientGateOverride.from -Expected 25 -Context 'client gate source result'
Assert-NumericEqual -Actual $runtimeExperiment.clientGateOverride.to -Expected 60 -Context 'client gate replacement result'

$requiredProbeFragments = @(
    '[FreeBuildProbe]',
    'FindObject(',
    'Default__BP_PalGameSetting_C',
    'EObjectFlags.RF_ClassDefaultObject',
    [string]$runtimeExperiment.objectPath,
    [string]$runtimeExperiment.property,
    [string]$runtimeExperiment.clientGateHookPath,
    [string]$runtimeExperiment.buildActionHookPath,
    [string]$runtimeExperiment.buildRequestHookPath,
    [string]$runtimeExperiment.warningHookPath,
    [string]$runtimeExperiment.authorityResultHookPath,
    [string]$runtimeExperiment.buildCompleteHookPath,
    [string]$runtimeExperiment.buildDisposeHookPath,
    'StaticFindObject(',
    'RegisterHook(',
    'SUPPORT_OVERRIDE before=',
    'STATUS=SUPPORT_OVERRIDE_ACTIVE',
    'CLIENT_GATE observed=',
    'CLIENT_GATE original=',
    'BUILD_ACTION result=',
    'BUILD_REQUEST count=',
    'INSTALL_RESULT code=',
    'AUTH_BUILD_RESULT code=',
    'AUTH_CALLBACK_ENTER raw_type=',
    'BUILD_COMPLETE_ENTER count=',
    'BUILD_DISPOSE_ENTER count=',
    'ExecuteWithDelay(',
    'ExecuteInGameThread(',
    'STATUS=READY_FOR_BUILD_TEST',
    'STATUS=PARTIAL',
    'STATUS=FAILED_TO_FIND_GAME_SETTING'
)
foreach ($fragment in $requiredProbeFragments) {
    if (-not $probeScript.Contains($fragment)) {
        throw "Probe is missing required fragment: $fragment"
    }
}

# This UE4SS package's overload is FindObject(Class, Name, RequiredFlags,
# BannedFlags). Reversing these two arguments silently bans the CDO we need.
$cdoFindPattern = '(?s)FindObject\s*\(\s*(?:"BP_PalGameSetting_C"|nil)\s*,\s*objectName\s*,\s*EObjectFlags\.RF_ClassDefaultObject\s*,\s*EObjectFlags\.RF_NoFlags\s*\)'
$cdoFindMatches = [regex]::Matches($probeScript, $cdoFindPattern)
if ($cdoFindMatches.Count -ne 2) {
    throw "Both game-setting lookups must require RF_ClassDefaultObject and ban RF_NoFlags; found $($cdoFindMatches.Count) compliant calls."
}

$approvedRuntimeWritePattern = '(?m)^\s*debugSetting\s*\.\s*bInfiniteBuildObjectSupportAbility\s*=\s*true\s*$'
$approvedRuntimeWrites = [regex]::Matches($probeScript, $approvedRuntimeWritePattern)
if ($approvedRuntimeWrites.Count -ne 1) {
    throw "Probe must contain exactly one approved support override write; found $($approvedRuntimeWrites.Count)."
}
$lackSupportConstantPattern = '(?m)^\s*local\s+LACK_SUPPORT_RESULT\s*=\s*25\s*$'
if ([regex]::Matches($probeScript, $lackSupportConstantPattern).Count -ne 1) {
    throw 'Probe must define FailLackSupportedLevel as exactly numeric result 25.'
}
$installableConstantPattern = '(?m)^\s*local\s+INSTALLABLE_RESULT\s*=\s*60\s*$'
if ([regex]::Matches($probeScript, $installableConstantPattern).Count -ne 1) {
    throw 'Probe must define the installable Success result as exactly numeric result 60.'
}
$probeScriptForGuardrails = [regex]::Replace(
    $probeScript,
    $approvedRuntimeWritePattern,
    '-- approved support override write removed for guardrail scan'
)

$hookCallMatches = [regex]::Matches($probeScript, '\bRegisterHook\s*\(')
if ($hookCallMatches.Count -ne 7) {
    throw "Probe must register one targeted client-gate override plus six diagnostic hooks; found $($hookCallMatches.Count)."
}
if ($probeScript -notmatch 'RegisterHook\s*\(\s*CLIENT_GATE_HOOK_PATH\s*,\s*onNativeReturnPre\s*,\s*onClientGateResult\s*\)') {
    throw 'Probe client-gate hook must use explicit native pre/post callbacks.'
}
if ($probeScript -notmatch 'RegisterHook\s*\(\s*BUILD_ACTION_HOOK_PATH\s*,\s*onNativeReturnPre\s*,\s*onBuildActionResult\s*\)') {
    throw 'Probe build-action diagnostic must use explicit native pre/post callbacks.'
}
if ($probeScript -notmatch 'RegisterHook\s*\(\s*BUILD_REQUEST_HOOK_PATH\s*,\s*onBuildRequest\s*\)') {
    throw 'Probe request diagnostic hook must target BUILD_REQUEST_HOOK_PATH with onBuildRequest.'
}
if ($probeScript -notmatch 'RegisterHook\s*\(\s*WARNING_HOOK_PATH\s*,\s*onWarningText\s*\)') {
    throw 'Probe diagnostic hook must target WARNING_HOOK_PATH with onWarningText.'
}
if ($probeScript -notmatch 'RegisterHook\s*\(\s*AUTHORITY_RESULT_HOOK_PATH\s*,\s*onAuthoritativeBuildResult\s*\)') {
    throw 'Probe authority hook must target AUTHORITY_RESULT_HOOK_PATH with onAuthoritativeBuildResult.'
}
if ($probeScript -notmatch 'RegisterHook\s*\(\s*BUILD_COMPLETE_HOOK_PATH\s*,\s*onBuildComplete\s*\)') {
    throw 'Probe build-complete diagnostic must target BUILD_COMPLETE_HOOK_PATH with onBuildComplete.'
}
if ($probeScript -notmatch 'RegisterHook\s*\(\s*BUILD_DISPOSE_HOOK_PATH\s*,\s*onBuildDispose\s*\)') {
    throw 'Probe build-dispose diagnostic must target BUILD_DISPOSE_HOOK_PATH with onBuildDispose.'
}
$clientGateBody = Get-LuaTopLevelFunctionBody -Script $probeScript -Name 'onClientGateResult'
$clientGateGuardedReturnPattern = '(?ms)^[ \t]{4}if[ \t]+actual[ \t]*==[ \t]*LACK_SUPPORT_RESULT[ \t]+then[ \t]*\r?\n(?:(?!^[ \t]{4}end[ \t]*\r?$).)*?^[ \t]{8}return[ \t]+INSTALLABLE_RESULT[ \t]*\r?$'
if ($clientGateBody -notmatch $clientGateGuardedReturnPattern) {
    throw 'Probe must keep its only client-gate return override inside the FailLackSupportedLevel branch.'
}
$clientGateReturnPattern = '(?m)^\s*return\s+INSTALLABLE_RESULT\s*$'
$clientGateReturns = [regex]::Matches($probeScript, $clientGateReturnPattern)
if ($clientGateReturns.Count -ne 1) {
    throw "Probe must contain exactly one client-gate return override; found $($clientGateReturns.Count)."
}
if ($clientGateBody -match '(?s)NOT_CONNECTED_RESULT.*?return\s+INSTALLABLE_RESULT') {
    throw 'Probe must not bypass FailNotConnectToOther before runtime evidence requires it.'
}
$valuedReturnPattern = '(?m)^[ \t]*return[ \t]+\S.*$'
$diagnosticCallbacks = @(
    'onNativeReturnPre',
    'onBuildActionResult',
    'onBuildRequest',
    'onWarningText',
    'onAuthoritativeBuildResult',
    'onBuildComplete',
    'onBuildDispose'
)
foreach ($callbackName in $diagnosticCallbacks) {
    $callbackBody = Get-LuaTopLevelFunctionBody -Script $probeScript -Name $callbackName
    if ($callbackBody -match $valuedReturnPattern) {
        throw "Probe diagnostic callbacks must not return values; '$callbackName' contains '$($Matches[0].Trim())'."
    }
}

# Defense-in-depth guardrails for this fixed, reviewed probe. This is intentionally
# not presented as a general Lua sandbox; every probe change still requires review.
$unsafeProbePatterns = [ordered]@{
    'FindAllOf cannot return CDOs' = '\bFindAllOf\s*\('
    'LoopAsync is unsafe for this probe' = '\bLoopAsync\s*\('
    'Unapproved mutation and object-construction APIs are outside scope' = '\b(?:SetPropertyValue|StaticConstructObject|LoadAsset|NotifyOnNewObject|RegisterCustomProperty|RegisterConsoleCommandHandler|rawset)\b'
    'Dynamic code loading is outside scope' = '\b(?:require|dofile|loadfile|load)\s*\('
    'Debug library access is outside scope' = '\bdebug\s*[\.:]'
    'Process execution is outside scope' = '\b(?:CreateProcess|ShellExecute|WinExec)\b'
    'Filesystem writes are outside scope' = '\b(?:WriteFile|DeleteFile|MoveFile|CopyFile)\b'
    'IgnoreInstallErrors is a disproven control and must not be mutated' = '\bIgnoreInstallErrors\b'
    'Direct runtime-object property assignment writes state' = '(?m)\b(?:object|debugSetting|collisionMap|vector|parameter)\s*\.\s*[A-Za-z_]\w*\s*=(?!=)'
    'Direct runtime-object index assignment writes state' = '(?m)\b(?:object|debugSetting|collisionMap|vector|parameter)\s*\[[^\]\r\n]+\]\s*=(?!=)'
    'Absolute game asset paths are intentionally avoided' = '["'']\/Game\/'
}
foreach ($entry in $unsafeProbePatterns.GetEnumerator()) {
    if ($probeScriptForGuardrails -match $entry.Value) {
        throw "Unsafe probe primitive detected ($($entry.Key)): $($Matches[0])"
    }
}

$nativeSourcePath = Join-Path $repositoryRoot 'native\FreeBuildNativeSupport\src\FreeBuildNative.cpp'
if (-not (Test-Path -LiteralPath $nativeSourcePath -PathType Leaf)) {
    throw "Native mod source is missing: $nativeSourcePath"
}

$nativeSource = Get-Content -LiteralPath $nativeSourcePath -Raw
$nativeViews = Get-CppTokenViews -Text $nativeSource -Context 'Native mod source'
$nativeCode = $nativeViews.Code
$nativeStrings = [string]::Join("`n", $nativeViews.Strings)
$requiredNativeStringFragments = @(
    '[FreeBuildNativeSupport]',
    '2FF94A03BC777661BE100249B4940242F70661D890C6B8F8ACA4D6DCE79EE5A5',
    'FreeBuildNative.status.log',
    'NATIVE_STATUS=HOOK_ACTIVE',
    'NATIVE_STATUS=UNSUPPORTED_BUILD',
    'NATIVE_STATUS=PIN_FAILED',
    'NATIVE_STATUS=HOOK_FAILED',
    'NATIVE_GATE original=25 override=60 count=',
    'NATIVE_AUTH_OVERLAP before=',
    'NATIVE_AUTH_FINAL result=',
    'NATIVE_CONNECTIVITY original=0 override=1 count=',
    'NATIVE_WARNING=TARGET_CACHE_FLUSH_FAILED'
)
foreach ($fragment in $requiredNativeStringFragments) {
    if (-not $nativeStrings.Contains($fragment)) {
        throw "Native mod source is missing required string literal: $fragment"
    }
}

$nativeViews = Assert-StrictCppDialect `
    -Text $nativeSource `
    -Context 'Native mod source' `
    -AllowedIncludes @(
        'FreeBuildNativeSupport/BuildContract.hpp',
        'FreeBuildNativeSupport/InstallSequence.hpp',
        'FreeBuildNativeSupport/ResultPolicy.hpp',
        'safetyhook/inline_hook.hpp',
        'safetyhook/mid_hook.hpp',
        'Windows.h',
        'Psapi.h',
        'algorithm',
        'array',
        'atomic',
        'charconv',
        'cstddef',
        'cstdint',
        'memory',
        'mutex',
        'span',
        'string',
        'string_view',
        'system_error',
        'utility',
        'vector'
    )
$nativeCode = $nativeViews.Code

$requiredNativeCodeFragments = @(
    '0x2DE7370',
    '0x2BD327F',
    '0x3046CF9',
    '0x30472DD',
    '0x30A2938',
    'GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS',
    'GET_MODULE_HANDLE_EX_FLAG_PIN',
    'safetyhook::InlineHook::create',
    'safetyhook::InlineHook::StartDisabled',
    'safetyhook::MidHook::create',
    'safetyhook::MidHook::StartDisabled',
    'Sha256File(',
    'ValidateLoadedImage(',
    'GetFileSizeEx(',
    'K32GetModuleInformation(',
    'FlushInstructionCache(',
    'SRWLOCK_INIT',
    'CREATE_ALWAYS',
    'FILE_APPEND_DATA',
    'moduleAddressAnchor',
    'hooksArmed.store(true, std::memory_order_release)',
    'candidate_.release()',
    'authorityOverlapCandidate_.release()',
    'authorityFinalResultCandidate_.release()',
    'connectivitySupportCandidate_.release()'
)
foreach ($fragment in $requiredNativeCodeFragments) {
    if (-not $nativeCode.Contains($fragment)) {
        throw "Native mod source is missing required code fragment: $fragment"
    }
}

$cLinkageMatches = [regex]::Matches(
    $nativeViews.MarkedCode,
    '(?s)\bextern\s+@\{S:(?<Index>\d+)\}@\s+__declspec\s*\(\s*dllexport\s*\)\s*int\s+__cdecl\s+luaopen_FreeBuildNative\s*\(\s*lua_State\s*\*\s*\)\s*noexcept\s*\{'
)
if ($cLinkageMatches.Count -ne 1) {
    throw "Native mod source must contain exactly one explicit C-linkage exported initializer; found $($cLinkageMatches.Count)."
}
$linkageStringIndex = [int]$cLinkageMatches[0].Groups['Index'].Value
if ($linkageStringIndex -lt 0 -or
    $linkageStringIndex -ge $nativeViews.Strings.Count -or
    $nativeViews.Strings[$linkageStringIndex] -cne 'C' -or
    $nativeViews.LiteralPrefixes[$linkageStringIndex] -cne '"') {
    throw 'Native exported initializer must use the exact extern "C" language linkage.'
}

$initializerRegion = Get-CppFunctionRegion `
    -Code $nativeCode `
    -SignaturePattern '(?s)extern\s+__declspec\s*\(\s*dllexport\s*\)\s*int\s+__cdecl\s+luaopen_FreeBuildNative\s*\(\s*lua_State\s*\*\s*\)\s*noexcept\s*\{' `
    -Context 'Native exported initializer'
$normalizedInitializer = [regex]::Replace($initializerRegion.Body, '\s+', '')
$expectedInitializer = @'
staticstd::once_flagonce;
staticstd::atomic<bool>callOnceFailed=false;
AcquireSRWLockExclusive(&statusLogLock);
if(!callOnceFailed.load(std::memory_order_acquire))
{
try
{
std::call_once(once,[]{
try
{
InitializeNativeSupport();
}
catch(...)
{
StoreTerminalFailure();
}
});
}
catch(...)
{
callOnceFailed.store(true,std::memory_order_release);
StoreTerminalFailure();
}
}
ReplayStatusLogLocked();
ReleaseSRWLockExclusive(&statusLogLock);
return0;
'@
$expectedInitializer = [regex]::Replace($expectedInitializer, '\s+', '')
if ($normalizedInitializer -cne $expectedInitializer) {
    throw 'Native exported initializer must keep the exact call_once, catch-all, status replay, and zero-return contract.'
}

$hookedRegion = Get-CppFunctionRegion `
    -Code $nativeCode `
    -SignaturePattern '\bstd::uint8_t\s+__fastcall\s+HookedInstallCheck\s*\(\s*void\s*\*\s*checker\s*\)\s*noexcept\s*\{' `
    -Context 'Native HookedInstallCheck'
$normalizedHooked = [regex]::Replace($hookedRegion.Body, '\s+', '')
$expectedHooked = @'
const auto originalFunction = originalInstallCheck.load(std::memory_order_acquire);
if (originalFunction == nullptr)
{
return FreeBuild::LackSupport;
}
const auto original = originalFunction(checker);
if (!hooksArmed.load(std::memory_order_acquire))
{
return original;
}
const auto translated = FreeBuild::TranslateInstallResult(original);
if (original == FreeBuild::LackSupport)
{
const auto count = conversionCount.fetch_add(1, std::memory_order_relaxed) + 1;
if (FreeBuild::ShouldLogConversionCount(count))
{
LogGateConversion(count);
}
}
return translated;
'@
$expectedHooked = [regex]::Replace($expectedHooked, '\s+', '')
if ($normalizedHooked -cne $expectedHooked) {
    throw 'HookedInstallCheck must acquire-load, call the original once, translate that result once, and log only lack-support conversions.'
}

$moduleAnchorDeclarations = [regex]::Matches(
    $nativeCode,
    '(?m)^\s*constinit\s+std::byte\s+moduleAddressAnchor\s*\{\s*\}\s*;\s*$'
)
if ($moduleAnchorDeclarations.Count -ne 1) {
    throw "Production ModuleAddress must use exactly one reviewed constinit moduleAddressAnchor declaration; found $($moduleAnchorDeclarations.Count)."
}

$productionFunctionContracts = @(
    [pscustomobject]@{
        Name = 'LogAuthorityOverlap'
        Pattern = '\bvoid\s+LogAuthorityOverlap\s*\(\s*bool\s+before\s*,\s*std::uint64_t\s+count\s*\)\s*noexcept\s*\{'
        Hash = 'B383076C377B4E01B3F2B9B4B1D6A85D39D1892374CCC6E893EA40DB1E4FA068'
    },
    [pscustomobject]@{
        Name = 'LogAuthorityFinalResult'
        Pattern = '\bvoid\s+LogAuthorityFinalResult\s*\(\s*std::uint8_t\s+result\s*,\s*std::uint64_t\s+count\s*\)\s*noexcept\s*\{'
        Hash = '61330B8C194126B9704F302152F894C002901E96EFC372ECC1EE623AB2507516'
    },
    [pscustomobject]@{
        Name = 'LogConnectivitySupportConversion'
        Pattern = '\bvoid\s+LogConnectivitySupportConversion\s*\(\s*std::uint64_t\s+count\s*\)\s*noexcept\s*\{'
        Hash = 'B806FAC664EAB8D8C429C283FF9201A770C66DC2490D13BB1F06818B213EBAA0'
    },
    [pscustomobject]@{
        Name = 'SuppressAuthorityOverlap'
        Pattern = '\bvoid\s+SuppressAuthorityOverlap\s*\(\s*safetyhook::Context\s*&\s*context\s*\)\s*noexcept\s*\{'
        Hash = '196C2940C35ECA4885811B7242D8068CB895C2AFB3C6957CC99B11D41F7AE1D0'
    },
    [pscustomobject]@{
        Name = 'ObserveAuthorityFinalResult'
        Pattern = '\bvoid\s+ObserveAuthorityFinalResult\s*\(\s*safetyhook::Context\s*&\s*context\s*\)\s*noexcept\s*\{'
        Hash = 'F8E67A6EA0A99BBC04ED159670E48D3ED7579E3A67A5648852D3A935AA6ED73F'
    },
    [pscustomobject]@{
        Name = 'RaiseConnectivitySupportLevel'
        Pattern = '\bvoid\s+RaiseConnectivitySupportLevel\s*\(\s*safetyhook::Context\s*&\s*context\s*\)\s*noexcept\s*\{'
        Hash = '9951D081342ECBFBAEEF02AF09D80F7BB01A3CA1300CF8C6523860FDF8ABA726'
    },
    [pscustomobject]@{
        Name = 'ModuleAddress'
        Pattern = '\[\[nodiscard\]\]\s+LPCWSTR\s+ModuleAddress\s*\(\s*\)\s*noexcept\s*\{'
        Hash = '8FB09ACC8BA7FC5C1FA5302CD7C7AF7ABF7BAFE236D9B4256D045BA26280CEBF'
    },
    [pscustomobject]@{
        Name = 'Validate'
        Pattern = '\[\[nodiscard\]\]\s+bool\s+Validate\s*\(\s*\)\s*noexcept\s*\{'
        Hash = 'C7889F6F1D5B948AF3CEA2BA538B8B50A8E6B408992E3ADFF40D3E6B50A85939'
    },
    [pscustomobject]@{
        Name = 'Pin'
        Pattern = '\[\[nodiscard\]\]\s+bool\s+Pin\s*\(\s*\)\s*noexcept\s*\{'
        Hash = 'E41E1D020B01BC50063F036964514B4FCFB7E2BCC2FAF37F8F28E86E29679B9F'
    },
    [pscustomobject]@{
        Name = 'CreateDisabledHook'
        Pattern = '\[\[nodiscard\]\]\s+bool\s+CreateDisabledHook\s*\(\s*\)\s*noexcept\s*\{'
        Hash = 'E7E831E545CA7913BF42023D2F8E3EF8051E04608F112C392A3C65D316B28626'
    },
    [pscustomobject]@{
        Name = 'PrepareTrampoline'
        Pattern = '\[\[nodiscard\]\]\s+bool\s+PrepareTrampoline\s*\(\s*\)\s*noexcept\s*\{'
        Hash = 'AB3D817628998985EF485F6B4786E08FAA949366053CDEA8F56CEA083BABD9C0'
    },
    [pscustomobject]@{
        Name = 'PublishOriginal'
        Pattern = '\[\[nodiscard\]\]\s+bool\s+PublishOriginal\s*\(\s*\)\s*noexcept\s*\{'
        Hash = '9ED4EBB9E4A2A09495C137A6D333BAE76E686540BA354B84F2ABBFA67D7FC26B'
    },
    [pscustomobject]@{
        Name = 'EnableHook'
        Pattern = '\[\[nodiscard\]\]\s+bool\s+EnableHook\s*\(\s*\)\s*noexcept\s*\{'
        Hash = 'C9368A549931B4401CD09E5D3A1782CCB78F6411B4571340CAD7FF3DB49161C1'
    },
    [pscustomobject]@{
        Name = 'ClearOriginal'
        Pattern = '\bvoid\s+ClearOriginal\s*\(\s*\)\s*noexcept\s*\{'
        Hash = 'AD8C6D644CDFFE6FF45C7ED028085A757CD9D07F70D6AC70A3E63FC01640F872'
    },
    [pscustomobject]@{
        Name = 'DiscardHook'
        Pattern = '\bvoid\s+DiscardHook\s*\(\s*\)\s*noexcept\s*\{'
        Hash = '4E99DD76CBB1A2662AC63DA7131617E5A6C4FF8A5A428F1ED818AC2416CBFC71'
    },
    [pscustomobject]@{
        Name = 'CommitActiveHook'
        Pattern = '\bvoid\s+CommitActiveHook\s*\(\s*\)\s*noexcept\s*\{'
        Hash = '83F96CAA0997C88F9434AE9868103BA507ED44AD06BDFDA63395EFC191774A26'
    },
    [pscustomobject]@{
        Name = 'InitializeNativeSupport'
        Pattern = '\bvoid\s+InitializeNativeSupport\s*\(\s*\)\s*\{'
        Hash = '66F41354564F201FDF0DA47C1592141C636573E7536A7744175D70184EC122A6'
    }
)
foreach ($contractFunction in $productionFunctionContracts) {
    $actualHash = Get-NormalizedCppFunctionHash `
        -Code $nativeCode `
        -SignaturePattern $contractFunction.Pattern `
        -Context "Production $($contractFunction.Name)"
    if ($actualHash -cne $contractFunction.Hash) {
        throw "Production $($contractFunction.Name) must match its exact reviewed executable-body contract."
    }
}
$installationClassHash = Get-NormalizedCppFunctionHash `
    -Code $nativeCode `
    -SignaturePattern '\bclass\s+InstallationOperations\s*\{' `
    -Context 'Production InstallationOperations class'
if ($installationClassHash -cne '1EC69BB2EFC58B501E2A8B3CC95696F2FBECDCDBB40F350EFC5930192B209CF2') {
    throw 'Production InstallationOperations class must match its exact reviewed executable-body contract.'
}

$resultPolicyPath = Join-Path $repositoryRoot 'native\FreeBuildNativeSupport\include\FreeBuildNativeSupport\ResultPolicy.hpp'
if (-not (Test-Path -LiteralPath $resultPolicyPath -PathType Leaf)) {
    throw "Native result policy is missing: $resultPolicyPath"
}
$resultPolicySource = Get-Content -LiteralPath $resultPolicyPath -Raw
$resultPolicyViews = Assert-StrictCppDialect `
    -Text $resultPolicySource `
    -Context 'Native result policy' `
    -AllowedIncludes @('cstdint') `
    -RequirePragmaOnce
$resultPolicyCode = $resultPolicyViews.Code
foreach ($fragment in @(
    'inline constexpr std::uint8_t LackSupport = 25;',
    'inline constexpr std::uint8_t Success = 60;'
)) {
    if (-not $resultPolicyCode.Contains($fragment)) {
        throw "Native result policy is missing exact reviewed code: $fragment"
    }
}
$resultPolicyContracts = @(
    [pscustomobject]@{
        Name = 'TranslateInstallResult'
        Pattern = '\[\[nodiscard\]\]\s+constexpr\s+std::uint8_t\s+TranslateInstallResult\s*\(\s*std::uint8_t\s+value\s*\)\s*noexcept\s*\{'
        Hash = 'B82B80D7F09F17B688C84883AF8FAE0BA6D14402DDB5E0E7F983A3D51D1C45F0'
    },
    [pscustomobject]@{
        Name = 'ClearAuthorityOverlapBoolean'
        Pattern = '\[\[nodiscard\]\]\s+constexpr\s+std::uintptr_t\s+ClearAuthorityOverlapBoolean\s*\(\s*std::uintptr_t\s+value\s*\)\s*noexcept\s*\{'
        Hash = '82019659C8DE046FFF9806774B76E7F9C26A56195E678DE7E22227A71A283C9D'
    },
    [pscustomobject]@{
        Name = 'RaiseZeroConnectivitySupportLevel'
        Pattern = '\[\[nodiscard\]\]\s+constexpr\s+std::uintptr_t\s+RaiseZeroConnectivitySupportLevel\s*\(\s*std::uintptr_t\s+value\s*\)\s*noexcept\s*\{'
        Hash = '3D502662EE1C8219C8AFDA75D4C7E14FABB256E7472E75D9B78464E082CD04DB'
    }
)
foreach ($resultPolicyContract in $resultPolicyContracts) {
    $actualHash = Get-NormalizedCppFunctionHash `
        -Code $resultPolicyCode `
        -SignaturePattern $resultPolicyContract.Pattern `
        -Context "Result policy $($resultPolicyContract.Name)"
    if ($actualHash -cne $resultPolicyContract.Hash) {
        throw "Result policy $($resultPolicyContract.Name) must match its exact reviewed executable-body contract."
    }
}

$translateCalls = [regex]::Matches($hookedRegion.Body, '\bTranslateInstallResult\s*\(')
$guardedTranslateCalls = [regex]::Matches($hookedRegion.Body, '\bTranslateInstallResult\s*\(\s*original\s*\)')
if ($translateCalls.Count -ne 1 -or $guardedTranslateCalls.Count -ne 1) {
    throw "Native detour must call TranslateInstallResult(original) exactly once; found $($translateCalls.Count) total and $($guardedTranslateCalls.Count) compliant calls."
}

$originalCalls = [regex]::Matches($hookedRegion.Body, '\boriginalFunction\s*\(\s*checker\s*\)')
if ($originalCalls.Count -ne 1) {
    throw "Native detour must call the original trampoline exactly once; found $($originalCalls.Count)."
}
if ($hookedRegion.Body -notmatch '(?s)originalInstallCheck\.load\s*\(\s*std::memory_order_acquire\s*\).*?originalFunction\s*\(\s*checker\s*\).*?TranslateInstallResult\s*\(\s*original\s*\)') {
    throw 'Native detour must acquire-load, call the original once, then translate that exact result.'
}
if ($nativeCode -notmatch '(?s)originalInstallCheck\.store\s*\(\s*original\s*,\s*std::memory_order_release\s*\).*?EnableHook') {
    throw 'Native trampoline must be release-published before the hook is enabled.'
}
if ($nativeCode -notmatch '(?s)GetModuleHandleExW\s*\(\s*GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS\s*\|\s*GET_MODULE_HANDLE_EX_FLAG_PIN\s*,\s*ModuleAddress\(\)') {
    throw 'Native helper must PIN its data-anchor module with FROM_ADDRESS before hook creation.'
}
if ($nativeCode -notmatch '(?s)CreateFileW\s*\(\s*executablePath\.c_str\(\)\s*,\s*GENERIC_READ\s*\|\s*FILE_READ_ATTRIBUTES\s*,\s*FILE_SHARE_READ\s*,.*?GetFileSizeEx\s*\(.*?Sha256File\s*\(\s*executablePath\s*\)') {
    throw 'Native identity validation must hold a read-only, read-share guard across size and SHA checks.'
}

$forbiddenNativePatterns = [ordered]@{
    'Manual code-page protection is outside scope' = '\b(?:VirtualProtect|VirtualProtectEx|NtProtectVirtualMemory)\b'
    'Manual process-memory writes are outside scope' = '\b(?:WriteProcessMemory|NtWriteVirtualMemory)\b'
    'SafetyHook easy API hides construction errors' = '\b(?:safetyhook::)?create_inline\s*\('
    'Lua stack APIs are forbidden' = '\b(?:lua|luaL)_[A-Za-z]\w*\s*\('
    'UE4SS entry points are forbidden' = '\b(?:start_mod|uninstall_mod|UE4SS)\b'
    'Manual module lifetime changes are forbidden' = '\b(?:FreeLibrary|LoadLibraryA|LoadLibraryW|LoadLibraryExA|LoadLibraryExW)\s*\('
    'DllMain must not install or initialize the hook' = '\bDllMain\b'
    'Result 26 must not be transformed' = '(?i)\b(?:case\s+26|(?:original|result|value)\s*==\s*26|26\s*==\s*(?:original|result|value))\b'
    'Result 28 must not be transformed' = '(?i)\b(?:case\s+28|(?:original|result|value)\s*==\s*28|28\s*==\s*(?:original|result|value))\b'
    'Result 58 must not be transformed' = '(?i)\b(?:case\s+58|(?:original|result|value)\s*==\s*58|58\s*==\s*(?:original|result|value))\b'
}
foreach ($entry in $forbiddenNativePatterns.GetEnumerator()) {
    if ($nativeCode -match $entry.Value) {
        throw "Unsafe native primitive detected ($($entry.Key)): $($Matches[0])"
    }
}

$nativeSequencePath = Join-Path $repositoryRoot 'native\FreeBuildNativeSupport\include\FreeBuildNativeSupport\InstallSequence.hpp'
$nativeSequenceTestPath = Join-Path $repositoryRoot 'native\FreeBuildNativeSupport\tests\InstallSequenceTests.cpp'
$nativeCmakePath = Join-Path $repositoryRoot 'native\FreeBuildNativeSupport\CMakeLists.txt'
foreach ($requiredNativeFile in @($nativeSequencePath, $nativeSequenceTestPath, $nativeCmakePath)) {
    if (-not (Test-Path -LiteralPath $requiredNativeFile -PathType Leaf)) {
        throw "Required native contract file is missing: $requiredNativeFile"
    }
}

$nativeSequence = Get-Content -LiteralPath $nativeSequencePath -Raw
$nativeSequenceViews = Assert-StrictCppDialect `
    -Text $nativeSequence `
    -Context 'Native install sequence' `
    -AllowedIncludes @('concepts', 'cstdint') `
    -RequirePragmaOnce
$nativeSequenceCode = $nativeSequenceViews.Code
$requiredSequenceFragments = @(
    'NativeStatus::UnsupportedBuild',
    'NativeStatus::PinFailed',
    'NativeStatus::HookFailed',
    'NativeStatus::HookActive',
    'operations.Validate()',
    'operations.Pin()',
    'operations.CreateDisabledHook()',
    'operations.PrepareTrampoline()',
    'operations.PublishOriginal()',
    'operations.EnableHook()',
    'operations.ClearOriginal()',
    'operations.DiscardHook()',
    'operations.CommitActiveHook()',
    'ShouldLogDiagnosticCount'
)
foreach ($fragment in $requiredSequenceFragments) {
    if (-not $nativeSequenceCode.Contains($fragment)) {
        throw "Native install sequence is missing required fragment: $fragment"
    }
}

$runSequenceRegion = Get-CppFunctionRegion `
    -Code $nativeSequenceCode `
    -SignaturePattern '\bNativeStatus\s+RunInstallSequence\s*\(\s*Operations\s*&\s*operations\s*\)\s*noexcept\s*\{' `
    -Context 'Native RunInstallSequence'
$normalizedRunSequence = [regex]::Replace($runSequenceRegion.Body, '\s+', '')
$expectedRunSequence = @'
if (!operations.Validate())
{
return NativeStatus::UnsupportedBuild;
}
if (!operations.Pin())
{
return NativeStatus::PinFailed;
}
if (!operations.CreateDisabledHook())
{
return NativeStatus::HookFailed;
}
if (!operations.PrepareTrampoline())
{
operations.DiscardHook();
return NativeStatus::HookFailed;
}
if (!operations.PublishOriginal())
{
operations.DiscardHook();
return NativeStatus::HookFailed;
}
if (!operations.EnableHook())
{
operations.ClearOriginal();
operations.DiscardHook();
return NativeStatus::HookFailed;
}
operations.CommitActiveHook();
return NativeStatus::HookActive;
'@
$expectedRunSequence = [regex]::Replace($expectedRunSequence, '\s+', '')
if ($normalizedRunSequence -cne $expectedRunSequence) {
    throw 'RunInstallSequence must keep the exact validated PIN, disabled-hook, publication, enable, cleanup, and commit order.'
}

$requiredSequenceGates = [ordered]@{
    'validation gate' = '\bif\s*\(\s*!\s*operations\.Validate\s*\(\s*\)\s*\)'
    'PIN gate' = '\bif\s*\(\s*!\s*operations\.Pin\s*\(\s*\)\s*\)'
    'hook-factory gate' = '\bif\s*\(\s*!\s*operations\.CreateDisabledHook\s*\(\s*\)\s*\)'
    'trampoline-preparation gate' = '\bif\s*\(\s*!\s*operations\.PrepareTrampoline\s*\(\s*\)\s*\)'
    'original-publication gate' = '\bif\s*\(\s*!\s*operations\.PublishOriginal\s*\(\s*\)\s*\)'
    'hook-enable gate' = '\bif\s*\(\s*!\s*operations\.EnableHook\s*\(\s*\)\s*\)'
}
foreach ($gate in $requiredSequenceGates.GetEnumerator()) {
    $gateCount = [regex]::Matches($runSequenceRegion.Body, $gate.Value).Count
    if ($gateCount -ne 1) {
        throw "Native install sequence must contain exactly one executable $($gate.Key); found $gateCount."
    }
}

$nativeSequenceTests = Get-Content -LiteralPath $nativeSequenceTestPath -Raw
$nativeSequenceTestViews = Assert-StrictCppDialect `
    -Text $nativeSequenceTests `
    -Context 'Native install sequence tests' `
    -AllowedIncludes @(
        'FreeBuildNativeSupport/InstallSequence.hpp',
        'cstdlib',
        'initializer_list',
        'iostream',
        'string_view',
        'vector'
    )
$nativeSequenceTestCode = $nativeSequenceTestViews.Code
$testHelperContracts = @(
    [pscustomobject]@{
        Name = 'Fail'
        Pattern = '\[\[noreturn\]\]\s+void\s+Fail\s*\(\s*std::string_view\s+message\s*\)\s*\{'
        Hash = '6028830A10F4A8CE511CE5F62CA15565A4DB189ED21555C29D576F2ED9921642'
    },
    [pscustomobject]@{
        Name = 'Require'
        Pattern = '\bvoid\s+Require\s*\(\s*bool\s+condition\s*,\s*std::string_view\s+message\s*\)\s*\{'
        Hash = '27A80787F700008F94A64E4D50CE0DB512AEF16088EFD8E6CAC68A2F56524E3A'
    },
    [pscustomobject]@{
        Name = 'RequireCalls'
        Pattern = '\bvoid\s+RequireCalls\s*\(\s*const\s+FakeOperations\s*&\s*operations\s*,\s*std::initializer_list\s*<\s*std::string_view\s*>\s*expected\s*,\s*std::string_view\s+context\s*\)\s*\{'
        Hash = '2B54580D118C795D0A8B6F7C7B0536A4D95ECB28E05E7DD8486E4A119E15B893'
    }
)
foreach ($helperContract in $testHelperContracts) {
    $actualHash = Get-NormalizedCppFunctionHash `
        -Code $nativeSequenceTestCode `
        -SignaturePattern $helperContract.Pattern `
        -Context "Native test helper $($helperContract.Name)"
    if ($actualHash -cne $helperContract.Hash) {
        throw "Native test helper $($helperContract.Name) must match its exact reviewed executable-body contract."
    }
}
$requiredSequenceTestFragments = @(
    'FailurePoint::Validation',
    'FailurePoint::Pin',
    'FailurePoint::Factory',
    'FailurePoint::Prepare',
    'FailurePoint::Publish',
    'FailurePoint::Enable',
    'TestValidationFailure();',
    'TestPinFailure();',
    'TestFactoryFailure();',
    'TestTrampolinePreparationFailure();',
    'TestOriginalPublicationFailure();',
    'TestEnableFailure();',
    'TestSuccess();',
    'TestRateLimit();'
)
foreach ($fragment in $requiredSequenceTestFragments) {
    if (-not $nativeSequenceTestCode.Contains($fragment)) {
        throw "Native install sequence tests are missing required executable code: $fragment"
    }
}

$scenarioContracts = @(
    [pscustomobject]@{
        Name = 'TestValidationFailure'; Initializer = 'FakeOperationsoperations{FailurePoint::Validation};'
        Status = 'UnsupportedBuild'; Calls = @('validate')
        State = '!operations.candidate&&!operations.originalPublished&&!operations.active'
    },
    [pscustomobject]@{
        Name = 'TestPinFailure'; Initializer = 'FakeOperationsoperations{FailurePoint::Pin};'
        Status = 'PinFailed'; Calls = @('validate', 'pin')
        State = '!operations.candidate&&!operations.originalPublished&&!operations.active'
    },
    [pscustomobject]@{
        Name = 'TestFactoryFailure'; Initializer = 'FakeOperationsoperations{FailurePoint::Factory};'
        Status = 'HookFailed'; Calls = @('validate', 'pin', 'factory')
        State = '!operations.candidate&&!operations.originalPublished&&!operations.active'
    },
    [pscustomobject]@{
        Name = 'TestTrampolinePreparationFailure'; Initializer = 'FakeOperationsoperations{FailurePoint::Prepare};'
        Status = 'HookFailed'; Calls = @('validate', 'pin', 'factory', 'prepare', 'discard')
        State = '!operations.candidate&&!operations.originalPublished&&!operations.active'
    },
    [pscustomobject]@{
        Name = 'TestOriginalPublicationFailure'; Initializer = 'FakeOperationsoperations{FailurePoint::Publish};'
        Status = 'HookFailed'; Calls = @('validate', 'pin', 'factory', 'prepare', 'publish', 'discard')
        State = '!operations.candidate&&!operations.originalPublished&&!operations.active'
    },
    [pscustomobject]@{
        Name = 'TestEnableFailure'; Initializer = 'FakeOperationsoperations{FailurePoint::Enable};'
        Status = 'HookFailed'; Calls = @('validate', 'pin', 'factory', 'prepare', 'publish', 'enable', 'clear', 'discard')
        State = '!operations.candidate&&!operations.originalPublished&&!operations.active'
    },
    [pscustomobject]@{
        Name = 'TestSuccess'; Initializer = 'FakeOperationsoperations;'
        Status = 'HookActive'; Calls = @('validate', 'pin', 'factory', 'prepare', 'publish', 'enable', 'commit')
        State = '!operations.candidate&&operations.originalPublished&&operations.active'
    }
)
$stringMarkerPattern = '@\{S:(?<Index>\d+)\}@'
foreach ($scenario in $scenarioContracts) {
    $region = Get-CppFunctionRegion `
        -Code $nativeSequenceTestCode `
        -SignaturePattern ("\bvoid\s+{0}\s*\(\s*\)\s*\{{" -f [regex]::Escape($scenario.Name)) `
        -Context "Native install sequence test $($scenario.Name)"
    $rawBody = $nativeSequenceTests.Substring($region.Start, $region.Length)
    $bodyViews = Get-CppTokenViews -Text $rawBody -Context "Native install sequence test $($scenario.Name) body"
    $normalizedBody = [regex]::Replace($bodyViews.MarkedCode, '\s+', '')
    $scenarioPattern = '^' + [regex]::Escape($scenario.Initializer) +
        'Require\(FreeBuild::RunInstallSequence\(operations\)==NativeStatus::' +
        [regex]::Escape($scenario.Status) + ',@\{S:\d+\}@\);' +
        'RequireCalls\(operations,\{(?<Calls>@\{S:\d+\}@(,@\{S:\d+\}@)*)\},@\{S:\d+\}@\);' +
        'Require\(' + [regex]::Escape($scenario.State) + ',@\{S:\d+\}@\);$'
    $scenarioMatch = [regex]::Match($normalizedBody, $scenarioPattern)
    if (-not $scenarioMatch.Success) {
        throw "Native install scenario $($scenario.Name) must directly assert its own failure point, status, call order, and terminal state."
    }
    $actualCalls = [System.Collections.Generic.List[string]]::new()
    foreach ($callMarker in [regex]::Matches($scenarioMatch.Groups['Calls'].Value, $stringMarkerPattern)) {
        $stringIndex = [int]$callMarker.Groups['Index'].Value
        if ($stringIndex -lt 0 -or $stringIndex -ge $bodyViews.Strings.Count) {
            throw "Native install scenario $($scenario.Name) contains an invalid string marker."
        }
        $actualCalls.Add($bodyViews.Strings[$stringIndex])
    }
    if ($actualCalls.Count -ne $scenario.Calls.Count) {
        throw "Native install scenario $($scenario.Name) call-order length mismatch."
    }
    for ($callIndex = 0; $callIndex -lt $scenario.Calls.Count; $callIndex++) {
        if ($actualCalls[$callIndex] -cne $scenario.Calls[$callIndex]) {
            throw "Native install scenario $($scenario.Name) call-order mismatch at index ${callIndex}."
        }
    }
}

$rateLimitRegion = Get-CppFunctionRegion `
    -Code $nativeSequenceTestCode `
    -SignaturePattern '\bvoid\s+TestRateLimit\s*\(\s*\)\s*\{' `
    -Context 'Native install sequence TestRateLimit'
$rateLimitRawBody = $nativeSequenceTests.Substring($rateLimitRegion.Start, $rateLimitRegion.Length)
$rateLimitViews = Get-CppTokenViews -Text $rateLimitRawBody -Context 'Native install sequence TestRateLimit body'
$normalizedRateLimit = [regex]::Replace($rateLimitViews.MarkedCode, '\s+', '')
$normalizedRateLimit = [regex]::Replace($normalizedRateLimit, '@\{S:\d+\}@', '@S@')
$expectedRateLimit = 'for(constautocount:{1ULL,10ULL,100ULL,1000ULL,2000ULL,999000ULL}){Require(FreeBuild::ShouldLogConversionCount(count),@S@);}for(constautocount:{0ULL,2ULL,9ULL,11ULL,99ULL,101ULL,999ULL,1001ULL}){Require(!FreeBuild::ShouldLogConversionCount(count),@S@);}for(constautocount:{1ULL,10ULL,100ULL,1000ULL}){Require(FreeBuild::ShouldLogDiagnosticCount(count),@S@);}for(constautocount:{0ULL,2ULL,9ULL,11ULL,99ULL,101ULL,999ULL,1001ULL,2000ULL,999000ULL}){Require(!FreeBuild::ShouldLogDiagnosticCount(count),@S@);}'
if ($normalizedRateLimit -cne $expectedRateLimit) {
    throw 'TestRateLimit must directly assert the exact required and rejected conversion and diagnostic milestones.'
}

$mainBody = Get-CppFunctionBody `
    -Code $nativeSequenceTestCode `
    -SignaturePattern '\bint\s+main\s*\([^)]*\)\s*\{' `
    -Context 'Native install sequence tests main'
$expectedMainStatements = @(
    'TestValidationFailure();',
    'TestPinFailure();',
    'TestFactoryFailure();',
    'TestTrampolinePreparationFailure();',
    'TestOriginalPublicationFailure();',
    'TestEnableFailure();',
    'TestSuccess();',
    'TestRateLimit();',
    'returnEXIT_SUCCESS;'
) -join ''
$normalizedMainBody = [regex]::Replace($mainBody, '\s+', '')
if ($normalizedMainBody -cne $expectedMainStatements) {
    throw 'Native install sequence tests main must directly execute all eight tests in the required order, then return success.'
}
if ([regex]::Matches($nativeSequenceTestCode, '\bFreeBuild::RunInstallSequence\s*\(').Count -ne 7) {
    throw 'Native install sequence tests must execute exactly seven injected installation scenarios.'
}
if ($nativeSequenceTestCode -match '\b(?:safetyhook|VirtualProtect|WriteProcessMemory|CheckerRva)\b') {
    throw "Native install sequence tests must remain pure and must not install a real hook: $($Matches[0])"
}

$nativeCmake = Get-Content -LiteralPath $nativeCmakePath -Raw
$nativeCmakeCode = Get-CMakeCodeView -Text $nativeCmake -Context 'Native CMake target'
$nativeCmakeCommands = @(Get-CMakeCommands -Text $nativeCmake -Context 'Native CMake target')
$unsupportedCMakeControlFlow = @(
    'if', 'elseif', 'else', 'endif',
    'function', 'endfunction', 'macro', 'endmacro',
    'foreach', 'endforeach', 'while', 'endwhile',
    'block', 'endblock', 'return'
)
$controlFlowCommands = @($nativeCmakeCommands | Where-Object {
    $_.Name -in $unsupportedCMakeControlFlow
})
if ($controlFlowCommands.Count -gt 0) {
    $names = [string]::Join(', ', @($controlFlowCommands.Name | Sort-Object -Unique))
    throw "Control-flow commands are not allowed in the reviewed native CMake target: $names"
}
$actualCMakeSignatures = @($nativeCmakeCommands | ForEach-Object {
    $_.Name + '|' + [regex]::Replace($_.Body, '\s+', ' ').Trim()
} | Sort-Object -CaseSensitive)
$expectedCMakeSignatures = @(
    'add_executable|FreeBuildResultPolicyTests tests/ResultPolicyTests.cpp',
    'target_include_directories|FreeBuildResultPolicyTests PRIVATE include',
    'add_executable|FreeBuildBuildContractTests tests/BuildContractTests.cpp src/BuildContract.cpp',
    'target_include_directories|FreeBuildBuildContractTests PRIVATE include',
    'target_compile_definitions|FreeBuildBuildContractTests PRIVATE WIN32_LEAN_AND_MEAN NOMINMAX',
    'target_link_libraries|FreeBuildBuildContractTests PRIVATE bcrypt',
    'add_executable|FreeBuildInstallSequenceTests tests/InstallSequenceTests.cpp',
    'target_include_directories|FreeBuildInstallSequenceTests PRIVATE include',
    'add_library|FreeBuildNative SHARED src/FreeBuildNative.cpp src/BuildContract.cpp',
    'target_include_directories|FreeBuildNative PRIVATE include',
    'target_compile_definitions|FreeBuildNative PRIVATE WIN32_LEAN_AND_MEAN NOMINMAX',
    'target_link_libraries|FreeBuildNative PRIVATE safetyhook bcrypt',
    'target_link_options|FreeBuildNative PRIVATE /Brepro',
    'set_target_properties|FreeBuildNative PROPERTIES OUTPUT_NAME FreeBuildNative',
    'enable_testing|',
    'add_test|NAME FreeBuildResultPolicyTests COMMAND FreeBuildResultPolicyTests',
    'add_test|NAME FreeBuildBuildContractTests COMMAND FreeBuildBuildContractTests',
    'add_test|NAME FreeBuildInstallSequenceTests COMMAND FreeBuildInstallSequenceTests'
) | Sort-Object -CaseSensitive
$cmakeMismatch = $actualCMakeSignatures.Count -ne $expectedCMakeSignatures.Count
if (-not $cmakeMismatch) {
    for ($commandIndex = 0; $commandIndex -lt $expectedCMakeSignatures.Count; $commandIndex++) {
        if ($actualCMakeSignatures[$commandIndex] -cne $expectedCMakeSignatures[$commandIndex]) {
            $cmakeMismatch = $true
            break
        }
    }
}
if ($cmakeMismatch) {
    throw 'Native CMake target must contain the exact reviewed command and target multiset.'
}
if ($nativeCmakeCode -match '(?i)\b(?:lua|ue4ss|unreal|uepseudo)\b') {
    throw "Native CMake target must not link a forbidden runtime: $($Matches[0])"
}

$allowedMethodCalls = @('get', 'IsValid', 'GetFullName', 'GetPropertyValue', 'Contains', 'Find')
$allowedNativeStatusFileMethods = @('read', 'close')
$methodCallMatches = [regex]::Matches(
    $probeScript,
    '\b(?<Receiver>[A-Za-z_]\w*)\s*:\s*(?<Method>[A-Za-z_]\w*)\s*\('
)
foreach ($match in $methodCallMatches) {
    $receiver = $match.Groups['Receiver'].Value
    $method = $match.Groups['Method'].Value
    if ($receiver -ceq 'statusFile' -and $method -in $allowedNativeStatusFileMethods) {
        continue
    }
    if ($method -notin $allowedMethodCalls) {
        throw "Probe calls non-allowlisted object method: $method"
    }
}

$allowedDottedCalls = @(
    'string.format', 'string.find', 'string.sub', 'string.match', 'string.gsub', 'string.lower', 'math.abs',
    'io.open', 'os.remove', 'package.searchpath', 'package.loadlib'
)
$dottedCallMatches = [regex]::Matches($probeScript, '\b(?<Receiver>[A-Za-z_]\w*)\s*\.\s*(?<Method>[A-Za-z_]\w*)\s*\(')
foreach ($match in $dottedCallMatches) {
    $callName = "$($match.Groups['Receiver'].Value).$($match.Groups['Method'].Value)"
    if ($callName -notin $allowedDottedCalls) {
        throw "Probe calls non-allowlisted library function: $callName"
    }
}

$allowedSimpleCalls = @(
    'function', 'print', 'pcall', 'tostring', 'type', 'ipairs', 'FindObject', 'StaticFindObject', 'RegisterHook',
    'ExecuteWithDelay', 'ExecuteInGameThread', 'log', 'safeAccess', 'unwrapParameter',
    'valuesMatch', 'findGameSettingDefaultObject', 'inspectScalar', 'inspectVector',
    'inspectCollisionStrategy', 'inspectGameSetting', 'findDebugSettingDefaultObject',
    'applySupportOverride', 'onNativeReturnPre', 'onClientGateResult',
    'onBuildActionResult', 'onBuildRequest', 'onWarningText',
    'onAuthoritativeBuildResult', 'onBuildComplete', 'onBuildDispose', 'registerHooks',
    'scheduleAttempt', 'probeOnce', 'readNativeStatusFile', 'loadNativeSupport'
)
$simpleCallMatches = [regex]::Matches($probeScript, '(?<![\.:])\b(?<Call>[A-Za-z_]\w*)\s*\(')
foreach ($match in $simpleCallMatches) {
    $callName = $match.Groups['Call'].Value
    if ($callName -notin $allowedSimpleCalls) {
        throw "Probe calls non-allowlisted function: $callName"
    }
}

Write-Host "PASS: 8 PalSchema changes plus one support flag, one targeted client-gate override, and six diagnostics for $className."

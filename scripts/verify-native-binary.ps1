[CmdletBinding()]
param(
    [string] $StagedPath = '',
    [string] $ReleasePath = '',
    [string] $ExpectedSha256 = ''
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

$MaximumBinaryLength = [UInt64](64MB)
$MaximumSectionCount = [UInt16]96
$MaximumExportCount = [UInt32]4096
$MaximumImportDescriptorCount = [UInt32]256
$MaximumThunkCount = [UInt32]4096
$MaximumStringLength = [UInt32]4096

function Assert-FileRange {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [UInt64] $Offset,
        [Parameter(Mandatory)] [UInt64] $Count,
        [Parameter(Mandatory)] [string] $Label
    )

    if ($Count -gt [UInt64]::MaxValue - $Offset) {
        throw "$Label range overflows UInt64."
    }
    $end = $Offset + $Count
    if ($end -gt [UInt64]$Bytes.LongLength) {
        throw "$Label is truncated or outside the file."
    }
}

function Read-UInt16 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [UInt64] $Offset,
        [Parameter(Mandatory)] [string] $Label
    )

    Assert-FileRange -Bytes $Bytes -Offset $Offset -Count 2 -Label $Label
    return [BitConverter]::ToUInt16($Bytes, [int]$Offset)
}

function Read-UInt32 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [UInt64] $Offset,
        [Parameter(Mandatory)] [string] $Label
    )

    Assert-FileRange -Bytes $Bytes -Offset $Offset -Count 4 -Label $Label
    return [BitConverter]::ToUInt32($Bytes, [int]$Offset)
}

function Read-Int32 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [UInt64] $Offset,
        [Parameter(Mandatory)] [string] $Label
    )

    Assert-FileRange -Bytes $Bytes -Offset $Offset -Count 4 -Label $Label
    return [BitConverter]::ToInt32($Bytes, [int]$Offset)
}

function Read-UInt64 {
    param(
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [Parameter(Mandatory)] [UInt64] $Offset,
        [Parameter(Mandatory)] [string] $Label
    )

    Assert-FileRange -Bytes $Bytes -Offset $Offset -Count 8 -Label $Label
    return [BitConverter]::ToUInt64($Bytes, [int]$Offset)
}

function Add-CheckedUInt64 {
    param(
        [Parameter(Mandatory)] [UInt64] $Left,
        [Parameter(Mandatory)] [UInt64] $Right,
        [Parameter(Mandatory)] [string] $Label
    )

    if ($Right -gt [UInt64]::MaxValue - $Left) {
        throw "$Label range overflows UInt64."
    }
    return [UInt64]($Left + $Right)
}

function Multiply-CheckedUInt64 {
    param(
        [Parameter(Mandatory)] [UInt64] $Left,
        [Parameter(Mandatory)] [UInt64] $Right,
        [Parameter(Mandatory)] [string] $Label
    )

    if ($Left -ne 0 -and $Right -gt [UInt64]::MaxValue / $Left) {
        throw "$Label size overflows UInt64."
    }
    return [UInt64]($Left * $Right)
}

function Test-RangeOverlap {
    param(
        [Parameter(Mandatory)] [UInt64] $FirstStart,
        [Parameter(Mandatory)] [UInt64] $FirstEnd,
        [Parameter(Mandatory)] [UInt64] $SecondStart,
        [Parameter(Mandatory)] [UInt64] $SecondEnd
    )

    return $FirstStart -lt $SecondEnd -and $SecondStart -lt $FirstEnd
}

function Test-PowerOfTwoUInt32 {
    param([Parameter(Mandatory)] [UInt32] $Value)

    return $Value -ne 0 -and (($Value -band ($Value - 1)) -eq 0)
}

function New-PeContext {
    param([Parameter(Mandatory)] [byte[]] $Bytes)

    if ([UInt64]$Bytes.LongLength -gt $MaximumBinaryLength) {
        throw "Native DLL exceeds the $MaximumBinaryLength-byte parser limit."
    }
    if ($Bytes.LongLength -lt 2 -or (Read-UInt16 -Bytes $Bytes -Offset 0 -Label 'DOS signature') -ne 0x5A4D) {
        throw 'DOS MZ signature is missing.'
    }
    Assert-FileRange -Bytes $Bytes -Offset 0 -Count 64 -Label 'DOS header'
    $signedELfanew = Read-Int32 -Bytes $Bytes -Offset 0x3C -Label 'DOS e_lfanew'
    if ($signedELfanew -lt 0) {
        throw 'DOS e_lfanew is negative.'
    }

    $ntOffset = [UInt64]$signedELfanew
    Assert-FileRange -Bytes $Bytes -Offset $ntOffset -Count 24 -Label 'PE and COFF headers'
    if ((Read-UInt32 -Bytes $Bytes -Offset $ntOffset -Label 'PE signature') -ne 0x00004550) {
        throw 'PE signature is invalid.'
    }

    $coffOffset = Add-CheckedUInt64 -Left $ntOffset -Right 4 -Label 'COFF header'
    $machine = Read-UInt16 -Bytes $Bytes -Offset $coffOffset -Label 'COFF machine'
    if ($machine -ne 0x8664) {
        throw ('AMD64 machine 0x8664 is required; found 0x{0:X4}.' -f $machine)
    }
    $sectionCount = Read-UInt16 -Bytes $Bytes -Offset ($coffOffset + 2) -Label 'COFF section count'
    if ($sectionCount -lt 1 -or $sectionCount -gt $MaximumSectionCount) {
        throw "COFF section count $sectionCount is outside 1..$MaximumSectionCount."
    }
    $optionalHeaderSize = Read-UInt16 -Bytes $Bytes -Offset ($coffOffset + 16) -Label 'COFF optional-header size'
    if ($optionalHeaderSize -lt 0xF0) {
        throw ('PE32+ optional-header size must be at least 0xF0; found 0x{0:X}.' -f $optionalHeaderSize)
    }
    $coffCharacteristics = Read-UInt16 -Bytes $Bytes -Offset ($coffOffset + 18) -Label 'COFF Characteristics'
    if (($coffCharacteristics -band 0x2000) -eq 0) {
        throw 'COFF Characteristics does not contain IMAGE_FILE_DLL (0x2000).'
    }

    $optionalOffset = Add-CheckedUInt64 -Left $coffOffset -Right 20 -Label 'optional header'
    Assert-FileRange -Bytes $Bytes -Offset $optionalOffset -Count $optionalHeaderSize -Label 'optional header'
    $optionalMagic = Read-UInt16 -Bytes $Bytes -Offset $optionalOffset -Label 'optional-header magic'
    if ($optionalMagic -ne 0x020B) {
        throw ('PE32+ optional-header magic 0x020B is required; found 0x{0:X4}.' -f $optionalMagic)
    }
    $numberOfRvaAndSizes = Read-UInt32 -Bytes $Bytes -Offset ($optionalOffset + 108) -Label 'NumberOfRvaAndSizes'
    if ($numberOfRvaAndSizes -ne 16) {
        throw "NumberOfRvaAndSizes must be exactly 16; found $numberOfRvaAndSizes."
    }
    $sectionAlignment = Read-UInt32 -Bytes $Bytes -Offset ($optionalOffset + 32) -Label 'SectionAlignment'
    $fileAlignment = Read-UInt32 -Bytes $Bytes -Offset ($optionalOffset + 36) -Label 'FileAlignment'
    if (-not (Test-PowerOfTwoUInt32 -Value $fileAlignment)) {
        throw "FileAlignment must be a power of two; found 0x$($fileAlignment.ToString('X'))."
    }
    if ($fileAlignment -lt 0x200 -or $fileAlignment -gt 0x10000) {
        throw "FileAlignment must be in the reviewed PE range 0x200..0x10000; found 0x$($fileAlignment.ToString('X'))."
    }
    if (-not (Test-PowerOfTwoUInt32 -Value $sectionAlignment)) {
        throw "SectionAlignment must be a power of two; found 0x$($sectionAlignment.ToString('X'))."
    }
    if ($sectionAlignment -lt 0x1000) {
        throw "SectionAlignment must be at least 0x1000; found 0x$($sectionAlignment.ToString('X'))."
    }
    if ($sectionAlignment -lt $fileAlignment) {
        throw 'SectionAlignment must not be smaller than FileAlignment.'
    }

    $sizeOfHeaders = Read-UInt32 -Bytes $Bytes -Offset ($optionalOffset + 60) -Label 'SizeOfHeaders'
    if ($sizeOfHeaders -eq 0 -or [UInt64]$sizeOfHeaders -gt [UInt64]$Bytes.LongLength) {
        throw 'SizeOfHeaders is zero or exceeds the file.'
    }
    $sizeOfImage = Read-UInt32 -Bytes $Bytes -Offset ($optionalOffset + 56) -Label 'SizeOfImage'
    if ($sizeOfImage -eq 0 -or $sizeOfImage -lt $sizeOfHeaders) {
        throw 'SizeOfImage is zero or smaller than SizeOfHeaders.'
    }
    if (($sizeOfImage % $sectionAlignment) -ne 0) {
        throw 'SizeOfImage is not aligned to SectionAlignment.'
    }

    $dataDirectoryOffset = Add-CheckedUInt64 -Left $optionalOffset -Right 112 -Label 'data-directory table'
    Assert-FileRange -Bytes $Bytes -Offset $dataDirectoryOffset -Count 128 -Label 'data-directory table'
    $sectionTableOffset = Add-CheckedUInt64 -Left $optionalOffset -Right $optionalHeaderSize -Label 'section table'
    $sectionTableSize = Multiply-CheckedUInt64 -Left $sectionCount -Right 40 -Label 'section table'
    Assert-FileRange -Bytes $Bytes -Offset $sectionTableOffset -Count $sectionTableSize -Label 'section table'
    $sectionTableEnd = Add-CheckedUInt64 -Left $sectionTableOffset -Right $sectionTableSize -Label 'section table'
    if ([UInt64]$sizeOfHeaders -lt $sectionTableEnd) {
        throw 'SizeOfHeaders does not contain the complete section table.'
    }
    if (($sizeOfHeaders % $fileAlignment) -ne 0) {
        throw 'SizeOfHeaders is not aligned to FileAlignment.'
    }

    $sections = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $sectionCount; $index++) {
        $sectionOffset = Add-CheckedUInt64 -Left $sectionTableOffset -Right ([UInt64]($index * 40)) -Label 'section header'
        $virtualSize = [UInt64](Read-UInt32 -Bytes $Bytes -Offset ($sectionOffset + 8) -Label "section[$index] VirtualSize")
        $virtualAddress = [UInt64](Read-UInt32 -Bytes $Bytes -Offset ($sectionOffset + 12) -Label "section[$index] VirtualAddress")
        $rawSize = [UInt64](Read-UInt32 -Bytes $Bytes -Offset ($sectionOffset + 16) -Label "section[$index] SizeOfRawData")
        $rawPointer = [UInt64](Read-UInt32 -Bytes $Bytes -Offset ($sectionOffset + 20) -Label "section[$index] PointerToRawData")
        $characteristics = Read-UInt32 -Bytes $Bytes -Offset ($sectionOffset + 36) -Label "section[$index] Characteristics"

        if ($rawSize -gt 0 -and $virtualSize -eq 0) {
            throw "section VirtualSize must be nonzero when SizeOfRawData is nonzero (section $index)."
        }
        if (($virtualSize -gt 0 -or $rawSize -gt 0) -and ($virtualAddress % $sectionAlignment) -ne 0) {
            throw "section VirtualAddress is not aligned to SectionAlignment (section $index)."
        }
        if ($rawSize -gt 0 -and ($rawPointer % $fileAlignment) -ne 0) {
            throw "section PointerToRawData is not aligned to FileAlignment (section $index)."
        }
        if (($rawSize % $fileAlignment) -ne 0) {
            throw "section SizeOfRawData is not aligned to FileAlignment (section $index)."
        }

        $rawEnd = $rawPointer
        if ($rawSize -gt 0) {
            if ($rawPointer -lt [UInt64]$sizeOfHeaders) {
                throw "section raw data overlaps headers (section $index)."
            }
            $rawEnd = Add-CheckedUInt64 -Left $rawPointer -Right $rawSize -Label "section[$index] raw data"
            if ($rawEnd -gt [UInt64]$Bytes.LongLength) {
                throw "section raw data exceeds file (section $index)."
            }
        }
        $loadedEnd = Add-CheckedUInt64 -Left $virtualAddress -Right $virtualSize -Label "section[$index] virtual range"
        if ($loadedEnd -gt 0x100000000) {
            throw "section[$index] virtual range exceeds 32-bit RVA space."
        }
        if ($virtualSize -gt 0 -and $virtualAddress -lt [UInt64]$sizeOfHeaders) {
            throw "section virtual range overlaps headers (section $index)."
        }
        if ($loadedEnd -gt [UInt64]$sizeOfImage) {
            throw "SizeOfImage does not contain section virtual extent (section $index)."
        }
        $rawBackedEnd = Add-CheckedUInt64 -Left $virtualAddress -Right $rawSize -Label "section[$index] raw-mapped RVA range"
        if ($rawBackedEnd -gt 0x100000000) {
            throw "section[$index] raw-mapped RVA range exceeds 32-bit RVA space."
        }
        $sections.Add([pscustomobject]@{
            Index = $index
            VirtualAddress = $virtualAddress
            LoadedEnd = $loadedEnd
            RawBackedEnd = $rawBackedEnd
            RawPointer = $rawPointer
            RawSize = $rawSize
            RawEnd = $rawEnd
            Characteristics = [UInt32]$characteristics
        })
    }

    for ($left = 0; $left -lt $sections.Count; $left++) {
        for ($right = $left + 1; $right -lt $sections.Count; $right++) {
            $a = $sections[$left]
            $b = $sections[$right]
            if ($a.RawSize -gt 0 -and $b.RawSize -gt 0 -and
                (Test-RangeOverlap -FirstStart $a.RawPointer -FirstEnd $a.RawEnd -SecondStart $b.RawPointer -SecondEnd $b.RawEnd)) {
                throw "section raw ranges overlap (sections $left and $right)."
            }
            if ($a.RawSize -gt 0 -and $b.RawSize -gt 0 -and
                (Test-RangeOverlap -FirstStart $a.VirtualAddress -FirstEnd $a.RawBackedEnd -SecondStart $b.VirtualAddress -SecondEnd $b.RawBackedEnd)) {
                throw "section raw-backed RVA ranges overlap (sections $left and $right)."
            }
            if ($a.LoadedEnd -gt $a.VirtualAddress -and $b.LoadedEnd -gt $b.VirtualAddress -and
                (Test-RangeOverlap -FirstStart $a.VirtualAddress -FirstEnd $a.LoadedEnd -SecondStart $b.VirtualAddress -SecondEnd $b.LoadedEnd)) {
                throw "section virtual ranges overlap (sections $left and $right)."
            }
        }
    }

    $directories = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt 16; $index++) {
        $entryOffset = Add-CheckedUInt64 -Left $dataDirectoryOffset -Right ([UInt64]($index * 8)) -Label 'data-directory entry'
        $directories.Add([pscustomobject]@{
            Rva = [UInt32](Read-UInt32 -Bytes $Bytes -Offset $entryOffset -Label "data directory[$index] RVA")
            Size = [UInt32](Read-UInt32 -Bytes $Bytes -Offset ($entryOffset + 4) -Label "data directory[$index] Size")
        })
    }

    return [pscustomobject]@{
        Bytes = $Bytes
        Machine = [UInt16]$machine
        OptionalMagic = [UInt16]$optionalMagic
        SizeOfHeaders = [UInt32]$sizeOfHeaders
        Sections = $sections.ToArray()
        Directories = $directories.ToArray()
    }
}

function Resolve-RvaRange {
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [UInt32] $Rva,
        [Parameter(Mandatory)] [UInt64] $Size,
        [Parameter(Mandatory)] [string] $Label
    )

    if ($Size -eq 0) {
        throw "$Label size is zero."
    }
    $rva64 = [UInt64]$Rva
    $end = Add-CheckedUInt64 -Left $rva64 -Right $Size -Label "$Label range"
    if ($end -gt 0x100000000) {
        throw "$Label range overflows 32-bit RVA space."
    }

    if ($rva64 -lt [UInt64]$Context.SizeOfHeaders) {
        if ($end -gt [UInt64]$Context.SizeOfHeaders) {
            throw "$Label crosses mapped data at the headers boundary."
        }
        Assert-FileRange -Bytes $Context.Bytes -Offset $rva64 -Count $Size -Label $Label
        return [pscustomobject]@{
            Offset = $rva64
            AvailableBytes = [UInt64]$Context.SizeOfHeaders - $rva64
            Section = $null
        }
    }

    $startingSections = [Collections.Generic.List[object]]::new()
    foreach ($section in $Context.Sections) {
        if ($section.RawSize -gt 0 -and $rva64 -ge $section.VirtualAddress -and $rva64 -lt $section.RawBackedEnd) {
            $startingSections.Add($section)
        }
    }
    if ($startingSections.Count -eq 0) {
        throw "$Label RVA is not mapped to headers or file-backed section raw data."
    }
    if ($startingSections.Count -ne 1) {
        throw "$Label RVA maps to multiple section raw ranges."
    }
    $mappedSection = $startingSections[0]
    if ($rva64 -ge $mappedSection.LoadedEnd) {
        throw "$Label RVA is outside loaded virtual range."
    }
    if ($end -gt $mappedSection.RawBackedEnd) {
        throw "$Label crosses mapped data at a section raw boundary."
    }
    if ($end -gt $mappedSection.LoadedEnd) {
        throw "$Label crosses loaded virtual range."
    }
    $delta = $rva64 - $mappedSection.VirtualAddress
    $offset = Add-CheckedUInt64 -Left $mappedSection.RawPointer -Right $delta -Label $Label
    Assert-FileRange -Bytes $Context.Bytes -Offset $offset -Count $Size -Label $Label
    return [pscustomobject]@{
        Offset = $offset
        AvailableBytes = if ($mappedSection.RawBackedEnd -lt $mappedSection.LoadedEnd) {
            $mappedSection.RawBackedEnd - $rva64
        }
        else {
            $mappedSection.LoadedEnd - $rva64
        }
        Section = $mappedSection
    }
}

function Read-RvaAsciiZ {
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [UInt32] $Rva,
        [Parameter(Mandatory)] [string] $Label
    )

    $mapping = Resolve-RvaRange -Context $Context -Rva $Rva -Size 1 -Label $Label
    $scanLength = $mapping.AvailableBytes
    if ($scanLength -gt $MaximumStringLength) {
        $scanLength = $MaximumStringLength
    }
    $characters = [Collections.Generic.List[char]]::new()
    for ([UInt64]$index = 0; $index -lt $scanLength; $index++) {
        $value = $Context.Bytes[[int]($mapping.Offset + $index)]
        if ($value -eq 0) {
            if ($characters.Count -eq 0) {
                throw "$Label is empty."
            }
            return [string]::new($characters.ToArray())
        }
        if ($value -lt 0x20 -or $value -gt 0x7E) {
            throw "$Label contains non-ASCII bytes."
        }
        $characters.Add([char]$value)
    }
    throw "$Label is not NUL-terminated within mapped data."
}

function Read-Exports {
    param([Parameter(Mandatory)] $Context)

    $directory = $Context.Directories[0]
    if ($directory.Rva -eq 0 -or $directory.Size -eq 0) {
        throw 'export directory is missing.'
    }
    if ($directory.Size -lt 40) {
        throw "export directory size is smaller than IMAGE_EXPORT_DIRECTORY."
    }
    $directoryMapping = Resolve-RvaRange -Context $Context -Rva $directory.Rva -Size $directory.Size -Label 'export directory'
    $offset = $directoryMapping.Offset
    $dllNameRva = Read-UInt32 -Bytes $Context.Bytes -Offset ($offset + 12) -Label 'export DLL name RVA'
    [void](Read-RvaAsciiZ -Context $Context -Rva $dllNameRva -Label 'export DLL name')
    $functionCount = Read-UInt32 -Bytes $Context.Bytes -Offset ($offset + 20) -Label 'export function count'
    $nameCount = Read-UInt32 -Bytes $Context.Bytes -Offset ($offset + 24) -Label 'export name count'
    if ($functionCount -gt $MaximumExportCount) {
        throw "export function count exceeds limit $MaximumExportCount."
    }
    if ($nameCount -gt $MaximumExportCount) {
        throw "export name count exceeds limit $MaximumExportCount."
    }
    if ($functionCount -eq 0) {
        throw 'exactly one nonzero export function is required; the function table is empty.'
    }

    $functionTableRva = Read-UInt32 -Bytes $Context.Bytes -Offset ($offset + 28) -Label 'export address-table RVA'
    $nameTableRva = Read-UInt32 -Bytes $Context.Bytes -Offset ($offset + 32) -Label 'export name-pointer-table RVA'
    $ordinalTableRva = Read-UInt32 -Bytes $Context.Bytes -Offset ($offset + 36) -Label 'export ordinal-table RVA'
    $functionTableSize = Multiply-CheckedUInt64 -Left $functionCount -Right 4 -Label 'export address table'
    $nameTableSize = Multiply-CheckedUInt64 -Left $nameCount -Right 4 -Label 'export name pointer table'
    $ordinalTableSize = Multiply-CheckedUInt64 -Left $nameCount -Right 2 -Label 'export ordinal table'
    $functionTable = Resolve-RvaRange -Context $Context -Rva $functionTableRva -Size $functionTableSize -Label 'export address table'
    $nameTable = if ($nameCount -gt 0) { Resolve-RvaRange -Context $Context -Rva $nameTableRva -Size $nameTableSize -Label 'export name pointer table' } else { $null }
    $ordinalTable = if ($nameCount -gt 0) { Resolve-RvaRange -Context $Context -Rva $ordinalTableRva -Size $ordinalTableSize -Label 'export ordinal table' } else { $null }

    $names = [Collections.Generic.List[string]]::new()
    $nameSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $ordinalToName = [Collections.Generic.Dictionary[UInt16,string]]::new()
    for ([UInt32]$index = 0; $index -lt $nameCount; $index++) {
        $nameRva = Read-UInt32 -Bytes $Context.Bytes -Offset ($nameTable.Offset + ([UInt64]$index * 4)) -Label "export name RVA[$index]"
        $name = Read-RvaAsciiZ -Context $Context -Rva $nameRva -Label 'export name'
        if (-not $nameSet.Add($name)) {
            throw "duplicate export name $name."
        }
        $ordinal = Read-UInt16 -Bytes $Context.Bytes -Offset ($ordinalTable.Offset + ([UInt64]$index * 2)) -Label "export name ordinal[$index]"
        if ([UInt32]$ordinal -ge $functionCount) {
            throw "export name ordinal is out of range: $ordinal >= $functionCount."
        }
        if ($ordinalToName.ContainsKey($ordinal)) {
            throw "export alias is forbidden: $name and $($ordinalToName[$ordinal]) share ordinal $ordinal."
        }
        $ordinalToName.Add($ordinal, $name)
        $names.Add($name)
    }

    $nonzeroFunctions = [Collections.Generic.List[UInt32]]::new()
    for ([UInt32]$index = 0; $index -lt $functionCount; $index++) {
        $targetRva = Read-UInt32 -Bytes $Context.Bytes -Offset ($functionTable.Offset + ([UInt64]$index * 4)) -Label "export address[$index]"
        if ($targetRva -eq 0) {
            continue
        }
        $nonzeroFunctions.Add($index)
        if (-not $ordinalToName.ContainsKey([UInt16]$index)) {
            throw "ordinal-only export is forbidden at function index $index."
        }
        $exportEnd = Add-CheckedUInt64 -Left ([UInt64]$directory.Rva) -Right ([UInt64]$directory.Size) -Label 'export directory'
        if ([UInt64]$targetRva -ge [UInt64]$directory.Rva -and [UInt64]$targetRva -lt $exportEnd) {
            [void](Read-RvaAsciiZ -Context $Context -Rva $targetRva -Label 'export forwarder')
            throw "forwarded export is forbidden: $($ordinalToName[[UInt16]$index])."
        }
        $target = Resolve-RvaRange -Context $Context -Rva $targetRva -Size 1 -Label 'export target'
        if ($null -eq $target.Section -or (($target.Section.Characteristics -band 0x20000000) -eq 0)) {
            throw "export target is not executable: $($ordinalToName[[UInt16]$index])."
        }
    }

    if (-not $nameSet.Contains('luaopen_FreeBuildNative')) {
        throw 'required export luaopen_FreeBuildNative is missing.'
    }
    foreach ($name in $names) {
        if ($name -cne 'luaopen_FreeBuildNative') {
            throw "unexpected export $name."
        }
    }
    if ($names.Count -ne 1) {
        throw "exactly one export name is required; found $($names.Count)."
    }
    if ($nonzeroFunctions.Count -ne 1) {
        throw "exactly one nonzero export function is required; found $($nonzeroFunctions.Count)."
    }
    return @('luaopen_FreeBuildNative')
}

function Assert-ImportDllPolicy {
    param([Parameter(Mandatory)] [string] $DllName)

    if ($DllName -match '(?i)^UEPseudo.*\.dll$') {
        throw "forbidden UEPseudo import $DllName."
    }
    if ($DllName -match '(?i)^UE4SS.*\.dll$') {
        throw "forbidden UE4SS import $DllName."
    }
    if ($DllName -match '(?i)Unreal') {
        throw "forbidden Unreal import $DllName."
    }
    if ($DllName -match '(?i)Lua') {
        throw "forbidden Lua import $DllName."
    }
    if ($DllName -match '(?i)^(?:VCRUNTIME.*|MSVCP.*|UCRTBASE)\.dll$') {
        throw "forbidden dynamic CRT import $DllName."
    }
    if ($DllName -notmatch '(?i)^(?:BCRYPT|KERNEL32)\.dll$') {
        throw "import DLL is not allowlisted: $DllName."
    }
}

function Read-ImportThunkTable {
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [UInt32] $ThunkRva,
        [Parameter(Mandatory)] [string] $DllName,
        [string] $TableLabel = 'import thunk table'
    )

    $mapping = Resolve-RvaRange -Context $Context -Rva $ThunkRva -Size 8 -Label $TableLabel
    $availableEntries = [UInt64]([Math]::Floor([double]$mapping.AvailableBytes / 8.0))
    $entryLimit = if ($availableEntries -gt $MaximumThunkCount) { [UInt64]$MaximumThunkCount } else { $availableEntries }
    $entries = [Collections.Generic.List[UInt64]]::new()
    for ([UInt64]$index = 0; $index -lt $entryLimit; $index++) {
        $value = Read-UInt64 -Bytes $Context.Bytes -Offset ($mapping.Offset + ($index * 8)) -Label "$TableLabel entry[$index]"
        if ($value -eq 0) {
            return [pscustomobject]@{
                Entries = $entries.ToArray()
                TerminatorIndex = $index
            }
        }
        $entries.Add($value)
        if (($value -band ([Convert]::ToUInt64('8000000000000000', 16))) -ne 0) {
            $reservedMask = [Convert]::ToUInt64('7FFFFFFFFFFF0000', 16)
            if (($value -band $reservedMask) -ne 0 -or ($value -band 0xFFFF) -eq 0) {
                throw "invalid ordinal import thunk for $DllName at index $index."
            }
            continue
        }
        if ($value -gt [UInt32]::MaxValue) {
            throw "import hint/name RVA exceeds 32-bit RVA space for $DllName."
        }
        $hintNameRva = [UInt32]$value
        [void](Resolve-RvaRange -Context $Context -Rva $hintNameRva -Size 2 -Label 'import hint/name')
        if ($hintNameRva -gt [UInt32]::MaxValue - 2) {
            throw 'import function name RVA overflows 32-bit RVA space.'
        }
        [void](Read-RvaAsciiZ -Context $Context -Rva ([UInt32]($hintNameRva + 2)) -Label 'import function name')
    }
    throw "$TableLabel is not terminated within mapped data or the $MaximumThunkCount-entry limit for $DllName."
}

function Read-Imports {
    param([Parameter(Mandatory)] $Context)

    $delay = $Context.Directories[13]
    if ($delay.Rva -ne 0 -or $delay.Size -ne 0) {
        throw 'delay import directory must be zero.'
    }

    $directory = $Context.Directories[1]
    if ($directory.Rva -eq 0 -or $directory.Size -eq 0) {
        throw 'import directory is missing.'
    }
    if ($directory.Size -lt 20) {
        throw 'import directory is smaller than one descriptor.'
    }
    if (($directory.Size % 20) -ne 0) {
        throw "import directory size is not a multiple of 20 bytes: $($directory.Size)."
    }
    $mapping = Resolve-RvaRange -Context $Context -Rva $directory.Rva -Size $directory.Size -Label 'import directory'
    $maximumBySize = [UInt64]([Math]::Floor([double]$directory.Size / 20.0))
    if ($maximumBySize -gt $MaximumImportDescriptorCount) {
        throw "import descriptor count exceeds limit $MaximumImportDescriptorCount."
    }

    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $terminated = $false
    for ([UInt64]$index = 0; $index -lt $maximumBySize; $index++) {
        $descriptorOffset = $mapping.Offset + ($index * 20)
        $originalFirstThunk = Read-UInt32 -Bytes $Context.Bytes -Offset $descriptorOffset -Label "import descriptor[$index] OriginalFirstThunk"
        $timeDateStamp = Read-UInt32 -Bytes $Context.Bytes -Offset ($descriptorOffset + 4) -Label "import descriptor[$index] TimeDateStamp"
        $forwarderChain = Read-UInt32 -Bytes $Context.Bytes -Offset ($descriptorOffset + 8) -Label "import descriptor[$index] ForwarderChain"
        $nameRva = Read-UInt32 -Bytes $Context.Bytes -Offset ($descriptorOffset + 12) -Label "import descriptor[$index] Name"
        $firstThunk = Read-UInt32 -Bytes $Context.Bytes -Offset ($descriptorOffset + 16) -Label "import descriptor[$index] FirstThunk"
        if ($originalFirstThunk -eq 0 -and $timeDateStamp -eq 0 -and $forwarderChain -eq 0 -and $nameRva -eq 0 -and $firstThunk -eq 0) {
            $terminated = $true
            break
        }
        if ($nameRva -eq 0 -or $firstThunk -eq 0) {
            throw "malformed import descriptor at index $index."
        }
        if ($timeDateStamp -ne 0) {
            throw "import descriptor TimeDateStamp must be zero at index $index."
        }
        if ($forwarderChain -ne 0) {
            throw "import descriptor ForwarderChain must be zero at index $index."
        }
        $dllName = Read-RvaAsciiZ -Context $Context -Rva $nameRva -Label 'import DLL name'
        Assert-ImportDllPolicy -DllName $dllName
        if (-not $seen.Add($dllName)) {
            $canonicalDuplicate = if ($dllName -ieq 'BCRYPT.dll') { 'BCRYPT.dll' } elseif ($dllName -ieq 'KERNEL32.dll') { 'KERNEL32.dll' } else { $dllName }
            throw "duplicate import DLL $canonicalDuplicate."
        }
        $lookupRva = if ($originalFirstThunk -ne 0) { $originalFirstThunk } else { $firstThunk }
        $lookupTable = Read-ImportThunkTable -Context $Context -ThunkRva $lookupRva -DllName $dllName
        if ($originalFirstThunk -ne 0) {
            $addressTable = if ($firstThunk -eq $lookupRva) {
                $lookupTable
            }
            else {
                Read-ImportThunkTable -Context $Context -ThunkRva $firstThunk -DllName $dllName -TableLabel 'import address thunk table'
            }
            if ($lookupTable.TerminatorIndex -ne $addressTable.TerminatorIndex -or
                $lookupTable.Entries.Count -ne $addressTable.Entries.Count) {
                throw "import lookup and address thunk tables differ for $dllName."
            }
            for ($thunkIndex = 0; $thunkIndex -lt $lookupTable.Entries.Count; $thunkIndex++) {
                if ($lookupTable.Entries[$thunkIndex] -ne $addressTable.Entries[$thunkIndex]) {
                    throw "import lookup and address thunk tables differ for $dllName at index $thunkIndex."
                }
            }
        }
    }
    if (-not $terminated) {
        throw 'import descriptor table is not terminated by an all-zero descriptor within the declared directory size.'
    }
    if ($seen.Count -ne 2 -or -not $seen.Contains('BCRYPT.dll') -or -not $seen.Contains('KERNEL32.dll')) {
        throw 'exact import DLL multiset { BCRYPT.dll, KERNEL32.dll } is required.'
    }
    return @('BCRYPT.dll', 'KERNEL32.dll')
}

function Get-UpperSha256 {
    param([Parameter(Mandatory)] [byte[]] $Bytes)

    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Read-ReadOnlySnapshot {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Label
    )

    $stream = $null
    try {
        try {
            $stream = [IO.FileStream]::new(
                $Path,
                [IO.FileMode]::Open,
                [IO.FileAccess]::Read,
                [IO.FileShare]::Read,
                4096,
                [IO.FileOptions]::SequentialScan
            )
        }
        catch [IO.FileNotFoundException] {
            throw "$Label is missing: $Path"
        }
        catch [IO.DirectoryNotFoundException] {
            throw "$Label is missing: $Path"
        }
        catch {
            throw "$Label could not be opened as an exclusive read-only snapshot: $Path ($($_.Exception.Message))"
        }

        $length = [UInt64]$stream.Length
        if ($length -gt $MaximumBinaryLength) {
            throw "$Label exceeds the $MaximumBinaryLength-byte snapshot limit."
        }
        $bytes = [byte[]]::new([int]$length)
        $totalRead = 0
        while ($totalRead -lt $bytes.Length) {
            $read = $stream.Read($bytes, $totalRead, $bytes.Length - $totalRead)
            if ($read -eq 0) {
                throw "$Label became truncated while taking the read-only snapshot."
            }
            $totalRead += $read
        }
        if ([UInt64]$stream.Length -ne $length) {
            throw "$Label length changed while taking the read-only snapshot."
        }
        return ,$bytes
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Invoke-NativeBinaryVerification {
    if ([string]::IsNullOrWhiteSpace($ReleasePath) -and [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        throw 'ReleasePath or ExpectedSha256 is required as a binary oracle.'
    }
    $repoRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
    $effectiveStagedPath = $StagedPath
    if ([string]::IsNullOrWhiteSpace($effectiveStagedPath)) {
        $effectiveStagedPath = Join-Path $repoRoot 'src\Probe\FreeBuildProbe\Scripts\FreeBuildNative.dll'
    }
    $effectiveStagedPath = [IO.Path]::GetFullPath($effectiveStagedPath)
    $stagedBytes = Read-ReadOnlySnapshot -Path $effectiveStagedPath -Label 'staged DLL'
    $stagedHash = Get-UpperSha256 -Bytes $stagedBytes
    if (-not [string]::IsNullOrEmpty($ExpectedSha256)) {
        if ($ExpectedSha256 -notmatch '^[0-9A-Fa-f]{64}$') {
            throw 'ExpectedSha256 must contain exactly 64 hexadecimal characters.'
        }
        if (-not $stagedHash.Equals($ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
            throw "staged DLL SHA-256 $stagedHash does not match expected SHA-256 $($ExpectedSha256.ToUpperInvariant())."
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ReleasePath)) {
        $effectiveReleasePath = [IO.Path]::GetFullPath($ReleasePath)
        $releaseBytes = Read-ReadOnlySnapshot -Path $effectiveReleasePath -Label 'Release DLL'
        if ($stagedBytes.LongLength -ne $releaseBytes.LongLength) {
            throw "staged DLL length differs from Release DLL: $($stagedBytes.LongLength) != $($releaseBytes.LongLength)."
        }
        $releaseHash = Get-UpperSha256 -Bytes $releaseBytes
        if (-not $stagedHash.Equals($releaseHash, [StringComparison]::Ordinal)) {
            throw "staged DLL SHA-256 differs from Release DLL: $stagedHash != $releaseHash."
        }
        for ($index = 0; $index -lt $stagedBytes.Length; $index++) {
            if ($stagedBytes[$index] -ne $releaseBytes[$index]) {
                throw "staged DLL bytes differ from Release DLL at offset $index despite equal SHA-256."
            }
        }
    }

    $context = New-PeContext -Bytes $stagedBytes
    $exports = Read-Exports -Context $context
    $imports = Read-Imports -Context $context
    Write-Output ('NATIVE_BINARY_SIZE={0}' -f $stagedBytes.LongLength)
    Write-Output ('NATIVE_BINARY_SHA256={0}' -f $stagedHash)
    Write-Output ('NATIVE_BINARY_MACHINE=0x{0:X4}' -f $context.Machine)
    Write-Output ('NATIVE_BINARY_OPTIONAL_MAGIC=0x{0:X4}' -f $context.OptionalMagic)
    Write-Output ('NATIVE_BINARY_EXPORTS={0}' -f ($exports -join ','))
    Write-Output ('NATIVE_BINARY_IMPORTS={0}' -f ($imports -join ','))
}

try {
    Invoke-NativeBinaryVerification
}
catch {
    [Console]::Error.WriteLine("Native binary verification failed: $($_.Exception.Message)")
    exit 1
}

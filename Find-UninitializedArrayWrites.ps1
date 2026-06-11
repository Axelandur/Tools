#Requires -Version 5.1
<#
.SYNOPSIS
    Scans C# source files for writes to array elements that were never instantiated
    and will therefore throw a NullReferenceException at runtime.

.DESCRIPTION
    Detects the following C# bug pattern:

        m_items = new RecordItem[rowCount];   // array of a reference type

        for (i = 0; i < rowCount; i++)
        {
            // MISSING: m_items[i] = new RecordItem();
            m_items[i].Id = source.GetValue<long>(i, "id");   // NullReferenceException
        }

    'new T[n]' only allocates the array itself. For a reference type (class, record,
    interface) every element stays null until an instance is assigned to it, so any
    member access on an element before that assignment throws. For a value type
    (struct, enum, primitive) every element is default-initialised, so the same code
    is perfectly safe.

    To tell the two apart, the scanner first indexes every type declaration found in
    the scanned files (class / record / interface = reference, struct / enum = value).
    Array element types resolved to a value type are skipped as definitely-safe;
    reference types are reported as real candidates. Types that are not declared in
    the scanned files (external / framework types) fall back to the heuristic and are
    reported with a "type kind unknown" note so you can verify them by hand.

    The scanner walks every *.cs file below -RootPath, finds reference-type array
    initialisations ('name = new Type[size];') and reports member writes on elements
    of that array ('name[index].Member = ...') that occur before any element
    assignment ('name[index] = ...') within the same enclosing scope.

.PARAMETER RootPath
    Root folder of the scan. Default: the parent folder of this script, so you can
    drop the script anywhere inside your solution and it scans the whole solution.

.PARAMETER ReportPath
    Optional path of a CSV report containing all findings.

.PARAMETER IncludeReads
    Also report non-write dereferences (member reads / method calls) on potentially
    null elements. Those throw a NullReferenceException as well.

.PARAMETER PassThru
    Emit the finding objects to the pipeline for further processing.

.EXAMPLE
    .\Find-UninitializedArrayWrites.ps1

.EXAMPLE
    .\Find-UninitializedArrayWrites.ps1 -RootPath C:\Git\MySolution -ReportPath findings.csv

.EXAMPLE
    .\Find-UninitializedArrayWrites.ps1 -IncludeReads -PassThru | Out-GridView
#>
[CmdletBinding()]
param(
    [string]$RootPath = $(if ($PSScriptRoot) { Split-Path -Parent $PSScriptRoot } else { (Get-Location).Path }),
    [string]$ReportPath,
    [switch]$IncludeReads,
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Built-in value types and reference types without settable element members.
# Arrays of these can never produce the null-element member-write bug.
$script:SafeElementTypes = @(
    'int', 'long', 'short', 'byte', 'sbyte', 'uint', 'ulong', 'ushort',
    'float', 'double', 'decimal', 'bool', 'char', 'string', 'object',
    'Int32', 'Int64', 'Int16', 'Byte', 'SByte', 'UInt32', 'UInt64', 'UInt16',
    'Single', 'Double', 'Decimal', 'Boolean', 'Char', 'String', 'Object',
    'DateTime', 'TimeSpan', 'Guid', 'IntPtr', 'UIntPtr'
)

$script:ExcludedDirPattern = '\\(bin|obj|\.git|\.vs|packages|node_modules|TestResults)\\'

# name = new Type[size];
$script:ArrayInitRegex = [regex]'(?<![\w.])(?<name>[A-Za-z_]\w*)\s*=\s*new\s+(?<type>[A-Za-z_][\w.]*)\s*\[(?<size>[^\]]+)\]\s*;'

# Type declarations:  [modifiers] (class|struct|record|record struct|interface|enum) Name
$script:TypeDeclRegex = [regex]'(?<![.\w])(?:(?:public|private|protected|internal|static|sealed|abstract|partial|readonly|ref|unsafe|file|new)\s+)*(?<kind>record\s+struct|record\s+class|record|class|struct|interface|enum)\s+(?<name>[A-Za-z_]\w*)'

function Remove-CodeNoise {
    <# Strips string literals and comments so they cannot produce false matches. #>
    param(
        [string]$Line,
        [ref]$InBlockComment
    )

    if ($InBlockComment.Value) {
        $end = $Line.IndexOf('*/')
        if ($end -lt 0) { return '' }
        $Line = $Line.Substring($end + 2)
        $InBlockComment.Value = $false
    }

    $Line = $Line -replace '@"[^"]*"', '""'
    $Line = $Line -replace '"(\\.|[^"\\])*"', '""'
    $Line = $Line -replace "'(\\.|[^'\\])*'", "''"

    while ($Line.Contains('/*')) {
        $start = $Line.IndexOf('/*')
        $end = $Line.IndexOf('*/', $start + 2)
        if ($end -lt 0) {
            $InBlockComment.Value = $true
            $Line = $Line.Substring(0, $start)
            break
        }
        $Line = $Line.Substring(0, $start) + $Line.Substring($end + 2)
    }

    $comment = $Line.IndexOf('//')
    if ($comment -ge 0) { $Line = $Line.Substring(0, $comment) }
    return $Line
}

function ConvertTo-StrippedLines {
    <# Reads a file and returns its lines with strings and comments removed. #>
    param([string]$FilePath)
    $raw = @(Get-Content -LiteralPath $FilePath)
    $inBlock = $false
    $lines = @(foreach ($l in $raw) { Remove-CodeNoise -Line $l -InBlockComment ([ref]$inBlock) })
    return [PSCustomObject]@{ Raw = $raw; Lines = $lines }
}

function Get-TypeCategory {
    <# 'value' for struct/enum/record struct, 'reference' for class/record/interface. #>
    param([string]$Kind)
    if ($Kind -match 'struct' -or $Kind -eq 'enum') { return 'value' }
    return 'reference'
}

function Add-TypeDeclarations {
    <# Adds every type declaration on the given lines to the shared registry. #>
    param(
        [string[]]$Lines,
        [hashtable]$Registry
    )
    foreach ($line in $Lines) {
        foreach ($m in $script:TypeDeclRegex.Matches($line)) {
            $name = $m.Groups['name'].Value
            $kind = ($m.Groups['kind'].Value -replace '\s+', ' ').Trim()
            if (-not $Registry.ContainsKey($name)) { $Registry[$name] = $kind }
        }
    }
}

function Get-BraceDelta {
    param([string]$Text)
    return [regex]::Matches($Text, '\{').Count - [regex]::Matches($Text, '\}').Count
}

function Trace-ArrayUsage {
    <#
        Follows one array initialisation downwards through its enclosing scope and
        reports element member writes that happen before any element assignment.
    #>
    param(
        [string[]]$Lines,
        [string[]]$Raw,
        [int]$InitLineIndex,
        [System.Text.RegularExpressions.Match]$Init,
        [string]$FilePath,
        [string]$ElementKind,
        [switch]$ReportReads
    )

    $name = [regex]::Escape($Init.Groups['name'].Value)

    # name = new Type[size];  -> a new array lifetime starts, stop this trace
    $reInit       = [regex]"(?<![\w.])$name\s*=\s*new\s+[A-Za-z_][\w.]*\s*\[[^\]]+\]\s*;"
    # name[index] = ...;      -> element gets an instance, writes below are safe
    $elementWrite = [regex]"(?<![\w.])(?:this\s*\.\s*)?$name\s*\[[^\]]+\]\s*=(?!=)"
    # name[index].Member = / += / -= ...
    $memberWrite  = [regex]"(?<![\w.])(?:this\s*\.\s*)?$name\s*\[[^\]]+\]\s*\.\s*\w+(?:\s*\.\s*\w+)*\s*[+\-*/%|&^]?=(?!=)"
    # name[index].Member      (read or method call)
    $memberRead   = [regex]"(?<![\w.])(?:this\s*\.\s*)?$name\s*\[[^\]]+\]\s*\.\s*\w+"

    $covered = $false
    $depth = 0
    $results = @()

    for ($j = $InitLineIndex; $j -lt $Lines.Count; $j++) {
        $tail = $Lines[$j]
        if ($j -eq $InitLineIndex) {
            $from = [Math]::Min($Init.Index + $Init.Length, $tail.Length)
            $tail = $tail.Substring($from)
        }

        if ($j -gt $InitLineIndex -and $reInit.IsMatch($tail)) { break }

        if ($elementWrite.IsMatch($tail)) { $covered = $true }

        if (-not $covered) {
            $kind = $null
            if ($memberWrite.IsMatch($tail)) { $kind = 'MemberWrite' }
            elseif ($ReportReads -and $memberRead.IsMatch($tail)) { $kind = 'Dereference' }

            if ($kind) {
                $results += [PSCustomObject]@{
                    File        = $FilePath
                    ArrayName   = $Init.Groups['name'].Value
                    ElementType = $Init.Groups['type'].Value
                    ElementKind = $ElementKind
                    InitLine    = $InitLineIndex + 1
                    InitCode    = $Raw[$InitLineIndex].Trim()
                    IssueKind   = $kind
                    IssueLine   = $j + 1
                    IssueCode   = $Raw[$j].Trim()
                }
            }
        }

        $depth += Get-BraceDelta -Text $tail
        if ($j -gt $InitLineIndex -and $depth -lt 0) { break }
    }

    return $results
}

function Find-ArrayNullWrites {
    param(
        [string]$FilePath,
        [string[]]$Raw,
        [string[]]$Lines,
        [hashtable]$TypeKinds,
        [switch]$ReportReads
    )

    $findings = @()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        foreach ($init in $script:ArrayInitRegex.Matches($Lines[$i])) {
            $typeName = $init.Groups['type'].Value
            $simple = ($typeName -split '\.')[-1]

            # Built-in safe types are never a bug.
            if ($script:SafeElementTypes -contains $typeName -or
                $script:SafeElementTypes -contains $simple) { continue }

            # Resolve the declared kind from the solution-wide registry.
            $kindKeyword = $null
            if ($TypeKinds.ContainsKey($simple)) { $kindKeyword = $TypeKinds[$simple] }

            # A type we proved to be a value type (struct / enum) can never be null.
            if ($kindKeyword -and (Get-TypeCategory $kindKeyword) -eq 'value') { continue }

            $elementKind = if ($kindKeyword) { $kindKeyword } else { 'unknown' }

            $findings += @(Trace-ArrayUsage -Lines $Lines -Raw $Raw -InitLineIndex $i `
                -Init $init -FilePath $FilePath -ElementKind $elementKind -ReportReads:$ReportReads)
        }
    }
    return $findings
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

$resolvedRoot = (Resolve-Path -LiteralPath $RootPath).Path
Write-Host "Scanning *.cs below: $resolvedRoot" -ForegroundColor Gray

$files = @(Get-ChildItem -LiteralPath $resolvedRoot -Recurse -Filter *.cs -File |
    Where-Object { $_.FullName -notmatch $script:ExcludedDirPattern })

# Pass 1: index every type declaration so we know class vs. struct solution-wide.
$typeKinds = @{}
$fileIndex = 0
foreach ($file in $files) {
    $fileIndex++
    $percent = [int](100 * $fileIndex / [Math]::Max(1, $files.Count))
    Write-Progress -Activity 'Indexing type declarations' -Status $file.FullName -PercentComplete $percent
    $stripped = ConvertTo-StrippedLines -FilePath $file.FullName
    Add-TypeDeclarations -Lines $stripped.Lines -Registry $typeKinds
}
Write-Progress -Activity 'Indexing type declarations' -Completed

# Pass 2: find the uninitialised element writes.
$allFindings = @()
$fileIndex = 0
foreach ($file in $files) {
    $fileIndex++
    $percent = [int](100 * $fileIndex / [Math]::Max(1, $files.Count))
    Write-Progress -Activity 'Scanning C# files' -Status $file.FullName -PercentComplete $percent
    $stripped = ConvertTo-StrippedLines -FilePath $file.FullName
    $allFindings += @(Find-ArrayNullWrites -FilePath $file.FullName -Raw $stripped.Raw `
        -Lines $stripped.Lines -TypeKinds $typeKinds -ReportReads:$IncludeReads)
}
Write-Progress -Activity 'Scanning C# files' -Completed

function Format-ElementKind {
    param([string]$Kind)
    switch -Wildcard ($Kind) {
        'unknown'   { 'reference type assumed - kind unknown, verify manually' }
        'interface' { 'interface (reference type)' }
        'record*'   { 'record (reference type)' }
        'class'     { 'class (reference type)' }
        default     { $Kind }
    }
}

foreach ($group in ($allFindings | Group-Object File)) {
    Write-Host ''
    Write-Host $group.Name -ForegroundColor Cyan
    foreach ($f in $group.Group) {
        $kindColor = if ($f.ElementKind -eq 'unknown') { 'DarkYellow' } else { 'Yellow' }
        Write-Host ("  [{0}] line {1}: {2}" -f $f.IssueKind, $f.IssueLine, $f.IssueCode) -ForegroundColor $kindColor
        Write-Host ("    array '{0}' ({1}[], {2}) initialised in line {3}: {4}" -f `
            $f.ArrayName, $f.ElementType, (Format-ElementKind $f.ElementKind), $f.InitLine, $f.InitCode) -ForegroundColor DarkGray
        if ($f.ElementKind -eq 'interface') {
            Write-Host ("    -> element may still be null here, missing '{0}[i] = ...;' (assign a concrete instance)" -f `
                $f.ArrayName) -ForegroundColor DarkGray
        }
        else {
            Write-Host ("    -> element may still be null here, missing '{0}[i] = new {1}();'" -f `
                $f.ArrayName, $f.ElementType) -ForegroundColor DarkGray
        }
    }
}

Write-Host ''
if ($allFindings.Count -gt 0) {
    $confirmed = @($allFindings | Where-Object { $_.ElementKind -ne 'unknown' }).Count
    $unknown = $allFindings.Count - $confirmed
    Write-Host ("{0} potential NullReferenceException site(s) in {1} file(s) - {2} confirmed reference type(s), {3} unknown type(s) ({4} file(s) scanned)." -f `
        $allFindings.Count, @($allFindings | Group-Object File).Count, $confirmed, $unknown, $files.Count) -ForegroundColor Red
}
else {
    Write-Host ("No uninitialised array writes found ({0} file(s) scanned)." -f $files.Count) -ForegroundColor Green
}

if ($ReportPath) {
    $allFindings | Export-Csv -LiteralPath $ReportPath -NoTypeInformation -Encoding UTF8
    Write-Host "Report written to: $ReportPath" -ForegroundColor Gray
}

if ($PassThru) { $allFindings }

if ($allFindings.Count -gt 0) { exit 1 } else { exit 0 }

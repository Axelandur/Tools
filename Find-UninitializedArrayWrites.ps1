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

    'new T[n]' only allocates the array itself. For reference types every element
    stays null until an instance is assigned to it. Any member access on an element
    before that assignment throws a NullReferenceException.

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

# Arrays of these types cannot produce the null-element pattern (value types,
# or types without settable members on the element itself).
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
        [switch]$ReportReads
    )

    $raw = @(Get-Content -LiteralPath $FilePath)
    if ($raw.Count -eq 0) { return @() }

    $inBlock = $false
    $lines = @(foreach ($l in $raw) { Remove-CodeNoise -Line $l -InBlockComment ([ref]$inBlock) })

    $findings = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        foreach ($init in $script:ArrayInitRegex.Matches($lines[$i])) {
            if ($script:SafeElementTypes -contains $init.Groups['type'].Value) { continue }
            $findings += @(Trace-ArrayUsage -Lines $lines -Raw $raw -InitLineIndex $i `
                -Init $init -FilePath $FilePath -ReportReads:$ReportReads)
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

$allFindings = @()
$fileIndex = 0
foreach ($file in $files) {
    $fileIndex++
    $percent = [int](100 * $fileIndex / [Math]::Max(1, $files.Count))
    Write-Progress -Activity 'Scanning C# files' -Status $file.FullName -PercentComplete $percent
    $allFindings += @(Find-ArrayNullWrites -FilePath $file.FullName -ReportReads:$IncludeReads)
}
Write-Progress -Activity 'Scanning C# files' -Completed

foreach ($group in ($allFindings | Group-Object File)) {
    Write-Host ''
    Write-Host $group.Name -ForegroundColor Cyan
    foreach ($f in $group.Group) {
        Write-Host ("  [{0}] line {1}: {2}" -f $f.IssueKind, $f.IssueLine, $f.IssueCode) -ForegroundColor Yellow
        Write-Host ("    array '{0}' ({1}[]) initialised in line {2}: {3}" -f `
            $f.ArrayName, $f.ElementType, $f.InitLine, $f.InitCode) -ForegroundColor DarkGray
        Write-Host ("    -> element may still be null here, missing '{0}[i] = new {1}();'" -f `
            $f.ArrayName, $f.ElementType) -ForegroundColor DarkGray
    }
}

Write-Host ''
if ($allFindings.Count -gt 0) {
    Write-Host ("{0} potential NullReferenceException site(s) found in {1} file(s) ({2} file(s) scanned)." -f `
        $allFindings.Count, @($allFindings | Group-Object File).Count, $files.Count) -ForegroundColor Red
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

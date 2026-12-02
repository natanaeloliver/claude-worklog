<#
.SYNOPSIS
    Cross-demand knowledge registry (knowledge.md at the hub root): what one demand decided that is
    worth knowing in the next one about the same object. Shared by the inject hook (Get-KnowledgeBlock)
    and scripts/knowledge.ps1 (seed, check, closing). Format and rules: README, "Knowledge registry".
#>

$script:KnowledgePrefix = 'K'

# Rows inside a fenced code block are examples of the format, never entries.
function Get-UnfencedLines {
    param([string[]]$Lines)
    $inFence = $false
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i].TrimStart().StartsWith('```') -or $Lines[$i].TrimStart().StartsWith('~~~')) { $inFence = -not $inFence; continue }
        if (-not $inFence) { [pscustomobject]@{ Number = $i + 1; Text = $Lines[$i] } }
    }
}

function Read-KnowledgeRegistry {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $names = 'Id', 'Type', 'Object', 'Area', 'Rule', 'Origin', 'State', 'Destination'
    @(foreach ($l in (Get-UnfencedLines @(Get-Content -LiteralPath $Path -Encoding utf8))) {
        if (-not $l.Text.TrimStart().StartsWith("| $script:KnowledgePrefix-")) { continue }
        $cols = @($l.Text.Trim().Trim('|').Split('|') | ForEach-Object { $_.Trim() })
        if ($cols.Count -lt 8) { continue }
        $digits = $cols[0] -replace '\D', ''
        $e = [ordered]@{ Line = $l.Number; Num = $(if ($digits) { [int]$digits } else { 0 }) }
        for ($i = 0; $i -lt 8; $i++) { $e[$names[$i]] = $cols[$i] }
        [pscustomobject]$e
    })
}

function Get-ObjectNames {
    param([string]$Field)
    @([regex]::Matches($Field, '`([^`]+)`') | ForEach-Object { $_.Groups[1].Value.Trim() } | Where-Object { $_ })
}

# Never throws: the demand's context matters more than the registry, so any failure is an empty block.
function Get-KnowledgeBlock {
    param([string]$RegistryPath, [string]$ContextText, [int]$Max = 5)
    try {
        $hits = @(foreach ($e in (Read-KnowledgeRegistry -Path $RegistryPath)) {
            if ($e.State -notmatch '^active') { continue }
            $cited = @(Get-ObjectNames $e.Object | Where-Object {
                [regex]::IsMatch($ContextText, '(?<!\w)' + [regex]::Escape($_) + '(?!\w)', 'IgnoreCase')
            })
            if ($cited.Count -eq 0) { continue }
            $names = ($cited | ForEach-Object { "``$_``" }) -join ', '
            [pscustomobject]@{ Num = $e.Num; Text = "- $($e.Id) [$($e.Type)] ${names}: $($e.Rule) ($($e.Origin))" }
        })
        if ($hits.Count -eq 0) { return '' }
        # Newest first by the NUMBER: as strings, K-099 sorts above K-100.
        $sorted = @($hits | Sort-Object Num -Descending)
        $block = "=== KNOWLEDGE REGISTRY: what other demands already decided about the objects of this one ===`n"
        $block += (($sorted | Select-Object -First $Max | ForEach-Object { $_.Text }) -join "`n")
        if ($sorted.Count -gt $Max) { $block += "`n(+$($sorted.Count - $Max) more in the registry)" }
        return $block
    } catch {
        return ''
    }
}

# Table rows under a heading (## to ####) that contains "decis", up to the next heading of the same
# or a higher level. Header and separator rows are skipped.
function Get-DecisionRows {
    param([Parameter(Mandatory)][string]$WorklogsDir)
    @(foreach ($dir in @(Get-ChildItem -LiteralPath $WorklogsDir -Directory -EA SilentlyContinue | Sort-Object Name)) {
        $ctx = Join-Path $dir.FullName 'CONTEXT.md'
        if (-not (Test-Path -LiteralPath $ctx)) { continue }
        $level = 0
        foreach ($l in (Get-UnfencedLines @(Get-Content -LiteralPath $ctx -Encoding utf8))) {
            if ($l.Text -match '^(#{2,4})\s+(.*)') {
                $depth = $Matches[1].Length
                if ($Matches[2] -match 'decis') { $level = $depth }
                elseif ($level -and $depth -le $level) { $level = 0 }
                continue
            }
            $t = $l.Text.Trim()
            if ($level -and $t.StartsWith('|') -and $t -notmatch '^\|[\s|:-]+\|?$' -and $t -notmatch '^\|\s*(#\s*\|\s*)?Decis') {
                [pscustomobject]@{ Demand = $dir.Name; Line = $l.Number; Text = $t }
            }
        }
    })
}

# A row's objects: backticked identifiers with an underscore and 5+ characters. A plain word would
# match everything and group unrelated decisions.
function Get-RowObjects {
    param([string]$Text)
    @(foreach ($frag in (Get-ObjectNames $Text)) {
        foreach ($m in [regex]::Matches($frag, '[A-Za-z][A-Za-z0-9_]*')) {
            if ($m.Value.Contains('_') -and $m.Value.Length -ge 5) { $m.Value.ToLower() }
        }
    }) | Select-Object -Unique
}

function Get-SeedGroups {
    param([Parameter(Mandatory)][string]$WorklogsDir)
    $groups = @{}
    foreach ($r in (Get-DecisionRows -WorklogsDir $WorklogsDir)) {
        foreach ($o in (Get-RowObjects $r.Text)) {
            if (-not $groups.ContainsKey($o)) { $groups[$o] = [System.Collections.Generic.List[object]]::new() }
            $groups[$o].Add($r)
        }
    }
    return $groups
}

# Ids minted as "highest + 1" collide when parallel sessions write the registry at the same time.
function Get-DuplicateIds {
    param([object[]]$Entries)
    @($Entries | Group-Object Id | Where-Object { $_.Count -gt 1 } | ForEach-Object {
        [pscustomobject]@{ Id = $_.Name; Lines = @($_.Group | ForEach-Object { $_.Line }) }
    })
}

# {demand}:{line} for every origin pointing at a CONTEXT.md, ranges expanded; other origins ignored.
function Get-ContextOrigins {
    param([string]$Origin)
    @(foreach ($m in [regex]::Matches($Origin, '([\w.-]+)/CONTEXT\.md:(\d+)(?:-(\d+))?')) {
        $a = [int]$m.Groups[2].Value
        $b = if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { $a }
        foreach ($n in $a..$b) { "$($m.Groups[1].Value):$n" }
    }) | Select-Object -Unique
}

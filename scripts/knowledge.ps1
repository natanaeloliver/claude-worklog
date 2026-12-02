<#
.SYNOPSIS
    Maintenance of the cross-demand knowledge registry (knowledge.md at the hub root). The injection
    itself is done by the inject hook; this script only reads.

.PARAMETER Action
    seed    -- groups the decision tables of every worklogs/*/CONTEXT.md by the object they cite and
               prints the groups with decisions from -Min demands or more. Writes nothing: a person
               reads the output and decides what goes into the registry.
    check   -- exit 1 if two rows share an id, or if a registry case whose origins sit in the
               CONTEXT.md of two or more demands is no longer found together by the seeder.
    closing -- exit 1 if the demand's session_log.md / CONTEXT.md lacks a "Knowledge: K-NNN" or
               "Knowledge: none" line. Run it when a demand is closed.

.EXAMPLE
    .\knowledge.ps1 seed
    .\knowledge.ps1 check
    .\knowledge.ps1 closing -Ticket PROJ-001
#>
param(
    [Parameter(Mandatory)][ValidateSet('seed', 'check', 'closing')][string]$Action,
    [string]$Ticket,
    [int]$Min = 2
)

$worklogRoot = if ($env:WORKLOG_PATH) { $env:WORKLOG_PATH } else { $PSScriptRoot | Split-Path -Parent }
$registry    = "$worklogRoot\knowledge.md"
$worklogs    = "$worklogRoot\worklogs"
. "$PSScriptRoot\knowledge_lib.ps1"

function Get-DemandCount { param($Rows) @($Rows | ForEach-Object { $_.Demand } | Select-Object -Unique).Count }

if ($Action -eq 'seed') {
    $groups = Get-SeedGroups -WorklogsDir $worklogs
    $kept = @($groups.GetEnumerator() | Where-Object { (Get-DemandCount $_.Value) -ge $Min } |
        Sort-Object @{ Expression = { Get-DemandCount $_.Value }; Descending = $true }, Name)
    foreach ($g in $kept) {
        Write-Host "=== $($g.Name)  ($(Get-DemandCount $g.Value) demands)" -ForegroundColor Cyan
        foreach ($r in $g.Value) {
            $t = $r.Text -replace ' +', ' '
            if ($t.Length -gt 150) { $t = $t.Substring(0, 150) }
            Write-Host "  $($r.Demand)/CONTEXT.md:$($r.Line)  $t"
        }
    }
    Write-Host ""
    Write-Host "$($kept.Count) group(s) with decisions from $Min+ demands, in $(@(Get-DecisionRows -WorklogsDir $worklogs).Count) decision row(s). Nothing was written."
    exit 0
}

if ($Action -eq 'check') {
    $entries = @(Read-KnowledgeRegistry -Path $registry)
    $failures = 0
    foreach ($d in (Get-DuplicateIds $entries)) {
        $failures++
        Write-Host "ERROR $($d.Id) appears $($d.Lines.Count) times (lines $($d.Lines -join ', ')): the id stays with the row that code cites, otherwise with the one minted first. Renumber the other only after the sessions involved have closed, and record the renumbering in the registry." -ForegroundColor Red
    }

    $members = @{}
    foreach ($r in (Get-DecisionRows -WorklogsDir $worklogs)) {
        foreach ($o in (Get-RowObjects $r.Text)) {
            if (-not $members.ContainsKey($o)) { $members[$o] = @{} }
            $members[$o]["$($r.Demand):$($r.Line)"] = $true
        }
    }
    $byId = @{}
    foreach ($e in $entries) { $byId[$e.Id] = $e }
    $cases = 0
    foreach ($e in $entries) {
        if ($e.State -match '^superseded') { continue }
        # The case is the entry plus every entry it superseded: together they hold both sides.
        $family = @($e.Id) + @($entries | Where-Object { $_.State -match "^superseded by $([regex]::Escape($e.Id))\b" } | ForEach-Object { $_.Id })
        $origins = @($family | ForEach-Object { Get-ContextOrigins $byId[$_].Origin } | Select-Object -Unique)
        if (@($origins | ForEach-Object { $_.Split(':')[0] } | Select-Object -Unique).Count -lt 2) { continue }
        $cases++
        $name = $family -join ' + '
        $group = $members.Keys | Sort-Object | Where-Object { $m = $members[$_]; @($origins | Where-Object { -not $m.ContainsKey($_) }).Count -eq 0 } | Select-Object -First 1
        if ($group) {
            Write-Host ("  ok      {0,-20} {1} decisions, group ``{2}``" -f $name, $origins.Count, $group)
        } else {
            $failures++
            Write-Host ("  MISSED  {0,-20} no group holds {1}" -f $name, (($origins | Sort-Object) -join ', ')) -ForegroundColor Red
        }
    }
    Write-Host ""
    Write-Host "$($entries.Count) registry row(s), $cases case(s) checked against the seeder, $failures failure(s)"
    exit $(if ($failures) { 1 } else { 0 })
}

if (-not $Ticket) { Write-Host "ERROR: closing requires -Ticket." -ForegroundColor Red; exit 2 }
$dir = "$worklogs\$Ticket"
if (-not (Test-Path $dir)) { Write-Host "ERROR: demand folder not found: $dir" -ForegroundColor Red; exit 2 }
$declared = @('session_log.md', 'CONTEXT.md') | Where-Object {
    (Test-Path "$dir\$_") -and ((Get-Content "$dir\$_" -Raw -Encoding utf8) -match '(?im)^\s*Knowledge:\s*(K-\d+(\s*,\s*K-\d+)*|none)\s*$')
}
if ($declared) {
    Write-Host "ok: $Ticket declares its knowledge ($(@($declared)[0]))"
    exit 0
}
Write-Host "WARNING: $Ticket has no 'Knowledge: K-NNN' or 'Knowledge: none' line. Writing 'none' is a decision; leaving it out is not." -ForegroundColor Yellow
exit 1

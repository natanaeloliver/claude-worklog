<#
.SYNOPSIS
    Which branch the hub synchronizes with, and the refusal to sync from any other one.

    The pull/push pair used to be hardcoded to `origin main` in three places (the inject hook, the
    Stop hook and new-demand.ps1), and that was wrong in two different ways the moment the checkout
    sat anywhere else: `pull --rebase origin main` rebases the CURRENT branch onto origin/main, and
    `push origin main` ships the local `main` ref rather than HEAD -- so the commit the Stop hook had
    just made never left the machine, silently.

    WORKLOG_BRANCH names the branch instead, defaulting to `main`. Whoever develops the tool itself
    points it at a throwaway branch, so that the auto-commits produced while testing never reach the
    public `main`: a Stop hook once pushed a test commit straight to it (29aa332), which is why that
    branch is protected today.

    One guard covers every case: sync only while HEAD IS the configured branch. Any mismatch -- a
    different branch, a branch that does not exist, a detached HEAD -- skips commit, pull and push
    alike. Failing closed is the whole point. Falling back to `main` would reintroduce exactly what
    the variable exists to prevent, and having the hook `checkout` the branch itself would be worse:
    parallel sessions share ONE working tree, so one of them moving HEAD breaks the others mid-turn.
#>

function Get-SyncTarget {
    param([Parameter(Mandatory)][string]$RepoPath)

    $branch = if ($env:WORKLOG_BRANCH) { $env:WORKLOG_BRANCH.Trim() } else { 'main' }
    # --show-current prints nothing on a detached HEAD, which therefore never matches -- deliberate.
    $head = (git -C $RepoPath branch --show-current 2>$null)
    if ($head) { $head = $head.Trim() }

    # -ceq, not -eq: PowerShell compares strings case-insensitively and git does not. On Windows
    # a loose ref resolves either way (NTFS), so WORKLOG_BRANCH='DEV' over a checkout of 'dev'
    # passed the guard and the local commit happened -- and then `pull --rebase origin DEV` failed
    # with "couldn't find remote ref DEV", so the push never ran and the commit stayed on the
    # machine with nothing said. The wrong case must land in the refusal, which is announced.
    return [pscustomobject]@{
        Branch  = $branch
        Head    = $head
        Matches = ($head -ceq $branch)
    }
}

# Sync alert (ported from upstream, 2026-11-13 there). Written when a pull --rebase hits a REAL
# conflict with the shared branch, removed by the first push that succeeds. It is per machine, in
# TEMP, and hooks/windows/hook_sync_alert.ps1 shows it on EVERY message until it is gone: the inject
# hook only speaks on the first message, and a conflict means nothing from this machine reaches the
# team until a human resolves it. Measured upstream before deciding to warn instead of auto-resolve:
# 0 aborted rebases in a month, and 13 files edited by two people on the same day in 3 months, almost
# all of them structure. "Local wins" would let a teammate's stale copy overwrite a structural change.
$script:SyncAlertFile = "$env:TEMP\claude_worklog_sync_alert.txt"

function Set-SyncAlert {
    param([string]$Reason)
    $since = if (Test-Path $script:SyncAlertFile) {
        (Get-Content $script:SyncAlertFile -Encoding utf8 -TotalCount 1) -replace '^since: ', ''
    } else { Get-Date -Format 'yyyy-MM-dd HH:mm' }
    [System.IO.File]::WriteAllText($script:SyncAlertFile, "since: $since`nreason: $Reason`n", (New-Object System.Text.UTF8Encoding $false))
}

<#
.SYNOPSIS
    Sync-Worklog: the ONE path that syncs the hub with its branch -- commit everything, then
    pull --rebase, then push. Returns $true only when the push went through.

    The Stop hook, the inject hook and new-demand.ps1 all call it. Upstream they had drifted into
    three versions, and two were wrong in ways that only show with parallel sessions:
      - new-demand.ps1 pulled BEFORE committing (and outside the mutex): any uncommitted file from
        another session made `pull --rebase` refuse to start, so the new demand was never pushed --
        silently, two demands in one afternoon upstream.
      - the inject hook used `--autostash`. Parallel sessions share ONE working tree, so the stash
        takes the other sessions' uncommitted files off the disk for a few seconds, under their feet.
    So: commit first, never stash. On a conflict the rebase is ABORTED (never left stuck, it breaks
    every later hook), the commit stays local and goes up on the next sync, and the alert above is
    written -- but only when the conflict is real. An empty conflict list means the rebase never
    started (network, VPN, no remote), which is transient and must not raise an alert.

    Honors WORKLOG_BRANCH through Get-SyncTarget: off the configured branch nothing is committed,
    pulled or pushed. That refusal is announced by the inject hook on the first message and does NOT
    raise the per-message alert -- it is a configuration, not a conflict waiting for a human.

    -Silent sends every byte of git output to Out-Null. The inject hook needs it, and it is
    load-bearing there, not tidiness: `2>$null` silences stderr, but the DIFFSTAT of a fast-forward
    goes to STDOUT -- the stream the hook uses for its additionalContext JSON. Past the harness's
    stdout cap only a ~2KB preview is injected, which cuts off before the JSON (measured upstream on
    2026-09-03: 19.8KB of stdout, ~18KB of it diffstat). No `2>&1` anywhere: on PowerShell 5.1 it
    wraps stderr lines (an SSH warning, say) into NativeCommandError records.
#>
function Sync-Worklog {
    param(
        [Parameter(Mandatory)][string]$RepoPath,
        [Parameter(Mandatory)][string]$Message,
        [int]$MutexTimeoutMs = 30000,
        [switch]$Silent
    )
    $target = Get-SyncTarget -RepoPath $RepoPath
    if (-not $target.Matches) { return $false }
    $branch = $target.Branch

    # git output never reaches the function's pipeline, or the return value becomes an array.
    $git = if ($Silent) { { git -C $RepoPath @args 2>$null | Out-Null } } else { { git -C $RepoPath @args | Out-Host } }

    # The WHOLE sequence runs under the global mutex (the same one that guards active_demands.txt):
    # two concurrent `git` processes on the same .git give index.lock / rejected push / stuck rebase.
    # If it cannot be acquired, proceed anyway -- better to sync without the lock than never.
    $mutex = New-Object System.Threading.Mutex($false, "Global\ClaudeWorklogStateLock")
    $acquired = $false
    $pushOk = $false
    try {
        try { $acquired = $mutex.WaitOne($MutexTimeoutMs) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }

        $pending = @(git -C $RepoPath status --porcelain 2>$null | Where-Object { $_ })
        if ($pending.Count -gt 0) {
            # Strip the double quotes --porcelain wraps around names containing spaces: embedded in
            # the message, PowerShell 5.1 mangled them while passing -m to the native git (message
            # split -> "pathspec did not match" -> commit failed -> files stayed staged -> pull
            # --rebase failed -> nothing was ever pushed). The message goes through a file (-F).
            $list = ($pending | Select-Object -First 10 | ForEach-Object { $_.TrimStart() -replace '"', '' }) -join ', '
            if ($pending.Count -gt 10) { $list += " ... and $($pending.Count - 10) more" }
            & $git add -A
            $msgFile = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllText($msgFile, "$Message - $list", (New-Object System.Text.UTF8Encoding $false))
            & $git commit -F $msgFile
            Remove-Item $msgFile -Force -ErrorAction SilentlyContinue
        }

        & $git pull --rebase origin $branch
        if ($LASTEXITCODE -eq 0) {
            & $git push origin $branch
            $pushOk = ($LASTEXITCODE -eq 0)
            if ($pushOk -and (Test-Path $script:SyncAlertFile)) { Remove-Item $script:SyncAlertFile -Force -ErrorAction SilentlyContinue }
        } else {
            # Conflicted files only exist while the rebase is stopped: read them BEFORE the abort.
            $conflicts = @(git -C $RepoPath diff --name-only --diff-filter=U 2>$null | Where-Object { $_ })
            & $git rebase --abort
            if ($conflicts.Count -gt 0) {
                Set-SyncAlert ("conflict with origin/$branch in: " + ($conflicts -join ', ') + ". Commits from this machine do not reach the team until it is resolved.")
                if (-not $Silent) { Write-Warning "pull --rebase conflicted in $($conflicts -join ', '): rebase aborted, alert written." }
            }
        }

        # Sync stamp, read by the NEXT turn's inject hook to skip its own sync when this one is
        # recent. Per MACHINE, not per session: every session shares the same working tree.
        Set-Content "$env:TEMP\claude_worklog_sync.stamp" -Value (Get-Date -Format 'o') -Encoding utf8
    } finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    return $pushOk
}

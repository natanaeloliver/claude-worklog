<#
.SYNOPSIS
    UserPromptSubmit hook -- shows, on EVERY message, the stuck-sync alert written by Sync-Worklog.
.DESCRIPTION
    Sync-Worklog (scripts/sync_lib.ps1) aborts the rebase on a real conflict with the shared branch
    and writes %TEMP%\claude_worklog_sync_alert.txt; the first push that succeeds deletes it. This is
    a separate hook, not a slot in the inject hook, because the inject hook only speaks on the first
    message of a session, and the alert has to keep showing until the conflict is resolved.
    No file, no output.
#>
try { [Console]::In.ReadToEnd() | Out-Null } catch {}

$alert = "$env:TEMP\claude_worklog_sync_alert.txt"
if (-not (Test-Path $alert)) { exit 0 }

$text = (Get-Content $alert -Encoding utf8 -Raw).Trim()
$msg = @"
=== ALERT: THE WORKLOG ON THIS MACHINE IS NOT REACHING THE SHARED BRANCH ===
$text
Tell the user before anything else and resolve it with them, without stash:
  git -C <worklog> pull --rebase origin <branch>  ->  resolve the conflicted files with the user  ->  git add  ->  git rebase --continue  ->  git push origin <branch>
The alert clears itself on the next sync whose push succeeds (Stop hook).
"@

# Plain-text output (not JSON), so the inject hook's \uXXXX escaping does not apply: a conflicted
# file name may carry non-ASCII, and Write-Output would encode it with the console's OEM code page.
# Write UTF-8 bytes straight to the stdout handle instead.
$bytes = [System.Text.Encoding]::UTF8.GetBytes($msg)
$stdout = [Console]::OpenStandardOutput()
$stdout.Write($bytes, 0, $bytes.Length)
$stdout.Flush()
exit 0

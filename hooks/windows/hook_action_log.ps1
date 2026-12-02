<#
.SYNOPSIS
    PostToolUse hook -- appends one line per file written in the session to logs/actions.jsonl,
    including writes made through the shell (Bash, PowerShell), which a Write|Edit matcher never
    sees. Auto mode prefers the shell for edits, so without this the log is poorest where it matters.

    For a shell command the text only RAISES candidates; the file system CONFIRMS them: a candidate
    is kept only if it exists and its mtime changed in the last $windowSeconds. Without that, a
    heredoc or a script that merely MENTIONS `> notes.md` or open("x.md", "w") becomes a logged write.
    Deliberately left out: a path held in a variable (nothing literal to extract), and anything
    written outside the session. This is a measure of activity, not an audit trail -- anything that
    must decide whether a file was written should read the file's mtime, never this log.

    Never blocks the tool: every failure exits 0 with no output.
#>

$windowSeconds = 90
$ext = '\.(?:md|txt|json|jsonl|csv|yml|yaml|toml|ini|conf|xml|html|css|js|ts|py|ps1|psm1|sh|sql)(?![\w.])'
$target = "['""]?([^\s'""|;&<>()]+$ext)['""]?"
$patterns = @(
    ">>?\s*$target"
    "\bsed\s+-i\S*\s+(?:-e\s+\S+\s+)*(?:'[^']*'|""[^""]*""|\S+)\s+$target"
    "\btee\s+(?:-a\s+)?$target"
    "\b(?:cp|mv|Copy-Item|Move-Item)\s+(?:-\w+\s+)*\S+\s+(?:-Destination\s+)?$target"
    "\bopen\(\s*$target\s*,\s*['""][wa]"
    "\b(?:Set-Content|Add-Content|Out-File)\b(?:\s+-(?:Path|FilePath|LiteralPath))?\s+$target"
    "\[(?:System\.)?IO\.File\]::(?:Write|Append)All\w+\(\s*$target"
)

try {
    $hookInput = [Console]::In.ReadToEnd() | ConvertFrom-Json
    $tool  = [string]$hookInput.tool_name
    $toolIn = $hookInput.tool_input
    $cwd   = if ($hookInput.cwd) { [string]$hookInput.cwd } else { (Get-Location).Path }

    $files = @()
    if ($tool -in 'Write', 'Edit', 'MultiEdit', 'NotebookEdit') {
        $p = if ($toolIn.file_path) { $toolIn.file_path } else { $toolIn.notebook_path }
        if ($p) { $files = @([string]$p) }
    } elseif ($tool -in 'Bash', 'PowerShell') {
        $command = [string]$toolIn.command
        $candidates = @(foreach ($pat in $patterns) {
            foreach ($m in [regex]::Matches($command, $pat)) { $m.Groups[1].Value }
        }) | Where-Object { $_ -and $_ -notmatch '\$' -and $_ -notmatch '^/(dev|tmp)/' } | Select-Object -Unique

        $now = Get-Date
        $files = @(foreach ($c in $candidates) {
            # Git Bash paths (/c/Users/...) must become C:\Users\... before they mean anything here.
            if ($c -match '^/([a-zA-Z])/(.*)$') { $c = "$($Matches[1]):\$($Matches[2])" }
            $full = if ([System.IO.Path]::IsPathRooted($c)) { $c } else { Join-Path $cwd $c }
            $item = Get-Item -LiteralPath $full -EA SilentlyContinue
            if ($item -and -not $item.PSIsContainer -and ($now - $item.LastWriteTime).TotalSeconds -le $windowSeconds) {
                $item.FullName
            }
        })
    }
    if ($files.Count -eq 0) { exit 0 }

    $worklogRoot = if ($env:WORKLOG_PATH) { $env:WORKLOG_PATH } else {
        Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    }
    # The demand is the session's own demand file or nothing: never inferred from shared state.
    $ticket = $null
    $demandFile = "$env:TEMP\claude_demand_$($hookInput.session_id).txt"
    if ($hookInput.session_id -and (Test-Path $demandFile)) {
        $ticket = @(Get-Content $demandFile -Encoding utf8 | Where-Object { $_.Trim() })[0]
        if ($ticket) { $ticket = $ticket.Trim() }
    }

    $logDir = "$worklogRoot\logs"
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
    $stamp = (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz")
    $text = (@($files | Select-Object -Unique | ForEach-Object {
        [ordered]@{ timestamp = $stamp; session_id = $hookInput.session_id; ticket = $ticket; tool = $tool; file = [string]$_ } |
            ConvertTo-Json -Compress
    }) -join "`r`n") + "`r`n"

    $mutex = New-Object System.Threading.Mutex($false, "Global\ClaudeWorklogStateLock")
    $acquired = $false
    try {
        try { $acquired = $mutex.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
        # No BOM: a BOM on line 1 breaks line-by-line JSON readers (see hook_stop_failure_log.ps1).
        [System.IO.File]::AppendAllText("$logDir\actions.jsonl", $text, (New-Object System.Text.UTF8Encoding $false))
    } finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
} catch {}

exit 0

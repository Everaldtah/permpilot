<#
    Shared plumbing for the PermPilot hook and console.

    Every Claude Code session runs its own hook process, but they all post into
    one queue directory and one console window. The queue is the IPC channel:

        <id>.req.json   written by a hook, consumed by the console
        <id>.res.json   written by the console, consumed by the waiting hook

    File-based rather than pipes so a crashed console can never wedge a hook -
    the hook simply reaches its own deadline and falls back to the terminal.
#>

$PP_HomeDir    = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$PP_Root       = Join-Path $PP_HomeDir '.permpilot'
$PP_ConfigPath = Join-Path $PP_Root 'config.json'
$PP_LogPath    = Join-Path $PP_Root 'permpilot.log'
$PP_StateRoot  = Join-Path $env:LOCALAPPDATA 'PermPilot'
$PP_QueueDir   = Join-Path $PP_StateRoot 'queue'
$PP_SessionDir = Join-Path $PP_StateRoot 'sessions'
$PP_ConsoleMutexName = 'Local\PermPilotConsole'

function Write-PermPilotLog {
    param([string]$Message)
    try {
        if (-not (Test-Path $PP_Root)) { New-Item -ItemType Directory -Path $PP_Root -Force | Out-Null }
        "$(Get-Date -Format 's')  [$PID] $Message" | Add-Content -Path $PP_LogPath -Encoding utf8
    } catch { }
}

function Initialize-PermPilotDirs {
    foreach ($dir in @($PP_QueueDir, $PP_SessionDir)) {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
}

$PP_DefaultConfig = [ordered]@{
    enabled                = $true
    tools                  = @('Write', 'Edit', 'MultiEdit', 'NotebookEdit', 'Bash', 'PowerShell')
    timeoutSeconds         = 300
    stealFocus             = $true
    sound                  = $true
    maxPreviewLines        = 400
    cardPreviewLines       = 14
    consoleIdleExitSeconds = 120
    hideConsoleWindow      = $true
    showSessionTask        = $true
    neverPrompt            = @(
        '^\s*git\s+(status|diff|log|show|branch)\b',
        '^\s*(ls|pwd|cat|head|tail|echo|which|whoami)\b',
        '^\s*Get-(ChildItem|Content|Location|Command)\b'
    )
}

function Get-PermPilotSettings {
    $cfg = [ordered]@{}
    foreach ($key in $PP_DefaultConfig.Keys) { $cfg[$key] = $PP_DefaultConfig[$key] }
    if (Test-Path $PP_ConfigPath) {
        try {
            $user = Get-Content -Raw -Path $PP_ConfigPath | ConvertFrom-Json
            foreach ($key in @($cfg.Keys)) {
                if ($null -ne $user.PSObject.Properties[$key]) { $cfg[$key] = $user.$key }
            }
        } catch { Write-PermPilotLog "config unreadable, using defaults: $($_.Exception.Message)" }
    }
    return $cfg
}

# --- session identity ------------------------------------------------------
function Get-PermPilotSessionLabel {
    param([string]$SessionId, [string]$Cwd)
    $folder = if ($Cwd) { Split-Path -Leaf $Cwd } else { 'claude' }
    $short  = if ($SessionId -and $SessionId.Length -ge 6) { $SessionId.Substring(0, 6) } else { $SessionId }
    return "$folder~$short"
}

# Best-effort "what is this session working on", pulled from the first user
# message in the transcript. Purely cosmetic - never let it break a prompt.
function Get-PermPilotSessionTask {
    param([string]$TranscriptPath)
    if (-not $TranscriptPath) { return '' }
    try {
        if (-not (Test-Path -LiteralPath $TranscriptPath)) { return '' }
        foreach ($line in (Get-Content -LiteralPath $TranscriptPath -TotalCount 60 -ErrorAction Stop)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $obj = $null
            try { $obj = $line | ConvertFrom-Json } catch { continue }
            if ($obj.type -ne 'user') { continue }
            $content = $obj.message.content
            $text = ''
            if ($content -is [string]) {
                $text = $content
            } else {
                foreach ($part in @($content)) {
                    if ($part.type -eq 'text' -and $part.text) { $text = $part.text; break }
                }
            }
            $text = ($text -replace '\s+', ' ').Trim()
            if ($text -and -not $text.StartsWith('<')) {
                if ($text.Length -gt 90) { $text = $text.Substring(0, 90) + '...' }
                return $text
            }
        }
    } catch { }
    return ''
}

# --- session-wide grants ---------------------------------------------------
function Get-PermPilotSessionFlagPath {
    param([string]$SessionId)
    if (-not $SessionId) { return $null }
    $safe = ($SessionId -replace '[^A-Za-z0-9\-_]', '_')
    return (Join-Path $PP_SessionDir "$safe.allow")
}

function Grant-PermPilotSession {
    param([string]$SessionId)
    $path = Get-PermPilotSessionFlagPath -SessionId $SessionId
    if (-not $path) { return }
    Initialize-PermPilotDirs
    Set-Content -Path $path -Value (Get-Date -Format 's') -Encoding utf8
}

function Test-PermPilotSessionGranted {
    param([string]$SessionId)
    $path = Get-PermPilotSessionFlagPath -SessionId $SessionId
    return ($path -and (Test-Path $path))
}

# --- queue -----------------------------------------------------------------
function Write-PermPilotRequest {
    param([hashtable]$Request)
    Initialize-PermPilotDirs
    $path = Join-Path $PP_QueueDir "$($Request.id).req.json"
    $tmp  = "$path.tmp"
    ($Request | ConvertTo-Json -Depth 12) | Out-File -FilePath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $path -Force   # atomic publish
    return $path
}

function Get-PermPilotRequests {
    if (-not (Test-Path $PP_QueueDir)) { return @() }
    $items = foreach ($file in (Get-ChildItem -Path $PP_QueueDir -Filter '*.req.json' -ErrorAction SilentlyContinue | Sort-Object CreationTimeUtc)) {
        try {
            $obj = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json
            $obj | Add-Member -NotePropertyName _path -NotePropertyValue $file.FullName -Force
            $obj
        } catch { }
    }
    return , @($items)
}

function Write-PermPilotResponse {
    param([string]$Id, [ValidateSet('yes', 'session', 'no')][string]$Decision)
    Initialize-PermPilotDirs
    $path = Join-Path $PP_QueueDir "$Id.res.json"
    $tmp  = "$path.tmp"
    (@{ id = $Id; decision = $Decision; answeredUtc = (Get-Date).ToUniversalTime().ToString('o') } |
        ConvertTo-Json -Depth 5) | Out-File -FilePath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Read-PermPilotResponse {
    param([string]$Id)
    $path = Join-Path $PP_QueueDir "$Id.res.json"
    if (-not (Test-Path $path)) { return $null }
    try { return (Get-Content -Raw -LiteralPath $path | ConvertFrom-Json) } catch { return $null }
}

function Remove-PermPilotExchange {
    param([string]$Id)
    foreach ($suffix in @('.req.json', '.res.json')) {
        $path = Join-Path $PP_QueueDir "$Id$suffix"
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
}

# --- console lifecycle -----------------------------------------------------
function Test-PermPilotConsoleRunning {
    $mutex = $null
    try {
        $mutex = New-Object System.Threading.Mutex($false, $PP_ConsoleMutexName)
        $free = $false
        try { $free = $mutex.WaitOne(0) }
        catch [System.Threading.AbandonedMutexException] { $free = $true }
        if ($free) { try { $mutex.ReleaseMutex() } catch { } }
        return (-not $free)
    } catch {
        return $false
    } finally {
        if ($mutex) { $mutex.Dispose() }
    }
}

function Start-PermPilotConsole {
    param([string]$ConsoleScript)
    if (Test-PermPilotConsoleRunning) { return $false }
    try {
        # Launched minimized rather than hidden: some AV products treat a hidden
        # PowerShell launch as suspicious. The console hides its own window on
        # startup instead (see hideConsoleWindow).
        Start-Process -FilePath 'powershell.exe' -WindowStyle Minimized -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$ConsoleScript`""
        ) | Out-Null
        Write-PermPilotLog 'console launched'
        return $true
    } catch {
        Write-PermPilotLog "console launch failed: $($_.Exception.Message)"
        return $false
    }
}

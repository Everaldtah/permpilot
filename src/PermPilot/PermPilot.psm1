<#
    PermPilot - approve Claude Code permission prompts from anywhere on your desktop.

    This module manages the installed hook: configuration, enable/disable,
    registration inside ~/.claude/settings.json, and a demo prompt for testing.
#>

$script:HomeDir    = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$script:PermRoot   = Join-Path $script:HomeDir '.permpilot'
$script:ConfigPath = Join-Path $script:PermRoot 'config.json'
$script:HookPath    = Join-Path $script:PermRoot 'hook\permpilot-hook.ps1'
$script:ConsolePath = Join-Path $script:PermRoot 'hook\permpilot-console.ps1'
$script:SharedPath  = Join-Path $script:PermRoot 'hook\PermPilotShared.ps1'
$script:QueueDir    = Join-Path $env:LOCALAPPDATA 'PermPilot\queue'
$script:Settings   = Join-Path $script:HomeDir '.claude\settings.json'
$script:StateDir   = Join-Path $env:LOCALAPPDATA 'PermPilot\sessions'
$script:LogPath    = Join-Path $script:PermRoot 'permpilot.log'

# --- json plumbing ---------------------------------------------------------
# PS 5.1 has no ConvertFrom-Json -AsHashtable, and settings.json must survive a
# read/modify/write round trip intact, so convert to ordered dictionaries.
function ConvertTo-DeepHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $out = [ordered]@{}
        foreach ($prop in $InputObject.PSObject.Properties) {
            $out[$prop.Name] = ConvertTo-DeepHashtable $prop.Value
        }
        return $out
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string]) {
        $list = @(foreach ($item in $InputObject) { ConvertTo-DeepHashtable $item })
        # The leading comma stops PowerShell unwrapping a single-element array on
        # return - without it a one-hook array in settings.json degrades into a
        # bare object and Claude Code stops recognising it.
        return , $list
    }
    return $InputObject
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return [ordered]@{} }
    $raw = Get-Content -Raw -Path $Path
    if ([string]::IsNullOrWhiteSpace($raw)) { return [ordered]@{} }
    return ConvertTo-DeepHashtable ($raw | ConvertFrom-Json)
}

function Write-JsonFile {
    param([string]$Path, $Data)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    ($Data | ConvertTo-Json -Depth 25) | Out-File -FilePath $Path -Encoding utf8
}

# --- configuration ---------------------------------------------------------
function Get-PermPilotConfig {
    <#
    .SYNOPSIS
        Show the active PermPilot configuration.
    #>
    [CmdletBinding()]
    param()
    if (-not (Test-Path $script:ConfigPath)) {
        Write-Warning "No config at $script:ConfigPath - run the installer first."
        return
    }
    Get-Content -Raw -Path $script:ConfigPath | ConvertFrom-Json
}

function Set-PermPilotConfig {
    <#
    .SYNOPSIS
        Update one or more PermPilot settings.

    .EXAMPLE
        Set-PermPilotConfig -TimeoutSeconds 600 -Sound $false

    .EXAMPLE
        Set-PermPilotConfig -Tools Write,Edit,MultiEdit   # stop prompting for shell commands
    #>
    [CmdletBinding()]
    param(
        [bool]$Enabled,
        [string[]]$Tools,
        [int]$TimeoutSeconds,
        [bool]$StealFocus,
        [bool]$Sound,
        [int]$MaxPreviewLines,
        [string[]]$NeverPrompt
    )
    $cfg = Read-JsonFile $script:ConfigPath
    $map = @{
        Enabled = 'enabled'; Tools = 'tools'; TimeoutSeconds = 'timeoutSeconds'
        StealFocus = 'stealFocus'; Sound = 'sound'; MaxPreviewLines = 'maxPreviewLines'
        NeverPrompt = 'neverPrompt'
    }
    foreach ($key in $map.Keys) {
        if ($PSBoundParameters.ContainsKey($key)) { $cfg[$map[$key]] = $PSBoundParameters[$key] }
    }
    Write-JsonFile -Path $script:ConfigPath -Data $cfg
    Write-Host "PermPilot config updated: $script:ConfigPath" -ForegroundColor Green
    if ($PSBoundParameters.ContainsKey('Tools')) {
        Write-Host "Run Register-PermPilotHook to sync the matcher in settings.json." -ForegroundColor Yellow
    }
    Get-PermPilotConfig
}

function Enable-PermPilot {
    <#
    .SYNOPSIS
        Turn the approval window back on without unregistering the hook.
    #>
    [CmdletBinding()] param()
    $cfg = Read-JsonFile $script:ConfigPath
    $cfg['enabled'] = $true
    Write-JsonFile -Path $script:ConfigPath -Data $cfg
    Write-Host "PermPilot enabled." -ForegroundColor Green
}

function Disable-PermPilot {
    <#
    .SYNOPSIS
        Stop showing the approval window; prompts go back to the terminal.
    #>
    [CmdletBinding()] param()
    $cfg = Read-JsonFile $script:ConfigPath
    $cfg['enabled'] = $false
    Write-JsonFile -Path $script:ConfigPath -Data $cfg
    Write-Host "PermPilot disabled - Claude Code will prompt in the terminal again." -ForegroundColor Yellow
}

# --- hook registration -----------------------------------------------------
function Get-PermPilotHookCommand {
    $path = $script:HookPath -replace '\\', '/'
    return "powershell -NoProfile -ExecutionPolicy Bypass -STA -File `"$path`""
}

function Register-PermPilotHook {
    <#
    .SYNOPSIS
        Add (or refresh) the PermPilot PreToolUse hook in ~/.claude/settings.json.

    .DESCRIPTION
        Existing hooks are preserved. The matcher is derived from the tools list
        in your PermPilot config, and settings.json is backed up first.
    #>
    [CmdletBinding()]
    param([string[]]$Tools)

    if (-not (Test-Path $script:HookPath)) {
        throw "Hook script not found at $script:HookPath - run install.ps1 first."
    }

    if (-not $Tools) {
        $cfg = Read-JsonFile $script:ConfigPath
        $Tools = if ($cfg['tools']) { @($cfg['tools']) } else { @('Write', 'Edit', 'MultiEdit', 'NotebookEdit', 'Bash', 'PowerShell') }
    }
    $cfg = Read-JsonFile $script:ConfigPath
    $timeout = if ($cfg['timeoutSeconds']) { [int]$cfg['timeoutSeconds'] + 15 } else { 315 }

    if (Test-Path $script:Settings) {
        Copy-Item $script:Settings "$script:Settings.permpilot-backup" -Force
    }
    $settings = Read-JsonFile $script:Settings
    if (-not $settings['hooks']) { $settings['hooks'] = [ordered]@{} }
    $hooks = $settings['hooks']

    $existing = @()
    if ($hooks['PreToolUse']) {
        # Drop any previous PermPilot registration so re-running is idempotent.
        $existing = @($hooks['PreToolUse'] | Where-Object {
            $json = $_ | ConvertTo-Json -Depth 10 -Compress
            $json -notmatch 'permpilot'
        })
    }

    $entry = [ordered]@{
        matcher = ($Tools -join '|')
        hooks   = @(
            [ordered]@{
                type          = 'command'
                command       = Get-PermPilotHookCommand
                timeout       = $timeout
                statusMessage = 'Waiting for your approval in PermPilot...'
            }
        )
    }
    $hooks['PreToolUse'] = @($existing + $entry)
    $settings['hooks'] = $hooks
    Write-JsonFile -Path $script:Settings -Data $settings

    Write-Host "PermPilot hook registered in $script:Settings" -ForegroundColor Green
    Write-Host "  matcher: $($entry.matcher)" -ForegroundColor Gray
    Write-Host "  timeout: ${timeout}s" -ForegroundColor Gray
    Write-Host "Restart Claude Code (or run /hooks) to pick up the change." -ForegroundColor Yellow
}

function Unregister-PermPilotHook {
    <#
    .SYNOPSIS
        Remove the PermPilot hook from ~/.claude/settings.json, leaving other hooks alone.
    #>
    [CmdletBinding()] param()
    if (-not (Test-Path $script:Settings)) { Write-Warning 'No settings.json found.'; return }
    Copy-Item $script:Settings "$script:Settings.permpilot-backup" -Force
    $settings = Read-JsonFile $script:Settings
    if ($settings['hooks'] -and $settings['hooks']['PreToolUse']) {
        $kept = @($settings['hooks']['PreToolUse'] | Where-Object {
            ($_ | ConvertTo-Json -Depth 10 -Compress) -notmatch 'permpilot'
        })
        if ($kept.Count -gt 0) {
            $settings['hooks']['PreToolUse'] = $kept
        } else {
            $settings['hooks'].Remove('PreToolUse')
        }
        Write-JsonFile -Path $script:Settings -Data $settings
        Write-Host 'PermPilot hook removed.' -ForegroundColor Green
    } else {
        Write-Host 'PermPilot hook was not registered.' -ForegroundColor Gray
    }
}

# --- session state ---------------------------------------------------------
function Clear-PermPilotSession {
    <#
    .SYNOPSIS
        Revoke every "allow all during this session" grant.
    #>
    [CmdletBinding()] param()
    if (Test-Path $script:StateDir) {
        Get-ChildItem -Path $script:StateDir -Filter '*.allow' -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'Session-wide approvals cleared.' -ForegroundColor Green
}

function Get-PermPilotLog {
    <#
    .SYNOPSIS
        Tail the PermPilot decision log.
    #>
    [CmdletBinding()] param([int]$Tail = 40)
    if (-not (Test-Path $script:LogPath)) { Write-Host 'No log yet.' -ForegroundColor Gray; return }
    Get-Content -Path $script:LogPath -Tail $Tail
}

function Get-PermPilotStatus {
    <#
    .SYNOPSIS
        Report whether PermPilot is installed, registered, and enabled.
    #>
    [CmdletBinding()] param()
    $settings = Read-JsonFile $script:Settings
    $registered = $false
    if ($settings['hooks'] -and $settings['hooks']['PreToolUse']) {
        $registered = (($settings['hooks']['PreToolUse'] | ConvertTo-Json -Depth 10 -Compress) -match 'permpilot')
    }
    $cfg = if (Test-Path $script:ConfigPath) { Get-Content -Raw $script:ConfigPath | ConvertFrom-Json } else { $null }

    $consoleRunning = $false
    try {
        $m = New-Object System.Threading.Mutex($false, 'Local\PermPilotConsole')
        $free = $false
        try { $free = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $free = $true }
        if ($free) { try { $m.ReleaseMutex() } catch { } }
        $consoleRunning = -not $free
        $m.Dispose()
    } catch { }

    [pscustomobject]@{
        HookInstalled   = Test-Path $script:HookPath
        HookRegistered  = $registered
        ConsoleRunning  = $consoleRunning
        QueuedRequests  = @(Get-PermPilotQueue).Count
        Enabled         = if ($cfg) { $cfg.enabled } else { $null }
        Tools           = if ($cfg) { $cfg.tools -join ', ' } else { $null }
        TimeoutSeconds  = if ($cfg) { $cfg.timeoutSeconds } else { $null }
        ActiveSessionGrants = if (Test-Path $script:StateDir) {
            @(Get-ChildItem $script:StateDir -Filter '*.allow' -ErrorAction SilentlyContinue).Count } else { 0 }
        ConfigPath      = $script:ConfigPath
    }
}

# --- demo ------------------------------------------------------------------
function Get-PermPilotQueue {
    <#
    .SYNOPSIS
        List the approval requests currently waiting in the console.
    #>
    [CmdletBinding()] param()
    if (-not (Test-Path $script:QueueDir)) { return }
    Get-ChildItem -Path $script:QueueDir -Filter '*.req.json' -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $r = Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json
            [pscustomobject]@{
                Session = $r.sessionLabel
                Tool    = $r.tool
                Question = $r.question
                Answered = Test-Path (Join-Path $script:QueueDir "$($r.id).res.json")
                Expires = $r.expiresUtc
            }
        } catch { }
    }
}

function Clear-PermPilotQueue {
    <#
    .SYNOPSIS
        Drop every queued request. Waiting hooks fall back to the terminal prompt.
    #>
    [CmdletBinding()] param()
    if (Test-Path $script:QueueDir) {
        Get-ChildItem -Path $script:QueueDir -Filter '*.json' -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'Queue cleared.' -ForegroundColor Green
}

function Test-PermPilot {
    <#
    .SYNOPSIS
        Queue sample requests from two pretend sessions so you can see the
        multi-session console and check it surfaces over your games.

    .DESCRIPTION
        These are real queue entries answered by the real console - only the
        sessions are fake. Nothing is executed whichever button you press.
    #>
    [CmdletBinding()] param([int]$DelaySeconds = 3, [int]$TimeoutSeconds = 180)

    if (-not (Test-Path $script:SharedPath)) { throw "PermPilot is not installed - run install.ps1 first." }
    . $script:SharedPath

    if ($DelaySeconds -gt 0) {
        Write-Host "Switch to another window now - prompting in $DelaySeconds seconds..." -ForegroundColor Cyan
        Start-Sleep -Seconds $DelaySeconds
    }

    $samples = @(
        @{
            session = 'demo-session-alpha'; label = 'riftline-demo~a1b2c3'
            task    = 'add a model profile type and wire it into the loader'
            tool    = 'Write'; question = 'Do you want to create modelProfile.ts?'
            context = 'src/models/modelProfile.ts'
            blocks  = @(@{ label = 'New contents'; kind = 'add'; lines = @(
                'export interface ModelProfile {',
                '  id: string;',
                '  displayName: string;',
                '  contextWindow: number;',
                '}',
                '',
                'export const DEFAULT_PROFILE: ModelProfile = {',
                '  id: "claude-opus-5",',
                '  displayName: "Opus 5",',
                '};') })
        },
        @{
            session = 'demo-session-beta'; label = 'solis-agent~d4e5f6'
            task    = 'run the test suite before deploying'
            tool    = 'Bash'; question = 'Do you want to run npm test -- --run'
            context = 'Bash'
            blocks  = @(
                @{ label = 'What it does'; kind = 'plain'; lines = @('Run the unit test suite once') },
                @{ label = 'Bash command'; kind = 'cmd';   lines = @('npm test -- --run') })
        }
    )

    foreach ($s in $samples) {
        $request = @{
            id           = [guid]::NewGuid().ToString('N')
            sessionId    = $s.session
            sessionLabel = $s.label
            task         = $s.task
            cwd          = 'C:\demo'
            tool         = $s.tool
            question     = $s.question
            context      = $s.context
            blocks       = $s.blocks
            pid          = $PID
            createdUtc   = (Get-Date).ToUniversalTime().ToString('o')
            expiresUtc   = (Get-Date).ToUniversalTime().AddSeconds($TimeoutSeconds).ToString('o')
        }
        Write-PermPilotRequest -Request $request | Out-Null
    }

    Start-PermPilotConsole -ConsoleScript $script:ConsolePath | Out-Null
    Write-Host "Queued 2 demo requests from 2 sessions. Answer them in the PermPilot window." -ForegroundColor Green
    Write-Host "They expire on their own after $TimeoutSeconds seconds." -ForegroundColor DarkGray
}

function Stop-PermPilotConsole {
    <#
    .SYNOPSIS
        Close the PermPilot console. It relaunches on the next request.
    #>
    [CmdletBinding()] param([switch]$KeepQueue)
    if (-not $KeepQueue) { Clear-PermPilotQueue | Out-Null }
    if (-not (Test-Path $script:QueueDir)) { New-Item -ItemType Directory -Path $script:QueueDir -Force | Out-Null }
    Set-Content -Path (Join-Path $script:QueueDir '.stop') -Value (Get-Date -Format 's') -Encoding utf8
    Write-Host 'Console asked to exit; it relaunches on the next request.' -ForegroundColor Green
}

Export-ModuleMember -Function Get-PermPilotConfig, Set-PermPilotConfig, Enable-PermPilot,
    Disable-PermPilot, Register-PermPilotHook, Unregister-PermPilotHook,
    Clear-PermPilotSession, Get-PermPilotLog, Get-PermPilotStatus, Test-PermPilot,
    Get-PermPilotQueue, Clear-PermPilotQueue, Stop-PermPilotConsole

<#
.SYNOPSIS
    PermPilot PreToolUse hook for Claude Code.

.DESCRIPTION
    Claude Code pipes the pending tool call to this script on stdin and waits for
    it to exit. We render the call in a topmost window, wait for the user, and
    answer on stdout with a permissionDecision. Because Claude Code blocks on the
    hook, the approval is fully synchronous - the session resumes the instant the
    window is answered, from whatever app the user happened to be in.

    Fail-open by design: any error, timeout, or unrecognised payload exits 0 with
    no decision, which hands the prompt straight back to the terminal.
#>

$ErrorActionPreference = 'Stop'
$Root       = Split-Path -Parent $MyInvocation.MyCommand.Path
$HomeDir    = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$ConfigPath = Join-Path $HomeDir '.permpilot\config.json'
$StateDir   = Join-Path $env:LOCALAPPDATA 'PermPilot\sessions'
$LogPath    = Join-Path $HomeDir '.permpilot\permpilot.log'

function Write-PermPilotLog {
    param([string]$Message)
    try {
        $dir = Split-Path -Parent $LogPath
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        "$(Get-Date -Format 's')  $Message" | Add-Content -Path $LogPath -Encoding utf8
    } catch { }
}

# Passthrough = "PermPilot has no opinion", which leaves Claude Code's own
# permission flow untouched.
function Exit-Passthrough {
    param([string]$Why = '')
    if ($Why) { Write-PermPilotLog "passthrough: $Why" }
    exit 0
}

function Exit-Decision {
    param([ValidateSet('allow', 'deny')][string]$Decision, [string]$Reason)
    $payload = @{
        hookSpecificOutput = @{
            hookEventName            = 'PreToolUse'
            permissionDecision       = $Decision
            permissionDecisionReason = $Reason
        }
    }
    Write-Output ($payload | ConvertTo-Json -Depth 6 -Compress)
    Write-PermPilotLog "decision: $Decision ($Reason)"
    exit 0
}

$DefaultConfig = [ordered]@{
    enabled         = $true
    tools           = @('Write', 'Edit', 'MultiEdit', 'NotebookEdit', 'Bash', 'PowerShell')
    timeoutSeconds  = 300
    stealFocus      = $true
    sound           = $true
    maxPreviewLines = 400
    neverPrompt     = @(
        '^\s*git\s+(status|diff|log|show|branch)\b',
        '^\s*(ls|pwd|cat|head|tail|echo|which|whoami)\b',
        '^\s*Get-(ChildItem|Content|Location|Command)\b'
    )
}

function Get-PermPilotConfigOrDefault {
    # OrderedDictionary has no Clone() on PS 5.1, so copy key by key.
    $cfg = [ordered]@{}
    foreach ($key in $DefaultConfig.Keys) { $cfg[$key] = $DefaultConfig[$key] }
    if (Test-Path $ConfigPath) {
        try {
            $user = Get-Content -Raw -Path $ConfigPath | ConvertFrom-Json
            foreach ($key in @($cfg.Keys)) {
                if ($null -ne $user.PSObject.Properties[$key]) { $cfg[$key] = $user.$key }
            }
        } catch {
            Write-PermPilotLog "config unreadable, using defaults: $($_.Exception.Message)"
        }
    }
    return $cfg
}

function Get-Snippet {
    param($Text)
    if ($null -eq $Text) { return @() }
    return ([string]$Text) -split "`r?`n"
}

# Turn a tool call into a headline plus the blocks the window renders.
function Build-Presentation {
    param([string]$ToolName, $ToolInput)

    $name = { param($p) if ($p) { Split-Path -Leaf ([string]$p) } else { '(unknown)' } }

    switch -Regex ($ToolName) {
        '^Write$' {
            $file = $ToolInput.file_path
            $exists = $false
            try { $exists = Test-Path -LiteralPath $file } catch { }
            $verb = if ($exists) { 'overwrite' } else { 'create' }
            return @{
                Question = "Do you want to $verb $(& $name $file)?"
                Context  = [string]$file
                Blocks   = @(@{ Label = 'New contents'; Kind = 'add'; Lines = (Get-Snippet $ToolInput.content) })
            }
        }
        '^(Edit|MultiEdit)$' {
            $file = $ToolInput.file_path
            $blocks = @()
            if ($ToolInput.edits) {
                $i = 1
                foreach ($edit in $ToolInput.edits) {
                    $blocks += @{ Label = "Edit $i - remove"; Kind = 'remove'; Lines = (Get-Snippet $edit.old_string) }
                    $blocks += @{ Label = "Edit $i - add";    Kind = 'add';    Lines = (Get-Snippet $edit.new_string) }
                    $i++
                }
            } else {
                $blocks += @{ Label = 'Remove'; Kind = 'remove'; Lines = (Get-Snippet $ToolInput.old_string) }
                $blocks += @{ Label = 'Add';    Kind = 'add';    Lines = (Get-Snippet $ToolInput.new_string) }
            }
            return @{
                Question = "Do you want to edit $(& $name $file)?"
                Context  = [string]$file
                Blocks   = $blocks
            }
        }
        '^NotebookEdit$' {
            return @{
                Question = "Do you want to edit $(& $name $ToolInput.notebook_path)?"
                Context  = [string]$ToolInput.notebook_path
                Blocks   = @(@{ Label = "Cell $($ToolInput.cell_id) ($($ToolInput.edit_mode))"; Kind = 'add'
                                Lines = (Get-Snippet $ToolInput.new_source) })
            }
        }
        '^(Bash|PowerShell)$' {
            $cmd = [string]$ToolInput.command
            $head = ($cmd -split "`r?`n")[0]
            if ($head.Length -gt 60) { $head = $head.Substring(0, 60) + '...' }
            $blocks = @(@{ Label = "$ToolName command"; Kind = 'cmd'; Lines = (Get-Snippet $cmd) })
            if ($ToolInput.description) {
                $blocks = @(@{ Label = 'What it does'; Kind = 'plain'; Lines = (Get-Snippet $ToolInput.description) }) + $blocks
            }
            return @{
                Question = "Do you want to run $head ?"
                Context  = $ToolName
                Blocks   = $blocks
            }
        }
        default {
            return @{
                Question = "Do you want to allow $ToolName?"
                Context  = $ToolName
                Blocks   = @(@{ Label = 'Tool input'; Kind = 'plain'
                                Lines = (Get-Snippet ($ToolInput | ConvertTo-Json -Depth 8)) })
            }
        }
    }
}

# ---------------------------------------------------------------------------
try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Passthrough 'empty stdin' }
    $payload = $raw | ConvertFrom-Json

    $config = Get-PermPilotConfigOrDefault
    if (-not $config.enabled) { Exit-Passthrough 'disabled' }

    $toolName = [string]$payload.tool_name
    if ($config.tools -notcontains $toolName) { Exit-Passthrough "tool $toolName not watched" }

    # Respect the mode the user already picked inside Claude Code.
    $mode = [string]$payload.permission_mode
    if ($mode -in @('bypassPermissions', 'acceptEdits', 'plan')) { Exit-Passthrough "permission_mode=$mode" }

    # "Allow all during this session" from an earlier prompt.
    $sessionId = [string]$payload.session_id
    $flag = $null
    if ($sessionId) {
        $safeId = ($sessionId -replace '[^A-Za-z0-9\-_]', '_')
        $flag = Join-Path $StateDir "$safeId.allow"
        if (Test-Path $flag) { Exit-Decision -Decision allow -Reason 'PermPilot: session-wide approval already granted' }
    }

    # Quiet commands the user never wants to be interrupted for.
    if ($toolName -in @('Bash', 'PowerShell')) {
        $cmd = [string]$payload.tool_input.command
        foreach ($pattern in $config.neverPrompt) {
            if ($cmd -match $pattern) { Exit-Passthrough "neverPrompt match: $pattern" }
        }
    }

    $view = Build-Presentation -ToolName $toolName -ToolInput $payload.tool_input
    $context = $view.Context
    if ($payload.cwd) { $context = "$context   -   $($payload.cwd)" }

    . (Join-Path $Root 'Show-PermPilotPrompt.ps1')
    $answer = Show-PermPilotPrompt -Question $view.Question -Context $context -Blocks $view.Blocks `
        -TimeoutSeconds ([int]$config.timeoutSeconds) -StealFocus ([bool]$config.stealFocus) `
        -Sound ([bool]$config.sound) -MaxPreviewLines ([int]$config.maxPreviewLines)

    switch ($answer) {
        'yes' {
            Exit-Decision -Decision allow -Reason 'PermPilot: approved by user'
        }
        'session' {
            if ($flag) {
                if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
                Set-Content -Path $flag -Value (Get-Date -Format 's') -Encoding utf8
            }
            Exit-Decision -Decision allow -Reason 'PermPilot: approved for the rest of this session'
        }
        'no' {
            Exit-Decision -Decision deny -Reason 'The user rejected this action in PermPilot. Stop and ask what to do differently.'
        }
        default {
            Exit-Passthrough 'timed out; deferring to the terminal prompt'
        }
    }
} catch {
    Write-PermPilotLog "error: $($_.Exception.Message)"
    Exit-Passthrough 'unhandled error'
}

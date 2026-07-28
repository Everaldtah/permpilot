<#
.SYNOPSIS
    PermPilot PreToolUse hook for Claude Code.

.DESCRIPTION
    Claude Code pipes the pending tool call to this script on stdin and blocks
    until it exits, which is what makes the approval synchronous.

    The hook does not own a window. It posts the request into a shared queue,
    makes sure the single PermPilot console is running, and waits for a verdict.
    That way ten concurrent Claude Code sessions produce ten cards in one window
    rather than ten windows fighting for the foreground.

    Fail-open by design: any error or timeout exits 0 with no decision, which
    hands the prompt straight back to the terminal.
#>

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $Root 'PermPilotShared.ps1')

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

function Get-Snippet {
    param($Text)
    if ($null -eq $Text) { return , @() }
    return , @(([string]$Text) -split "`r?`n")
}

# Turn a tool call into a headline plus the blocks the console renders.
function Build-Presentation {
    param([string]$ToolName, $ToolInput)

    $leaf = { param($p) if ($p) { Split-Path -Leaf ([string]$p) } else { '(unknown)' } }

    switch -Regex ($ToolName) {
        '^Write$' {
            $file = $ToolInput.file_path
            $exists = $false
            try { $exists = Test-Path -LiteralPath $file } catch { }
            $verb = if ($exists) { 'overwrite' } else { 'create' }
            return @{
                question = "Do you want to $verb $(& $leaf $file)?"
                context  = [string]$file
                blocks   = @(@{ label = 'New contents'; kind = 'add'; lines = (Get-Snippet $ToolInput.content) })
            }
        }
        '^(Edit|MultiEdit)$' {
            $file = $ToolInput.file_path
            $blocks = @()
            if ($ToolInput.edits) {
                $i = 1
                foreach ($edit in $ToolInput.edits) {
                    $blocks += @{ label = "Edit $i - remove"; kind = 'remove'; lines = (Get-Snippet $edit.old_string) }
                    $blocks += @{ label = "Edit $i - add";    kind = 'add';    lines = (Get-Snippet $edit.new_string) }
                    $i++
                }
            } else {
                $blocks += @{ label = 'Remove'; kind = 'remove'; lines = (Get-Snippet $ToolInput.old_string) }
                $blocks += @{ label = 'Add';    kind = 'add';    lines = (Get-Snippet $ToolInput.new_string) }
            }
            return @{
                question = "Do you want to edit $(& $leaf $file)?"
                context  = [string]$file
                blocks   = $blocks
            }
        }
        '^NotebookEdit$' {
            return @{
                question = "Do you want to edit $(& $leaf $ToolInput.notebook_path)?"
                context  = [string]$ToolInput.notebook_path
                blocks   = @(@{ label = "Cell $($ToolInput.cell_id) ($($ToolInput.edit_mode))"; kind = 'add'
                                lines = (Get-Snippet $ToolInput.new_source) })
            }
        }
        '^(Bash|PowerShell)$' {
            $cmd = [string]$ToolInput.command
            $head = ($cmd -split "`r?`n")[0]
            if ($head.Length -gt 64) { $head = $head.Substring(0, 64) + '...' }
            $blocks = @(@{ label = "$ToolName command"; kind = 'cmd'; lines = (Get-Snippet $cmd) })
            if ($ToolInput.description) {
                $blocks = @(@{ label = 'What it does'; kind = 'plain'; lines = (Get-Snippet $ToolInput.description) }) + $blocks
            }
            return @{
                question = "Do you want to run $head"
                context  = $ToolName
                blocks   = $blocks
            }
        }
        default {
            return @{
                question = "Do you want to allow $ToolName?"
                context  = $ToolName
                blocks   = @(@{ label = 'Tool input'; kind = 'plain'
                                lines = (Get-Snippet ($ToolInput | ConvertTo-Json -Depth 8)) })
            }
        }
    }
}

# ---------------------------------------------------------------------------
$requestId = $null
try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Passthrough 'empty stdin' }
    $payload = $raw | ConvertFrom-Json

    $config = Get-PermPilotSettings
    if (-not $config.enabled) { Exit-Passthrough 'disabled' }

    $toolName = [string]$payload.tool_name
    if (@($config.tools) -notcontains $toolName) { Exit-Passthrough "tool $toolName not watched" }

    # Respect the mode the user already chose inside Claude Code.
    $mode = [string]$payload.permission_mode
    if ($mode -in @('bypassPermissions', 'acceptEdits', 'plan')) { Exit-Passthrough "permission_mode=$mode" }

    $sessionId = [string]$payload.session_id
    if (Test-PermPilotSessionGranted -SessionId $sessionId) {
        Exit-Decision -Decision allow -Reason 'PermPilot: session-wide approval already granted'
    }

    # Quiet commands the user never wants to be interrupted for.
    if ($toolName -in @('Bash', 'PowerShell')) {
        $cmd = [string]$payload.tool_input.command
        foreach ($pattern in @($config.neverPrompt)) {
            if ($cmd -match $pattern) { Exit-Passthrough "neverPrompt match: $pattern" }
        }
    }

    $view = Build-Presentation -ToolName $toolName -ToolInput $payload.tool_input
    $timeout = [int]$config.timeoutSeconds
    $requestId = [guid]::NewGuid().ToString('N')
    $task = if ([bool]$config.showSessionTask) { Get-PermPilotSessionTask -TranscriptPath ([string]$payload.transcript_path) } else { '' }

    $request = @{
        id           = $requestId
        sessionId    = $sessionId
        sessionLabel = (Get-PermPilotSessionLabel -SessionId $sessionId -Cwd ([string]$payload.cwd))
        task         = $task
        cwd          = [string]$payload.cwd
        tool         = $toolName
        question     = $view.question
        context      = $view.context
        blocks       = $view.blocks
        pid          = $PID
        createdUtc   = (Get-Date).ToUniversalTime().ToString('o')
        expiresUtc   = (Get-Date).ToUniversalTime().AddSeconds($timeout).ToString('o')
    }
    Write-PermPilotRequest -Request $request | Out-Null
    Write-PermPilotLog "queued $requestId ($toolName, session $($request.sessionLabel))"

    Start-PermPilotConsole -ConsoleScript (Join-Path $Root 'permpilot-console.ps1') | Out-Null

    # Wait for the console. Polling rather than a wait handle so a console crash
    # can never leave the hook parked forever.
    $deadline = (Get-Date).AddSeconds($timeout)
    $answer = $null
    $lastLaunchAttempt = Get-Date
    while ((Get-Date) -lt $deadline) {
        $response = Read-PermPilotResponse -Id $requestId
        if ($response) { $answer = [string]$response.decision; break }
        # If the console died before picking this up, bring it back - but no more
        # than once every few seconds, or a slow console start turns into a
        # process storm as every waiting hook keeps relaunching it.
        if (((Get-Date) - $lastLaunchAttempt).TotalSeconds -ge 5 -and -not (Test-PermPilotConsoleRunning)) {
            $lastLaunchAttempt = Get-Date
            Start-PermPilotConsole -ConsoleScript (Join-Path $Root 'permpilot-console.ps1') | Out-Null
        }
        Start-Sleep -Milliseconds 120
    }

    Remove-PermPilotExchange -Id $requestId

    switch ($answer) {
        'yes'     { Exit-Decision -Decision allow -Reason 'PermPilot: approved by user' }
        'session' { Exit-Decision -Decision allow -Reason 'PermPilot: approved for the rest of this session' }
        'no'      { Exit-Decision -Decision deny  -Reason 'The user rejected this action in PermPilot. Stop and ask what to do differently.' }
        default   { Exit-Passthrough 'timed out; deferring to the terminal prompt' }
    }
} catch {
    Write-PermPilotLog "error: $($_.Exception.Message)"
    if ($requestId) { Remove-PermPilotExchange -Id $requestId }
    Exit-Passthrough 'unhandled error'
}

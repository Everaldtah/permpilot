<#
.SYNOPSIS
    Install PermPilot: copy the hook, install the PowerShell module, and register
    the PreToolUse hook with Claude Code.

.EXAMPLE
    .\install.ps1

.EXAMPLE
    .\install.ps1 -Tools Write,Edit,MultiEdit      # file edits only, no shell prompts

.EXAMPLE
    .\install.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string[]]$Tools = @('Write', 'Edit', 'MultiEdit', 'NotebookEdit', 'Bash', 'PowerShell'),
    [int]$TimeoutSeconds = 300,
    [switch]$NoRegister,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$Source     = Split-Path -Parent $MyInvocation.MyCommand.Path
$HomeDir    = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$PermRoot   = Join-Path $HomeDir '.permpilot'
$HookDir    = Join-Path $PermRoot 'hook'
$ConfigPath = Join-Path $PermRoot 'config.json'

# Documents is often redirected (OneDrive, Known Folder Move), so take the real
# user-scope module directory from PSModulePath rather than guessing a path.
function Get-UserModuleRoot {
    $candidate = ($env:PSModulePath -split ';') |
        Where-Object { $_ -and $_.StartsWith($HomeDir, [StringComparison]::OrdinalIgnoreCase) } |
        Select-Object -First 1
    if (-not $candidate) {
        $docs = [Environment]::GetFolderPath('MyDocuments')
        $candidate = Join-Path $docs 'WindowsPowerShell\Modules'
    }
    return $candidate
}
$ModuleDir  = Join-Path (Get-UserModuleRoot) 'PermPilot'

function Write-Step { param([string]$Text) Write-Host "  $Text" -ForegroundColor Gray }

Write-Host ''
Write-Host '  PERMPILOT' -ForegroundColor Blue -NoNewline
Write-Host '  -  desktop approvals for Claude Code' -ForegroundColor DarkGray
Write-Host ''

if ($Uninstall) {
    if (Test-Path $ModuleDir) {
        Import-Module (Join-Path $ModuleDir 'PermPilot.psd1') -Force
        Unregister-PermPilotHook
        Remove-Module PermPilot -Force -ErrorAction SilentlyContinue
        Remove-Item $ModuleDir -Recurse -Force
        Write-Step "Removed module from $ModuleDir"
    }
    if (Test-Path $HookDir) {
        Remove-Item $HookDir -Recurse -Force
        Write-Step "Removed hook from $HookDir"
    }
    Write-Host ''
    Write-Host '  Uninstalled. Your config.json and log were left in ~\.permpilot.' -ForegroundColor Green
    Write-Host ''
    return
}

# 1. hook scripts
New-Item -ItemType Directory -Path $HookDir -Force | Out-Null
Copy-Item (Join-Path $Source 'src\hook\*.ps1') $HookDir -Force
Remove-Item (Join-Path $HookDir 'Show-PermPilotPrompt.ps1') -Force -ErrorAction SilentlyContinue  # pre-1.1 layout
Write-Step "Hook and console installed to $HookDir"

# 2. config - never clobber an existing one
if (Test-Path $ConfigPath) {
    Write-Step "Existing config kept at $ConfigPath"
} else {
    $config = Get-Content -Raw (Join-Path $Source 'config\permpilot.default.json') | ConvertFrom-Json
    $config.tools = $Tools
    $config.timeoutSeconds = $TimeoutSeconds
    ($config | ConvertTo-Json -Depth 10) | Out-File -FilePath $ConfigPath -Encoding utf8
    Write-Step "Config written to $ConfigPath"
}

# 3. module
New-Item -ItemType Directory -Path $ModuleDir -Force | Out-Null
Copy-Item (Join-Path $Source 'src\PermPilot\*') $ModuleDir -Force
Write-Step "Module installed to $ModuleDir"

Import-Module (Join-Path $ModuleDir 'PermPilot.psd1') -Force

# 4. register with Claude Code
if ($NoRegister) {
    Write-Step 'Skipped hook registration (-NoRegister). Run Register-PermPilotHook when ready.'
} else {
    Register-PermPilotHook -Tools $Tools
}

Write-Host ''
Write-Host '  Done. Try it:' -ForegroundColor Green
Write-Host '    Test-PermPilot          ' -ForegroundColor White -NoNewline
Write-Host '# demo window - alt-tab away and watch it surface' -ForegroundColor DarkGray
Write-Host '    Get-PermPilotStatus     ' -ForegroundColor White -NoNewline
Write-Host '# check registration' -ForegroundColor DarkGray
Write-Host '    Disable-PermPilot       ' -ForegroundColor White -NoNewline
Write-Host '# back to terminal prompts' -ForegroundColor DarkGray
Write-Host ''
Write-Host '  Restart Claude Code so it reloads settings.json.' -ForegroundColor Yellow
Write-Host ''

@{
    RootModule        = 'PermPilot.psm1'
    ModuleVersion     = '1.1.0'
    GUID              = '9c1b0f2a-7d4e-4a3c-8f6b-2e5d1a9c4b70'
    Author            = 'Everaldtah'
    Description       = 'Approve Claude Code permission prompts from one topmost desktop console shared by every running session, without leaving your game or browser.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @(
        'Get-PermPilotConfig', 'Set-PermPilotConfig', 'Enable-PermPilot', 'Disable-PermPilot',
        'Register-PermPilotHook', 'Unregister-PermPilotHook', 'Clear-PermPilotSession',
        'Get-PermPilotLog', 'Get-PermPilotStatus', 'Test-PermPilot',
        'Get-PermPilotQueue', 'Clear-PermPilotQueue', 'Stop-PermPilotConsole'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    PrivateData       = @{
        PSData = @{
            Tags       = @('ClaudeCode', 'Hooks', 'Permissions', 'Productivity', 'WPF')
            LicenseUri = 'https://github.com/Everaldtah/permpilot/blob/main/LICENSE'
            ProjectUri = 'https://github.com/Everaldtah/permpilot'
        }
    }
}

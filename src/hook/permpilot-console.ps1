<#
.SYNOPSIS
    The single PermPilot console: one window for every Claude Code session.

.DESCRIPTION
    Only one copy ever runs, guarded by a named mutex. Every hook process across
    every concurrent Claude Code session posts a request into the shared queue;
    this window renders them as a stack of cards - grouped and labelled by
    session - and each card is approved or rejected on its own.

    When the queue empties the window hides, then exits after an idle period so
    nothing is left running in the background.
#>

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path

# Claim the single-instance mutex before anything slow. Loading WPF and
# compiling the P/Invoke shim takes a second or two, and hooks poll for a live
# console - if we claimed it late, every waiting hook would launch another.
$PP_ConsoleMutexName = 'Local\PermPilotConsole'
$script:Mutex = New-Object System.Threading.Mutex($false, $PP_ConsoleMutexName)
$owned = $false
try { $owned = $script:Mutex.WaitOne(0) }
catch [System.Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) { exit 0 }

. (Join-Path $Root 'PermPilotShared.ps1')

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

if (-not ('PermPilot.Native' -as [type])) {
    Add-Type -Namespace PermPilot -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, IntPtr lpdwProcessId);
[DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
[DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
[DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
'@
}

$config = Get-PermPilotSettings
if ([bool]$config.hideConsoleWindow) {
    try { [void][PermPilot.Native]::ShowWindow([PermPilot.Native]::GetConsoleWindow(), 0) } catch { }  # SW_HIDE
}

Write-PermPilotLog 'console started'

# --- shell -----------------------------------------------------------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PermPilot" Height="740" Width="980"
        WindowStartupLocation="CenterScreen"
        Topmost="True" ShowInTaskbar="True" Background="#0B0E14">
  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>
    <DockPanel Grid.Row="0">
      <TextBlock x:Name="Summary" DockPanel.Dock="Right" Foreground="#5A6678" FontSize="12"
                 FontFamily="Cascadia Mono, Consolas, monospace" VerticalAlignment="Center"/>
      <TextBlock Text="PERMPILOT" Foreground="#3D7DFF" FontWeight="Bold" FontSize="13"
                 FontFamily="Cascadia Mono, Consolas, monospace"/>
    </DockPanel>
    <TextBlock Grid.Row="1" Text="&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;&#x254C;"
               Foreground="#1E2530" FontFamily="Cascadia Mono, Consolas, monospace" FontSize="12"
               Margin="0,4,0,10" TextTrimming="CharacterEllipsis"/>
    <ScrollViewer Grid.Row="2" x:Name="Scroller" VerticalScrollBarVisibility="Auto">
      <StackPanel x:Name="Cards"/>
    </ScrollViewer>
    <TextBlock Grid.Row="3" Foreground="#4A5568" FontSize="11" Margin="2,12,0,0"
               FontFamily="Cascadia Mono, Consolas, monospace"
               Text="&#x2191;/&#x2193; or Tab pick a request  -  1 approve  -  2 approve all in that session  -  3 reject  -  A approve everything  -  Esc reject selected"/>
  </Grid>
</Window>
'@

$reader  = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$win     = [Windows.Markup.XamlReader]::Load($reader)
$cardHost = $win.FindName('Cards')
$summary = $win.FindName('Summary')

$script:Cards      = @{}    # id -> card state
$script:Order      = @()    # ids, in arrival order
$script:Active     = 0
$script:HiddenAt   = Get-Date
$script:IsVisible  = $false

$brush = New-Object Windows.Media.BrushConverter
function C { param([string]$Hex) $brush.ConvertFromString($Hex) }
function Mono { New-Object Windows.Media.FontFamily('Cascadia Mono, Consolas, monospace') }

function New-Line {
    param([string]$Text, [string]$Color = '#C7D2E0', [int]$Size = 12, [switch]$Bold)
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = $Text; $tb.Foreground = (C $Color); $tb.FontFamily = Mono; $tb.FontSize = $Size
    $tb.TextWrapping = 'NoWrap'
    if ($Bold) { $tb.FontWeight = 'Bold' }
    return $tb
}

function New-ChoiceButton {
    param([string]$Text, [string]$Accent = '#232A36')
    $b = New-Object Windows.Controls.Button
    $b.Content = $Text; $b.FontFamily = Mono; $b.FontSize = 12
    $b.Foreground = (C '#D6DEEB'); $b.Background = (C '#141922')
    $b.BorderBrush = (C $Accent); $b.BorderThickness = '1'
    $b.Padding = '12,7'; $b.Margin = '0,0,8,0'; $b.Cursor = 'Hand'
    return $b
}

# --- answering -------------------------------------------------------------
function Resolve-Request {
    param([string]$Id, [ValidateSet('yes', 'session', 'no')][string]$Decision)
    $card = $script:Cards[$Id]
    if (-not $card) { return }

    if ($Decision -eq 'session' -and $card.SessionId) {
        Grant-PermPilotSession -SessionId $card.SessionId
        # Everything else already queued from that session rides along.
        foreach ($otherId in @($script:Order)) {
            if ($otherId -eq $Id) { continue }
            $other = $script:Cards[$otherId]
            if ($other -and $other.SessionId -eq $card.SessionId) {
                Write-PermPilotResponse -Id $otherId -Decision 'yes'
                Remove-Card -Id $otherId
            }
        }
    }
    Write-PermPilotResponse -Id $Id -Decision $Decision
    Write-PermPilotLog "console answered $Id -> $Decision"
    Remove-Card -Id $Id
}

function Remove-Card {
    param([string]$Id)
    $card = $script:Cards[$Id]
    if (-not $card) { return }
    $cardHost.Children.Remove($card.Element)
    $script:Cards.Remove($Id)
    $script:Order = @($script:Order | Where-Object { $_ -ne $Id })
    if ($script:Active -ge $script:Order.Count) { $script:Active = [Math]::Max(0, $script:Order.Count - 1) }
    Update-Selection
}

function Select-Card {
    param([string]$Id)
    $idx = [array]::IndexOf($script:Order, $Id)
    if ($idx -ge 0) { $script:Active = $idx; Update-Selection }
}

function Update-Selection {
    for ($i = 0; $i -lt $script:Order.Count; $i++) {
        $card = $script:Cards[$script:Order[$i]]
        if (-not $card) { continue }
        $isActive = ($i -eq $script:Active)
        $card.Element.BorderBrush = if ($isActive) { C '#3D7DFF' } else { C '#1E2530' }
        $card.Element.Background  = if ($isActive) { C '#111721' } else { C '#0D1219' }
        $card.Caret.Text = if ($isActive) { [char]0x276F } else { ' ' }
    }
    $sessions = @($script:Cards.Values | ForEach-Object { $_.SessionId } | Select-Object -Unique).Count
    $n = $script:Order.Count
    $summary.Text = if ($n -eq 0) { 'nothing pending' }
                    else { "$n pending across $sessions session$(if ($sessions -ne 1) { 's' })" }
}

# --- card construction -----------------------------------------------------
function Add-Card {
    param($Request)
    $id = [string]$Request.id

    $border = New-Object Windows.Controls.Border
    $border.BorderThickness = '1'; $border.CornerRadius = '6'
    $border.Padding = '14,12'; $border.Margin = '0,0,0,10'

    $stack = New-Object Windows.Controls.StackPanel
    $border.Child = $stack

    # header: caret + session label + task, countdown on the right
    $header = New-Object Windows.Controls.DockPanel
    $countdown = New-Line -Text '' -Color '#5A6678' -Size 11
    [Windows.Controls.DockPanel]::SetDock($countdown, 'Right')
    $countdown.HorizontalAlignment = 'Right'
    $header.Children.Add($countdown) | Out-Null

    $caret = New-Line -Text ' ' -Color '#3D7DFF' -Size 13 -Bold
    $caret.Margin = '0,0,6,0'
    $header.Children.Add($caret) | Out-Null
    $header.Children.Add((New-Line -Text ([string]$Request.sessionLabel) -Color '#7FB0FF' -Size 11 -Bold)) | Out-Null
    $tool = New-Line -Text "  [$([string]$Request.tool)]" -Color '#FFD479' -Size 11
    $header.Children.Add($tool) | Out-Null
    $stack.Children.Add($header) | Out-Null

    if ($Request.task) {
        $task = New-Line -Text ([string]$Request.task) -Color '#4A5568' -Size 11
        $task.TextWrapping = 'Wrap'; $task.Margin = '14,2,0,0'
        $stack.Children.Add($task) | Out-Null
    }

    $question = New-Line -Text ([string]$Request.question) -Color '#E8EEF7' -Size 16
    $question.TextWrapping = 'Wrap'; $question.Margin = '14,8,0,2'
    $stack.Children.Add($question) | Out-Null

    if ($Request.context) {
        $ctx = New-Line -Text ([string]$Request.context) -Color '#5A6678' -Size 11
        $ctx.TextTrimming = 'CharacterEllipsis'; $ctx.Margin = '14,0,0,8'
        $stack.Children.Add($ctx) | Out-Null
    }

    # preview
    $previewPanel = New-Object Windows.Controls.StackPanel
    $budget = [int]$config.cardPreviewLines
    foreach ($block in @($Request.blocks)) {
        if ($budget -le 0) { break }
        if ($block.label) {
            $lbl = New-Line -Text ([string]$block.label) -Color '#5A6678' -Size 11 -Bold
            $lbl.Margin = '0,4,0,2'
            $previewPanel.Children.Add($lbl) | Out-Null
        }
        $color = switch ([string]$block.kind) {
            'add'    { '#7EE787' }
            'remove' { '#F2777A' }
            'cmd'    { '#FFD479' }
            default  { '#C7D2E0' }
        }
        $prefix = switch ([string]$block.kind) { 'add' { '+ ' } 'remove' { '- ' } default { '' } }
        $lines = @($block.lines)
        $shown = if ($lines.Count -gt $budget) { $lines[0..($budget - 1)] } else { $lines }
        foreach ($line in $shown) {
            $previewPanel.Children.Add((New-Line -Text ($prefix + $line) -Color $color)) | Out-Null
            $budget--
        }
        if ($lines.Count -gt $shown.Count) {
            $previewPanel.Children.Add((New-Line -Text "  ... $($lines.Count - $shown.Count) more lines" -Color '#4A5568')) | Out-Null
        }
    }
    $previewBox = New-Object Windows.Controls.Border
    $previewBox.Background = (C '#070A0F'); $previewBox.BorderBrush = (C '#161C25')
    $previewBox.BorderThickness = '1'; $previewBox.CornerRadius = '4'
    $previewBox.Margin = '14,4,0,10'; $previewBox.Padding = '10,8'
    $scroll = New-Object Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = 'Auto'; $scroll.HorizontalScrollBarVisibility = 'Auto'
    $scroll.MaxHeight = 240
    $scroll.Content = $previewPanel
    $previewBox.Child = $scroll
    $stack.Children.Add($previewBox) | Out-Null

    # choices
    $buttons = New-Object Windows.Controls.StackPanel
    $buttons.Orientation = 'Horizontal'; $buttons.Margin = '14,0,0,0'
    $bYes = New-ChoiceButton -Text '1.  Yes' -Accent '#2E7D46'
    $bSes = New-ChoiceButton -Text '2.  Yes, allow all in this session'
    $bNo  = New-ChoiceButton -Text '3.  No' -Accent '#7D2E2E'
    $bYes.Add_Click({ Resolve-Request -Id $id -Decision 'yes' }.GetNewClosure())
    $bSes.Add_Click({ Resolve-Request -Id $id -Decision 'session' }.GetNewClosure())
    $bNo.Add_Click({  Resolve-Request -Id $id -Decision 'no' }.GetNewClosure())
    foreach ($b in @($bYes, $bSes, $bNo)) { $buttons.Children.Add($b) | Out-Null }
    $stack.Children.Add($buttons) | Out-Null

    # selecting by clicking anywhere on the card
    $border.Add_MouseLeftButtonDown({ Select-Card -Id $id }.GetNewClosure())

    $cardHost.Children.Add($border) | Out-Null
    $script:Cards[$id] = @{
        Element   = $border
        Caret     = $caret
        Countdown = $countdown
        SessionId = [string]$Request.sessionId
        Expires   = [DateTime]::Parse([string]$Request.expiresUtc, $null, 'RoundtripKind')
    }
    $script:Order += $id
}

# --- visibility ------------------------------------------------------------
function Show-Console {
    if ($script:IsVisible) { return }
    $win.Show()
    $win.Activate() | Out-Null
    $script:IsVisible = $true
    if ([bool]$config.stealFocus) {
        try {
            $hwnd = (New-Object Windows.Interop.WindowInteropHelper($win)).Handle
            $fg = [PermPilot.Native]::GetForegroundWindow()
            $fgThread = [PermPilot.Native]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
            $myThread = [PermPilot.Native]::GetCurrentThreadId()
            [void][PermPilot.Native]::AttachThreadInput($myThread, $fgThread, $true)
            [void][PermPilot.Native]::ShowWindow($hwnd, 9)
            [void][PermPilot.Native]::BringWindowToTop($hwnd)
            [void][PermPilot.Native]::SetForegroundWindow($hwnd)
            [void][PermPilot.Native]::AttachThreadInput($myThread, $fgThread, $false)
        } catch { }
    }
    if ([bool]$config.sound) { try { [System.Media.SystemSounds]::Exclamation.Play() } catch { } }
}

function Hide-Console {
    if (-not $script:IsVisible) { return }
    $win.Hide()
    $script:IsVisible = $false
    $script:HiddenAt = Get-Date
}

# --- polling ---------------------------------------------------------------
$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(250)
$timer.Add_Tick({
    try {
        # Stop-PermPilotConsole drops this file rather than killing the process.
        $stopFile = Join-Path $PP_QueueDir '.stop'
        if (Test-Path $stopFile) {
            Remove-Item $stopFile -Force -ErrorAction SilentlyContinue
            Write-PermPilotLog 'console stop requested'
            $timer.Stop()
            $win.Close()
            [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
            return
        }

        $now = (Get-Date).ToUniversalTime()
        $seen = @{}

        foreach ($req in (Get-PermPilotRequests)) {
            $id = [string]$req.id
            if (-not $id) { continue }
            # Already answered, or the hook gave up and cleaned up behind us.
            if (Test-Path (Join-Path $PP_QueueDir "$id.res.json")) { continue }
            $expires = $null
            try { $expires = [DateTime]::Parse([string]$req.expiresUtc, $null, 'RoundtripKind') } catch { }
            if ($expires -and $now -gt $expires.AddSeconds(20)) {
                Remove-PermPilotExchange -Id $id     # orphan: nobody is waiting
                continue
            }
            $seen[$id] = $true
            if (-not $script:Cards.ContainsKey($id)) { Add-Card -Request $req }
        }

        # Requests whose hook vanished (session closed, timeout) drop off.
        foreach ($id in @($script:Order)) {
            if (-not $seen.ContainsKey($id)) { Remove-Card -Id $id }
        }

        foreach ($id in @($script:Order)) {
            $card = $script:Cards[$id]
            if (-not $card) { continue }
            $left = [int][Math]::Ceiling(($card.Expires - $now).TotalSeconds)
            if ($left -lt 0) { $left = 0 }
            $card.Countdown.Text = ('{0:mm\:ss}' -f [TimeSpan]::FromSeconds($left))
        }

        Update-Selection

        if ($script:Order.Count -gt 0) {
            Show-Console
        } else {
            Hide-Console
            $idle = [int]$config.consoleIdleExitSeconds
            if ($idle -gt 0 -and ((Get-Date) - $script:HiddenAt).TotalSeconds -gt $idle) {
                Write-PermPilotLog 'console idle; exiting'
                $timer.Stop()
                $win.Close()
                # Without an Application object, closing the window does not end
                # Dispatcher::Run - the loop has to be shut down explicitly.
                [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
            }
        }
    } catch {
        Write-PermPilotLog "console tick error: $($_.Exception.Message)"
    }
})

# --- keyboard --------------------------------------------------------------
$win.Add_KeyDown({
    if ($script:Order.Count -eq 0) { return }
    $activeId = $script:Order[$script:Active]
    switch ($_.Key) {
        'Up'      { if ($script:Active -gt 0) { $script:Active--; Update-Selection } }
        'Down'    { if ($script:Active -lt $script:Order.Count - 1) { $script:Active++; Update-Selection } }
        'Tab'     { $script:Active = ($script:Active + 1) % $script:Order.Count; Update-Selection }
        'D1'      { Resolve-Request -Id $activeId -Decision 'yes' }
        'NumPad1' { Resolve-Request -Id $activeId -Decision 'yes' }
        'Enter'   { Resolve-Request -Id $activeId -Decision 'yes' }
        'D2'      { Resolve-Request -Id $activeId -Decision 'session' }
        'NumPad2' { Resolve-Request -Id $activeId -Decision 'session' }
        'D3'      { Resolve-Request -Id $activeId -Decision 'no' }
        'NumPad3' { Resolve-Request -Id $activeId -Decision 'no' }
        'Escape'  { Resolve-Request -Id $activeId -Decision 'no' }
        'A'       { foreach ($id in @($script:Order)) { Resolve-Request -Id $id -Decision 'yes' } }
    }
})

# Closing the window by hand quits the console too. Pending requests are left
# alone rather than auto-denied - their hooks time out and hand the prompt back
# to the terminal, which is the safe direction to fail.
$win.Add_Closed({
    $timer.Stop()
    [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
})

$timer.Start()
try {
    [void]([Windows.Threading.Dispatcher]::Run())
} finally {
    try { $script:Mutex.ReleaseMutex() } catch { }
    $script:Mutex.Dispose()
    Write-PermPilotLog 'console exited'
}

<#
.SYNOPSIS
    The PermPilot approval window: a topmost, focus-stealing WPF dialog that
    mirrors Claude Code's in-terminal permission prompt.

.DESCRIPTION
    Dot-source this file to get Show-PermPilotPrompt. The function blocks until
    the user answers (or the timeout expires) and returns one of:
        'yes'      - approve this one call
        'session'  - approve this and every later call in the same session
        'no'       - reject the call
        'timeout'  - nobody answered; caller should fall back to Claude's prompt
#>

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

# Win32 shims. A window raised from a background hook process does not get
# foreground rights, so we borrow them from whichever window currently has them.
if (-not ('PermPilot.Native' -as [type])) {
    Add-Type -Namespace PermPilot -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, IntPtr lpdwProcessId);
[DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
[DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
[DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
'@
}

$script:PermPilotXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PermPilot" Height="620" Width="880"
        WindowStartupLocation="CenterScreen"
        Topmost="True" ShowInTaskbar="True" ResizeMode="CanResize"
        Background="#0B0E14" WindowStyle="SingleBorderWindow">
  <Window.Resources>
    <Style x:Key="Choice" TargetType="Button">
      <Setter Property="Background" Value="#141922"/>
      <Setter Property="Foreground" Value="#D6DEEB"/>
      <Setter Property="BorderBrush" Value="#232A36"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="FontFamily" Value="Cascadia Mono, Consolas, monospace"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Padding" Value="14,10"/>
      <Setter Property="Margin" Value="0,3,0,3"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding Border.BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}"
                    CornerRadius="4" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#1D2531"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="#3D7DFF"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="#3D7DFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid Margin="18">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- header -->
    <DockPanel Grid.Row="0" Margin="0,0,0,10">
      <TextBlock x:Name="Countdown" DockPanel.Dock="Right" Foreground="#5A6678"
                 FontFamily="Cascadia Mono, Consolas, monospace" FontSize="12" VerticalAlignment="Center"/>
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="PERMPILOT" Foreground="#3D7DFF" FontWeight="Bold" FontSize="13"
                   FontFamily="Cascadia Mono, Consolas, monospace"/>
        <TextBlock x:Name="Context" Margin="12,0,0,0" Foreground="#5A6678" FontSize="12"
                   FontFamily="Cascadia Mono, Consolas, monospace" VerticalAlignment="Center"
                   TextTrimming="CharacterEllipsis"/>
      </StackPanel>
    </DockPanel>

    <TextBlock Grid.Row="1" x:Name="Question" Foreground="#E8EEF7" FontSize="19"
               FontFamily="Cascadia Mono, Consolas, monospace" TextWrapping="Wrap" Margin="0,0,0,12"/>

    <Border Grid.Row="2" Background="#070A0F" BorderBrush="#1B2029" BorderThickness="1" CornerRadius="4">
      <ScrollViewer x:Name="Scroller" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                    Padding="12,10">
        <StackPanel x:Name="Preview"/>
      </ScrollViewer>
    </Border>

    <StackPanel Grid.Row="3" Margin="0,14,0,0">
      <Button x:Name="BtnYes"     Style="{StaticResource Choice}"/>
      <Button x:Name="BtnSession" Style="{StaticResource Choice}"/>
      <Button x:Name="BtnNo"      Style="{StaticResource Choice}"/>
      <TextBlock Foreground="#4A5568" FontSize="11" Margin="2,8,0,0"
                 FontFamily="Cascadia Mono, Consolas, monospace"
                 Text="1 / 2 / 3 or Enter = approve  -  Esc = reject  -  timeout hands the prompt back to your terminal"/>
    </StackPanel>
  </Grid>
</Window>
'@

function New-PermPilotLine {
    param([string]$Text, [string]$Color = '#C7D2E0', [switch]$Bold)
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.Foreground = (New-Object Windows.Media.BrushConverter).ConvertFromString($Color)
    $tb.FontFamily = New-Object Windows.Media.FontFamily('Cascadia Mono, Consolas, monospace')
    $tb.FontSize = 13
    $tb.TextWrapping = 'NoWrap'
    if ($Bold) { $tb.FontWeight = 'Bold' }
    return $tb
}

function Show-PermPilotPrompt {
    param(
        [Parameter(Mandatory)][string]$Question,
        [string]$Context = '',
        # Each block: @{ Label = 'string'; Lines = @('...'); Kind = 'plain'|'add'|'remove'|'cmd' }
        [object[]]$Blocks = @(),
        [int]$TimeoutSeconds = 300,
        [bool]$StealFocus = $true,
        [bool]$Sound = $true,
        [int]$MaxPreviewLines = 400
    )

    $reader = New-Object System.Xml.XmlNodeReader ([xml]$script:PermPilotXaml)
    $win = [Windows.Markup.XamlReader]::Load($reader)

    $win.FindName('Question').Text = $Question
    $win.FindName('Context').Text  = $Context
    $win.FindName('BtnYes').Content     = '  1.  Yes'
    $win.FindName('BtnSession').Content = '  2.  Yes, allow all edits during this session'
    $win.FindName('BtnNo').Content      = '  3.  No, tell Claude what to do differently'

    # ---- render the code / command preview -------------------------------
    $panel = $win.FindName('Preview')
    $budget = $MaxPreviewLines
    foreach ($block in $Blocks) {
        if ($budget -le 0) { break }
        if ($block.Label) {
            $lbl = New-PermPilotLine -Text $block.Label -Color '#5A6678' -Bold
            $lbl.Margin = '0,6,0,4'
            $panel.Children.Add($lbl) | Out-Null
        }
        $color = switch ($block.Kind) {
            'add'    { '#7EE787' }
            'remove' { '#F2777A' }
            'cmd'    { '#FFD479' }
            default  { '#C7D2E0' }
        }
        $prefix = switch ($block.Kind) { 'add' { '+ ' } 'remove' { '- ' } default { '' } }
        $lines = @($block.Lines)
        if ($lines.Count -gt $budget) {
            $lines = $lines[0..($budget - 1)] + @("... $($block.Lines.Count - $budget) more lines not shown")
        }
        foreach ($line in $lines) {
            $panel.Children.Add((New-PermPilotLine -Text ($prefix + $line) -Color $color)) | Out-Null
            $budget--
        }
    }
    if ($panel.Children.Count -eq 0) {
        $panel.Children.Add((New-PermPilotLine -Text '(no preview available)' -Color '#4A5568')) | Out-Null
    }

    # ---- wire up the answers ---------------------------------------------
    $script:PermPilotResult = 'timeout'
    $answer = {
        param($value)
        $script:PermPilotResult = $value
        $win.Close()
    }
    $win.FindName('BtnYes').Add_Click({     & $answer 'yes' }.GetNewClosure())
    $win.FindName('BtnSession').Add_Click({ & $answer 'session' }.GetNewClosure())
    $win.FindName('BtnNo').Add_Click({      & $answer 'no' }.GetNewClosure())

    $win.Add_KeyDown({
        switch ($_.Key) {
            'D1'      { & $answer 'yes' }
            'NumPad1' { & $answer 'yes' }
            'Enter'   { & $answer 'yes' }
            'D2'      { & $answer 'session' }
            'NumPad2' { & $answer 'session' }
            'D3'      { & $answer 'no' }
            'NumPad3' { & $answer 'no' }
            'Escape'  { & $answer 'no' }
        }
    }.GetNewClosure())

    # ---- countdown --------------------------------------------------------
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $countdown = $win.FindName('Countdown')
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $timer.Add_Tick({
        $left = [int]([Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds))
        if ($left -le 0) {
            $timer.Stop()
            $script:PermPilotResult = 'timeout'
            $win.Close()
        } else {
            $countdown.Text = ('{0:mm\:ss} left' -f [TimeSpan]::FromSeconds($left))
        }
    }.GetNewClosure())

    # ---- show, and fight for the foreground -------------------------------
    $win.Add_ContentRendered({
        $timer.Start()
        $win.FindName('BtnYes').Focus() | Out-Null
        if ($StealFocus) {
            try {
                $helper = New-Object Windows.Interop.WindowInteropHelper($win)
                $hwnd = $helper.Handle
                $fg = [PermPilot.Native]::GetForegroundWindow()
                $fgThread = [PermPilot.Native]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
                $myThread = [PermPilot.Native]::GetCurrentThreadId()
                [void][PermPilot.Native]::AttachThreadInput($myThread, $fgThread, $true)
                [void][PermPilot.Native]::ShowWindow($hwnd, 9)   # SW_RESTORE
                [void][PermPilot.Native]::BringWindowToTop($hwnd)
                [void][PermPilot.Native]::SetForegroundWindow($hwnd)
                [void][PermPilot.Native]::AttachThreadInput($myThread, $fgThread, $false)
            } catch { }
        }
        if ($Sound) {
            try { [System.Media.SystemSounds]::Exclamation.Play() } catch { }
        }
    }.GetNewClosure())

    [void]$win.ShowDialog()
    $timer.Stop()
    return $script:PermPilotResult
}

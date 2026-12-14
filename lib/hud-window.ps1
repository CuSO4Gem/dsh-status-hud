param(
  [Parameter(Mandatory = $true)][string]$BaseUrl,
  [ValidateSet('auto', 'dark', 'light')][string]$Theme = 'auto',
  [string]$Topmost = 'true',
  [ValidateSet('top-right', 'top-left', 'bottom-right', 'bottom-left')][string]$Position = 'top-right',
  [string]$LogPath = ''
)

# dsh-status-hud native floating window.
# A frameless, always-on-top WPF window that polls the DSH plugin for the
# active/unread session list. It is independent of the DSH window: it can stay
# on screen while DSH is minimised, and it owns its own position on the desktop.

$ErrorActionPreference = 'Stop'

# Declare Per-Monitor-V2 DPI awareness before any window exists. Without it a
# 200% monitor virtualizes GetWindowRect/SetWindowPos for this process, so the
# off-screen recovery would move the window to the wrong physical place.
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class HudDpi {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
}
"@
try { [void][HudDpi]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch {}

$script:BaseUrl = $BaseUrl.TrimEnd('/')
$script:LogPath = $LogPath
$script:Failures = 0
$script:Signature = ''
$script:Collapsed = $false
$script:ThemeApplied = ''
$script:Palette = @{}
$script:LastState = $null
$script:Drag = $null
$script:ExpandedWidth = 336
$script:RowMeta = @{}
# Whether the Web client reported that it can clear an unread reminder without
# opening the session; the right-click gesture is only offered when it can.
$script:CanDismiss = $false
$script:Ticks = 0
$script:AlwaysOnTop = $true
$script:TopmostWarnedAt = $null

function Write-Log([string]$Message) {
  if (-not $script:LogPath) { return }
  try {
    $dir = Split-Path -Parent $script:LogPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff') + ' ' + $Message
    Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
  } catch {
    # diagnostics must never break the window
  }
}

# Single instance: a host restart may spawn a replacement while the previous
# window is still winding down. Wait for it to release the mutex instead of
# showing two floating windows at once.
$script:Mutex = $null
try {
  $createdNew = $false
  $mutex = [System.Threading.Mutex]::new($true, 'Local\dsh-status-hud-window', [ref]$createdNew)
  $script:Mutex = $mutex
  if (-not $createdNew) {
    Write-Log 'another floating window exists; waiting for it to exit'
    if (-not $mutex.WaitOne(15000)) {
      Write-Log 'the previous floating window did not exit; leaving this instance'
      exit 0
    }
  }
} catch {
  Write-Log ('mutex setup failed: ' + $_.Exception.Message)
}

# Localhost must never go through a system proxy.
try { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy } catch {}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DSH 会话浮窗"
        Width="336" MaxHeight="600" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ShowInTaskbar="False" ShowActivated="False" ResizeMode="NoResize" Topmost="True"
        WindowStartupLocation="Manual" SnapsToDevicePixels="True"
        UseLayoutRounding="True" FontFamily="Microsoft YaHei UI" FontSize="12"
        TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <Style x:Key="IconButton" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Foreground" Value="#B9B9C4"/>
      <Setter Property="Width" Value="22"/>
      <Setter Property="Height" Value="22"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="Transparent" CornerRadius="6">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="#1AFFFFFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="HudThumb" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb">
            <Border x:Name="Bar" Width="4" CornerRadius="2" Background="#66A0A0A8" HorizontalAlignment="Center"/>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bar" Property="Background" Value="#B3A0A0A8"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="10"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Orientation="Vertical"
                     Minimum="{TemplateBinding Minimum}"
                     Maximum="{TemplateBinding Maximum}"
                     Value="{TemplateBinding Value}"
                     ViewportSize="{TemplateBinding ViewportSize}">
                <Track.Thumb>
                  <Thumb Style="{StaticResource HudThumb}" MinHeight="24"/>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Border x:Name="Shell" CornerRadius="16" Background="#F51A1A1E"
          BorderBrush="#26FFFFFF" BorderThickness="1">
    <Border.Effect>
      <DropShadowEffect BlurRadius="26" ShadowDepth="5" Direction="270" Opacity="0.38" Color="#000000"/>
    </Border.Effect>
    <Grid x:Name="Body" Margin="14,12,14,12">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <Grid x:Name="Header" Grid.Row="0" Background="Transparent" Cursor="SizeAll">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Ellipse x:Name="HeaderDot" Width="9" Height="9" Fill="#4C9AFF" VerticalAlignment="Center"/>
        <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="9,0,0,0" VerticalAlignment="Center">
          <TextBlock x:Name="HeaderTitle" Text="会话" FontSize="13" FontWeight="SemiBold"
                     Foreground="#F4F4F6" VerticalAlignment="Center"/>
          <Border x:Name="CountBadge" CornerRadius="8" Background="#1AFFFFFF"
                  Padding="7,1" Margin="8,0,0,0" VerticalAlignment="Center">
            <TextBlock x:Name="CountText" Text="0" FontSize="10.5" Foreground="#C9C9D1"/>
          </Border>
        </StackPanel>
        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="CollapseButton" Style="{StaticResource IconButton}" ToolTip="收起成小圆点">
            <TextBlock Text="—" FontSize="13" Margin="0,-3,0,0"/>
          </Button>
          <Button x:Name="ReloadButton" Style="{StaticResource IconButton}" ToolTip="重新启动悬浮窗并刷新 DSH 页面（显示器变化后卡住、或刚更新过插件时点这个）">
            <TextBlock Text="&#x21BB;" FontSize="14" Margin="0,-1,0,0" FontFamily="Segoe UI Symbol"/>
          </Button>
        </StackPanel>
      </Grid>

      <ScrollViewer x:Name="ListScroll" Grid.Row="1" Margin="0,10,0,0"
                    MaxHeight="392" VerticalScrollBarVisibility="Auto"
                    HorizontalScrollBarVisibility="Disabled">
        <ScrollViewer.OpacityMask>
          <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
            <GradientStop Color="#FFFFFFFF" Offset="0"/>
            <GradientStop Color="#FFFFFFFF" Offset="0.94"/>
            <GradientStop Color="#00000000" Offset="1"/>
          </LinearGradientBrush>
        </ScrollViewer.OpacityMask>
        <StackPanel x:Name="RowsPanel"/>
      </ScrollViewer>

      <StackPanel x:Name="EmptyPanel" Grid.Row="1" Margin="0,20,0,10"
                  HorizontalAlignment="Center" Visibility="Collapsed">
        <TextBlock x:Name="EmptyTitle" Text="暂无进行中的会话" FontSize="12.5"
                   Foreground="#F4F4F6" HorizontalAlignment="Center"/>
        <TextBlock x:Name="EmptyHint" Text="有新任务时，这里会自动出现" FontSize="10.5"
                   Foreground="#9A9AA4" Margin="0,4,0,0" HorizontalAlignment="Center"/>
      </StackPanel>
    </Grid>
  </Border>
</Window>
'@

$Window = [System.Windows.Markup.XamlReader]::Parse($xaml)

# A window can vanish without a "window stopped" line when an exception escapes
# a layout or input handler: PowerShell would tear the process down silently.
# Log the reason, and keep the card alive for recoverable layout failures.
try {
  $Window.Dispatcher.add_UnhandledException({
    param($sender, $eventArgs)
    try { Write-Log ('dispatcher exception: ' + $eventArgs.Exception.ToString()) } catch {}
    $eventArgs.Handled = $true
  })
} catch {}
try {
  [System.AppDomain]::CurrentDomain.add_UnhandledException({
    param($sender, $eventArgs)
    try { Write-Log ('unhandled exception: ' + [string]$eventArgs.ExceptionObject) } catch {}
  })
} catch {}
try {
  [System.AppDomain]::CurrentDomain.add_ProcessExit({
    param($sender, $eventArgs)
    try { Write-Log 'process exiting' } catch {}
  })
} catch {}
$Shell = $Window.FindName('Shell')
$Body = $Window.FindName('Body')
$Header = $Window.FindName('Header')
$HeaderDot = $Window.FindName('HeaderDot')
$HeaderTitle = $Window.FindName('HeaderTitle')
$CountBadge = $Window.FindName('CountBadge')
$CountText = $Window.FindName('CountText')
$CollapseButton = $Window.FindName('CollapseButton')
$ReloadButton = $Window.FindName('ReloadButton')
$ListScroll = $Window.FindName('ListScroll')
$RowsPanel = $Window.FindName('RowsPanel')
$EmptyPanel = $Window.FindName('EmptyPanel')
$EmptyTitle = $Window.FindName('EmptyTitle')
$EmptyHint = $Window.FindName('EmptyHint')

$script:BrushCache = @{}
function Brush([string]$Hex) {
  if (-not $script:BrushCache.ContainsKey($Hex)) {
    $script:BrushCache[$Hex] = [System.Windows.Media.BrushConverter]::new().ConvertFromString($Hex)
  }
  return $script:BrushCache[$Hex]
}

function Get-EffectiveTheme([string]$Mode) {
  if ($Mode -eq 'dark' -or $Mode -eq 'light') { return $Mode }
  try {
    $light = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
        -Name 'AppsUseLightTheme' -ErrorAction SilentlyContinue).AppsUseLightTheme
    if ($null -ne $light) { if ([int]$light -eq 0) { return 'dark' } else { return 'light' } }
  } catch {}
  return 'dark'
}

function Set-Palette([string]$Mode) {
  $script:ThemeApplied = $Mode
  if ($Mode -eq 'light') {
    $script:Palette = @{
      Shell = '#F7FFFFFF'; Border = '#1A000000'; Title = '#1B1B1F'; Muted = '#70707A'
      Hover = '#0D000000'; BadgeBg = '#0F000000'; BadgeText = '#5C5C66'; Button = '#5C5C66'
      Run = '#2563EB'; Warn = '#D97706'; Done = '#16A34A'; Error = '#DC2626'
    }
  } else {
    $script:Palette = @{
      Shell = '#F51A1A1E'; Border = '#26FFFFFF'; Title = '#F4F4F6'; Muted = '#9A9AA4'
      Hover = '#16FFFFFF'; BadgeBg = '#1AFFFFFF'; BadgeText = '#C9C9D1'; Button = '#B9B9C4'
      Run = '#4C9AFF'; Warn = '#F5A623'; Done = '#2ECC71'; Error = '#FF5C5C'
    }
  }
  $Shell.Background = Brush $script:Palette.Shell
  $Shell.BorderBrush = Brush $script:Palette.Border
  $HeaderTitle.Foreground = Brush $script:Palette.Title
  $CountBadge.Background = Brush $script:Palette.BadgeBg
  $CountText.Foreground = Brush $script:Palette.BadgeText
  $CollapseButton.Foreground = Brush $script:Palette.Button
  $ReloadButton.Foreground = Brush $script:Palette.Button
  $EmptyTitle.Foreground = Brush $script:Palette.Title
  $EmptyHint.Foreground = Brush $script:Palette.Muted
}

function Get-StateColor([string]$State) {
  switch ($State) {
    'waiting' { return $script:Palette.Warn }
    'running' { return $script:Palette.Run }
    'done' { return $script:Palette.Done }
    'error' { return $script:Palette.Error }
    default { return $script:Palette.Muted }
  }
}

function Format-Ago([double]$Milliseconds) {
  if ($Milliseconds -le 0) { return '' }
  $seconds = [Math]::Max(0, [Math]::Floor(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $Milliseconds) / 1000))
  if ($seconds -lt 60) { return '刚刚' }
  if ($seconds -lt 3600) { return ('{0} 分钟前' -f [Math]::Floor($seconds / 60)) }
  if ($seconds -lt 86400) { return ('{0} 小时前' -f [Math]::Floor($seconds / 3600)) }
  return ('{0} 天前' -f [Math]::Floor($seconds / 86400))
}

$script:Win32Ready = $false
function Ensure-Win32 {
  if ($script:Win32Ready) { return }
  Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public class HudWin32 {
  public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr insertAfter, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hWnd, uint cmd);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int index);
  [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] public static extern IntPtr SetWindowLongPtr(IntPtr hWnd, int index, IntPtr value);
  [DllImport("user32.dll")] static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

  // True when a *visible ordinary* window covers part of this one. Walking the
  // z-order is required: the window immediately above is usually an invisible
  // topmost helper (Default IME, MSCTFIME UI, a monitor tool), which says nothing
  // about whether the card is actually covered.
  public static bool IsBuried(IntPtr hWnd) {
    RECT own;
    if (!GetWindowRect(hWnd, out own)) return false;
    IntPtr prev = GetWindow(hWnd, 3);
    int guard = 0;
    while (prev != IntPtr.Zero && guard++ < 200) {
      if (IsWindowVisible(prev)) {
        long ex = (long)GetWindowLongPtr(prev, -20);
        if ((ex & 0x8) == 0) {
          RECT r;
          if (GetWindowRect(prev, out r)) {
            bool overlap = !(r.Right <= own.Left || r.Left >= own.Right || r.Bottom <= own.Top || r.Top >= own.Bottom);
            if (overlap) return true;
          }
        }
      }
      prev = GetWindow(prev, 3);
    }
    return false;
  }

  // A no-activate HUD never owns the foreground, so plain SetForegroundWindow is
  // not guaranteed to raise DSH after a click; attaching to the foreground input
  // queue first makes the switch reliable (this is what left-click "open" needs).
  // Never restore the window unconditionally: SW_RESTORE also *un-maximizes* a
  // maximized window, which made a click throw DSH out of full screen.
  public static void ForceForeground(IntPtr hWnd) {
    IntPtr foreground = GetForegroundWindow();
    uint pid;
    uint foregroundThread = GetWindowThreadProcessId(foreground, out pid);
    uint ownThread = GetCurrentThreadId();
    bool attached = false;
    try { attached = AttachThreadInput(foregroundThread, ownThread, true); } catch {}
    try {
      // Only a minimized window needs SW_RESTORE; maximized stays maximized.
      if (IsIconic(hWnd)) ShowWindow(hWnd, 9);
      SetForegroundWindow(hWnd);
    } finally {
      if (attached) { try { AttachThreadInput(foregroundThread, ownThread, false); } catch {} }
    }
  }
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);
  [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr hWnd);

  public static IntPtr Find(string cue, string processName) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
      if (!IsWindowVisible(hWnd)) return true;
      int length = GetWindowTextLength(hWnd);
      if (length == 0) return true;
      var sb = new StringBuilder(length + 2);
      GetWindowText(hWnd, sb, sb.Capacity);
      string title = sb.ToString();
      bool match = title.IndexOf(cue, StringComparison.OrdinalIgnoreCase) >= 0;
      if (!match && processName.Length > 0) {
        uint pid;
        GetWindowThreadProcessId(hWnd, out pid);
        try {
          using (var process = Process.GetProcessById((int)pid)) {
            if (string.Equals(process.ProcessName, processName, StringComparison.OrdinalIgnoreCase)) match = true;
          }
        } catch {}
      }
      if (match) { found = hWnd; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
}
'@ -Language CSharp
  $script:Win32Ready = $true
}

function Ensure-OnScreen {
  # Window.Left/Top are device-independent and a saved position can fall
  # outside the current monitor layout (a disconnected monitor, a mixed-DPI
  # change). Clamp in physical pixels after the handle exists so the window can
  # never be lost off-screen.
  try {
    Ensure-Win32
    $helper = New-Object System.Windows.Interop.WindowInteropHelper($Window)
    $hwnd = $helper.Handle
    if ($hwnd -eq [IntPtr]::Zero) { return }
    $rect = New-Object HudWin32+RECT
    if (-not [HudWin32]::GetWindowRect($hwnd, [ref]$rect)) { return }
    $vx = [HudWin32]::GetSystemMetrics(76)
    $vy = [HudWin32]::GetSystemMetrics(77)
    $vw = [HudWin32]::GetSystemMetrics(78)
    $vh = [HudWin32]::GetSystemMetrics(79)
    $w = $rect.Right - $rect.Left
    $h = $rect.Bottom - $rect.Top
    if ($w -le 0 -or $h -le 0) { return }
    $newX = $rect.Left
    $newY = $rect.Top
    $outside = ($rect.Right -le $vx + 60) -or ($rect.Left -ge $vx + $vw - 60) `
      -or ($rect.Bottom -le $vy + 60) -or ($rect.Top -ge $vy + $vh - 60)
    if ($outside) {
      $newX = $vx + $vw - $w - 24
      $newY = $vy + 72
    } else {
      if ($newX -lt $vx + 8) { $newX = $vx + 8 }
      if ($newX + $w -gt $vx + $vw - 8) { $newX = $vx + $vw - $w - 8 }
      if ($newY -lt $vy + 8) { $newY = $vy + 8 }
      if ($newY + $h -gt $vy + $vh - 8) { $newY = $vy + $vh - $h - 8 }
    }
    if ($newX -ne $rect.Left -or $newY -ne $rect.Top) {
      Write-Log ("ensure on screen: {0},{1} -> {2},{3}" -f $rect.Left, $rect.Top, $newX, $newY)
      # Move through WPF's own coordinates so a later layout pass cannot snap
      # the window back to the stale Left/Top values.
      $scaleX = 1.0
      $scaleY = 1.0
      try {
        $source = [System.Windows.PresentationSource]::FromVisual($Window)
        $matrix = $source.CompositionTarget.TransformToDevice
        if ($matrix.M11 -gt 0) { $scaleX = $matrix.M11 }
        if ($matrix.M22 -gt 0) { $scaleY = $matrix.M22 }
      } catch {}
      $Window.Left = $Window.Left + (($newX - $rect.Left) / $scaleX)
      $Window.Top = $Window.Top + (($newY - $rect.Top) / $scaleY)
    }
  } catch {
    Write-Log ('ensure on screen failed: ' + $_.Exception.Message)
  }
}

# A click on the card must not take the keyboard away from whatever the user is
# working in: WS_EX_NOACTIVATE keeps the window out of the foreground even
# though it is always on top. Mouse events, hover and click-capture still work.
function Set-NoActivate {
  try {
    Ensure-Win32
    $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($Window).Handle
    if ($hwnd -eq [IntPtr]::Zero) { return }
    $current = [int64][HudWin32]::GetWindowLongPtr($hwnd, -20)
    $next = $current -bor 0x08000000
    if ($next -ne $current) {
      [void][HudWin32]::SetWindowLongPtr($hwnd, -20, [IntPtr]$next)
      Write-Log ('window style: no-activate applied')
    }
  } catch {
    Write-Log ('no-activate failed: ' + $_.Exception.Message)
  }
}

# Always-on-top is a placement, not a permanent state: Windows can leave the
# window sitting below ordinary windows (seen after long uptime) even though the
# WS_EX_TOPMOST bit is still set, and then the card looks like it disappeared.
# Re-assert only when the window directly above is *not* topmost, so an app the
# user deliberately keeps on top (an IM window, say) is not fought over.
function Ensure-Topmost {
  if (-not $script:AlwaysOnTop) { return }
  try {
    Ensure-Win32
    $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($Window).Handle
    if ($hwnd -eq [IntPtr]::Zero) { return }
    $ex = [int64][HudWin32]::GetWindowLongPtr($hwnd, -20)
    $bitLost = ($ex -band 0x8) -eq 0
    $needsRaise = $bitLost
    if (-not $needsRaise) {
      # The bit can survive while the z-order does not: an ordinary window may be
      # covering the card even though it still claims to be topmost.
      $needsRaise = [HudWin32]::IsBuried($hwnd)
    }
    if (-not $needsRaise) { return }
    [void][HudWin32]::SetWindowPos($hwnd, [IntPtr](-1), 0, 0, 0, 0, 0x0001 -bor 0x0002 -bor 0x0010)
    $now = Get-Date
    if ($null -eq $script:TopmostWarnedAt -or ($now - $script:TopmostWarnedAt).TotalMinutes -ge 5) {
      $script:TopmostWarnedAt = $now
      $reason = 'WS_EX_TOPMOST was cleared'
      if (-not $bitLost) { $reason = 'a visible window covered the card' }
      Write-Log ('topmost re-asserted (' + $reason + ')')
    }
  } catch {
    Write-Log ('ensure topmost failed: ' + $_.Exception.Message)
  }
}

function Focus-DshWindow {
  try {
    Ensure-Win32
    $handle = [HudWin32]::Find('DeepSeek Harness', 'DeepSeek Harness')
    if ($handle -ne [IntPtr]::Zero) {
      # Raise DSH explicitly: the HUD is a no-activate overlay, so it cannot hand
      # over the foreground by being clicked.
      Write-Log ('focus DSH: iconic=' + [string][HudWin32]::IsIconic($handle))
      [HudWin32]::ForceForeground($handle)
    }
  } catch {
    Write-Log ('focus DSH failed: ' + $_.Exception.Message)
  }
}

function Open-Session([string]$SessionId) {
  if ([string]::IsNullOrWhiteSpace($SessionId)) { return }
  try {
    $body = @{ sessionId = $SessionId } | ConvertTo-Json -Compress
    Invoke-RestMethod -Uri "$script:BaseUrl/plugins/dsh-status-hud/open" -Method Post `
      -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 4 | Out-Null
    Write-Log ('open requested: ' + $SessionId)
  } catch {
    Write-Log ('open session failed: ' + $_.Exception.Message)
  }
  Start-Sleep -Milliseconds 120
  Focus-DshWindow
}

# Right-click on a finished row: ask the Web client to drop that session's unread
# reminder. Unlike Open-Session this never navigates and never touches the DSH
# window, so the user keeps working in whatever session is in front.
function Dismiss-Session([string]$SessionId) {
  if ([string]::IsNullOrWhiteSpace($SessionId)) { return }
  $record = $script:RowMeta[$SessionId]
  try {
    $body = @{ sessionId = $SessionId } | ConvertTo-Json -Compress
    $result = Invoke-RestMethod -Uri "$script:BaseUrl/plugins/dsh-status-hud/dismiss" -Method Post `
      -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 4
    Write-Log ('dismiss requested: ' + $SessionId + ' listeners=' + [string]$result.listeners)
    if ([int]$result.listeners -le 0) {
      if ($null -ne $record -and $null -ne $record.Block) { $record.Block.Text = 'DSH 页面未连接' }
      return
    }
  } catch {
    Write-Log ('dismiss failed: ' + $_.Exception.Message)
    if ($null -ne $record -and $null -ne $record.Block) { $record.Block.Text = '标记失败，请重试' }
    return
  }
  # Optimistic feedback: dim the row and replace its caption; the next poll drops
  # the row entirely once the page publishes the new snapshot.
  if ($null -ne $record) {
    if ($null -ne $record.Block) { $record.Block.Text = '已标记已读' }
    if ($null -ne $record.Border) { $record.Border.Opacity = 0.45 }
  }
}

function New-Row($Session) {
  $border = New-Object System.Windows.Controls.Border
  $border.CornerRadius = [System.Windows.CornerRadius]::new(10)
  $border.Padding = [System.Windows.Thickness]::new(9, 7, 9, 7)
  $border.Margin = [System.Windows.Thickness]::new(0, 1, 0, 1)
  $border.Background = Brush '#00000000'
  $border.Cursor = [System.Windows.Input.Cursors]::Hand
  $border.Tag = [string]$Session.id
  $tip = New-Object System.Windows.Controls.ToolTip
  $tip.Content = [string]$Session.title
  if ([string]$Session.state -eq 'done' -and $script:CanDismiss) {
    $tip.Content = [string]$Session.title + [Environment]::NewLine + '左键打开会话 · 右键标记已读'
  }
  $tip.Background = Brush '#F22A2A31'
  $tip.Foreground = Brush '#F4F4F6'
  $tip.BorderBrush = Brush '#33FFFFFF'
  $tip.BorderThickness = [System.Windows.Thickness]::new(1)
  $tip.Padding = [System.Windows.Thickness]::new(9, 5, 9, 5)
  $tip.FontSize = 11
  $tip.HasDropShadow = $true
  $border.ToolTip = $tip
  [System.Windows.Controls.ToolTipService]::SetInitialShowDelay($border, 500)
  [System.Windows.Controls.ToolTipService]::SetShowDuration($border, 8000)

  $grid = New-Object System.Windows.Controls.Grid
  $columnDot = New-Object System.Windows.Controls.ColumnDefinition
  $columnDot.Width = [System.Windows.GridLength]::new(14)
  $columnText = New-Object System.Windows.Controls.ColumnDefinition
  $columnText.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
  [void]$grid.ColumnDefinitions.Add($columnDot)
  [void]$grid.ColumnDefinitions.Add($columnText)

  $dot = New-Object System.Windows.Shapes.Ellipse
  $dot.Width = 9
  $dot.Height = 9
  $dot.Fill = Brush (Get-StateColor ([string]$Session.state))
  $dot.VerticalAlignment = 'Center'
  $dot.HorizontalAlignment = 'Center'
  [System.Windows.Controls.Grid]::SetColumn($dot, 0)
  [void]$grid.Children.Add($dot)

  $stack = New-Object System.Windows.Controls.StackPanel
  $stack.VerticalAlignment = 'Center'
  $stack.Margin = [System.Windows.Thickness]::new(9, 0, 0, 0)
  [System.Windows.Controls.Grid]::SetColumn($stack, 1)

  $title = New-Object System.Windows.Controls.TextBlock
  $title.Text = [string]$Session.title
  $title.FontSize = 12.5
  $title.Foreground = Brush $script:Palette.Title
  $title.TextTrimming = 'CharacterEllipsis'

  $detail = [string]$Session.detail
  if ([string]::IsNullOrWhiteSpace($detail)) { $detail = '进行中' }
  $ago = Format-Ago ([double]$Session.updatedAt)
  $metaText = $detail
  if ($ago) { $metaText = $detail + ' · ' + $ago }

  $meta = New-Object System.Windows.Controls.TextBlock
  $meta.Text = $metaText
  $meta.FontSize = 10.5
  $meta.Foreground = Brush $script:Palette.Muted
  $meta.Margin = [System.Windows.Thickness]::new(0, 2, 0, 0)
  $meta.TextTrimming = 'CharacterEllipsis'

  [void]$stack.Children.Add($title)
  [void]$stack.Children.Add($meta)
  [void]$grid.Children.Add($stack)
  $border.Child = $grid

  $script:RowMeta[[string]$Session.id] = @{
    Block = $meta; Detail = $detail; State = [string]$Session.state; Border = $border
  }

  $border.Add_MouseEnter({ try { $this.Background = Brush $script:Palette.Hover } catch {} })
  $border.Add_MouseLeave({ try { $this.Background = Brush '#00000000' } catch {} })
  $border.Add_MouseLeftButtonUp({ try { Open-Session ([string]$this.Tag) } catch { Write-Log ('row click failed: ' + $_.Exception.Message) } })
  $border.Add_MouseRightButtonUp({
    try {
      $id = [string]$this.Tag
      $record = $script:RowMeta[$id]
      if ($null -eq $record) { return }
      # Only a finished, still-unread row has something to dismiss; a running or
      # waiting session must not be touched by a stray right click.
      if ([string]$record.State -ne 'done') { return }
      if (-not $script:CanDismiss) { return }
      Dismiss-Session $id
    } catch {
      Write-Log ('row right click failed: ' + $_.Exception.Message)
    }
  })
  return $border
}

# Short feedback in the header, used by the reload button; the title falls back
# to its normal label on its own.
function Show-TemporaryTitle([string]$Message) {
  try {
    if ($null -ne $script:BannerTimer) { $script:BannerTimer.Stop() }
    $script:BannerTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:BannerTimer.Interval = [TimeSpan]::FromMilliseconds(1800)
    $script:BannerTimer.Add_Tick({
      try {
        $script:BannerTimer.Stop()
        if (-not $script:Collapsed) { $HeaderTitle.Text = '会话' }
      } catch {}
    })
    $script:HeaderTitle.Text = $Message
    $script:BannerTimer.Start()
  } catch {}
}

function Set-HeaderDot([int]$Active, [int]$Unread) {
  if ($Active -gt 0) { $HeaderDot.Fill = Brush $script:Palette.Run }
  elseif ($Unread -gt 0) { $HeaderDot.Fill = Brush $script:Palette.Done }
  else { $HeaderDot.Fill = Brush $script:Palette.Muted }
}

function Update-TimeLabels($Sessions) {
  foreach ($session in $Sessions) {
    $record = $script:RowMeta[[string]$session.id]
    if ($null -eq $record) { continue }
    $detail = [string]$record.Detail
    if ([string]::IsNullOrWhiteSpace($detail)) { $detail = '进行中' }
    $ago = Format-Ago ([double]$session.updatedAt)
    $text = $detail
    if ($ago) { $text = $detail + ' · ' + $ago }
    if ($record.Block.Text -ne $text) { $record.Block.Text = $text }
  }
}

function Update-List($State) {
  $sessions = @()
  if ($null -ne $State.sessions) { $sessions = @($State.sessions) }
  $active = 0
  $unread = 0
  $total = $sessions.Count
  if ($null -ne $State.counts) {
    $active = [int]$State.counts.active
    $unread = [int]$State.counts.unread
    if ($null -ne $State.counts.total) { $total = [int]$State.counts.total }
  }

  Update-TimeLabels $sessions

  $script:CanDismiss = ($null -ne $State.capabilities -and $State.capabilities.dismiss -eq $true)

  $parts = New-Object System.Collections.Generic.List[string]
  $parts.Add("$total|$active|$unread|$($script:ThemeApplied)|$($script:Collapsed)|$($script:CanDismiss)")
  foreach ($session in $sessions) {
    $parts.Add([string]$session.id + ':' + [string]$session.state + ':' + [string]$session.title)
  }
  $signature = ($parts -join '~')
  if ($signature -eq $script:Signature -and -not $script:Collapsed) { return }
  $script:Signature = $signature

  $CountText.Text = [string]$total
  Set-HeaderDot $active $unread

  if ($script:Collapsed) { return }

  $RowsPanel.Children.Clear()
  $script:RowMeta = @{}
  if ($total -le 0) {
    # A failed poll may have left a diagnostic in the empty state; a successful
    # one restores the normal wording.
    $EmptyTitle.Text = '暂无进行中的会话'
    $EmptyHint.Text = '有新任务时，这里会自动出现'
    $ListScroll.Visibility = 'Collapsed'
    $EmptyPanel.Visibility = 'Visible'
  } else {
    $EmptyPanel.Visibility = 'Collapsed'
    $ListScroll.Visibility = 'Visible'
    foreach ($session in $sessions) {
      try { [void]$RowsPanel.Children.Add((New-Row $session)) } catch { Write-Log ('row build failed: ' + $_.Exception.Message) }
    }
  }
}

function Set-Collapsed([bool]$Value) {
  $script:Collapsed = $Value
  $script:Signature = ''
  if ($Value) {
    $Window.SizeToContent = 'Manual'
    $Window.Width = 52
    $Window.Height = 52
    $Shell.CornerRadius = [System.Windows.CornerRadius]::new(26)
    $Body.Margin = [System.Windows.Thickness]::new(0)
    $Body.VerticalAlignment = 'Stretch'
    $Header.Height = 52
    $HeaderTitle.Visibility = 'Collapsed'
    $CountBadge.Visibility = 'Collapsed'
    $CollapseButton.Visibility = 'Collapsed'
    $ReloadButton.Visibility = 'Collapsed'
    $ListScroll.Visibility = 'Collapsed'
    $EmptyPanel.Visibility = 'Collapsed'
    [System.Windows.Controls.Grid]::SetColumnSpan($HeaderDot, 3)
    $HeaderDot.HorizontalAlignment = 'Center'
    $HeaderDot.Width = 20
    $HeaderDot.Height = 20
  } else {
    $Window.SizeToContent = 'Height'
    $Window.Width = $script:ExpandedWidth
    $Window.Height = [double]::NaN
    $Shell.CornerRadius = [System.Windows.CornerRadius]::new(16)
    $Body.Margin = [System.Windows.Thickness]::new(14, 12, 14, 12)
    $Body.VerticalAlignment = 'Stretch'
    $Header.Height = [double]::NaN
    $HeaderTitle.Visibility = 'Visible'
    $CountBadge.Visibility = 'Visible'
    $CollapseButton.Visibility = 'Visible'
    $ReloadButton.Visibility = 'Visible'
    [System.Windows.Controls.Grid]::SetColumnSpan($HeaderDot, 1)
    $HeaderDot.HorizontalAlignment = 'Center'
    $HeaderDot.Width = 9
    $HeaderDot.Height = 9
    if ($null -ne $script:LastState) { Update-List $script:LastState }
  }
}

$script:StatePath = Join-Path $env:USERPROFILE '.dsh\status-hud\window.json'

function Save-Position {
  if ($script:Collapsed) { return }
  try {
    $dir = Split-Path -Parent $script:StatePath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    @{ left = [double]$Window.Left; top = [double]$Window.Top } |
      ConvertTo-Json -Compress | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
  } catch {}
}

function Place-Window {
  $placed = $false
  try {
    if (Test-Path -LiteralPath $script:StatePath) {
      $saved = Get-Content -LiteralPath $script:StatePath -Raw -ErrorAction Stop | ConvertFrom-Json
      if ($null -ne $saved.left -and $null -ne $saved.top) {
        $Window.Left = [double]$saved.left
        $Window.Top = [double]$saved.top
        $placed = $true
      }
    }
  } catch {}
  if (-not $placed) {
    # WPF window coordinates are device-independent pixels: use the WPF work
    # area, not the WinForms (physical pixel) screen rectangle, so a mixed-DPI
    # desktop still places the window fully on screen.
    $area = [System.Windows.SystemParameters]::WorkArea
    switch ($Position) {
      'top-left' { $Window.Left = $area.Left + 24; $Window.Top = $area.Top + 72 }
      'bottom-right' { $Window.Left = $area.Right - $script:ExpandedWidth - 24; $Window.Top = $area.Bottom - 420 }
      'bottom-left' { $Window.Left = $area.Left + 24; $Window.Top = $area.Bottom - 420 }
      default { $Window.Left = $area.Right - $script:ExpandedWidth - 24; $Window.Top = $area.Top + 72 }
    }
  }
  try {
    $left = [System.Windows.SystemParameters]::VirtualScreenLeft
    $top = [System.Windows.SystemParameters]::VirtualScreenTop
    $width = [System.Windows.SystemParameters]::VirtualScreenWidth
    $height = [System.Windows.SystemParameters]::VirtualScreenHeight
    $Window.Left = [Math]::Min([Math]::Max($Window.Left, $left + 8), $left + $width - 80)
    $Window.Top = [Math]::Min([Math]::Max($Window.Top, $top + 8), $top + $height - 80)
  } catch {}
}

function Update-Connection([bool]$Connected) {
  if ($Connected) {
    $HeaderDot.Opacity = 1
  } else {
    $HeaderDot.Opacity = 0.35
    $HeaderDot.Fill = Brush $script:Palette.Muted
    $CountText.Text = '—'
  }
}

function Set-StatusMessage([string]$Title, [string]$Hint) {
  try {
    $EmptyTitle.Text = $Title
    $EmptyHint.Text = $Hint
    $ListScroll.Visibility = 'Collapsed'
    $EmptyPanel.Visibility = 'Visible'
  } catch {}
}

function Invoke-Poll {
  try {
    $url = "$script:BaseUrl/plugins/dsh-status-hud/state?t=" + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $state = Invoke-RestMethod -Uri $url -Method Get -TimeoutSec 4 -ErrorAction Stop
    $script:Failures = 0
  } catch {
    $status = 0
    try { if ($null -ne $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch {}
    if ($status -eq 401 -or $status -eq 403) {
      # The host is up but refuses the request (DSH 0.3 authenticates its HTTP
      # routes). Say so instead of flashing a card that closes after ~10 s; the
      # window stays so a restart of DSH resolves it without hunting for it.
      $script:Failures = 0
      Update-Connection $false
      Set-StatusMessage 'DSH 拒绝了请求（401）' '插件已更新但 Host 还是旧代码：请重启 DSH'
      return
    }
    $script:Failures++
    if ($script:Failures -eq 1) { Write-Log ('poll failed: ' + $_.Exception.Message) }
    if ($script:Failures -ge 12) {
      Write-Log 'DSH host unreachable; closing the floating window'
      try { Save-Position } catch {}
      try { $Window.Close() } catch {}
      return
    }
    Update-Connection $false
    return
  }

  Update-Connection $true
  if ($null -ne $state.config) {
    $effective = Get-EffectiveTheme ([string]$state.config.theme)
    if ($effective -ne $script:ThemeApplied) {
      Set-Palette $effective
      $script:Signature = ''
    }
    $wantTop = $true
    if ($state.config.alwaysOnTop -eq $false) { $wantTop = $false }
    $script:AlwaysOnTop = $wantTop
    if ($Window.Topmost -ne $wantTop) { $Window.Topmost = $wantTop }
  }

  $script:LastState = $state
  Update-List $state
}

# Drag the window from anywhere on the header; a click without movement on the
# collapsed dot expands it again.
$Header.Add_MouseLeftButtonDown({
  try {
    $point = $Window.PointToScreen($_.GetPosition($Window))
    $script:Drag = @{ X = $point.X; Y = $point.Y; Left = $Window.Left; Top = $Window.Top; Moved = $false }
    [void]$Header.CaptureMouse()
  } catch {}
})
$Header.Add_MouseMove({
  if ($null -eq $script:Drag) { return }
  try {
    $point = $Window.PointToScreen($_.GetPosition($Window))
    $dx = $point.X - $script:Drag.X
    $dy = $point.Y - $script:Drag.Y
    if ([Math]::Abs($dx) -gt 3 -or [Math]::Abs($dy) -gt 3) { $script:Drag.Moved = $true }
    $Window.Left = $script:Drag.Left + $dx
    $Window.Top = $script:Drag.Top + $dy
  } catch {}
})
$Header.Add_MouseLeftButtonUp({
  if ($null -eq $script:Drag) {
    # The activation click of an inactive window can arrive without its Down
    # half; still let it expand the collapsed dot.
    if ($script:Collapsed) {
      Set-Collapsed $false
      Invoke-Poll
    }
    return
  }
  $moved = [bool]$script:Drag.Moved
  $script:Drag = $null
  try { [void]$Header.ReleaseMouseCapture() } catch {}
  if ($moved) {
    Save-Position
  } elseif ($script:Collapsed) {
    Set-Collapsed $false
    Invoke-Poll
  }
})
$CollapseButton.Add_Click({ try { Set-Collapsed $true } catch {} })
# One button, two jobs: restart the floating window (the escape hatch when a
# monitor change leaves the card stuck) and reload the DSH page, which is what
# makes a newly installed or updated plugin take effect.
$ReloadButton.Add_Click({
  $pageReloaded = $false
  try {
    $result = Invoke-RestMethod -Uri "$script:BaseUrl/plugins/dsh-status-hud/reload" -Method Post `
      -ContentType 'application/json; charset=utf-8' -Body '{"action":"reload"}' -TimeoutSec 4
    $pageReloaded = [int]$result.listeners -gt 0
    Write-Log ('reload button: page listeners=' + [string]$result.listeners)
  } catch {
    Write-Log ('reload button: page reload unavailable: ' + $_.Exception.Message)
  }
  try { Show-TemporaryTitle '正在重新启动…' } catch {}
  try {
    # The host stops this process and starts a fresh window, which re-applies the
    # saved position and pulls the card back onto the current monitors.
    Invoke-RestMethod -Uri "$script:BaseUrl/plugins/dsh-status-hud/window" -Method Post `
      -ContentType 'application/json; charset=utf-8' -Body '{"action":"restart"}' -TimeoutSec 4 | Out-Null
    Write-Log 'reload button: window restart requested'
  } catch {
    Write-Log ('reload button: window restart failed: ' + $_.Exception.Message)
  }
  if (-not $pageReloaded) { try { Show-TemporaryTitle '请重启 DSH 生效' } catch {} }
})

# A saved position may point outside the current monitor layout; bring the
# window back once its native handle exists.
$Window.Add_Loaded({ try { Ensure-OnScreen } catch {}; try { Set-NoActivate } catch {} })

$Window.Add_Closed({
  try { Save-Position } catch {}
  try { if ($null -ne $script:Mutex) { $script:Mutex.ReleaseMutex() } } catch {}
})

Set-Palette (Get-EffectiveTheme $Theme)
Place-Window
if ($Topmost -eq 'false') { $Window.Topmost = $false }

Write-Log ("started: base=" + $script:BaseUrl + " theme=" + $Theme + " topmost=" + $Topmost + " position=" + $Position)

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(900)
$timer.Add_Tick({
  try {
    $script:Ticks++
    # A monitor may be unplugged or the resolution changed while the window sits
    # there: re-clamp it occasionally, but never while the user is dragging it.
    if (($script:Ticks % 30) -eq 0 -and $null -eq $script:Drag) { try { Ensure-OnScreen } catch {} }
    if (($script:Ticks % 5) -eq 0) { try { Ensure-Topmost } catch {} }
    Invoke-Poll
  } catch { Write-Log ('poll tick failed: ' + $_.Exception.Message) }
})
$timer.Start()

Invoke-Poll

try {
  # ShowDialog owns the dispatcher loop and returns when the window closes.
  [void]$Window.ShowDialog()
} catch {
  Write-Log ('window loop failed: ' + $_.Exception.Message)
} finally {
  try { $timer.Stop() } catch {}
  try { if ($null -ne $script:Mutex) { $script:Mutex.ReleaseMutex() } } catch {}
  Write-Log 'window stopped'
}

param(
    [Parameter(Mandatory = $true)][string]$ContentFile,
    [Parameter(Mandatory = $true)][string]$PositionFile,
    [string]$CloseFile = '',
    [int]$TargetPid = 0
)

$ErrorActionPreference = 'Stop'

# Kept in script scope so WPF event handlers can reach it.
$script:CloseFile = $CloseFile
$script:TargetPid = $TargetPid
$script:lastDrag  = [datetime]::MinValue

# Diagnostics live next to position.json; only appended when a toast is clicked.
try {
    $logDir = Split-Path -Parent $PositionFile
    if ($logDir) { $script:LogFile = Join-Path $logDir 'click.log' }
} catch {}

# ---------- read toast content ----------
try {
    $content = Get-Content -LiteralPath $ContentFile -Raw -Encoding UTF8 | ConvertFrom-Json
} catch { exit 1 }

$kind  = $content.kind
$title = [string]$content.title
$body  = if ($content.body) { [string]$content.body } else { $null }

# ---------- read saved position ----------
$left = $null; $top = $null
if (Test-Path -LiteralPath $PositionFile) {
    try {
        $pos = Get-Content -LiteralPath $PositionFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $pos.left -and $null -ne $pos.top) {
            $left = [double]$pos.left
            $top  = [double]$pos.top
        }
    } catch {}
}

# ---------- accent color ----------
$accent = @{
    done     = '#22C55E'
    error    = '#EF4444'
    warn     = '#F59E0B'
    question = '#4F7CFF'
}
$accentColor = $accent[$kind]
if (-not $accentColor) { $accentColor = '#F59E0B' }

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

# ---------- Win32 helpers: bring the harness window back to the front --------
if (-not ('ToastWin' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

public class ToastWin {
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, IntPtr extra);
    [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr hWnd, bool altTab);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
}
'@
}

# Diagnostics: only written when the user clicks a toast.
function Write-Diag([string]$message) {
    try {
        Add-Content -LiteralPath $script:LogFile -Value (('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $message)) -Encoding UTF8
    } catch {}
}

# Candidate harness process ids (our parent first, then well-known names).
function Get-CandidatePids {
    $pids = @()
    if ($script:TargetPid -gt 0) { $pids += [int]$script:TargetPid }
    foreach ($n in @('DeepSeek Harness', 'electron', 'Harness')) {
        foreach ($p in (Get-Process -Name $n -ErrorAction SilentlyContinue)) { $pids += [int]$p.Id }
    }
    return @($pids | Sort-Object -Unique)
}

# Enumerate top-level windows - including hidden ones - and score them.
# Hidden windows matter: a window tucked into the tray has no MainWindowHandle,
# but its HWND still exists and ShowWindow can bring it back.
function Get-HarnessWindows {
    $script:found = @()
    $script:all = @()
    $pids = Get-CandidatePids

    $cb = [ToastWin+EnumProc]{
        param($h, $l)
        try {
            $winPid = 0
            [ToastWin]::GetWindowThreadProcessId($h, [ref]$winPid) | Out-Null
            if ($winPid -eq $PID) { return $true }   # never target our own toast window
            $visible = [ToastWin]::IsWindowVisible($h)
            $r = New-Object ToastWin+RECT
            [ToastWin]::GetWindowRect($h, [ref]$r) | Out-Null
            $area = ($r.Right - $r.Left) * ($r.Bottom - $r.Top)
            if ($area -lt 20000) { return $true }
            $len = [ToastWin]::GetWindowTextLength($h)
            $title = ''
            if ($len -gt 0) {
                $sb = New-Object System.Text.StringBuilder ($len + 1)
                [ToastWin]::GetWindowText($h, $sb, $sb.Capacity) | Out-Null
                $title = $sb.ToString()
            }
            $csb = New-Object System.Text.StringBuilder 256
            [ToastWin]::GetClassName($h, $csb, 256) | Out-Null
            $cls = $csb.ToString()

            $score = 0
            if ($pids -contains [int]$winPid) { $score += 100 }
            if ($title -match 'DeepSeek') { $score += 60 }
            if ($cls -eq 'Chrome_WidgetWin_1') { $score += 25 }
            if ($title.Length -gt 0) { $score += 10 }
            if ($visible) { $score += 15 }

            $row = New-Object psobject
            $row | Add-Member -MemberType NoteProperty -Name Handle  -Value $h
            $row | Add-Member -MemberType NoteProperty -Name Title   -Value $title
            $row | Add-Member -MemberType NoteProperty -Name Class   -Value $cls
            $row | Add-Member -MemberType NoteProperty -Name Area    -Value $area
            $row | Add-Member -MemberType NoteProperty -Name Pid     -Value ([int]$winPid)
            $row | Add-Member -MemberType NoteProperty -Name Score   -Value $score
            $row | Add-Member -MemberType NoteProperty -Name Visible -Value $visible
            $script:all += $row
            if ($score -ge 60) { $script:found += $row }
        } catch {
            Write-Diag ('enum cb error: ' + $_.Exception.Message)
        }
        return $true
    }
    [ToastWin]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null

    Write-Diag ("enumerated windows: " + $script:all.Count)
    foreach ($w in ($script:all | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Area'; Descending = $true } | Select-Object -First 8)) {
        Write-Diag ("  seen hwnd=$($w.Handle) pid=$($w.Pid) score=$($w.Score) visible=$($w.Visible) area=$($w.Area) cls=$($w.Class) title='$($w.Title)'")
    }
    return @($script:found | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Area'; Descending = $true })
}

# Restore + raise + focus one window handle; reports whether it really became
# the foreground window (SetForegroundWindow can silently fail).
function Activate-Handle([IntPtr]$h) {
    try {
        if ([ToastWin]::IsIconic($h)) {
            Write-Diag 'window minimized -> SW_RESTORE'
            [ToastWin]::ShowWindow($h, 9) | Out-Null
        }
        [ToastWin]::ShowWindow($h, 5) | Out-Null
        [ToastWin]::BringWindowToTop($h) | Out-Null
        $ok = [ToastWin]::SetForegroundWindow($h)
        Write-Diag ("SetForegroundWindow=$ok foreground=" + [ToastWin]::GetForegroundWindow() + " target=$h")
        if ([ToastWin]::GetForegroundWindow() -eq $h) { return $true }

        # Defeat the foreground lock with a synthetic Alt press.
        [ToastWin]::keybd_event(0x12, 0, 0, [IntPtr]::Zero)
        [ToastWin]::keybd_event(0x12, 0, 2, [IntPtr]::Zero)
        $ok2 = [ToastWin]::SetForegroundWindow($h)
        Write-Diag ("after alt trick=$ok2 foreground=" + [ToastWin]::GetForegroundWindow())
        if ([ToastWin]::GetForegroundWindow() -eq $h) { return $true }

        [ToastWin]::SwitchToThisWindow($h, $true)
        Write-Diag ("after SwitchToThisWindow foreground=" + [ToastWin]::GetForegroundWindow())
        if ([ToastWin]::GetForegroundWindow() -eq $h) { return $true }
    } catch {
        Write-Diag ('activate error: ' + $_.Exception.Message)
    }
    return $false
}

function Show-HarnessWindow {
    $pids = Get-CandidatePids
    Write-Diag ("candidate pids: " + ($pids -join ','))

    # Locate the main window handle: process info first, enumeration after.
    $target = [IntPtr]::Zero
    foreach ($procId in $pids) {
        try {
            $proc = Get-Process -Id $procId -ErrorAction Stop
            Write-Diag ("pid $procId mainWindowHandle=$($proc.MainWindowHandle) title='$($proc.MainWindowTitle)'")
            if ($proc.MainWindowHandle -ne 0) {
                $target = [IntPtr]$proc.MainWindowHandle
                break
            }
        } catch {
            Write-Diag ("pid ${procId}: " + $_.Exception.Message)
        }
    }
    if ($target -eq [IntPtr]::Zero) {
        $wins = Get-HarnessWindows
        Write-Diag ("matched windows: " + $(if ($wins -and $wins.Count) { $wins.Count } else { 0 }))
        if ($wins -and $wins.Count -gt 0) { $target = [IntPtr]$wins[0].Handle }
    }

    if ($target -ne [IntPtr]::Zero) {
        Write-Diag ("target hwnd=$target visible=$([ToastWin]::IsWindowVisible($target)) iconic=$([ToastWin]::IsIconic($target))")
        $ok = Activate-Handle $target
        Start-Sleep -Milliseconds 250
        $nowVisible = [ToastWin]::IsWindowVisible($target)
        $foreground = [ToastWin]::GetForegroundWindow()
        Write-Diag ("after activate ok=$ok visible=$nowVisible foreground=$foreground target=$target")
        if ($ok -and $nowVisible -and ($foreground -eq $target)) { return $true }
    }

    # Still hidden (tray) or not really raised: relaunch the executable. The app
    # holds a single-instance lock and its `second-instance` handler shows and
    # focuses the existing window, so this is the app's own "come back" path.
    foreach ($procId in $pids) {
        try {
            $proc = Get-Process -Id $procId -ErrorAction Stop
            if ($proc.Path) {
                Write-Diag ("relaunching: " + $proc.Path)
                Start-Process -FilePath $proc.Path | Out-Null
                Start-Sleep -Milliseconds 800
                return $true
            }
        } catch {
            Write-Diag ("relaunch pid ${procId}: " + $_.Exception.Message)
        }
    }

    # Last resort: WScript.Shell activation by pid.
    try {
        $shell = New-Object -ComObject WScript.Shell
        foreach ($procId in $pids) {
            $r1 = $shell.AppActivate($procId)
            Write-Diag ("AppActivate pid $procId = $r1")
            if ($r1) { return $true }
        }
    } catch {
        Write-Diag ('AppActivate error: ' + $_.Exception.Message)
    }

    Write-Diag 'no activation strategy worked'
    return $false
}

Write-Diag ("toast start pid=$PID closeFile='$($script:CloseFile)' targetPid=$($script:TargetPid)")

function New-Brush([string]$hex) {
    $hex = $hex -replace '^#', ''
    $a = [byte]255
    $r = [Convert]::ToByte($hex.Substring(0, 2), 16)
    $g = [Convert]::ToByte($hex.Substring(2, 2), 16)
    $b = [Convert]::ToByte($hex.Substring(4, 2), 16)
    $c = [System.Windows.Media.Color]::FromArgb($a, $r, $g, $b)
    return New-Object System.Windows.Media.SolidColorBrush($c)
}

# glyphs (ASCII-safe via code points)
$grip   = [char]0x283F
$dragW  = [char]0x62D6 + [char]0x52A8
$closeX = [char]0x00D7

# ---------- window ----------
$window = New-Object System.Windows.Window
$window.WindowStyle        = [System.Windows.WindowStyle]::None
$window.AllowsTransparency = $true
$window.Background         = [System.Windows.Media.Brushes]::Transparent
$window.Topmost            = $true
$window.ShowInTaskbar      = $false
$window.ResizeMode         = [System.Windows.ResizeMode]::NoResize
$window.Width              = 380
$window.SizeToContent      = [System.Windows.SizeToContent]::Height
$window.UseLayoutRounding  = $true

# ---------- card ----------
$border = New-Object System.Windows.Controls.Border
$border.CornerRadius    = New-Object System.Windows.CornerRadius(10)
$border.Background      = New-Brush '#FFFFFF'
$border.BorderBrush     = New-Brush '#E5E7EB'
$border.BorderThickness = New-Object System.Windows.Thickness(1)
$border.Margin          = New-Object System.Windows.Thickness(10)

$grid = New-Object System.Windows.Controls.Grid
$c0 = New-Object System.Windows.Controls.ColumnDefinition
$c0.Width = New-Object System.Windows.GridLength(4)
$c1 = New-Object System.Windows.Controls.ColumnDefinition
$c1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
$grid.ColumnDefinitions.Add($c0) | Out-Null
$grid.ColumnDefinitions.Add($c1) | Out-Null

# left accent
$accentBar = New-Object System.Windows.Controls.Border
$accentBar.Background   = New-Brush $accentColor
$accentBar.CornerRadius = New-Object System.Windows.CornerRadius(10, 0, 0, 10)
[System.Windows.Controls.Grid]::SetColumn($accentBar, 0)
$grid.Children.Add($accentBar) | Out-Null

# content column
$stack = New-Object System.Windows.Controls.StackPanel
$stack.Margin = New-Object System.Windows.Thickness(12, 8, 12, 12)
[System.Windows.Controls.Grid]::SetColumn($stack, 1)

# top row: drag handle (left) + close (right)
$topRow = New-Object System.Windows.Controls.Grid
$topRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)

$dragHandle = New-Object System.Windows.Controls.Border
$dragHandle.Cursor     = [System.Windows.Input.Cursors]::Hand
$dragHandle.Padding    = New-Object System.Windows.Thickness(0, 2, 0, 2)
$dragHandle.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
$dragHandle.Add_MouseLeftButtonDown({
    try { $window.DragMove() } catch {}
    # A drag ends with a mouse-up that must not be treated as "click to open".
    $script:lastDrag = Get-Date
})
$hint = New-Object System.Windows.Controls.TextBlock
$hint.Text = "$grip $dragW"
$hint.FontSize = 11
$hint.Foreground = New-Brush '#9CA3AF'
$dragHandle.Child = $hint
$topRow.Children.Add($dragHandle) | Out-Null

$closeBox = New-Object System.Windows.Controls.Border
$closeBox.Width               = 30
$closeBox.Height              = 30
$closeBox.CornerRadius        = New-Object System.Windows.CornerRadius(6)
$closeBox.Background          = New-Brush '#F3F4F6'
$closeBox.BorderBrush         = New-Brush '#D1D5DB'
$closeBox.BorderThickness     = New-Object System.Windows.Thickness(1)
$closeBox.Cursor              = [System.Windows.Input.Cursors]::Hand
$closeBox.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
$closeBox.VerticalAlignment   = [System.Windows.VerticalAlignment]::Center
$closeBox.Add_MouseEnter({
    $closeBox.Background  = New-Brush '#FEE2E2'
    $closeBox.BorderBrush = New-Brush '#FCA5A5'
    $closeText.Foreground = New-Brush '#DC2626'
})
$closeBox.Add_MouseLeave({
    $closeBox.Background  = New-Brush '#F3F4F6'
    $closeBox.BorderBrush = New-Brush '#D1D5DB'
    $closeText.Foreground = New-Brush '#6B7280'
})
$closeBox.Add_MouseLeftButtonUp({
    param($sender, $e)
    $e.Handled = $true
    $window.Close()
})
$closeText = New-Object System.Windows.Controls.TextBlock
$closeText.Text                = $closeX
$closeText.FontSize            = 19
$closeText.FontWeight          = [System.Windows.FontWeights]::Bold
$closeText.Foreground          = New-Brush '#6B7280'
$closeText.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
$closeText.VerticalAlignment   = [System.Windows.VerticalAlignment]::Center
$closeBox.Child = $closeText
$topRow.Children.Add($closeBox) | Out-Null
$stack.Children.Add($topRow) | Out-Null

# title
$titleText = New-Object System.Windows.Controls.TextBlock
$titleText.Text         = $title
$titleText.FontWeight   = [System.Windows.FontWeights]::SemiBold
$titleText.FontSize     = 14
$titleText.Foreground   = New-Brush '#111827'
$titleText.TextWrapping = [System.Windows.TextWrapping]::Wrap
$stack.Children.Add($titleText) | Out-Null

# body
if ($body) {
    $bodyText = New-Object System.Windows.Controls.TextBlock
    $bodyText.Text         = $body
    $bodyText.FontSize     = 13
    $bodyText.Foreground   = New-Brush '#4B5563'
    $bodyText.TextWrapping = [System.Windows.TextWrapping]::Wrap
    $bodyText.LineHeight   = 20
    $bodyText.Margin       = New-Object System.Windows.Thickness(0, 4, 0, 0)
    $stack.Children.Add($bodyText) | Out-Null
}

$grid.Children.Add($stack) | Out-Null
$border.Child = $grid
$window.Content = $border

# ---------- click on the card: bring the harness to front, then close -------

$border.Cursor = [System.Windows.Input.Cursors]::Hand
$border.Add_MouseLeftButtonUp({
    param($sender, $e)
    if (((Get-Date) - $script:lastDrag).TotalMilliseconds -lt 350) { return }
    try {
        # Step aside first. This window is topmost and focused; while the harness
        # sits in the tray it re-hides itself as soon as the foreground changes,
        # so the notification must stop competing before we show the harness.
        $window.Hide()
        Write-Diag 'toast hidden before activation'
        $script:activated = Show-HarnessWindow
        Write-Diag ("click -> activated=" + $script:activated)
    } catch {
        Write-Diag ("click handler error: " + $_.Exception.Message)
    }
    $window.Close()
})

# ---------- auto close: the pending request was answered elsewhere ----------
$closeTimer = New-Object System.Windows.Threading.DispatcherTimer
$closeTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$closeTimer.Add_Tick({
    try {
        if ($script:CloseFile -and (Test-Path -LiteralPath $script:CloseFile)) {
            $closeTimer.Stop()
            $window.Close()
        }
    } catch {}
})

# ---------- position on load ----------
$window.Add_Loaded({
    $wa = [System.Windows.SystemParameters]::WorkArea
    if ($null -eq $left -or $null -eq $top) {
        $window.Left = $wa.Right  - $window.Width  - 12
        $window.Top  = $wa.Bottom - $window.Height - 12
    } else {
        $window.Left = [Math]::Max($wa.Left, [Math]::Min($left, $wa.Right - 60))
        $window.Top  = [Math]::Max($wa.Top,  [Math]::Min($top,  $wa.Bottom - 40))
    }
    if ($script:CloseFile) {
        try { $closeTimer.Start() } catch {}
    }
})

# ---------- save position + cleanup on close ----------
$window.Add_Closed({
    try {
        $p = @{ left = [Math]::Round($window.Left, 0); top = [Math]::Round($window.Top, 0) } | ConvertTo-Json
        $dir = Split-Path -Parent $PositionFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Set-Content -LiteralPath $PositionFile -Value $p -Encoding UTF8
    } catch {}
    try { Remove-Item -LiteralPath $ContentFile -Force -ErrorAction SilentlyContinue } catch {}
    try { $closeTimer.Stop() } catch {}
    if ($script:CloseFile) {
        try { Remove-Item -LiteralPath $script:CloseFile -Force -ErrorAction SilentlyContinue } catch {}
    }
})

# ---------- show and run message loop ----------
$window.ShowDialog() | Out-Null

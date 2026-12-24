param(
  [Parameter(Position = 0)]
  [ValidateSet('probe', 'click', 'drag', 'release')]
  [string]$Action = 'probe',
  [string]$PointsJson = '[]',
  [string]$NormPointsJson = '',
  [switch]$NoRelease,
  [double]$HoldMs = 50,
  [double]$StepMs = 18,
  [int]$SubSteps = 4,
  [long]$Hwnd = 0,
  [double]$VpWidth = 0,
  [double]$VpHeight = 0
)

$ErrorActionPreference = "Stop"

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class SeSnakePointerNative
{
    public const uint INPUT_MOUSE = 0;
    public const uint MOUSEEVENTF_MOVE = 0x0001;
    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP = 0x0004;
    public const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
    public const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }

    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT
    {
        public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT { public uint type; public MOUSEINPUT mi; }

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent, EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] private static extern bool GetClientRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] private static extern bool ClientToScreen(IntPtr hWnd, ref POINT point);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);
    [DllImport("user32.dll")] private static extern uint SendInput(uint count, INPUT[] inputs, int size);

    public static List<IntPtr> TopWindows()
    {
        var list = new List<IntPtr>();
        EnumWindows(delegate(IntPtr h, IntPtr l) { list.Add(h); return true; }, IntPtr.Zero);
        return list;
    }

    public static List<IntPtr> ChildWindows(IntPtr parent)
    {
        var list = new List<IntPtr>();
        EnumChildWindows(parent, delegate(IntPtr h, IntPtr l) { list.Add(h); return true; }, IntPtr.Zero);
        return list;
    }

    public static uint GetPid(IntPtr hWnd) { uint pid; GetWindowThreadProcessId(hWnd, out pid); return pid; }
    public static RECT WindowScreenRect(IntPtr hWnd) { RECT r; GetWindowRect(hWnd, out r); return r; }

    public static RECT ClientScreenRect(IntPtr hWnd)
    {
        RECT client; GetClientRect(hWnd, out client);
        POINT p = new POINT { X = 0, Y = 0 };
        ClientToScreen(hWnd, ref p);
        return new RECT { Left = p.X, Top = p.Y, Right = p.X + (client.Right - client.Left), Bottom = p.Y + (client.Bottom - client.Top) };
    }

    public static double DpiScale(IntPtr hWnd)
    {
        try { uint dpi = GetDpiForWindow(hWnd); return dpi > 0 ? dpi / 96.0 : 1.0; }
        catch (EntryPointNotFoundException) { return 1.0; }
    }

    public static bool MoveNorm(int dx, int dy)
    {
        INPUT[] arr = new INPUT[1];
        arr[0].type = INPUT_MOUSE;
        arr[0].mi.dx = dx; arr[0].mi.dy = dy;
        arr[0].mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        return SendInput(1, arr, Marshal.SizeOf(typeof(INPUT))) == 1;
    }

    public static bool LeftButton(uint flag)
    {
        INPUT[] arr = new INPUT[1];
        arr[0].type = INPUT_MOUSE; arr[0].mi.dwFlags = flag;
        return SendInput(1, arr, Marshal.SizeOf(typeof(INPUT))) == 1;
    }
}
'@

# 先启用 Per-Monitor v2（DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4）DPI 感知，失败回退系统 DPI 感知，避免虚拟化坐标与物理像素错位。
$dpiAwareSet = $false
try { $dpiAwareSet = [SeSnakePointerNative]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch { $dpiAwareSet = $false }
if (-not $dpiAwareSet) {
  try { [SeSnakePointerNative]::SetProcessDPIAware() | Out-Null } catch { }
}

function Finish-Json([object]$Obj, [int]$ExitCode = 0) {
  Write-Output ($Obj | ConvertTo-Json -Depth 8 -Compress)
  exit $ExitCode
}

function Convert-RectToScreen($r) {
  [pscustomobject]@{ left = [int]$r.Left; top = [int]$r.Top; width = [int]($r.Right - $r.Left); height = [int]($r.Bottom - $r.Top) }
}

function Get-VirtualScreen {
  $vx = [SeSnakePointerNative]::GetSystemMetrics(76)
  $vy = [SeSnakePointerNative]::GetSystemMetrics(77)
  $vw = [SeSnakePointerNative]::GetSystemMetrics(78)
  $vh = [SeSnakePointerNative]::GetSystemMetrics(79)
  [pscustomobject]@{ left = $vx; top = $vy; width = $vw; height = $vh }
}

function Find-ClientWindow {
  $tops = [SeSnakePointerNative]::TopWindows()
  $visibleTop = 0
  foreach ($h in $tops) { if ([SeSnakePointerNative]::IsWindowVisible($h)) { $visibleTop++ } }
  $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'client' -or $_.ProcessName -eq 'editor' })
  $pidSet = @{}
  foreach ($p in $procs) { $pidSet[[int]$p.Id] = $true }
  if ($procs.Count -eq 0) {
    $code = $(if ($visibleTop -eq 0) { 'CROSS_DESKTOP_UNREACHABLE' } else { 'NO_CLIENT_WINDOW' })
    return [pscustomobject]@{ ok = $false; code = $code; diagnostic = $code; reason = "未找到客户端/编辑器进程"; visibleTop = $visibleTop }
  }
  $best = $null; $bestScore = -1.0; $sawIconic = $false
  foreach ($h in $tops) {
    if ($pidSet.ContainsKey([int][SeSnakePointerNative]::GetPid($h))) {
      if ([SeSnakePointerNative]::IsIconic($h)) { $sawIconic = $true }
      if ([SeSnakePointerNative]::IsWindowVisible($h) -and -not [SeSnakePointerNative]::IsIconic($h)) {
        $r = [SeSnakePointerNative]::ClientScreenRect($h)
        $w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
        $area = [double]($w * $hh)
        $score = $area
        if ($VpWidth -gt 0 -and $VpHeight -gt 0 -and $w -gt 0 -and $hh -gt 0) {
          $expAspect = $VpWidth / $VpHeight
          $aspectErr = [Math]::Abs(($w / $hh) - $expAspect) / $expAspect
          if ($aspectErr -lt 0.15) { $score = $area * (1.0 - $aspectErr) }
        }
        if ($w -gt 0 -and $hh -gt 0 -and $score -gt $bestScore) { $bestScore = $score; $best = $h }
      }
    }
  }
  if ($null -eq $best) {
    $code = $(if ($sawIconic) { 'WINDOW_MINIMIZED' } elseif ($visibleTop -eq 0) { 'CROSS_DESKTOP_UNREACHABLE' } else { 'NO_CLIENT_WINDOW' })
    return [pscustomobject]@{ ok = $false; code = $code; diagnostic = $code; minimized = $sawIconic; reason = "客户端主窗口最小化或当前不可见" }
  }
  return [pscustomobject]@{ ok = $true; hwnd = $best }
}

function Build-ViewportInfo($Main) {
  $h = [IntPtr]$Main.hwnd
  $dpi = [SeSnakePointerNative]::DpiScale($h)
  $bestChild = [IntPtr]::Zero; $bestRank = [double]::MinValue
  foreach ($ch in [SeSnakePointerNative]::ChildWindows($h)) {
    if ([SeSnakePointerNative]::IsWindowVisible($ch) -and -not [SeSnakePointerNative]::IsIconic($ch)) {
      $r = [SeSnakePointerNative]::ClientScreenRect($ch)
      $w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
      if ($w -ge 100 -and $hh -ge 50) {
        $area = [double]($w * $hh)
        $rank = $area
        if ($VpWidth -gt 0 -and $VpHeight -gt 0) {
          # C2/C16：按期望视口宽高比与物理尺寸匹配度挑选游戏视口子窗口，而非盲目按最大面积。
          $expAspect = $VpWidth / $VpHeight
          $aspectErr = [Math]::Abs(($w / $hh) - $expAspect) / $expAspect
          $expectedPhysW = [Math]::Max(1.0, $VpWidth * $dpi)
          $sizeErr = [Math]::Abs($w - $expectedPhysW) / $expectedPhysW
          $rank = -($aspectErr * 10.0 + $sizeErr)
        }
        if ($rank -gt $bestRank) { $bestRank = $rank; $bestChild = $ch }
      }
    }
  }
  $source = "main_client"
  $hVp = $h
  if ($bestChild -ne [IntPtr]::Zero) { $hVp = $bestChild; $source = "child_client" }
  $vpRect = [SeSnakePointerNative]::ClientScreenRect($hVp)
  return [pscustomobject]@{
    ok = $true; visible = $true; minimized = $false;
    hwnd = [long]([IntPtr]$Main.hwnd).ToInt64(); viewport_hwnd = [long]$hVp.ToInt64();
    pid = [int][SeSnakePointerNative]::GetPid($h);
    viewport_screen = (Convert-RectToScreen $vpRect);
    client_screen = (Convert-RectToScreen ([SeSnakePointerNative]::ClientScreenRect($h)));
    window_screen = (Convert-RectToScreen ([SeSnakePointerNative]::WindowScreenRect($h)));
    virtual_screen = (Get-VirtualScreen);
    dpi_scale_x = $dpi; dpi_scale_y = $dpi; viewport_source = $source; vp_width = $VpWidth; vp_height = $VpHeight;
  }
}
function Clamp-Int([double]$Value, [int]$Lo, [int]$Hi) {
  return [int][Math]::Max($Lo, [Math]::Min($Hi, [Math]::Round($Value)))
}

function ConvertTo-NormPoints {
  $norm = @()
  if ($NormPointsJson -and $NormPointsJson.Trim() -ne '' -and $NormPointsJson.Trim() -ne '[]') {
    $items = $NormPointsJson | ConvertFrom-Json
    foreach ($p in $items) { $norm += [pscustomobject]@{ dx = (Clamp-Int ([double]$p.x) 0 65535); dy = (Clamp-Int ([double]$p.y) 0 65535) } }
    return $norm
  }
  $vs = Get-VirtualScreen
  $dw = [Math]::Max(1, $vs.width - 1); $dh = [Math]::Max(1, $vs.height - 1)
  $items = $PointsJson | ConvertFrom-Json
  foreach ($p in $items) {
    $nx = Clamp-Int (([double]$p.x - $vs.left) * 65535.0 / $dw) 0 65535
    $ny = Clamp-Int (([double]$p.y - $vs.top) * 65535.0 / $dh) 0 65535
    $norm += [pscustomobject]@{ dx = $nx; dy = $ny }
  }
  return $norm
}

function Select-TargetHwnd {
  if ($Hwnd -gt 0 -and [SeSnakePointerNative]::IsWindow([IntPtr][long]$Hwnd)) { return [IntPtr][long]$Hwnd }
  $found = Find-ClientWindow
  if (-not $found.ok) { return [IntPtr]::Zero }
  return [IntPtr]$found.hwnd
}

try {
  if ($Action -eq 'probe') {
    $found = Find-ClientWindow
    if (-not $found.ok) { $info = $found | Select-Object *; Finish-Json $info 0 }
    Finish-Json (Build-ViewportInfo $found) 0
  }

  $targetHwnd = Select-TargetHwnd
  if ($targetHwnd -eq [IntPtr]::Zero) {
    Finish-Json ([pscustomobject]@{ ok = $false; code = "NO_CLIENT_WINDOW"; reason = "执行指针动作前未找到可用窗口" }) 1
  }
  if ($Action -ne 'release') {
    [SeSnakePointerNative]::SetForegroundWindow($targetHwnd) | Out-Null
    Start-Sleep -Milliseconds 120
  }

  if ($Action -eq 'release') {
    $okUp = [SeSnakePointerNative]::LeftButton([SeSnakePointerNative]::MOUSEEVENTF_LEFTUP)
    Finish-Json ([pscustomobject]@{ ok = $okUp; action = "release" }) $(if ($okUp) { 0 } else { 1 })
  }

  $norm = @(ConvertTo-NormPoints)
  if ($norm.Count -lt 1) {
    Finish-Json ([pscustomobject]@{ ok = $false; code = "INVALID_POINTS"; reason = "缺少有效屏幕坐标点" }) 1
  }

  $moveOk = $true
  $moveErr = ""
  if ($Action -eq 'click') {
    $m0 = [SeSnakePointerNative]::MoveNorm($norm[0].dx, $norm[0].dy)
    if (-not $m0) { $moveOk = $false; $moveErr = "click 初始 MoveNorm SendInput 返回 0（可能被 UIPI/桌面权限拦截）" }
    Start-Sleep -Milliseconds 20
    $down = [SeSnakePointerNative]::LeftButton([SeSnakePointerNative]::MOUSEEVENTF_LEFTDOWN)
    Start-Sleep -Milliseconds ([int][Math]::Max(10, $HoldMs))
    $up = [SeSnakePointerNative]::LeftButton([SeSnakePointerNative]::MOUSEEVENTF_LEFTUP)
    $okClick = $moveOk -and $down -and $up
    $reason = $(if ($okClick) { '' } elseif (-not $moveOk) { $moveErr } else { 'LeftButton SendInput 注入失败' })
    Finish-Json ([pscustomobject]@{ ok = $okClick; action = "click"; move_ok = $moveOk; reason = $reason }) $(if ($okClick) { 0 } else { 1 })
  }

  $first = $norm[0]
  $mFirst = [SeSnakePointerNative]::MoveNorm($first.dx, $first.dy)
  if (-not $mFirst) { $moveOk = $false; $moveErr = "drag 起点 MoveNorm SendInput 返回 0" }
  Start-Sleep -Milliseconds 20
  $pressed = [SeSnakePointerNative]::LeftButton([SeSnakePointerNative]::MOUSEEVENTF_LEFTDOWN)
  Start-Sleep -Milliseconds ([int][Math]::Max(10, $HoldMs))
  $stepsCount = [Math]::Max(1, $SubSteps)
  for ($i = 1; $i -lt $norm.Count; $i++) {
    $prev = $norm[$i - 1]; $curr = $norm[$i]
    for ($s = 1; $s -le $stepsCount; $s++) {
      $t = $s / $stepsCount
      $dx = Clamp-Int ($prev.dx + ($curr.dx - $prev.dx) * $t) 0 65535
      $dy = Clamp-Int ($prev.dy + ($curr.dy - $prev.dy) * $t) 0 65535
      $mStep = [SeSnakePointerNative]::MoveNorm($dx, $dy)
      if (-not $mStep) {
        $moveOk = $false
        if ($moveErr -eq "") { $moveErr = "drag 路径第 " + $i + " 段插值 MoveNorm SendInput 返回 0" }
      }
      Start-Sleep -Milliseconds ([int][Math]::Max(1, $StepMs))
    }
  }
  Start-Sleep -Milliseconds ([int][Math]::Max(0, $HoldMs))
  $released = $false
  if (-not $NoRelease) {
    $released = [SeSnakePointerNative]::LeftButton([SeSnakePointerNative]::MOUSEEVENTF_LEFTUP)
  }
  $ok = $moveOk -and $pressed -and ($NoRelease -or $released)
  $reason = $(if ($ok) { "" } elseif (-not $moveOk) { $moveErr } elseif (-not $pressed) { "drag LEFTDOWN 注入失败" } else { "drag LEFTUP 注入失败" })
  Finish-Json ([pscustomobject]@{ ok = $ok; action = "drag"; move_ok = $moveOk; released = $released; held = [bool]$NoRelease; points = $norm.Count; reason = $reason }) $(if ($ok) { 0 } else { 1 })
} catch {
  Finish-Json ([pscustomobject]@{ ok = $false; code = "POINTER_SCRIPT_ERROR"; reason = $_.Exception.Message }) 1
}

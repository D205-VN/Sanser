# Sanser exam guard for Windows. Run by exam_guard.rs (with network_windows.ps1
# prepended) and its settings in SANSER_EXAM_GUARD. Prints one JSON object per
# line on stdout.
$ErrorActionPreference = 'Stop'
Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class SanserGuard {
  public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr window, StringBuilder text, int count);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr window);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint msg, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
  public static string Title(IntPtr window) {
    var text = new StringBuilder(512);
    GetWindowText(window, text, text.Capacity);
    return text.ToString();
  }
  public static IntPtr[] VisibleWindows() {
    var list = new List<IntPtr>();
    EnumWindows((wnd, param) => {
      if (IsWindowVisible(wnd) && !IsIconic(wnd)) list.Add(wnd);
      return true;
    }, IntPtr.Zero);
    return list.ToArray();
  }
  public static void CloseWindow(IntPtr window) {
    PostMessage(window, 0x0010, IntPtr.Zero, IntPtr.Zero);
  }
  public static void Bring(IntPtr window) {
    if (IsIconic(window)) ShowWindow(window, 9);
    // A tap of Alt lets this process move the foreground.
    keybd_event(0x12, 0, 0, UIntPtr.Zero);
    keybd_event(0x12, 0, 2, UIntPtr.Zero);
    SetForegroundWindow(window);
  }
}
"@
$config = $env:SANSER_EXAM_GUARD | ConvertFrom-Json
$SanserDir = [string]$config.stateDir
$allowed = @($config.allowed | ForEach-Object { $_.ToLowerInvariant() })
$system = @($config.system | ForEach-Object { $_.ToLowerInvariant() })
$quiet = @($config.quiet | ForEach-Object { $_.ToLowerInvariant() })
$terminals = @($config.terminalApps | ForEach-Object { $_.ToLowerInvariant() })
$aiCliBins = @($config.aiCliBins | ForEach-Object { $_.ToLowerInvariant() })
$allowedHosts = @($config.allowedHosts | ForEach-Object { [string]$_ })
$self = [int]$config.selfPid
$sites = @($config.aiTitles | ForEach-Object { [regex]::new($_, 'IgnoreCase') })
$aiTermTitles = @($config.aiTerminalTitles | ForEach-Object { [regex]::new($_, 'IgnoreCase') })
$aiExtTitles = @($config.aiExtTitles | ForEach-Object { [regex]::new($_, 'IgnoreCase') })
$aiCliArgs = @($config.aiCliArgs | ForEach-Object { [regex]::new($_, 'IgnoreCase') })
$aiExtProcs = @($config.aiExtProcs | ForEach-Object { [regex]::new($_, 'IgnoreCase') })
$cliRuntimes = @('node', 'python', 'python3', 'py', 'deno', 'bun', 'cmd', 'powershell', 'pwsh', 'wsl', 'bash', 'sh', 'gh')
$protectedHosts = @('code.exe', 'chrome.exe', 'msedge.exe', 'firefox.exe', 'brave.exe', 'vivaldi.exe', 'opera.exe', 'devenv.exe', 'idea64.exe', 'pycharm64.exe', 'webstorm64.exe', 'goland64.exe', 'clion64.exe', 'rider64.exe')

function Send($value) {
  [Console]::Out.WriteLine(($value | ConvertTo-Json -Compress))
  [Console]::Out.Flush()
}
function Matches-Any([string]$value, $words) {
  $lower = $value.ToLowerInvariant()
  foreach ($word in $words) { if ($lower.Contains($word)) { return $true } }
  return $false
}
function Matches-Regex([string]$value, $patterns) {
  if (-not $value) { return $null }
  foreach ($pattern in $patterns) {
    $m = $pattern.Match($value)
    if ($m.Success) { return $m.Value.Trim() }
  }
  return $null
}
function Bring-Back {
  foreach ($process in Get-Process) {
    if ($process.MainWindowHandle -eq [IntPtr]::Zero) { continue }
    if ($allowed -contains ($process.ProcessName.ToLowerInvariant() + '.exe')) { [SanserGuard]::Bring($process.MainWindowHandle); return }
  }
  $sanser = Get-Process -Id $self -ErrorAction SilentlyContinue
  if ($sanser -and $sanser.MainWindowHandle -ne [IntPtr]::Zero) { [SanserGuard]::Bring($sanser.MainWindowHandle) }
}

function Get-FirewallActive {
  if (-not $SanserDir) { return $false }
  $alive = Join-Path $SanserDir 'firewall-alive'
  if (-not (Test-Path $alive)) { return $false }
  try {
    $item = Get-Item -Path $alive -ErrorAction Stop
    if (([DateTime]::UtcNow - $item.LastWriteTimeUtc).TotalSeconds -gt 10) { return $false }
    return ((Get-Content -Raw -Path $alive -ErrorAction Stop).Trim() -eq 'ok')
  } catch { return $false }
}

$lastNetworkMode = ''
$proxyReady = $false
function Sync-Network([bool]$initial) {
  if (-not $SanserDir -or -not (Get-Command Set-SanserProxy -ErrorAction SilentlyContinue)) { return }
  if (-not $config.blockNetwork) {
    [void](Restore-SanserProxy)
    if ($lastNetworkMode -ne 'off') { $lastNetworkMode = 'off'; Send @{ t = 'network'; d = 'off' } }
    return
  }
  try {
    if ($initial) {
      Set-SanserProxy $allowedHosts
      $proxyReady = $true
    } elseif (-not (Test-SanserProxy $allowedHosts)) {
      Set-SanserProxy $allowedHosts
      $proxyReady = $true
      Send @{ t = 'network-changed'; d = 'Windows proxy' }
    } else {
      $proxyReady = $true
    }
  } catch {
    if (-not $proxyReady) { Send @{ t = 'network-failed'; d = 'Windows proxy' } }
  }
  $mode = if (Get-FirewallActive) { 'firewall' } elseif ($proxyReady) { 'proxy' } else { 'off' }
  if ($mode -ne $lastNetworkMode) {
    $lastNetworkMode = $mode
    Send @{ t = 'network'; d = $mode }
  }
}

function Scan-AiWindows {
  $fg = [SanserGuard]::GetForegroundWindow()
  foreach ($wnd in [SanserGuard]::VisibleWindows()) {
    [uint32]$wndPid = 0
    [void][SanserGuard]::GetWindowThreadProcessId($wnd, [ref]$wndPid)
    if ($wndPid -eq 0 -or $wndPid -eq $self -or $wndPid -eq $PID) { continue }
    $title = [SanserGuard]::Title($wnd)
    if ([string]::IsNullOrWhiteSpace($title)) { continue }
    $procName = ''
    $procFile = ''
    try {
      $p = Get-Process -Id $wndPid -ErrorAction Stop
      $procName = $p.ProcessName
      $procFile = $p.ProcessName.ToLowerInvariant() + '.exe'
    } catch { continue }
    if ($terminals -contains $procFile) {
      if ($null -ne (Matches-Regex $title $aiTermTitles)) {
        [SanserGuard]::CloseWindow($wnd)
        [void][SanserGuard]::ShowWindow($wnd, 6)
        if (-not ($allowed -contains $procFile)) { try { Stop-Process -Id $wndPid -Force } catch { } }
        if ($wnd -eq $fg) { Bring-Back }
        Send @{ t = 'ai-cli'; d = ($procName + ': ' + $title) }
        continue
      }
    }
    if ($null -ne (Matches-Regex $title $aiExtTitles)) {
      [SanserGuard]::CloseWindow($wnd)
      [void][SanserGuard]::ShowWindow($wnd, 6)
      if ($wnd -eq $fg) { Bring-Back }
      Send @{ t = 'ai-extension'; d = ($procName + ': ' + $title) }
    }
  }
}

function Scan-AiProcesses {
  $procs = @(Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,Name,CommandLine -ErrorAction SilentlyContinue)
  if ($procs.Count -eq 0) { return }
  $byId = @{}
  foreach ($proc in $procs) { $byId[[int]$proc.ProcessId] = $proc }
  foreach ($proc in $procs) {
    $id = [int]$proc.ProcessId
    $parentId = [int]$proc.ParentProcessId
    if ($id -eq $self -or $id -eq $PID -or $parentId -eq $self -or $parentId -eq $PID) { continue }
    $pName = ([string]$proc.Name).ToLowerInvariant()
    if (-not $pName) { continue }
    $base = [System.IO.Path]::GetFileNameWithoutExtension($pName)
    $cmd = [string]$proc.CommandLine

    # Dedicated AI extension servers / binaries (never kill an allowed host IDE/browser main process).
    $isProtectedHost = ($allowed -contains $pName) -and ($protectedHosts -contains $pName)
    if (-not $isProtectedHost) {
      $extHit = Matches-Regex ($pName + ' ' + $cmd) $aiExtProcs
      if ($null -ne $extHit) {
        try { Stop-Process -Id $id -Force -ErrorAction Stop } catch { }
        Send @{ t = 'ai-extension'; d = ($base + ' (' + $extHit + ')') }
        continue
      }
    }

    # Terminal / CLI AI tools (standalone binaries or node/python/shell invocations).
    $cliLabel = $null
    if ($aiCliBins -contains $base) {
      $cliLabel = $base
    } elseif (($cliRuntimes -contains $base) -and $cmd) {
      $argHit = Matches-Regex $cmd $aiCliArgs
      if ($null -ne $argHit) {
        $cleanHit = ($argHit -replace '["''\s]+', ' ').Trim()
        $cliLabel = if ($cleanHit) { $base + ': ' + $cleanHit } else { $base }
      }
    }
    if ($null -ne $cliLabel) {
      try { Stop-Process -Id $id -Force -ErrorAction Stop } catch { }
      if ($byId.ContainsKey($parentId) -and $parentId -ne $self) {
        $parentFile = ([string]$byId[$parentId].Name).ToLowerInvariant()
        if (($terminals -contains $parentFile) -and -not ($allowed -contains $parentFile)) {
          try {
            $parentProc = Get-Process -Id $parentId -ErrorAction Stop
            if ($parentProc.MainWindowHandle -ne [IntPtr]::Zero) { [SanserGuard]::CloseWindow($parentProc.MainWindowHandle) }
          } catch { }
        }
      }
      Send @{ t = 'ai-cli'; d = $cliLabel }
    }
  }
}

Sync-Network $true
Send @{ t = 'ready' }
$lastFront = $null
$lastTitle = $null
$tick = 0
while ($true) {
  $tick += 1
  # Sanser was closed or killed: undo our proxy and stop guarding.
  if (-not (Get-Process -Id $self -ErrorAction SilentlyContinue)) {
    if ($config.blockNetwork -and (Get-Command Restore-SanserProxy -ErrorAction SilentlyContinue)) { [void](Restore-SanserProxy) }
    exit 0
  }
  if (($tick % 6) -eq 0) { Sync-Network $false }
  if ($config.blockAi -and ($tick % 2) -eq 0) { Scan-AiWindows }
  if ($config.blockAi -and ($tick % 6) -eq 0) { Scan-AiProcesses }
  if ($config.blockAi -and ($tick % 3) -eq 0) {
    foreach ($process in Get-Process) {
      if ($process.Id -eq $self -or $process.MainWindowHandle -eq [IntPtr]::Zero) { continue }
      $file = $process.ProcessName.ToLowerInvariant() + '.exe'
      if ($allowed -contains $file) { continue }
      $label = $process.ProcessName + ' ' + [string]$process.Description
      if (-not (Matches-Any $label $config.aiApps)) { continue }
      try { Stop-Process -Id $process.Id -Force } catch { }
      Send @{ t = 'ai-app'; d = $process.ProcessName }
    }
  }
  $window = [SanserGuard]::GetForegroundWindow()
  if ($window -ne [IntPtr]::Zero) {
    [uint32]$processId = 0
    [void][SanserGuard]::GetWindowThreadProcessId($window, [ref]$processId)
    $file = ''
    $name = ''
    try {
      $process = Get-Process -Id $processId
      $file = $process.ProcessName.ToLowerInvariant() + '.exe'
      $name = $process.ProcessName
    } catch { }
    $title = [SanserGuard]::Title($window)
    if ($file -ne $lastFront) { Send @{ t = 'front'; d = $(if ($title) { $name + ': ' + $title } else { $name }) }; $lastFront = $file; $lastTitle = $null }
    $isSelf = $processId -eq $self
    $ok = $isSelf -or $file -eq '' -or ($allowed -contains $file) -or ($system -contains $file)
    if (-not $ok) {
      # Clicking the taskbar or Start is not reported, only undone.
      if (-not (($quiet -contains $file) -and -not $title)) { Send @{ t = 'left-app'; d = $(if ($title) { $name + ': ' + $title } else { $name }) } }
      if (-not ($quiet -contains $file)) { [void][SanserGuard]::ShowWindow($window, 6) }
      Bring-Back
    } elseif ($config.blockAi -and -not $isSelf -and $title -and $title -ne $lastTitle) {
      $lastTitle = $title
      if (($terminals -contains $file) -and ($null -ne (Matches-Regex $title $aiTermTitles))) {
        [SanserGuard]::CloseWindow($window)
        [void][SanserGuard]::ShowWindow($window, 6)
        Send @{ t = 'ai-cli'; d = ($name + ': ' + $title) }
        $lastTitle = $null
        Bring-Back
      } elseif ($null -ne (Matches-Regex $title $aiExtTitles)) {
        [SanserGuard]::CloseWindow($window)
        [void][SanserGuard]::ShowWindow($window, 6)
        Send @{ t = 'ai-extension'; d = ($name + ': ' + $title) }
        $lastTitle = $null
        Bring-Back
      } else {
        foreach ($site in $sites) {
          if ($site.IsMatch($title)) {
            Send @{ t = 'ai-site'; d = $name + ': ' + $title }
            $lastTitle = $null
            $sanser = Get-Process -Id $self -ErrorAction SilentlyContinue
            if ($sanser -and $sanser.MainWindowHandle -ne [IntPtr]::Zero) { [SanserGuard]::Bring($sanser.MainWindowHandle) }
            break
          }
        }
      }
    }
  }
  Start-Sleep -Milliseconds ([int]$config.intervalMs)
}

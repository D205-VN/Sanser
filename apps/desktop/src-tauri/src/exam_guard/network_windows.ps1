# Sanser exam internet block for Windows, per-user layer. Defines functions
# only; exam_guard.rs puts it in front of the guard script and of the restore
# command. Needs $SanserDir (the exam state folder) before a function runs.
#
# The user's system proxy points at a dead local port, so browsers, IDEs and
# most apps cannot reach the internet. The Sanser server stays on the bypass
# list. No administrator rights are needed, and the user's own settings are
# saved first and put back when the exam ends (also after a crash: Sanser
# restores them on its next start).
if ($null -eq $InetKey) { $InetKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' }
$SanserBlackHole = '127.0.0.1:9'
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class SanserInet {
  [DllImport("wininet.dll", SetLastError = true)] static extern bool InternetSetOption(IntPtr handle, int option, IntPtr buffer, int length);
  public static void Refresh() {
    // INTERNET_OPTION_SETTINGS_CHANGED, then INTERNET_OPTION_REFRESH.
    InternetSetOption(IntPtr.Zero, 39, IntPtr.Zero, 0);
    InternetSetOption(IntPtr.Zero, 37, IntPtr.Zero, 0);
  }
}
"@

function Get-SanserProxyBackupPath { Join-Path $SanserDir 'proxy-backup.json' }

function Get-SanserProxyWanted([string[]]$hosts) {
  $bypass = @('<local>', 'localhost', '127.0.0.1', '[::1]') + @($hosts | Where-Object { $_ })
  @{ ProxyServer = $SanserBlackHole; ProxyOverride = ($bypass -join ';') }
}

function Read-SanserProxy {
  $item = Get-ItemProperty -Path $InetKey -ErrorAction SilentlyContinue
  [ordered]@{
    ProxyEnable = $(if ($item) { $item.ProxyEnable } else { $null })
    ProxyServer = $(if ($item) { $item.ProxyServer } else { $null })
    ProxyOverride = $(if ($item) { $item.ProxyOverride } else { $null })
    AutoConfigURL = $(if ($item) { $item.AutoConfigURL } else { $null })
  }
}

function Test-SanserProxy([string[]]$hosts) {
  $wanted = Get-SanserProxyWanted $hosts
  $now = Read-SanserProxy
  ([int]$now.ProxyEnable -eq 1) -and ($now.ProxyServer -eq $wanted.ProxyServer) -and
    ($now.ProxyOverride -eq $wanted.ProxyOverride) -and (-not $now.AutoConfigURL)
}

function Set-SanserProxy([string[]]$hosts) {
  if (-not (Test-Path $InetKey)) { New-Item -Path $InetKey -Force | Out-Null }
  $backup = Get-SanserProxyBackupPath
  # Saved once: a second apply (after a restart) must not save the dead proxy.
  if (-not (Test-Path $backup)) {
    if (-not (Test-Path $SanserDir)) { New-Item -ItemType Directory -Path $SanserDir -Force | Out-Null }
    (Read-SanserProxy) | ConvertTo-Json -Compress | Set-Content -Path $backup -Encoding UTF8
  }
  $wanted = Get-SanserProxyWanted $hosts
  Set-ItemProperty -Path $InetKey -Name ProxyEnable -Value 1 -Type DWord
  Set-ItemProperty -Path $InetKey -Name ProxyServer -Value $wanted.ProxyServer -Type String
  Set-ItemProperty -Path $InetKey -Name ProxyOverride -Value $wanted.ProxyOverride -Type String
  Remove-ItemProperty -Path $InetKey -Name AutoConfigURL -ErrorAction SilentlyContinue
  [SanserInet]::Refresh()
}

function Set-SanserValue([string]$name, $value, [string]$type) {
  if ($null -eq $value) { Remove-ItemProperty -Path $InetKey -Name $name -ErrorAction SilentlyContinue }
  else { Set-ItemProperty -Path $InetKey -Name $name -Value $value -Type $type }
}

# True when something was put back.
function Restore-SanserProxy {
  $backup = Get-SanserProxyBackupPath
  $restored = $false
  if (Test-Path $backup) {
    try {
      $saved = Get-Content -Raw -Path $backup | ConvertFrom-Json
      Set-SanserValue 'ProxyEnable' $(if ($null -ne $saved.ProxyEnable) { [int]$saved.ProxyEnable } else { $null }) 'DWord'
      Set-SanserValue 'ProxyServer' $saved.ProxyServer 'String'
      Set-SanserValue 'ProxyOverride' $saved.ProxyOverride 'String'
      Set-SanserValue 'AutoConfigURL' $saved.AutoConfigURL 'String'
    } catch { }
    Remove-Item -Path $backup -Force -ErrorAction SilentlyContinue
    $restored = $true
  }
  # A lost or broken backup must never leave the dead proxy behind.
  $now = Read-SanserProxy
  if ($now.ProxyServer -eq $SanserBlackHole) {
    Set-ItemProperty -Path $InetKey -Name ProxyEnable -Value 0 -Type DWord
    Remove-ItemProperty -Path $InetKey -Name ProxyServer -ErrorAction SilentlyContinue
    $restored = $true
  }
  if ($restored) { [SanserInet]::Refresh() }
  $restored
}

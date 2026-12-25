//! Applications the host can pick in Settings → Host → Blocked apps.
//! Read only: nothing is started, stopped or sent anywhere.

use serde::{Deserialize, Serialize};

use crate::error::DesktopError;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RunningApp {
    /// macOS bundle identifier or Windows executable file name.
    pub id: String,
    pub name: String,
}

/// Visible window on the primary display, normalized to 0..10000 for region sharing.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct OpenWindow {
    pub title: String,
    pub app: String,
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
}

#[tauri::command]
pub async fn list_open_windows() -> Result<Vec<OpenWindow>, DesktopError> {
    tauri::async_runtime::spawn_blocking(open_windows)
        .await
        .map_err(|_| DesktopError::Unavailable("unable to list open windows".into()))?
}

fn clean_windows(items: Vec<OpenWindow>) -> Vec<OpenWindow> {
    let mut out = Vec::new();
    for item in items {
        let title = item
            .title
            .chars()
            .filter(|c| !c.is_control())
            .take(80)
            .collect::<String>()
            .trim()
            .to_owned();
        let app = item
            .app
            .chars()
            .filter(|c| !c.is_control())
            .take(60)
            .collect::<String>()
            .trim()
            .to_owned();
        if title.is_empty() && app.is_empty() {
            continue;
        }
        let x = item.x.min(9_500);
        let y = item.y.min(9_500);
        let width = item.width.clamp(500, 10_000 - x);
        let height = item.height.clamp(500, 10_000 - y);
        let cleaned = OpenWindow {
            title,
            app,
            x,
            y,
            width,
            height,
        };
        if !out.iter().any(|existing: &OpenWindow| {
            existing.title == cleaned.title
                && existing.app == cleaned.app
                && existing.x == cleaned.x
                && existing.y == cleaned.y
        }) {
            out.push(cleaned);
        }
        if out.len() >= 40 {
            break;
        }
    }
    out
}

#[cfg(target_os = "macos")]
fn open_windows() -> Result<Vec<OpenWindow>, DesktopError> {
    const SCRIPT: &str = "ObjC.import('AppKit');ObjC.import('CoreGraphics');\
var b=$.CGDisplayBounds($.CGMainDisplayID());var sw=Math.max(1,b.size.width),sh=Math.max(1,b.size.height);\
var list=ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1|16,0));var out=[];\
for(var i=0;i<list.count;i++){var w=list.objectAtIndex(i);if(w.objectForKey('kCGWindowLayer').js!==0)continue;\
var owner=w.objectForKey('kCGWindowOwnerName');var app=owner&&!owner.isNil()?owner.js:'';\
if(app==='Sanser')continue;\
var name=w.objectForKey('kCGWindowName');var title=name&&!name.isNil()?name.js:'';\
var d=w.objectForKey('kCGWindowBounds');if(!d||d.isNil())continue;\
var rx=Math.max(0,(d.objectForKey('X').js-b.origin.x)/sw),ry=Math.max(0,(d.objectForKey('Y').js-b.origin.y)/sh);\
var rw=Math.min(1-rx,d.objectForKey('Width').js/sw),rh=Math.min(1-ry,d.objectForKey('Height').js/sh);\
if(rw<0.05||rh<0.05)continue;\
out.push({title:title||app,app:app,x:Math.round(rx*10000),y:Math.round(ry*10000),width:Math.round(rw*10000),height:Math.round(rh*10000)});}\
JSON.stringify(out)";
    let output = std::process::Command::new("/usr/bin/osascript")
        .args(["-l", "JavaScript", "-e", SCRIPT])
        .output()
        .map_err(|_| DesktopError::Unavailable("unable to list open windows".into()))?;
    if !output.status.success() {
        return Ok(Vec::new());
    }
    let parsed: Vec<OpenWindow> = serde_json::from_slice(&output.stdout).unwrap_or_default();
    Ok(clean_windows(parsed))
}

#[cfg(windows)]
fn open_windows() -> Result<Vec<OpenWindow>, DesktopError> {
    const SCRIPT: &str = r#"
Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class SanserWinList {
  public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc fn, IntPtr p);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr w);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr w);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr w, out uint pid);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr w, StringBuilder s, int c);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr w, out RECT r);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr w, int attr, out int val, int size);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr w, int attr, out RECT r, int size);
  public static List<IntPtr> All() {
    var list = new List<IntPtr>();
    EnumWindows((w, p) => {
      if (!IsWindowVisible(w) || IsIconic(w)) return true;
      int cloaked = 0;
      if (DwmGetWindowAttribute(w, 14, out cloaked, 4) == 0 && cloaked != 0) return true;
      list.Add(w);
      return true;
    }, IntPtr.Zero);
    return list;
  }
}
"@
$sw = [Math]::Max(1, [SanserWinList]::GetSystemMetrics(0))
$sh = [Math]::Max(1, [SanserWinList]::GetSystemMetrics(1))
$self = $PID
$items = @()
foreach ($w in [SanserWinList]::All()) {
  $sb = New-Object System.Text.StringBuilder 256
  [void][SanserWinList]::GetWindowText($w, $sb, 256)
  $title = $sb.ToString().Trim()
  if (-not $title) { continue }
  [uint32]$wpid = 0
  [void][SanserWinList]::GetWindowThreadProcessId($w, [ref]$wpid)
  if ($wpid -eq $self) { continue }
  $app = ''
  try { $app = (Get-Process -Id $wpid -ErrorAction Stop).ProcessName } catch { continue }
  if ($app -ieq 'sanser' -or $app -ieq 'TextInputHost' -or $app -ieq 'Program Manager') { continue }
  $r = New-Object SanserWinList+RECT
  if ([SanserWinList]::DwmGetWindowAttribute($w, 9, [ref]$r, [System.Runtime.InteropServices.Marshal]::SizeOf($r)) -ne 0) {
    [void][SanserWinList]::GetWindowRect($w, [ref]$r)
  }
  $left = [Math]::Max(0, $r.Left); $top = [Math]::Max(0, $r.Top)
  $right = [Math]::Min($sw, $r.Right); $bottom = [Math]::Min($sh, $r.Bottom)
  if (($right - $left) -lt ($sw * 0.05) -or ($bottom - $top) -lt ($sh * 0.05)) { continue }
  $x = [int][Math]::Round(($left / [double]$sw) * 10000)
  $y = [int][Math]::Round(($top / [double]$sh) * 10000)
  $width = [Math]::Min(10000 - $x, [int][Math]::Round((($right - $left) / [double]$sw) * 10000))
  $height = [Math]::Min(10000 - $y, [int][Math]::Round((($bottom - $top) / [double]$sh) * 10000))
  $items += @{ title = $title; app = $app; x = $x; y = $y; width = $width; height = $height }
}
ConvertTo-Json -Compress -InputObject @($items)
"#;
    let output = crate::exam_guard::powershell(SCRIPT)
        .output()
        .map_err(|_| DesktopError::Unavailable("unable to list open windows".into()))?;
    if !output.status.success() {
        return Ok(Vec::new());
    }
    let parsed: Vec<OpenWindow> = serde_json::from_slice(&output.stdout).unwrap_or_default();
    Ok(clean_windows(parsed))
}

#[cfg(not(any(target_os = "macos", windows)))]
#[allow(clippy::unnecessary_wraps)]
fn open_windows() -> Result<Vec<OpenWindow>, DesktopError> {
    Ok(clean_windows(Vec::new()))
}

#[tauri::command]
pub async fn list_running_apps() -> Result<Vec<RunningApp>, DesktopError> {
    tauri::async_runtime::spawn_blocking(list)
        .await
        .map_err(|_| DesktopError::Unavailable("unable to list running apps".into()))?
}

fn tidy(mut apps: Vec<RunningApp>) -> Vec<RunningApp> {
    apps.retain(|app| crate::engine::valid_blocked_app_id(&app.id));
    apps.sort_by_key(|app| app.name.to_lowercase());
    apps.dedup_by(|a, b| a.id.eq_ignore_ascii_case(&b.id));
    apps.truncate(200);
    apps
}

#[cfg(target_os = "macos")]
fn list() -> Result<Vec<RunningApp>, DesktopError> {
    // NSWorkspace through JavaScript for Automation: regular (Dock) apps only.
    // It reads this Mac's process list and needs no Automation permission.
    const SCRIPT: &str = "ObjC.import('AppKit');var a=$.NSWorkspace.sharedWorkspace.runningApplications;var o=[];\
for(var i=0;i<a.count;i++){var x=a.objectAtIndex(i);if(x.activationPolicy==0&&!x.bundleIdentifier.isNil()){\
o.push({id:x.bundleIdentifier.js,name:x.localizedName.isNil()?x.bundleIdentifier.js:x.localizedName.js});}}JSON.stringify(o)";
    let output = std::process::Command::new("/usr/bin/osascript")
        .args(["-l", "JavaScript", "-e", SCRIPT])
        .output()
        .map_err(|_| DesktopError::Unavailable("unable to list running apps".into()))?;
    if !output.status.success() {
        return Err(DesktopError::Unavailable(
            "unable to list running apps".into(),
        ));
    }
    let apps: Vec<RunningApp> = serde_json::from_slice(&output.stdout)
        .map_err(|_| DesktopError::Unavailable("unable to read the running app list".into()))?;
    Ok(tidy(
        apps.into_iter()
            .filter(|app| app.id != "com.sanser.desktop")
            .collect(),
    ))
}

#[cfg(windows)]
fn list() -> Result<Vec<RunningApp>, DesktopError> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let output = std::process::Command::new("tasklist")
        .args(["/FO", "CSV", "/NH"])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|_| DesktopError::Unavailable("unable to list running apps".into()))?;
    if !output.status.success() {
        return Err(DesktopError::Unavailable(
            "unable to list running apps".into(),
        ));
    }
    Ok(tidy(parse_tasklist(&String::from_utf8_lossy(
        &output.stdout,
    ))))
}

#[cfg(not(any(target_os = "macos", windows)))]
#[allow(clippy::unnecessary_wraps)]
fn list() -> Result<Vec<RunningApp>, DesktopError> {
    Ok(tidy(Vec::new()))
}

/// System processes the remote person never opens; hidden from the picker.
#[cfg_attr(not(any(windows, test)), allow(dead_code))]
const WINDOWS_SYSTEM: &[&str] = &[
    "system idle process",
    "system",
    "registry",
    "smss.exe",
    "csrss.exe",
    "wininit.exe",
    "services.exe",
    "lsass.exe",
    "svchost.exe",
    "fontdrvhost.exe",
    "winlogon.exe",
    "dwm.exe",
    "conhost.exe",
    "sihost.exe",
    "taskhostw.exe",
    "ctfmon.exe",
    "runtimebroker.exe",
    "searchhost.exe",
    "startmenuexperiencehost.exe",
    "textinputhost.exe",
    "dllhost.exe",
    "wmiprvse.exe",
    "spoolsv.exe",
    "memory compression",
    "secure system",
    "lsaiso.exe",
    "audiodg.exe",
    "tasklist.exe",
    "sanser.exe",
    "sanser-host-windows.exe",
];

#[cfg_attr(not(any(windows, test)), allow(dead_code))]
fn parse_tasklist(text: &str) -> Vec<RunningApp> {
    text.lines()
        .filter_map(|line| {
            let name = line.trim().strip_prefix('"')?.split('"').next()?.trim();
            let lower = name.to_ascii_lowercase();
            let executable = std::path::Path::new(name)
                .extension()
                .is_some_and(|extension| extension.eq_ignore_ascii_case("exe"));
            if !executable || WINDOWS_SYSTEM.contains(&lower.as_str()) {
                return None;
            }
            Some(RunningApp {
                id: name.to_owned(),
                name: name[..name.len() - 4].to_owned(),
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tasklist_lines_become_unique_user_apps() {
        let text = "\"System Idle Process\",\"0\",\"Services\",\"0\",\"8 K\"\r\n\
\"svchost.exe\",\"1000\",\"Services\",\"0\",\"9,000 K\"\r\n\
\"chrome.exe\",\"4200\",\"Console\",\"1\",\"120,000 K\"\r\n\
\"chrome.exe\",\"4300\",\"Console\",\"1\",\"80,000 K\"\r\n\
\"Discord.exe\",\"5000\",\"Console\",\"1\",\"90,000 K\"\r\n\
garbage line\r\n";
        let apps = tidy(parse_tasklist(text));
        assert_eq!(
            apps,
            [
                RunningApp {
                    id: "chrome.exe".into(),
                    name: "chrome".into()
                },
                RunningApp {
                    id: "Discord.exe".into(),
                    name: "Discord".into()
                },
            ]
        );
    }

    #[test]
    fn open_windows_are_clamped_and_deduplicated() {
        let windows = clean_windows(vec![
            OpenWindow {
                title: "  main.rs - Visual Studio Code\n".into(),
                app: "Code".into(),
                x: 5_000,
                y: 0,
                width: 6_000,
                height: 10_000,
            },
            OpenWindow {
                title: "main.rs - Visual Studio Code".into(),
                app: "Code".into(),
                x: 5_000,
                y: 0,
                width: 5_000,
                height: 10_000,
            },
        ]);
        assert_eq!(windows.len(), 1);
        assert_eq!(windows[0].width, 5_000);
        assert_eq!(windows[0].title, "main.rs - Visual Studio Code");
    }
}

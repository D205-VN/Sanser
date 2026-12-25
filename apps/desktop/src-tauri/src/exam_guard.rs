//! Exam mode on the student computer. See docs/exam-mode.md.
//!
//! A small platform script keeps only the allowed apps in front, closes AI
//! apps, stops AI command-line tools and AI extension processes/windows, spots
//! AI websites by window title, and optionally blocks internet access except
//! for the Sanser server. While a guard runs Sanser refuses to quit. The
//! supervisor (or the room's time limit) ends it.
// Tauri commands take owned state handles.
#![allow(clippy::needless_pass_by_value)]
// Linux (CI only) has no guard script; the shared lists stay for the tests.
#![cfg_attr(
    not(any(target_os = "macos", windows)),
    allow(dead_code, unused_imports)
)]

use std::{
    io::{BufRead, BufReader},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};

use serde::{Deserialize, Serialize};
use url::Url;

use crate::error::DesktopError;

const INTERVAL_MS: u32 = 350;
const MAX_QUEUED: usize = 50;
/// Longest exam (8 h) plus 1 h margin for the elevated firewall watchdog.
#[cfg(any(target_os = "macos", windows))]
const FIREWALL_MAX_SECONDS: u64 = 9 * 3600;

/// Words that mark an AI app by bundle identifier, file name or app name.
const AI_APPS: [&str; 20] = [
    "chatgpt",
    "openai",
    "claude",
    "anthropic",
    "gemini",
    "copilot",
    "perplexity",
    "deepseek",
    "grok",
    "lm studio",
    "lmstudio",
    "ollama",
    "quillbot",
    "msty",
    "cursor",
    "windsurf",
    "trae",
    "kiro",
    "poe",
    "monica",
];

/// Window titles of AI websites. A bare "Claude" or "Gemini" counts only as a
/// whole title segment, so "Claude Monet - Wikipedia" is not a violation.
const AI_TITLES: [&str; 10] = [
    "chatgpt",
    "(^|[-–—|:] *)claude( *[-–—|:]|$)",
    "google gemini|(^|[-–—|:] *)gemini( *[-–—|:]|$)",
    "copilot",
    "perplexity",
    "deepseek",
    "(^|[-–—|:] *)grok( *[-–—|:]|$)",
    "quillbot",
    "character\\.ai",
    "meta ai|mistral ai|le chat mistral",
];

/// Standalone AI command-line binaries (matched without `.exe`).
const AI_CLI_BINS: [&str; 17] = [
    "claude",
    "codex",
    "gemini",
    "aider",
    "ollama",
    "ollama_llama_server",
    "llama-cli",
    "llama-server",
    "opencode",
    "cursor-agent",
    "sgpt",
    "tgpt",
    "aichat",
    "goose",
    "lms",
    "vllm",
    "open-interpreter",
];

/// Command-line patterns for AI tools launched through node, python or a shell.
const AI_CLI_ARGS: [&str; 5] = [
    r"@anthropic-ai[/\\]claude-code|[/\\]claude(-code)?(\.(js|mjs|cjs|cmd|ps1|exe))?(\s|\x22|'|$)",
    r"@openai[/\\]codex|[/\\]codex(\.(js|mjs|cjs|cmd|ps1|exe))?(\s|\x22|'|$)",
    r"@google[/\\]gemini-cli|[/\\]gemini(-cli)?(\.(js|mjs|cjs|cmd|ps1|exe))?(\s|\x22|'|$)",
    r"(^|[\s\x22'/\\])(aider|aider-chat|open-interpreter|gpt-engineer|shell-gpt|sgpt|tgpt|aichat|opencode|cursor-agent|claude-code|gemini-cli|ollama|llama-cli|llama-server)(\.(exe|cmd|ps1|py|js|mjs))?(\s|\x22|'|$)",
    r"\bgh(\.exe)?\s+copilot\b",
];

/// Terminal executables (Windows `.exe`) and macOS terminal bundle identifiers.
const TERMINAL_APPS: [&str; 24] = [
    "cmd.exe",
    "powershell.exe",
    "pwsh.exe",
    "windowsterminal.exe",
    "wt.exe",
    "conhost.exe",
    "mintty.exe",
    "alacritty.exe",
    "wezterm-gui.exe",
    "kitty.exe",
    "tabby.exe",
    "hyper.exe",
    "warp.exe",
    "conemu64.exe",
    "conemu.exe",
    "cmder.exe",
    "wsl.exe",
    "bash.exe",
    "com.apple.terminal",
    "com.googlecode.iterm2",
    "dev.warp.warp-stable",
    "io.alacritty",
    "com.github.wez.wezterm",
    "net.kovidgoyal.kitty",
];

/// Window titles that reveal an AI CLI running inside an open terminal window.
const AI_TERMINAL_TITLES: [&str; 2] = [
    r"(^|[\s\-–—|:~/\\])(claude(\s+code)?|codex|gemini(\s+cli)?|aider|ollama|opencode|cursor-agent|aichat|sgpt|tgpt|open-interpreter|llama-cli|llama-server)([\s\-–—|:]|$)",
    r"\bgh\s+copilot\b|\bcopilot\s+cli\b",
];

/// Dedicated AI extension child processes and language servers inside IDEs.
const AI_EXT_PROCS: [&str; 5] = [
    r"copilot-language-server|copilot-agent|github\.copilot",
    r"anthropic\.claude-code|saoudrizwan\.claude-dev|rooveterinaryinc\.roo-cline|kilocode\.kilo-code",
    r"openai\.chatgpt|google\.geminicodeassist",
    r"codeium|windsurf.*language_server|tabnine|cody-agent|sourcegraph\.cody",
    r"continue\.continue|augment\.vscode-augment|supermaven|sm-agent|amazonwebservices\.amazon-q|blackboxapp\.blackbox",
];

/// Window titles of browser/IDE AI extension popups, detached panels and sidebars.
const AI_EXT_TITLES: [&str; 3] = [
    r"(chrome|edge|moz)-extension://",
    r"(^|[-–—|:] *)(extension|tiện ích)\s*:\s*.*(ai|gpt|claude|gemini|copilot|codex|monica|sider|merlin|harpa|maxai|perplexity|deepseek|grok|codeium|tabnine|cody|cline|continue|quillbot|blackbox)",
    r"(^|[-–—|:] *)(monica(\s+ai)?|sider(\s+ai)?|harpa(\s+ai)?|merlin(\s+ai)?|maxai(\.me)?|blackbox\s*ai|codeium|tabnine|sourcegraph\s*cody|github\s*copilot(\s*chat)?|copilot\s*chat|cline|roo\s*code|kilo\s*code|claude\s*(dev|code)|codex|gemini\s*code\s*assist|augment\s*code|amazon\s*q)( *[-–—|:]|$)",
];

/// In front without being a violation: lock screen, password prompts, menus.
#[cfg(target_os = "macos")]
const SYSTEM_APPS: [&str; 9] = [
    "com.apple.loginwindow",
    "com.apple.ScreenSaver.Engine",
    "com.apple.SecurityAgent",
    "com.apple.systemuiserver",
    "com.apple.dock",
    "com.apple.notificationcenterui",
    "com.apple.controlcenter",
    "com.apple.coreservices.uiagent",
    "com.apple.UserNotificationCenter",
];
#[cfg(not(target_os = "macos"))]
const SYSTEM_APPS: [&str; 4] = [
    "lockapp.exe",
    "logonui.exe",
    "consent.exe",
    "credentialuibroker.exe",
];
/// Windows shell parts: switched away from silently (taskbar, Start, search).
const QUIET_APPS: [&str; 5] = [
    "explorer.exe",
    "searchhost.exe",
    "searchapp.exe",
    "startmenuexperiencehost.exe",
    "shellexperiencehost.exe",
];

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct GuardSettings {
    /// macOS bundle identifiers or Windows file names. Empty while paused.
    pub allowed_apps: Vec<String>,
    pub block_ai: bool,
    /// Cut internet access except for the Sanser server.
    #[serde(default)]
    pub block_network: bool,
    /// Sanser API URL so the internet block keeps the supervisor reachable.
    #[serde(default)]
    pub server_url: Option<String>,
    /// The supervisor paused this student: Sanser covers the whole screen.
    #[serde(default)]
    pub paused: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Violation {
    pub kind: String,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GuardReport {
    pub running: bool,
    pub foreground_app: Option<String>,
    pub network: Option<String>,
    pub violations: Vec<Violation>,
}

#[derive(Default)]
struct Seen {
    foreground: Option<String>,
    network: Option<String>,
    violations: Vec<Violation>,
    exited: bool,
}

struct Running {
    child: Child,
    settings: GuardSettings,
    seen: Arc<Mutex<Seen>>,
}

#[derive(Default)]
pub struct ExamGuard {
    running: Mutex<Option<Running>>,
    locked: AtomicBool,
    firewall_prompted: AtomicBool,
}

impl ExamGuard {
    /// True while a student exam is in progress; quitting is refused.
    pub fn locked(&self) -> bool {
        self.locked.load(Ordering::SeqCst)
    }

    fn stop_child(&self) {
        if let Ok(mut running) = self.running.lock()
            && let Some(mut current) = running.take()
        {
            let _ = current.child.kill();
            let _ = current.child.wait();
        }
    }
}

impl Drop for ExamGuard {
    fn drop(&mut self) {
        self.stop_child();
        stop_network_block();
    }
}

/// Persistent folder where proxy backups and firewall heartbeat markers live.
fn state_dir() -> PathBuf {
    #[cfg(windows)]
    if let Some(local) = std::env::var_os("LOCALAPPDATA") {
        return PathBuf::from(local).join("Sanser").join("exam-guard");
    }
    std::env::temp_dir().join("sanser-exam-guard")
}

/// Safe hostname(s) extracted from the Sanser server URL for proxy/firewall bypass.
fn allowed_hosts(server_url: Option<&str>) -> Vec<String> {
    let Some(raw) = server_url.map(str::trim).filter(|s| !s.is_empty()) else {
        return Vec::new();
    };
    let Ok(parsed) = Url::parse(raw) else {
        return Vec::new();
    };
    let Some(host) = parsed.host_str() else {
        return Vec::new();
    };
    let clean = host.trim_matches(|c| matches!(c, '[' | ']'));
    if clean.is_empty()
        || clean.len() > 253
        || !clean
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | ':'))
    {
        return Vec::new();
    }
    vec![clean.to_owned()]
}

/// The JSON settings both platform scripts read.
fn script_config(settings: &GuardSettings) -> serde_json::Value {
    serde_json::json!({
        "allowed": settings.allowed_apps,
        "blockAi": settings.block_ai,
        "blockNetwork": settings.block_network,
        "allowedHosts": allowed_hosts(settings.server_url.as_deref()),
        "stateDir": state_dir().to_string_lossy(),
        "system": SYSTEM_APPS,
        "quiet": QUIET_APPS,
        "aiApps": AI_APPS,
        "aiTitles": AI_TITLES,
        "aiCliBins": AI_CLI_BINS,
        "aiCliArgs": AI_CLI_ARGS,
        "terminalApps": TERMINAL_APPS,
        "aiTerminalTitles": AI_TERMINAL_TITLES,
        "aiExtProcs": AI_EXT_PROCS,
        "aiExtTitles": AI_EXT_TITLES,
        "selfId": "com.sanser.desktop",
        "selfPid": std::process::id(),
        "intervalMs": INTERVAL_MS,
    })
}

/// One line of script output. Unknown or malformed lines are ignored.
fn record(seen: &Mutex<Seen>, line: &str) {
    #[derive(Deserialize)]
    struct Line {
        t: String,
        #[serde(default)]
        d: String,
    }
    let Ok(line) = serde_json::from_str::<Line>(line) else {
        return;
    };
    let detail: String = line
        .d
        .chars()
        .filter(|c| !c.is_control())
        .take(200)
        .collect();
    let Ok(mut seen) = seen.lock() else {
        return;
    };
    match line.t.as_str() {
        "front" => seen.foreground = Some(detail),
        "network" => {
            if matches!(detail.as_str(), "firewall" | "proxy" | "off") {
                seen.network = Some(detail);
            }
        }
        "left-app" | "ai-app" | "ai-site" | "ai-cli" | "ai-extension" | "network-changed"
        | "network-failed" => {
            // The same item bounced back many times is one entry per report.
            let duplicate = seen
                .violations
                .iter()
                .any(|item| item.kind == line.t && item.detail == detail);
            if !duplicate && seen.violations.len() < MAX_QUEUED {
                seen.violations.push(Violation {
                    kind: line.t,
                    detail,
                });
            }
        }
        _ => {}
    }
}

#[cfg(target_os = "macos")]
fn spawn_script(settings: &GuardSettings) -> std::io::Result<Child> {
    Command::new("/usr/bin/osascript")
        .args([
            "-l",
            "JavaScript",
            "-e",
            include_str!("exam_guard/guard_macos.js"),
        ])
        .arg(script_config(settings).to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
}

#[cfg(windows)]
fn encoded_powershell(script: &str) -> String {
    use base64::Engine;
    let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

#[cfg(windows)]
pub(crate) fn powershell(script: &str) -> Command {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let mut command = Command::new("powershell.exe");
    command
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-EncodedCommand",
        ])
        .arg(encoded_powershell(script))
        .creation_flags(CREATE_NO_WINDOW);
    command
}

#[cfg(windows)]
fn spawn_script(settings: &GuardSettings) -> std::io::Result<Child> {
    let combined = format!(
        "{}\n{}",
        include_str!("exam_guard/network_windows.ps1"),
        include_str!("exam_guard/guard_windows.ps1")
    );
    powershell(&combined)
        .env("SANSER_EXAM_GUARD", script_config(settings).to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
}

/// Starts the elevated Windows Firewall watchdog once per exam when internet
/// blocking is enabled. If UAC is declined, the per-user proxy still blocks
/// browsers and apps without administrator rights.
#[cfg(windows)]
fn ensure_firewall_block(hosts: &[String]) {
    use base64::Engine;
    if hosts.is_empty() {
        return;
    }
    let dir = state_dir();
    let _ = std::fs::create_dir_all(&dir);
    let _ = std::fs::remove_file(dir.join("firewall-stop"));
    if let Ok(meta) = std::fs::metadata(dir.join("firewall-alive"))
        && let Ok(modified) = meta.modified()
        && modified.elapsed().is_ok_and(|age| age.as_secs() < 8)
    {
        return;
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let payload = serde_json::json!({
        "hosts": hosts,
        "sanserPid": std::process::id(),
        "dir": dir.to_string_lossy(),
        "deadline": now + FIREWALL_MAX_SECONDS,
    });
    let payload_b64 = base64::engine::general_purpose::STANDARD.encode(payload.to_string());
    let inner = format!(
        "$SanserFirewall = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('{payload_b64}')) | ConvertFrom-Json\n{}",
        include_str!("exam_guard/firewall_windows.ps1")
    );
    let inner_encoded = encoded_powershell(&inner);
    let launcher = format!(
        "$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator); \
         if ($admin) {{ Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList '-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand','{inner_encoded}' }} \
         else {{ try {{ Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList '-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand','{inner_encoded}' -ErrorAction Stop }} catch {{ }} }}"
    );
    std::thread::spawn(move || {
        let _ = powershell(&launcher)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    });
}

#[cfg(target_os = "macos")]
fn ensure_firewall_block(hosts: &[String]) {
    use base64::Engine;
    if hosts.is_empty() {
        return;
    }
    let dir = state_dir();
    let _ = std::fs::create_dir_all(&dir);
    let _ = std::fs::remove_file(dir.join("firewall-stop"));
    if let Ok(meta) = std::fs::metadata(dir.join("firewall-alive"))
        && let Ok(modified) = meta.modified()
        && modified.elapsed().is_ok_and(|age| age.as_secs() < 8)
    {
        return;
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let deadline = now + FIREWALL_MAX_SECONDS;
    let pid = std::process::id();
    let script_b64 = base64::engine::general_purpose::STANDARD
        .encode(include_str!("exam_guard/firewall_macos.sh"));
    let dir_str = dir.to_string_lossy().replace('\'', "'\\''");
    let host_args = hosts
        .iter()
        .map(|h| format!("'{}'", h.replace('\'', "")))
        .collect::<Vec<_>>()
        .join(" ");
    let shell_cmd = format!(
        "/usr/bin/base64 -D <<'SANSER_EOF' | /bin/sh -s -- '{dir_str}' {pid} {deadline} {host_args} >/dev/null 2>&1 &\n{script_b64}\nSANSER_EOF"
    );
    let escaped = shell_cmd.replace('\\', "\\\\").replace('"', "\\\"");
    let apple_script = format!("do shell script \"{escaped}\" with administrator privileges");
    std::thread::spawn(move || {
        let _ = Command::new("/usr/bin/osascript")
            .args(["-e", &apple_script])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    });
}

#[cfg(not(any(target_os = "macos", windows)))]
fn ensure_firewall_block(_hosts: &[String]) {}

/// Restores the user's proxy and signals the firewall watchdog to remove its rule.
#[cfg(windows)]
pub(crate) fn stop_network_block() {
    use base64::Engine;
    let dir = state_dir();
    let has_firewall = dir.join("firewall-alive").exists() || dir.join("firewall-on").exists();
    if has_firewall {
        let _ = std::fs::create_dir_all(&dir);
        let _ = std::fs::write(dir.join("firewall-stop"), b"stop");
    }
    if dir.join("proxy-backup.json").exists() {
        let dir_b64 =
            base64::engine::general_purpose::STANDARD.encode(dir.to_string_lossy().as_bytes());
        let restore = format!(
            "$SanserDir = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('{dir_b64}'))\n{}\n[void](Restore-SanserProxy)",
            include_str!("exam_guard/network_windows.ps1")
        );
        let _ = powershell(&restore)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
    }
}

#[cfg(target_os = "macos")]
pub(crate) fn stop_network_block() {
    let dir = state_dir();
    if dir.join("firewall-alive").exists() || dir.join("firewall-on").exists() {
        let _ = std::fs::create_dir_all(&dir);
        let _ = std::fs::write(dir.join("firewall-stop"), b"stop");
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
pub(crate) fn stop_network_block() {}

/// Startup safety net: if Sanser lost power during an exam, restore any saved
/// proxy backup before the user signs in (an active exam will re-apply it).
pub(crate) fn cleanup_stale_network() {
    std::thread::spawn(stop_network_block);
}

#[cfg(not(any(target_os = "macos", windows)))]
fn spawn_script(_settings: &GuardSettings) -> std::io::Result<Child> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "exam mode needs macOS or Windows",
    ))
}

/// Starts the guard, or restarts it when the settings changed.
#[tauri::command]
pub fn exam_guard_apply(
    app: tauri::AppHandle,
    state: tauri::State<'_, ExamGuard>,
    settings: GuardSettings,
) -> Result<(), DesktopError> {
    if settings.allowed_apps.len() > 32
        || settings
            .allowed_apps
            .iter()
            .any(|id| !crate::engine::valid_blocked_app_id(id))
    {
        return Err(DesktopError::InvalidRequest(
            "allowed apps are invalid".into(),
        ));
    }
    state.locked.store(true, Ordering::SeqCst);
    let hosts = allowed_hosts(settings.server_url.as_deref());
    if settings.block_network && !hosts.is_empty() {
        if !state.firewall_prompted.swap(true, Ordering::SeqCst) {
            ensure_firewall_block(&hosts);
        }
    } else {
        state.firewall_prompted.store(false, Ordering::SeqCst);
        stop_network_block();
    }
    {
        let mut running = state
            .running
            .lock()
            .map_err(|_| DesktopError::Unavailable("exam guard is unavailable".into()))?;
        if let Some(current) = running.as_mut() {
            let alive = matches!(current.child.try_wait(), Ok(None));
            if alive && current.settings == settings {
                return Ok(());
            }
        }
    }
    state.stop_child();
    cover_screen(&app, settings.paused);
    let mut child = spawn_script(&settings)
        .map_err(|_| DesktopError::Unavailable("the exam guard could not start".into()))?;
    let seen = Arc::new(Mutex::new(Seen::default()));
    if let Some(stdout) = child.stdout.take() {
        let seen = seen.clone();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                record(&seen, &line);
            }
            if let Ok(mut seen) = seen.lock() {
                seen.exited = true;
            }
        });
    }
    let mut running = state
        .running
        .lock()
        .map_err(|_| DesktopError::Unavailable("exam guard is unavailable".into()))?;
    *running = Some(Running {
        child,
        settings,
        seen,
    });
    Ok(())
}

/// What the guard saw since the last call. `running: false` means the script
/// stopped; the exam page reports that and applies the settings again.
#[tauri::command]
pub fn exam_guard_report(state: tauri::State<'_, ExamGuard>) -> GuardReport {
    let Ok(mut running) = state.running.lock() else {
        return GuardReport {
            running: false,
            foreground_app: None,
            network: None,
            violations: Vec::new(),
        };
    };
    let Some(current) = running.as_mut() else {
        return GuardReport {
            running: false,
            foreground_app: None,
            network: None,
            violations: Vec::new(),
        };
    };
    let alive = matches!(current.child.try_wait(), Ok(None));
    let Ok(mut seen) = current.seen.lock() else {
        return GuardReport {
            running: alive,
            foreground_app: None,
            network: None,
            violations: Vec::new(),
        };
    };
    let mut violations = std::mem::take(&mut seen.violations);
    if !alive || seen.exited {
        violations.push(Violation {
            kind: "guard-failed".into(),
            detail: "the exam guard stopped".into(),
        });
    }
    GuardReport {
        running: alive && !seen.exited,
        foreground_app: seen.foreground.clone(),
        network: seen.network.clone(),
        violations,
    }
}

/// Ends exam mode on this computer: the guard stops, internet is restored and Sanser may quit.
#[tauri::command]
pub fn exam_guard_stop(app: tauri::AppHandle, state: tauri::State<'_, ExamGuard>) {
    state.stop_child();
    state.firewall_prompted.store(false, Ordering::SeqCst);
    stop_network_block();
    stop_shooter();
    state.locked.store(false, Ordering::SeqCst);
    cover_screen(&app, false);
}

/// Paused: the Sanser window fills the screen above everything else.
fn cover_screen(app: &tauri::AppHandle, cover: bool) {
    use tauri::Manager;
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        if let Some(window) = handle.get_webview_window("main") {
            let _ = window.set_always_on_top(cover);
            let _ = window.set_fullscreen(cover);
            if cover {
                let _ = window.show();
                let _ = window.unminimize();
                let _ = window.set_focus();
            }
        }
    });
}

/// One JPEG of the main screen as base64, sized for the supervisor grid.
#[tauri::command]
pub async fn exam_capture_screen(large: bool) -> Result<String, DesktopError> {
    // The grid wants a small picture every second; the watched student a sharp one.
    let (width, quality) = if large { (1280, 45) } else { (640, 35) };
    tauri::async_runtime::spawn_blocking(move || capture(width, quality))
        .await
        .map_err(|_| DesktopError::Unavailable("screenshot failed".into()))?
}

#[cfg(target_os = "macos")]
fn capture(width: u32, quality: u32) -> Result<String, DesktopError> {
    use base64::Engine;
    let failed = || DesktopError::Unavailable("screenshot failed".into());
    let directory = std::env::temp_dir().join(format!("sanser-exam-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&directory).map_err(|_| failed())?;
    let raw = directory.join("screen.jpg");
    let small = directory.join("small.jpg");
    let result = (|| {
        // -x: no sound. -m: the main display only.
        let status = Command::new("/usr/sbin/screencapture")
            .args(["-x", "-m", "-t", "jpg"])
            .arg(&raw)
            .status()
            .map_err(|_| failed())?;
        if !status.success() {
            return Err(failed());
        }
        for (size, quality) in [(width, quality), (width.min(720), 30)] {
            let status = Command::new("/usr/bin/sips")
                .args([
                    "-Z",
                    &size.to_string(),
                    "-s",
                    "format",
                    "jpeg",
                    "-s",
                    "formatOptions",
                    &quality.to_string(),
                ])
                .arg(&raw)
                .arg("--out")
                .arg(&small)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map_err(|_| failed())?;
            if !status.success() {
                return Err(failed());
            }
            let bytes = std::fs::read(&small).map_err(|_| failed())?;
            if bytes.len() <= 170_000 {
                return Ok(base64::engine::general_purpose::STANDARD.encode(bytes));
            }
        }
        Err(failed())
    })();
    let _ = std::fs::remove_dir_all(&directory);
    result
}

/// One PowerShell kept running for screenshots: starting a new one every
/// second would cost far more than the picture itself.
#[cfg(windows)]
struct Shooter {
    child: Child,
    stdin: std::process::ChildStdin,
    stdout: BufReader<std::process::ChildStdout>,
}

#[cfg(windows)]
static SHOOTER: Mutex<Option<Shooter>> = Mutex::new(None);

#[cfg(windows)]
fn start_shooter() -> std::io::Result<Shooter> {
    let mut child = powershell(include_str!("exam_guard/screenshot_windows.ps1"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let stdin = child.stdin.take().ok_or(std::io::ErrorKind::BrokenPipe)?;
    let stdout = child.stdout.take().ok_or(std::io::ErrorKind::BrokenPipe)?;
    Ok(Shooter {
        child,
        stdin,
        stdout: BufReader::new(stdout),
    })
}

#[cfg(windows)]
fn shoot(shooter: &mut Shooter, width: u32, quality: u32) -> std::io::Result<String> {
    use std::io::Write;
    writeln!(shooter.stdin, "{width} {quality}")?;
    shooter.stdin.flush()?;
    let mut line = String::new();
    if shooter.stdout.read_line(&mut line)? == 0 {
        return Err(std::io::ErrorKind::UnexpectedEof.into());
    }
    Ok(line.trim().to_owned())
}

/// Ends the screenshot process with the exam.
#[cfg(windows)]
pub(crate) fn stop_shooter() {
    if let Ok(mut shooter) = SHOOTER.lock()
        && let Some(mut running) = shooter.take()
    {
        let _ = running.child.kill();
        let _ = running.child.wait();
    }
}

/// Only Windows keeps a screenshot process.
#[cfg(not(windows))]
pub(crate) const fn stop_shooter() {}

#[cfg(windows)]
fn capture(width: u32, quality: u32) -> Result<String, DesktopError> {
    let failed = || DesktopError::Unavailable("screenshot failed".into());
    // A capture still running (a stuck PowerShell) must not pile up callers.
    let Ok(mut slot) = SHOOTER.try_lock() else {
        return Err(failed());
    };
    for (size, quality) in [(width, quality), (width.min(720), 30)] {
        let mut answer = None;
        for _ in 0..2 {
            if slot.is_none() {
                *slot = Some(start_shooter().map_err(|_| failed())?);
            }
            let Some(shooter) = slot.as_mut() else { break };
            match shoot(shooter, size, quality) {
                Ok(encoded) => {
                    answer = Some(encoded);
                    break;
                }
                Err(_) => {
                    if let Some(mut dead) = slot.take() {
                        let _ = dead.child.kill();
                        let _ = dead.child.wait();
                    }
                }
            }
        }
        let encoded = answer.ok_or_else(failed)?;
        if encoded.is_empty() {
            return Err(failed());
        }
        if encoded.len() <= 225_000 {
            return Ok(encoded);
        }
    }
    Err(failed())
}

#[cfg(not(any(target_os = "macos", windows)))]
fn capture(_width: u32, _quality: u32) -> Result<String, DesktopError> {
    Err(DesktopError::Unavailable(
        "exam mode needs macOS or Windows".into(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn script_lines_become_a_deduplicated_report() {
        let seen = Mutex::new(Seen::default());
        record(&seen, r#"{"t":"ready"}"#);
        record(&seen, r#"{"t":"front","d":"Microsoft Word"}"#);
        record(&seen, r#"{"t":"network","d":"firewall"}"#);
        record(&seen, r#"{"t":"network","d":"bogus"}"#);
        record(&seen, r#"{"t":"left-app","d":"Safari"}"#);
        record(&seen, r#"{"t":"left-app","d":"Safari"}"#);
        record(&seen, r#"{"t":"ai-app","d":"ChatGPT\u0007"}"#);
        record(
            &seen,
            r#"{"t":"ai-cli","d":"node: @anthropic-ai/claude-code"}"#,
        );
        record(
            &seen,
            r#"{"t":"ai-extension","d":"Code: GitHub Copilot Chat"}"#,
        );
        record(&seen, r#"{"t":"network-changed","d":"Windows proxy"}"#);
        record(&seen, "not json");
        record(&seen, r#"{"t":"made-up","d":"x"}"#);
        let Ok(seen) = seen.lock() else { return };
        assert_eq!(seen.foreground.as_deref(), Some("Microsoft Word"));
        assert_eq!(seen.network.as_deref(), Some("firewall"));
        assert_eq!(
            seen.violations,
            [
                Violation {
                    kind: "left-app".into(),
                    detail: "Safari".into()
                },
                Violation {
                    kind: "ai-app".into(),
                    detail: "ChatGPT".into()
                },
                Violation {
                    kind: "ai-cli".into(),
                    detail: "node: @anthropic-ai/claude-code".into()
                },
                Violation {
                    kind: "ai-extension".into(),
                    detail: "Code: GitHub Copilot Chat".into()
                },
                Violation {
                    kind: "network-changed".into(),
                    detail: "Windows proxy".into()
                },
            ]
        );
    }

    #[test]
    fn ai_titles_catch_ai_sites_but_not_ordinary_pages() -> Result<(), regex::Error> {
        let patterns = AI_TITLES
            .iter()
            .map(|source| {
                regex::RegexBuilder::new(source)
                    .case_insensitive(true)
                    .build()
            })
            .collect::<Result<Vec<_>, _>>()?;
        let matches = |title: &str| patterns.iter().any(|pattern| pattern.is_match(title));
        assert!(matches("ChatGPT"));
        assert!(matches("Claude"));
        assert!(matches("New chat - Claude - Google Chrome"));
        assert!(matches("\u{200e}Google Gemini"));
        assert!(matches("Gemini - Microsoft Edge"));
        assert!(!matches("Claude Monet - Wikipedia"));
        assert!(!matches("Gemini constellation facts"));
        assert!(!matches("Bài kiểm tra Toán 10A - Google Forms"));
        Ok(())
    }

    #[test]
    fn ai_cli_and_extension_patterns_catch_tools_without_false_positives()
    -> Result<(), regex::Error> {
        let compile = |list: &[&str]| {
            list.iter()
                .map(|source| {
                    regex::RegexBuilder::new(source)
                        .case_insensitive(true)
                        .build()
                })
                .collect::<Result<Vec<_>, _>>()
        };
        let cli_args = compile(&AI_CLI_ARGS)?;
        let term_titles = compile(&AI_TERMINAL_TITLES)?;
        let ext_procs = compile(&AI_EXT_PROCS)?;
        let ext_titles = compile(&AI_EXT_TITLES)?;
        let any = |list: &[regex::Regex], text: &str| list.iter().any(|r| r.is_match(text));

        assert!(any(
            &cli_args,
            r#"node "C:\Users\An\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js""#
        ));
        assert!(any(
            &cli_args,
            "node /usr/local/lib/node_modules/@openai/codex/bin/codex.js"
        ));
        assert!(any(
            &cli_args,
            "node C:\\npm\\@google\\gemini-cli\\bundle\\gemini.js"
        ));
        assert!(any(&cli_args, "python -m aider main.py"));
        assert!(any(&cli_args, "gh.exe copilot suggest"));
        assert!(!any(&cli_args, "node vite.js --host"));
        assert!(!any(&cli_args, "python test_math.py"));

        assert!(any(
            &term_titles,
            "Administrator: Windows PowerShell - claude"
        ));
        assert!(any(&term_titles, "pwsh - gemini cli"));
        assert!(any(&term_titles, "MINGW64:/d/exam - aider"));
        assert!(!any(&term_titles, "Windows PowerShell"));
        assert!(!any(&term_titles, "Command Prompt - python main.py"));

        assert!(any(
            &ext_procs,
            r"C:\Users\An\.vscode\extensions\github.copilot-chat-0.25\dist\copilot-language-server.exe"
        ));
        assert!(any(
            &ext_procs,
            r"node C:\Users\An\.vscode\extensions\saoudrizwan.claude-dev-3.2\dist\extension.js"
        ));
        assert!(any(
            &ext_procs,
            r"C:\Users\An\.codeium\bin\language_server_windows_x64.exe"
        ));
        assert!(!any(
            &ext_procs,
            r"C:\Users\An\.vscode\extensions\ms-python.python\pythonFiles\lib\jedilsp\run.py"
        ));

        assert!(any(&ext_titles, "chrome-extension://abcdef/popup.html"));
        assert!(any(&ext_titles, "Extension: Monica - Your AI Copilot"));
        assert!(any(&ext_titles, "GitHub Copilot Chat - Visual Studio Code"));
        assert!(any(&ext_titles, "Cline - Visual Studio Code"));
        assert!(!any(&ext_titles, "main.py - project - Visual Studio Code"));
        assert!(!any(
            &ext_titles,
            "Bài kiểm tra - Google Docs - Google Chrome"
        ));
        Ok(())
    }

    #[test]
    fn allowed_hosts_extracts_clean_server_hostname() {
        assert_eq!(
            allowed_hosts(Some("https://api.sanser.app/api/v2")),
            vec!["api.sanser.app"]
        );
        assert_eq!(
            allowed_hosts(Some("http://127.0.0.1:5174")),
            vec!["127.0.0.1"]
        );
        assert_eq!(allowed_hosts(Some("http://[::1]:5174")), vec!["::1"]);
        assert_eq!(allowed_hosts(None), Vec::<String>::new());
        assert_eq!(allowed_hosts(Some("not a url")), Vec::<String>::new());
    }

    #[test]
    fn settings_reach_the_script_with_this_process_and_the_lists() {
        let config = script_config(&GuardSettings {
            paused: false,
            allowed_apps: vec!["WINWORD.EXE".into()],
            block_ai: true,
            block_network: true,
            server_url: Some("https://api.sanser.app".into()),
        });
        assert_eq!(config["allowed"][0], "WINWORD.EXE");
        assert_eq!(config["blockNetwork"], true);
        assert_eq!(config["allowedHosts"][0], "api.sanser.app");
        assert_eq!(config["selfPid"], std::process::id());
        assert_eq!(
            config["aiTitles"].as_array().map(Vec::len),
            Some(AI_TITLES.len())
        );
    }
}

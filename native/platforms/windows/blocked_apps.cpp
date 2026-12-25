#include "blocked_apps.h"
#include "control_cutoff_policy.h"
#include <dwmapi.h>
#include <algorithm>
#include <chrono>
#include <iterator>
#include <mutex>
#include <string>
#include <tuple>
#include <unordered_map>

namespace sanser::blocked {
namespace {
using Clock = std::chrono::steady_clock;

struct ProcessEntry { bool blocked = false; Clock::time_point checked{}; };

struct State {
  std::mutex mutex;
  List list;
  Region region;
  long outLeft = 0, outTop = 0, outWidth = 0, outHeight = 0;
  bool hasOutput = false;
  unsigned pressedButtons = 0;
  InputGate gate;
  std::unordered_map<DWORD, ProcessEntry> processes;
  std::vector<Rect> mask;
  Clock::time_point maskAt{};
};

std::tuple<long, long, long, long> outputBoundsOf(const State& s) {
  if (s.hasOutput && s.outWidth > 0 && s.outHeight > 0) return {s.outLeft, s.outTop, s.outWidth, s.outHeight};
  return {0L, 0L, static_cast<long>(std::max(1, GetSystemMetrics(SM_CXSCREEN))),
          static_cast<long>(std::max(1, GetSystemMetrics(SM_CYSCREEN)))};
}

bool winKeyOf(const KEYBDINPUT& key) {
  if (key.dwFlags & KEYEVENTF_UNICODE) return false;
  if (key.dwFlags & KEYEVENTF_SCANCODE) {
    return ((key.dwFlags & KEYEVENTF_EXTENDEDKEY) != 0) && (key.wScan == 0x5B || key.wScan == 0x5C);
  }
  return key.wVk == VK_LWIN || key.wVk == VK_RWIN;
}

bool foregroundOutsideRegion(const Rect& allowed) {
  HWND fg = GetForegroundWindow();
  if (!fg) return false;
  HWND root = GetAncestor(fg, GA_ROOT);
  const RECT r = frameOf(root ? root : fg);
  if (r.right <= r.left || r.bottom <= r.top) return false;
  return !Region::overlaps(allowed, Rect{r.left, r.top, r.right, r.bottom});
}

State& state() { static State value; return value; }

std::string utf8(const wchar_t* text, DWORD length) {
  if (length == 0) return {};
  const int size = WideCharToMultiByte(CP_UTF8, 0, text, static_cast<int>(length), nullptr, 0, nullptr, nullptr);
  if (size <= 0) return {};
  std::string out(static_cast<std::size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, text, static_cast<int>(length), out.data(), size, nullptr, nullptr);
  return out;
}

// Caller holds the mutex. Image names are cached for two seconds per PID, so
// a reused PID is re-read quickly.
bool processBlocked(State& s, DWORD pid) {
  if (pid == 0 || pid == GetCurrentProcessId()) return false;
  const auto now = Clock::now();
  auto& entry = s.processes[pid];
  if (entry.checked.time_since_epoch().count() != 0 && now - entry.checked < std::chrono::seconds(2)) return entry.blocked;
  entry.checked = now;
  entry.blocked = false;
  if (HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)) {
    wchar_t path[MAX_PATH * 2]{};
    DWORD length = static_cast<DWORD>(std::size(path));
    if (QueryFullProcessImageNameW(process, 0, path, &length)) entry.blocked = s.list.matchesPath(utf8(path, length));
    CloseHandle(process);
  }
  const bool blocked = entry.blocked;
  if (s.processes.size() > 4096) s.processes.clear();
  return blocked;
}

bool windowBlocked(State& s, HWND window) {
  if (!window) return false;
  HWND root = GetAncestor(window, GA_ROOT);
  DWORD pid = 0;
  GetWindowThreadProcessId(root ? root : window, &pid);
  return processBlocked(s, pid);
}

bool visibleInCapture(HWND window) {
  if (!IsWindowVisible(window) || IsIconic(window)) return false;
  BOOL cloaked = FALSE;
  if (SUCCEEDED(DwmGetWindowAttribute(window, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) && cloaked) return false;
  DWORD affinity = WDA_NONE;
  // Windows excluded from capture (the privacy overlay) neither show nor hide anything.
  if (GetWindowDisplayAffinity(window, &affinity) && affinity != WDA_NONE) return false;
  DWORD pid = 0;
  GetWindowThreadProcessId(window, &pid);
  if (pid == GetCurrentProcessId()) return false;
  if (GetWindowLongPtrW(window, GWL_EXSTYLE) & WS_EX_TRANSPARENT) return false;
  return true;
}

RECT frameOf(HWND window) {
  RECT rect{};
  if (FAILED(DwmGetWindowAttribute(window, DWMWA_EXTENDED_FRAME_BOUNDS, &rect, sizeof(rect)))) GetWindowRect(window, &rect);
  return rect;
}

struct Enumeration { State* state; HRGN covered; HRGN mask; };

BOOL CALLBACK collect(HWND window, LPARAM parameter) {
  auto& e = *reinterpret_cast<Enumeration*>(parameter);
  if (!visibleInCapture(window)) return TRUE;
  const RECT rect = frameOf(window);
  if (rect.right <= rect.left || rect.bottom <= rect.top) return TRUE;
  HRGN area = CreateRectRgn(rect.left, rect.top, rect.right, rect.bottom);
  if (!area) return TRUE;
  // EnumWindows walks top to bottom: only the part not covered by a window
  // above is visible, so only that part is painted black.
  if (windowBlocked(*e.state, window)) {
    HRGN visible = CreateRectRgn(0, 0, 0, 0);
    if (visible) {
      if (CombineRgn(visible, area, e.covered, RGN_DIFF) != ERROR) CombineRgn(e.mask, e.mask, visible, RGN_OR);
      DeleteObject(visible);
    }
  }
  CombineRgn(e.covered, e.covered, area, RGN_OR);
  DeleteObject(area);
  return TRUE;
}

std::vector<Rect> computeMask(State& s) {
  std::vector<Rect> rects;
  HRGN covered = CreateRectRgn(0, 0, 0, 0), mask = CreateRectRgn(0, 0, 0, 0);
  if (covered && mask) {
    Enumeration e{&s, covered, mask};
    EnumWindows(collect, reinterpret_cast<LPARAM>(&e));
    const DWORD size = GetRegionData(mask, 0, nullptr);
    if (size > sizeof(RGNDATAHEADER)) {
      std::vector<std::uint8_t> buffer(size);
      auto* data = reinterpret_cast<RGNDATA*>(buffer.data());
      if (GetRegionData(mask, size, data)) {
        const auto* list = reinterpret_cast<const RECT*>(data->Buffer);
        for (DWORD i = 0; i < data->rdh.nCount; ++i) rects.push_back({list[i].left, list[i].top, list[i].right, list[i].bottom});
      }
    }
  }
  if (covered) DeleteObject(covered);
  if (mask) DeleteObject(mask);
  return rects;
}

// A key-up, or a button-up without any press or wheel step.
bool isRelease(const INPUT& input) {
  if(input.type==INPUT_KEYBOARD) return (input.ki.dwFlags & KEYEVENTF_KEYUP)!=0;
  if(input.type!=INPUT_MOUSE) return false;
  constexpr DWORD releases=MOUSEEVENTF_LEFTUP|MOUSEEVENTF_RIGHTUP|MOUSEEVENTF_MIDDLEUP|MOUSEEVENTF_XUP;
  constexpr DWORD presses=MOUSEEVENTF_LEFTDOWN|MOUSEEVENTF_RIGHTDOWN|MOUSEEVENTF_MIDDLEDOWN|
                          MOUSEEVENTF_XDOWN|MOUSEEVENTF_WHEEL|MOUSEEVENTF_HWHEEL;
  return (input.mi.dwFlags & releases)!=0 && (input.mi.dwFlags & presses)==0;
}

bool isPress(const MOUSEINPUT& mouse) {
  constexpr DWORD presses = MOUSEEVENTF_LEFTDOWN | MOUSEEVENTF_RIGHTDOWN | MOUSEEVENTF_MIDDLEDOWN |
                            MOUSEEVENTF_XDOWN | MOUSEEVENTF_WHEEL | MOUSEEVENTF_HWHEEL;
  return (mouse.dwFlags & presses) != 0;
}

POINT pointOf(const MOUSEINPUT& mouse) {
  if (!(mouse.dwFlags & MOUSEEVENTF_ABSOLUTE)) { POINT cursor{}; GetCursorPos(&cursor); return cursor; }
  const bool virtualDesk = (mouse.dwFlags & MOUSEEVENTF_VIRTUALDESK) != 0;
  const long left = virtualDesk ? GetSystemMetrics(SM_XVIRTUALSCREEN) : 0;
  const long top = virtualDesk ? GetSystemMetrics(SM_YVIRTUALSCREEN) : 0;
  const long width = std::max(1, GetSystemMetrics(virtualDesk ? SM_CXVIRTUALSCREEN : SM_CXSCREEN) - 1);
  const long height = std::max(1, GetSystemMetrics(virtualDesk ? SM_CYVIRTUALSCREEN : SM_CYSCREEN) - 1);
  return {left + static_cast<long>(static_cast<long long>(mouse.dx) * width / 65535),
          top + static_cast<long>(static_cast<long long>(mouse.dy) * height / 65535)};
}

Key keyOf(const KEYBDINPUT& key) {
  Key out;
  out.down = (key.dwFlags & KEYEVENTF_KEYUP) == 0;
  if (key.dwFlags & KEYEVENTF_UNICODE) return out;
  if (key.dwFlags & KEYEVENTF_SCANCODE) {
    const bool extended = (key.dwFlags & KEYEVENTF_EXTENDEDKEY) != 0;
    switch (key.wScan) {
      case 0x2A: case 0x36: case 0x1D: out.modifier = true; break;           // Shift, Ctrl
      case 0x38: out.modifier = true; out.switcher = true; break;            // Alt
      case 0x5B: case 0x5C: out.modifier = extended; out.switcher = extended; break; // Windows
      case 0x0F: out.tab = true; break;
      default: break;
    }
    return out;
  }
  switch (key.wVk) {
    case VK_SHIFT: case VK_LSHIFT: case VK_RSHIFT: case VK_CONTROL: case VK_LCONTROL: case VK_RCONTROL:
      out.modifier = true; break;
    case VK_MENU: case VK_LMENU: case VK_RMENU: case VK_LWIN: case VK_RWIN:
      out.modifier = true; out.switcher = true; break;
    case VK_TAB: out.tab = true; break;
    default: break;
  }
  return out;
}
}

void configureWindows(const List& list, Region region) {
  auto& s = state();
  std::lock_guard lock(s.mutex);
  s.list = list;
  s.region = region;
  s.pressedButtons = 0;
  s.processes.clear();
  s.mask.clear();
  s.gate.reset();
}

void setWindowsOutputBounds(long left, long top, std::uint32_t width, std::uint32_t height) {
  auto& s = state();
  std::lock_guard lock(s.mutex);
  s.outLeft = left;
  s.outTop = top;
  s.outWidth = static_cast<long>(std::max(1U, width));
  s.outHeight = static_cast<long>(std::max(1U, height));
  s.hasOutput = true;
}

std::optional<Rect> windowsAllowedRegion() {
  auto& s = state();
  std::lock_guard lock(s.mutex);
  if (!s.region.active()) return std::nullopt;
  const auto [l, t, w, h] = outputBoundsOf(s);
  return s.region.toPixels(l, t, w, h);
}

bool windowsEnabled() {
  auto& s = state();
  std::lock_guard lock(s.mutex);
  return !s.list.empty() || s.region.active();
}

std::vector<Rect> windowsMask() {
  auto& s = state();
  std::lock_guard lock(s.mutex);
  if (s.list.empty() && !s.region.active()) return {};
  std::vector<Rect> out;
  if (s.region.active()) {
    const auto [l, t, w, h] = outputBoundsOf(s);
    out = s.region.outsideRects(l, t, w, h);
  }
  if (!s.list.empty()) {
    // At 60 fps this walks the window list at most every 15 ms.
    const auto now = Clock::now();
    if (now - s.maskAt >= std::chrono::milliseconds(15)) { s.mask = computeMask(s); s.maskAt = now; }
    out.insert(out.end(), s.mask.begin(), s.mask.end());
  }
  return out;
}

bool windowsInputAllowed(const INPUT* inputs, UINT count) {
  // Ctrl+Alt+K at the host: only releases pass for the rest of the session.
  if(cutoff::revoked() && inputs) {
    for(UINT i=0;i<count;++i) if(!cutoff::allows(isRelease(inputs[i]))) return false;
  }
  auto& s = state();
  std::lock_guard lock(s.mutex);
  if ((s.list.empty() && !s.region.active()) || !inputs || count == 0) return true;
  std::optional<Rect> allowedRegion;
  if (s.region.active()) {
    const auto [l, t, w, h] = outputBoundsOf(s);
    allowedRegion = s.region.toPixels(l, t, w, h);
  }
  bool allowed = true;
  for (UINT i = 0; i < count; ++i) {
    const auto& input = inputs[i];
    if (input.type == INPUT_KEYBOARD) {
      const auto key = keyOf(input.ki);
      if (allowedRegion && key.down && (winKeyOf(input.ki) || (key.tab && key.modifier))) {
        allowed = false;
        continue;
      }
      const bool blockedAppFront = !s.list.empty() && key.down && !key.modifier && windowBlocked(s, GetForegroundWindow());
      const bool outsideFront = allowedRegion && key.down && !key.modifier && foregroundOutsideRegion(*allowedRegion);
      // In region mode, Alt+Tab must not switch focus out of the shared region.
      if (allowedRegion && key.down && key.tab && (GetAsyncKeyState(VK_MENU) & 0x8000)) {
        allowed = false;
        continue;
      }
      if (!s.gate.allowKey(key, blockedAppFront || outsideFront)) allowed = false;
    } else if (input.type == INPUT_MOUSE) {
      constexpr DWORD downBtns = MOUSEEVENTF_LEFTDOWN | MOUSEEVENTF_RIGHTDOWN | MOUSEEVENTF_MIDDLEDOWN | MOUSEEVENTF_XDOWN;
      constexpr DWORD upBtns = MOUSEEVENTF_LEFTUP | MOUSEEVENTF_RIGHTUP | MOUSEEVENTF_MIDDLEUP | MOUSEEVENTF_XUP;
      if (allowedRegion) {
        const POINT pt = pointOf(input.mi);
        const bool inside = Region::contains(*allowedRegion, pt.x, pt.y);
        if (isPress(input.mi)) {
          if (!inside) { (void)s.gate.allowPointer(true, true); allowed = false; continue; }
          if (input.mi.dwFlags & downBtns) ++s.pressedButtons;
        } else if (input.mi.dwFlags & upBtns) {
          if (s.pressedButtons > 0) --s.pressedButtons;
        } else if (!inside && s.pressedButtons == 0) {
          // Pure hover outside the shared region must not pull the host pointer away.
          allowed = false;
          continue;
        }
      }
      if (!s.list.empty() && isPress(input.mi)) {
        if (!s.gate.allowPointer(true, windowBlocked(s, WindowFromPoint(pointOf(input.mi))))) allowed = false;
      }
    }
  }
  return allowed;
}

std::uint64_t windowsDropped() {
  auto& s = state();
  std::lock_guard lock(s.mutex);
  return s.gate.dropped();
}
}

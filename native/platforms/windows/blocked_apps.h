#pragma once
#include "blocked_apps_policy.h"
#include <windows.h>
#include <optional>
#include <vector>

namespace sanser::blocked {
// Windows host side of blocked apps and shared screen regions.
void configureWindows(const List& list, Region region = {});
void setWindowsOutputBounds(long left, long top, std::uint32_t width, std::uint32_t height);
std::optional<Rect> windowsAllowedRegion();
bool windowsEnabled();
std::vector<Rect> windowsMask();
bool windowsInputAllowed(const INPUT* inputs, UINT count);
std::uint64_t windowsDropped();
}

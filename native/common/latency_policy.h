#pragma once
#include <algorithm>
#include <cstdint>

namespace sanser {
// Deadlines are local monotonic durations, never cross-machine wall clocks.
struct LatencyPolicy {
  bool ultra = false;
  std::uint64_t baseDelay(std::uint64_t duration) const {
    return ultra ? 0 : std::clamp<std::uint64_t>(duration / 2, 6000, 18000);
  }
  std::uint64_t adaptiveLimit(std::uint64_t duration) const {
    return ultra ? 4000 : std::clamp<std::uint64_t>(duration * 2, 12000, 24000);
  }
  std::uint64_t presentAt(std::uint64_t arrival, std::uint64_t timeline,
                          std::uint64_t adaptive,
                          std::uint64_t maxHold = UINT64_MAX) const {
    // A stale or future sender timeline must not grow the gaming render queue.
    if (ultra) return arrival + std::min<std::uint64_t>(adaptive, 4000);
    // Balanced smooths jitter, but never holds a frame past its jitter
    // budget. A timeline anchored on a late frame, or a sender clock that
    // jumps ahead after an idle screen, otherwise held every later frame by
    // that much (seen as 150 ms frame ages with on-time arrivals).
    if (maxHold == UINT64_MAX || arrival > UINT64_MAX - maxHold) return timeline;
    return std::min(timeline, arrival + maxHold);
  }
  std::uint64_t jitterHoldMs(double arrivalJitterMs = 0, double rttMs = 0) const {
    // Only a sequence gap waits. Complete, contiguous frames release at once.
    return ultra ? static_cast<std::uint64_t>(std::clamp(std::max(arrivalJitterMs * 1.5, rttMs + 8), 12.0, 50.0)) : 70;
  }
  std::uint64_t repairDeadlineMs() const { return ultra ? 60 : 120; }
  std::uint64_t retransmitCacheMs() const { return 150; }
  std::uint64_t sendBudgetMicros(std::uint64_t frameDuration) const {
    return ultra ? std::clamp<std::uint64_t>(frameDuration / 4, 3000, 5000)
                 : std::clamp<std::uint64_t>((frameDuration * 3) / 4, 4000, 25000);
  }
};
}

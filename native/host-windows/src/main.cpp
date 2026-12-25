#include "udp_io_policy.h"
#include "udp_echo.h"
#include "engine.h"
#include "bmp_writer.h"
#include "desktop_duplication.h"
#include "../../platforms/windows/privacy_screen.h"
#include "../../platforms/windows/control_cutoff.h"
#include "../../platforms/windows/blocked_apps.h"
#include "../../windows-uac/client.h"
#include "../../windows-uac/input_test.h"
#include "mf_video_encoder.h"
#include "mf_video_packet_encoder.h"
#include "sanser_version.h"
#include "wheel_delta.h"
#include "latency_policy.h"
#include "legacy_video_repair.h"
#include "pacing_group.h"
#include "control_timing.h"
#include "stream_adaptation_policy.h"
#include "opus_audio.h"
#include "audio_route_watch.h"
#include "audio_capture_recovery.h"
#include "audio_playout.h"
#include "legacy_host_shortcut.h"

#include <algorithm>
#include <atomic>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iomanip>
#include <iostream>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <audioclient.h>
#include <avrt.h>
#include <bcrypt.h>
#include <ks.h>
#include <ksmedia.h>
#include <mmdeviceapi.h>
#include <mmreg.h>
#include <wrl/client.h>
#include "windows_precise_wait.h"
#endif

struct InputBounds {
  int left = 0;
  int top = 0;
  int width = 1;
  int height = 1;
};

struct KeyInjection {
  std::uint16_t virtualKey = 0;
  std::uint16_t scanCode = 0;
  bool extended = false;
  bool scanCodeMode = false;
};

struct RemoteKeyState {
  bool down = false;
  std::uint16_t virtualKey = 0;
  std::uint16_t scanCode = 0;
  bool extended = false;
  bool scanCodeMode = false;
};

enum RemoteModifierKeyBits : std::uint32_t {
  kRemoteModLeftShift = 1u << 0,
  kRemoteModRightShift = 1u << 1,
  kRemoteModLeftControl = 1u << 2,
  kRemoteModRightControl = 1u << 3,
  kRemoteModLeftOption = 1u << 4,
  kRemoteModRightOption = 1u << 5,
  kRemoteModLeftCommand = 1u << 6,
  kRemoteModRightCommand = 1u << 7
};

enum RemoteGamepadButtonBits : std::uint32_t {
  kRemoteGamepadButtonA = 1u << 0,
  kRemoteGamepadButtonB = 1u << 1,
  kRemoteGamepadButtonX = 1u << 2,
  kRemoteGamepadButtonY = 1u << 3,
  kRemoteGamepadButtonLeftShoulder = 1u << 4,
  kRemoteGamepadButtonRightShoulder = 1u << 5,
  kRemoteGamepadButtonMenu = 1u << 6,
  kRemoteGamepadButtonOptions = 1u << 7,
  kRemoteGamepadButtonLeftThumbstick = 1u << 8,
  kRemoteGamepadButtonRightThumbstick = 1u << 9,
  kRemoteGamepadDpadUp = 1u << 10,
  kRemoteGamepadDpadDown = 1u << 11,
  kRemoteGamepadDpadLeft = 1u << 12,
  kRemoteGamepadDpadRight = 1u << 13,
  kRemoteGamepadLeftTriggerPressed = 1u << 14,
  kRemoteGamepadRightTriggerPressed = 1u << 15
};

struct GamepadFallbackState {
  bool connected = false;
  std::uint32_t keyMask = 0;
  std::uint32_t mouseMask = 0;
};

struct GamepadSlotIdentityState {
  bool connected = false;
  std::uint64_t controllerKey = 0;
  std::string name;
};

struct GamepadSlotIdentityTransition {
  bool replaced = false;
  bool disconnected = false;
  std::uint64_t previousKey = 0;
  std::string previousName;
};

struct GamepadSlotWatchdogState {
  bool connected = false;
  std::uint64_t controllerKey = 0;
  std::string name;
  std::chrono::steady_clock::time_point lastUpdateAt{};
};

struct GamepadStaleSlot {
  std::size_t index = 0;
  std::uint64_t controllerKey = 0;
  std::string name;
  double staleMs = 0.0;
};

struct GamepadRumbleEvent {
  std::uint64_t sequence = 0;
  std::size_t index = 0;
  std::uint8_t largeMotor = 0;
  std::uint8_t smallMotor = 0;
  std::uint8_t led = 0;
  std::chrono::steady_clock::time_point queuedAt{};
};

struct GamepadInputState {
  std::size_t index = 0;
  bool connected = false;
  std::uint64_t controllerKey = 0;
  std::string name;
  std::string preferredBackend = "virtual-xinput";
  std::uint32_t buttons = 0;
  double lx = 0.0;
  double ly = 0.0;
  double rx = 0.0;
  double ry = 0.0;
  double lt = 0.0;
  double rt = 0.0;
};

#include <queue>
#include <mutex>
#include <condition_variable>

template <typename T>
class ThreadSafeQueue {
private:
    std::queue<T> queue_;
    mutable std::mutex mutex_;
    std::condition_variable cond_;
    bool stopped_ = false;
public:
    void push(T value) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            queue_.push(std::move(value));
        }
        cond_.notify_one();
    }
    bool pop(T& value) {
        std::unique_lock<std::mutex> lock(mutex_);
        cond_.wait(lock, [this] { return !queue_.empty() || stopped_; });
        if (queue_.empty()) return false;
        value = std::move(queue_.front());
        queue_.pop();
        return true;
    }
    template <typename Rep, typename Period>
    bool pop_with_timeout(T& value, std::chrono::duration<Rep, Period> timeout) {
        std::unique_lock<std::mutex> lock(mutex_);
        if (!cond_.wait_for(lock, timeout, [this] { return !queue_.empty() || stopped_; })) {
            return false;
        }
        if (queue_.empty()) return false;
        value = std::move(queue_.front());
        queue_.pop();
        return true;
    }
    void stop() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            stopped_ = true;
        }
        cond_.notify_all();
    }
    void clear() {
        std::lock_guard<std::mutex> lock(mutex_);
        std::queue<T> empty;
        std::swap(queue_, empty);
    }
    bool empty() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return queue_.empty();
    }
};

static ThreadSafeQueue<sanser::ReceivedControl> gControlHostQueue;

struct VirtualGamepadUpdateResult {
  bool handled = false;
  int applied = 0;
  const char* mode = "fallback-keyboard-mouse";
};

InputBounds gInputBounds;
std::mutex gInputBoundsMutex;
std::mutex gRemoteInputStateMutex;
std::atomic<bool> gRemoteInputAllowed{true};
std::atomic<bool> gRemoteInputBlockedLogged{false};
std::array<RemoteKeyState, 256> gRemoteKeysDown{};
std::array<bool, 3> gRemoteMouseButtonsDown{};
std::mutex gGamepadFallbackMutex;
std::array<GamepadFallbackState, 4> gGamepadFallbackStates{};
std::mutex gGamepadSlotIdentityMutex;
std::array<GamepadSlotIdentityState, 4> gGamepadSlotIdentities{};
std::mutex gGamepadWatchdogMutex;
std::array<GamepadSlotWatchdogState, 4> gGamepadWatchdogStates{};
std::mutex gGamepadRumbleMutex;
std::deque<GamepadRumbleEvent> gGamepadRumbleEvents;
std::atomic<std::uint64_t> gGamepadRumbleSequence{0};
std::atomic<std::uint64_t> gInputHealthMoves{0};
std::atomic<std::uint64_t> gInputHealthButtons{0};
std::atomic<std::uint64_t> gInputHealthWheel{0};
std::atomic<std::uint64_t> gInputHealthKeys{0};
std::atomic<std::uint64_t> gInputHealthResets{0};
std::atomic<std::uint64_t> gInputHealthFailures{0};

struct RemoteInputActiveSnapshot {
  std::size_t keys = 0;
  std::size_t buttons = 0;

  bool active() const {
    return keys > 0 || buttons > 0;
  }
};

struct StreamFeedbackSnapshot {
  std::string source = "network";
  std::uint64_t sequence = 0;
  std::uint64_t packets = 0;
  std::uint64_t dropped = 0;
  std::uint64_t totalDropped = 0;
  double jitterMs = 0.0;
  double avgAgeMs = -1.0;
  double maxAgeMs = -1.0;
  double rttMs = -1.0;
  double rttMaxMs = -1.0;
  double rttSmoothedMs = -1.0;
  double lossPercent = 0.0;
  std::uint64_t decodeSamples = 0;
  std::uint64_t decodeOverBudget = 0;
  double decodeAvgMs = -1.0;
  double decodeMaxMs = -1.0;
  std::uint64_t latencyDropped = 0;
  std::uint64_t totalLatencyDropped = 0;
  std::uint64_t keyframeWaitDropped = 0;
  std::uint64_t latencyKeyframeRequests = 0;
  std::uint64_t latencyKeyframeSuppressed = 0;
  double latencyLateMaxMs = -1.0;
  std::uint64_t rendered = 0;
  std::uint64_t renderQueueDepth = 0;
  std::uint64_t renderDroppedQueue = 0;
  std::uint64_t renderDroppedLate = 0;
	  std::uint64_t renderCoalesced = 0;
	  std::uint64_t renderHeld = 0;
	  std::uint64_t renderPacingReset = 0;
  std::uint64_t renderQueuePressureReset = 0;
	  double renderTargetDelayMs = -1.0;
  double renderAdaptiveDelayMs = -1.0;
  std::uint64_t renderAdaptiveUp = 0;
  std::uint64_t renderAdaptiveDown = 0;
  double renderAvgAgeMs = -1.0;
  double renderMaxAgeMs = -1.0;
  double renderAvgPresentLateMs = -1.0;
  double renderMaxPresentLateMs = -1.0;
  int pressure = 0;
};

StreamFeedbackSnapshot gStreamFeedback;
std::mutex gStreamFeedbackMutex;

struct UdpRepairFeedbackSnapshot {
  double deliveredBps = -1.0;
  std::uint64_t sequence = 0;
  std::uint64_t clientSequence = 0;
  std::uint64_t datagrams = 0;
  std::uint64_t fragments = 0;
  std::uint64_t retransmitFragments = 0;
  std::uint64_t completed = 0;
  std::uint64_t retransmitCompleted = 0;
  std::uint64_t droppedAssemblies = 0;
  std::uint64_t malformed = 0;
  std::uint64_t authRejected = 0;
  std::uint64_t replayRejected = 0;
  std::uint64_t peerRejected = 0;
  std::uint64_t rekeyGrace = 0;
  std::uint64_t rekeyGraceCompleted = 0;
  std::uint64_t epochResetAssemblies = 0;
  std::uint64_t duplicateFragments = 0;
  std::uint64_t nackPackets = 0;
  std::uint64_t nackPending = 0;
  std::uint64_t nackSent = 0;
  std::uint64_t nackRecovered = 0;
  std::uint64_t nackTimedOut = 0;
  double rttMs = -1.0;
  double rttMaxMs = -1.0;
  double rttSmoothedMs = -1.0;
  double lossPercent = 0.0;
  std::uint64_t jitterPending = 0;
  std::uint64_t jitterReleased = 0;
  std::uint64_t jitterHeld = 0;
  std::uint64_t jitterSkipped = 0;
  std::uint64_t jitterLate = 0;
  std::uint64_t jitterDup = 0;
  std::uint64_t jitterKeyframeReset = 0;
  std::uint64_t jitterGenerationReset = 0;
  std::uint64_t jitterEpochStaleDrop = 0;
  std::uint64_t jitterEpochGraceRelease = 0;
  std::uint64_t decoded = 0;
  std::uint64_t decodeErrors = 0;
  std::uint64_t videoSequence = 0;
  int pressure = 0;
};

UdpRepairFeedbackSnapshot gUdpRepairFeedback;
std::mutex gUdpRepairFeedbackMutex;

struct KeyframeRequestSnapshot {
  std::uint64_t sequence = 0;
  std::uint64_t clientSequence = 0;
  std::uint64_t videoSequence = 0;
  std::uint64_t dropped = 0;
  std::uint64_t decodeErrors = 0;
  std::uint64_t requestedAtMicros = 0;
  std::string reason;
};

KeyframeRequestSnapshot gKeyframeRequest;
std::mutex gKeyframeRequestMutex;

struct VideoNackSnapshot {
  std::uint64_t sequence = 0;
  std::uint64_t clientSequence = 0;
  std::uint64_t requestedAtMicros = 0;
  std::string reason;
  std::vector<std::uint64_t> packetIds;
  std::vector<sanser::video::FragmentRange> missingRanges;
};

std::deque<VideoNackSnapshot> gVideoNackQueue;
std::mutex gVideoNackMutex;
std::uint64_t gNextVideoNackSequence = 0;
constexpr std::size_t kMaxQueuedVideoNacks = 64;
constexpr std::size_t kMaxCoalescedVideoNackPackets = 256;
std::atomic<bool> gClientAudioPcm16{false};
std::atomic<bool> gClientAudioOpus{false};
static SOCKET gUdpMainSocket = INVALID_SOCKET;
static std::mutex gUdpMainSocketMutex;
static bool gSingleSocketMode = false;

std::uint64_t unixMicros();

const char* pressureLabel(int pressure) {
  if (pressure >= 2) return "severe";
  if (pressure == 1) return "congested";
  if (pressure < 0) return "clear";
  return "stable";
}

StreamFeedbackSnapshot latestStreamFeedback() {
  std::lock_guard<std::mutex> lock(gStreamFeedbackMutex);
  return gStreamFeedback;
}

UdpRepairFeedbackSnapshot latestUdpRepairFeedback() {
  std::lock_guard<std::mutex> lock(gUdpRepairFeedbackMutex);
  return gUdpRepairFeedback;
}

KeyframeRequestSnapshot latestKeyframeRequest() {
  std::lock_guard<std::mutex> lock(gKeyframeRequestMutex);
  return gKeyframeRequest;
}

void requestKeyframe(const std::string& reason,
                     std::uint64_t clientSequence,
                     std::uint64_t videoSequence,
                     std::uint64_t dropped,
                     std::uint64_t decodeErrors) {
  KeyframeRequestSnapshot snapshot;
  {
    std::lock_guard<std::mutex> lock(gKeyframeRequestMutex);
    snapshot.sequence = gKeyframeRequest.sequence + 1;
    snapshot.clientSequence = clientSequence;
    snapshot.videoSequence = videoSequence;
    snapshot.dropped = dropped;
    snapshot.decodeErrors = decodeErrors;
    snapshot.requestedAtMicros = unixMicros();
    snapshot.reason = reason.empty() ? "client" : reason;
    gKeyframeRequest = snapshot;
  }

  std::cerr << "SNV1_KEYFRAME_REQUEST_RX sequence=" << snapshot.sequence
            << " clientSequence=" << snapshot.clientSequence
            << " reason=" << snapshot.reason
            << " videoSequence=" << snapshot.videoSequence
            << " dropped=" << snapshot.dropped
            << " decodeErrors=" << snapshot.decodeErrors
            << "\n";
}

bool takeNextVideoNack(VideoNackSnapshot& snapshot) {
  std::lock_guard<std::mutex> lock(gVideoNackMutex);
  if (gVideoNackQueue.empty()) return false;
  snapshot = std::move(gVideoNackQueue.front());
  gVideoNackQueue.pop_front();
  return true;
}

void requestVideoRetransmit(const std::string& reason,
                            std::uint64_t clientSequence,
                            std::vector<std::uint64_t> packetIds,
                            std::vector<sanser::video::FragmentRange> missingRanges = {}) {
  if (packetIds.empty()) return;
  if (packetIds.size() > 128) packetIds.resize(128);

  VideoNackSnapshot snapshot;
  std::size_t queueDepth = 0;
  std::size_t coalescedPackets = 0;
  std::size_t droppedPackets = 0;
  std::uint64_t coalescedIntoSequence = 0;
  {
    std::lock_guard<std::mutex> lock(gVideoNackMutex);
    snapshot.sequence = ++gNextVideoNackSequence;
    snapshot.clientSequence = clientSequence;
    snapshot.requestedAtMicros = unixMicros();
    snapshot.reason = reason.empty() ? "client" : reason;
    snapshot.packetIds = std::move(packetIds);
    snapshot.missingRanges = std::move(missingRanges);
    if (gVideoNackQueue.size() < kMaxQueuedVideoNacks) {
      gVideoNackQueue.push_back(snapshot);
    } else {
      VideoNackSnapshot& pending = gVideoNackQueue.back();
      // Requests being coalesced may disagree about which holes remain. Keep
      // the bounded legacy fallback rather than silently lose a hole list.
      pending.missingRanges.clear();
      coalescedIntoSequence = pending.sequence;
      for (const std::uint64_t packetId : snapshot.packetIds) {
        if (std::find(pending.packetIds.begin(), pending.packetIds.end(), packetId) != pending.packetIds.end()) {
          continue;
        }
        if (pending.packetIds.size() >= kMaxCoalescedVideoNackPackets) {
          droppedPackets += 1;
          continue;
        }
        pending.packetIds.push_back(packetId);
        coalescedPackets += 1;
      }
    }
    queueDepth = gVideoNackQueue.size();
  }

  std::cerr << "SNU1_NACK_RX sequence=" << snapshot.sequence
            << " clientSequence=" << snapshot.clientSequence
            << " reason=" << snapshot.reason
            << " packetIds=" << snapshot.packetIds.size()
            << " missingRanges=" << snapshot.missingRanges.size()
            << " first=" << snapshot.packetIds.front()
            << " queueDepth=" << queueDepth
            << " coalescedInto=" << coalescedIntoSequence
            << " coalescedPackets=" << coalescedPackets
            << " droppedPackets=" << droppedPackets
            << "\n";
}

void makeProcessDpiAware() {
#ifdef _WIN32
  SetProcessDPIAware();
#endif
}

// Only the control thread serializes these capture-thread measurements.
std::atomic<double> gCaptureMs{-1}, gCaptureWaitMs{-1}, gEncodeMs{-1}, gSendMs{-1};
std::atomic<double> gPacingWaitMs{-1}, gPacingOvershootMs{-1}, gSocketSendMs{-1};
std::atomic<int> gGpuInput{-1};
std::atomic<bool> gCapturePaused{false};
bool gUltraLowLatency = false;

struct Options {
  std::filesystem::path outputDir = "captures";
  std::filesystem::path outputFile = "captures/capture_h264.mp4";
  std::filesystem::path packetFile;
  std::string tcpConnect;
  std::string udpConnect;
  std::string controlConnect;
  std::string audioUdpConnect;
  std::string sessionToken;
  std::uint32_t frames = 1;
  std::uint32_t intervalMs = 250;
  std::uint32_t adapterIndex = 0;
  std::uint32_t outputIndex = 0;
  std::uint32_t fps = 30;
  std::uint32_t bitrate = 28000000;
  std::uint32_t streamWidth = 0;
  std::uint32_t streamHeight = 0;
  std::uint32_t keyframeIntervalSeconds = 1;
  std::string encoderPreference = "auto";
  VideoCodec codec = VideoCodec::H264;
  bool pipe = false;
  bool encode = false;
  bool encodePipe = false;
  bool framesProvided = false;
  bool hardwareEncoder = true;
  bool lowLatencyEncoder = true;
  bool ultraLowLatency = false;
  bool udpPacing = true;
  bool listEncoders = false;
  bool remoteInputEnabled = true;
  bool streamCursor = true;
  std::uint16_t udpBindPort = 0;
};

struct StreamDimensions {
  std::uint32_t width = 0;
  std::uint32_t height = 0;
};

StreamDimensions fitStreamDimensions(std::uint32_t sourceWidth,
                                     std::uint32_t sourceHeight,
                                     std::uint32_t requestedWidth,
                                     std::uint32_t requestedHeight) {
  if (sourceWidth == 0 || sourceHeight == 0) {
    throw std::runtime_error("Cannot fit an empty desktop capture.");
  }
  const auto validateLimit = [](std::uint32_t value, const char* name) {
    if (value != 0 && (value < 64 || value > 8192)) {
      throw std::runtime_error(std::string(name) + " must be 64-8192, or 0 for source size.");
    }
  };
  validateLimit(requestedWidth, "--stream-width");
  validateLimit(requestedHeight, "--stream-height");

  double scale = 1.0;
  if (requestedWidth > 0) {
    scale = std::min(scale,
                     static_cast<double>(requestedWidth) / static_cast<double>(sourceWidth));
  }
  if (requestedHeight > 0) {
    scale = std::min(scale,
                     static_cast<double>(requestedHeight) / static_cast<double>(sourceHeight));
  }

  const auto evenFloor = [scale](std::uint32_t source) {
    const auto scaled = static_cast<std::uint32_t>(
      std::max(2.0, std::floor(static_cast<double>(source) * scale)));
    return std::max<std::uint32_t>(2, scaled & ~std::uint32_t{1});
  };
  return {evenFloor(sourceWidth), evenFloor(sourceHeight)};
}

struct PipeFrameHeader {
  char magic[4] = {'S', 'N', 'F', '1'};
  std::uint32_t headerSize = sizeof(PipeFrameHeader);
  std::uint32_t width = 0;
  std::uint32_t height = 0;
  std::uint32_t stride = 0;
  std::uint32_t pixelFormat = 1; // 1 = BGRA8
  std::uint64_t timestampMicros = 0;
  std::uint32_t payloadSize = 0;
};

#pragma pack(push, 1)
struct EncodedPacketHeader {
  char magic[4] = {'S', 'N', 'V', '1'};
  std::uint32_t headerSize = sizeof(EncodedPacketHeader);
  std::uint32_t codec = 1; // 1 = H.264, 2 = H.265/HEVC
  std::uint32_t packetFormat = 1; // 1 = compressed sample bytes as emitted by Media Foundation
  std::uint32_t width = 0;
  std::uint32_t height = 0;
  std::uint64_t sequence = 0;
  std::uint64_t timestampMicros = 0;
  std::uint32_t durationMicros = 0;
  std::uint32_t flags = 0; // bit 0 = keyframe, bit 1 = hardware encoder
  std::uint32_t payloadSize = 0;
  std::uint64_t hostUnixMicros = 0;
};
#pragma pack(pop)

std::uint32_t snvCodecId(VideoCodec codec) {
  switch (codec) {
    case VideoCodec::H264:
      return 1;
    case VideoCodec::Hevc:
      return 2;
    case VideoCodec::Av1:
      break;
  }
  return 1;
}

#ifdef _WIN32
#pragma pack(push, 1)
struct ControlMessageHeader {
  char magic[4] = {'S', 'N', 'I', '1'};
  std::uint32_t headerSize = sizeof(ControlMessageHeader);
  std::uint32_t payloadSize = 0;
};

struct UdpVideoFragmentHeader {
  char magic[4] = {'S', 'N', 'U', '1'};
  std::uint16_t headerSize = sizeof(UdpVideoFragmentHeader);
  std::uint16_t fragmentCount = 0;
  std::uint16_t fragmentIndex = 0;
  std::uint16_t flags = 0; // bit 0 = first, bit 1 = last
  std::uint64_t packetId = 0;
  std::uint32_t packetSize = 0;
  std::uint32_t fragmentOffset = 0;
  std::uint32_t payloadSize = 0;
};

static constexpr std::size_t kUdpAuthTagHexSize = 32;

struct UdpVideoAuthenticatedFragmentHeader {
  char magic[4] = {'S', 'N', 'U', '2'};
  std::uint16_t headerSize = sizeof(UdpVideoAuthenticatedFragmentHeader);
  std::uint16_t fragmentCount = 0;
  std::uint16_t fragmentIndex = 0;
  std::uint16_t flags = 0;
  std::uint64_t packetId = 0;
  std::uint32_t packetSize = 0;
  std::uint32_t fragmentOffset = 0;
  std::uint32_t payloadSize = 0;
  std::uint64_t authSeq = 0;
  std::uint64_t authEpoch = 0;
  char authTag[kUdpAuthTagHexSize]{};
};

struct AudioPacketHeader {
  char magic[4] = {'S', 'N', 'A', '1'}; // SNA1=float32, SNA3=PCM16
  std::uint16_t headerSize = sizeof(AudioPacketHeader);
  std::uint16_t channels = 2;
  std::uint32_t sampleRate = 0;
  std::uint32_t frameCount = 0;
  std::uint64_t sequence = 0;
  std::uint64_t hostUnixMicros = 0;
  std::uint32_t payloadSize = 0;
};

struct AudioAuthenticatedPacketHeader {
  char magic[4] = {'S', 'N', 'A', '2'}; // SNA2=float32+auth, SNA4=PCM16+auth
  std::uint16_t headerSize = sizeof(AudioAuthenticatedPacketHeader);
  std::uint16_t channels = 2;
  std::uint32_t sampleRate = 0;
  std::uint32_t frameCount = 0;
  std::uint64_t sequence = 0;
  std::uint64_t hostUnixMicros = 0;
  std::uint32_t payloadSize = 0;
  std::uint64_t authSeq = 0;
  std::uint64_t authEpoch = 0;
  char authTag[kUdpAuthTagHexSize]{};
};
#pragma pack(pop)
#endif

std::uint32_t readUintArg(int argc, char** argv, int& i, const char* name) {
  if (i + 1 >= argc) {
    throw std::runtime_error(std::string("Missing value for ") + name);
  }
  return static_cast<std::uint32_t>(std::stoul(argv[++i]));
}

Options parseOptions(int argc, char** argv) {
  Options options;
  bool intervalProvided = false;
  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--output-dir") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --output-dir");
      options.outputDir = argv[++i];
    } else if (arg == "--output-file") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --output-file");
      options.outputFile = argv[++i];
    } else if (arg == "--packet-file") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --packet-file");
      options.packetFile = argv[++i];
    } else if (arg == "--tcp-connect") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --tcp-connect");
      options.tcpConnect = argv[++i];
    } else if (arg == "--udp-connect") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --udp-connect");
      options.udpConnect = argv[++i];
    } else if (arg == "--control-connect") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --control-connect");
      options.controlConnect = argv[++i];
    } else if (arg == "--audio-udp-connect") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --audio-udp-connect");
      options.audioUdpConnect = argv[++i];
    } else if (arg == "--session-token") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --session-token");
      options.sessionToken = argv[++i];
    } else if (arg == "--frames") {
      options.frames = readUintArg(argc, argv, i, "--frames");
      options.framesProvided = true;
    } else if (arg == "--interval-ms") {
      options.intervalMs = readUintArg(argc, argv, i, "--interval-ms");
      intervalProvided = true;
    } else if (arg == "--adapter") {
      options.adapterIndex = readUintArg(argc, argv, i, "--adapter");
    } else if (arg == "--output") {
      options.outputIndex = readUintArg(argc, argv, i, "--output");
    } else if (arg == "--fps") {
      options.fps = readUintArg(argc, argv, i, "--fps");
    } else if (arg == "--bitrate") {
      options.bitrate = readUintArg(argc, argv, i, "--bitrate");
    } else if (arg == "--stream-width") {
      options.streamWidth = readUintArg(argc, argv, i, "--stream-width");
    } else if (arg == "--stream-height") {
      options.streamHeight = readUintArg(argc, argv, i, "--stream-height");
    } else if (arg == "--keyframe-interval") {
      options.keyframeIntervalSeconds = std::max<std::uint32_t>(1, readUintArg(argc, argv, i, "--keyframe-interval"));
    } else if (arg == "--encoder") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --encoder");
      options.encoderPreference = argv[++i];
    } else if (arg == "--ultra-low-latency") {
      options.ultraLowLatency = true;
      gUltraLowLatency = true;
    } else if (arg == "--no-stream-cursor") {
      options.streamCursor = false;
    } else if (arg == "--low-latency-encoder") {
      options.lowLatencyEncoder = true;
    } else if (arg == "--no-low-latency-encoder") {
      options.lowLatencyEncoder = false;
    } else if (arg == "--udp-pacing") {
      options.udpPacing = true;
    } else if (arg == "--no-udp-pacing") {
      options.udpPacing = false;
    } else if (arg == "--udp-bind-port") {
      options.udpBindPort = static_cast<std::uint16_t>(readUintArg(argc, argv, i, "--udp-bind-port"));
    } else if (arg == "--pipe") {
      options.pipe = true;
    } else if (arg == "--encode") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --encode");
      options.codec = parseVideoCodec(argv[++i]);
      options.encode = true;
    } else if (arg == "--encode-pipe") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --encode-pipe");
      options.codec = parseVideoCodec(argv[++i]);
      options.encodePipe = true;
    } else if (arg == "--software-encoder") {
      options.hardwareEncoder = false;
    } else if (arg == "--list-encoders") {
      options.listEncoders = true;
    } else if (arg == "--disable-input") {
      options.remoteInputEnabled = false;
    } else if (arg == "--help" || arg == "-h") {
      std::cout
        << "sanser-host-windows --frames 10 --interval-ms 100 --output-dir captures\n"
        << "sanser-host-windows --pipe --fps 60\n"
        << "sanser-host-windows --list-encoders\n"
        << "sanser-host-windows --encode h264 --frames 300 --fps 60 --output-file captures/capture_h264.mp4\n"
        << "sanser-host-windows --encode-pipe h264 --fps 60 --packet-file native-captures/capture.snv\n"
        << "sanser-host-windows --encode-pipe h264 --fps 60 --tcp-connect 100.x.y.z:7777\n"
        << "  --adapter N      DXGI adapter index, default 0\n"
        << "  --output N       DXGI output/monitor index, default 0\n"
        << "  --pipe           Write BGRA frames to stdout with SNF1 headers\n"
        << "  --fps N          Target FPS in pipe/encode mode, default 30\n"
        << "  --interval-ms N  Capture delay; encoded streaming defaults to FPS pacing (0)\n"
        << "  --encode CODEC   Encode captured frames with Media Foundation: h264, hevc, av1\n"
        << "  --encode-pipe CODEC Encode H.264/H.265 packets to stdout or --packet-file with SNV1 headers\n"
        << "  --bitrate N      Target encode bitrate, default 28000000\n"
        << "  --stream-width N Maximum SNV1 width, preserving aspect ratio; 0 uses source\n"
        << "  --stream-height N Maximum SNV1 height, preserving aspect ratio; 0 uses source\n"
        << "  --keyframe-interval N Seconds between keyframes in SNV1 mode, default 1\n"
        << "  --encoder NAME   Encoder preference: auto, nvenc, amf, qsv, mf, software\n"
        << "  SNV1 network mode adapts bitrate and frame pacing from client feedback\n"
        << "  --low-latency-encoder Enable low-latency encoder hints, default on\n"
        << "  --no-low-latency-encoder Disable low-latency encoder hints\n"
        << "  --output-file P  Encoded output file path\n"
        << "  --packet-file P  SNV1 packet output file; stdout is used when omitted\n"
        << "  --tcp-connect H:P Connect to a TCP SNV1 receiver, stream video, receive native input\n"
        << "  --udp-connect H:P Send SNV1 video over UDP with SNU1/SNU2 fragmentation\n"
        << "  --udp-pacing     Pace UDP video fragments by bitrate, default on\n"
        << "  --no-udp-pacing  Disable UDP video fragment pacing\n"
        << "  --udp-bind-port PORT Bind the UDP video socket to a specific local port\n"
        << "  --control-connect H:P Connect a dedicated TCP native input/stats backchannel\n"
        << "  --disable-input  Keep authenticated control/stats but reject remote input events\n"
        << "  --no-stream-cursor Omit the added cursor from video; use the client cursor\n"
        << "  --audio-udp-connect H:P Send loopback audio as SNA1/SNA2 float32 or negotiated SNA3/SNA4 PCM16\n"
        << "  --session-token T Enable native session proof and HMAC-authenticated control packets\n"
        << "  --list-encoders  List Media Foundation hardware encoders\n"
        << "  --software-encoder Disable hardware transform request\n";
      std::exit(0);
    } else {
      throw std::runtime_error("Unknown argument: " + arg);
    }
  }
  // The 250 ms screenshot interval must not throttle interactive streaming
  // or disable its adaptive frame pacing and startup bitrate control.
  if (options.encodePipe && !intervalProvided) options.intervalMs = 0;
  return options;
}

std::uint64_t nowMicros() {
  const auto now = std::chrono::steady_clock::now().time_since_epoch();
  return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(now).count());
}

std::uint64_t unixMicros() {
  const auto now = std::chrono::system_clock::now().time_since_epoch();
  return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(now).count());
}

#ifdef _WIN32
class WinsockRuntime {
public:
  WinsockRuntime() {
    WSADATA data{};
    const int result = WSAStartup(MAKEWORD(2, 2), &data);
    if (result != 0) {
      throw std::runtime_error("WSAStartup failed: " + std::to_string(result));
    }
  }

  ~WinsockRuntime() {
    WSACleanup();
  }

  WinsockRuntime(const WinsockRuntime&) = delete;
  WinsockRuntime& operator=(const WinsockRuntime&) = delete;
};

std::size_t skipJsonWhitespace(const std::string& json, std::size_t offset) {
  while (offset < json.size()) {
    const char ch = json[offset];
    if (ch != ' ' && ch != '\n' && ch != '\r' && ch != '\t') break;
    ++offset;
  }
  return offset;
}

std::size_t findJsonValue(const std::string& json, const char* key) {
  const std::string needle = std::string("\"") + key + "\"";
  const std::size_t keyOffset = json.find(needle);
  if (keyOffset == std::string::npos) return std::string::npos;
  const std::size_t colon = json.find(':', keyOffset + needle.size());
  if (colon == std::string::npos) return std::string::npos;
  return skipJsonWhitespace(json, colon + 1);
}

std::string jsonUnescape(std::string_view value) {
  std::string out;
  out.reserve(value.size());
  for (std::size_t i = 0; i < value.size(); ++i) {
    const char ch = value[i];
    if (ch != '\\' || i + 1 >= value.size()) {
      out.push_back(ch);
      continue;
    }
    const char escaped = value[++i];
    switch (escaped) {
      case 'n': out.push_back('\n'); break;
      case 'r': out.push_back('\r'); break;
      case 't': out.push_back('\t'); break;
      case '\\': out.push_back('\\'); break;
      case '"': out.push_back('"'); break;
      default: out.push_back(escaped); break;
    }
  }
  return out;
}

std::string jsonEscape(std::string_view value) {
  std::ostringstream escaped;
  for (const char ch : value) {
    switch (ch) {
      case '\\': escaped << "\\\\"; break;
      case '"': escaped << "\\\""; break;
      case '\n': escaped << "\\n"; break;
      case '\r': escaped << "\\r"; break;
      case '\t': escaped << "\\t"; break;
      default: escaped << ch; break;
    }
  }
  return escaped.str();
}

std::string bytesToHex(const unsigned char* bytes, std::size_t size) {
  static constexpr char digits[] = "0123456789abcdef";
  std::string out;
  out.resize(size * 2);
  for (std::size_t i = 0; i < size; ++i) {
    out[i * 2] = digits[(bytes[i] >> 4) & 0x0f];
    out[i * 2 + 1] = digits[bytes[i] & 0x0f];
  }
  return out;
}

bool constantTimeEqual(const std::string& left, const std::string& right) {
  if (left.size() != right.size()) return false;
  unsigned char diff = 0;
  for (std::size_t i = 0; i < left.size(); ++i) {
    diff |= static_cast<unsigned char>(left[i] ^ right[i]);
  }
  return diff == 0;
}

struct HmacSha256Provider {
  HmacSha256Provider() {
    NTSTATUS status = BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, nullptr, BCRYPT_ALG_HANDLE_HMAC_FLAG);
    if (!BCRYPT_SUCCESS(status)) {
      throw std::runtime_error("BCryptOpenAlgorithmProvider(HMAC-SHA256) failed");
    }
    DWORD dataLength = 0;
    status = BCryptGetProperty(algorithm,
                               BCRYPT_OBJECT_LENGTH,
                               reinterpret_cast<PUCHAR>(&objectLength),
                               sizeof(objectLength),
                               &dataLength,
                               0);
    if (!BCRYPT_SUCCESS(status)) {
      BCryptCloseAlgorithmProvider(algorithm, 0);
      algorithm = nullptr;
      throw std::runtime_error("BCryptGetProperty(BCRYPT_OBJECT_LENGTH) failed");
    }
  }

  ~HmacSha256Provider() {
    if (algorithm) BCryptCloseAlgorithmProvider(algorithm, 0);
  }

  BCRYPT_ALG_HANDLE algorithm = nullptr;
  DWORD objectLength = 0;
};

HmacSha256Provider& hmacSha256Provider() {
  // Video/audio/control must not serialize all authentication behind one lock.
  thread_local HmacSha256Provider provider;
  return provider;
}

std::string hmacSha256Hex(const std::string& key, const std::string& message) {
  HmacSha256Provider& provider = hmacSha256Provider();
  BCRYPT_HASH_HANDLE hash = nullptr;
  std::vector<unsigned char> hashObject(provider.objectLength);
  std::array<unsigned char, 32> digest{};

  auto cleanup = [&]() {
    if (hash) BCryptDestroyHash(hash);
  };

  NTSTATUS status = BCryptCreateHash(provider.algorithm,
                            &hash,
                            hashObject.data(),
                            static_cast<ULONG>(hashObject.size()),
                            reinterpret_cast<PUCHAR>(const_cast<char*>(key.data())),
                            static_cast<ULONG>(key.size()),
                            0);
  if (!BCRYPT_SUCCESS(status)) {
    cleanup();
    throw std::runtime_error("BCryptCreateHash(HMAC-SHA256) failed");
  }
  status = BCryptHashData(hash,
                          reinterpret_cast<PUCHAR>(const_cast<char*>(message.data())),
                          static_cast<ULONG>(message.size()),
                          0);
  if (!BCRYPT_SUCCESS(status)) {
    cleanup();
    throw std::runtime_error("BCryptHashData(HMAC-SHA256) failed");
  }
  status = BCryptFinishHash(hash, digest.data(), static_cast<ULONG>(digest.size()), 0);
  if (!BCRYPT_SUCCESS(status)) {
    cleanup();
    throw std::runtime_error("BCryptFinishHash(HMAC-SHA256) failed");
  }
  cleanup();
  return bytesToHex(digest.data(), digest.size());
}

std::string controlAuthMac(const std::string& token,
                           const char* direction,
                           std::uint64_t sequence,
                           const std::string& payload) {
  std::ostringstream message;
  message << "sanser-control-v1|" << direction << "|" << sequence << "|" << payload;
  return hmacSha256Hex(token, message.str());
}

std::string controlSessionProof(const std::string& token, const std::string& nonce) {
  return hmacSha256Hex(token, "sanser-control-proof-v1|" + nonce + "|2");
}

std::string makeSecureControlEnvelope(const std::string& token,
                                      const char* direction,
                                      std::uint64_t sequence,
                                      const std::string& payload) {
  const std::string mac = controlAuthMac(token, direction, sequence, payload);
  std::ostringstream out;
  out << "{\"type\":\"secure-control\""
      << ",\"authVersion\":1"
      << ",\"authSeq\":" << sequence
      << ",\"payload\":\"" << jsonEscape(payload) << "\""
      << ",\"authMac\":\"" << mac << "\""
      << "}";
  return out.str();
}

std::string udpDatagramMacHex(const std::string& token,
                              const char* media,
                              const std::uint8_t* datagram,
                              std::size_t datagramSize) {
  std::string message = std::string("sanser-udp-v1|") + media + "|";
  message.append(reinterpret_cast<const char*>(datagram), datagramSize);
  return hmacSha256Hex(token, message).substr(0, kUdpAuthTagHexSize);
}

void writeUdpAuthTag(const std::string& token,
                     const char* media,
                     std::vector<std::uint8_t>& datagram,
                     std::size_t tagOffset) {
  if (token.empty() || tagOffset + kUdpAuthTagHexSize > datagram.size()) return;
  std::memset(datagram.data() + tagOffset, 0, kUdpAuthTagHexSize);
  const std::string tag = udpDatagramMacHex(token, media, datagram.data(), datagram.size());
  std::memcpy(datagram.data() + tagOffset, tag.data(), kUdpAuthTagHexSize);
}

template <std::size_t Size>
void writeUdpAuthTag(const std::string& token,
                     const char* media,
                     std::array<std::uint8_t, Size>& datagram,
                     std::size_t datagramSize,
                     std::size_t tagOffset) {
  if (token.empty() || datagramSize > datagram.size() || tagOffset + kUdpAuthTagHexSize > datagramSize) return;
  std::memset(datagram.data() + tagOffset, 0, kUdpAuthTagHexSize);
  const std::string tag = udpDatagramMacHex(token, media, datagram.data(), datagramSize);
  std::memcpy(datagram.data() + tagOffset, tag.data(), kUdpAuthTagHexSize);
}

std::uint8_t hexNibble(char ch) {
  if (ch >= '0' && ch <= '9') return static_cast<std::uint8_t>(ch - '0');
  if (ch >= 'a' && ch <= 'f') return static_cast<std::uint8_t>(ch - 'a' + 10);
  if (ch >= 'A' && ch <= 'F') return static_cast<std::uint8_t>(ch - 'A' + 10);
  return 0;
}

std::array<std::uint8_t, 32> hmacSha256Bytes(const std::string& key, const std::string& message) {
  const std::string hex = hmacSha256Hex(key, message);
  std::array<std::uint8_t, 32> bytes{};
  for (std::size_t i = 0; i < bytes.size() && i * 2 + 1 < hex.size(); ++i) {
    bytes[i] = static_cast<std::uint8_t>((hexNibble(hex[i * 2]) << 4) | hexNibble(hex[i * 2 + 1]));
  }
  return bytes;
}

std::string mediaEpochMaterial(std::uint64_t epoch, const std::string& nonce) {
  std::ostringstream out;
  out << epoch << "|" << nonce;
  return out.str();
}

std::array<std::uint8_t, 32> deriveMediaCryptoKey(const std::string& token,
                                                  const char* media,
                                                  std::uint64_t epoch,
                                                  const std::string& nonce) {
  return hmacSha256Bytes(token, std::string("sanser-media-chacha20-key-v2|") + media + "|" + mediaEpochMaterial(epoch, nonce));
}

std::string deriveMediaAuthKey(const std::string& token,
                               const char* media,
                               std::uint64_t epoch,
                               const std::string& nonce) {
  return hmacSha256Hex(token, std::string("sanser-media-auth-key-v2|") + media + "|" + mediaEpochMaterial(epoch, nonce));
}

std::uint32_t loadLe32(const std::uint8_t* data) {
  return static_cast<std::uint32_t>(data[0])
       | (static_cast<std::uint32_t>(data[1]) << 8)
       | (static_cast<std::uint32_t>(data[2]) << 16)
       | (static_cast<std::uint32_t>(data[3]) << 24);
}

void storeLe32(std::uint8_t* target, std::uint32_t value) {
  target[0] = static_cast<std::uint8_t>(value & 0xff);
  target[1] = static_cast<std::uint8_t>((value >> 8) & 0xff);
  target[2] = static_cast<std::uint8_t>((value >> 16) & 0xff);
  target[3] = static_cast<std::uint8_t>((value >> 24) & 0xff);
}

std::uint32_t rotateLeft32(std::uint32_t value, int bits) {
  return (value << bits) | (value >> (32 - bits));
}

void chachaQuarterRound(std::uint32_t& a,
                        std::uint32_t& b,
                        std::uint32_t& c,
                        std::uint32_t& d) {
  a += b; d ^= a; d = rotateLeft32(d, 16);
  c += d; b ^= c; b = rotateLeft32(b, 12);
  a += b; d ^= a; d = rotateLeft32(d, 8);
  c += d; b ^= c; b = rotateLeft32(b, 7);
}

void chacha20Block(const std::array<std::uint8_t, 32>& key,
                   std::uint32_t counter,
                   const std::array<std::uint8_t, 12>& nonce,
                   std::uint8_t out[64]) {
  const std::uint32_t constants[4] = {
    0x61707865u, 0x3320646eu, 0x79622d32u, 0x6b206574u
  };
  std::uint32_t state[16]{};
  state[0] = constants[0];
  state[1] = constants[1];
  state[2] = constants[2];
  state[3] = constants[3];
  for (int i = 0; i < 8; ++i) {
    state[4 + i] = loadLe32(key.data() + i * 4);
  }
  state[12] = counter;
  state[13] = loadLe32(nonce.data());
  state[14] = loadLe32(nonce.data() + 4);
  state[15] = loadLe32(nonce.data() + 8);

  std::uint32_t working[16]{};
  std::copy(std::begin(state), std::end(state), std::begin(working));
  for (int round = 0; round < 10; ++round) {
    chachaQuarterRound(working[0], working[4], working[8], working[12]);
    chachaQuarterRound(working[1], working[5], working[9], working[13]);
    chachaQuarterRound(working[2], working[6], working[10], working[14]);
    chachaQuarterRound(working[3], working[7], working[11], working[15]);
    chachaQuarterRound(working[0], working[5], working[10], working[15]);
    chachaQuarterRound(working[1], working[6], working[11], working[12]);
    chachaQuarterRound(working[2], working[7], working[8], working[13]);
    chachaQuarterRound(working[3], working[4], working[9], working[14]);
  }
  for (int i = 0; i < 16; ++i) {
    storeLe32(out + i * 4, working[i] + state[i]);
  }
}

std::array<std::uint8_t, 12> mediaNonce(const char* media, std::uint64_t sequence) {
  std::array<std::uint8_t, 12> nonce{};
  const std::uint32_t domain = std::string(media) == "audio" ? 0x32414e53u : 0x32554e53u;
  storeLe32(nonce.data(), domain);
  for (int i = 0; i < 8; ++i) {
    nonce[4 + i] = static_cast<std::uint8_t>((sequence >> (8 * i)) & 0xff);
  }
  return nonce;
}

void chacha20Xor(std::uint8_t* data,
                 std::size_t size,
                 const std::array<std::uint8_t, 32>& key,
                 const char* media,
                 std::uint64_t sequence) {
  if (!data || size == 0) return;
  const auto nonce = mediaNonce(media, sequence);
  std::uint32_t counter = 1;
  std::size_t offset = 0;
  while (offset < size) {
    std::uint8_t block[64]{};
    chacha20Block(key, counter++, nonce, block);
    const std::size_t chunk = std::min<std::size_t>(sizeof(block), size - offset);
    for (std::size_t i = 0; i < chunk; ++i) {
      data[offset + i] ^= block[i];
    }
    offset += chunk;
  }
}

struct MediaCryptoSnapshot {
  bool enabled = false;
  std::uint64_t epoch = 0;
  std::uint64_t generation = 0;
  std::array<std::uint8_t, 32> videoCryptoKey{};
  std::array<std::uint8_t, 32> audioCryptoKey{};
  std::string videoAuthKey;
  std::string audioAuthKey;
};

class MediaCryptoState {
public:
  explicit MediaCryptoState(std::string sessionToken)
    : sessionToken_(std::move(sessionToken)) {
    if (!sessionToken_.empty()) {
      rotateLocked(0, bootstrapNonce_);
    }
  }

  MediaCryptoSnapshot snapshot() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return snapshot_;
  }

  std::uint64_t rotateForNonce(const std::string& nonce) {
    if (sessionToken_.empty() || nonce.empty()) return 0;
    std::lock_guard<std::mutex> lock(mutex_);
    const std::uint64_t nextEpoch = std::max<std::uint64_t>(snapshot_.epoch + 1, 1);
    rotateLocked(nextEpoch, nonce);
    return snapshot_.epoch;
  }

private:
  void rotateLocked(std::uint64_t epoch, const std::string& nonce) {
    snapshot_.enabled = true;
    snapshot_.epoch = epoch;
    snapshot_.generation += 1;
    snapshot_.videoCryptoKey = deriveMediaCryptoKey(sessionToken_, "video", epoch, nonce);
    snapshot_.audioCryptoKey = deriveMediaCryptoKey(sessionToken_, "audio", epoch, nonce);
    snapshot_.videoAuthKey = deriveMediaAuthKey(sessionToken_, "video", epoch, nonce);
    snapshot_.audioAuthKey = deriveMediaAuthKey(sessionToken_, "audio", epoch, nonce);
    std::cerr << "SNMEDIA_KEY_ROTATE epoch=" << snapshot_.epoch
              << " generation=" << snapshot_.generation
              << " nonce=" << (nonce == bootstrapNonce_ ? "bootstrap" : "control")
              << "\n";
  }

  static constexpr const char* bootstrapNonce_ = "bootstrap";
  std::string sessionToken_;
  mutable std::mutex mutex_;
  MediaCryptoSnapshot snapshot_;
};

std::string jsonStringValue(const std::string& json, const char* key, const std::string& fallback = {}) {
  std::size_t offset = findJsonValue(json, key);
  if (offset == std::string::npos || offset >= json.size() || json[offset] != '"') return fallback;
  ++offset;

  std::string raw;
  while (offset < json.size()) {
    const char ch = json[offset++];
    if (ch == '"') return jsonUnescape(raw);
    if (ch == '\\' && offset < json.size()) {
      raw.push_back(ch);
      raw.push_back(json[offset++]);
    } else {
      raw.push_back(ch);
    }
  }
  return fallback;
}

double jsonDoubleValue(const std::string& json, const char* key, double fallback = 0.0) {
  const std::size_t offset = findJsonValue(json, key);
  if (offset == std::string::npos) return fallback;
  try {
    return std::stod(json.substr(offset));
  } catch (...) {
    return fallback;
  }
}

int jsonIntValue(const std::string& json, const char* key, int fallback = 0) {
  const std::size_t offset = findJsonValue(json, key);
  if (offset == std::string::npos) return fallback;
  try {
    return std::stoi(json.substr(offset));
  } catch (...) {
    return fallback;
  }
}

std::uint64_t jsonUint64Value(const std::string& json, const char* key, std::uint64_t fallback = 0) {
  const std::size_t offset = findJsonValue(json, key);
  if (offset == std::string::npos) return fallback;
  try {
    return static_cast<std::uint64_t>(std::stoull(json.substr(offset)));
  } catch (...) {
    return fallback;
  }
}

std::vector<std::uint64_t> jsonUint64ArrayValue(const std::string& json,
                                                const char* key,
                                                std::size_t maxValues = 128) {
  std::vector<std::uint64_t> values;
  std::size_t offset = findJsonValue(json, key);
  if (offset == std::string::npos || offset >= json.size() || json[offset] != '[') return values;
  offset = skipJsonWhitespace(json, offset + 1);
  if (offset < json.size() && json[offset] == ']') return values;
  while (offset < json.size()) {
    if (values.size() >= maxValues || json[offset] < '0' || json[offset] > '9') return {};
    std::size_t end = offset;
    while (end < json.size() && json[end] >= '0' && json[end] <= '9') ++end;
    // Match JSON integer syntax; do not accept prefixes/truncated hints.
    if (end > offset + 1 && json[offset] == '0') return {};
    try {
      values.push_back(static_cast<std::uint64_t>(std::stoull(json.substr(offset, end - offset))));
    } catch (...) { return {}; }
    offset = skipJsonWhitespace(json, end);
    if (offset >= json.size()) return {};
    if (json[offset] == ']') return values;
    if (json[offset] != ',') return {};
    offset = skipJsonWhitespace(json, offset + 1);
  }
  return {};
}

bool jsonBoolValue(const std::string& json, const char* key, bool fallback = false) {
  const std::size_t offset = findJsonValue(json, key);
  if (offset == std::string::npos) return fallback;
  if (json.compare(offset, 4, "true") == 0) return true;
  if (json.compare(offset, 5, "false") == 0) return false;
  return fallback;
}

std::uint64_t steadyMicros() {
  const auto now = std::chrono::steady_clock::now().time_since_epoch();
  return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(now).count());
}

bool unwrapSecureControlEnvelope(const std::string& envelope,
                                 const std::string& token,
                                 const char* direction,
                                 std::uint64_t& lastSequence,
                                 std::string& payloadOut) {
  if (jsonStringValue(envelope, "type") != "secure-control") return false;
  if (token.empty()) {
    std::cerr << "SNCONTROL_PACKET_AUTH rejected reason=no-token\n";
    return false;
  }

  const std::uint64_t sequence = jsonUint64Value(envelope, "authSeq");
  const std::string payload = jsonStringValue(envelope, "payload");
  const std::string mac = jsonStringValue(envelope, "authMac");
  if (sequence == 0 || payload.empty() || mac.empty()) {
    std::cerr << "SNCONTROL_PACKET_AUTH rejected reason=malformed\n";
    return false;
  }
  if (sequence <= lastSequence) {
    std::cerr << "SNCONTROL_PACKET_AUTH rejected reason=replay seq=" << sequence
              << " last=" << lastSequence
              << "\n";
    return false;
  }

  const std::string expected = controlAuthMac(token, direction, sequence, payload);
  if (!constantTimeEqual(mac, expected)) {
    std::cerr << "SNCONTROL_PACKET_AUTH rejected reason=bad-mac seq=" << sequence << "\n";
    return false;
  }
  lastSequence = sequence;
  payloadOut = payload;
  return true;
}

std::vector<std::string> jsonObjectArrayValue(const std::string& json, const char* key) {
  std::vector<std::string> objects;
  std::size_t offset = findJsonValue(json, key);
  if (offset == std::string::npos || offset >= json.size() || json[offset] != '[') return objects;
  ++offset;

  bool inString = false;
  bool escaped = false;
  int depth = 0;
  std::size_t objectStart = std::string::npos;
  for (std::size_t i = offset; i < json.size(); ++i) {
    const char ch = json[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch == '\\') {
        escaped = true;
      } else if (ch == '"') {
        inString = false;
      }
      continue;
    }

    if (ch == '"') {
      inString = true;
      continue;
    }
    if (ch == '{') {
      if (depth == 0) objectStart = i;
      depth += 1;
      continue;
    }
    if (ch == '}') {
      if (depth > 0) {
        depth -= 1;
        if (depth == 0 && objectStart != std::string::npos) {
          objects.push_back(json.substr(objectStart, i - objectStart + 1));
          objectStart = std::string::npos;
        }
      }
      continue;
    }
    if (ch == ']' && depth == 0) break;
  }
  return objects;
}

std::wstring utf8ToWide(const std::string& value) {
  if (value.empty()) return {};
  const int required = MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), nullptr, 0);
  if (required <= 0) return {};
  std::wstring wide(static_cast<std::size_t>(required), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), wide.data(), required);
  return wide;
}

POINT normalizedToScreenPoint(double normalizedX, double normalizedY) {
  InputBounds bounds;
  {
    std::lock_guard<std::mutex> lock(gInputBoundsMutex);
    bounds = gInputBounds;
  }
  const int left = bounds.left;
  const int top = bounds.top;
  const int width = std::max(bounds.width, 1);
  const int height = std::max(bounds.height, 1);

  const double x = std::clamp(normalizedX, 0.0, 1.0);
  const double y = std::clamp(normalizedY, 0.0, 1.0);
  const int screenX = left + static_cast<int>(std::lround(x * static_cast<double>(width - 1)));
  const int screenY = top + static_cast<int>(std::lround(y * static_cast<double>(height - 1)));
  return POINT{static_cast<LONG>(screenX), static_cast<LONG>(screenY)};
}

bool cursorNearTarget(const POINT& target, POINT* actualOut = nullptr) {
  POINT actual{};
  if (!GetCursorPos(&actual)) return false;
  if (actualOut) *actualOut = actual;
  return std::abs(actual.x - target.x) <= 2 && std::abs(actual.y - target.y) <= 2;
}

enum class InputHealthKind {
  Move,
  Button,
  Wheel,
  Key,
  Reset
};

void maybeLogInputHealth() {
  static std::mutex logMutex;
  static auto lastLogAt = std::chrono::steady_clock::time_point{};
  const auto now = std::chrono::steady_clock::now();
  std::lock_guard<std::mutex> logLock(logMutex);
  if (lastLogAt.time_since_epoch().count() != 0 &&
      now - lastLogAt < std::chrono::seconds(1)) {
    return;
  }
  lastLogAt = now;

  std::size_t activeKeys = 0;
  std::size_t activeButtons = 0;
  {
    std::lock_guard<std::mutex> stateLock(gRemoteInputStateMutex);
    activeKeys = static_cast<std::size_t>(
      std::count_if(gRemoteKeysDown.begin(), gRemoteKeysDown.end(), [](const RemoteKeyState& key) {
        return key.down;
      }));
    activeButtons = static_cast<std::size_t>(
      std::count(gRemoteMouseButtonsDown.begin(), gRemoteMouseButtonsDown.end(), true));
  }

  std::cerr << "SNINPUT_HEALTH moves=" << gInputHealthMoves.load()
            << " buttons=" << gInputHealthButtons.load()
            << " wheel=" << gInputHealthWheel.load()
            << " keys=" << gInputHealthKeys.load()
            << " resets=" << gInputHealthResets.load()
            << " failures=" << gInputHealthFailures.load()
            << " activeKeys=" << activeKeys
            << " activeButtons=" << activeButtons
            << "\n";
}

RemoteInputActiveSnapshot remoteInputActiveSnapshot() {
  RemoteInputActiveSnapshot snapshot;
  std::lock_guard<std::mutex> stateLock(gRemoteInputStateMutex);
  snapshot.keys = static_cast<std::size_t>(
    std::count_if(gRemoteKeysDown.begin(), gRemoteKeysDown.end(), [](const RemoteKeyState& key) {
      return key.down;
    }));
  snapshot.buttons = static_cast<std::size_t>(
    std::count(gRemoteMouseButtonsDown.begin(), gRemoteMouseButtonsDown.end(), true));
  return snapshot;
}

void recordInputHealth(InputHealthKind kind, bool ok) {
  switch (kind) {
    case InputHealthKind::Move: gInputHealthMoves.fetch_add(1); break;
    case InputHealthKind::Button: gInputHealthButtons.fetch_add(1); break;
    case InputHealthKind::Wheel: gInputHealthWheel.fetch_add(1); break;
    case InputHealthKind::Key: gInputHealthKeys.fetch_add(1); break;
    case InputHealthKind::Reset: gInputHealthResets.fetch_add(1); break;
  }
  if (!ok) {
    gInputHealthFailures.fetch_add(1);
  }
  maybeLogInputHealth();
}

std::atomic<std::uint64_t> gInputOsDirect{0},gInputOsPrivileged{0},gInputOsRejected{0};
std::atomic<DWORD> gInputSourceIntegrity{0},gInputTargetIntegrity{0},gInputFailureStatus{0},gInputFailureError{0};
#ifdef SANSER_UAC_TEST
thread_local std::function<UINT(INPUT&,sanser::uac::InputDispatch&)> gInputDispatchTestHook;
#endif
bool sendAcceptedInput(INPUT& input) {
  // Blocked apps: a dropped event counts as delivered, so releases are not retried.
  if(!sanser::blocked::windowsInputAllowed(&input,1)) return true;
  sanser::uac::InputDispatch dispatch;
  UINT sent=0;
#ifdef SANSER_UAC_TEST
  if(gInputDispatchTestHook) sent=gInputDispatchTestHook(input,dispatch);
  else
#endif
    sent=sanser::uac::sendInput(1,&input,sizeof(input),&dispatch);
  gInputOsDirect+=dispatch.direct;
  gInputOsPrivileged+=dispatch.privileged;
  gInputSourceIntegrity=dispatch.sourceIntegrity;
  gInputTargetIntegrity=dispatch.targetIntegrity;
  if(sent!=1) {
    ++gInputOsRejected;
    gInputFailureStatus=dispatch.failureStatus;
    gInputFailureError=dispatch.failureError;
  }
  return sent==1;
}

bool movePointerNormalized(double normalizedX, double normalizedY) {
  const POINT target = normalizedToScreenPoint(normalizedX, normalizedY);

  if (!sanser::uac::active()) ClipCursor(nullptr);
  if (!sanser::uac::active() && SetCursorPos(target.x, target.y) != 0 && cursorNearTarget(target)) return true;

  const int virtualLeft = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int virtualTop = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int virtualWidth = std::max(GetSystemMetrics(SM_CXVIRTUALSCREEN), 1);
  const int virtualHeight = std::max(GetSystemMetrics(SM_CYVIRTUALSCREEN), 1);
  const LONG absoluteX = static_cast<LONG>(std::lround((target.x - virtualLeft) * 65535.0 / std::max(virtualWidth - 1, 1)));
  const LONG absoluteY = static_cast<LONG>(std::lround((target.y - virtualTop) * 65535.0 / std::max(virtualHeight - 1, 1)));

  INPUT input{};
  input.type = INPUT_MOUSE;
  input.mi.dx = absoluteX;
  input.mi.dy = absoluteY;
  input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
  if (sendAcceptedInput(input)
      && (sanser::uac::active() || cursorNearTarget(target))) return true;

  mouse_event(input.mi.dwFlags,
              static_cast<DWORD>(absoluteX),
              static_cast<DWORD>(absoluteY),
              0,
              0);
  return cursorNearTarget(target);
}

struct RelativePointerApplyResult {
  bool moved = false;
  long sentX = 0;
  long sentY = 0;
  double residueX = 0.0;
  double residueY = 0.0;
  bool clipped = false;
};

RelativePointerApplyResult movePointerRelative(double deltaX, double deltaY) {
  static std::mutex residueMutex;
  static double residueX = 0.0;
  static double residueY = 0.0;

  RelativePointerApplyResult result;
  constexpr double maxRelativePacketDelta = 2048.0;
  const double safeDeltaX = std::isfinite(deltaX) ? deltaX : 0.0;
  const double safeDeltaY = std::isfinite(deltaY) ? deltaY : 0.0;
  const double clampedX = std::clamp(safeDeltaX, -maxRelativePacketDelta, maxRelativePacketDelta);
  const double clampedY = std::clamp(safeDeltaY, -maxRelativePacketDelta, maxRelativePacketDelta);
  result.clipped = clampedX != safeDeltaX || clampedY != safeDeltaY;

  LONG relativeX = 0;
  LONG relativeY = 0;
  {
    std::lock_guard<std::mutex> lock(residueMutex);
    residueX += clampedX;
    residueY += clampedY;
    relativeX = static_cast<LONG>(std::lround(residueX));
    relativeY = static_cast<LONG>(std::lround(residueY));
    residueX -= static_cast<double>(relativeX);
    residueY -= static_cast<double>(relativeY);
    result.residueX = residueX;
    result.residueY = residueY;
  }

  result.sentX = relativeX;
  result.sentY = relativeY;
  if (relativeX == 0 && relativeY == 0) {
    result.moved = true;
    return result;
  }

  INPUT input{};
  input.type = INPUT_MOUSE;
  input.mi.dx = relativeX;
  input.mi.dy = relativeY;
  input.mi.dwFlags = MOUSEEVENTF_MOVE;
#ifdef MOUSEEVENTF_MOVE_NOCOALESCE
  input.mi.dwFlags |= MOUSEEVENTF_MOVE_NOCOALESCE;
#endif
  if (sendAcceptedInput(input)) {
    result.moved = true;
    return result;
  }

  // A void compatibility API cannot confirm execution after SendInput failed.
  // Retain failure rather than treating an unrelated GetLastError as success.
  result.moved = false;
  return result;
}

DWORD mouseButtonFlag(int button, bool down) {
  if (button == 1) return down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
  if (button == 2) return down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
  return down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
}

DWORD normalizeMacMouseButton(int button, bool down) {
  if (button == 1) return down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
  if (button == 2) return down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
  return down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
}

int trackedMouseButtonIndex(int button) {
  if (button == 1) return 1;
  if (button == 2) return 2;
  return 0;
}

bool sendMouseButtonRaw(int button, bool down) {
  INPUT input{};
  input.type = INPUT_MOUSE;
  input.mi.dwFlags = normalizeMacMouseButton(button, down);
  return sendAcceptedInput(input);
}

bool sendMouseButton(int button, bool down) {
  const bool sent = sendMouseButtonRaw(button, down);
  if (sent) {
    std::lock_guard<std::mutex> lock(gRemoteInputStateMutex);
    gRemoteMouseButtonsDown[static_cast<std::size_t>(trackedMouseButtonIndex(button))] = down;
  }
  return sent;
}

bool sendWheel(double deltaY, bool precise) {
  if (!std::isfinite(deltaY)) return false;
  if (std::abs(deltaY) < 0.01) return true;

  const double wheelSteps = sanser::input::windowsWheelStepsFromCocoa(deltaY, precise);
  const double clamped = std::clamp(wheelSteps * static_cast<double>(WHEEL_DELTA), -360.0, 360.0);
  INPUT input{};
  input.type = INPUT_MOUSE;
  input.mi.dwFlags = MOUSEEVENTF_WHEEL;
  input.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(std::lround(clamped)));
  return sendAcceptedInput(input);
}

WORD macKeyCodeToVirtualKey(int keyCode, const std::string& keyText) {
  switch (keyCode) {
    case 0: return 'A';
    case 1: return 'S';
    case 2: return 'D';
    case 3: return 'F';
    case 4: return 'H';
    case 5: return 'G';
    case 6: return 'Z';
    case 7: return 'X';
    case 8: return 'C';
    case 9: return 'V';
    case 11: return 'B';
    case 12: return 'Q';
    case 13: return 'W';
    case 14: return 'E';
    case 15: return 'R';
    case 16: return 'Y';
    case 17: return 'T';
    case 18: return '1';
    case 19: return '2';
    case 20: return '3';
    case 21: return '4';
    case 22: return '6';
    case 23: return '5';
    case 24: return VK_OEM_PLUS;
    case 25: return '9';
    case 26: return '7';
    case 27: return VK_OEM_MINUS;
    case 28: return '8';
    case 29: return '0';
    case 30: return VK_OEM_6;
    case 31: return 'O';
    case 32: return 'U';
    case 33: return VK_OEM_4;
    case 34: return 'I';
    case 35: return 'P';
    case 36: return VK_RETURN;
    case 37: return 'L';
    case 38: return 'J';
    case 39: return VK_OEM_7;
    case 40: return 'K';
    case 41: return VK_OEM_1;
    case 42: return VK_OEM_5;
    case 43: return VK_OEM_COMMA;
    case 44: return VK_OEM_2;
    case 45: return 'N';
    case 46: return 'M';
    case 47: return VK_OEM_PERIOD;
    case 48: return VK_TAB;
    case 49: return VK_SPACE;
    case 50: return VK_OEM_3;
    case 51: return VK_BACK;
    case 53: return VK_ESCAPE;
    case 54:
    case 55: return VK_CONTROL;
    case 56:
    case 60: return VK_SHIFT;
    case 58:
    case 61: return VK_MENU;
    case 59:
    case 62: return VK_CONTROL;
    case 63: return 0;
    case 115: return VK_HOME;
    case 116: return VK_PRIOR;
    case 117: return VK_DELETE;
    case 119: return VK_END;
    case 121: return VK_NEXT;
    case 123: return VK_LEFT;
    case 124: return VK_RIGHT;
    case 125: return VK_DOWN;
    case 126: return VK_UP;
    default:
      break;
  }

  if (!keyText.empty()) {
    const std::wstring wide = utf8ToWide(keyText);
    if (!wide.empty()) {
      const SHORT mapped = VkKeyScanW(wide[0]);
      if (mapped != -1) return static_cast<WORD>(mapped & 0xff);
    }
  }
  return 0;
}

WORD macKeyCodeToScanCode(int keyCode, bool& extended) {
  extended = false;
  switch (keyCode) {
    case 0: return 0x1E;   // A
    case 1: return 0x1F;   // S
    case 2: return 0x20;   // D
    case 3: return 0x21;   // F
    case 4: return 0x23;   // H
    case 5: return 0x22;   // G
    case 6: return 0x2C;   // Z
    case 7: return 0x2D;   // X
    case 8: return 0x2E;   // C
    case 9: return 0x2F;   // V
    case 11: return 0x30;  // B
    case 12: return 0x10;  // Q
    case 13: return 0x11;  // W
    case 14: return 0x12;  // E
    case 15: return 0x13;  // R
    case 16: return 0x15;  // Y
    case 17: return 0x14;  // T
    case 18: return 0x02;  // 1
    case 19: return 0x03;  // 2
    case 20: return 0x04;  // 3
    case 21: return 0x05;  // 4
    case 22: return 0x07;  // 6
    case 23: return 0x06;  // 5
    case 24: return 0x0D;  // =
    case 25: return 0x0A;  // 9
    case 26: return 0x08;  // 7
    case 27: return 0x0C;  // -
    case 28: return 0x09;  // 8
    case 29: return 0x0B;  // 0
    case 30: return 0x1B;  // ]
    case 31: return 0x18;  // O
    case 32: return 0x16;  // U
    case 33: return 0x1A;  // [
    case 34: return 0x17;  // I
    case 35: return 0x19;  // P
    case 36: return 0x1C;  // Return
    case 37: return 0x26;  // L
    case 38: return 0x24;  // J
    case 39: return 0x28;  // '
    case 40: return 0x25;  // K
    case 41: return 0x27;  // ;
    case 42: return 0x2B;  // Backslash
    case 43: return 0x33;  // ,
    case 44: return 0x35;  // /
    case 45: return 0x31;  // N
    case 46: return 0x32;  // M
    case 47: return 0x34;  // .
    case 48: return 0x0F;  // Tab
    case 49: return 0x39;  // Space
    case 50: return 0x29;  // `
    case 51: return 0x0E;  // Backspace
    case 53: return 0x01;  // Escape
    case 54:
      extended = true;
      return 0x1D;         // Right Command as right Control
    case 55: return 0x1D;  // Left Command as left Control
    case 56: return 0x2A;  // Left Shift
    case 58: return 0x38;  // Left Option as Alt
    case 59: return 0x1D;  // Left Control
    case 60: return 0x36;  // Right Shift
    case 61:
      extended = true;
      return 0x38;         // Right Option as right Alt
    case 62:
      extended = true;
      return 0x1D;         // Right Control
    case 115:
      extended = true;
      return 0x47;         // Home
    case 116:
      extended = true;
      return 0x49;         // Page Up
    case 117:
      extended = true;
      return 0x53;         // Delete
    case 119:
      extended = true;
      return 0x4F;         // End
    case 121:
      extended = true;
      return 0x51;         // Page Down
    case 123:
      extended = true;
      return 0x4B;         // Left Arrow
    case 124:
      extended = true;
      return 0x4D;         // Right Arrow
    case 125:
      extended = true;
      return 0x50;         // Down Arrow
    case 126:
      extended = true;
      return 0x48;         // Up Arrow
    default:
      return 0;
  }
}

KeyInjection keyInjectionFromMac(int keyCode, const std::string& keyText) {
  KeyInjection key;
  key.virtualKey = macKeyCodeToVirtualKey(keyCode, keyText);
  bool extended = false;
  const WORD scanCode = macKeyCodeToScanCode(keyCode, extended);
  if (scanCode != 0) {
    key.scanCode = scanCode;
    key.extended = extended;
    key.scanCodeMode = true;
  }
  return key;
}

bool sendVirtualKeyRaw(WORD virtualKey, bool down) {
  if (virtualKey == 0) return false;
  INPUT input{};
  input.type = INPUT_KEYBOARD;
  input.ki.wVk = virtualKey;
  input.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
  return sendAcceptedInput(input);
}

bool sendKeyInjectionRaw(const KeyInjection& key, bool down) {
  if (key.scanCodeMode && key.scanCode != 0) {
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.wScan = static_cast<WORD>(key.scanCode);
    input.ki.dwFlags = KEYEVENTF_SCANCODE | (down ? 0 : KEYEVENTF_KEYUP);
    if (key.extended) input.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
    // A rejected scan-code transaction is not permission to replay the key
    // through a second API. The broker already owns elevated fallback.
    return sendAcceptedInput(input);
  }
  return sendVirtualKeyRaw(static_cast<WORD>(key.virtualKey), down);
}

std::size_t trackedKeyIndex(const KeyInjection& key) {
  if (key.scanCodeMode && key.scanCode != 0) {
    return static_cast<std::size_t>((key.extended ? 0x80 : 0x00) | (key.scanCode & 0x7f));
  }
  if (key.virtualKey != 0 && key.virtualKey < gRemoteKeysDown.size()) {
    return static_cast<std::size_t>(key.virtualKey);
  }
  return gRemoteKeysDown.size();
}

bool sendKeyInjection(const KeyInjection& key, bool down) {
  const bool sent = sendKeyInjectionRaw(key, down);
  const std::size_t index = trackedKeyIndex(key);
  if (sent && index < gRemoteKeysDown.size()) {
    std::lock_guard<std::mutex> lock(gRemoteInputStateMutex);
    gRemoteKeysDown[index] = {
      down,
      key.virtualKey,
      key.scanCode,
      key.extended,
      key.scanCodeMode
    };
  }
  return sent;
}

bool remoteKeyDown(const KeyInjection& key) {
  const std::size_t index = trackedKeyIndex(key);
  if (index >= gRemoteKeysDown.size()) return false;
  std::lock_guard<std::mutex> lock(gRemoteInputStateMutex);
  return gRemoteKeysDown[index].down;
}

KeyInjection modifierTargetKey(std::uint16_t virtualKey, std::uint16_t scanCode, bool extended) {
  KeyInjection key;
  key.virtualKey = virtualKey;
  key.scanCode = scanCode;
  key.extended = extended;
  key.scanCodeMode = true;
  return key;
}

int syncRemoteModifierKeys(std::uint32_t modifierKeys,
                           bool hasExactModifierKeys,
                           int aggregateModifiers,
                           const char* reason) {
  constexpr int shiftMask = 1 << 17;
  constexpr int controlMask = 1 << 18;
  constexpr int optionMask = 1 << 19;
  constexpr int commandMask = 1 << 20;

  const bool leftShift = hasExactModifierKeys
    ? (modifierKeys & kRemoteModLeftShift) != 0
    : (aggregateModifiers & shiftMask) != 0;
  const bool rightShift = hasExactModifierKeys
    ? (modifierKeys & kRemoteModRightShift) != 0
    : false;
  const bool leftControl = hasExactModifierKeys
    ? (modifierKeys & (kRemoteModLeftControl | kRemoteModLeftCommand)) != 0
    : ((aggregateModifiers & (controlMask | commandMask)) != 0);
  const bool rightControl = hasExactModifierKeys
    ? (modifierKeys & (kRemoteModRightControl | kRemoteModRightCommand)) != 0
    : false;
  const bool leftAlt = hasExactModifierKeys
    ? (modifierKeys & kRemoteModLeftOption) != 0
    : (aggregateModifiers & optionMask) != 0;
  const bool rightAlt = hasExactModifierKeys
    ? (modifierKeys & kRemoteModRightOption) != 0
    : false;

  struct ModifierTarget {
    const char* name;
    KeyInjection key;
    bool down;
  };

  const std::array<ModifierTarget, 6> targets{{
    {"left-shift", modifierTargetKey(VK_SHIFT, 0x2A, false), leftShift},
    {"right-shift", modifierTargetKey(VK_SHIFT, 0x36, false), rightShift},
    {"left-control", modifierTargetKey(VK_CONTROL, 0x1D, false), leftControl},
    {"right-control", modifierTargetKey(VK_CONTROL, 0x1D, true), rightControl},
    {"left-alt", modifierTargetKey(VK_MENU, 0x38, false), leftAlt},
    {"right-alt", modifierTargetKey(VK_MENU, 0x38, true), rightAlt}
  }};

  int changed = 0;
  int failed = 0;
  for (const auto& target : targets) {
    if (remoteKeyDown(target.key) == target.down) continue;
    if (sendKeyInjection(target.key, target.down)) {
      changed += 1;
    } else {
      failed += 1;
    }
  }

  if (changed > 0 || failed > 0) {
    std::cerr << "SNINPUT_MODIFIERS_SYNC reason=" << (reason ? reason : "unknown")
              << " exact=" << (hasExactModifierKeys ? "yes" : "no")
              << " mask=" << modifierKeys
              << " aggregate=" << aggregateModifiers
              << " changed=" << changed
              << " failed=" << failed
              << "\n";
  }
  return changed;
}

bool sendVirtualKey(WORD virtualKey, bool down) {
  const bool sent = sendVirtualKeyRaw(virtualKey, down);
  if (sent && virtualKey < gRemoteKeysDown.size()) {
    std::lock_guard<std::mutex> lock(gRemoteInputStateMutex);
    gRemoteKeysDown[static_cast<std::size_t>(virtualKey)] = {
      down,
      static_cast<std::uint16_t>(virtualKey),
      0,
      false,
      false
    };
  }
  return sent;
}

void resetRemoteInputState(const std::string& reason) {
  std::vector<KeyInjection> keysToRelease;
  std::vector<int> buttonsToRelease;
  {
    std::lock_guard<std::mutex> lock(gRemoteInputStateMutex);
    for (std::size_t i = 0; i < gRemoteKeysDown.size(); ++i) {
      if (gRemoteKeysDown[i].down) {
        keysToRelease.push_back({
          gRemoteKeysDown[i].virtualKey,
          gRemoteKeysDown[i].scanCode,
          gRemoteKeysDown[i].extended,
          gRemoteKeysDown[i].scanCodeMode
        });
      }
    }
    for (std::size_t i = 0; i < gRemoteMouseButtonsDown.size(); ++i) {
      if (gRemoteMouseButtonsDown[i]) {
        buttonsToRelease.push_back(static_cast<int>(i));
      }
    }
  }

  int releasedButtons = 0;
  for (const int button : buttonsToRelease) {
    if (sendMouseButton(button, false)) releasedButtons += 1;
  }
  int releasedKeys = 0;
  for (auto it = keysToRelease.rbegin(); it != keysToRelease.rend(); ++it) {
    if (sendKeyInjection(*it, false)) releasedKeys += 1;
  }

  std::cerr << "SNINPUT_RESET reason=" << reason
            << " keys=" << releasedKeys
            << " buttons=" << releasedButtons
            << "\n";
  recordInputHealth(InputHealthKind::Reset,
    releasedButtons==static_cast<int>(buttonsToRelease.size()) && releasedKeys==static_cast<int>(keysToRelease.size()));
}

void sendShortcut(WORD virtualKey) {
  sendVirtualKey(VK_CONTROL, true);
  sendVirtualKey(virtualKey, true);
  sendVirtualKey(virtualKey, false);
  sendVirtualKey(VK_CONTROL, false);
}

enum GamepadFallbackKeyMask : std::uint32_t {
  kGamepadKeyW = 1u << 0,
  kGamepadKeyA = 1u << 1,
  kGamepadKeyS = 1u << 2,
  kGamepadKeyD = 1u << 3,
  kGamepadKeySpace = 1u << 4,
  kGamepadKeyEscape = 1u << 5,
  kGamepadKeyE = 1u << 6,
  kGamepadKeyR = 1u << 7,
  kGamepadKeyQ = 1u << 8,
  kGamepadKeyF = 1u << 9,
  kGamepadKeyEnter = 1u << 10,
  kGamepadKeyTab = 1u << 11,
  kGamepadKeyShift = 1u << 12,
  kGamepadKeyControl = 1u << 13
};

struct GamepadFallbackKeyBinding {
  std::uint32_t bit = 0;
  WORD virtualKey = 0;
};

const std::array<GamepadFallbackKeyBinding, 14>& gamepadFallbackKeyBindings() {
  static const std::array<GamepadFallbackKeyBinding, 14> bindings{{
    {kGamepadKeyW, 'W'},
    {kGamepadKeyA, 'A'},
    {kGamepadKeyS, 'S'},
    {kGamepadKeyD, 'D'},
    {kGamepadKeySpace, VK_SPACE},
    {kGamepadKeyEscape, VK_ESCAPE},
    {kGamepadKeyE, 'E'},
    {kGamepadKeyR, 'R'},
    {kGamepadKeyQ, 'Q'},
    {kGamepadKeyF, 'F'},
    {kGamepadKeyEnter, VK_RETURN},
    {kGamepadKeyTab, VK_TAB},
    {kGamepadKeyShift, VK_SHIFT},
    {kGamepadKeyControl, VK_CONTROL}
  }};
  return bindings;
}

bool gamepadButton(std::uint32_t buttons, std::uint32_t bit) {
  return (buttons & bit) != 0;
}

std::string lowerAscii(std::string value) {
  std::transform(value.begin(), value.end(), value.begin(), [](unsigned char ch) {
    return static_cast<char>(std::tolower(ch));
  });
  return value;
}

std::string configuredGamepadBackend(const GamepadInputState& state) {
  const char* env = std::getenv("SANSER_GAMEPAD_BACKEND");
  std::string backend = env && *env ? env : state.preferredBackend;
  backend = lowerAscii(backend);
  if (backend.empty() || backend == "auto" || backend == "xinput") return "virtual-xinput";
  if (backend == "keyboard-mouse" || backend == "fallback") return "fallback-keyboard-mouse";
  return backend;
}

bool wantsVirtualGamepadBackend(const GamepadInputState& state) {
  const std::string backend = configuredGamepadBackend(state);
  return backend == "virtual-xinput";
}

bool gamepadBackendDisabled(const GamepadInputState& state) {
  const std::string backend = configuredGamepadBackend(state);
  return backend == "off" || backend == "none" || backend == "disabled";
}

GamepadInputState gamepadStateFromJson(const std::string& json) {
  GamepadInputState state;
  const int rawIndex = jsonIntValue(json, "index", 0);
  state.index = static_cast<std::size_t>(std::clamp(rawIndex, 0, 3));
  state.connected = jsonBoolValue(json, "connected");
  state.controllerKey = jsonUint64Value(json, "controllerKey");
  state.name = jsonStringValue(json, "name");
  state.preferredBackend = jsonStringValue(json, "preferredBackend", "virtual-xinput");
  state.buttons = static_cast<std::uint32_t>(jsonUint64Value(json, "buttons"));
  if (state.connected) {
    state.lx = std::clamp(jsonDoubleValue(json, "lx"), -1.0, 1.0);
    state.ly = std::clamp(jsonDoubleValue(json, "ly"), -1.0, 1.0);
    state.rx = std::clamp(jsonDoubleValue(json, "rx"), -1.0, 1.0);
    state.ry = std::clamp(jsonDoubleValue(json, "ry"), -1.0, 1.0);
    state.lt = std::clamp(jsonDoubleValue(json, "lt"), 0.0, 1.0);
    state.rt = std::clamp(jsonDoubleValue(json, "rt"), 0.0, 1.0);
  }
  return state;
}

GamepadSlotIdentityTransition updateGamepadSlotIdentity(const GamepadInputState& state) {
  GamepadSlotIdentityTransition transition;
  std::lock_guard<std::mutex> lock(gGamepadSlotIdentityMutex);
  GamepadSlotIdentityState& identity = gGamepadSlotIdentities[state.index];
  transition.previousKey = identity.controllerKey;
  transition.previousName = identity.name;

  if (!state.connected) {
    transition.disconnected = identity.connected;
    identity = {};
    return transition;
  }

  transition.replaced = identity.connected &&
                        identity.controllerKey != 0 &&
                        state.controllerKey != 0 &&
                        identity.controllerKey != state.controllerKey;
  identity.connected = true;
  identity.controllerKey = state.controllerKey;
  identity.name = state.name;
  return transition;
}

void observeGamepadWatchdogState(const GamepadInputState& state) {
  std::lock_guard<std::mutex> lock(gGamepadWatchdogMutex);
  GamepadSlotWatchdogState& watchdog = gGamepadWatchdogStates[state.index];
  if (!state.connected) {
    watchdog = {};
    return;
  }
  watchdog.connected = true;
  watchdog.controllerKey = state.controllerKey;
  watchdog.name = state.name;
  watchdog.lastUpdateAt = std::chrono::steady_clock::now();
}

std::vector<GamepadStaleSlot> takeStaleGamepadSlots(std::chrono::milliseconds timeout) {
  std::vector<GamepadStaleSlot> staleSlots;
  const auto now = std::chrono::steady_clock::now();
  std::lock_guard<std::mutex> lock(gGamepadWatchdogMutex);
  for (std::size_t index = 0; index < gGamepadWatchdogStates.size(); ++index) {
    GamepadSlotWatchdogState& watchdog = gGamepadWatchdogStates[index];
    if (!watchdog.connected || watchdog.lastUpdateAt.time_since_epoch().count() == 0) continue;
    const auto staleFor = now - watchdog.lastUpdateAt;
    if (staleFor < timeout) continue;
    staleSlots.push_back({
      index,
      watchdog.controllerKey,
      watchdog.name,
      std::chrono::duration<double, std::milli>(staleFor).count()
    });
    watchdog = {};
  }
  return staleSlots;
}

void clearGamepadWatchdogAndIdentityState() {
  {
    std::lock_guard<std::mutex> lock(gGamepadWatchdogMutex);
    gGamepadWatchdogStates = {};
  }
  {
    std::lock_guard<std::mutex> lock(gGamepadSlotIdentityMutex);
    gGamepadSlotIdentities = {};
  }
}

void queueGamepadRumbleEvent(std::size_t index,
                             std::uint8_t largeMotor,
                             std::uint8_t smallMotor,
                             std::uint8_t led) {
  GamepadRumbleEvent event;
  event.sequence = gGamepadRumbleSequence.fetch_add(1, std::memory_order_relaxed) + 1;
  event.index = std::min<std::size_t>(index, gGamepadFallbackStates.size() - 1);
  event.largeMotor = largeMotor;
  event.smallMotor = smallMotor;
  event.led = led;
  event.queuedAt = std::chrono::steady_clock::now();

  std::lock_guard<std::mutex> lock(gGamepadRumbleMutex);
  while (gGamepadRumbleEvents.size() >= 32) {
    gGamepadRumbleEvents.pop_front();
  }
  gGamepadRumbleEvents.push_back(event);
}

std::vector<GamepadRumbleEvent> takeGamepadRumbleEvents(std::size_t maxEvents = 16) {
  std::vector<GamepadRumbleEvent> events;
  std::lock_guard<std::mutex> lock(gGamepadRumbleMutex);
  while (!gGamepadRumbleEvents.empty() && events.size() < maxEvents) {
    events.push_back(gGamepadRumbleEvents.front());
    gGamepadRumbleEvents.pop_front();
  }
  return events;
}

std::int16_t gamepadAxisToXinput(double value) {
  const double clamped = std::clamp(value, -1.0, 1.0);
  const double scaled = clamped < 0.0 ? clamped * 32768.0 : clamped * 32767.0;
  return static_cast<std::int16_t>(std::lround(scaled));
}

std::uint8_t gamepadTriggerToXinput(double value) {
  return static_cast<std::uint8_t>(std::lround(std::clamp(value, 0.0, 1.0) * 255.0));
}

int releaseGamepadFallbackState(std::size_t index) {
  GamepadFallbackState previous;
  {
    std::lock_guard<std::mutex> lock(gGamepadFallbackMutex);
    previous = gGamepadFallbackStates[index];
    gGamepadFallbackStates[index] = {};
  }

  int released = 0;
  for (const auto& binding : gamepadFallbackKeyBindings()) {
    if ((previous.keyMask & binding.bit) == 0) continue;
    if (sendVirtualKey(binding.virtualKey, false)) released += 1;
  }
  if ((previous.mouseMask & (1u << 0)) != 0 && sendMouseButton(0, false)) released += 1;
  if ((previous.mouseMask & (1u << 1)) != 0 && sendMouseButton(1, false)) released += 1;
  return released;
}

struct XusbReport {
  std::uint16_t wButtons = 0;
  std::uint8_t bLeftTrigger = 0;
  std::uint8_t bRightTrigger = 0;
  std::int16_t sThumbLX = 0;
  std::int16_t sThumbLY = 0;
  std::int16_t sThumbRX = 0;
  std::int16_t sThumbRY = 0;
};

enum XusbButtonBits : std::uint16_t {
  kXusbDpadUp = 0x0001,
  kXusbDpadDown = 0x0002,
  kXusbDpadLeft = 0x0004,
  kXusbDpadRight = 0x0008,
  kXusbStart = 0x0010,
  kXusbBack = 0x0020,
  kXusbLeftThumb = 0x0040,
  kXusbRightThumb = 0x0080,
  kXusbLeftShoulder = 0x0100,
  kXusbRightShoulder = 0x0200,
  kXusbA = 0x1000,
  kXusbB = 0x2000,
  kXusbX = 0x4000,
  kXusbY = 0x8000
};

XusbReport gamepadStateToXusbReport(const GamepadInputState& state) {
  XusbReport report{};
  if (!state.connected) return report;

  if (gamepadButton(state.buttons, kRemoteGamepadDpadUp)) report.wButtons |= kXusbDpadUp;
  if (gamepadButton(state.buttons, kRemoteGamepadDpadDown)) report.wButtons |= kXusbDpadDown;
  if (gamepadButton(state.buttons, kRemoteGamepadDpadLeft)) report.wButtons |= kXusbDpadLeft;
  if (gamepadButton(state.buttons, kRemoteGamepadDpadRight)) report.wButtons |= kXusbDpadRight;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonMenu)) report.wButtons |= kXusbStart;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonOptions)) report.wButtons |= kXusbBack;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonLeftThumbstick)) report.wButtons |= kXusbLeftThumb;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonRightThumbstick)) report.wButtons |= kXusbRightThumb;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonLeftShoulder)) report.wButtons |= kXusbLeftShoulder;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonRightShoulder)) report.wButtons |= kXusbRightShoulder;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonA)) report.wButtons |= kXusbA;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonB)) report.wButtons |= kXusbB;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonX)) report.wButtons |= kXusbX;
  if (gamepadButton(state.buttons, kRemoteGamepadButtonY)) report.wButtons |= kXusbY;

  report.bLeftTrigger = gamepadTriggerToXinput(state.lt);
  report.bRightTrigger = gamepadTriggerToXinput(state.rt);
  report.sThumbLX = gamepadAxisToXinput(state.lx);
  report.sThumbLY = gamepadAxisToXinput(state.ly);
  report.sThumbRX = gamepadAxisToXinput(state.rx);
  report.sThumbRY = gamepadAxisToXinput(state.ry);
  return report;
}

bool vigemSuccess(std::uint32_t error) {
  return (error & 0x80000000u) == 0;
}

class OptionalVigemXinputBackend {
 public:
  OptionalVigemXinputBackend() = default;
  OptionalVigemXinputBackend(const OptionalVigemXinputBackend&) = delete;
  OptionalVigemXinputBackend& operator=(const OptionalVigemXinputBackend&) = delete;

  ~OptionalVigemXinputBackend() {
#ifdef _WIN32
    std::lock_guard<std::mutex> lock(mutex_);
    for (std::size_t i = 0; i < targets_.size(); ++i) {
      destroyTargetLocked(i);
    }
    if (client_ && disconnect_) disconnect_(client_);
    if (client_ && freeClient_) freeClient_(client_);
    if (module_) FreeLibrary(module_);
#endif
  }

  VirtualGamepadUpdateResult update(const GamepadInputState& state) {
#ifndef _WIN32
    (void)state;
    return {};
#else
    std::lock_guard<std::mutex> lock(mutex_);
    if (!ensureReadyLocked()) return {};

    VirtualGamepadUpdateResult result;
    result.mode = "virtual-xinput";

    if (!state.connected) {
      if (targets_[state.index]) {
        update_(client_, targets_[state.index], XusbReport{});
        destroyTargetLocked(state.index);
        result.applied = 1;
      }
      result.handled = true;
      return result;
    }

    if (!ensureTargetLocked(state.index)) return {};
    const XusbReport report = gamepadStateToXusbReport(state);
    const std::uint32_t err = update_(client_, targets_[state.index], report);
    if (!vigemSuccess(err)) {
      std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=update-failed"
                << " index=" << state.index
                << " error=0x" << std::hex << err << std::dec
                << "\n";
      destroyTargetLocked(state.index);
      return {};
    }

    result.handled = true;
    result.applied = 1;
    return result;
#endif
  }

  int reset(std::size_t index, const char* reason) {
#ifndef _WIN32
    (void)index;
    (void)reason;
    return 0;
#else
    std::lock_guard<std::mutex> lock(mutex_);
    if (index >= targets_.size() || !targets_[index]) return 0;
    if (client_ && update_) update_(client_, targets_[index], XusbReport{});
    destroyTargetLocked(index);
    std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=target-reset"
              << " index=" << index
              << " reason=" << (reason ? reason : "unknown")
              << "\n";
    return 1;
#endif
  }

 private:
#ifdef _WIN32
  using VigemClient = void;
  using VigemTarget = void;
  using VigemAllocFn = VigemClient* (*)();
  using VigemFreeFn = void (*)(VigemClient*);
  using VigemConnectFn = std::uint32_t (*)(VigemClient*);
  using VigemDisconnectFn = void (*)(VigemClient*);
  using VigemTargetAllocFn = VigemTarget* (*)();
  using VigemTargetFreeFn = void (*)(VigemTarget*);
  using VigemTargetAddFn = std::uint32_t (*)(VigemClient*, VigemTarget*);
  using VigemTargetRemoveFn = std::uint32_t (*)(VigemClient*, VigemTarget*);
  using VigemX360UpdateFn = std::uint32_t (*)(VigemClient*, VigemTarget*, XusbReport);
  using VigemX360NotificationFn = void (CALLBACK *)(VigemClient*, VigemTarget*, UCHAR, UCHAR, UCHAR, void*);
  using VigemX360RegisterNotificationFn = std::uint32_t (*)(VigemClient*, VigemTarget*, VigemX360NotificationFn, void*);
  using VigemX360UnregisterNotificationFn = void (*)(VigemTarget*);

  static void CALLBACK x360Notification(VigemClient*,
                                        VigemTarget*,
                                        UCHAR largeMotor,
                                        UCHAR smallMotor,
                                        UCHAR ledNumber,
                                        void* userData) {
    if (!userData) return;
    const std::size_t index = *static_cast<std::size_t*>(userData);
    queueGamepadRumbleEvent(index,
                            static_cast<std::uint8_t>(largeMotor),
                            static_cast<std::uint8_t>(smallMotor),
                            static_cast<std::uint8_t>(ledNumber));
  }

  template <typename T>
  bool loadProc(T& target, const char* name) {
    target = reinterpret_cast<T>(GetProcAddress(module_, name));
    if (!target) {
      std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=unavailable"
                << " reason=missing-symbol"
                << " symbol=" << name
                << "\n";
      return false;
    }
    return true;
  }

  HMODULE loadVigemModuleLocked() {
    const std::array<std::string, 2> baseNames{{"ViGEmClient.dll", "vigemclient.dll"}};
    for (const auto& name : baseNames) {
      if (HMODULE module = LoadLibraryA(name.c_str())) {
        modulePath_ = name;
        return module;
      }
    }

    char exePath[MAX_PATH]{};
    const DWORD len = GetModuleFileNameA(nullptr, exePath, static_cast<DWORD>(sizeof(exePath)));
    if (len > 0 && len < static_cast<DWORD>(sizeof(exePath))) {
      const std::filesystem::path exeDir = std::filesystem::path(exePath).parent_path();
      for (const auto& name : baseNames) {
        const std::string candidate = (exeDir / name).string();
        if (HMODULE module = LoadLibraryA(candidate.c_str())) {
          modulePath_ = candidate;
          return module;
        }
      }
    }
    return nullptr;
  }

  void scheduleRetryLocked(const char* reason) {
    ready_ = false;
    failureCount_ += 1;
    const std::uint32_t retrySeconds = std::min<std::uint32_t>(30, 2u << std::min<std::uint32_t>(failureCount_, 4));
    nextRetryAt_ = std::chrono::steady_clock::now() + std::chrono::seconds(retrySeconds);
    std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=unavailable"
              << " reason=" << (reason ? reason : "unknown")
              << " failures=" << failureCount_
              << " retryMs=" << (retrySeconds * 1000)
              << "\n";
  }

  bool ensureReadyLocked() {
    if (ready_) return true;
    const auto now = std::chrono::steady_clock::now();
    if (tried_ && now < nextRetryAt_) return false;
    tried_ = true;

    module_ = loadVigemModuleLocked();
    if (!module_) {
      scheduleRetryLocked("load-library");
      return false;
    }

    if (!loadProc(alloc_, "vigem_alloc") ||
        !loadProc(freeClient_, "vigem_free") ||
        !loadProc(connect_, "vigem_connect") ||
        !loadProc(disconnect_, "vigem_disconnect") ||
        !loadProc(targetAlloc_, "vigem_target_x360_alloc") ||
        !loadProc(targetFree_, "vigem_target_free") ||
        !loadProc(targetAdd_, "vigem_target_add") ||
        !loadProc(targetRemove_, "vigem_target_remove") ||
        !loadProc(update_, "vigem_target_x360_update")) {
      FreeLibrary(module_);
      module_ = nullptr;
      scheduleRetryLocked("missing-symbol");
      return false;
    }
    registerNotification_ = reinterpret_cast<VigemX360RegisterNotificationFn>(
      GetProcAddress(module_, "vigem_target_x360_register_notification"));
    unregisterNotification_ = reinterpret_cast<VigemX360UnregisterNotificationFn>(
      GetProcAddress(module_, "vigem_target_x360_unregister_notification"));

    client_ = alloc_();
    if (!client_) {
      FreeLibrary(module_);
      module_ = nullptr;
      scheduleRetryLocked("alloc-failed");
      return false;
    }

    const std::uint32_t err = connect_(client_);
    if (!vigemSuccess(err)) {
      std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=connect-failed"
                << " error=0x" << std::hex << err << std::dec
                << "\n";
      freeClient_(client_);
      client_ = nullptr;
      FreeLibrary(module_);
      module_ = nullptr;
      scheduleRetryLocked("connect-failed");
      return false;
    }

    ready_ = true;
    failureCount_ = 0;
    nextRetryAt_ = {};
    std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=ready"
              << " dll=\"" << modulePath_ << "\""
              << "\n";
    return true;
  }

  bool ensureTargetLocked(std::size_t index) {
    if (targets_[index]) return true;
    targets_[index] = targetAlloc_();
    if (!targets_[index]) {
      std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=target-alloc-failed"
                << " index=" << index
                << "\n";
      return false;
    }
    const std::uint32_t err = targetAdd_(client_, targets_[index]);
    if (!vigemSuccess(err)) {
      std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=target-add-failed"
                << " index=" << index
                << " error=0x" << std::hex << err << std::dec
                << "\n";
      targetFree_(targets_[index]);
      targets_[index] = nullptr;
      return false;
    }
    targetIndices_[index] = index;
    if (registerNotification_) {
      const std::uint32_t notifyErr = registerNotification_(client_,
                                                            targets_[index],
                                                            &OptionalVigemXinputBackend::x360Notification,
                                                            &targetIndices_[index]);
      if (!vigemSuccess(notifyErr)) {
        std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=rumble-register-failed"
                  << " index=" << index
                  << " error=0x" << std::hex << notifyErr << std::dec
                  << "\n";
      } else {
        std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=rumble-ready"
                  << " index=" << index
                  << "\n";
      }
    }
    std::cerr << "SNINPUT_GAMEPAD_BACKEND mode=virtual-xinput status=target-ready"
              << " index=" << index
              << "\n";
    return true;
  }

  void destroyTargetLocked(std::size_t index) {
    if (!targets_[index]) return;
    if (unregisterNotification_) unregisterNotification_(targets_[index]);
    if (client_ && targetRemove_) targetRemove_(client_, targets_[index]);
    if (targetFree_) targetFree_(targets_[index]);
    targets_[index] = nullptr;
  }

  std::mutex mutex_;
  bool tried_ = false;
  bool ready_ = false;
  std::uint32_t failureCount_ = 0;
  std::chrono::steady_clock::time_point nextRetryAt_{};
  HMODULE module_ = nullptr;
  std::string modulePath_;
  VigemClient* client_ = nullptr;
  std::array<VigemTarget*, 4> targets_{};
  VigemAllocFn alloc_ = nullptr;
  VigemFreeFn freeClient_ = nullptr;
  VigemConnectFn connect_ = nullptr;
  VigemDisconnectFn disconnect_ = nullptr;
  VigemTargetAllocFn targetAlloc_ = nullptr;
  VigemTargetFreeFn targetFree_ = nullptr;
  VigemTargetAddFn targetAdd_ = nullptr;
  VigemTargetRemoveFn targetRemove_ = nullptr;
  VigemX360UpdateFn update_ = nullptr;
  VigemX360RegisterNotificationFn registerNotification_ = nullptr;
  VigemX360UnregisterNotificationFn unregisterNotification_ = nullptr;
  std::array<std::size_t, 4> targetIndices_{{0, 1, 2, 3}};
#endif
};

OptionalVigemXinputBackend& virtualGamepadBackend() {
  static OptionalVigemXinputBackend backend;
  return backend;
}

VirtualGamepadUpdateResult tryUpdateVirtualGamepad(const GamepadInputState& state) {
  return virtualGamepadBackend().update(state);
}

int resetVirtualGamepadSlot(std::size_t index, const char* reason) {
  return virtualGamepadBackend().reset(index, reason);
}

int resetAllGamepadSlots(const char* reason) {
  int released = 0;
  for (std::size_t index = 0; index < gGamepadFallbackStates.size(); ++index) {
    released += releaseGamepadFallbackState(index);
    released += resetVirtualGamepadSlot(index, reason);
  }
  clearGamepadWatchdogAndIdentityState();
  if (released > 0) {
    std::cerr << "SNINPUT_GAMEPAD_RESET reason=" << (reason ? reason : "unknown")
              << " released=" << released
              << "\n";
  }
  return released;
}

int releaseStaleGamepadSlotsIfNeeded(const char* stage) {
  const auto kGamepadWatchdogTimeout = std::chrono::milliseconds(gUltraLowLatency ? 300 : 1800);
  const std::vector<GamepadStaleSlot> staleSlots = takeStaleGamepadSlots(kGamepadWatchdogTimeout);
  int released = 0;
  for (const GamepadStaleSlot& slot : staleSlots) {
    const int releasedFallback = releaseGamepadFallbackState(slot.index);
    const int releasedVirtual = resetVirtualGamepadSlot(slot.index, "gamepad-watchdog");
    released += releasedFallback + releasedVirtual;
    std::cerr << "SNINPUT_GAMEPAD_WATCHDOG stage=" << (stage ? stage : "unknown")
              << " index=" << slot.index
              << " controllerKey=" << slot.controllerKey
              << " name=\"" << slot.name << "\""
              << " staleMs=" << std::fixed << std::setprecision(0) << slot.staleMs
              << " fallbackReleased=" << releasedFallback
              << " virtualReleased=" << releasedVirtual
              << " action=release"
              << "\n";
  }
  return released;
}

int handleGamepadStatePayload(const std::string& json) {
  const GamepadInputState state = gamepadStateFromJson(json);
  observeGamepadWatchdogState(state);
  const GamepadSlotIdentityTransition slotTransition = updateGamepadSlotIdentity(state);

  if (slotTransition.replaced) {
    const int releasedFallback = releaseGamepadFallbackState(state.index);
    const int releasedVirtual = resetVirtualGamepadSlot(state.index, "controller-key-change");
    std::cerr << "SNINPUT_GAMEPAD_SLOT action=replace"
              << " index=" << state.index
              << " previousKey=" << slotTransition.previousKey
              << " key=" << state.controllerKey
              << " previousName=\"" << slotTransition.previousName << "\""
              << " name=\"" << state.name << "\""
              << " fallbackReleased=" << releasedFallback
              << " virtualReleased=" << releasedVirtual
              << "\n";
  } else if (slotTransition.disconnected) {
    std::cerr << "SNINPUT_GAMEPAD_SLOT action=disconnect"
              << " index=" << state.index
              << " previousKey=" << slotTransition.previousKey
              << " previousName=\"" << slotTransition.previousName << "\""
              << "\n";
  }

  if (gamepadBackendDisabled(state)) {
    const int releasedFallback = releaseGamepadFallbackState(state.index);
    const int releasedVirtual = resetVirtualGamepadSlot(state.index, "backend-disabled");
    if (releasedFallback > 0 || releasedVirtual > 0) {
      std::cerr << "SNINPUT_GAMEPAD index=" << state.index
                << " connected=" << (state.connected ? "yes" : "no")
                << " controllerKey=" << state.controllerKey
                << " mode=disabled"
                << " fallbackReleased=" << releasedFallback
                << " virtualReleased=" << releasedVirtual
                << "\n";
    }
    return 0;
  }

  if (wantsVirtualGamepadBackend(state)) {
    const VirtualGamepadUpdateResult virtualResult = tryUpdateVirtualGamepad(state);
    if (virtualResult.handled) {
      const int releasedFallback = releaseGamepadFallbackState(state.index);
      static auto lastVirtualGamepadLog = std::chrono::steady_clock::time_point{};
      const auto now = std::chrono::steady_clock::now();
      if (virtualResult.applied > 0 || releasedFallback > 0 ||
          now - lastVirtualGamepadLog > std::chrono::milliseconds(500)) {
        lastVirtualGamepadLog = now;
        std::cerr << "SNINPUT_GAMEPAD index=" << state.index
                  << " connected=" << (state.connected ? "yes" : "no")
                  << " name=\"" << state.name << "\""
                  << " controllerKey=" << state.controllerKey
                  << " mode=" << virtualResult.mode
                  << " preferredBackend=" << state.preferredBackend
                  << " buttons=" << state.buttons
                  << " lx=" << state.lx
                  << " ly=" << state.ly
                  << " rx=" << state.rx
                  << " ry=" << state.ry
                  << " lt=" << state.lt
                  << " rt=" << state.rt
                  << " fallbackReleased=" << releasedFallback
                  << " applied=" << virtualResult.applied
                  << "\n";
      }
      recordInputHealth(InputHealthKind::Key, true);
      return virtualResult.applied > 0 || state.connected ? 1 : 0;
    }
  }

  std::uint32_t nextKeyMask = 0;
  if (state.connected) {
    if (state.ly > 0.45 || gamepadButton(state.buttons, kRemoteGamepadDpadUp)) nextKeyMask |= kGamepadKeyW;
    if (state.ly < -0.45 || gamepadButton(state.buttons, kRemoteGamepadDpadDown)) nextKeyMask |= kGamepadKeyS;
    if (state.lx < -0.45 || gamepadButton(state.buttons, kRemoteGamepadDpadLeft)) nextKeyMask |= kGamepadKeyA;
    if (state.lx > 0.45 || gamepadButton(state.buttons, kRemoteGamepadDpadRight)) nextKeyMask |= kGamepadKeyD;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonA)) nextKeyMask |= kGamepadKeySpace;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonB)) nextKeyMask |= kGamepadKeyEscape;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonX)) nextKeyMask |= kGamepadKeyE;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonY)) nextKeyMask |= kGamepadKeyR;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonLeftShoulder)) nextKeyMask |= kGamepadKeyQ;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonRightShoulder)) nextKeyMask |= kGamepadKeyF;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonMenu)) nextKeyMask |= kGamepadKeyEnter;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonOptions)) nextKeyMask |= kGamepadKeyTab;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonLeftThumbstick)) nextKeyMask |= kGamepadKeyShift;
    if (gamepadButton(state.buttons, kRemoteGamepadButtonRightThumbstick)) nextKeyMask |= kGamepadKeyControl;
  }

  std::uint32_t nextMouseMask = 0;
  if (state.connected && (state.rt >= 0.5 || gamepadButton(state.buttons, kRemoteGamepadRightTriggerPressed))) {
    nextMouseMask |= 1u << 0;
  }
  if (state.connected && (state.lt >= 0.5 || gamepadButton(state.buttons, kRemoteGamepadLeftTriggerPressed))) {
    nextMouseMask |= 1u << 1;
  }

  GamepadFallbackState previous;
  {
    std::lock_guard<std::mutex> lock(gGamepadFallbackMutex);
    previous = gGamepadFallbackStates[state.index];
    gGamepadFallbackStates[state.index] = {state.connected, nextKeyMask, nextMouseMask};
  }

  int applied = 0;
  const std::uint32_t changedKeys = previous.keyMask ^ nextKeyMask;
  for (const auto& binding : gamepadFallbackKeyBindings()) {
    if ((changedKeys & binding.bit) == 0) continue;
    if (sendVirtualKey(binding.virtualKey, (nextKeyMask & binding.bit) != 0)) applied += 1;
  }

  const std::uint32_t changedMouse = previous.mouseMask ^ nextMouseMask;
  if ((changedMouse & (1u << 0)) != 0 && sendMouseButton(0, (nextMouseMask & (1u << 0)) != 0)) {
    applied += 1;
  }
  if ((changedMouse & (1u << 1)) != 0 && sendMouseButton(1, (nextMouseMask & (1u << 1)) != 0)) {
    applied += 1;
  }

  bool aimMoved = false;
  if (state.connected && (std::abs(state.rx) > 0.12 || std::abs(state.ry) > 0.12)) {
    const RelativePointerApplyResult aim = movePointerRelative(state.rx * 18.0, -state.ry * 18.0);
    aimMoved = aim.moved;
    if (aimMoved) applied += 1;
  }

  static auto lastGamepadLog = std::chrono::steady_clock::time_point{};
  const auto now = std::chrono::steady_clock::now();
  const bool important = previous.connected != state.connected || changedKeys != 0 || changedMouse != 0;
  if (important || now - lastGamepadLog > std::chrono::milliseconds(500)) {
    lastGamepadLog = now;
    std::cerr << "SNINPUT_GAMEPAD index=" << state.index
              << " connected=" << (state.connected ? "yes" : "no")
              << " name=\"" << state.name << "\""
              << " controllerKey=" << state.controllerKey
              << " mode=fallback-keyboard-mouse"
              << " preferredBackend=" << state.preferredBackend
              << " buttons=" << state.buttons
              << " keyMask=" << nextKeyMask
              << " mouseMask=" << nextMouseMask
              << " lx=" << state.lx
              << " ly=" << state.ly
              << " rx=" << state.rx
              << " ry=" << state.ry
              << " lt=" << state.lt
              << " rt=" << state.rt
              << " aimMoved=" << (aimMoved ? "yes" : "no")
              << " applied=" << applied
              << "\n";
  }

  recordInputHealth(InputHealthKind::Key, true);
  return applied > 0 || state.connected ? 1 : 0;
}

void setClipboardText(const std::string& text) {
  const std::wstring wide = utf8ToWide(text);
  const SIZE_T bytes = (wide.size() + 1) * sizeof(wchar_t);
  HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes);
  if (!memory) return;

  void* target = GlobalLock(memory);
  if (!target) {
    GlobalFree(memory);
    return;
  }
  std::memcpy(target, wide.c_str(), bytes);
  GlobalUnlock(memory);

  if (!OpenClipboard(nullptr)) {
    GlobalFree(memory);
    return;
  }
  EmptyClipboard();
  if (!SetClipboardData(CF_UNICODETEXT, memory)) {
    GlobalFree(memory);
  }
  CloseClipboard();
}

void handleModifierState(int keyCode, int modifiers) {
  constexpr int shiftMask = 1 << 17;
  constexpr int controlMask = 1 << 18;
  constexpr int optionMask = 1 << 19;
  constexpr int commandMask = 1 << 20;

  const KeyInjection key = keyInjectionFromMac(keyCode, {});
  bool down = false;
  if (keyCode == 56 || keyCode == 60) down = (modifiers & shiftMask) != 0;
  if (keyCode == 58 || keyCode == 61) down = (modifiers & optionMask) != 0;
  if (keyCode == 59 || keyCode == 62) down = (modifiers & controlMask) != 0;
  if (keyCode == 54 || keyCode == 55) down = (modifiers & commandMask) != 0;
  sendKeyInjection(key, down);
}

void handleStreamStatsPayload(const std::string& json) {
  StreamFeedbackSnapshot feedback;
  feedback.source = jsonStringValue(json, "source", "network");
  feedback.packets = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "packets")));
  feedback.dropped = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "dropped")));
  feedback.totalDropped = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "totalDropped")));
  feedback.jitterMs = jsonDoubleValue(json, "jitterMs");
  feedback.avgAgeMs = jsonDoubleValue(json, "avgAgeMs", -1.0);
  feedback.maxAgeMs = jsonDoubleValue(json, "maxAgeMs", -1.0);
  feedback.rttMs = jsonDoubleValue(json, "rttMs", -1.0);
  feedback.rttMaxMs = jsonDoubleValue(json, "rttMaxMs", -1.0);
  feedback.rttSmoothedMs = jsonDoubleValue(json, "rttSmoothedMs", -1.0);
  feedback.lossPercent = jsonDoubleValue(json, "lossPercent", 0.0);
  feedback.decodeSamples = jsonUint64Value(json, "decodeSamples");
  feedback.decodeOverBudget = jsonUint64Value(json, "decodeOverBudget");
  feedback.decodeAvgMs = jsonDoubleValue(json, "decodeAvgMs", -1.0);
  feedback.decodeMaxMs = jsonDoubleValue(json, "decodeMaxMs", -1.0);
  feedback.latencyDropped = jsonUint64Value(json, "latencyDropped");
  feedback.totalLatencyDropped = jsonUint64Value(json, "totalLatencyDropped");
  feedback.keyframeWaitDropped = jsonUint64Value(json, "keyframeWaitDropped");
  feedback.latencyKeyframeRequests = jsonUint64Value(json, "latencyKeyframeRequests");
  feedback.latencyKeyframeSuppressed = jsonUint64Value(json, "latencyKeyframeSuppressed");
  feedback.latencyLateMaxMs = jsonDoubleValue(json, "latencyLateMaxMs", -1.0);
  feedback.rendered = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "rendered")));
  feedback.renderQueueDepth = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "queueDepth")));
  feedback.renderDroppedQueue = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "droppedQueue")));
  feedback.renderDroppedLate = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "droppedLate")));
	  feedback.renderCoalesced = jsonUint64Value(json, "coalesced");
	  feedback.renderHeld = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "held")));
	  feedback.renderPacingReset = static_cast<std::uint64_t>(std::max(0, jsonIntValue(json, "pacingReset")));
  feedback.renderQueuePressureReset = jsonUint64Value(json, "queuePressureReset");
	  feedback.renderTargetDelayMs = jsonDoubleValue(json, "targetDelayMs", -1.0);
  feedback.renderAdaptiveDelayMs = jsonDoubleValue(json, "adaptiveDelayMs", -1.0);
  feedback.renderAdaptiveUp = jsonUint64Value(json, "adaptiveUp");
  feedback.renderAdaptiveDown = jsonUint64Value(json, "adaptiveDown");
  feedback.renderAvgAgeMs = jsonDoubleValue(json, "avgRenderAgeMs", -1.0);
  feedback.renderMaxAgeMs = jsonDoubleValue(json, "maxRenderAgeMs", -1.0);
  feedback.renderAvgPresentLateMs = jsonDoubleValue(json, "avgPresentLateMs", -1.0);
  feedback.renderMaxPresentLateMs = jsonDoubleValue(json, "maxPresentLateMs", -1.0);

  const bool hasRttSample = feedback.rttMs >= 0.0 || feedback.rttMaxMs >= 0.0 || feedback.rttSmoothedMs >= 0.0;
  const bool hasLossSample = feedback.lossPercent > 0.0 || feedback.dropped > 0 || feedback.totalDropped > 0;
  const bool hasNetworkSample = feedback.packets > 0 || hasLossSample || hasRttSample;
  const bool hasDecodeSample = feedback.decodeSamples > 0 || feedback.decodeOverBudget > 0 ||
                               feedback.decodeAvgMs >= 0.0 || feedback.decodeMaxMs >= 0.0;
  const bool hasLatencyDropSample = feedback.latencyDropped > 0 ||
                                    feedback.keyframeWaitDropped > 0 ||
                                    feedback.latencyKeyframeRequests > 0 ||
                                    feedback.latencyKeyframeSuppressed > 0 ||
                                    feedback.latencyLateMaxMs >= 0.0;
	  const bool hasRenderSample = feedback.source == "render" || feedback.rendered > 0 ||
	                               feedback.renderDroppedQueue > 0 || feedback.renderDroppedLate > 0 ||
	                               feedback.renderCoalesced > 0 || feedback.renderQueuePressureReset > 0;

  const bool networkSevere = feedback.dropped > 0 ||
                             feedback.lossPercent >= 4.0 ||
                             feedback.rttMs > 180.0 ||
                             feedback.rttMaxMs > 260.0 ||
                             feedback.jitterMs > 35.0 ||
                             feedback.avgAgeMs > 180.0 || feedback.maxAgeMs > 260.0;
  const bool networkCongested = feedback.lossPercent >= 1.0 ||
                                feedback.rttMs > 90.0 ||
                                feedback.rttMaxMs > 160.0 ||
                                feedback.jitterMs > 16.0 ||
                                feedback.avgAgeMs > 90.0 || feedback.maxAgeMs > 150.0;
  const bool networkClear = hasNetworkSample &&
                            feedback.dropped == 0 &&
                            feedback.lossPercent < 0.5 &&
                            (feedback.rttMs < 0.0 || feedback.rttMs < 65.0) &&
                            (feedback.rttMaxMs < 0.0 || feedback.rttMaxMs < 120.0) &&
                            feedback.jitterMs < 8.0 &&
                            (feedback.avgAgeMs < 0.0 || feedback.avgAgeMs < 70.0) &&
                            (feedback.maxAgeMs < 0.0 || feedback.maxAgeMs < 120.0);

  const bool decodeSevere = hasDecodeSample &&
                            (feedback.decodeOverBudget >= 3 ||
                             feedback.decodeAvgMs > 12.0 ||
                             feedback.decodeMaxMs > 35.0);
  const bool decodeCongested = hasDecodeSample &&
                               (feedback.decodeOverBudget > 0 ||
                                feedback.decodeAvgMs > 6.0 ||
                                feedback.decodeMaxMs > 18.0);
  const bool decodeClear = hasDecodeSample &&
                           feedback.decodeOverBudget == 0 &&
                           (feedback.decodeAvgMs < 0.0 || feedback.decodeAvgMs < 3.5) &&
                           (feedback.decodeMaxMs < 0.0 || feedback.decodeMaxMs < 10.0);
  const bool latencyDropSevere = feedback.latencyDropped >= 3 ||
                                 feedback.keyframeWaitDropped >= 3 ||
                                 feedback.latencyLateMaxMs > 180.0;
  const bool latencyDropCongested = feedback.latencyDropped > 0 ||
                                    feedback.keyframeWaitDropped > 0 ||
                                    feedback.latencyLateMaxMs > 120.0;
  const bool latencyDropClear = hasLatencyDropSample &&
                                feedback.latencyDropped == 0 &&
                                feedback.keyframeWaitDropped == 0 &&
                                (feedback.latencyLateMaxMs < 0.0 || feedback.latencyLateMaxMs < 80.0);

  const bool renderSevere = hasRenderSample &&
	                            (feedback.renderDroppedQueue > 0 ||
	                             feedback.renderDroppedLate > 0 ||
	                             feedback.renderCoalesced >= 4 ||
	                             feedback.renderQueueDepth >= 5 ||
	                             feedback.renderPacingReset > 2 ||
                             feedback.renderQueuePressureReset > 1 ||
	                             feedback.renderAdaptiveDelayMs > 20.0 ||
                             feedback.renderAvgPresentLateMs > 18.0 ||
                             feedback.renderMaxPresentLateMs > 35.0 ||
                             feedback.renderMaxAgeMs > 100.0);
  const bool renderCongested = hasRenderSample &&
	                               (feedback.renderQueueDepth >= 3 ||
		                                feedback.renderCoalesced > 0 ||
		                                feedback.renderPacingReset > 0 ||
                                    feedback.renderQueuePressureReset > 0 ||
	                                feedback.renderAdaptiveDelayMs > 10.0 ||
                                feedback.renderAvgPresentLateMs > 10.0 ||
                                feedback.renderMaxPresentLateMs > 22.0 ||
                                feedback.renderMaxAgeMs > 70.0);
  const bool renderClear = hasRenderSample &&
                           feedback.rendered > 0 &&
	                           feedback.renderDroppedQueue == 0 &&
	                           feedback.renderDroppedLate == 0 &&
	                           feedback.renderCoalesced == 0 &&
		                           feedback.renderQueueDepth <= 2 &&
	                           feedback.renderPacingReset == 0 &&
                           feedback.renderQueuePressureReset == 0 &&
	                           (feedback.renderAdaptiveDelayMs < 0.0 || feedback.renderAdaptiveDelayMs < 8.0) &&
                           (feedback.renderAvgPresentLateMs < 0.0 || feedback.renderAvgPresentLateMs < 8.0) &&
                           (feedback.renderMaxPresentLateMs < 0.0 || feedback.renderMaxPresentLateMs < 16.0);

  if (networkSevere || decodeSevere || latencyDropSevere || renderSevere) {
    feedback.pressure = 2;
  } else if (networkCongested || decodeCongested || latencyDropCongested || renderCongested) {
    feedback.pressure = 1;
  } else if ((networkClear &&
              (!hasDecodeSample || decodeClear) &&
              (!hasLatencyDropSample || latencyDropClear) &&
              (!hasRenderSample || renderClear)) ||
             (!hasNetworkSample &&
              decodeClear &&
              (!hasLatencyDropSample || latencyDropClear) &&
              (!hasRenderSample || renderClear)) ||
             (!hasNetworkSample &&
              !hasDecodeSample &&
              latencyDropClear &&
              (!hasRenderSample || renderClear)) ||
             (!hasNetworkSample && !hasDecodeSample && !hasLatencyDropSample && renderClear)) {
    feedback.pressure = -1;
  }

  {
    std::lock_guard<std::mutex> lock(gStreamFeedbackMutex);
    feedback.sequence = gStreamFeedback.sequence + 1;
    gStreamFeedback = feedback;
  }

  std::cerr << "SNFEEDBACK source=" << feedback.source
            << " pressure=" << pressureLabel(feedback.pressure)
            << " packets=" << feedback.packets
            << " dropped=" << feedback.dropped
            << " totalDropped=" << feedback.totalDropped
            << " lossPercent=" << feedback.lossPercent
            << " rttMs=" << feedback.rttMs
            << " rttMaxMs=" << feedback.rttMaxMs
            << " jitterMs=" << feedback.jitterMs
            << " avgAgeMs=" << feedback.avgAgeMs
            << " maxAgeMs=" << feedback.maxAgeMs;
  if (hasDecodeSample) {
    std::cerr << " decodeAvgMs=" << feedback.decodeAvgMs
              << " decodeMaxMs=" << feedback.decodeMaxMs
              << " decodeSamples=" << feedback.decodeSamples
              << " decodeOverBudget=" << feedback.decodeOverBudget;
  }
  if (hasLatencyDropSample) {
    std::cerr << " latencyDropped=" << feedback.latencyDropped
              << " totalLatencyDropped=" << feedback.totalLatencyDropped
              << " keyframeWaitDropped=" << feedback.keyframeWaitDropped
              << " latencyKeyframeReq=" << feedback.latencyKeyframeRequests
              << " latencyKeyframeSuppress=" << feedback.latencyKeyframeSuppressed
              << " latencyLateMaxMs=" << feedback.latencyLateMaxMs;
  }
  if (hasRenderSample) {
    std::cerr << " rendered=" << feedback.rendered
	              << " renderQueue=" << feedback.renderQueueDepth
	              << " renderDropQ=" << feedback.renderDroppedQueue
		              << " renderDropLate=" << feedback.renderDroppedLate
		              << " renderCoalesced=" << feedback.renderCoalesced
		              << " renderReset=" << feedback.renderPacingReset
                  << " renderQueueReset=" << feedback.renderQueuePressureReset
	              << " renderAdaptiveDelayMs=" << feedback.renderAdaptiveDelayMs
              << " renderAdaptiveUp=" << feedback.renderAdaptiveUp
              << " renderAdaptiveDown=" << feedback.renderAdaptiveDown
              << " renderAvgLateMs=" << feedback.renderAvgPresentLateMs
              << " renderMaxLateMs=" << feedback.renderMaxPresentLateMs
              << " renderMaxAgeMs=" << feedback.renderMaxAgeMs;
  }
  std::cerr << "\n";
}

void handleUdpRepairStatsPayload(const std::string& json) {
  UdpRepairFeedbackSnapshot feedback;
  feedback.clientSequence = jsonUint64Value(json, "sequence");
  const double deliveryBytes = jsonDoubleValue(json, "deliveredBytes", -1.0);
  const double deliveryWindowMs = jsonDoubleValue(json, "deliveryWindowMs", -1.0);
  if (std::isfinite(deliveryBytes) && deliveryBytes >= 0 && deliveryBytes <= 1024.0 * 1024 * 1024 &&
      std::isfinite(deliveryWindowMs) && deliveryWindowMs >= 500 && deliveryWindowMs <= 10000) {
    feedback.deliveredBps = deliveryBytes * 8000.0 / deliveryWindowMs;
  }
  feedback.datagrams = jsonUint64Value(json, "datagrams");
  feedback.fragments = jsonUint64Value(json, "fragments");
  feedback.retransmitFragments = jsonUint64Value(json, "retransmitFragments");
  feedback.completed = jsonUint64Value(json, "completed");
  feedback.retransmitCompleted = jsonUint64Value(json, "retransmitCompleted");
  feedback.droppedAssemblies = jsonUint64Value(json, "droppedAssemblies");
  feedback.malformed = jsonUint64Value(json, "malformed");
  feedback.authRejected = jsonUint64Value(json, "authRejected");
  feedback.replayRejected = jsonUint64Value(json, "replayRejected");
  feedback.peerRejected = jsonUint64Value(json, "peerRejected");
  feedback.rekeyGrace = jsonUint64Value(json, "rekeyGrace");
  feedback.rekeyGraceCompleted = jsonUint64Value(json, "rekeyGraceCompleted");
  feedback.epochResetAssemblies = jsonUint64Value(json, "epochResetAssemblies");
  feedback.duplicateFragments = jsonUint64Value(json, "duplicateFragments");
  feedback.nackPackets = jsonUint64Value(json, "nackPackets");
  feedback.nackPending = jsonUint64Value(json, "nackPending");
  feedback.nackSent = jsonUint64Value(json, "nackSent");
  feedback.nackRecovered = jsonUint64Value(json, "nackRecovered");
  feedback.nackTimedOut = jsonUint64Value(json, "nackTimedOut");
  feedback.lossPercent = jsonDoubleValue(json, "lossPercent", 0.0);
  feedback.rttMs = jsonDoubleValue(json, "rttMs", -1.0);
  feedback.rttMaxMs = jsonDoubleValue(json, "rttMaxMs", -1.0);
  feedback.rttSmoothedMs = jsonDoubleValue(json, "rttSmoothedMs", -1.0);
  feedback.jitterPending = jsonUint64Value(json, "jitterPending");
  feedback.jitterReleased = jsonUint64Value(json, "jitterReleased");
  feedback.jitterHeld = jsonUint64Value(json, "jitterHeld");
  feedback.jitterSkipped = jsonUint64Value(json, "jitterSkipped");
  feedback.jitterLate = jsonUint64Value(json, "jitterLate");
  feedback.jitterDup = jsonUint64Value(json, "jitterDup");
  feedback.jitterKeyframeReset = jsonUint64Value(json, "jitterKeyframeReset");
  feedback.jitterGenerationReset = jsonUint64Value(json, "jitterGenerationReset");
  feedback.jitterEpochStaleDrop = jsonUint64Value(json, "jitterEpochStaleDrop");
  feedback.jitterEpochGraceRelease = jsonUint64Value(json, "jitterEpochGraceRelease");
  feedback.decoded = jsonUint64Value(json, "decoded");
  feedback.decodeErrors = jsonUint64Value(json, "decodeErrors");
  feedback.videoSequence = jsonUint64Value(json, "videoSequence");

  const bool severe = feedback.nackTimedOut > 0 ||
                      feedback.lossPercent >= 4.0 ||
                      feedback.rttMs > 180.0 ||
                      feedback.rttMaxMs > 260.0 ||
                      feedback.jitterSkipped > 0 ||
                      feedback.malformed > 0 ||
                      feedback.authRejected > 0 ||
                      feedback.replayRejected > 0 ||
                      feedback.jitterKeyframeReset > 0 ||
                      feedback.nackPending >= 8;
  const bool congested = feedback.nackSent >= 3 ||
                         feedback.lossPercent >= 1.0 ||
                         feedback.rttMs > 90.0 ||
                         feedback.rttMaxMs > 160.0 ||
                         feedback.nackPending > 0 ||
                         feedback.retransmitCompleted > 0 ||
                         feedback.retransmitFragments > 0 ||
                         feedback.jitterLate > 0 ||
                         feedback.jitterHeld >= 30;
  const bool clear = feedback.datagrams > 0 &&
                     feedback.nackSent == 0 &&
                     feedback.nackPending == 0 &&
                     feedback.nackTimedOut == 0 &&
                     feedback.jitterSkipped == 0 &&
                     feedback.malformed == 0 &&
                     feedback.authRejected == 0 &&
                     feedback.replayRejected == 0;
  if (severe) {
    feedback.pressure = 2;
  } else if (congested) {
    feedback.pressure = 1;
  } else if (clear) {
    feedback.pressure = -1;
  }

  {
    std::lock_guard<std::mutex> lock(gUdpRepairFeedbackMutex);
    if (feedback.clientSequence != 0 && feedback.clientSequence <= gUdpRepairFeedback.clientSequence) return;
    feedback.sequence = gUdpRepairFeedback.sequence + 1;
    gUdpRepairFeedback = feedback;
  }

  std::cerr << "SNUDP_REPAIR pressure=" << pressureLabel(feedback.pressure)
            << " clientSequence=" << feedback.clientSequence
            << " nackSent=" << feedback.nackSent
	            << " nackRecovered=" << feedback.nackRecovered
	            << " nackTimedOut=" << feedback.nackTimedOut
	            << " nackPending=" << feedback.nackPending
            << " lossPercent=" << feedback.lossPercent
            << " rttMs=" << feedback.rttMs
            << " rttMaxMs=" << feedback.rttMaxMs
	            << " retransmitCompleted=" << feedback.retransmitCompleted
            << " jitterSkipped=" << feedback.jitterSkipped
            << " jitterHeld=" << feedback.jitterHeld
            << " jitterGenerationReset=" << feedback.jitterGenerationReset
            << " malformed=" << feedback.malformed
            << " authRejected=" << feedback.authRejected
            << " replayRejected=" << feedback.replayRejected
            << " peerRejected=" << feedback.peerRejected
            << " rekeyGrace=" << feedback.rekeyGrace
            << " rekeyGraceCompleted=" << feedback.rekeyGraceCompleted
            << " epochResetAssemblies=" << feedback.epochResetAssemblies
            << " jitterEpochStaleDrop=" << feedback.jitterEpochStaleDrop
            << " jitterEpochGraceRelease=" << feedback.jitterEpochGraceRelease
            << "\n";
}

int handleControlPayload(const std::string& json,bool allowHostShortcuts=false) {
  const std::string type = jsonStringValue(json, "type");
  const bool remoteInputEvent = type == "host-shortcut" || type == "input-batch" ||
                                type == "pointer-move" ||
                                type == "pointer-down" ||
                                type == "pointer-up" ||
                                type == "wheel" ||
                                type == "gamepad-state" ||
                                type == "key-down" ||
                                type == "key-up" ||
                                type == "modifiers" ||
                                type == "clipboard" ||
                                type == "copy" ||
                                type == "cut" ||
                                type == "paste" ||
                                type == "select-all";
  if (remoteInputEvent && !gRemoteInputAllowed.load(std::memory_order_relaxed)) {
    if (!gRemoteInputBlockedLogged.exchange(true, std::memory_order_relaxed)) {
      std::cerr << "SNINPUT_BLOCKED reason=host-permission-disabled\n";
    }
    return 0;
  }
  if (type == "input-batch") {
    const auto events = jsonObjectArrayValue(json, "events");
    int applied = 0;
    for (const auto& eventJson : events) {
      applied += handleControlPayload(eventJson,allowHostShortcuts);
    }
    return applied;
  } else if(type=="host-shortcut") {
    if(!allowHostShortcuts)return 0;
    const bool applied=sanser::applyLegacyHostShortcut(jsonStringValue(json,"action"),
      []{resetRemoteInputState("host-shortcut");resetAllGamepadSlots("host-shortcut");},
      []{std::lock_guard lock(gRemoteInputStateMutex);
        return std::none_of(gRemoteKeysDown.begin(),gRemoteKeysDown.end(),[](const auto& key){return key.down;}) &&
            std::none_of(gRemoteMouseButtonsDown.begin(),gRemoteMouseButtonsDown.end(),[](bool down){return down;});},
      []{return gRemoteInputAllowed.load(std::memory_order_relaxed);},
      [](std::uint16_t hid,bool down){
        const auto scan=sanser::desktop::windowsKey(hid);
        return sendKeyInjection(KeyInjection{0,static_cast<WORD>(scan&255),(scan&0x100)!=0,true},down);
      });
    recordInputHealth(InputHealthKind::Key,applied);return applied ? 1:0;
  } else if (type == "pointer-move") {
    const double x = jsonDoubleValue(json, "x");
    const double y = jsonDoubleValue(json, "y");
    const double dx = jsonDoubleValue(json, "dx");
    const double dy = jsonDoubleValue(json, "dy");
    const bool relative = jsonBoolValue(json, "relative");
    const bool dragging = jsonBoolValue(json, "dragging");
    const std::uint64_t buttons = jsonUint64Value(json, "buttons");
    const std::uint64_t coalesced = jsonUint64Value(json, "coalesced");
    RelativePointerApplyResult relativeResult;
    const bool moved = relative
      ? (relativeResult = movePointerRelative(dx, dy)).moved
      : movePointerNormalized(x, y);
    static auto lastMoveLog = std::chrono::steady_clock::time_point{};
    const auto now = std::chrono::steady_clock::now();
    if (now - lastMoveLog > std::chrono::milliseconds(250)) {
      lastMoveLog = now;
      const POINT target = normalizedToScreenPoint(x, y);
      POINT cursor{};
      GetCursorPos(&cursor);
      std::cerr << "SNINPUT_APPLIED pointer-move"
                << " mode=" << (relative ? "relative" : "absolute")
                << " x=" << x
                << " y=" << y
                << " dx=" << dx
                << " dy=" << dy
                << " dragging=" << (dragging ? "yes" : "no")
                << " buttons=" << buttons
                << " coalesced=" << coalesced
                << " moved=" << (moved ? "yes" : "no")
                << " sentDx=" << relativeResult.sentX
                << " sentDy=" << relativeResult.sentY
                << " residueX=" << relativeResult.residueX
                << " residueY=" << relativeResult.residueY
                << " clipped=" << (relativeResult.clipped ? "yes" : "no")
                << " target=" << target.x << "," << target.y
                << " cursor=" << cursor.x << "," << cursor.y
                << "\n";
    }
    recordInputHealth(InputHealthKind::Move, moved);
    return moved ? 1 : 0;
  } else if (type == "pointer-down" || type == "pointer-up") {
    const double x = jsonDoubleValue(json, "x");
    const double y = jsonDoubleValue(json, "y");
    const bool relative = jsonBoolValue(json, "relative");
    const std::uint64_t buttons = jsonUint64Value(json, "buttons");
    const bool moved = relative ? true : movePointerNormalized(x, y);
    const bool clicked = sendMouseButton(jsonIntValue(json, "button"), type == "pointer-down");
    const POINT target = normalizedToScreenPoint(x, y);
    POINT cursor{};
    GetCursorPos(&cursor);
    std::cerr << "SNINPUT_APPLIED " << type
              << " mode=" << (relative ? "relative" : "absolute")
              << " button=" << jsonIntValue(json, "button")
              << " buttons=" << buttons
              << " x=" << x
              << " y=" << y
              << " moved=" << (moved ? "yes" : "no")
              << " sent=" << (clicked ? "yes" : "no")
              << " target=" << target.x << "," << target.y
              << " cursor=" << cursor.x << "," << cursor.y
              << "\n";
    recordInputHealth(InputHealthKind::Button, clicked);
    return clicked ? 1 : 0;
  } else if (type == "wheel") {
    const bool relative = jsonBoolValue(json, "relative");
    const bool precise = jsonBoolValue(json, "precise");
    const bool moved = relative ? true : movePointerNormalized(jsonDoubleValue(json, "x"), jsonDoubleValue(json, "y"));
    const bool wheeled = sendWheel(jsonDoubleValue(json, "dy"), precise);
    std::cerr << "SNINPUT_APPLIED wheel"
              << " mode=" << (relative ? "relative" : "absolute")
              << " dy=" << jsonDoubleValue(json, "dy")
              << " precise=" << (precise ? "yes" : "no")
              << " moved=" << (moved ? "yes" : "no")
              << " sent=" << (wheeled ? "yes" : "no")
              << "\n";
    recordInputHealth(InputHealthKind::Wheel, moved && wheeled);
    return wheeled ? 1 : 0;
  } else if (type == "input-reset") {
    resetRemoteInputState(jsonStringValue(json, "reason", "client"));
    resetAllGamepadSlots("input-reset");
    return 1;
  } else if (type == "gamepad-state") {
    return handleGamepadStatePayload(json);
  } else if (type == "key-down" || type == "key-up") {
    const bool hasModifierKeys = json.find("\"modifierKeys\"") != std::string::npos;
    const std::uint32_t modifierKeys = static_cast<std::uint32_t>(jsonUint64Value(json, "modifierKeys"));
    const int modifierChanges = syncRemoteModifierKeys(modifierKeys,
                                                       hasModifierKeys,
                                                       jsonIntValue(json, "modifiers", 0),
                                                       type.c_str());
    const KeyInjection key = keyInjectionFromMac(jsonIntValue(json, "keyCode", -1),
                                                 jsonStringValue(json, "key"));
    const bool sent = sendKeyInjection(key, type == "key-down");
    std::cerr << "SNINPUT_APPLIED " << type
              << " vk=" << key.virtualKey
              << " scan=" << key.scanCode
              << " extended=" << (key.extended ? "yes" : "no")
              << " mode=" << (key.scanCodeMode ? "scancode" : "vk")
              << " repeat=" << (jsonBoolValue(json, "repeat") ? "yes" : "no")
              << " modifierMask=" << modifierKeys
              << " modifierChanges=" << modifierChanges
              << " sent=" << (sent ? "yes" : "no")
              << "\n";
    recordInputHealth(InputHealthKind::Key, sent);
    return sent ? 1 : 0;
  } else if (type == "modifiers") {
    const bool hasModifierKeys = json.find("\"modifierKeys\"") != std::string::npos;
    const std::uint32_t modifierKeys = static_cast<std::uint32_t>(jsonUint64Value(json, "modifierKeys"));
    int changes = 0;
    if (hasModifierKeys) {
      changes = syncRemoteModifierKeys(modifierKeys,
                                       true,
                                       jsonIntValue(json, "modifiers", 0),
                                       "modifiers");
    } else {
      handleModifierState(jsonIntValue(json, "keyCode", -1), jsonIntValue(json, "modifiers", 0));
      changes = 1;
    }
    std::cerr << "SNINPUT_APPLIED modifiers"
              << " keyCode=" << jsonIntValue(json, "keyCode", -1)
              << " modifierMask=" << modifierKeys
              << " changed=" << changes
              << "\n";
    recordInputHealth(InputHealthKind::Key, true);
    return changes > 0 ? 1 : 0;
  } else if (type == "clipboard") {
    setClipboardText(jsonStringValue(json, "text"));
    return 1;
  } else if (type == "copy") {
    sendShortcut('C');
    return 1;
  } else if (type == "cut") {
    sendShortcut('X');
    return 1;
  } else if (type == "paste") {
    sendShortcut('V');
    return 1;
  } else if (type == "select-all") {
    sendShortcut('A');
    return 1;
  } else if (type == "stream-stats") {
    handleStreamStatsPayload(json);
    return 0;
  } else if (type == "udp-repair-stats") {
    handleUdpRepairStatsPayload(json);
    return 0;
  } else if (type == "keyframe-request") {
    requestKeyframe(jsonStringValue(json, "reason", "client"),
                    jsonUint64Value(json, "sequence"),
                    jsonUint64Value(json, "videoSequence"),
                    jsonUint64Value(json, "dropped"),
                    jsonUint64Value(json, "decodeErrors"));
    return 0;
  } else if (type == "video-nack") {
    const auto packetIds = jsonUint64ArrayValue(json, "packetIds");
    const auto flatRanges = jsonUint64ArrayValue(json, "missingRanges", sanser::video::maxNackRanges * 3);
    requestVideoRetransmit(jsonStringValue(json, "reason", "client"),
                           jsonUint64Value(json, "sequence"), packetIds,
                           sanser::video::decodeMissingRanges(flatRanges, packetIds));
    return 0;
  }
  return 0;
}

class TcpClient {
public:
  explicit TcpClient(const std::string& endpoint,
                     const std::string& controlEndpoint = {},
                     const std::string& sessionToken = {},
                     std::shared_ptr<MediaCryptoState> mediaCrypto = {})
    : sessionToken_(sessionToken),
      controlEndpoint_(controlEndpoint),
      mediaCrypto_(std::move(mediaCrypto)),
      sessionVerified_(sessionToken.empty()) {
    if (!endpoint.empty()) {
      socket_ = connectEndpoint(endpoint, "--tcp-connect");
      configureSocket(socket_);
    }
    if (!controlEndpoint.empty()) {
      controlSocket_ = connectEndpointWithRetry(controlEndpoint,
                                                "--control-connect",
                                                std::chrono::seconds(15));
      configureSocket(controlSocket_);
      std::cerr << "SNINPUT dedicated control connecting " << controlEndpoint << "\n";
    }
    if (socket_ == INVALID_SOCKET && controlSocket_ == INVALID_SOCKET && !gSingleSocketMode) {
      throw std::runtime_error("TcpClient needs --tcp-connect or --control-connect.");
    }
  }

  ~TcpClient() {
    running_ = false;
    if (socket_ != INVALID_SOCKET) {
      shutdown(socket_, SD_BOTH);
    }
    if (controlSocket_ != INVALID_SOCKET) {
      shutdown(controlSocket_, SD_BOTH);
    }
    if (controlThread_.joinable()) {
      controlThread_.join();
    }
    if (controlSocket_ != INVALID_SOCKET) {
      closesocket(controlSocket_);
    }
    if (socket_ != INVALID_SOCKET) {
      closesocket(socket_);
    }
  }

  TcpClient(const TcpClient&) = delete;
  TcpClient& operator=(const TcpClient&) = delete;

  void sendAll(const void* data, std::size_t size) {
    if (socket_ == INVALID_SOCKET) {
      throw std::runtime_error("TCP video socket is not connected.");
    }
    const char* cursor = static_cast<const char*>(data);
    std::size_t remaining = size;
    while (remaining > 0) {
      const int chunk = remaining > static_cast<std::size_t>(std::numeric_limits<int>::max())
        ? std::numeric_limits<int>::max()
        : static_cast<int>(remaining);
      const int sent = send(socket_, cursor, chunk, 0);
      if (sent == SOCKET_ERROR || sent == 0) {
        throw std::runtime_error("TCP send failed, WSA error " + std::to_string(WSAGetLastError()));
      }
      cursor += sent;
      remaining -= static_cast<std::size_t>(sent);
    }
  }

  void startControlReceiver() {
    if (controlThread_.joinable()) return;
    if (!gSingleSocketMode && controlReceiveSocket() == INVALID_SOCKET) return;
    running_ = true;
    controlThread_ = std::thread([this]() { controlLoop(); });
  }

private:
  static SOCKET connectEndpoint(const std::string& endpoint, const char* optionName) {
    const auto separator = endpoint.rfind(':');
    if (separator == std::string::npos || separator == 0 || separator == endpoint.size() - 1) {
      throw std::runtime_error(std::string(optionName) + " must be HOST:PORT");
    }
    std::string host = endpoint.substr(0, separator);
    if (host.size() >= 2 && host.front() == '[' && host.back() == ']') {
      host = host.substr(1, host.size() - 2);
    }
    const std::string port = endpoint.substr(separator + 1);

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    addrinfo* results = nullptr;
    const int lookup = getaddrinfo(host.c_str(), port.c_str(), &hints, &results);
    if (lookup != 0) {
      throw std::runtime_error("getaddrinfo failed for " + endpoint + ": " + std::to_string(lookup));
    }

    SOCKET connected = INVALID_SOCKET;
    for (addrinfo* item = results; item; item = item->ai_next) {
      SOCKET candidate = socket(item->ai_family, item->ai_socktype, item->ai_protocol);
      if (candidate == INVALID_SOCKET) continue;

      if (connect(candidate, item->ai_addr, static_cast<int>(item->ai_addrlen)) == 0) {
        connected = candidate;
        break;
      }

      closesocket(candidate);
    }
    freeaddrinfo(results);

    if (connected == INVALID_SOCKET) {
      throw std::runtime_error(std::string("Could not connect ") + optionName + " to " + endpoint +
                               ", WSA error " + std::to_string(WSAGetLastError()));
    }
    return connected;
  }

  static SOCKET connectEndpointWithRetry(const std::string& endpoint,
                                         const char* optionName,
                                         std::chrono::milliseconds timeout) {
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    std::size_t attempts = 0;
    std::string lastError;
    while (true) {
      attempts += 1;
      try {
        return connectEndpoint(endpoint, optionName);
      } catch (const std::exception& error) {
        lastError = error.what();
      }

      if (std::chrono::steady_clock::now() >= deadline) {
        throw std::runtime_error(std::string("Could not establish ") + optionName +
                                 " within " + std::to_string(timeout.count()) +
                                 "ms after " + std::to_string(attempts) +
                                 " attempts. Last error: " + lastError);
      }
      if (attempts == 1 || attempts % 25 == 0) {
        std::cerr << "SNINPUT initial control waiting endpoint=" << endpoint
                  << " attempts=" << attempts
                  << " timeoutMs=" << timeout.count()
                  << "\n";
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(200));
    }
  }

  static void configureSocket(SOCKET socket) {
    int noDelay = 1;
    setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&noDelay), sizeof(noDelay));
  }

  SOCKET controlReceiveSocket() const {
    return controlSocket_ != INVALID_SOCKET ? controlSocket_ : socket_;
  }

  enum class RecvStatus {
    Complete,
    Timeout,
    Closed,
    Error
  };

  RecvStatus recvAll(void* data, std::size_t size) {
    const SOCKET receiveSocket = controlReceiveSocket();
    char* cursor = static_cast<char*>(data);
    std::size_t remaining = size;
    while (remaining > 0 && running_) {
      fd_set readSet;
      FD_ZERO(&readSet);
      FD_SET(receiveSocket, &readSet);
      timeval timeout{};
      timeout.tv_sec = 1;
      timeout.tv_usec = 0;
      const int ready = select(static_cast<int>(receiveSocket + 1), &readSet, nullptr, nullptr, &timeout);
      if (!running_) return RecvStatus::Closed;
      if (ready == 0) return remaining == size ? RecvStatus::Timeout : RecvStatus::Error;
      if (ready == SOCKET_ERROR) {
        std::cerr << "SNINPUT select failed, WSA error " << WSAGetLastError() << "\n";
        return RecvStatus::Error;
      }

      const int chunk = remaining > static_cast<std::size_t>(std::numeric_limits<int>::max())
        ? std::numeric_limits<int>::max()
        : static_cast<int>(remaining);
      const int received = recv(receiveSocket, cursor, chunk, 0);
      if (received == 0) return RecvStatus::Closed;
      if (received == SOCKET_ERROR) {
        if (!running_) return RecvStatus::Closed;
        std::cerr << "SNINPUT receive failed, WSA error " << WSAGetLastError() << "\n";
        return RecvStatus::Error;
      }
      cursor += received;
      remaining -= static_cast<std::size_t>(received);
    }
    return remaining == 0 ? RecvStatus::Complete : RecvStatus::Closed;
  }

  std::uint64_t sendControlJson(const std::string& json, std::uint64_t* lockWait = nullptr,
                                std::uint64_t* sendCall = nullptr) {
    const std::string payload = packetAuthEnabled_
      ? makeSecureControlEnvelope(sessionToken_, "h2c", ++hostSecureSequence_, json)
      : json;

    if (gSingleSocketMode && gUdpMainSocket != INVALID_SOCKET) {
      std::vector<std::uint8_t> sendBuf;
      sendBuf.resize(1 + payload.size());
      sendBuf[0] = 0x02; // Control Byte
      std::memcpy(sendBuf.data() + 1, payload.data(), payload.size());
      
      const auto lockStarted = steadyMicros();
      std::lock_guard<std::mutex> lock(gUdpMainSocketMutex);
      if (lockWait) *lockWait = steadyMicros() - lockStarted;
      const auto sentAt = steadyMicros(); // T4: after auth/serialization/socket lock
      const int sent = send(gUdpMainSocket, reinterpret_cast<const char*>(sendBuf.data()), static_cast<int>(sendBuf.size()), 0);
      if (sendCall) *sendCall = steadyMicros() - sentAt;
      return sent == static_cast<int>(sendBuf.size()) ? sentAt : 0;
    }

    const SOCKET sendSocket = controlReceiveSocket();
    if (sendSocket == INVALID_SOCKET) return 0;

    ControlMessageHeader header{};
    header.payloadSize = static_cast<std::uint32_t>(payload.size());
    sendAllOnSocket(sendSocket, &header, sizeof(header));
    if (!payload.empty()) {
      sendAllOnSocket(sendSocket, payload.data(), payload.size());
    }
    return 0; // Timing extension is UDP-only.
  }

  void sendTimedControlReply(const std::string& reply, const std::string& request,
                             std::uint64_t received, std::uint64_t dequeued) {
    const auto probe = jsonUint64Value(request, "timingProbe");
    std::string measured = reply;
    if (probe && received) {
      measured.insert(1, "\"timingProbe\":" + std::to_string(probe) + ",");
    }
    std::uint64_t lockWait = 0, sendCall = 0;
    const auto sent = sendControlJson(measured, &lockWait, &sendCall);
    if (!probe || !received || !sent) return;
    // Reporting T4 in a second packet avoids measuring BEFORE authentication or
    // the socket mutex. Receipt transport time is never included in the sample.
    std::ostringstream receipt;
    receipt << "{\"type\":\"control-timing\",\"timingProbe\":" << probe
            << ",\"hostReceivedMicros\":" << received
            << ",\"hostDequeuedMicros\":" << dequeued
            << ",\"hostSentMicros\":" << sent
            << ",\"hostSendLockMicros\":" << lockWait
            << ",\"hostSendCallMicros\":" << sendCall << "}";
    sendControlJson(receipt.str());
  }

  void flushGamepadRumbleEvents(const char* stage) {
    if (!clientGamepadRumble_) {
      takeGamepadRumbleEvents();
      return;
    }
    const std::vector<GamepadRumbleEvent> events = takeGamepadRumbleEvents();
    for (const GamepadRumbleEvent& event : events) {
      const double low = static_cast<double>(event.largeMotor) / 255.0;
      const double high = static_cast<double>(event.smallMotor) / 255.0;
      const double queuedMs = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - event.queuedAt).count();
      std::ostringstream out;
      out << std::fixed << std::setprecision(3)
          << "{\"type\":\"gamepad-rumble\""
          << ",\"sequence\":" << event.sequence
          << ",\"index\":" << event.index
          << ",\"largeMotor\":" << static_cast<unsigned int>(event.largeMotor)
          << ",\"smallMotor\":" << static_cast<unsigned int>(event.smallMotor)
          << ",\"lowFrequency\":" << low
          << ",\"highFrequency\":" << high
          << ",\"led\":" << static_cast<unsigned int>(event.led)
          << ",\"durationMs\":120"
          << ",\"sentSteadyMicros\":" << static_cast<unsigned long long>(steadyMicros())
          << "}";
      try {
        sendControlJson(out.str());
        std::cerr << "SNINPUT_GAMEPAD_RUMBLE_TX sequence=" << event.sequence
                  << " index=" << event.index
                  << " large=" << static_cast<unsigned int>(event.largeMotor)
                  << " small=" << static_cast<unsigned int>(event.smallMotor)
                  << " led=" << static_cast<unsigned int>(event.led)
                  << " queuedMs=" << std::fixed << std::setprecision(1) << queuedMs
                  << " stage=" << (stage ? stage : "unknown")
                  << "\n";
      } catch (const std::exception& error) {
        std::cerr << "SNINPUT_GAMEPAD_RUMBLE_TX failed stage="
                  << (stage ? stage : "unknown")
                  << " error=\"" << error.what() << "\""
                  << "\n";
      }
    }
  }

  static void sendAllOnSocket(SOCKET socket, const void* data, std::size_t size) {
    const char* cursor = static_cast<const char*>(data);
    std::size_t remaining = size;
    while (remaining > 0) {
      const int chunk = remaining > static_cast<std::size_t>(std::numeric_limits<int>::max())
        ? std::numeric_limits<int>::max()
        : static_cast<int>(remaining);
      const int sent = send(socket, cursor, chunk, 0);
      if (sent == SOCKET_ERROR || sent == 0) {
        throw std::runtime_error("control send failed, WSA error " + std::to_string(WSAGetLastError()));
      }
      cursor += sent;
      remaining -= static_cast<std::size_t>(sent);
    }
  }

  void observeInputSession(const std::string& inputSessionId) {
    if (inputSessionId.empty() || inputSessionId == inputSessionId_) return;
    const std::size_t dropped = recentInputBatches_.size();
    recentInputBatches_.clear();
    highestAppliedInputBatchSequence_ = 0;
    inputSessionId_ = inputSessionId;
    std::cerr << "SNINPUT_SESSION inputSessionId=" << inputSessionId_
              << " resetDedupe=yes"
              << " droppedRecent=" << dropped
              << "\n";
  }

  void resetControlSecurityState() {
    packetAuthEnabled_ = false;
    hostSecureSequence_ = 0;
    lastClientSecureSequence_ = 0;
    sessionVerified_ = sessionToken_.empty();
  }

  void closeDedicatedControlSocket() {
    if (controlSocket_ == INVALID_SOCKET) return;
    shutdown(controlSocket_, SD_BOTH);
    closesocket(controlSocket_);
    controlSocket_ = INVALID_SOCKET;
  }

  bool reconnectDedicatedControlSocket() {
    if (controlEndpoint_.empty()) return false;
    closeDedicatedControlSocket();
    resetControlSecurityState();
    while (running_) {
      try {
        controlSocket_ = connectEndpoint(controlEndpoint_, "--control-connect");
        configureSocket(controlSocket_);
        std::cerr << "SNINPUT dedicated control reconnected " << controlEndpoint_ << "\n";
        return true;
      } catch (const std::exception& error) {
        std::cerr << "SNINPUT dedicated control reconnect failed: " << error.what() << "\n";
        std::this_thread::sleep_for(std::chrono::seconds(1));
      }
    }
    return false;
  }

  bool handleControlTimeout(const char* stage,
                            std::chrono::steady_clock::time_point lastControlRxAt) {
    const auto now = std::chrono::steady_clock::now();
    const auto silence = now - lastControlRxAt;
    if (silence < controlIdleTimeout_) return false;
    const double silenceMs = std::chrono::duration<double, std::milli>(silence).count();
    std::cerr << "SNCONTROL_WATCHDOG side=host state=rx-timeout"
              << " stage=" << stage
              << " silenceMs=" << std::fixed << std::setprecision(0) << silenceMs
              << " action=" << (controlEndpoint_.empty() ? "close-backchannel" : "reconnect-backchannel")
              << "\n";
    return true;
  }

  void releaseStaleRemoteInputIfNeeded(const char* stage,
                                       std::chrono::steady_clock::time_point lastControlRxAt) {
    releaseStaleGamepadSlotsIfNeeded(stage);

    const RemoteInputActiveSnapshot active = remoteInputActiveSnapshot();
    if (!active.active()) return;

    const auto now = std::chrono::steady_clock::now();
    const auto silence = now - lastControlRxAt;
    if (silence < inputHoldWatchdogTimeout_) return;
    if (lastInputWatchdogResetAt_.time_since_epoch().count() != 0 &&
        now - lastInputWatchdogResetAt_ < inputHoldWatchdogCooldown_) {
      return;
    }

    lastInputWatchdogResetAt_ = now;
    const double silenceMs = std::chrono::duration<double, std::milli>(silence).count();
    std::cerr << "SNINPUT_WATCHDOG stage=" << stage
              << " reason=active-input-stale"
              << " silenceMs=" << std::fixed << std::setprecision(0) << silenceMs
              << " activeKeys=" << active.keys
              << " activeButtons=" << active.buttons
              << " action=release"
              << "\n";
    resetRemoteInputState("host-input-watchdog");
  }

  bool serviceControlSocket() {
    auto lastControlRxAt = std::chrono::steady_clock::now();
    while (running_) {
      std::string payload;
      sanser::ReceivedControl receivedControl;
      std::uint64_t receivedMicros = 0, dequeuedMicros = 0;
      if (gSingleSocketMode) {
        if (!gControlHostQueue.pop_with_timeout(receivedControl, std::chrono::seconds(1))) {
          releaseStaleRemoteInputIfNeeded("header", lastControlRxAt);
          flushGamepadRumbleEvents("timeout");
          if (handleControlTimeout("header", lastControlRxAt)) return false;
          continue;
        }
        dequeuedMicros = steadyMicros(); // T3 before auth and input processing
        receivedMicros = receivedControl.receivedMicros;
        payload = std::move(receivedControl.payload);
        lastControlRxAt = std::chrono::steady_clock::now();
      } else {
        if (controlReceiveSocket() == INVALID_SOCKET) break;
        ControlMessageHeader header{};
        const RecvStatus headerStatus = recvAll(&header, sizeof(header));
        if (headerStatus == RecvStatus::Timeout) {
          releaseStaleRemoteInputIfNeeded("header", lastControlRxAt);
          flushGamepadRumbleEvents("timeout");
          if (handleControlTimeout("header", lastControlRxAt)) return false;
          continue;
        }
        if (headerStatus != RecvStatus::Complete) return false;
        lastControlRxAt = std::chrono::steady_clock::now();
        if (std::memcmp(header.magic, "SNI1", 4) != 0 ||
            header.headerSize < sizeof(ControlMessageHeader) ||
            header.headerSize > 64 * 1024) {
          std::cerr << "SNINPUT invalid control header.\n";
          return false;
        }
        if (header.payloadSize > 4 * 1024 * 1024) {
          std::cerr << "SNINPUT payload too large: " << header.payloadSize << "\n";
          return false;
        }
        if (header.headerSize > sizeof(ControlMessageHeader)) {
          std::vector<char> extra(header.headerSize - sizeof(ControlMessageHeader));
          if (recvAll(extra.data(), extra.size()) != RecvStatus::Complete) {
            handleControlTimeout("extra-header", lastControlRxAt);
            return false;
          }
        }

        payload.resize(header.payloadSize, '\0');
        if (!payload.empty() && recvAll(payload.data(), payload.size()) != RecvStatus::Complete) {
          handleControlTimeout("payload", lastControlRxAt);
          return false;
        }
        lastControlRxAt = std::chrono::steady_clock::now();
      }

      try {
        const std::string rawType = jsonStringValue(payload, "type");
        bool securePayload = false;
        if (rawType == "secure-control") {
          if (!packetAuthEnabled_ ||
              !unwrapSecureControlEnvelope(payload, sessionToken_, "c2h", lastClientSecureSequence_, payload)) {
            continue;
          }
          securePayload = true;
        }

        const std::string payloadType = jsonStringValue(payload, "type");
        if (!sessionToken_.empty() && !sessionVerified_ &&
            payloadType != "control-hello" && payloadType != "control-ping") {
          std::cerr << "SNCONTROL_PACKET_AUTH rejected reason=session-not-verified type="
                    << (payloadType.empty() ? "unknown" : payloadType)
                    << "\n";
          continue;
        }
        if (packetAuthEnabled_ && !securePayload &&
            payloadType != "control-hello" && payloadType != "control-ping") {
          std::cerr << "SNCONTROL_PACKET_AUTH rejected reason=missing-envelope type="
                    << (payloadType.empty() ? "unknown" : payloadType)
                    << "\n";
          continue;
        }

        if (payloadType == "control-hello") {
          packetAuthEnabled_ = false;
          hostSecureSequence_ = 0;
          lastClientSecureSequence_ = 0;
          sessionVerified_ = sessionToken_.empty();
          const std::string inputSessionId = jsonStringValue(payload, "inputSessionId");
          observeInputSession(inputSessionId);
          const bool clientPacketAuth = jsonBoolValue(payload, "packetAuth");
          const bool clientMediaCrypto = jsonBoolValue(payload, "mediaCrypto");
          const bool clientAudioPcm16 = jsonBoolValue(payload, "audioPcm16");
          gClientAudioPcm16.store(clientAudioPcm16, std::memory_order_release);
          const bool clientAudioOpus=jsonBoolValue(payload,"audioOpus");
          gClientAudioOpus.store(clientAudioOpus,std::memory_order_release);
          clientGamepadRumble_ = jsonBoolValue(payload, "gamepadRumble");
          const std::string sessionNonce = jsonStringValue(payload, "sessionNonce");
          const bool canPacketAuth = !sessionToken_.empty() && clientPacketAuth && !sessionNonce.empty();
          const std::uint64_t mediaEpoch = canPacketAuth && clientMediaCrypto && mediaCrypto_
            ? mediaCrypto_->rotateForNonce(sessionNonce)
            : 0;
          const bool mediaCryptoEnabled = mediaEpoch > 0;
          std::ostringstream hello;
          hello << "{\"type\":\"control-hello-ack\""
                << ",\"protocolVersion\":2"
                << ",\"inputSessionId\":\"" << jsonEscape(inputSessionId) << "\""
                << ",\"inputBatch\":true"
                << ",\"inputAck\":true"
                << ",\"hostShortcuts\":" << (canPacketAuth && gRemoteInputAllowed.load() ? "true":"false")
                << ",\"videoUdpPacing\":true"
                << ",\"audioUdp\":true"
                << ",\"audioPcm16\":" << (clientAudioPcm16 ? "true" : "false")
                << ",\"audioOpus\":" << (clientAudioOpus ? "true" : "false")
                << ",\"keyframeRequest\":true"
                << ",\"videoNack\":true"
                << ",\"udpRepairStats\":true"
                << ",\"gamepadRumble\":" << (clientGamepadRumble_ ? "true" : "false")
                << ",\"sessionAuth\":" << (sessionToken_.empty() ? "false" : "true")
                << ",\"packetAuth\":" << (canPacketAuth ? "true" : "false")
                << ",\"mediaCrypto\":" << (mediaCryptoEnabled ? "true" : "false")
                << ",\"mediaEpoch\":" << mediaEpoch;
          if (canPacketAuth) {
            hello << ",\"sessionProof\":\"" << controlSessionProof(sessionToken_, sessionNonce) << "\"";
          }
          hello
                << ",\"hostUnixMicros\":" << unixMicros()
               << ",\"captureMs\":" << gCaptureMs.load()
               << ",\"captureWaitMs\":" << gCaptureWaitMs.load()
               << ",\"capturePaused\":" << (gCapturePaused.load() ? 1 : 0)
               << ",\"encodeMs\":" << gEncodeMs.load()
               << ",\"sendMs\":" << gSendMs.load()
               << ",\"pacingWaitMs\":" << gPacingWaitMs.load()
               << ",\"pacingOvershootMs\":" << gPacingOvershootMs.load()
               << ",\"socketSendMs\":" << gSocketSendMs.load()
               << ",\"gpuInput\":" << gGpuInput.load()
                << "}";
          sendControlJson(hello.str());
          sessionVerified_ = sessionToken_.empty() || canPacketAuth;
          packetAuthEnabled_ = canPacketAuth;
          std::cerr << "SNCONTROL_HELLO_ACK protocol=2 inputBatch=yes inputAck=yes keyframeRequest=yes videoNack=yes udpRepairStats=yes sessionAuth="
                    << (sessionToken_.empty() ? "disabled" : "enabled")
                    << " packetAuth=" << (packetAuthEnabled_ ? "enabled" : "disabled")
                    << " audioPcm16=" << (clientAudioPcm16 ? "enabled" : "fallback-float32")
                    << " gamepadRumble=" << (clientGamepadRumble_ ? "enabled" : "disabled")
                    << " mediaEpoch=" << mediaEpoch
                    << "\n";
          const bool reconnectHello = hasCompletedControlHello_;
          hasCompletedControlHello_ = true;
          if (reconnectHello && sessionVerified_ && !mediaCryptoEnabled) {
            requestKeyframe("control-hello", 0, 0, 0, 0);
          }
          flushGamepadRumbleEvents("control-hello");
          continue;
        }
        if (payloadType == "control-ping") {
          const auto uacHealth=sanser::uac::health();
          std::ostringstream pong;
          pong << "{\"type\":\"control-pong\""
               << ",\"sentSteadyMicros\":" << jsonUint64Value(payload, "sentSteadyMicros")
               << ",\"hostUnixMicros\":" << unixMicros()
               << ",\"capturePaused\":" << (gCapturePaused.load() ? 1 : 0)
               << ",\"captureMs\":" << gCaptureMs.load()
               << ",\"captureWaitMs\":" << gCaptureWaitMs.load()
               << ",\"encodeMs\":" << gEncodeMs.load()
               << ",\"sendMs\":" << gSendMs.load()
               << ",\"pacingWaitMs\":" << gPacingWaitMs.load()
               << ",\"pacingOvershootMs\":" << gPacingOvershootMs.load()
               << ",\"socketSendMs\":" << gSocketSendMs.load()
               << ",\"gpuInput\":" << gGpuInput.load()
               << ",\"inputOsDirect\":" << gInputOsDirect.load()
               << ",\"inputOsPrivileged\":" << gInputOsPrivileged.load()
               << ",\"inputOsRejected\":" << gInputOsRejected.load()
               << ",\"inputSourceIntegrity\":" << gInputSourceIntegrity.load()
               << ",\"inputTargetIntegrity\":" << gInputTargetIntegrity.load()
               << ",\"inputFailureStatus\":" << gInputFailureStatus.load()
               << ",\"inputFailureError\":" << gInputFailureError.load()
               << ",\"inputAllowed\":" << (gRemoteInputAllowed.load() ? 1 : 0)
               << ",\"hostShortcuts\":" << (gRemoteInputAllowed.load() ? "true":"false")
               << ",\"uacFailures\":" << uacHealth.failures
               << ",\"uacReady\":" << uacHealth.readyConnections
               << ",\"uacFrames\":" << uacHealth.captureFrames
               << ",\"uacIdle\":" << uacHealth.captureIdle
               << ",\"uacStage\":" << uacHealth.lastStage
               << ",\"uacError\":" << uacHealth.lastError
               << ",\"uacStatus\":" << uacHealth.lastStatus
               << ",\"uacCheck\":" << uacHealth.lastCheck
               << "}";
          sendTimedControlReply(pong.str(), payload, receivedMicros, dequeuedMicros);
          flushGamepadRumbleEvents("control-ping");
          continue;
        }
        if (payloadType == "input-batch") {
          const auto inputBatchStartedAt = std::chrono::steady_clock::now();
          const std::uint64_t sequence = jsonUint64Value(payload, "sequence");
          const std::uint64_t sentSteadyMicros = jsonUint64Value(payload, "sentSteadyMicros");
          const std::string batchInputSessionId = jsonStringValue(payload, "inputSessionId");
          const auto events = jsonObjectArrayValue(payload, "events");
          const bool priority = jsonBoolValue(payload, "priority");
          if (inputSessionId_.empty() && !batchInputSessionId.empty()) {
            observeInputSession(batchInputSessionId);
          }
          int applied = 0;
          bool duplicate = false;
          bool stale = false;
          bool sessionMismatch = false;
          const auto duplicateIt = recentInputBatches_.find(sequence);
          if (!inputSessionId_.empty() &&
              !batchInputSessionId.empty() &&
              batchInputSessionId != inputSessionId_) {
            stale = true;
            sessionMismatch = true;
          } else if (sequence != 0 && duplicateIt != recentInputBatches_.end()) {
            applied = duplicateIt->second;
            duplicate = true;
          } else if (sequence != 0 &&
                     highestAppliedInputBatchSequence_ != 0 &&
                     sequence <= highestAppliedInputBatchSequence_) {
            stale = true;
          } else {
            for (const auto& eventJson : events) {
              applied += handleControlPayload(eventJson,securePayload && sessionVerified_ && !sessionToken_.empty());
            }
            if (sequence != 0) {
              recentInputBatches_[sequence] = applied;
              highestAppliedInputBatchSequence_ = std::max(highestAppliedInputBatchSequence_, sequence);
              while (recentInputBatches_.size() > maxRecentInputBatches_) {
                recentInputBatches_.erase(recentInputBatches_.begin());
              }
            }
          }
          const auto inputBatchFinishedAt = std::chrono::steady_clock::now();
          const auto processedMicros = std::chrono::duration_cast<std::chrono::microseconds>(
            inputBatchFinishedAt - inputBatchStartedAt).count();
          std::ostringstream ack;
          ack << "{\"type\":\"input-ack\""
              << ",\"sequence\":" << sequence
              << ",\"sentSteadyMicros\":" << sentSteadyMicros
              << ",\"events\":" << events.size()
              << ",\"processedMicros\":" << processedMicros
              << ",\"priority\":" << (priority ? "true" : "false")
              << ",\"applied\":" << applied
              << ",\"duplicate\":" << (duplicate ? "true" : "false")
              << ",\"stale\":" << (stale ? "true" : "false")
              << ",\"sessionMismatch\":" << (sessionMismatch ? "true" : "false")
              << ",\"hostUnixMicros\":" << unixMicros()
              << "}";
          sendTimedControlReply(ack.str(), payload, receivedMicros, dequeuedMicros);
          static auto lastBatchLog = std::chrono::steady_clock::time_point{};
          const auto now = std::chrono::steady_clock::now();
          if (now - lastBatchLog > std::chrono::milliseconds(250)) {
            lastBatchLog = now;
            std::cerr << "SNINPUT_BATCH sequence=" << sequence
                      << " events=" << events.size()
                      << " applied=" << applied
                      << " processMs=" << std::fixed << std::setprecision(2)
                      << (static_cast<double>(processedMicros) / 1000.0)
                      << " priority=" << (priority ? "yes" : "no")
                      << " duplicate=" << (duplicate ? "yes" : "no")
                      << " stale=" << (stale ? "yes" : "no")
                      << " sessionMismatch=" << (sessionMismatch ? "yes" : "no")
                      << " highestApplied=" << highestAppliedInputBatchSequence_
                      << "\n";
          }
          flushGamepadRumbleEvents("input-batch");
          continue;
        }
        handleControlPayload(payload,securePayload && sessionVerified_ && !sessionToken_.empty());
        flushGamepadRumbleEvents("control-payload");
      } catch (const std::exception& error) {
        std::cerr << "SNINPUT control error: " << error.what() << "\n";
      }
    }
    return false;
  }

  void controlLoop() {
    while (running_) {
      if (gSingleSocketMode) {
        std::cerr << "SNINPUT control backchannel enabled (UDP multiplexed queue).\n";
        serviceControlSocket();
        resetRemoteInputState("control-closed");
        resetAllGamepadSlots("control-closed");
        std::cerr << "SNINPUT control backchannel closed (UDP multiplexed queue).\n";
        break;
      }
      if (controlReceiveSocket() == INVALID_SOCKET && !reconnectDedicatedControlSocket()) break;
      std::cerr << "SNINPUT control backchannel enabled"
                << (controlSocket_ != INVALID_SOCKET ? " dedicated=yes" : " dedicated=no")
                << ".\n";
      serviceControlSocket();
      resetRemoteInputState("control-closed");
      resetAllGamepadSlots("control-closed");
      std::cerr << "SNINPUT control backchannel closed.\n";
      if (!running_ || controlEndpoint_.empty()) break;
      closeDedicatedControlSocket();
      std::cerr << "SNINPUT dedicated control reconnecting " << controlEndpoint_ << "\n";
      std::this_thread::sleep_for(std::chrono::milliseconds(250));
    }
  }

  SOCKET socket_ = INVALID_SOCKET;
  SOCKET controlSocket_ = INVALID_SOCKET;
  std::string sessionToken_;
  std::string controlEndpoint_;
  std::string inputSessionId_;
  std::shared_ptr<MediaCryptoState> mediaCrypto_;
  std::map<std::uint64_t, int> recentInputBatches_;
  std::uint64_t highestAppliedInputBatchSequence_ = 0;
  bool sessionVerified_ = true;
  bool packetAuthEnabled_ = false;
  bool clientGamepadRumble_ = false;
  bool hasCompletedControlHello_ = false;
  std::uint64_t hostSecureSequence_ = 0;
  std::uint64_t lastClientSecureSequence_ = 0;
  std::chrono::steady_clock::time_point lastInputWatchdogResetAt_{};
  std::atomic<bool> running_{false};
  std::thread controlThread_;
  static constexpr std::size_t maxRecentInputBatches_ = 256;
  static constexpr auto controlIdleTimeout_ = std::chrono::seconds(6);
  static constexpr auto inputHoldWatchdogTimeout_ = std::chrono::milliseconds(2500);
  static constexpr auto inputHoldWatchdogCooldown_ = std::chrono::seconds(2);
};

class UdpVideoClient {
public:
  struct RetransmitCacheStats {
    std::uint64_t resets = 0;
    std::uint64_t droppedPackets = 0;
  };

  struct PacingStats {
    double sleptMs = 0.0;
    double overshootMs = 0.0;
    double socketMs = 0.0;
    double clampedMs = 0.0;
    std::uint64_t clampEvents = 0;
    std::uint64_t clampPackets = 0;
    std::uint64_t waitCalls = 0, groupedDatagrams = 0;
  };

  struct RetransmitChunkResult {
    bool cacheHit = false;
    bool complete = false;
    std::uint32_t fragmentsSent = 0;
    std::uint32_t nextFragment = 0;
  };

  std::uint64_t retransmitGeneration() {
    const MediaCryptoSnapshot crypto = mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{};
    syncRetransmitCacheGeneration(crypto);
    return crypto.enabled ? crypto.generation : 0;
  }

  explicit UdpVideoClient(const std::string& endpoint,
                          std::uint32_t bitrate,
                          bool pacingEnabled,
                          std::shared_ptr<MediaCryptoState> mediaCrypto = {},
                          std::uint16_t udpBindPort = 0,
                          const std::string& echoToken = {},
                          decltype(&::send) sendFunction = ::send)
    : bitrate_(std::max<std::uint32_t>(bitrate, 1000000)),
      pacingEnabled_(pacingEnabled),
      mediaCrypto_(std::move(mediaCrypto)),
      nextSendAt_(std::chrono::steady_clock::now()),sendFunction_(sendFunction) {
    const auto separator = endpoint.rfind(':');
    if (separator == std::string::npos || separator == 0 || separator == endpoint.size() - 1) {
      throw std::runtime_error("--udp-connect must be HOST:PORT");
    }
    std::string host = endpoint.substr(0, separator);
    if (host.size() >= 2 && host.front() == '[' && host.back() == ']') {
      host = host.substr(1, host.size() - 2);
    }
    const std::string port = endpoint.substr(separator + 1);

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_protocol = IPPROTO_UDP;

    addrinfo* results = nullptr;
    const int lookup = getaddrinfo(host.c_str(), port.c_str(), &hints, &results);
    if (lookup != 0) {
      throw std::runtime_error("getaddrinfo failed for " + endpoint + ": " + std::to_string(lookup));
    }

    for (addrinfo* item = results; item; item = item->ai_next) {
      SOCKET candidate = socket(item->ai_family, item->ai_socktype, item->ai_protocol);
      if (candidate == INVALID_SOCKET) continue;

      if (udpBindPort > 0) {
        BOOL exclusive = TRUE;
        if (setsockopt(candidate,
                       SOL_SOCKET,
                       SO_EXCLUSIVEADDRUSE,
                       reinterpret_cast<const char*>(&exclusive),
                       sizeof(exclusive)) == SOCKET_ERROR) {
          const int error = WSAGetLastError();
          closesocket(candidate);
          freeaddrinfo(results);
          throw std::runtime_error("Could not reserve the selected UDP port " +
                                   std::to_string(udpBindPort) +
                                   ", WSA error " + std::to_string(error));
        }

        int bindResult = SOCKET_ERROR;
        if (item->ai_family == AF_INET) {
          sockaddr_in localAddrV4{};
          localAddrV4.sin_family = AF_INET;
          localAddrV4.sin_addr.s_addr = INADDR_ANY;
          localAddrV4.sin_port = htons(udpBindPort);
          bindResult = bind(candidate,
                            reinterpret_cast<const sockaddr*>(&localAddrV4),
                            sizeof(localAddrV4));
        } else if (item->ai_family == AF_INET6) {
          sockaddr_in6 localAddrV6{};
          localAddrV6.sin6_family = AF_INET6;
          localAddrV6.sin6_addr = in6addr_any;
          localAddrV6.sin6_port = htons(udpBindPort);
          bindResult = bind(candidate,
                            reinterpret_cast<const sockaddr*>(&localAddrV6),
                            sizeof(localAddrV6));
        }
        if (bindResult == SOCKET_ERROR) {
          const int error = WSAGetLastError();
          closesocket(candidate);
          freeaddrinfo(results);
          throw std::runtime_error("Could not bind the selected UDP port " +
                                   std::to_string(udpBindPort) +
                                   ", WSA error " + std::to_string(error));
        }

        sockaddr_storage boundAddress{};
        int boundAddressLength = sizeof(boundAddress);
        if (getsockname(candidate,
                        reinterpret_cast<sockaddr*>(&boundAddress),
                        &boundAddressLength) == SOCKET_ERROR) {
          const int error = WSAGetLastError();
          closesocket(candidate);
          freeaddrinfo(results);
          throw std::runtime_error("Selected UDP port verification failed for " +
                                   std::to_string(udpBindPort) +
                                   ", WSA error " + std::to_string(error));
        }
        const std::uint16_t boundPort = boundAddress.ss_family == AF_INET
          ? ntohs(reinterpret_cast<const sockaddr_in*>(&boundAddress)->sin_port)
          : boundAddress.ss_family == AF_INET6
            ? ntohs(reinterpret_cast<const sockaddr_in6*>(&boundAddress)->sin6_port)
            : 0;
        if (boundPort != udpBindPort) {
          closesocket(candidate);
          freeaddrinfo(results);
          throw std::runtime_error("Selected UDP port verification returned " +
                                   std::to_string(boundPort) +
                                   " instead of " + std::to_string(udpBindPort));
        }
      }

      if (connect(candidate, item->ai_addr, static_cast<int>(item->ai_addrlen)) == 0) {
        socket_ = candidate;
        break;
      }

      closesocket(candidate);
    }
    freeaddrinfo(results);

    if (socket_ == INVALID_SOCKET) {
      throw std::runtime_error("Could not connect --udp-connect to " + endpoint +
                               ", WSA error " + std::to_string(WSAGetLastError()));
    }

    int sendBufferBytes = 4 * 1024 * 1024;
    setsockopt(socket_, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<const char*>(&sendBufferBytes), sizeof(sendBufferBytes));
    const MediaCryptoSnapshot crypto = mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{};
    std::cerr << "SNU1 UDP video connected " << endpoint
              << " pacing=" << (pacingEnabled_ ? "on" : "off")
              << " pacingTimer=" << (preciseWait_.highResolution() ? "high-resolution" : "yield-fallback")
              << " mediaCrypto=" << (crypto.enabled ? "SNU2+ChaCha20" : "off")
              << " mediaEpoch=" << crypto.epoch
              << " bitrate=" << bitrate_
              << "\n";

    {
      std::lock_guard<std::mutex> lock(gUdpMainSocketMutex);
      gUdpMainSocket = socket_;
    }
    if (gSingleSocketMode) {
      std::shared_ptr<sanser::echo::Responder> echo;
      try { echo = std::make_shared<sanser::echo::Responder>(echoToken); }
      catch (...) { std::cerr << "UDP echo diagnostics unavailable\n"; }
      std::thread receiverThread([echo]() {
        std::array<std::uint8_t, 65536> buffer;
        while (true) {
          SOCKET sock = INVALID_SOCKET;
          {
            std::lock_guard<std::mutex> lock(gUdpMainSocketMutex);
            sock = gUdpMainSocket;
          }
          if (sock == INVALID_SOCKET) break;
          int received = recv(sock, reinterpret_cast<char*>(buffer.data()), static_cast<int>(buffer.size()), 0);
          const auto receivedMicros = steadyMicros(); // T2 immediately after recv
          if (received <= 0) {
            int err = WSAGetLastError();
            if (err == WSAEINTR || err == WSAEWOULDBLOCK) {
              std::this_thread::sleep_for(std::chrono::milliseconds(5));
              continue;
            }
            break;
          }
          if (received < 1) continue;
          const std::uint8_t mtype = buffer[0];
          if (mtype == sanser::echo::kLane) {
            try {
              if (echo && echo->accept(std::span(buffer).first(static_cast<std::size_t>(received)), receivedMicros)) {
                std::lock_guard<std::mutex> lock(gUdpMainSocketMutex);
                if (gUdpMainSocket != sock) break;
                const auto reply = echo->response(steadyMicros() - receivedMicros);
                send(sock, reinterpret_cast<const char*>(reply.data()), static_cast<int>(reply.size()), 0);
              }
            } catch (...) { /* Optional measurement must not stop streaming. */ }
            continue;
          }
          if (mtype == 0x02) {
            std::string controlJson(reinterpret_cast<const char*>(buffer.data() + 1), received - 1);
            gControlHostQueue.push({std::move(controlJson), receivedMicros});
          }
        }
      });
      receiverThread.detach();
    }
  }

  ~UdpVideoClient() {
    {
      std::lock_guard<std::mutex> lock(gUdpMainSocketMutex);
      gUdpMainSocket = INVALID_SOCKET;
    }
    if (socket_ != INVALID_SOCKET) {
      closesocket(socket_);
    }
  }

  UdpVideoClient(const UdpVideoClient&) = delete;
  UdpVideoClient& operator=(const UdpVideoClient&) = delete;

  void setBitrate(std::uint32_t bitrate) {
    bitrate_ = std::max<std::uint32_t>(bitrate, 1000000);
  }

  double takePacedSleepMs() {
    const double value = pacedSleepMs_;
    pacedSleepMs_ = 0.0;
    return value;
  }

  PacingStats takePacingStats() {
    PacingStats stats;
    stats.sleptMs = pacedSleepMs_;
    stats.overshootMs = pacedOvershootMs_;
    stats.socketMs = socketSendMs_;
    stats.waitCalls=pacedWaitCalls_; stats.groupedDatagrams=pacedGroupedDatagrams_;
    pacedWaitCalls_=pacedGroupedDatagrams_=0;
    pacedOvershootMs_ = 0;
    socketSendMs_ = 0;
    stats.clampedMs = pacedClampMs_;
    stats.clampEvents = pacedClampEvents_;
    stats.clampPackets = pacedClampPackets_;
    pacedSleepMs_ = 0.0;
    pacedClampMs_ = 0.0;
    pacedClampEvents_ = 0;
    pacedClampPackets_ = 0;
    return stats;
  }

  RetransmitCacheStats takeRetransmitCacheStats() {
    RetransmitCacheStats stats;
    stats.resets = windowCacheResets_;
    stats.droppedPackets = windowCacheDroppedPackets_;
    windowCacheResets_ = 0;
    windowCacheDroppedPackets_ = 0;
    return stats;
  }

  std::uint32_t sendPacket(const std::vector<std::uint8_t>& packetBytes,
                           std::uint64_t pacingBudgetMicros = 0) {
    if (packetBytes.empty()) return 0;
    if (packetBytes.size() > std::numeric_limits<std::uint32_t>::max()) {
      throw std::runtime_error("UDP packet payload too large.");
    }

    const MediaCryptoSnapshot crypto = mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{};
    syncRetransmitCacheGeneration(crypto);
    const std::uint64_t packetId = nextPacketId_++;
    packetCache_[packetId] = PacketCacheEntry{packetBytes, crypto.enabled ? crypto.generation : 0,
      std::chrono::steady_clock::now()};
    packetCacheBytes_ += packetBytes.size();
    packetCacheOrder_.push_back(packetId);
    while (packetCacheOrder_.size() > maxPacketCache_ || packetCacheBytes_ > 16 * 1024 * 1024) {
      packetCacheBytes_ -= packetCache_.at(packetCacheOrder_.front()).bytes.size();
      packetCache_.erase(packetCacheOrder_.front());
      packetCacheOrder_.pop_front();
    }
    return sendPacketWithId(packetId, packetBytes, false, crypto, pacingBudgetMicros);
  }

  RetransmitChunkResult resendPacketChunk(std::uint64_t packetId,
                                          std::uint64_t expectedGeneration,
                                          std::uint32_t firstFragment,
                                          std::uint32_t maxFragments,
                                          std::chrono::microseconds pacingBudget) {
    RetransmitChunkResult result;
    const MediaCryptoSnapshot crypto = mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{};
    syncRetransmitCacheGeneration(crypto);
    const std::uint64_t currentGeneration = crypto.enabled ? crypto.generation : 0;
    if (expectedGeneration != currentGeneration) {
      return result;
    }
    const auto found = packetCache_.find(packetId);
    if (found == packetCache_.end() || found->second.mediaGeneration != currentGeneration ||
        std::chrono::steady_clock::now() - found->second.sentAt > std::chrono::milliseconds(sanser::LatencyPolicy{gUltraLowLatency}.retransmitCacheMs())) {
      return result;
    }

    constexpr std::size_t maxPayloadBytes = 1152;
    const std::size_t fragmentCountSize =
      (found->second.bytes.size() + maxPayloadBytes - 1) / maxPayloadBytes;
    if (fragmentCountSize == 0 || fragmentCountSize > std::numeric_limits<std::uint16_t>::max()) {
      return result;
    }

    result.cacheHit = true;
    const std::uint32_t fragmentCount = static_cast<std::uint32_t>(fragmentCountSize);
    if (firstFragment >= fragmentCount) {
      result.complete = true;
      result.nextFragment = fragmentCount;
      return result;
    }
    if (maxFragments == 0) {
      result.nextFragment = firstFragment;
      return result;
    }

    result.fragmentsSent = sendPacketWithId(packetId,
                                            found->second.bytes,
                                            true,
                                            crypto,
                                            static_cast<std::uint64_t>(std::max<std::int64_t>(0, pacingBudget.count())),
                                            firstFragment,
                                            maxFragments);
    result.nextFragment = firstFragment + result.fragmentsSent;
    result.complete = result.nextFragment >= fragmentCount;
    if (firstFragment == 0 && result.fragmentsSent > 0) {
      retransmittedPackets_ += 1;
    }
    return result;
  }

private:
  struct PacketCacheEntry {
    std::vector<std::uint8_t> bytes;
    std::uint64_t mediaGeneration = 0;
    std::chrono::steady_clock::time_point sentAt;
  };

  std::uint32_t sendPacketWithId(std::uint64_t packetId,
                                 const std::vector<std::uint8_t>& packetBytes,
                                 bool retransmit,
                                 const MediaCryptoSnapshot& crypto,
                                 std::uint64_t pacingBudgetMicros,
                                 std::uint32_t firstFragment = 0,
                                 std::uint32_t maxFragments = std::numeric_limits<std::uint32_t>::max()) {
    if (packetBytes.empty()) return 0;
    constexpr std::size_t maxPayloadBytes = 1152;
    const std::size_t fragmentCountSize = (packetBytes.size() + maxPayloadBytes - 1) / maxPayloadBytes;
    if (fragmentCountSize > std::numeric_limits<std::uint16_t>::max()) {
      throw std::runtime_error("UDP video packet requires too many fragments.");
    }
    const std::uint16_t fragmentCount = static_cast<std::uint16_t>(fragmentCountSize);
    if (fragmentCount == 0) return 0;

	    syncMediaAuthEpoch(crypto, "video");

	    std::uint32_t fragmentsSent = 0;
    const auto packetPacingStartedAt = std::chrono::steady_clock::now();
    const auto packetPacingBudget = pacingBudgetMicros > 0
      ? std::chrono::microseconds(pacingBudgetMicros)
      : std::chrono::microseconds(0);
    const std::uint64_t clampEventsBeforePacket = pacedClampEvents_;
    const std::uint32_t fragmentBegin = std::min<std::uint32_t>(firstFragment, fragmentCount);
    const std::uint64_t requestedEnd = static_cast<std::uint64_t>(fragmentBegin) + maxFragments;
    const std::uint32_t fragmentEnd = static_cast<std::uint32_t>(
      std::min<std::uint64_t>(fragmentCount, requestedEnd));
    std::vector<std::uint8_t> datagram;
    std::vector<std::uint8_t> sendBuf;
    datagram.reserve(sizeof(UdpVideoAuthenticatedFragmentHeader) + maxPayloadBytes);
    sendBuf.reserve(1 + sizeof(UdpVideoAuthenticatedFragmentHeader) + maxPayloadBytes);
	    for (std::uint32_t fragmentIndex = fragmentBegin; fragmentIndex < fragmentEnd; ++fragmentIndex) {
      const std::size_t offset = static_cast<std::size_t>(fragmentIndex) * maxPayloadBytes;
      const std::size_t chunkSize = std::min(maxPayloadBytes, packetBytes.size() - offset);

      if (crypto.enabled) {
        UdpVideoAuthenticatedFragmentHeader header{};
        header.fragmentCount = fragmentCount;
        header.fragmentIndex = static_cast<std::uint16_t>(fragmentIndex);
        header.flags = (fragmentIndex == 0 ? 1u : 0u) |
                       (fragmentIndex + 1 == fragmentCount ? 2u : 0u) |
                       (retransmit ? 4u : 0u);
        header.packetId = packetId;
        header.packetSize = static_cast<std::uint32_t>(packetBytes.size());
        header.fragmentOffset = static_cast<std::uint32_t>(offset);
        header.payloadSize = static_cast<std::uint32_t>(chunkSize);
        header.authSeq = ++mediaAuthSequence_;
        header.authEpoch = crypto.epoch;

        datagram.resize(sizeof(header) + chunkSize);
        std::memcpy(datagram.data(), &header, sizeof(header));
        std::memcpy(datagram.data() + sizeof(header), packetBytes.data() + offset, chunkSize);
        chacha20Xor(datagram.data() + sizeof(header), chunkSize, crypto.videoCryptoKey, "video", header.authSeq);
        writeUdpAuthTag(crypto.videoAuthKey, "video", datagram, offsetof(UdpVideoAuthenticatedFragmentHeader, authTag));
      } else {
        UdpVideoFragmentHeader header{};
        header.fragmentCount = fragmentCount;
        header.fragmentIndex = static_cast<std::uint16_t>(fragmentIndex);
        header.flags = (fragmentIndex == 0 ? 1u : 0u) |
                       (fragmentIndex + 1 == fragmentCount ? 2u : 0u) |
                       (retransmit ? 4u : 0u);
        header.packetId = packetId;
        header.packetSize = static_cast<std::uint32_t>(packetBytes.size());
        header.fragmentOffset = static_cast<std::uint32_t>(offset);
        header.payloadSize = static_cast<std::uint32_t>(chunkSize);

        datagram.resize(sizeof(header) + chunkSize);
        std::memcpy(datagram.data(), &header, sizeof(header));
        std::memcpy(datagram.data() + sizeof(header), packetBytes.data() + offset, chunkSize);
      }

	      paceDatagram(datagram.size(), packetPacingStartedAt, packetPacingBudget);
      const auto socketStartedAt = std::chrono::steady_clock::now();
      int sent = 0;
      if (gSingleSocketMode) {
        sendBuf.resize(1 + datagram.size());
        sendBuf[0] = 0x00; // Video Byte
        std::memcpy(sendBuf.data() + 1, datagram.data(), datagram.size());
        
        std::lock_guard<std::mutex> lock(gUdpMainSocketMutex);
        sent = sendFunction_(socket_,
                    reinterpret_cast<const char*>(sendBuf.data()),
                    static_cast<int>(sendBuf.size()),
                    0);
        if (sent > 0) sent -= 1;
      } else {
        sent = sendFunction_(socket_,
                    reinterpret_cast<const char*>(datagram.data()),
                    static_cast<int>(datagram.size()),
                    0);
      }
      socketSendMs_ += std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - socketStartedAt).count();
      if (sent == SOCKET_ERROR || sent != static_cast<int>(datagram.size())) {
        const int error=sent==SOCKET_ERROR ? WSAGetLastError() : 0;
        if(sent==SOCKET_ERROR && sanser::udp::transientSendError(error)) {
          if(++sendTransientErrors_==1 || sendTransientErrors_%64==0)
            std::cerr<<"SNUDP_IO_HEALTH sendTransientErrors="<<sendTransientErrors_<<" socketError="<<error<<"\n";
          // Keep the cached frame for NACK repair. Return the successful prefix
          // so repair resumes at the failed fragment, never a later offset.
          break;
        }
        throw std::runtime_error("UDP video send failed, WSA error " + std::to_string(error));
      }
	      fragmentsSent += 1;
	    }
    if (pacedClampEvents_ > clampEventsBeforePacket) {
      pacedClampPackets_ += 1;
    }
	    return fragmentsSent;
	  }

  void syncRetransmitCacheGeneration(const MediaCryptoSnapshot& crypto) {
    const std::uint64_t generation = crypto.enabled ? crypto.generation : 0;
    if (!hasPacketCacheGeneration_) {
      packetCacheGeneration_ = generation;
      hasPacketCacheGeneration_ = true;
      return;
    }
    if (generation == packetCacheGeneration_) return;

    const std::size_t dropped = packetCache_.size();
    packetCache_.clear();
    packetCacheBytes_ = 0;
    packetCacheOrder_.clear();
    windowCacheResets_ += 1;
    windowCacheDroppedPackets_ += dropped;
    std::cerr << "SNU1_RETRANSMIT_CACHE_RESET generation=" << packetCacheGeneration_
              << " nextGeneration=" << generation
              << " droppedPackets=" << dropped
              << " nextPacketId=" << nextPacketId_
              << "\n";
    packetCacheGeneration_ = generation;
  }

  void syncMediaAuthEpoch(const MediaCryptoSnapshot& crypto, const char* media) {
    if (!crypto.enabled) {
      mediaAuthSequence_ = 0;
      mediaAuthEpoch_ = 0;
      hasMediaAuthEpoch_ = false;
      return;
    }
    if (hasMediaAuthEpoch_ && mediaAuthEpoch_ == crypto.epoch) return;
    mediaAuthEpoch_ = crypto.epoch;
    mediaAuthSequence_ = 0;
    hasMediaAuthEpoch_ = true;
    std::cerr << "SNMEDIA_AUTHSEQ_RESET media=" << media
              << " epoch=" << mediaAuthEpoch_
              << " generation=" << crypto.generation
              << "\n";
  }

  void paceDatagram(std::size_t datagramBytes,
                    std::chrono::steady_clock::time_point packetStartedAt,
                    std::chrono::microseconds packetBudget) {
    if (!pacingEnabled_ || bitrate_ == 0 || datagramBytes == 0) return;

    const auto now = std::chrono::steady_clock::now();
    constexpr auto maxBurstWindow = std::chrono::milliseconds(6);
    if (nextSendAt_ + maxBurstWindow < now) {
      nextSendAt_ = now - maxBurstWindow;
    }
    const bool waitRequired=pacingGroup_.waitRequired(gUltraLowLatency,
      std::chrono::ceil<std::chrono::microseconds>(nextSendAt_-now).count());
    if(nextSendAt_>now && !waitRequired) ++pacedGroupedDatagrams_;
    if (waitRequired) {
      auto sleepFor = nextSendAt_ - now;
      if (packetBudget.count() > 0) {
        const auto elapsed = std::chrono::duration_cast<std::chrono::microseconds>(now - packetStartedAt);
        if (elapsed >= packetBudget) {
          pacedClampMs_ += std::chrono::duration<double, std::milli>(sleepFor).count();
          pacedClampEvents_ += 1;
          nextSendAt_ = now;
          sleepFor = std::chrono::steady_clock::duration::zero();
        } else {
          const auto remaining = std::chrono::duration_cast<std::chrono::steady_clock::duration>(
            packetBudget - elapsed);
          if (sleepFor > remaining) {
            pacedClampMs_ += std::chrono::duration<double, std::milli>(sleepFor - remaining).count();
            pacedClampEvents_ += 1;
            nextSendAt_ = now + remaining;
            sleepFor = remaining;
          }
        }
      }
      if (sleepFor > std::chrono::steady_clock::duration::zero()) {
        const auto waitStartedAt = std::chrono::steady_clock::now();
        const auto deadline = nextSendAt_;
        preciseWait_.until(deadline);
        ++pacedWaitCalls_;
        pacingGroup_.waited();
        const auto finished = std::chrono::steady_clock::now();
        // Measure actual waiting, including OS overshoot, not requested sleep.
        pacedSleepMs_ += std::chrono::duration<double, std::milli>(finished - waitStartedAt).count();
        if (finished > deadline) {
          pacedOvershootMs_ += std::chrono::duration<double, std::milli>(finished - deadline).count();
        }
      }
    }

    const double datagramSeconds = (static_cast<double>(datagramBytes) * 8.0) /
      static_cast<double>(std::max<std::uint32_t>(bitrate_, 1000000));
    const auto spacing = std::chrono::duration_cast<std::chrono::steady_clock::duration>(
      std::chrono::duration<double>(datagramSeconds));
    // Preserve the bounded burst credit in Ultra instead of adding another
    // sleep after every datagram (Windows timer granularity can amplify it).
    nextSendAt_ = (gUltraLowLatency ? nextSendAt_ : std::max(nextSendAt_, std::chrono::steady_clock::now())) + spacing;
    pacingGroup_.datagram();
  }

  SOCKET socket_ = INVALID_SOCKET;
  std::uint64_t nextPacketId_ = 1;
  std::map<std::uint64_t, PacketCacheEntry> packetCache_;
  std::deque<std::uint64_t> packetCacheOrder_;
  std::size_t packetCacheBytes_ = 0;
  static constexpr std::size_t maxPacketCache_ = 32;
  std::uint64_t retransmittedPackets_ = 0;
  std::uint64_t packetCacheGeneration_ = 0;
  std::uint64_t windowCacheResets_ = 0;
  std::uint64_t windowCacheDroppedPackets_ = 0;
  std::uint32_t bitrate_ = 28000000;
  bool pacingEnabled_ = true;
  bool hasPacketCacheGeneration_ = false;
  std::shared_ptr<MediaCryptoState> mediaCrypto_;
  std::uint64_t mediaAuthSequence_ = 0;
  std::uint64_t mediaAuthEpoch_ = 0;
  bool hasMediaAuthEpoch_ = false;
  std::chrono::steady_clock::time_point nextSendAt_;
  sanser::WindowsPreciseWait preciseWait_;
  sanser::PacingGroup pacingGroup_;
  double pacedSleepMs_ = 0.0;
  double pacedOvershootMs_ = 0.0;
  double socketSendMs_ = 0.0;
  std::uint64_t pacedWaitCalls_=0,pacedGroupedDatagrams_=0;
  decltype(&::send) sendFunction_=::send;
  std::uint64_t sendTransientErrors_=0;
  double pacedClampMs_ = 0.0;
  std::uint64_t pacedClampEvents_ = 0;
  std::uint64_t pacedClampPackets_ = 0;
};

using Microsoft::WRL::ComPtr;

enum class WasapiSampleFormat {
  Float32,
  Pcm16,
  Pcm24,
  Pcm32
};

struct WasapiFormatInfo {
  WasapiSampleFormat sampleFormat = WasapiSampleFormat::Float32;
  std::uint16_t channels = 0;
  std::uint32_t sampleRate = 0;
  std::uint16_t bitsPerSample = 0;
};

class UdpAudioClient {
public:
  explicit UdpAudioClient(const std::string& endpoint, std::shared_ptr<MediaCryptoState> mediaCrypto = {},
                          decltype(&::send) sendFunction=::send)
    : sendFunction_(sendFunction),mediaCrypto_(std::move(mediaCrypto)) {
    const auto separator = endpoint.rfind(':');
    if (separator == std::string::npos || separator == 0 || separator == endpoint.size() - 1) {
      throw std::runtime_error("--audio-udp-connect must be HOST:PORT");
    }
    const std::string host = endpoint.substr(0, separator);
    const std::string port = endpoint.substr(separator + 1);

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_protocol = IPPROTO_UDP;

    addrinfo* results = nullptr;
    const int lookup = getaddrinfo(host.c_str(), port.c_str(), &hints, &results);
    if (lookup != 0) {
      throw std::runtime_error("getaddrinfo failed for " + endpoint + ": " + std::to_string(lookup));
    }

    for (addrinfo* item = results; item; item = item->ai_next) {
      SOCKET candidate = socket(item->ai_family, item->ai_socktype, item->ai_protocol);
      if (candidate == INVALID_SOCKET) continue;

      if (connect(candidate, item->ai_addr, static_cast<int>(item->ai_addrlen)) == 0) {
        socket_ = candidate;
        break;
      }

      closesocket(candidate);
    }
    freeaddrinfo(results);

    if (socket_ == INVALID_SOCKET) {
      throw std::runtime_error("Could not connect --audio-udp-connect to " + endpoint +
                               ", WSA error " + std::to_string(WSAGetLastError()));
    }

    int sendBufferBytes = 1024 * 1024;
    setsockopt(socket_, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<const char*>(&sendBufferBytes), sizeof(sendBufferBytes));
    const MediaCryptoSnapshot crypto = mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{};
    std::cerr << "SNA1 audio UDP connected " << endpoint
              << " mediaCrypto=" << (crypto.enabled ? "SNA2+ChaCha20" : "off")
              << " mediaEpoch=" << crypto.epoch
              << "\n";
  }

  ~UdpAudioClient() {
    if (socket_ != INVALID_SOCKET) {
      closesocket(socket_);
    }
  }

  UdpAudioClient(const UdpAudioClient&) = delete;
  UdpAudioClient& operator=(const UdpAudioClient&) = delete;

  void resetCapture() {
    // Keep the authenticated transport sequence monotonic across a local
    // device restart; discard only partial PCM and codec history.
    if(opusPacketizer_) opusPacketizer_->reset();
    if(opusEncoder_) opusEncoder_->reset();
    opusNextUnix_=0;
  }

  std::uint32_t sendStereoFloat(std::uint32_t sampleRate,
                                const float* samples,
                                std::uint32_t frameCount,
                                bool usePcm16,bool useOpus=false) {
    if (socket_ == INVALID_SOCKET || !samples || frameCount == 0) return 0;
    if(useOpus) {
      if(!opusEncoder_) {
        opusEncoder_=std::make_unique<sanser::audio::Encoder>();
        opusPacketizer_=std::make_unique<sanser::audio::Packetizer>([this](const sanser::audio::Samples& block) { sendOpus(block); });
        std::cerr<<"SNA1_AUDIO_WIRE_FORMAT format=opus authMagic=SNA6 rate=48000 channels=2 frameMs=5 bitrate=96000\n";
      }
      syncMediaAuthEpoch(mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{},"audio");
      const auto before=opusPacketsSent_;
      if(!opusPacketizer_->push({samples,static_cast<std::size_t>(frameCount)*2},sampleRate)) return 0;
      return static_cast<std::uint32_t>(opusPacketsSent_-before);
    }

    constexpr std::uint16_t channels = 2;
    constexpr std::size_t maxPayloadBytes = 1152;
    const std::size_t bytesPerSample = usePcm16 ? sizeof(std::int16_t) : sizeof(float);
    const std::size_t bytesPerFrame = channels * bytesPerSample;
    const std::uint32_t maxFramesPerPacket = static_cast<std::uint32_t>(maxPayloadBytes / bytesPerFrame);
    if (!hasWireFormat_ || usePcm16 != pcm16WireFormat_) {
      hasWireFormat_ = true;
      pcm16WireFormat_ = usePcm16;
      std::cerr << "SNA1_AUDIO_WIRE_FORMAT format=" << (usePcm16 ? "pcm16" : "float32")
                << " unauthMagic=" << (usePcm16 ? "SNA3" : "SNA1")
                << " authMagic=" << (usePcm16 ? "SNA4" : "SNA2")
                << " bytesPerFrame=" << bytesPerFrame
                << "\n";
    }
    std::uint32_t sentPackets = 0;
    std::uint32_t offsetFrames = 0;
    while (offsetFrames < frameCount) {
      const std::uint32_t chunkFrames = std::min<std::uint32_t>(frameCount - offsetFrames, maxFramesPerPacket);
      const std::uint32_t payloadSize = chunkFrames * static_cast<std::uint32_t>(bytesPerFrame);
      const float* chunkSamples = samples + static_cast<std::size_t>(offsetFrames) * channels;

      std::array<std::uint8_t, sizeof(AudioAuthenticatedPacketHeader) + maxPayloadBytes> datagram{};
      int datagramSize = 0;
      const MediaCryptoSnapshot crypto = mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{};
      syncMediaAuthEpoch(crypto, "audio");
      if (crypto.enabled) {
        AudioAuthenticatedPacketHeader header{};
        if (usePcm16) std::memcpy(header.magic, "SNA4", 4);
        header.channels = channels;
        header.sampleRate = sampleRate;
        header.frameCount = chunkFrames;
        header.sequence = nextSequence_++;
        header.hostUnixMicros = unixMicros();
        header.payloadSize = payloadSize;
        header.authSeq = ++mediaAuthSequence_;
        header.authEpoch = crypto.epoch;

        std::memcpy(datagram.data(), &header, sizeof(header));
        writeAudioPayload(datagram.data() + sizeof(header),
                          chunkSamples,
                          static_cast<std::size_t>(chunkFrames) * channels,
                          usePcm16);
        datagramSize = static_cast<int>(sizeof(header) + payloadSize);
        chacha20Xor(datagram.data() + sizeof(header), payloadSize, crypto.audioCryptoKey, "audio", header.authSeq);
        writeUdpAuthTag(crypto.audioAuthKey,
                        "audio",
                        datagram,
                        static_cast<std::size_t>(datagramSize),
                        offsetof(AudioAuthenticatedPacketHeader, authTag));
      } else {
        AudioPacketHeader header{};
        if (usePcm16) std::memcpy(header.magic, "SNA3", 4);
        header.channels = channels;
        header.sampleRate = sampleRate;
        header.frameCount = chunkFrames;
        header.sequence = nextSequence_++;
        header.hostUnixMicros = unixMicros();
        header.payloadSize = payloadSize;

        std::memcpy(datagram.data(), &header, sizeof(header));
        writeAudioPayload(datagram.data() + sizeof(header),
                          chunkSamples,
                          static_cast<std::size_t>(chunkFrames) * channels,
                          usePcm16);
        datagramSize = static_cast<int>(sizeof(header) + payloadSize);
      }
      int sent = 0;
      if (gSingleSocketMode && gUdpMainSocket != INVALID_SOCKET) {
        std::vector<std::uint8_t> sendBuf;
        sendBuf.resize(1 + datagramSize);
        sendBuf[0] = 0x01; // Audio Byte
        std::memcpy(sendBuf.data() + 1, datagram.data(), datagramSize);
        
        std::lock_guard<std::mutex> lock(gUdpMainSocketMutex);
        sent = sendFunction_(gUdpMainSocket,
                    reinterpret_cast<const char*>(sendBuf.data()),
                    static_cast<int>(sendBuf.size()),
                    0);
        if (sent > 0) sent -= 1;
      } else {
        sent = sendFunction_(socket_,
                    reinterpret_cast<const char*>(datagram.data()),
                    datagramSize,
                    0);
      }
      if (!sentAudio(sent,datagramSize)) {
        offsetFrames += chunkFrames;
        continue;
      }
      sentPackets += 1;
      audioDatagramBytes_+=static_cast<std::uint64_t>(datagramSize);
      offsetFrames += chunkFrames;
    }
    return sentPackets;
  }
  std::uint64_t audioDatagramBytes() const { return audioDatagramBytes_; }
  std::uint64_t audioSendDrops() const { return audioSendDrops_; }

private:
  bool sentAudio(int sent,int expected) {
    if(sent==expected) return true;
    const int error=sent==SOCKET_ERROR ? WSAGetLastError() : 0;
    if(sent==SOCKET_ERROR && sanser::udp::transientSendError(error)) {
        // Realtime UDP loss must not permanently kill the capture thread.
        // Retire this sequence and let the receiver conceal a bounded gap.
        if(++audioSendDrops_==1 || audioSendDrops_%200==0)
          std::cerr<<"SNA1_AUDIO_SEND_DROP drops="<<audioSendDrops_<<" error="<<error<<"\n";
        return false;
    }
    throw std::runtime_error("Audio UDP send failed, WSA error "+std::to_string(error));
  }
  void sendOpus(const sanser::audio::Samples& samples) {
    const auto crypto=mediaCrypto_ ? mediaCrypto_->snapshot() : MediaCryptoSnapshot{};
    syncMediaAuthEpoch(crypto,"audio");
    const auto sequence=nextSequence_++;
    const auto encoded=sanser::audio::pack({sequence,(sequence-1)*sanser::audio::frames,0,opusEncoder_->encode(samples)});
    const auto now=unixMicros();
    if(!opusNextUnix_ || now>opusNextUnix_+100000) opusNextUnix_=now>5000 ? now-5000 : now;
    std::array<std::uint8_t,sizeof(AudioAuthenticatedPacketHeader)+1020> datagram{};
    std::size_t size=0;
    if(crypto.enabled) {
      AudioAuthenticatedPacketHeader header{}; std::memcpy(header.magic,"SNA6",4);
      header.sampleRate=48000; header.frameCount=240; header.sequence=sequence; header.hostUnixMicros=opusNextUnix_;
      header.payloadSize=static_cast<std::uint32_t>(encoded.size()); header.authSeq=++mediaAuthSequence_; header.authEpoch=crypto.epoch;
      std::memcpy(datagram.data(),&header,sizeof(header)); std::memcpy(datagram.data()+sizeof(header),encoded.data(),encoded.size()); size=sizeof(header)+encoded.size();
      chacha20Xor(datagram.data()+sizeof(header),encoded.size(),crypto.audioCryptoKey,"audio",header.authSeq);
      writeUdpAuthTag(crypto.audioAuthKey,"audio",datagram,size,offsetof(AudioAuthenticatedPacketHeader,authTag));
    } else {
      AudioPacketHeader header{}; std::memcpy(header.magic,"SNA5",4);
      header.sampleRate=48000; header.frameCount=240; header.sequence=sequence; header.hostUnixMicros=opusNextUnix_;
      header.payloadSize=static_cast<std::uint32_t>(encoded.size());
      std::memcpy(datagram.data(),&header,sizeof(header)); std::memcpy(datagram.data()+sizeof(header),encoded.data(),encoded.size()); size=sizeof(header)+encoded.size();
    }
    opusNextUnix_+=5000;
    int sent;
    if(gSingleSocketMode && gUdpMainSocket!=INVALID_SOCKET) {
      std::vector<std::uint8_t> multiplexed{0x01}; multiplexed.insert(multiplexed.end(),datagram.begin(),datagram.begin()+static_cast<std::ptrdiff_t>(size));
      std::lock_guard lock(gUdpMainSocketMutex); sent=sendFunction_(gUdpMainSocket,reinterpret_cast<const char*>(multiplexed.data()),static_cast<int>(multiplexed.size()),0); if(sent>0) --sent;
    } else sent=sendFunction_(socket_,reinterpret_cast<const char*>(datagram.data()),static_cast<int>(size),0);
    if(!sentAudio(sent,static_cast<int>(size))) return;
    ++opusPacketsSent_;
    audioDatagramBytes_+=size;
  }
  static std::int16_t floatToPcm16(float value) {
    const float clamped = std::clamp(value, -1.0f, 1.0f);
    const float scale = clamped < 0.0f ? 32768.0f : 32767.0f;
    const auto quantized = static_cast<std::int32_t>(std::lround(clamped * scale));
    return static_cast<std::int16_t>(std::clamp<std::int32_t>(quantized, -32768, 32767));
  }

  static void writeAudioPayload(std::uint8_t* target,
                                const float* samples,
                                std::size_t sampleCount,
                                bool usePcm16) {
    if (!usePcm16) {
      std::memcpy(target, samples, sampleCount * sizeof(float));
      return;
    }
    for (std::size_t i = 0; i < sampleCount; ++i) {
      const std::int16_t sample = floatToPcm16(samples[i]);
      std::memcpy(target + i * sizeof(sample), &sample, sizeof(sample));
    }
  }

  void syncMediaAuthEpoch(const MediaCryptoSnapshot& crypto, const char* media) {
    if (!crypto.enabled) {
      mediaAuthSequence_ = 0;
      mediaAuthEpoch_ = 0;
      hasMediaAuthEpoch_ = false;
      return;
    }
    if (hasMediaAuthEpoch_ && mediaAuthEpoch_ == crypto.epoch) return;
    const std::uint64_t previousNextSequence = nextSequence_;
    mediaAuthEpoch_ = crypto.epoch;
    mediaAuthSequence_ = 0;
    nextSequence_ = 1;
    opusNextUnix_=0;
    if(opusEncoder_) opusEncoder_->reset();
    if(opusPacketizer_) opusPacketizer_->reset();
    hasMediaAuthEpoch_ = true;
    std::cerr << "SNMEDIA_AUTHSEQ_RESET media=" << media
              << " epoch=" << mediaAuthEpoch_
              << " generation=" << crypto.generation
              << "\n";
    std::cerr << "SNA1_AUDIO_SEQUENCE_RESET epoch=" << mediaAuthEpoch_
              << " generation=" << crypto.generation
              << " previousNextSequence=" << previousNextSequence
              << " nextSequence=" << nextSequence_
              << "\n";
  }

  SOCKET socket_ = INVALID_SOCKET;
  decltype(&::send) sendFunction_=::send;
  std::uint64_t nextSequence_ = 1;
  std::shared_ptr<MediaCryptoState> mediaCrypto_;
  std::uint64_t mediaAuthSequence_ = 0;
  std::uint64_t mediaAuthEpoch_ = 0;
  bool hasMediaAuthEpoch_ = false;
  bool hasWireFormat_ = false;
  std::unique_ptr<sanser::audio::Encoder> opusEncoder_;
  std::unique_ptr<sanser::audio::Packetizer> opusPacketizer_;
  std::uint64_t opusPacketsSent_=0,opusNextUnix_=0;
  std::uint64_t audioDatagramBytes_=0;
  std::uint64_t audioSendDrops_=0;
  bool pcm16WireFormat_ = false;
};

class WasapiLoopbackAudioSender {
public:
  explicit WasapiLoopbackAudioSender(std::string endpoint, std::shared_ptr<MediaCryptoState> mediaCrypto = {})
    : endpoint_(std::move(endpoint)),
      mediaCrypto_(std::move(mediaCrypto)),
      worker_(&WasapiLoopbackAudioSender::run, this) {}

  ~WasapiLoopbackAudioSender() {
    running_ = false;
    HANDLE event = wakeEvent_.load();
    if (event) SetEvent(event);
    if (worker_.joinable()) {
      worker_.join();
    }
  }

  WasapiLoopbackAudioSender(const WasapiLoopbackAudioSender&) = delete;
  WasapiLoopbackAudioSender& operator=(const WasapiLoopbackAudioSender&) = delete;

private:
  class WasapiRestartError : public std::runtime_error {
  public:
    explicit WasapiRestartError(const std::string& message) : std::runtime_error(message) {}
  };

  static bool isRecoverableWasapiHr(HRESULT hr) {
    switch (hr) {
      case AUDCLNT_E_DEVICE_INVALIDATED:
      case AUDCLNT_E_RESOURCES_INVALIDATED:
      case AUDCLNT_E_SERVICE_NOT_RUNNING:
      case AUDCLNT_E_ENDPOINT_CREATE_FAILED:
        return true;
      default:
        return false;
    }
  }

  static void requireHr(HRESULT hr, const char* label) {
    if (FAILED(hr)) {
      std::ostringstream out;
      out << label << " failed hr=0x" << std::hex << static_cast<unsigned long>(hr);
      if (isRecoverableWasapiHr(hr)) {
        throw WasapiRestartError(out.str());
      }
      throw std::runtime_error(out.str());
    }
  }

  static WasapiSampleFormat pcmFormatForBits(std::uint16_t bitsPerSample) {
    switch (bitsPerSample) {
      case 16: return WasapiSampleFormat::Pcm16;
      case 24: return WasapiSampleFormat::Pcm24;
      case 32: return WasapiSampleFormat::Pcm32;
      default:
        throw std::runtime_error("Unsupported WASAPI PCM bits=" + std::to_string(bitsPerSample));
    }
  }

  static WasapiFormatInfo inspectFormat(const WAVEFORMATEX* format) {
    if (!format) throw std::runtime_error("WASAPI mix format is null.");

    WasapiFormatInfo info;
    info.channels = format->nChannels;
    info.sampleRate = format->nSamplesPerSec;
    info.bitsPerSample = format->wBitsPerSample;

    if (format->wFormatTag == WAVE_FORMAT_IEEE_FLOAT && format->wBitsPerSample == 32) {
      info.sampleFormat = WasapiSampleFormat::Float32;
      return info;
    }
    if (format->wFormatTag == WAVE_FORMAT_PCM && format->wBitsPerSample == 16) {
      info.sampleFormat = WasapiSampleFormat::Pcm16;
      return info;
    }
    if (format->wFormatTag == WAVE_FORMAT_PCM &&
        (format->wBitsPerSample == 24 || format->wBitsPerSample == 32)) {
      info.sampleFormat = pcmFormatForBits(format->wBitsPerSample);
      return info;
    }
    if (format->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
        format->cbSize >= sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)) {
      const auto* extensible = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(format);
      if (IsEqualGUID(extensible->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) &&
          format->wBitsPerSample == 32) {
        info.sampleFormat = WasapiSampleFormat::Float32;
        return info;
      }
      if (IsEqualGUID(extensible->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) &&
          format->wBitsPerSample == 16) {
        info.sampleFormat = WasapiSampleFormat::Pcm16;
        return info;
      }
      if (IsEqualGUID(extensible->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) &&
          (format->wBitsPerSample == 24 || format->wBitsPerSample == 32)) {
        info.sampleFormat = pcmFormatForBits(format->wBitsPerSample);
        return info;
      }
    }

    throw std::runtime_error("Unsupported WASAPI mix format tag=" + std::to_string(format->wFormatTag) +
                             " bits=" + std::to_string(format->wBitsPerSample));
  }

  static const char* formatLabel(WasapiSampleFormat format) {
    switch (format) {
      case WasapiSampleFormat::Float32: return "float32";
      case WasapiSampleFormat::Pcm16: return "pcm16";
      case WasapiSampleFormat::Pcm24: return "pcm24";
      case WasapiSampleFormat::Pcm32: return "pcm32";
    }
    return "unknown";
  }

  static float sampleAt(const BYTE* data,
                        const WasapiFormatInfo& format,
                        std::uint32_t frame,
                        std::uint16_t channel) {
    const std::size_t sampleIndex = static_cast<std::size_t>(frame) * format.channels + channel;
    switch (format.sampleFormat) {
      case WasapiSampleFormat::Float32:
        return reinterpret_cast<const float*>(data)[sampleIndex];
      case WasapiSampleFormat::Pcm16:
        return static_cast<float>(reinterpret_cast<const std::int16_t*>(data)[sampleIndex]) / 32768.0f;
      case WasapiSampleFormat::Pcm24: {
        const std::size_t byteIndex = sampleIndex * 3;
        std::int32_t sample = static_cast<std::int32_t>(data[byteIndex]) |
          (static_cast<std::int32_t>(data[byteIndex + 1]) << 8) |
          (static_cast<std::int32_t>(data[byteIndex + 2]) << 16);
        if (sample & 0x800000) {
          sample |= ~0xFFFFFF;
        }
        return static_cast<float>(sample) / 8388608.0f;
      }
      case WasapiSampleFormat::Pcm32:
        return static_cast<float>(reinterpret_cast<const std::int32_t*>(data)[sampleIndex]) / 2147483648.0f;
    }
    return 0.0f;
  }

  static void convertToStereoFloat(const BYTE* data,
                                   std::uint32_t frameCount,
                                   const WasapiFormatInfo& format,
                                   bool silent,
                                   std::vector<float>& output) {
    output.assign(static_cast<std::size_t>(frameCount) * 2, 0.0f);
    if (silent || !data) return;

    for (std::uint32_t frame = 0; frame < frameCount; ++frame) {
      const float left = sampleAt(data, format, frame, 0);
      const float right = format.channels > 1
        ? sampleAt(data, format, frame, 1)
        : left;
      output[static_cast<std::size_t>(frame) * 2] = std::clamp(left, -1.0f, 1.0f);
      output[static_cast<std::size_t>(frame) * 2 + 1] = std::clamp(right, -1.0f, 1.0f);
    }
  }

  static const char* roleLabel(ERole role) {
    switch (role) {
      case eConsole: return "console";
      case eMultimedia: return "multimedia";
      case eCommunications: return "communications";
      default: return "unknown";
    }
  }

  static double referenceTimeToMs(REFERENCE_TIME value) {
    return static_cast<double>(value) / 10000.0;
  }

  static ComPtr<IMMDevice> defaultRenderEndpoint(IMMDeviceEnumerator* enumerator, ERole* selectedRole) {
    if (!enumerator) throw std::runtime_error("WASAPI device enumerator is null.");

    const std::array<ERole, 3> roles{eConsole, eMultimedia, eCommunications};
    HRESULT lastHr = E_FAIL;
    for (ERole role : roles) {
      ComPtr<IMMDevice> device;
      const HRESULT hr = enumerator->GetDefaultAudioEndpoint(eRender, role, device.GetAddressOf());
      if (SUCCEEDED(hr) && device) {
        if (selectedRole) *selectedRole = role;
        return device;
      }
      lastHr = hr;
    }

    std::ostringstream out;
    out << "GetDefaultAudioEndpoint failed for all render roles hr=0x"
        << std::hex << static_cast<unsigned long>(lastHr);
    throw WasapiRestartError(out.str());
  }

  void runCaptureSession(UdpAudioClient& audioClient, IMMDeviceEnumerator* enumerator) {
    HANDLE event = nullptr;
    HANDLE avrtHandle = nullptr;
    DWORD avrtTaskIndex = 0;
    WAVEFORMATEX* mixFormat = nullptr;
    bool wasapiStarted = false;
    ComPtr<IAudioClient> wasapiClient;

    auto cleanup = [&]() {
      if (wasapiStarted && wasapiClient) {
        wasapiClient->Stop();
        wasapiStarted = false;
      }
      wakeEvent_ = nullptr;
      if (avrtHandle) {
        AvRevertMmThreadCharacteristics(avrtHandle);
        avrtHandle = nullptr;
      }
      if (event) {
        CloseHandle(event);
        event = nullptr;
      }
      if (mixFormat) {
        CoTaskMemFree(mixFormat);
        mixFormat = nullptr;
      }
    };

    try {
      ERole selectedRole = eConsole;
      ComPtr<IMMDevice> device = defaultRenderEndpoint(enumerator, &selectedRole);
      LPWSTR endpointId=nullptr;
      requireHr(device->GetId(&endpointId),"IMMDevice::GetId");
      const std::wstring captureEndpoint=endpointId ? endpointId : L"";
      CoTaskMemFree(endpointId);
      sanser::audio::LoopbackRouteWatch routeWatch(captureEndpoint);
      audioClient.resetCapture();
      sanser::AudioContinuity continuity;
      bool firstBlock=true;

      requireHr(device->Activate(__uuidof(IAudioClient),
                                 CLSCTX_ALL,
                                 nullptr,
                                 reinterpret_cast<void**>(wasapiClient.GetAddressOf())),
                "IMMDevice::Activate(IAudioClient)");

      requireHr(wasapiClient->GetMixFormat(&mixFormat), "IAudioClient::GetMixFormat");
      const WasapiFormatInfo format = inspectFormat(mixFormat);
      if (format.channels == 0 || format.channels > 8 || format.sampleRate == 0) {
        throw std::runtime_error("Unsupported WASAPI channel/rate combination.");
      }

      REFERENCE_TIME defaultPeriod = 0;
      REFERENCE_TIME minimumPeriod = 0;
      requireHr(wasapiClient->GetDevicePeriod(&defaultPeriod, &minimumPeriod), "IAudioClient::GetDevicePeriod");
      REFERENCE_TIME bufferDuration = defaultPeriod > 0 ? std::max<REFERENCE_TIME>(defaultPeriod * 2, 100000) : 200000;
      if (minimumPeriod > 0) {
        bufferDuration = std::max(bufferDuration, minimumPeriod);
      }

      requireHr(wasapiClient->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                         AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
                                         bufferDuration,
                                         0,
                                         mixFormat,
                                         nullptr),
                "IAudioClient::Initialize(loopback)");

      event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
      if (!event) {
        throw std::runtime_error("CreateEventW for WASAPI audio failed.");
      }
      wakeEvent_ = event;
      requireHr(wasapiClient->SetEventHandle(event), "IAudioClient::SetEventHandle");

      ComPtr<IAudioCaptureClient> captureClient;
      requireHr(wasapiClient->GetService(__uuidof(IAudioCaptureClient),
                                         reinterpret_cast<void**>(captureClient.GetAddressOf())),
                "IAudioClient::GetService(IAudioCaptureClient)");

      avrtHandle = AvSetMmThreadCharacteristicsW(L"Audio", &avrtTaskIndex);
      if (avrtHandle) {
        AvSetMmThreadPriority(avrtHandle, AVRT_PRIORITY_CRITICAL);
      }
      requireHr(wasapiClient->Start(), "IAudioClient::Start");
      wasapiStarted = true;
      std::cerr << "SNA1_AUDIO_CAPTURE sampleRate=" << format.sampleRate
                << " sourceChannels=" << format.channels
                << " sendChannels=2"
                << " format=" << formatLabel(format.sampleFormat)
                << " bits=" << format.bitsPerSample
                << " role=" << roleLabel(selectedRole)
                << " devicePeriodMs=" << std::fixed << std::setprecision(2) << referenceTimeToMs(defaultPeriod)
                << " minimumPeriodMs=" << referenceTimeToMs(minimumPeriod)
                << " bufferMs=" << referenceTimeToMs(bufferDuration)
                << "\n";

      std::vector<float> stereoSamples;
      auto statsStartedAt = std::chrono::steady_clock::now();
      std::uint64_t statsPackets = 0;
      std::uint64_t statsFrames = 0;
      std::uint64_t statsBytes = 0;
      std::uint64_t statsPcm16Frames = 0;
      std::uint64_t statsFloat32Frames = 0;
      std::uint64_t statsOpusFrames = 0;
      std::uint64_t statsSilentFrames = 0;
      std::uint64_t statsDiscontinuityFrames = 0;
      std::uint64_t statsDiscontinuityPackets = 0;
      std::uint64_t statsTimeouts = 0;

      while (running_) {
        const DWORD wait = WaitForSingleObject(event, 200);
        if (!running_) break;
        if (wait == WAIT_TIMEOUT) {
          statsTimeouts += 1;
        } else if (wait != WAIT_OBJECT_0) {
          throw WasapiRestartError("WASAPI audio wait failed.");
        }
        if(routeWatch.changed(std::chrono::steady_clock::now(),[&]() -> std::optional<std::wstring> {
          auto current=defaultRenderEndpoint(enumerator,nullptr);
          LPWSTR id=nullptr;
          requireHr(current->GetId(&id),"IMMDevice::GetId(current)");
          std::wstring result=id ? id : L"";
          CoTaskMemFree(id);
          return result;
        })) throw WasapiRestartError("default-render-route-changed");

        UINT32 packetFrames = 0;
        requireHr(captureClient->GetNextPacketSize(&packetFrames), "IAudioCaptureClient::GetNextPacketSize");
        while (packetFrames > 0 && running_) {
          BYTE* data = nullptr;
          UINT32 frameCount = 0;
          DWORD flags = 0;
          requireHr(captureClient->GetBuffer(&data, &frameCount, &flags, nullptr, nullptr),
                    "IAudioCaptureClient::GetBuffer");
          const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0;
          const bool discontinuity = (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) != 0;
          convertToStereoFloat(data, frameCount, format, silent, stereoSamples);
          requireHr(captureClient->ReleaseBuffer(frameCount), "IAudioCaptureClient::ReleaseBuffer");
          continuity.floats(reinterpret_cast<std::uint8_t*>(stereoSamples.data()),frameCount,2,format.sampleRate,
            firstBlock || discontinuity);
          firstBlock=false;
          const bool usePcm16 = gClientAudioPcm16.load(std::memory_order_acquire);
          const bool useOpus = gClientAudioOpus.load(std::memory_order_acquire);
          const auto audioBytesBefore=audioClient.audioDatagramBytes();
          statsPackets += audioClient.sendStereoFloat(format.sampleRate,
                                                      stereoSamples.data(),
                                                      frameCount,
                                                      usePcm16,useOpus);
          statsFrames += frameCount;
          statsBytes += audioClient.audioDatagramBytes()-audioBytesBefore;
          if(useOpus) statsOpusFrames+=frameCount;
          else if (usePcm16) {
            statsPcm16Frames += frameCount;
          } else {
            statsFloat32Frames += frameCount;
          }
          if (silent) statsSilentFrames += frameCount;
          if (discontinuity) {
            statsDiscontinuityFrames += frameCount;
            statsDiscontinuityPackets += 1;
          }
          requireHr(captureClient->GetNextPacketSize(&packetFrames), "IAudioCaptureClient::GetNextPacketSize");
        }

        const auto statsNow = std::chrono::steady_clock::now();
        const double statsSeconds = std::chrono::duration<double>(statsNow - statsStartedAt).count();
        if (statsSeconds >= 1.0) {
          const double kbps = static_cast<double>(statsBytes) * 8.0 / statsSeconds / 1000.0;
          std::cerr << "SNA1_AUDIO_STATS packets=" << statsPackets
                    << " frames=" << statsFrames
                    << " kbps=" << std::fixed << std::setprecision(1) << kbps
                    << " pcm16Frames=" << statsPcm16Frames
                    << " opusFrames=" << statsOpusFrames
                    << " float32Frames=" << statsFloat32Frames
                    << " silentFrames=" << statsSilentFrames
                    << " discontinuityPackets=" << statsDiscontinuityPackets
                    << " discontinuityFrames=" << statsDiscontinuityFrames
                    << " timeouts=" << statsTimeouts
                    << " audioSendDrops=" << audioClient.audioSendDrops()
                    << "\n";
          statsStartedAt = statsNow;
          statsPackets = 0;
          statsFrames = 0;
          statsBytes = 0;
          statsPcm16Frames = 0;
          statsFloat32Frames = 0;
          statsOpusFrames = 0;
          statsSilentFrames = 0;
          statsDiscontinuityFrames = 0;
          statsDiscontinuityPackets = 0;
          statsTimeouts = 0;
        }
      }
      cleanup();
    } catch (...) {
      cleanup();
      throw;
    }
  }

  void run() {
    HRESULT coinit = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool comInitialized = SUCCEEDED(coinit);
    if (coinit == RPC_E_CHANGED_MODE) {
      coinit = S_OK;
    }

    try {
      requireHr(coinit, "CoInitializeEx");

      UdpAudioClient audioClient(endpoint_, mediaCrypto_);
      sanser::audio::captureWithRecovery(running_,[&] {
        ComPtr<IMMDeviceEnumerator> enumerator;
        requireHr(CoCreateInstance(__uuidof(MMDeviceEnumerator),
                                 nullptr,
                                 CLSCTX_ALL,
                                 __uuidof(IMMDeviceEnumerator),
                                 reinterpret_cast<void**>(enumerator.GetAddressOf())),
                  "CoCreateInstance(MMDeviceEnumerator)");
        runCaptureSession(audioClient, enumerator.Get());
      },[&](std::chrono::milliseconds delay) {
          const auto wakeAt = std::chrono::steady_clock::now() + delay;
          while (running_ && std::chrono::steady_clock::now() < wakeAt) {
            std::this_thread::sleep_for(std::chrono::milliseconds(25));
          }
      },[](const std::exception& error,unsigned attempt,std::chrono::milliseconds delay) {
        std::cerr << "SNA1_AUDIO_RESTART attempt=" << attempt
                  << " delayMs=" << delay.count()
                  << " reason=\"" << error.what() << "\"\n";
      });
    } catch (const std::exception& error) {
      std::cerr << "SNA1_AUDIO_CAPTURE error: " << error.what() << "\n";
    }

    if (comInitialized) {
      CoUninitialize();
    }
  }

  std::string endpoint_;
  std::shared_ptr<MediaCryptoState> mediaCrypto_;
  std::atomic<bool> running_{true};
  std::atomic<HANDLE> wakeEvent_{nullptr};
  std::thread worker_;
};

// Keep the capture opt-in shared by production and its launcher regression.
// The callback is injectable so tests can use synthetic PCM instead of WASAPI.
template<class Start>
void startLegacyAudioSender(const Options& options,Start start) {
  if(!options.audioUdpConnect.empty()) start(options.audioUdpConnect);
}
#endif

void writePipeFrame(const FrameBgra& frame) {
  PipeFrameHeader header;
  header.width = frame.width;
  header.height = frame.height;
  header.stride = frame.stride;
  header.timestampMicros = nowMicros();
  header.payloadSize = static_cast<std::uint32_t>(frame.pixels.size());

  std::cout.write(reinterpret_cast<const char*>(&header), sizeof(header));
  std::cout.write(reinterpret_cast<const char*>(frame.pixels.data()), frame.pixels.size());
  std::cout.flush();
}

std::vector<std::uint8_t> makeEncodedPacketBytes(const EncodedVideoPacket& packet,
                                                 std::uint32_t width,
                                                 std::uint32_t height,
                                                 std::uint64_t sequence,
                                                 VideoCodec codec,
                                                 bool hardware) {
  EncodedPacketHeader header;
  header.codec = snvCodecId(codec);
  header.width = width;
  header.height = height;
  header.sequence = sequence;
  header.timestampMicros = packet.timestampMicros;
  header.durationMicros = packet.durationMicros;
  header.flags = (packet.keyframe ? 1u : 0u) | (hardware ? 2u : 0u);
  header.payloadSize = static_cast<std::uint32_t>(packet.payload.size());
  header.hostUnixMicros = unixMicros();

  std::vector<std::uint8_t> bytes(sizeof(header) + packet.payload.size());
  std::memcpy(bytes.data(), &header, sizeof(header));
  if (!packet.payload.empty()) {
    std::memcpy(bytes.data() + sizeof(header), packet.payload.data(), packet.payload.size());
  }
  return bytes;
}

void writeEncodedPacket(std::ostream& output,
                        const EncodedVideoPacket& packet,
                        std::uint32_t width,
                        std::uint32_t height,
                        std::uint64_t sequence,
                        VideoCodec codec,
                        bool hardware) {
  const auto bytes = makeEncodedPacketBytes(packet, width, height, sequence, codec, hardware);
  output.write(reinterpret_cast<const char*>(bytes.data()), bytes.size());
}

int runPipeMode(DesktopDuplicator& duplicator, const Options& options) {
#ifdef _WIN32
  _setmode(_fileno(stdout), _O_BINARY);
#endif
  const auto frameDelay = options.fps > 0
    ? std::chrono::microseconds(1000000 / options.fps)
    : std::chrono::microseconds(0);
  while (true) {
    const auto frameStartedAt = std::chrono::steady_clock::now();
    FrameBgra frame;
    if (duplicator.captureFrame(frame, 1000)) {
      writePipeFrame(frame);
    }

    if (frameDelay.count() > 0) {
      std::this_thread::sleep_until(frameStartedAt + frameDelay);
    }
  }
}

int runEncodeMode(DesktopDuplicator& duplicator, const Options& options) {
  if (options.outputFile.has_parent_path()) {
    std::filesystem::create_directories(options.outputFile.parent_path());
  }

  VideoEncodeOptions encodeOptions;
  encodeOptions.codec = options.codec;
  encodeOptions.outputFile = options.outputFile;
  encodeOptions.fps = options.fps;
  encodeOptions.bitrate = options.bitrate;
  encodeOptions.hardware = options.hardwareEncoder;

  MfVideoFileEncoder encoder(duplicator.width(), duplicator.height(), encodeOptions);

  std::cout << "Encoding " << options.frames << " frame(s) to "
            << options.outputFile.string() << " as " << videoCodecName(options.codec)
            << " at " << options.fps << " FPS, " << options.bitrate << " bps"
            << (options.hardwareEncoder ? " with hardware transforms requested" : " with software encoder")
            << "\n";

  std::uint32_t encoded = 0;
  while (encoded < options.frames) {
    const auto frameStartedAt = std::chrono::steady_clock::now();
    FrameBgra frame;
    if (!duplicator.captureFrame(frame, 1000)) {
      std::cout << "Timed out waiting for a changed frame.\n";
      continue;
    }

    encoder.writeFrame(frame);
    ++encoded;

    if (options.intervalMs > 0) {
      std::this_thread::sleep_for(std::chrono::milliseconds(options.intervalMs));
    } else if (options.fps > 0) {
      std::this_thread::sleep_until(frameStartedAt + std::chrono::microseconds(1000000 / options.fps));
    }
  }

  encoder.finalize();
  std::cout << "Wrote " << options.outputFile.string() << "\n";
  return 0;
}

#ifdef _WIN32
void putPixelBgra(FrameBgra& frame, int x, int y, std::uint8_t r, std::uint8_t g, std::uint8_t b) {
  if (x < 0 || y < 0 || x >= static_cast<int>(frame.width) || y >= static_cast<int>(frame.height)) return;
  auto* pixel = frame.pixels.data()
    + static_cast<std::size_t>(y) * frame.stride
    + static_cast<std::size_t>(x) * 4;
  pixel[0] = b;
  pixel[1] = g;
  pixel[2] = r;
  pixel[3] = 255;
}

void drawSoftwareCursor(FrameBgra& frame, const DesktopDuplicator& duplicator) {
  CURSORINFO cursorInfo{};
  cursorInfo.cbSize = sizeof(cursorInfo);
  if (!GetCursorInfo(&cursorInfo) || (cursorInfo.flags & CURSOR_SHOWING) == 0) return;

  const int originX = cursorInfo.ptScreenPos.x - static_cast<int>(duplicator.left());
  const int originY = cursorInfo.ptScreenPos.y - static_cast<int>(duplicator.top());
  if (frame.texture) {
    frame.cursorVisible = true;
    frame.cursorX = originX;
    frame.cursorY = originY;
    return;
  }
  if (originX < -24 || originY < -24 ||
      originX >= static_cast<int>(frame.width) ||
      originY >= static_cast<int>(frame.height)) {
    return;
  }

  std::vector<std::pair<int, int>> white;
  for (int y = 0; y <= 16; ++y) {
    const int maxX = std::min(8, y / 2 + 1);
    for (int x = 0; x <= maxX; ++x) white.emplace_back(x, y);
  }
  for (int y = 11; y <= 22; ++y) {
    for (int x = 3; x <= 5; ++x) white.emplace_back(x, y);
  }

  for (const auto& [x, y] : white) {
    for (int dy = -1; dy <= 1; ++dy) {
      for (int dx = -1; dx <= 1; ++dx) {
        putPixelBgra(frame, originX + x + dx, originY + y + dy, 0, 0, 0);
      }
    }
  }
  for (const auto& [x, y] : white) {
    putPixelBgra(frame, originX + x, originY + y, 255, 255, 255);
  }
}
#endif

int runEncodedPipeMode(DesktopDuplicator& duplicator, const Options& options) {
  if (options.codec == VideoCodec::Av1) {
    throw std::runtime_error("--encode-pipe currently supports h264 and hevc only.");
  }
  const bool hasNetworkVideo = !options.tcpConnect.empty() || !options.udpConnect.empty();
  if (hasNetworkVideo && !options.packetFile.empty()) {
    throw std::runtime_error("Use network video or --packet-file, not both.");
  }
  if (!options.tcpConnect.empty() && !options.udpConnect.empty()) {
    throw std::runtime_error("Use either --tcp-connect or --udp-connect, not both.");
  }
  if (!options.audioUdpConnect.empty() && !hasNetworkVideo) {
    throw std::runtime_error("--audio-udp-connect requires --tcp-connect or --udp-connect video.");
  }

  const std::uint32_t requestedFps = std::max<std::uint32_t>(options.fps, 1);
  const bool adaptiveFramePacing = hasNetworkVideo && options.intervalMs == 0 && options.fps > 0;
  const std::uint32_t maxAdaptiveFps = requestedFps;
  const std::uint32_t minAdaptiveFps = std::min<std::uint32_t>(
    maxAdaptiveFps,
    std::max<std::uint32_t>(15, maxAdaptiveFps / 2));
  const std::uint32_t maxAdaptiveBitrate = std::max<std::uint32_t>(options.bitrate, 1);
  const std::uint32_t minAdaptiveBitrate = std::min<std::uint32_t>(
    maxAdaptiveBitrate,
    std::max<std::uint32_t>(1000000, maxAdaptiveBitrate / 4));
  const bool startupWarmupEnabled = hasNetworkVideo && options.intervalMs == 0;
  std::uint32_t initialAdaptiveFps = requestedFps;
  // Warm up bandwidth separately; do not halve frame rate before measuring work.
  initialAdaptiveFps = std::clamp(initialAdaptiveFps, minAdaptiveFps, maxAdaptiveFps);

  std::uint32_t initialAdaptiveBitrate = maxAdaptiveBitrate;
  if (startupWarmupEnabled && maxAdaptiveBitrate > 8000000) {
    initialAdaptiveBitrate = std::clamp<std::uint32_t>(
      maxAdaptiveBitrate / 2,
      minAdaptiveBitrate,
      maxAdaptiveBitrate);
    initialAdaptiveBitrate = std::min<std::uint32_t>(initialAdaptiveBitrate, 20000000);
    initialAdaptiveBitrate = std::max<std::uint32_t>(initialAdaptiveBitrate, minAdaptiveBitrate);
  }

  std::unique_ptr<std::ofstream> packetFile;
  std::ostream* output = &std::cout;
#ifdef _WIN32
  std::unique_ptr<WinsockRuntime> winsock;
  std::unique_ptr<TcpClient> tcpClient;
  std::unique_ptr<TcpClient> controlClient;
  std::unique_ptr<UdpVideoClient> udpClient;
  std::unique_ptr<WasapiLoopbackAudioSender> audioSender;
  std::shared_ptr<MediaCryptoState> mediaCrypto = std::make_shared<MediaCryptoState>(options.sessionToken);
#endif

  if (!options.tcpConnect.empty()) {
#ifdef _WIN32
    winsock = std::make_unique<WinsockRuntime>();
    tcpClient = std::make_unique<TcpClient>(options.tcpConnect, options.controlConnect, options.sessionToken, mediaCrypto);
    tcpClient->startControlReceiver();
#else
    throw std::runtime_error("--tcp-connect is currently implemented for Windows host builds.");
#endif
  } else if (!options.udpConnect.empty()) {
#ifdef _WIN32
    winsock = std::make_unique<WinsockRuntime>();
    // The UDP client constructor starts the multiplexed control receiver, so
    // the mode must be selected before the socket is created.
    gSingleSocketMode = options.controlConnect.empty();
    udpClient = std::make_unique<UdpVideoClient>(options.udpConnect,
                                                 initialAdaptiveBitrate,
                                                 options.udpPacing,
                                                 mediaCrypto,
                                                 options.udpBindPort,
                                                 options.sessionToken);
    if (!options.controlConnect.empty()) {
      controlClient = std::make_unique<TcpClient>("", options.controlConnect, options.sessionToken, mediaCrypto);
      controlClient->startControlReceiver();
    } else {
      controlClient = std::make_unique<TcpClient>("", "", options.sessionToken, mediaCrypto);
      controlClient->startControlReceiver();
      std::cerr << "SNU1 UDP video is running in Single Socket UDP mode (control multiplexed).\n";
    }
#else
    throw std::runtime_error("--udp-connect is currently implemented for Windows host builds.");
#endif
  } else if (!options.packetFile.empty()) {
    if (options.packetFile.has_parent_path()) {
      std::filesystem::create_directories(options.packetFile.parent_path());
    }
    packetFile = std::make_unique<std::ofstream>(options.packetFile, std::ios::binary);
    if (!packetFile->is_open()) {
      throw std::runtime_error("Could not open packet output file: " + options.packetFile.string());
    }
    output = packetFile.get();
  } else {
#ifdef _WIN32
    _setmode(_fileno(stdout), _O_BINARY);
#endif
  }

#ifdef _WIN32
  startLegacyAudioSender(options,[&](const std::string& audioEndpoint) {
    if (!winsock) {
      winsock = std::make_unique<WinsockRuntime>();
    }
    audioSender = std::make_unique<WasapiLoopbackAudioSender>(audioEndpoint, mediaCrypto);
  });
#else
  if (!options.audioUdpConnect.empty()) {
    throw std::runtime_error("--audio-udp-connect is currently implemented for Windows host builds.");
  }
#endif

  StreamDimensions streamDimensions = fitStreamDimensions(
    duplicator.width(),
    duplicator.height(),
    options.streamWidth,
    options.streamHeight);

  VideoPacketEncodeOptions encodeOptions;
  encodeOptions.codec = options.codec;
  encodeOptions.encoderPreference = options.encoderPreference;
  encodeOptions.fps = options.fps;
  encodeOptions.bitrate = initialAdaptiveBitrate;
  encodeOptions.hardware = options.hardwareEncoder;
  encodeOptions.lowLatency = options.lowLatencyEncoder;
  encodeOptions.keyframeIntervalSeconds = options.keyframeIntervalSeconds;
  encodeOptions.live = hasNetworkVideo;
  encodeOptions.gpuDevice = hasNetworkVideo && options.hardwareEncoder ? duplicator.gpuDevice() : nullptr;

  auto makePacketEncoder = [&](VideoPacketEncodeOptions& requestedOptions,
                               const char* reason) {
    for (;;) {
      try {
        return std::make_unique<MfVideoPacketEncoder>(streamDimensions.width,
                                                      streamDimensions.height,
                                                      requestedOptions);
      } catch (const std::exception& error) {
        if (requestedOptions.gpuDevice) {
          std::cerr << "SNV1_GPU_FALLBACK reason=" << reason << " error=\"" << error.what() << "\"\n";
          requestedOptions.gpuDevice = nullptr;
        } else if (requestedOptions.hardware && requestedOptions.encoderPreference != "software") {
          std::cerr << "SNV1_ENCODER_FALLBACK fallback=software reason=" << reason
                    << " error=\"" << error.what() << "\"\n";
          requestedOptions.hardware = false;
          requestedOptions.encoderPreference = "software";
        } else if (requestedOptions.codec == VideoCodec::Hevc) {
          std::cerr << "SNV1_CODEC_FALLBACK requested=hevc fallback=h264 reason=" << reason
                    << " error=\"" << error.what() << "\"\n";
          requestedOptions.codec = VideoCodec::H264;
        } else {
          throw;
        }
      }
    }
  };

  auto encoder = makePacketEncoder(encodeOptions, "initial");
  if (options.ultraLowLatency && !encoder->usingGpuInput()) {
    std::cerr << "SNV1_GAME_MODE_WARNING GPU capture/encoding is unavailable; CPU fallback increases latency.\n";
  }
  duplicator.setGpuCapture(encoder->usingGpuInput());
  gGpuInput = encoder->usingGpuInput() ? 1 : 0;
  auto captureGeneration = duplicator.generation();
  bool captureUnavailable = false;
  auto restartEncoder = [&](std::uint32_t bitrate, const char* reason) -> bool {
    auto nextOptions = encodeOptions;
    nextOptions.bitrate = bitrate;
    if (nextOptions.gpuDevice) nextOptions.gpuDevice = duplicator.gpuDevice();
    try {
      auto replacement = makePacketEncoder(nextOptions, reason);
      encoder = std::move(replacement);
      encodeOptions = nextOptions;
      duplicator.setGpuCapture(encoder->usingGpuInput());
      gGpuInput = encoder->usingGpuInput() ? 1 : 0;
      std::cerr << "SNV1_ENCODER_RESTART reason=" << reason
                << " bitrate=" << bitrate
                << " hardware=" << (encoder->usingHardware() ? "yes" : "no")
                << " backend=" << encoder->encoderBackend()
                << " name=\"" << encoder->encoderName() << "\""
                << "\n";
      return true;
    } catch (const std::exception& error) {
      std::cerr << "SNV1_ENCODER_RESTART failed reason=" << reason
                << " bitrate=" << bitrate
                << " error=" << error.what()
                << "\n";
      return false;
    }
  };

  std::cerr << "SNV1 " << videoCodecName(encoder->codec()) << " packet stream: "
            << streamDimensions.width << "x" << streamDimensions.height
            << " (source " << duplicator.width() << "x" << duplicator.height() << ")"
            << " @ " << options.fps << " FPS, " << options.bitrate << " bps, "
            << (encoder->usingHardware() ? "hardware encoder" : "software encoder")
            << " codec=" << videoCodecName(encoder->codec())
            << " backend=" << encoder->encoderBackend()
            << " name=\"" << encoder->encoderName() << "\""
            << ", lowLatency=" << (options.lowLatencyEncoder ? "yes" : "no")
            << ", keyframeInterval=" << options.keyframeIntervalSeconds << "s"
            << (!options.udpConnect.empty()
                  ? " -> udp " + options.udpConnect
                  : (!options.tcpConnect.empty()
                  ? " -> tcp " + options.tcpConnect
                  : (options.packetFile.empty() ? " -> stdout" : " -> " + options.packetFile.string())))
            << (options.audioUdpConnect.empty() ? "" : " + audio " + options.audioUdpConnect)
            << (!options.udpConnect.empty()
                  ? std::string(" udpPacing=") + (options.udpPacing ? "on" : "off")
                  : "")
            << "\n";
  if (hasNetworkVideo) {
    std::cerr << "SNV1_STARTUP_WARMUP enabled=" << (startupWarmupEnabled ? "yes" : "no")
              << " requestedFps=" << requestedFps
              << " initialFps=" << initialAdaptiveFps
              << " requestedMbps=" << (static_cast<double>(maxAdaptiveBitrate) / 1000000.0)
              << " initialMbps=" << (static_cast<double>(initialAdaptiveBitrate) / 1000000.0)
              << " minMbps=" << (static_cast<double>(minAdaptiveBitrate) / 1000000.0)
              << "\n";
  }

  auto frameDelayForFps = [](std::uint32_t fps) {
    return fps > 0 ? std::chrono::microseconds(1000000 / fps) : std::chrono::microseconds(0);
  };
  auto captureTimeoutForFps = [](std::uint32_t fps) {
    return fps > 0 ? std::max<std::uint32_t>(1, 1000 / fps) : 16;
  };
  std::uint32_t currentAdaptiveFps = initialAdaptiveFps;
  auto adaptiveFrameDelay = frameDelayForFps(currentAdaptiveFps);
  std::uint32_t adaptiveCaptureTimeoutMs = captureTimeoutForFps(currentAdaptiveFps);
  std::uint32_t clearFrameFeedbackWindows = 0;
  auto currentStreamDurationMicros = [&]() -> std::uint64_t {
    if (options.intervalMs > 0) {
      return static_cast<std::uint64_t>(options.intervalMs) * 1000;
    }
    if (adaptiveFrameDelay.count() > 0) {
      return static_cast<std::uint64_t>(adaptiveFrameDelay.count());
    }
    return 16667;
  };
  std::cerr << "SNV1_FRAME_ADAPT_CONFIG enabled=" << (adaptiveFramePacing ? "yes" : "no")
            << " minFps=" << minAdaptiveFps
            << " maxFps=" << maxAdaptiveFps
            << " initialFps=" << currentAdaptiveFps
            << "\n";
  const std::uint64_t targetFrames = (!options.framesProvided || options.frames == 0)
    ? std::numeric_limits<std::uint64_t>::max()
    : options.frames;

  std::uint64_t capturedFrames = 0;
  const auto mediaClockStart = std::chrono::steady_clock::now();
	  std::uint64_t sequence = 0;
	  std::uint64_t lastStreamTimestampMicros = 0;
  std::uint64_t pendingTimelineSkipMicros = 0;
	  bool hasLastStreamTimestamp = false;
	  auto normalizePacketTimestamp = [&](EncodedVideoPacket packet, std::uint64_t streamDurationMicros) {
    const std::uint64_t safeDurationMicros = std::clamp<std::uint64_t>(
      streamDurationMicros > 0
        ? streamDurationMicros
        : (packet.durationMicros > 0 ? packet.durationMicros : 16667),
      1000,
      1000000);
	    std::uint64_t adjustedTimestamp = packet.timestampMicros;
    const std::uint64_t appliedTimelineSkipMicros = hasLastStreamTimestamp
      ? pendingTimelineSkipMicros
      : 0;
    if (hasLastStreamTimestamp) {
      // Live input timestamps follow actual capture time through the encoder,
      // including idle periods, adaptation and encoder restarts. Synthesizing
      // one nominal interval per packet falsely makes slow captures look late.
      adjustedTimestamp = hasNetworkVideo
        ? std::max(packet.timestampMicros, lastStreamTimestampMicros + 1)
        : lastStreamTimestampMicros + safeDurationMicros + appliedTimelineSkipMicros;
    }
    if (pendingTimelineSkipMicros > 0) {
      if (appliedTimelineSkipMicros > 0) {
        std::cerr << "SNV1_HOST_TIMELINE_SKIP_APPLY skippedMs=" << std::fixed << std::setprecision(1)
                  << (static_cast<double>(appliedTimelineSkipMicros) / 1000.0)
                  << " nextTimestamp=" << adjustedTimestamp
                  << "\n";
      }
      pendingTimelineSkipMicros = 0;
    }
	    packet.timestampMicros = adjustedTimestamp;
    packet.durationMicros = static_cast<std::uint32_t>(safeDurationMicros);
    lastStreamTimestampMicros = adjustedTimestamp;
    hasLastStreamTimestamp = true;
    return packet;
  };
  auto statsStartedAt = std::chrono::steady_clock::now();
  auto lastTimeoutLogAt = statsStartedAt;
  std::uint64_t statsFrames = 0;
  std::uint64_t statsPackets = 0;
  std::uint64_t statsBytes = 0;
  std::uint64_t statsHostWorkMicros = 0;
  std::uint64_t statsHostMaxWorkMicros = 0;
  std::uint64_t statsHostOverBudgetFrames = 0;
  std::uint64_t statsHostLateSkips = 0;
  std::uint64_t totalHostLateSkips = 0;
  std::uint64_t statsHostTimelineSkipMicros = 0;
  std::uint32_t hostLateSkipCredits = 0;
  std::uint64_t statsControlMicros = 0;
  std::uint64_t statsControlMaxMicros = 0;
  std::uint64_t statsCaptureSamples = 0;
  std::uint64_t statsCapturePolls = 0;
  std::uint64_t statsCaptureWaitMicros = 0;
  std::uint64_t statsCaptureMicros = 0;
  std::uint64_t statsCaptureMaxMicros = 0;
  std::uint64_t statsPrepMicros = 0;
  std::uint64_t statsPrepMaxMicros = 0;
  std::uint64_t statsEncodeMicros = 0;
  std::uint64_t statsEncodeMaxMicros = 0;
  std::uint64_t statsPacketizeMicros = 0;
  std::uint64_t statsPacketizeMaxMicros = 0;
  std::uint64_t statsSendMicros = 0;
  std::uint64_t statsSendMaxMicros = 0;
  [[maybe_unused]] std::uint64_t statsUdpFragments = 0;
  double statsUdpPacedMs = 0.0;
  double statsUdpOvershootMs = 0.0;
  double statsUdpSocketMs = 0.0;
  std::uint64_t statsUdpPacingWaitCalls=0,statsUdpPacingGrouped=0;
  std::uint64_t statsKeyframes = 0;
  std::uint32_t currentAdaptiveBitrate = initialAdaptiveBitrate;
  std::uint64_t seenFeedbackSequence = 0;
  std::uint64_t seenUdpRepairFeedbackSequence = 0;
  std::uint64_t seenKeyframeRequestSequence = 0;
  std::uint64_t awaitingKeyframeRequestSequence = 0;
  std::uint64_t awaitingKeyframeClientSequence = 0;
  std::uint64_t awaitingKeyframeVideoSequence = 0;
  std::string awaitingKeyframeReason = "none";
  std::uint32_t awaitingKeyframeFrames = 0;
  std::uint32_t awaitingKeyframeAttempts = 0;
  auto lastKeyframeRecoveryApplyAt = std::chrono::steady_clock::time_point{};
  std::uint32_t clearFeedbackWindows = 0;
  std::uint32_t clearUdpRepairWindows = 0;
  std::uint32_t renderRecoveryHoldWindows = 0;
  std::uint32_t clientPressureHoldWindows = 0;
  std::string clientPressureHoldReason = "none";
  std::uint64_t statsFeedbackWindowSequence = 0;
  sanser::StreamAdaptationPolicy adaptationPolicy;
  std::uint64_t renderRecoveryHoldConsumedWindow = 0;
  std::uint64_t clientPressureHoldConsumedWindow = 0;
  std::uint64_t recoveryIncreaseAppliedWindow = 0;
  std::uint64_t lastStreamFeedbackWindow = 0;
  std::uint64_t lastUdpRepairFeedbackWindow = 0;
  std::uint64_t lastFeedbackStaleLogWindow = 0;
  constexpr std::uint64_t feedbackFreshWindowLimit = 3;
  constexpr std::uint64_t feedbackStaleLogIntervalWindows = 3;
  constexpr std::uint32_t recoveryCrossClearWindows = 2;
  constexpr std::uint32_t udpRepairBitrateClearWindows = 3;
  constexpr std::uint32_t udpRepairFrameClearWindows = 7;
  constexpr std::uint32_t streamBitrateClearWindows = 3;
  constexpr std::uint32_t streamFrameClearWindows = 5;
  constexpr std::uint32_t startupBitrateClearWindows = 2;
  constexpr std::uint32_t startupFrameClearWindows = 3;
  constexpr double hostWorkCongestedRatio = 0.78;
  constexpr double hostWorkSevereRatio = 1.05;
  constexpr double hostOverBudgetCongestedRatio = 0.25;
  constexpr double hostOverBudgetSevereRatio = 0.50;
  constexpr double hostLateSkipArmRatio = 1.18;
  constexpr std::uint32_t maxHostLateSkipCredits = 2;
  auto microsBetween = [](const auto& startedAt, const auto& finishedAt) -> std::uint64_t {
    return static_cast<std::uint64_t>(
      std::chrono::duration_cast<std::chrono::microseconds>(finishedAt - startedAt).count());
  };
  auto observeMicros = [](std::uint64_t& total,
                          std::uint64_t& maxValue,
                          std::uint64_t value) {
    total += value;
    maxValue = std::max<std::uint64_t>(maxValue, value);
  };
  auto lastEncoderRestartAt = std::chrono::steady_clock::time_point{};
#ifdef _WIN32
  FrameBgra lastCleanFrame;
  bool hasLastCleanFrame = false;
  POINT lastCursor{};
  bool hasLastCursor = false;
  std::uint64_t statsCursorFrames = 0;
  std::uint64_t statsRefreshFrames = 0;
  std::uint64_t statsUdpNackRequests = 0;
  std::uint64_t statsUdpNackMisses = 0;
	  std::uint64_t statsUdpRetransmits = 0;
	  std::uint64_t statsUdpRetransmitFragments = 0;
	  std::uint64_t statsUdpNackDuplicates = 0;
	  std::uint64_t statsUdpNackQueueDrops = 0;
	  std::uint64_t statsUdpNackExpired = 0;
	  std::uint64_t statsUdpNackDeferredFrames = 0;
	  std::uint64_t statsUdpCacheResets = 0;
	  std::uint64_t statsUdpCacheDropped = 0;
  double statsUdpPacingClampMs = 0.0;
  std::uint64_t statsUdpPacingClampEvents = 0;
  std::uint64_t statsUdpPacingClampPackets = 0;
	  std::uint64_t seenMediaCryptoGeneration = mediaCrypto ? mediaCrypto->snapshot().generation : 0;
	  struct PendingUdpRetransmit {
	    std::uint64_t packetId = 0;
	    std::uint64_t nackSequence = 0;
	    std::uint64_t mediaGeneration = 0;
	    sanser::video::RepairCursor repair;
	    std::chrono::steady_clock::time_point queuedAt;
	  };
	  std::deque<PendingUdpRetransmit> pendingUdpRetransmits;
	  auto lastUdpNackApplyLogAt = std::chrono::steady_clock::time_point{};
	  constexpr std::size_t maxPendingUdpRetransmits = 32;
	  constexpr std::size_t maxNackRequestsDrainedPerFrame = 8;
	  constexpr std::uint32_t maxRetransmitFragmentsPerFrame = 24;
	  constexpr std::uint32_t maxRetransmitFragmentsPerChunk = 6;
	  constexpr auto retransmitFrameBudget = std::chrono::microseconds(2200);
	  constexpr auto retransmitMaxAge = std::chrono::milliseconds(80);
		#endif

  if (hasNetworkVideo && latestKeyframeRequest().sequence == 0) {
    requestKeyframe("initial-connect", 0, 0, 0, 0);
  }

  while (capturedFrames < targetFrames) {
    const auto frameStartedAt = std::chrono::steady_clock::now();
#ifdef _WIN32
    bool hasPendingMediaEpochKeyframe = false;
    std::uint64_t pendingMediaEpoch = 0;
    std::uint64_t pendingMediaGeneration = 0;
    if (mediaCrypto) {
      const MediaCryptoSnapshot mediaSnapshot = mediaCrypto->snapshot();
      if (mediaSnapshot.enabled &&
          mediaSnapshot.generation != 0 &&
          mediaSnapshot.generation != seenMediaCryptoGeneration) {
        hasPendingMediaEpochKeyframe = true;
        pendingMediaEpoch = mediaSnapshot.epoch;
        pendingMediaGeneration = mediaSnapshot.generation;
      }
    }
	    std::size_t drainedNackRequests = 0;
	    std::size_t queuedNackPackets = 0;
	    std::size_t duplicateNackPackets = 0;
	    std::size_t droppedNackPackets = 0;
	    std::uint64_t staleNackPackets = 0;
	    VideoNackSnapshot receivedNack;
	    while (drainedNackRequests < maxNackRequestsDrainedPerFrame &&
	           takeNextVideoNack(receivedNack)) {
	      drainedNackRequests += 1;
	      statsUdpNackRequests += receivedNack.packetIds.size();
	      const auto enqueueNow = std::chrono::steady_clock::now();
	      const std::uint64_t wallNowMicros = unixMicros();
	      const std::uint64_t requestAgeMicros = wallNowMicros > receivedNack.requestedAtMicros
	        ? wallNowMicros - receivedNack.requestedAtMicros
	        : 0;
	      const auto requestAge = std::chrono::microseconds(requestAgeMicros);
	      if (requestAge > retransmitMaxAge) {
	        statsUdpNackExpired += receivedNack.packetIds.size();
	        droppedNackPackets += receivedNack.packetIds.size();
	        staleNackPackets += receivedNack.packetIds.size();
	        continue;
	      }
	      const std::uint64_t mediaGeneration = udpClient ? udpClient->retransmitGeneration() : 0;
	      const auto originallyQueuedAt = enqueueNow - requestAge;
	      for (const std::uint64_t packetId : receivedNack.packetIds) {
	        const auto duplicate = std::find_if(
	          pendingUdpRetransmits.begin(),
	          pendingUdpRetransmits.end(),
	          [&](const PendingUdpRetransmit& pending) {
	            return pending.packetId == packetId && pending.mediaGeneration == mediaGeneration;
	          });
	        if (duplicate != pendingUdpRetransmits.end()) {
	          duplicateNackPackets += 1;
	          statsUdpNackDuplicates += 1;
	          continue;
	        }
	        if (pendingUdpRetransmits.size() >= maxPendingUdpRetransmits) {
	          pendingUdpRetransmits.pop_front();
	          droppedNackPackets += 1;
	          statsUdpNackQueueDrops += 1;
	        }
	        pendingUdpRetransmits.push_back(PendingUdpRetransmit{
	          packetId,
	          receivedNack.sequence,
	          mediaGeneration,
	          sanser::video::RepairCursor(packetId, receivedNack.missingRanges),
	          originallyQueuedAt
	        });
	        queuedNackPackets += 1;
	      }
	    }

	    const auto retransmitStartedAt = std::chrono::steady_clock::now();
	    std::uint32_t retransmitFragmentBudget = maxRetransmitFragmentsPerFrame;
	    std::uint64_t retransmittedPackets = 0;
	    std::uint64_t retransmittedFragments = 0;
	    std::uint64_t cacheMisses = 0;
	    std::uint64_t expiredNackPackets = staleNackPackets;
	    while (!pendingUdpRetransmits.empty() && retransmitFragmentBudget > 0) {
	      const auto workNow = std::chrono::steady_clock::now();
	      if (workNow - retransmitStartedAt >= retransmitFrameBudget) break;

	      PendingUdpRetransmit pending = pendingUdpRetransmits.front();
	      pendingUdpRetransmits.pop_front();
	      if (workNow - pending.queuedAt > retransmitMaxAge) {
	        expiredNackPackets += 1;
	        statsUdpNackExpired += 1;
	        continue;
	      }
	      if (!udpClient) {
	        cacheMisses += 1;
	        continue;
	      }

	      const auto elapsed = std::chrono::duration_cast<std::chrono::microseconds>(workNow - retransmitStartedAt);
	      const auto remainingBudget = elapsed < retransmitFrameBudget
	        ? retransmitFrameBudget - elapsed
	        : std::chrono::microseconds(0);
	      const std::uint32_t chunkFragments = std::min<std::uint32_t>(
	        retransmitFragmentBudget,
	        maxRetransmitFragmentsPerChunk);
	      const auto result = udpClient->resendPacketChunk(pending.packetId,
	                                                       pending.mediaGeneration,
	                                                       pending.repair.first(),
	                                                       pending.repair.chunkSize(chunkFragments),
	                                                       remainingBudget);
	      if (!result.cacheHit) {
	        cacheMisses += 1;
	        continue;
	      }
	      retransmittedFragments += result.fragmentsSent;
	      retransmitFragmentBudget -= std::min(retransmitFragmentBudget, result.fragmentsSent);
	      pending.repair.advance(result.fragmentsSent, result.complete);
	      if (pending.repair.complete()) {
	        retransmittedPackets += 1;
	      } else if (result.fragmentsSent > 0) {
	        pendingUdpRetransmits.push_back(std::move(pending));
	      } else {
	        pendingUdpRetransmits.push_front(std::move(pending));
	        break;
	      }
	    }
	    statsUdpNackMisses += cacheMisses;
	    statsUdpRetransmits += retransmittedPackets;
	    statsUdpRetransmitFragments += retransmittedFragments;
	    if (!pendingUdpRetransmits.empty()) {
	      statsUdpNackDeferredFrames += 1;
	    }
	    if (cacheMisses > 0 || expiredNackPackets > 0) {
	      requestKeyframe("udp-repair-deadline", 0, 0, cacheMisses + expiredNackPackets, 0);
	    }

	    const auto nackLogNow = std::chrono::steady_clock::now();
	    const bool nackWorkObserved = drainedNackRequests > 0 || retransmittedPackets > 0 ||
	      cacheMisses > 0 || expiredNackPackets > 0 || droppedNackPackets > 0;
	    if (nackWorkObserved &&
	        (drainedNackRequests > 0 ||
	         lastUdpNackApplyLogAt.time_since_epoch().count() == 0 ||
	         nackLogNow - lastUdpNackApplyLogAt >= std::chrono::milliseconds(250))) {
	      lastUdpNackApplyLogAt = nackLogNow;
	      std::cerr << "SNU1_NACK_APPLY drained=" << drainedNackRequests
	                << " queued=" << queuedNackPackets
	                << " duplicate=" << duplicateNackPackets
	                << " queueDrop=" << droppedNackPackets
	                << " resent=" << retransmittedPackets
	                << " fragments=" << retransmittedFragments
	                << " missed=" << cacheMisses
	                << " expired=" << expiredNackPackets
	                << " pending=" << pendingUdpRetransmits.size()
	                << " budgetFragments=" << maxRetransmitFragmentsPerFrame
	                << " budgetMicros=" << retransmitFrameBudget.count()
	                << "\n";
	    }
	#endif
			    auto pendingKeyframeRequest = latestKeyframeRequest();
			    bool hasPendingKeyframeRequest = pendingKeyframeRequest.sequence != 0 &&
			                                     pendingKeyframeRequest.sequence != seenKeyframeRequestSequence;
    const bool hasPendingKeyframeRetry = awaitingKeyframeRequestSequence != 0 &&
                                         awaitingKeyframeFrames >= 3;
#ifdef _WIN32
    if (hasPendingMediaEpochKeyframe &&
        !hasPendingKeyframeRequest &&
        !hasPendingKeyframeRetry) {
      requestKeyframe("media-epoch", 0, 0, 0, 0);
      pendingKeyframeRequest = latestKeyframeRequest();
      hasPendingKeyframeRequest = pendingKeyframeRequest.sequence != 0 &&
                                  pendingKeyframeRequest.sequence != seenKeyframeRequestSequence;
    }
#endif
    const bool mustSendRecoveryFrame = hasPendingKeyframeRequest
      || hasPendingKeyframeRetry
	#ifdef _WIN32
      || hasPendingMediaEpochKeyframe
	#endif
      ;
		    const auto controlFinishedAt = std::chrono::steady_clock::now();
    if (hasNetworkVideo &&
        adaptiveFrameDelay.count() > 0 &&
        hostLateSkipCredits > 0 &&
	        !mustSendRecoveryFrame) {
	      hostLateSkipCredits -= 1;
	      statsHostLateSkips += 1;
	      totalHostLateSkips += 1;
      const std::uint64_t skippedDurationMicros = currentStreamDurationMicros();
      if (skippedDurationMicros > 0) {
        pendingTimelineSkipMicros = std::min<std::uint64_t>(
          pendingTimelineSkipMicros + skippedDurationMicros,
          1000000);
        statsHostTimelineSkipMicros += skippedDurationMicros;
      }
	      observeMicros(statsControlMicros, statsControlMaxMicros, microsBetween(frameStartedAt, controlFinishedAt));
	      std::cerr << "SNV1_HOST_FRAME_SKIP reason=late-work"
	                << " windowSkips=" << statsHostLateSkips
	                << " totalSkips=" << totalHostLateSkips
	                << " remainingCredits=" << hostLateSkipCredits
                  << " timelineSkipMs=" << std::fixed << std::setprecision(1)
                  << (static_cast<double>(skippedDurationMicros) / 1000.0)
                  << " pendingTimelineMs=" << (static_cast<double>(pendingTimelineSkipMicros) / 1000.0)
	                << " targetFps=" << currentAdaptiveFps
	                << " frameDelayMs="
	                << (static_cast<double>(adaptiveFrameDelay.count()) / 1000.0)
	                << "\n";
      std::this_thread::sleep_until(frameStartedAt + adaptiveFrameDelay);
      continue;
    }
		    FrameBgra frame;
	    bool cursorOnlyFrame = false;
    bool drainOnly = false;
	    const auto captureStartedAt = std::chrono::steady_clock::now();
	    const bool capturedFreshFrame = duplicator.captureFrame(frame, adaptiveCaptureTimeoutMs);
	    const auto captureFinishedAt = std::chrono::steady_clock::now();
    if (duplicator.recovering()) {
      gCapturePaused = true;
      if (!captureUnavailable) {
        std::cerr << "SNV1_CAPTURE_PAUSED reason=desktop-unavailable possibleSecureDesktop=yes\n";
        captureUnavailable = true;
      }
      // Preserve the client's last displayed frame and the control session.
      // Do not feed old GPU textures to an encoder during device recovery.
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
      continue;
    }
    if (captureGeneration != duplicator.generation()) {
      if (encodeOptions.gpuDevice && encodeOptions.gpuDevice != duplicator.gpuDevice()) {
        if (!restartEncoder(currentAdaptiveBitrate, "capture-device-recovered")) {
          std::this_thread::sleep_for(std::chrono::milliseconds(250));
          continue;
        }
      }
      captureGeneration = duplicator.generation();
      hasLastCleanFrame = false;
      lastCleanFrame = FrameBgra{};
      hasLastCursor = false;
      requestKeyframe("capture-recovered", 0, 0, 0, 0);
      pendingKeyframeRequest = latestKeyframeRequest();
      hasPendingKeyframeRequest = pendingKeyframeRequest.sequence != 0 &&
        pendingKeyframeRequest.sequence != seenKeyframeRequestSequence;
      captureUnavailable = false;
      gCapturePaused = false;
      std::cerr << "SNV1_CAPTURE_RESUMED generation=" << captureGeneration << " keyframeRequested=1\n";
      // Keep the first recovered frame: an idle desktop might not produce a
      // second one. The encoder can read back this texture if it fell back to CPU.
    }
    const auto captureTotalMicros = microsBetween(captureStartedAt, captureFinishedAt);
    const auto captureWaitMicros = std::min(captureTotalMicros, duplicator.lastAcquireWaitMicros());
    ++statsCapturePolls;
    statsCaptureWaitMicros += captureWaitMicros;
    if (capturedFreshFrame) {
      ++statsCaptureSamples;
      observeMicros(statsCaptureMicros, statsCaptureMaxMicros, captureTotalMicros - captureWaitMicros);
    }
	    if (!capturedFreshFrame) {
	#ifdef _WIN32
	      POINT cursor{};
	      const bool cursorOk = GetCursorPos(&cursor) != 0;
      const bool cursorChanged = options.streamCursor && cursorOk
        && (!hasLastCursor || cursor.x != lastCursor.x || cursor.y != lastCursor.y);
      if (hasLastCleanFrame && (hasPendingKeyframeRequest || hasPendingKeyframeRetry || hasPendingMediaEpochKeyframe)) {
        frame = lastCleanFrame;
        ++statsRefreshFrames;
      } else if (hasLastCleanFrame && cursorChanged) {
        frame = lastCleanFrame;
        cursorOnlyFrame = true;
      } else if (hasLastCleanFrame && hasNetworkVideo) {
        // Drain on every idle iteration without submitting duplicate captures.
        // The final asynchronous output must not wait for a screen change.
        frame = lastCleanFrame;
        drainOnly = true;
      } else
#endif
      {
        const auto now = std::chrono::steady_clock::now();
        if (now - lastTimeoutLogAt > std::chrono::seconds(2)) {
          lastTimeoutLogAt = now;
          std::cerr << "SNV1 waiting for changed frame.\n";
        }
        std::this_thread::sleep_until(frameStartedAt + adaptiveFrameDelay);
        continue;
      }
	    } else {
	#ifdef _WIN32
	      const InputBounds nextInputBounds{
	        static_cast<int>(duplicator.left()),
	        static_cast<int>(duplicator.top()),
	        static_cast<int>(duplicator.width()),
	        static_cast<int>(duplicator.height())
	      };
	      bool inputBoundsChanged = false;
	      {
	        std::lock_guard<std::mutex> lock(gInputBoundsMutex);
	        inputBoundsChanged = gInputBounds.left != nextInputBounds.left
	          || gInputBounds.top != nextInputBounds.top
	          || gInputBounds.width != nextInputBounds.width
	          || gInputBounds.height != nextInputBounds.height;
	        gInputBounds = nextInputBounds;
	      }
	      if (inputBoundsChanged) {
	        std::cerr << "SNINPUT target bounds changed left=" << nextInputBounds.left
	                  << " top=" << nextInputBounds.top
	                  << " width=" << nextInputBounds.width
	                  << " height=" << nextInputBounds.height
	                  << "\n";
	      }

	      const StreamDimensions nextStreamDimensions = fitStreamDimensions(
	        frame.width,
	        frame.height,
	        options.streamWidth,
	        options.streamHeight);
	      if (nextStreamDimensions.width != streamDimensions.width
	          || nextStreamDimensions.height != streamDimensions.height) {
	        const StreamDimensions previousStreamDimensions = streamDimensions;
	        streamDimensions = nextStreamDimensions;
	        if (restartEncoder(currentAdaptiveBitrate, "display-geometry-change")) {
	          lastEncoderRestartAt = std::chrono::steady_clock::now();
	          pendingTimelineSkipMicros = 0;
	          hasLastStreamTimestamp = false;
	          requestKeyframe("display-geometry-change", 0, 0, 0, 0);
	          std::cerr << "SNV1_STREAM_GEOMETRY_CHANGED previous="
	                    << previousStreamDimensions.width << "x" << previousStreamDimensions.height
	                    << " next=" << streamDimensions.width << "x" << streamDimensions.height
	                    << " source=" << frame.width << "x" << frame.height
	                    << "\n";
	        } else {
	          streamDimensions = previousStreamDimensions;
	        }
	      }
	      lastCleanFrame = frame;
	      hasLastCleanFrame = true;
	#endif
	    }

	    observeMicros(statsControlMicros, statsControlMaxMicros, microsBetween(frameStartedAt, controlFinishedAt));
	    const auto prepStartedAt = std::chrono::steady_clock::now();
	#ifdef _WIN32
	    if (cursorOnlyFrame) {
	      ++statsCursorFrames;
	    }
    if (!drainOnly) {
      if (options.streamCursor) drawSoftwareCursor(frame, duplicator);
      // Rotated-display capture can use CPU pixels even with a GPU encoder.
      gGpuInput = encoder->usingGpuInput() && frame.texture ? 1 : 0;
    }
	    POINT currentCursor{};
	    if (GetCursorPos(&currentCursor)) {
	      lastCursor = currentCursor;
	      hasLastCursor = true;
	    }
	#else
	    if (cursorOnlyFrame) {
	      continue;
	    }
	#endif
	    const auto prepFinishedAt = std::chrono::steady_clock::now();
	    observeMicros(statsPrepMicros, statsPrepMaxMicros, microsBetween(prepStartedAt, prepFinishedAt));

    if (hasPendingKeyframeRequest || hasPendingKeyframeRetry) {
      const bool retry = !hasPendingKeyframeRequest && hasPendingKeyframeRetry;
      const std::uint64_t requestSequence = hasPendingKeyframeRequest
        ? pendingKeyframeRequest.sequence
        : awaitingKeyframeRequestSequence;
      const std::uint64_t clientSequence = hasPendingKeyframeRequest
        ? pendingKeyframeRequest.clientSequence
        : awaitingKeyframeClientSequence;
      const std::uint64_t videoSequence = hasPendingKeyframeRequest
        ? pendingKeyframeRequest.videoSequence
        : awaitingKeyframeVideoSequence;
      const std::string requestReason = hasPendingKeyframeRequest
        ? pendingKeyframeRequest.reason
        : awaitingKeyframeReason;
      bool forced = encoder->requestKeyframe();
      bool restarted = false;
      const auto now = std::chrono::steady_clock::now();
      const bool retryNeedsRestart = retry && awaitingKeyframeAttempts >= 2;
      if (!forced || retryNeedsRestart) {
        const bool enoughCooldown = lastEncoderRestartAt.time_since_epoch().count() == 0
          || now - lastEncoderRestartAt > std::chrono::milliseconds(1200);
        const char* restartReason = retryNeedsRestart
          ? "keyframe-idr-miss"
#ifdef _WIN32
          : (hasPendingMediaEpochKeyframe ? "media-epoch" : "keyframe-request");
#else
          : "keyframe-request";
#endif
        if (enoughCooldown && restartEncoder(currentAdaptiveBitrate,
                                             restartReason)) {
          lastEncoderRestartAt = now;
          restarted = true;
          forced = true;
        }
      }
      if (hasPendingKeyframeRequest) {
        seenKeyframeRequestSequence = pendingKeyframeRequest.sequence;
      }
#ifdef _WIN32
      if (hasPendingMediaEpochKeyframe) {
        seenMediaCryptoGeneration = pendingMediaGeneration;
      }
#endif
      awaitingKeyframeRequestSequence = requestSequence;
      awaitingKeyframeClientSequence = clientSequence;
      awaitingKeyframeVideoSequence = videoSequence;
      awaitingKeyframeReason = requestReason.empty() ? "client" : requestReason;
      awaitingKeyframeFrames = 0;
      awaitingKeyframeAttempts += 1;
      lastKeyframeRecoveryApplyAt = now;
      std::cerr << "SNV1_KEYFRAME_APPLY sequence=" << requestSequence
                << " clientSequence=" << clientSequence
                << " reason=" << awaitingKeyframeReason
                << " videoSequence=" << videoSequence
                << " retry=" << (retry ? "yes" : "no")
                << " attempt=" << awaitingKeyframeAttempts
                << " forced=" << (forced ? "yes" : "no")
                << " restarted=" << (restarted ? "yes" : "no")
#ifdef _WIN32
                << " mediaEpoch=" << (hasPendingMediaEpochKeyframe ? pendingMediaEpoch : 0)
                << " mediaGeneration=" << (hasPendingMediaEpochKeyframe ? pendingMediaGeneration : 0)
#endif
                << " awaitIdr=yes"
                << "\n";
    }

	    const auto encodeSendStartedAt = std::chrono::steady_clock::now();
	    const auto encodeStartedAt = encodeSendStartedAt;
	    std::vector<EncodedVideoPacket> packets;
    const auto captureTimestamp = hasNetworkVideo
      ? std::optional<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(
          captureFinishedAt - mediaClockStart).count() + 1)
      : std::nullopt;
    for (;;) {
      try {
        packets = drainOnly ? encoder->drain() : encoder->encodeFrame(frame, captureTimestamp);
        break;
      } catch (const std::exception& error) {
        if (!encoder->usingHardware()) throw;
        const bool wasGpuInput = encoder->usingGpuInput();
        std::cerr << "SNV1_ENCODER_RUNTIME_FALLBACK backend=" << encoder->encoderBackend()
                  << " fallback=" << (wasGpuInput ? "cpu-input" : "software")
                  << " error=\"" << error.what() << "\"\n";
        encodeOptions.bitrate = currentAdaptiveBitrate;
        encodeOptions.gpuDevice = nullptr;
        if (!wasGpuInput) {
          encodeOptions.hardware = false;
          encodeOptions.encoderPreference = "software";
        }
        encoder.reset();
        encoder = makePacketEncoder(encodeOptions, "runtime-failure");
        duplicator.setGpuCapture(false);
        gGpuInput = 0;
        drainOnly = false;
        lastEncoderRestartAt = std::chrono::steady_clock::now();
        encoder->requestKeyframe();
      }
    }
    if (drainOnly && packets.empty()) {
      std::this_thread::sleep_until(frameStartedAt + adaptiveFrameDelay);
      continue;
    }
	    const auto encodeFinishedAt = std::chrono::steady_clock::now();
	    std::uint64_t framePacketizeMicros = 0;
	    std::uint64_t frameSendMicros = 0;
    bool frameHadKeyframe = false;
    std::uint64_t frameKeyframeSequence = 0;
	    for (const auto& packet : packets) {
	      const auto packetizeStartedAt = std::chrono::steady_clock::now();
	      const auto streamPacket = normalizePacketTimestamp(
	        packet,
	        currentStreamDurationMicros());
      const std::uint64_t streamSequence = sequence++;
      const auto bytes = makeEncodedPacketBytes(streamPacket,
                                                streamDimensions.width,
                                                streamDimensions.height,
	                                                streamSequence,
                                                encoder->codec(),
	                                                encoder->usingHardware());
	      const auto packetizeFinishedAt = std::chrono::steady_clock::now();
	      framePacketizeMicros += microsBetween(packetizeStartedAt, packetizeFinishedAt);
	      ++statsPackets;
	      statsBytes += bytes.size();
	      if (packet.keyframe) {
        ++statsKeyframes;
        frameHadKeyframe = true;
        frameKeyframeSequence = streamSequence;
      }
	      const auto sendStartedAt = std::chrono::steady_clock::now();
	#ifdef _WIN32
	      if (tcpClient) {
	        tcpClient->sendAll(bytes.data(), bytes.size());
      } else if (udpClient) {
        const std::uint64_t pacingBudgetMicros = sanser::LatencyPolicy{options.ultraLowLatency}
          .sendBudgetMicros(currentStreamDurationMicros());
        statsUdpFragments += udpClient->sendPacket(bytes, pacingBudgetMicros);
      } else
#endif
	      {
	        output->write(reinterpret_cast<const char*>(bytes.data()), bytes.size());
	      }
	      const auto sendFinishedAt = std::chrono::steady_clock::now();
	      frameSendMicros += microsBetween(sendStartedAt, sendFinishedAt);
	    }
    if (awaitingKeyframeRequestSequence != 0) {
      if (frameHadKeyframe) {
        const double waitedMs = lastKeyframeRecoveryApplyAt.time_since_epoch().count() == 0
          ? 0.0
          : std::chrono::duration<double, std::milli>(
              std::chrono::steady_clock::now() - lastKeyframeRecoveryApplyAt).count();
        std::cerr << "SNV1_KEYFRAME_RECOVERED sequence=" << awaitingKeyframeRequestSequence
                  << " clientSequence=" << awaitingKeyframeClientSequence
                  << " reason=" << awaitingKeyframeReason
                  << " keyframeSequence=" << frameKeyframeSequence
                  << " framesWaited=" << awaitingKeyframeFrames
                  << " attempts=" << awaitingKeyframeAttempts
                  << " waitedMs=" << std::fixed << std::setprecision(1) << waitedMs
                  << "\n";
        awaitingKeyframeRequestSequence = 0;
        awaitingKeyframeClientSequence = 0;
        awaitingKeyframeVideoSequence = 0;
        awaitingKeyframeReason = "none";
        awaitingKeyframeFrames = 0;
        awaitingKeyframeAttempts = 0;
        lastKeyframeRecoveryApplyAt = {};
      } else {
        awaitingKeyframeFrames += 1;
        if (awaitingKeyframeFrames == 3 || awaitingKeyframeFrames % 3 == 0) {
          std::cerr << "SNV1_KEYFRAME_WAIT sequence=" << awaitingKeyframeRequestSequence
                    << " reason=" << awaitingKeyframeReason
                    << " frames=" << awaitingKeyframeFrames
                    << " attempts=" << awaitingKeyframeAttempts
                    << " nextAction=" << (awaitingKeyframeAttempts >= 2 ? "restart" : "force")
                    << "\n";
        }
      }
    }
	#ifdef _WIN32
	    if (!tcpClient && !udpClient)
	#endif
	    {
	      const auto flushStartedAt = std::chrono::steady_clock::now();
	      output->flush();
	      const auto flushFinishedAt = std::chrono::steady_clock::now();
	      frameSendMicros += microsBetween(flushStartedAt, flushFinishedAt);
	    }
	    const auto encodeSendFinishedAt = std::chrono::steady_clock::now();
	    observeMicros(statsEncodeMicros, statsEncodeMaxMicros, microsBetween(encodeStartedAt, encodeFinishedAt));
	    observeMicros(statsPacketizeMicros, statsPacketizeMaxMicros, framePacketizeMicros);
	    observeMicros(statsSendMicros, statsSendMaxMicros, frameSendMicros);
    // Include capture/preparation/control work, but exclude DXGI waiting for a
    // desktop change. An idle desktop is not host overload.
    const auto hostWorkMicros = microsBetween(frameStartedAt, encodeSendFinishedAt) - captureWaitMicros;
    statsHostWorkMicros += hostWorkMicros;
    statsHostMaxWorkMicros = std::max<std::uint64_t>(statsHostMaxWorkMicros, hostWorkMicros);
	    const std::uint64_t hostWorkBudgetMicros = currentStreamDurationMicros();
	    if (hostWorkBudgetMicros > 0 && hostWorkMicros > hostWorkBudgetMicros) {
	      statsHostOverBudgetFrames += 1;
	    }
    if (hasNetworkVideo && hostWorkBudgetMicros > 0) {
      const auto skipArmMicros = static_cast<std::uint64_t>(
        static_cast<double>(hostWorkBudgetMicros) * hostLateSkipArmRatio);
      if (hostWorkMicros > skipArmMicros) {
        const std::uint32_t skipCredit = hostWorkMicros > hostWorkBudgetMicros * 2
          ? maxHostLateSkipCredits
          : 1;
        const std::uint32_t previousCredits = hostLateSkipCredits;
        hostLateSkipCredits = std::max<std::uint32_t>(hostLateSkipCredits, skipCredit);
        if (hostLateSkipCredits != previousCredits) {
          std::cerr << "SNV1_HOST_FRAME_SKIP_ARM reason=late-work"
                    << " hostWorkMs=" << std::fixed << std::setprecision(1)
                    << (static_cast<double>(hostWorkMicros) / 1000.0)
                    << " budgetMs=" << (static_cast<double>(hostWorkBudgetMicros) / 1000.0)
                    << " credits=" << hostLateSkipCredits
                    << " maxCredits=" << maxHostLateSkipCredits
                    << "\n";
        }
      }
    }
	    ++capturedFrames;
    ++statsFrames;

    const auto statsNow = std::chrono::steady_clock::now();
    const double statsSeconds = std::chrono::duration<double>(statsNow - statsStartedAt).count();
    if (statsSeconds >= 1.0) {
      ++statsFeedbackWindowSequence;
      auto renderRecoveryHoldActive = [&]() {
        return renderRecoveryHoldWindows > 0 ||
          (renderRecoveryHoldConsumedWindow != 0 &&
           renderRecoveryHoldConsumedWindow == statsFeedbackWindowSequence);
      };
      auto renderRecoveryHoldWindowsForLog = [&]() {
        return std::max<std::uint32_t>(renderRecoveryHoldWindows, 1);
      };
	      auto consumeRenderRecoveryHoldWindow = [&]() {
	        if (renderRecoveryHoldWindows == 0 ||
	            renderRecoveryHoldConsumedWindow == statsFeedbackWindowSequence) {
	          return;
	        }
	        --renderRecoveryHoldWindows;
	        renderRecoveryHoldConsumedWindow = statsFeedbackWindowSequence;
	      };
	      auto clientPressureHoldActive = [&]() {
	        return clientPressureHoldWindows > 0 ||
	          (clientPressureHoldConsumedWindow != 0 &&
	           clientPressureHoldConsumedWindow == statsFeedbackWindowSequence);
	      };
	      auto clientPressureHoldWindowsForLog = [&]() {
	        return std::max<std::uint32_t>(clientPressureHoldWindows, 1);
	      };
	      auto consumeClientPressureHoldWindow = [&]() {
	        if (clientPressureHoldWindows == 0 ||
	            clientPressureHoldConsumedWindow == statsFeedbackWindowSequence) {
	          return;
	        }
	        --clientPressureHoldWindows;
	        clientPressureHoldConsumedWindow = statsFeedbackWindowSequence;
	      };
      auto feedbackAgeWindows = [&](std::uint64_t lastWindow) -> std::uint64_t {
        return lastWindow == 0 || statsFeedbackWindowSequence < lastWindow
          ? 0
          : statsFeedbackWindowSequence - lastWindow;
      };
      auto streamFeedbackFresh = [&]() {
        return seenFeedbackSequence == 0 ||
          (lastStreamFeedbackWindow != 0 &&
           feedbackAgeWindows(lastStreamFeedbackWindow) <= feedbackFreshWindowLimit);
      };
      auto udpRepairFeedbackFresh = [&]() {
        return options.udpConnect.empty() ||
          seenUdpRepairFeedbackSequence == 0 ||
          (lastUdpRepairFeedbackWindow != 0 &&
           feedbackAgeWindows(lastUdpRepairFeedbackWindow) <= feedbackFreshWindowLimit);
      };
      const bool streamFeedbackStale = seenFeedbackSequence != 0 && !streamFeedbackFresh();
      const bool udpRepairFeedbackStale = !options.udpConnect.empty() &&
                                          seenUdpRepairFeedbackSequence != 0 &&
                                          !udpRepairFeedbackFresh();
      if (streamFeedbackStale) {
        clearFeedbackWindows = 0;
        clearFrameFeedbackWindows = 0;
      }
      if (udpRepairFeedbackStale) {
        clearUdpRepairWindows = 0;
      }
      if ((streamFeedbackStale || udpRepairFeedbackStale) &&
          (lastFeedbackStaleLogWindow == 0 ||
           statsFeedbackWindowSequence - lastFeedbackStaleLogWindow >= feedbackStaleLogIntervalWindows)) {
        lastFeedbackStaleLogWindow = statsFeedbackWindowSequence;
        std::cerr << "SNV1_FEEDBACK_STALE"
                  << " stream=" << (streamFeedbackStale ? "yes" : "no")
                  << " streamAgeWindows=" << feedbackAgeWindows(lastStreamFeedbackWindow)
                  << " udpRepair=" << (udpRepairFeedbackStale ? "yes" : "no")
                  << " udpRepairAgeWindows=" << feedbackAgeWindows(lastUdpRepairFeedbackWindow)
                  << " streamClearWindows=" << clearFeedbackWindows
                  << " udpClearWindows=" << clearUdpRepairWindows
                  << "\n";
      }
      auto streamFeedbackClearEnough = [&]() {
        return seenFeedbackSequence == 0 ||
          (streamFeedbackFresh() && clearFeedbackWindows >= recoveryCrossClearWindows);
      };
      auto udpRepairClearEnough = [&]() {
        return options.udpConnect.empty() ||
          seenUdpRepairFeedbackSequence == 0 ||
          (udpRepairFeedbackFresh() && clearUdpRepairWindows >= recoveryCrossClearWindows);
      };
	      auto recoveryGateOpen = [&](bool fromUdpRepair) {
            if (adaptationPolicy.reducedIn(statsFeedbackWindowSequence)) return false;
	        if (renderRecoveryHoldActive()) return false;
	        if (clientPressureHoldActive()) return false;
	        if (recoveryIncreaseAppliedWindow == statsFeedbackWindowSequence) return false;
	        return fromUdpRepair ? streamFeedbackClearEnough() : udpRepairClearEnough();
	      };
	      auto recoveryGateReason = [&](bool fromUdpRepair) -> const char* {
            if (adaptationPolicy.reducedIn(statsFeedbackWindowSequence)) return "window-reduction-used";
	        if (renderRecoveryHoldActive()) return "render-recovery";
	        if (clientPressureHoldActive()) return "client-pressure";
	        if (recoveryIncreaseAppliedWindow == statsFeedbackWindowSequence) return "window-increase-used";
        if (fromUdpRepair && !streamFeedbackFresh()) return "stream-feedback-stale";
        if (!fromUdpRepair && !udpRepairFeedbackFresh()) return "udp-repair-feedback-stale";
        if (fromUdpRepair && !streamFeedbackClearEnough()) return "await-stream-clear";
        if (!fromUdpRepair && !udpRepairClearEnough()) return "await-udp-repair-clear";
        return "unknown";
      };
      auto logRecoveryGate = [&](const char* source, bool fromUdpRepair) {
        std::cerr << "SNV1_RECOVERY_GATE source=" << source
                  << " reason=" << recoveryGateReason(fromUdpRepair)
                  << " udpClearWindows=" << clearUdpRepairWindows
                  << " streamClearWindows=" << clearFeedbackWindows
	                  << " frameClearWindows=" << clearFrameFeedbackWindows
	                  << " renderHoldWindows=" << renderRecoveryHoldWindows
	                  << " clientHoldWindows=" << clientPressureHoldWindows
	                  << " clientHoldReason=" << clientPressureHoldReason
	                  << " streamAgeWindows=" << feedbackAgeWindows(lastStreamFeedbackWindow)
                  << " udpRepairAgeWindows=" << feedbackAgeWindows(lastUdpRepairFeedbackWindow)
                  << " bitrateMbps=" << (static_cast<double>(currentAdaptiveBitrate) / 1000000.0)
                  << " fps=" << currentAdaptiveFps
                  << "\n";
      };
      auto startupWarmupRecovering = [&]() {
        return startupWarmupEnabled &&
          (currentAdaptiveBitrate < maxAdaptiveBitrate ||
           currentAdaptiveFps < maxAdaptiveFps);
      };
      const double fps = static_cast<double>(statsFrames) / statsSeconds;
      const double mbps = (static_cast<double>(statsBytes) * 8.0) / statsSeconds / 1000000.0;
      const double hostBudgetMs = static_cast<double>(currentStreamDurationMicros()) / 1000.0;
      const double hostAvgWorkMs = statsFrames > 0
        ? (static_cast<double>(statsHostWorkMicros) / static_cast<double>(statsFrames) / 1000.0)
        : 0.0;
      const double hostMaxWorkMs = static_cast<double>(statsHostMaxWorkMicros) / 1000.0;
      const double hostOverBudgetRatio = statsFrames > 0
        ? static_cast<double>(statsHostOverBudgetFrames) / static_cast<double>(statsFrames)
        : 0.0;
	#ifdef _WIN32
		      if (udpClient) {
        const auto pacingStats = udpClient->takePacingStats();
        statsUdpPacedMs += pacingStats.sleptMs;
        statsUdpOvershootMs += pacingStats.overshootMs;
        statsUdpSocketMs += pacingStats.socketMs;
        statsUdpPacingWaitCalls+=pacingStats.waitCalls;
        statsUdpPacingGrouped+=pacingStats.groupedDatagrams;
        statsUdpPacingClampMs += pacingStats.clampedMs;
        statsUdpPacingClampEvents += pacingStats.clampEvents;
        statsUdpPacingClampPackets += pacingStats.clampPackets;
		        const auto cacheStats = udpClient->takeRetransmitCacheStats();
		        statsUdpCacheResets += cacheStats.resets;
		        statsUdpCacheDropped += cacheStats.droppedPackets;
        if (pacingStats.clampEvents > 0) {
          std::cerr << "SNU1_UDP_PACING_CLAMP events=" << pacingStats.clampEvents
                    << " packets=" << pacingStats.clampPackets
                    << " clampedMs=" << std::fixed << std::setprecision(1) << pacingStats.clampedMs
                    << " sleptMs=" << pacingStats.sleptMs
                    << " targetFps=" << currentAdaptiveFps
                    << " frameBudgetMs=" << (static_cast<double>(currentStreamDurationMicros()) / 1000.0)
                    << "\n";
        }
		      }
	#endif
	      auto avgStageMs = [&](std::uint64_t totalMicros) {
	        return statsFrames > 0
	          ? (static_cast<double>(totalMicros) / static_cast<double>(statsFrames) / 1000.0)
	          : 0.0;
	      };
	      auto maxStageMs = [](std::uint64_t maxMicros) {
	        return static_cast<double>(maxMicros) / 1000.0;
	      };
	      const double controlAvgMs = avgStageMs(statsControlMicros);
	      const double captureAvgMs = statsCaptureSamples > 0
            ? static_cast<double>(statsCaptureMicros) / statsCaptureSamples / 1000.0 : 0.0;
          const double captureWaitAvgMs = statsCapturePolls > 0
            ? static_cast<double>(statsCaptureWaitMicros) / statsCapturePolls / 1000.0 : 0.0;
	      const double prepAvgMs = avgStageMs(statsPrepMicros);
	      const double encodeAvgMs = avgStageMs(statsEncodeMicros);
	      const double packetizeAvgMs = avgStageMs(statsPacketizeMicros);
	      const double sendAvgMs = avgStageMs(statsSendMicros);
          gCaptureMs = statsCaptureSamples > 0 ? captureAvgMs : -1;
          gCaptureWaitMs = captureWaitAvgMs; gEncodeMs = encodeAvgMs; gSendMs = sendAvgMs;
          gPacingWaitMs = statsFrames > 0 ? statsUdpPacedMs / statsFrames : 0;
          gPacingOvershootMs = statsFrames > 0 ? statsUdpOvershootMs / statsFrames : 0;
          gSocketSendMs = statsFrames > 0 ? statsUdpSocketMs / statsFrames : 0;
	      const double udpPacedAvgMs = statsFrames > 0
	        ? statsUdpPacedMs / static_cast<double>(statsFrames)
	        : 0.0;
	      std::string hostBottleneck = "none";
	      double hostBottleneckMs = 0.0;
	      auto considerBottleneck = [&](const char* name, double value) {
	        if (value > hostBottleneckMs) {
	          hostBottleneck = name;
	          hostBottleneckMs = value;
	        }
	      };
	      considerBottleneck("control", controlAvgMs);
	      considerBottleneck("capture", captureAvgMs);
	      considerBottleneck("prep", prepAvgMs);
	      considerBottleneck("encode", encodeAvgMs);
	      considerBottleneck("packetize", packetizeAvgMs);
	      considerBottleneck("send", sendAvgMs);
	      std::cerr << "SNV1_STATS fps=" << std::fixed << std::setprecision(1) << fps
	                << " targetFps=" << currentAdaptiveFps
	                << " requestedFps=" << requestedFps
                << " frameDelayMs=" << (static_cast<double>(currentStreamDurationMicros()) / 1000.0)
                << " mbps=" << mbps
                << " packets=" << statsPackets
                << " keyframes=" << statsKeyframes
	                << " hostAvgWorkMs=" << hostAvgWorkMs
	                << " hostMaxWorkMs=" << hostMaxWorkMs
	                << " hostOverBudget=" << statsHostOverBudgetFrames
                << " hostLateSkips=" << statsHostLateSkips
                << " hostTimelineSkipMs=" << (static_cast<double>(statsHostTimelineSkipMicros) / 1000.0)
                << " hostSkipCredits=" << hostLateSkipCredits
	#ifdef _WIN32
	                << " udpFragments=" << statsUdpFragments
	                << " udpPacedMs=" << statsUdpPacedMs
                << " udpPaceClampMs=" << statsUdpPacingClampMs
                << " udpPaceClampEvents=" << statsUdpPacingClampEvents
                << " udpPaceClampPackets=" << statsUdpPacingClampPackets
	                << " cursorFrames=" << statsCursorFrames
                << " refreshFrames=" << statsRefreshFrames
                << " udpNackReq=" << statsUdpNackRequests
                << " udpNackMiss=" << statsUdpNackMisses
                << " udpRetransmits=" << statsUdpRetransmits
                << " udpRetransmitFragments=" << statsUdpRetransmitFragments
                << " udpNackDuplicate=" << statsUdpNackDuplicates
                << " udpNackQueueDrop=" << statsUdpNackQueueDrops
                << " udpNackExpired=" << statsUdpNackExpired
                << " udpNackDeferredFrames=" << statsUdpNackDeferredFrames
                << " udpNackPending=" << pendingUdpRetransmits.size()
                << " udpCacheReset=" << statsUdpCacheResets
                << " udpCacheDropped=" << statsUdpCacheDropped
	#endif
	                << "\n";
	      std::cerr << "SNV1_STAGE_PROFILE bottleneck=" << hostBottleneck
                    << " gpuInput=" << gGpuInput.load()
                    << " encoderSkipped=" << encoder->skippedCaptures()
	                << " bottleneckMs=" << hostBottleneckMs
	                << " budgetMs=" << hostBudgetMs
	                << " controlAvgMs=" << controlAvgMs
	                << " controlMaxMs=" << maxStageMs(statsControlMaxMicros)
	                << " captureAvgMs=" << captureAvgMs
	                << " captureMaxMs=" << maxStageMs(statsCaptureMaxMicros)
                    << " captureWaitAvgMs=" << captureWaitAvgMs
                    << " captureSamples=" << statsCaptureSamples
                    << " gpuPoolBusyDrops=" << duplicator.gpuPoolBusyDrops()
	                << " prepAvgMs=" << prepAvgMs
	                << " prepMaxMs=" << maxStageMs(statsPrepMaxMicros)
	                << " encodeAvgMs=" << encodeAvgMs
	                << " encodeMaxMs=" << maxStageMs(statsEncodeMaxMicros)
	                << " packetizeAvgMs=" << packetizeAvgMs
	                << " packetizeMaxMs=" << maxStageMs(statsPacketizeMaxMicros)
	                << " sendAvgMs=" << sendAvgMs
		                << " sendMaxMs=" << maxStageMs(statsSendMaxMicros)
		                << " udpPacedAvgMs=" << udpPacedAvgMs
                    << " udpWaitOvershootAvgMs=" << gPacingOvershootMs.load()
                    << " udpSocketAvgMs=" << gSocketSendMs.load()
                    << " udpPacingWaitCalls=" << statsUdpPacingWaitCalls
                    << " udpPacingGrouped=" << statsUdpPacingGrouped
		                << " udpPacedTotalMs=" << statsUdpPacedMs
#ifdef _WIN32
	                << " udpPaceClampMs=" << statsUdpPacingClampMs
	                << " udpPaceClampEvents=" << statsUdpPacingClampEvents
	                << " udpPaceClampPackets=" << statsUdpPacingClampPackets
#endif
		                << "\n";

          const auto repairFeedback = latestUdpRepairFeedback();
          if (repairFeedback.sequence != 0 && repairFeedback.sequence != seenUdpRepairFeedbackSequence) {
            adaptationPolicy.observeDelivery(statsFeedbackWindowSequence, currentAdaptiveBitrate,
              repairFeedback.deliveredBps, mbps * 1000000.0,
              repairFeedback.rttMs >= 0 ? repairFeedback.rttMs : repairFeedback.rttSmoothedMs,
              gSocketSendMs.load());
          }

	      const bool hostWorkSevere = hasNetworkVideo && statsFrames > 0 &&
                                  hostBudgetMs > 0.0 &&
                                  (hostAvgWorkMs > hostBudgetMs * hostWorkSevereRatio ||
                                   hostOverBudgetRatio >= hostOverBudgetSevereRatio ||
                                   hostMaxWorkMs > hostBudgetMs * 2.25);
	      const bool hostWorkCongested = hasNetworkVideo && statsFrames > 0 &&
	                                     hostBudgetMs > 0.0 &&
	                                     (hostAvgWorkMs > hostBudgetMs * hostWorkCongestedRatio ||
	                                      hostOverBudgetRatio >= hostOverBudgetCongestedRatio ||
	                                      hostMaxWorkMs > hostBudgetMs * 1.60);
	      if (hostWorkSevere || hostWorkCongested) {
	        clearUdpRepairWindows = 0;
	        clearFeedbackWindows = 0;
	        clearFrameFeedbackWindows = 0;
	        std::uint32_t nextBitrate = currentAdaptiveBitrate;
	        std::uint32_t nextFps = currentAdaptiveFps;
          double hostBitrateFactor = 1.0;
          double hostFpsFactor = 1.0;
          std::string hostAdaptMode;
          if (hostBottleneck == "packetize" || hostBottleneck == "send") {
            hostAdaptMode = "network-send";
            hostBitrateFactor = adaptationPolicy.networkBitrateFactor(
              statsFeedbackWindowSequence, 0, false, true);
          } else {
            hostAdaptMode = "processing-fps";
            if (adaptiveFramePacing) {
              hostFpsFactor = adaptationPolicy.processingFpsFactor(statsFeedbackWindowSequence, hostWorkSevere);
            }
          }
	        nextBitrate = static_cast<std::uint32_t>(
	          static_cast<double>(currentAdaptiveBitrate) * hostBitrateFactor);
	        if (adaptiveFramePacing) {
	          nextFps = static_cast<std::uint32_t>(
	            std::floor(static_cast<double>(currentAdaptiveFps) * hostFpsFactor));
	        }

	        if (adaptiveFramePacing) {
	          nextFps = std::clamp(nextFps, minAdaptiveFps, maxAdaptiveFps);
	          if (nextFps != currentAdaptiveFps) {
            currentAdaptiveFps = nextFps;
            adaptiveFrameDelay = frameDelayForFps(currentAdaptiveFps);
            adaptiveCaptureTimeoutMs = captureTimeoutForFps(currentAdaptiveFps);
            std::cerr << "SNV1_FRAME_ADAPT source=host-work"
                      << " pressure=" << (hostWorkSevere ? "severe" : "congested")
                      << " currentFps=" << currentAdaptiveFps
                      << " minFps=" << minAdaptiveFps
                      << " maxFps=" << maxAdaptiveFps
                      << " frameDelayMs=" << std::fixed << std::setprecision(1)
                      << (static_cast<double>(adaptiveFrameDelay.count()) / 1000.0)
	                      << " captureTimeoutMs=" << adaptiveCaptureTimeoutMs
	                      << " adaptMode=" << hostAdaptMode
	                      << " fpsFactor=" << hostFpsFactor
	                      << " bitrateFactor=" << hostBitrateFactor
	                      << " bottleneck=" << hostBottleneck
	                      << " hostAvgWorkMs=" << hostAvgWorkMs
	                      << " hostMaxWorkMs=" << hostMaxWorkMs
	                      << "\n";
          }
        }

        nextBitrate = std::clamp(nextBitrate, minAdaptiveBitrate, maxAdaptiveBitrate);
        const std::uint32_t hostDelta = nextBitrate > currentAdaptiveBitrate
          ? nextBitrate - currentAdaptiveBitrate
          : currentAdaptiveBitrate - nextBitrate;
        bool applied = false;
        bool restarted = false;
        if (hostDelta >= 250000) {
          applied = encoder->setBitrate(nextBitrate);
          if (applied) {
            currentAdaptiveBitrate = encoder->bitrate();
          } else {
            const bool enoughCooldown = lastEncoderRestartAt.time_since_epoch().count() == 0
              || statsNow - lastEncoderRestartAt > std::chrono::seconds(3);
            if (enoughCooldown && restartEncoder(nextBitrate, "host-work-adapt")) {
              currentAdaptiveBitrate = nextBitrate;
              lastEncoderRestartAt = statsNow;
              restarted = true;
              applied = true;
            }
          }
#ifdef _WIN32
          if (applied && udpClient) {
            udpClient->setBitrate(currentAdaptiveBitrate);
          }
#endif
        }
	        std::cerr << "SNV1_HOST_OVERLOAD pressure=" << (hostWorkSevere ? "severe" : "congested")
		                  << " bottleneck=" << hostBottleneck
		                  << " bottleneckMs=" << hostBottleneckMs
		                  << " adaptMode=" << hostAdaptMode
		                  << " bitrateFactor=" << hostBitrateFactor
		                  << " fpsFactor=" << hostFpsFactor
		                  << " hostAvgWorkMs=" << hostAvgWorkMs
		                  << " hostMaxWorkMs=" << hostMaxWorkMs
	                  << " hostBudgetMs=" << hostBudgetMs
	                  << " overBudgetFrames=" << statsHostOverBudgetFrames
	                  << " overBudgetRatio=" << hostOverBudgetRatio
                  << " lateSkips=" << statsHostLateSkips
                  << " timelineSkipMs=" << (static_cast<double>(statsHostTimelineSkipMicros) / 1000.0)
                  << " skipCredits=" << hostLateSkipCredits
	                  << " requestedMbps=" << (static_cast<double>(nextBitrate) / 1000000.0)
                  << " currentMbps=" << (static_cast<double>(currentAdaptiveBitrate) / 1000000.0)
                  << " fps=" << currentAdaptiveFps
                  << " applied=" << (applied ? "yes" : "no")
                  << " restarted=" << (restarted ? "yes" : "no")
                  << "\n";
      }

      if (repairFeedback.sequence != 0 && repairFeedback.sequence != seenUdpRepairFeedbackSequence) {
        seenUdpRepairFeedbackSequence = repairFeedback.sequence;
        lastUdpRepairFeedbackWindow = statsFeedbackWindowSequence;
        std::uint32_t nextBitrate = currentAdaptiveBitrate;
        std::uint32_t nextFps = currentAdaptiveFps;
        const double deliveryFactor = adaptationPolicy.networkBitrateFactor(statsFeedbackWindowSequence,
          repairFeedback.lossPercent, repairFeedback.nackTimedOut > 0);
        if (repairFeedback.pressure > 0 || deliveryFactor < 1.0) {
          clearUdpRepairWindows = 0;
          clearFeedbackWindows = 0;
          clearFrameFeedbackWindows = 0;
          nextBitrate = static_cast<std::uint32_t>(currentAdaptiveBitrate * deliveryFactor);
          // Repair feedback describes network delivery, not host/client compute.
          // Keep FPS unchanged so a bandwidth reduction does not also add judder.
	        } else if (repairFeedback.pressure < 0) {
	          if (renderRecoveryHoldActive() || clientPressureHoldActive()) {
	            clearUdpRepairWindows = 0;
	            std::cerr << "SNV1_ADAPT_HOLD source=udp-repair"
	                      << " reason=" << (clientPressureHoldActive() ? "client-pressure" : "render-recovery")
	                      << " holdWindows=" << (clientPressureHoldActive()
	                           ? clientPressureHoldWindowsForLog()
	                           : renderRecoveryHoldWindowsForLog())
	                      << " clientHoldReason=" << clientPressureHoldReason
	                      << " bitrateMbps=" << (static_cast<double>(currentAdaptiveBitrate) / 1000000.0)
	                      << " fps=" << currentAdaptiveFps
	                      << "\n";
	            if (clientPressureHoldActive()) {
	              consumeClientPressureHoldWindow();
	            } else {
	              consumeRenderRecoveryHoldWindow();
	            }
	          } else {
            clearUdpRepairWindows += 1;
            const bool warmupRecovering = startupWarmupRecovering();
            const std::uint32_t bitrateClearWindows = warmupRecovering
              ? startupBitrateClearWindows
              : udpRepairBitrateClearWindows;
            const std::uint32_t frameClearWindows = warmupRecovering
              ? startupFrameClearWindows
              : udpRepairFrameClearWindows;
            const bool wantsBitrateRecovery = clearUdpRepairWindows >= bitrateClearWindows;
            const bool wantsFrameRecovery = adaptiveFramePacing &&
                                            clearUdpRepairWindows >= frameClearWindows;
            if (wantsBitrateRecovery || wantsFrameRecovery) {
              if (recoveryGateOpen(true)) {
                if (wantsBitrateRecovery) {
                  const double factor = warmupRecovering ? 1.18 : 1.10;
                  nextBitrate = static_cast<std::uint32_t>(
                    static_cast<double>(currentAdaptiveBitrate) * factor);
                }
                if (wantsFrameRecovery) {
                  const std::uint32_t step = std::max<std::uint32_t>(
                    1,
                    maxAdaptiveFps / (warmupRecovering ? 6 : 15));
                  nextFps = std::min<std::uint32_t>(maxAdaptiveFps, currentAdaptiveFps + step);
                  clearUdpRepairWindows = 0;
                }
                recoveryIncreaseAppliedWindow = statsFeedbackWindowSequence;
              } else {
                logRecoveryGate("udp-repair", true);
                clearUdpRepairWindows = std::min(clearUdpRepairWindows, udpRepairFrameClearWindows);
              }
            }
          }
        } else {
          clearUdpRepairWindows = 0;
        }

        if (adaptiveFramePacing) {
          nextFps = std::clamp(nextFps, minAdaptiveFps, maxAdaptiveFps);
          if (nextFps != currentAdaptiveFps) {
            currentAdaptiveFps = nextFps;
            adaptiveFrameDelay = frameDelayForFps(currentAdaptiveFps);
            adaptiveCaptureTimeoutMs = captureTimeoutForFps(currentAdaptiveFps);
            std::cerr << "SNV1_FRAME_ADAPT source=udp-repair"
                      << " pressure=" << pressureLabel(repairFeedback.pressure)
                      << " currentFps=" << currentAdaptiveFps
                      << " minFps=" << minAdaptiveFps
                      << " maxFps=" << maxAdaptiveFps
                      << " frameDelayMs=" << std::fixed << std::setprecision(1)
                      << (static_cast<double>(adaptiveFrameDelay.count()) / 1000.0)
	                      << " captureTimeoutMs=" << adaptiveCaptureTimeoutMs
                      << " lossPercent=" << repairFeedback.lossPercent
                      << " rttMs=" << repairFeedback.rttMs
	                      << " nackSent=" << repairFeedback.nackSent
                      << " nackTimedOut=" << repairFeedback.nackTimedOut
                      << " jitterSkipped=" << repairFeedback.jitterSkipped
                      << "\n";
          }
        }

        nextBitrate = std::clamp(nextBitrate, minAdaptiveBitrate, maxAdaptiveBitrate);
        const std::uint32_t repairDelta = nextBitrate > currentAdaptiveBitrate
          ? nextBitrate - currentAdaptiveBitrate
          : currentAdaptiveBitrate - nextBitrate;
        if (repairDelta >= 250000) {
          bool applied = encoder->setBitrate(nextBitrate);
          bool restarted = false;
          if (applied) {
            currentAdaptiveBitrate = encoder->bitrate();
          } else {
            const bool enoughCooldown = lastEncoderRestartAt.time_since_epoch().count() == 0
              || statsNow - lastEncoderRestartAt > std::chrono::seconds(3);
            if (enoughCooldown && restartEncoder(nextBitrate, "udp-repair-adapt")) {
              currentAdaptiveBitrate = nextBitrate;
              lastEncoderRestartAt = statsNow;
              restarted = true;
              applied = true;
            }
          }
#ifdef _WIN32
          if (applied && udpClient) {
            udpClient->setBitrate(currentAdaptiveBitrate);
          }
#endif
          std::cerr << "SNV1_ADAPT source=udp-repair"
                    << " pressure=" << pressureLabel(repairFeedback.pressure)
                    << " requestedMbps=" << (static_cast<double>(nextBitrate) / 1000000.0)
                    << " deliveredMbps=" << repairFeedback.deliveredBps / 1000000.0
                    << " estimatedDeliveryMbps=" << adaptationPolicy.deliveryEstimateBps() / 1000000.0
                    << " currentMbps=" << (static_cast<double>(currentAdaptiveBitrate) / 1000000.0)
	                    << " applied=" << (applied ? "yes" : "no")
	                    << " restarted=" << (restarted ? "yes" : "no")
                    << " lossPercent=" << repairFeedback.lossPercent
                    << " rttMs=" << repairFeedback.rttMs
                    << " rttMaxMs=" << repairFeedback.rttMaxMs
	                    << " nackSent=" << repairFeedback.nackSent
                    << " nackRecovered=" << repairFeedback.nackRecovered
                    << " nackTimedOut=" << repairFeedback.nackTimedOut
                    << " nackPending=" << repairFeedback.nackPending
                    << " retransmitCompleted=" << repairFeedback.retransmitCompleted
                    << " jitterSkipped=" << repairFeedback.jitterSkipped
                    << " malformed=" << repairFeedback.malformed
                    << "\n";
        }
      }

      const auto feedback = latestStreamFeedback();
      if (feedback.sequence != 0 && feedback.sequence != seenFeedbackSequence) {
        seenFeedbackSequence = feedback.sequence;
        lastStreamFeedbackWindow = statsFeedbackWindowSequence;
        std::uint32_t nextBitrate = currentAdaptiveBitrate;
	        std::uint32_t nextFps = currentAdaptiveFps;
	        const bool hasDecodeFeedback = feedback.decodeSamples > 0 || feedback.decodeOverBudget > 0 ||
	                                       feedback.decodeAvgMs >= 0.0 || feedback.decodeMaxMs >= 0.0;
          const bool hasLatencyDropFeedback = feedback.latencyDropped > 0 ||
            feedback.keyframeWaitDropped > 0 || feedback.latencyKeyframeRequests > 0 ||
            feedback.latencyKeyframeSuppressed > 0 || feedback.latencyLateMaxMs >= 0.0;
          const bool hasRenderFeedback = feedback.source == "render" || feedback.rendered > 0;
          // Coalescing alone is normal for a newest-frame queue. Require actual
          // backlog/late presentation, or decode work above the frame budget.
          const bool renderQueuePressure = hasRenderFeedback &&
            (feedback.renderQueueDepth >= 3 ||
             (feedback.renderMaxPresentLateMs > 22.0 && feedback.renderDroppedLate > 0));
          const bool decodePressure = hasDecodeFeedback &&
            (feedback.decodeAvgMs > hostBudgetMs || feedback.decodeOverBudget > 1);
          std::string clientAdaptMode = "observe";
          double clientBitrateFactor = 1.0;
          double clientFpsFactor = 1.0;
          if (feedback.pressure > 0) {
            clientBitrateFactor = adaptationPolicy.networkBitrateFactor(
              statsFeedbackWindowSequence, feedback.lossPercent, false);
            if (clientBitrateFactor < 1.0) {
              clientAdaptMode = "sustained-loss";
            } else if (!adaptationPolicy.bitrateReducedIn(statsFeedbackWindowSequence) &&
                       (renderQueuePressure || decodePressure)) {
              clientAdaptMode = decodePressure ? "client-decode" : "render-queue";
              if (adaptiveFramePacing) {
                clientFpsFactor = adaptationPolicy.processingFpsFactor(
                  statsFeedbackWindowSequence, feedback.pressure >= 2);
              }
            }
          }
	        if (feedback.pressure > 0) {
	          std::uint32_t holdWindows = feedback.pressure >= 2 ? 4 : 2;
	          if (clientAdaptMode == "render-queue") {
	            holdWindows = feedback.pressure >= 2 ? 5 : 3;
	          } else if (clientAdaptMode == "client-decode") {
	            holdWindows = feedback.pressure >= 2 ? 5 : 3;
	          }
	          clientPressureHoldWindows = std::max(clientPressureHoldWindows, holdWindows);
	          clientPressureHoldReason = clientAdaptMode;
	        }
	        if (hasRenderFeedback &&
	            (feedback.renderAdaptiveUp > 0 || feedback.renderAdaptiveDelayMs >= 10.0)) {
	          const std::uint32_t holdWindows = feedback.renderAdaptiveDelayMs >= 16.0 ? 5 : 3;
	          renderRecoveryHoldWindows = std::max(renderRecoveryHoldWindows, holdWindows);
	        }
	        if (feedback.pressure >= 2) {
	          clearFeedbackWindows = 0;
	          clearFrameFeedbackWindows = 0;
	          nextBitrate = static_cast<std::uint32_t>(
	            static_cast<double>(currentAdaptiveBitrate) * clientBitrateFactor);
	          if (adaptiveFramePacing) {
	            nextFps = static_cast<std::uint32_t>(
	              std::floor(static_cast<double>(currentAdaptiveFps) * clientFpsFactor));
	          }
	        } else if (feedback.pressure == 1) {
	          clearFeedbackWindows = 0;
	          clearFrameFeedbackWindows = 0;
	          nextBitrate = static_cast<std::uint32_t>(
	            static_cast<double>(currentAdaptiveBitrate) * clientBitrateFactor);
	          if (adaptiveFramePacing) {
	            nextFps = static_cast<std::uint32_t>(
	              std::floor(static_cast<double>(currentAdaptiveFps) * clientFpsFactor));
	          }
	        } else if (feedback.pressure < 0) {
	          if ((hasRenderFeedback && renderRecoveryHoldActive()) || clientPressureHoldActive()) {
	            std::cerr << "SNV1_ADAPT_HOLD source=" << feedback.source
	                      << " reason=" << (clientPressureHoldActive() ? "client-pressure" : "render-recovery")
	                      << " holdWindows=" << (clientPressureHoldActive()
	                           ? clientPressureHoldWindowsForLog()
	                           : renderRecoveryHoldWindowsForLog())
	                      << " clientHoldReason=" << clientPressureHoldReason
	                      << " adaptiveDelayMs=" << feedback.renderAdaptiveDelayMs
	                      << " adaptiveUp=" << feedback.renderAdaptiveUp
	                      << " adaptiveDown=" << feedback.renderAdaptiveDown
	                      << " bitrateMbps=" << (static_cast<double>(currentAdaptiveBitrate) / 1000000.0)
	                      << " fps=" << currentAdaptiveFps
	                      << "\n";
	            if (clientPressureHoldActive()) {
	              consumeClientPressureHoldWindow();
	            } else {
	              consumeRenderRecoveryHoldWindow();
	            }
	            clearFeedbackWindows = 0;
	            clearFrameFeedbackWindows = 0;
          } else {
            clearFeedbackWindows += 1;
            clearFrameFeedbackWindows += 1;
            const bool warmupRecovering = startupWarmupRecovering();
            const std::uint32_t bitrateClearWindows = warmupRecovering
              ? startupBitrateClearWindows
              : streamBitrateClearWindows;
            const std::uint32_t frameClearWindows = warmupRecovering
              ? startupFrameClearWindows
              : streamFrameClearWindows;
            const bool wantsBitrateRecovery = clearFeedbackWindows >= bitrateClearWindows;
            const bool wantsFrameRecovery = adaptiveFramePacing &&
                                            clearFrameFeedbackWindows >= frameClearWindows;
            if (wantsBitrateRecovery || wantsFrameRecovery) {
              if (recoveryGateOpen(false)) {
                if (wantsBitrateRecovery) {
                  const double factor = warmupRecovering ? 1.22 : 1.12;
                  nextBitrate = static_cast<std::uint32_t>(
                    static_cast<double>(currentAdaptiveBitrate) * factor);
                  clearFeedbackWindows = 0;
                }
                if (wantsFrameRecovery) {
                  const std::uint32_t step = std::max<std::uint32_t>(
                    1,
                    maxAdaptiveFps / (warmupRecovering ? 6 : 12));
                  nextFps = std::min<std::uint32_t>(maxAdaptiveFps, currentAdaptiveFps + step);
                  clearFrameFeedbackWindows = 0;
                }
                recoveryIncreaseAppliedWindow = statsFeedbackWindowSequence;
              } else {
                logRecoveryGate(feedback.source.c_str(), false);
                clearFeedbackWindows = std::min(clearFeedbackWindows, streamBitrateClearWindows);
                clearFrameFeedbackWindows = std::min(clearFrameFeedbackWindows, streamFrameClearWindows);
              }
            }
          }
        } else {
          clearFeedbackWindows = 0;
          clearFrameFeedbackWindows = 0;
        }

        if (adaptiveFramePacing) {
          nextFps = std::clamp(nextFps, minAdaptiveFps, maxAdaptiveFps);
          if (nextFps != currentAdaptiveFps) {
            currentAdaptiveFps = nextFps;
            adaptiveFrameDelay = frameDelayForFps(currentAdaptiveFps);
            adaptiveCaptureTimeoutMs = captureTimeoutForFps(currentAdaptiveFps);
            std::cerr << "SNV1_FRAME_ADAPT source=" << feedback.source
                      << " pressure=" << pressureLabel(feedback.pressure)
                      << " currentFps=" << currentAdaptiveFps
                      << " minFps=" << minAdaptiveFps
                      << " maxFps=" << maxAdaptiveFps
	                      << " frameDelayMs=" << std::fixed << std::setprecision(1)
	                      << (static_cast<double>(adaptiveFrameDelay.count()) / 1000.0)
		                      << " captureTimeoutMs=" << adaptiveCaptureTimeoutMs
		                      << " adaptMode=" << clientAdaptMode
		                      << " bitrateFactor=" << clientBitrateFactor
		                      << " fpsFactor=" << clientFpsFactor
		                      << " lossPercent=" << feedback.lossPercent
		                      << " rttMs=" << feedback.rttMs
		                      << " rttMaxMs=" << feedback.rttMaxMs;
            if (feedback.source == "render" || feedback.rendered > 0) {
	              std::cerr << " renderQueue=" << feedback.renderQueueDepth
	                        << " renderDropQ=" << feedback.renderDroppedQueue
	                        << " renderDropLate=" << feedback.renderDroppedLate
	                        << " renderCoalesced=" << feedback.renderCoalesced
                          << " renderQueueReset=" << feedback.renderQueuePressureReset
	                        << " renderAdaptiveDelayMs=" << feedback.renderAdaptiveDelayMs
	                        << " renderMaxLateMs=" << feedback.renderMaxPresentLateMs;
            }
            if (hasDecodeFeedback) {
              std::cerr << " decodeAvgMs=" << feedback.decodeAvgMs
	                        << " decodeMaxMs=" << feedback.decodeMaxMs
	                        << " decodeOverBudget=" << feedback.decodeOverBudget;
	            }
	            if (hasLatencyDropFeedback) {
	              std::cerr << " latencyDropped=" << feedback.latencyDropped
	                        << " keyframeWaitDropped=" << feedback.keyframeWaitDropped
	                        << " latencyKeyframeReq=" << feedback.latencyKeyframeRequests
	                        << " latencyKeyframeSuppress=" << feedback.latencyKeyframeSuppressed
	                        << " latencyLateMaxMs=" << feedback.latencyLateMaxMs;
	            }
	            std::cerr << "\n";
	          }
	        }

        nextBitrate = std::clamp(nextBitrate, minAdaptiveBitrate, maxAdaptiveBitrate);
        const std::uint32_t delta = nextBitrate > currentAdaptiveBitrate
          ? nextBitrate - currentAdaptiveBitrate
          : currentAdaptiveBitrate - nextBitrate;
        if (delta >= 250000) {
          bool applied = encoder->setBitrate(nextBitrate);
          bool restarted = false;
          if (applied) {
            currentAdaptiveBitrate = encoder->bitrate();
          } else {
            const bool enoughCooldown = lastEncoderRestartAt.time_since_epoch().count() == 0
              || statsNow - lastEncoderRestartAt > std::chrono::seconds(3);
            if (enoughCooldown && restartEncoder(nextBitrate, "bitrate-adapt")) {
              currentAdaptiveBitrate = nextBitrate;
              lastEncoderRestartAt = statsNow;
              restarted = true;
              applied = true;
            }
          }
#ifdef _WIN32
          if (applied && udpClient) {
            udpClient->setBitrate(currentAdaptiveBitrate);
          }
#endif
          std::cerr << "SNV1_ADAPT source=" << feedback.source
                    << " pressure=" << pressureLabel(feedback.pressure)
                    << " requestedMbps=" << (static_cast<double>(nextBitrate) / 1000000.0)
                    << " deliveredMbps=" << repairFeedback.deliveredBps / 1000000.0
                    << " estimatedDeliveryMbps=" << adaptationPolicy.deliveryEstimateBps() / 1000000.0
                    << " currentMbps=" << (static_cast<double>(currentAdaptiveBitrate) / 1000000.0)
	                    << " applied=" << (applied ? "yes" : "no")
	                    << " restarted=" << (restarted ? "yes" : "no")
		                    << " adaptMode=" << clientAdaptMode
		                    << " bitrateFactor=" << clientBitrateFactor
		                    << " fpsFactor=" << clientFpsFactor
		                    << " lossPercent=" << feedback.lossPercent
		                    << " rttMs=" << feedback.rttMs
		                    << " rttMaxMs=" << feedback.rttMaxMs
		                    << " jitterMs=" << feedback.jitterMs
                      << " avgAgeMs=" << feedback.avgAgeMs
                      << " dropped=" << feedback.dropped;
          if (hasDecodeFeedback) {
            std::cerr << " decodeAvgMs=" << feedback.decodeAvgMs
	                      << " decodeMaxMs=" << feedback.decodeMaxMs
	                      << " decodeOverBudget=" << feedback.decodeOverBudget;
	          }
	          if (hasLatencyDropFeedback) {
	            std::cerr << " latencyDropped=" << feedback.latencyDropped
	                      << " keyframeWaitDropped=" << feedback.keyframeWaitDropped
	                      << " latencyKeyframeReq=" << feedback.latencyKeyframeRequests
	                      << " latencyKeyframeSuppress=" << feedback.latencyKeyframeSuppressed
	                      << " latencyLateMaxMs=" << feedback.latencyLateMaxMs;
	          }
	          if (feedback.source == "render" || feedback.rendered > 0) {
	            std::cerr << " renderQueue=" << feedback.renderQueueDepth
	                      << " renderDropQ=" << feedback.renderDroppedQueue
	                      << " renderDropLate=" << feedback.renderDroppedLate
	                      << " renderCoalesced=" << feedback.renderCoalesced
                        << " renderQueueReset=" << feedback.renderQueuePressureReset
	                      << " renderAdaptiveDelayMs=" << feedback.renderAdaptiveDelayMs
	                      << " renderAvgLateMs=" << feedback.renderAvgPresentLateMs
                      << " renderMaxLateMs=" << feedback.renderMaxPresentLateMs;
          }
          std::cerr << "\n";
        }
      }

      statsStartedAt = statsNow;
      statsFrames = 0;
      statsPackets = 0;
      statsBytes = 0;
		      statsHostWorkMicros = 0;
		      statsHostMaxWorkMicros = 0;
		      statsHostOverBudgetFrames = 0;
		      statsHostLateSkips = 0;
		      statsHostTimelineSkipMicros = 0;
		      statsControlMicros = 0;
	      statsControlMaxMicros = 0;
          statsCaptureSamples = 0;
          statsCapturePolls = 0;
          statsCaptureWaitMicros = 0;
	      statsCaptureMicros = 0;
	      statsCaptureMaxMicros = 0;
	      statsPrepMicros = 0;
	      statsPrepMaxMicros = 0;
	      statsEncodeMicros = 0;
	      statsEncodeMaxMicros = 0;
	      statsPacketizeMicros = 0;
	      statsPacketizeMaxMicros = 0;
	      statsSendMicros = 0;
	      statsSendMaxMicros = 0;
	      statsUdpFragments = 0;
	      statsUdpPacedMs = 0.0;
          statsUdpOvershootMs = 0.0;
          statsUdpSocketMs = 0.0;
          statsUdpPacingWaitCalls=statsUdpPacingGrouped=0;
	      statsKeyframes = 0;
#ifdef _WIN32
      statsCursorFrames = 0;
      statsRefreshFrames = 0;
      statsUdpNackRequests = 0;
      statsUdpNackMisses = 0;
	      statsUdpRetransmits = 0;
	      statsUdpRetransmitFragments = 0;
	      statsUdpNackDuplicates = 0;
	      statsUdpNackQueueDrops = 0;
	      statsUdpNackExpired = 0;
	      statsUdpNackDeferredFrames = 0;
	      statsUdpCacheResets = 0;
	      statsUdpCacheDropped = 0;
      statsUdpPacingClampMs = 0.0;
      statsUdpPacingClampEvents = 0;
      statsUdpPacingClampPackets = 0;
	#endif
    }

    if (options.intervalMs > 0) {
      std::this_thread::sleep_for(std::chrono::milliseconds(options.intervalMs));
    } else if (adaptiveFrameDelay.count() > 0) {
      std::this_thread::sleep_until(frameStartedAt + adaptiveFrameDelay);
    }
  }

  auto packets = encoder->finish();
  for (const auto& packet : packets) {
    const auto streamPacket = normalizePacketTimestamp(
      packet,
      currentStreamDurationMicros());
    const auto bytes = makeEncodedPacketBytes(streamPacket,
                                              streamDimensions.width,
                                              streamDimensions.height,
                                              sequence++,
                                              encoder->codec(),
                                              encoder->usingHardware());
#ifdef _WIN32
    if (tcpClient) {
      tcpClient->sendAll(bytes.data(), bytes.size());
    } else if (udpClient) {
      udpClient->sendPacket(bytes);
    } else
#endif
    {
      output->write(reinterpret_cast<const char*>(bytes.data()), bytes.size());
    }
  }
#ifdef _WIN32
  if (!tcpClient && !udpClient)
#endif
  {
    output->flush();
  }

  std::cerr << "SNV1 packet stream wrote " << sequence << " packet(s).\n";
  return 0;
}

#ifdef SANSER_AUDIO_TEST
void testLegacyVideoFragmentRepair() {
  WinsockRuntime runtime;
  const auto require=[](bool ok,const char* message) { if(!ok) throw std::runtime_error(message); };
  // Exercise the actual JSON/control handler, cached host packetizer and repair
  // cursor without opening a capture/encoder/device or changing real input.
  const std::string nack=R"({"type":"video-nack","packetIds":[1],"missingRanges":[1,198,199,1,150,150]})";
  handleControlPayload(nack);
  VideoNackSnapshot request;
  require(takeNextVideoNack(request) && request.packetIds.size()==1 && request.missingRanges.size()==2,
          "Fragment NACK did not reach the production host queue");
  for(const auto malformed:{"[1,2,]","[1 2 3]","[1,2","[1,2,3.5]","[01,2,3]","[1,2,18446744073709551616]"})
    require(jsonUint64ArrayValue(std::string("{\"missingRanges\":")+malformed+"}","missingRanges").empty(),
            "Malformed NACK was accepted as a partial hint");
  static std::vector<std::vector<std::uint8_t>> sent;
  static bool refuseNext=false;
  sent.clear();
  auto crypto=std::make_shared<MediaCryptoState>(std::string(48,'s'));
  crypto->rotateForNonce("synthetic-selective-video-repair");
  UdpVideoClient sender("127.0.0.1:9",20000000,false,crypto,0,{},
    +[](SOCKET,const char* data,int length,int)->int {
      if(refuseNext) { refuseNext=false; WSASetLastError(WSAEWOULDBLOCK); return SOCKET_ERROR; }
      sent.emplace_back(reinterpret_cast<const std::uint8_t*>(data),reinterpret_cast<const std::uint8_t*>(data)+length);
      return length;
    });
  const std::vector<std::uint8_t> frame(200*1152,0x6a);
  require(sender.sendPacket(frame)==200 && sent.size()==200,"Synthetic host frame was not packetized");
  sent.clear();
  sanser::video::RepairCursor repair(1,request.missingRanges);
  refuseNext=true;
  auto result=sender.resendPacketChunk(1,sender.retransmitGeneration(),repair.first(),repair.chunkSize(6),std::chrono::microseconds(2200));
  repair.advance(result.fragmentsSent,result.complete);
  require(result.cacheHit && result.fragmentsSent==0 && repair.first()==150 && !repair.complete(),
          "Would-block consumed a selective repair fragment");
  while(!repair.complete()) {
    result=sender.resendPacketChunk(1,sender.retransmitGeneration(),repair.first(),repair.chunkSize(6),std::chrono::microseconds(2200));
    require(result.cacheHit && result.fragmentsSent>0,"Selective repair stalled in the actual host cache");
    repair.advance(result.fragmentsSent,result.complete);
  }
  require(sent.size()==3,"Host resent received fragments instead of the three holes");
  const std::array<unsigned,3> expected{150,198,199};
  std::uint64_t lastAuth=200;
  const auto state=crypto->snapshot();
  for(std::size_t i=0;i<sent.size();++i) {
    auto& bytes=sent[i];
    UdpVideoAuthenticatedFragmentHeader header{};std::memcpy(&header,bytes.data(),sizeof(header));
    require(header.packetId==1 && header.fragmentIndex==expected[i] && header.fragmentCount==200 &&
            (header.flags&4) && header.authEpoch==state.epoch && header.authSeq>lastAuth,
            "Selective repair changed IDs, lost repair flags or reused authentication sequence");
    lastAuth=header.authSeq;
    std::memset(bytes.data()+offsetof(UdpVideoAuthenticatedFragmentHeader,authTag),0,kUdpAuthTagHexSize);
    require(std::string(header.authTag,kUdpAuthTagHexSize)==udpDatagramMacHex(state.videoAuthKey,"video",bytes.data(),bytes.size()),
            "Selective repair authentication failed");
    chacha20Xor(bytes.data()+sizeof(header),header.payloadSize,state.videoCryptoKey,"video",header.authSeq);
    require(std::all_of(bytes.begin()+sizeof(header),bytes.end(),[](auto byte) { return byte==0x6a; }),
            "Selective repair damaged encoded payload");
  }
  // Generation changes must still invalidate the retransmit cache.
  const auto generation=sender.retransmitGeneration();
  crypto->rotateForNonce("synthetic-selective-video-next-generation");
  require(!sender.resendPacketChunk(1,generation,150,1,std::chrono::microseconds(2200)).cacheHit,
          "Selective repair crossed a media generation");
  for(unsigned i=0;i<65;++i) requestVideoRetransmit("synthetic-queue-cap",i,{1},{{1,1,1}});
  require(gVideoNackQueue.size()==kMaxQueuedVideoNacks && gVideoNackQueue.back().missingRanges.empty(),
          "Coalesced requests retained an incomplete selective hint");
  gVideoNackQueue.clear();
  std::cout<<"Host fragment repair: production NACK parsing, selective encrypted datagrams, would-block, epoch and overload fallback passed\n";
}
#endif

int main(int argc, char** argv) {
  try {
#ifdef _WIN32
    if(argc==2 && std::string_view(argv[1])=="--uac-ready-json") {
      const bool ready=sanser::uac::probeInput();
      const auto health=sanser::uac::health();
      std::cout<<"{\"ready\":"<<(ready ? "true":"false")
        <<",\"stage\":"<<health.lastStage<<",\"status\":"<<health.lastStatus
        <<",\"check\":"<<health.lastCheck<<",\"win32\":"<<health.lastError<<"}\n";
      return 0;
    }
#endif
#ifdef SANSER_UAC_TEST
  if(argc>=2 && std::string_view(argv[1])=="--test-uac-input") return testUacInput(argc,argv);
  if(argc==2 && std::string_view(argv[1])=="--test-input-dispatch") {
    // Simulate OS/helper rejection, including a stale ERROR_SUCCESS. No real
    // input, UAC desktop, foreground app, capture or audio device is accessed.
    bool allowed=false; unsigned attempts=0;
    gInputDispatchTestHook=[&](INPUT&,sanser::uac::InputDispatch& dispatch) -> UINT {
      ++attempts; SetLastError(ERROR_SUCCESS);
      dispatch.sourceIntegrity=8192; dispatch.targetIntegrity=12288;
      if(allowed) { dispatch.privileged=1; return 1; }
      dispatch.failureStatus=4; dispatch.failureError=ERROR_ACCESS_DENIED; return 0;
    };
    struct Restore { ~Restore() { gInputDispatchTestHook={}; } } restore;
    const auto require=[](bool ok,const char* message) { if(!ok) throw std::runtime_error(message); };
    const KeyInjection key{static_cast<std::uint16_t>('A'),0x1e,false,true};
    require(!sendMouseButtonRaw(0,true),"Denied click must not report success from a void fallback API");
    require(!sendWheel(1.0,false),"Denied scroll must not report success from stale GetLastError");
    require(!sendVirtualKeyRaw('A',true),"Denied virtual key must not report false success");
    require(!sendKeyInjectionRaw(key,true),"Denied scan-code key must not replay through another API");
    require(!movePointerRelative(1,1).moved,"Denied relative movement must remain rejected");
    require(attempts==5 && gInputOsRejected==5 && gInputOsDirect==0 && gInputOsPrivileged==0,
      "Exactly one attempt and one rejection must be recorded per denied event");
    allowed=true; require(sendMouseButton(0,true),"Accepted click must still work");
    allowed=false; require(!sendMouseButton(0,false) && gRemoteMouseButtonsDown[0],"Denied mouse release must retain owned state");
    allowed=true; require(sendMouseButton(0,false) && !gRemoteMouseButtonsDown[0],"Recovered mouse release must clear owned state");
    require(sendKeyInjection(key,true),"Accepted scan-code key must still work");
    allowed=false; require(!sendKeyInjection(key,false) && remoteKeyDown(key),"Denied key release must retain owned state");
    allowed=true; require(sendKeyInjection(key,false) && !remoteKeyDown(key),"Recovered key release must clear owned state");
    require(gInputOsPrivileged==4 && gInputOsRejected==7 && gInputFailureError==ERROR_ACCESS_DENIED,
      "Execution health must distinguish privileged acceptance and rejection");
    require(sendMouseButton(0,true) && sendKeyInjection(key,true),"Set up owned input for Reset recovery");
    allowed=false; resetRemoteInputState("synthetic-denial");
    require(gRemoteMouseButtonsDown[0] && remoteKeyDown(key),"Denied Reset must retain keys/buttons for a later recovery");
    allowed=true; resetRemoteInputState("synthetic-recovery");
    require(!gRemoteMouseButtonsDown[0] && !remoteKeyDown(key),"Later Reset must release retained input without replaying presses");
    const auto settled=attempts; resetRemoteInputState("synthetic-idempotent");
    require(attempts==settled,"A successful Reset must not repeat releases");
    std::vector<INPUT> shortcutEvents;unsigned failAt=0;
    gInputDispatchTestHook=[&](INPUT& input,sanser::uac::InputDispatch& dispatch)->UINT {
      shortcutEvents.push_back(input);
      if(failAt && shortcutEvents.size()==failAt){dispatch.failureStatus=4;dispatch.failureError=ERROR_ACCESS_DENIED;return 0;}
      dispatch.privileged=1;return 1;
    };
    const std::string named="{\"type\":\"host-shortcut\",\"action\":\"desktop\"}";
    const bool oldAllowed=gRemoteInputAllowed.exchange(false);
    struct RestorePolicy {bool value;~RestorePolicy(){gRemoteInputAllowed=value;}} restorePolicy{oldAllowed};
    require(handleControlPayload(named,true)==0 && shortcutEvents.empty(),"Host policy allowed fixed shortcut");
    gRemoteInputAllowed=true;
    require(handleControlPayload(named)==0 && shortcutEvents.empty(),"Unauthenticated channel allowed fixed shortcut");
    require(handleControlPayload("{\"type\":\"host-shortcut\",\"action\":\"arbitrary\"}",true)==0 && shortcutEvents.empty(),"Unlisted shortcut reached OS");
    require(handleControlPayload(named,true)==1 && shortcutEvents.size()==4,"Fixed action did not produce balanced edges");
    require(shortcutEvents.front().ki.wScan==0x5b && (shortcutEvents.front().ki.dwFlags&KEYEVENTF_EXTENDEDKEY) &&
      shortcutEvents.back().ki.wScan==0x5b && (shortcutEvents.back().ki.dwFlags&KEYEVENTF_KEYUP),"Win shortcut aliased to Mac Command/Ctrl");
    shortcutEvents.clear();failAt=2;
    require(handleControlPayload(named,true)==0 && shortcutEvents.size()==4 &&
      (shortcutEvents[2].ki.dwFlags&KEYEVENTF_KEYUP) && (shortcutEvents[3].ki.dwFlags&KEYEVENTF_KEYUP),"Partial shortcut retried a press instead of reverse cleanup");
    shortcutEvents.clear();failAt=3;
    require(handleControlPayload(named,true)==0,"Rejected key-up reported success");
    const KeyInjection keyD{0,0x20,false,true};require(remoteKeyDown(keyD),"Failed release lost tracked ownership");
    failAt=0;resetRemoteInputState("synthetic-shortcut-recovery");require(!remoteKeyDown(keyD),"Watchdog/reset could not recover failed shortcut release");
    std::cout<<"Legacy input: denied clicks/scroll/keys, no false-success fallback, no key replay and recovered releases passed\n";
    return 0;
  }
#endif
#ifdef SANSER_AUDIO_TEST
    if(argc==2 && std::string_view(argv[1])=="--test-video-repair") { testLegacyVideoFragmentRepair(); return 0; }
    if(argc==2 && std::string_view(argv[1])=="--test-audio-wire") {
      WinsockRuntime runtime;
      struct SocketStop { SOCKET fd=socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP); ~SocketStop() { if(fd!=INVALID_SOCKET) closesocket(fd); } } listener;
      if(listener.fd==INVALID_SOCKET) throw std::runtime_error("Audio wire test socket");
      sockaddr_in address{}; address.sin_family=AF_INET; address.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
      if(bind(listener.fd,reinterpret_cast<sockaddr*>(&address),sizeof(address))) throw std::runtime_error("Audio wire test bind");
      int size=sizeof(address); getsockname(listener.fd,reinterpret_cast<sockaddr*>(&address),&size);
      DWORD timeout=1000; setsockopt(listener.fd,SOL_SOCKET,SO_RCVTIMEO,reinterpret_cast<const char*>(&timeout),sizeof(timeout));
      std::string endpoint="127.0.0.1:"+std::to_string(ntohs(address.sin_port));
      auto crypto=std::make_shared<MediaCryptoState>(std::string(48,'s')); crypto->rotateForNonce("synthetic-audio-nonce-one");
      unsigned starts=0;
      std::unique_ptr<UdpAudioClient> sender;
      const auto launch=[&](const std::string& target) {
        ++starts;
        sender=std::make_unique<UdpAudioClient>(target,crypto);
      };
      // Parse real launcher options and exercise the production capture opt-in
      // with synthetic PCM. No desktop capture or audio device is opened.
      char executable[]="sanser-host-windows",flag[]="--audio-udp-connect";
      char* disabledArgs[]={executable};
      startLegacyAudioSender(parseOptions(1,disabledArgs),launch);
      if(starts || sender) throw std::runtime_error("Disabled legacy audio started capture");
      char* enabledArgs[]={executable,flag,endpoint.data()};
      startLegacyAudioSender(parseOptions(3,enabledArgs),launch);
      if(starts!=1 || !sender) throw std::runtime_error("Legacy audio launcher failed to start the configured sender");
      std::array<float,480> samples{}; for(std::size_t i=0;i<samples.size();i+=2) { samples[i]=0.25F; samples[i+1]=-0.25F; }
      for(unsigned epoch=0;epoch<3;++epoch) {
        if(epoch==1) crypto->rotateForNonce("synthetic-audio-nonce-two");
        if(epoch==2) sender->resetCapture(); // hot-unplug without a network epoch change
        const auto expectedSequence=epoch==2 ? 2U : 1U;
        if(sender->sendStereoFloat(48000,samples.data(),240,true,true)!=1) throw std::runtime_error("Fixed Opus block missing");
        std::array<std::uint8_t,1400> packet{}; const int received=recv(listener.fd,reinterpret_cast<char*>(packet.data()),static_cast<int>(packet.size()),0);
        if(received<=static_cast<int>(sizeof(AudioAuthenticatedPacketHeader))) throw std::runtime_error("Opus wire receive timeout");
        AudioAuthenticatedPacketHeader header; std::memcpy(&header,packet.data(),sizeof(header));
        const auto state=crypto->snapshot();
        if(std::memcmp(header.magic,"SNA6",4) || header.sequence!=expectedSequence || header.authSeq!=expectedSequence || header.authEpoch!=state.epoch || header.payloadSize+sizeof(header)!=static_cast<std::size_t>(received)) throw std::runtime_error("Opus epoch/route/size/header mismatch");
        std::memset(packet.data()+offsetof(AudioAuthenticatedPacketHeader,authTag),0,kUdpAuthTagHexSize);
        if(std::string(header.authTag,kUdpAuthTagHexSize)!=udpDatagramMacHex(state.audioAuthKey,"audio",packet.data(),received)) throw std::runtime_error("Opus audio authentication mismatch");
        chacha20Xor(packet.data()+sizeof(header),header.payloadSize,state.audioCryptoKey,"audio",header.authSeq);
        const auto decoded=sanser::audio::unpack({packet.data()+sizeof(header),header.payloadSize});
        sanser::audio::Decoder decoder;
        if(!decoded || decoded->sequence!=expectedSequence || !decoder.decode(decoded->payload)) throw std::runtime_error("Opus audio payload cannot decode");
      }
      if(sender->sendStereoFloat(48000,samples.data(),240,true,false)!=1) throw std::runtime_error("PCM fallback block missing");
      std::array<char,1400> pcm{}; if(recv(listener.fd,pcm.data(),static_cast<int>(pcm.size()),0)<=0 || std::memcmp(pcm.data(),"SNA4",4)) throw std::runtime_error("PCM fallback format changed");
      static int nextSendError=0;
      UdpAudioClient intermittent(endpoint,crypto,+[](SOCKET fd,const char* data,int length,int flags)->int {
        if(nextSendError) { const int error=std::exchange(nextSendError,0); WSASetLastError(error); return SOCKET_ERROR; }
        return ::send(fd,data,length,flags);
      });
      unsigned expectedSequence=0;
      for(bool opus:{false,true}) for(int error:{WSAEWOULDBLOCK,WSAENOBUFS,WSAENETUNREACH,WSAECONNRESET}) {
        nextSendError=error;
        if(intermittent.sendStereoFloat(48000,samples.data(),240,true,opus)!=0)
          throw std::runtime_error("Transient audio loss reported a successful send");
        if(intermittent.sendStereoFloat(48000,samples.data(),240,true,opus)!=1)
          throw std::runtime_error("Transient audio loss permanently stopped the sender");
        expectedSequence+=2;
        std::array<char,1400> receivedPacket{};
        const int bytes=recv(listener.fd,receivedPacket.data(),static_cast<int>(receivedPacket.size()),0);
        if(bytes<=static_cast<int>(sizeof(AudioAuthenticatedPacketHeader))) throw std::runtime_error("Recovered audio did not reach the wire");
        AudioAuthenticatedPacketHeader header;
        std::memcpy(&header,receivedPacket.data(),sizeof(header));
        if(header.sequence!=expectedSequence || header.authSeq!=expectedSequence)
          throw std::runtime_error("Lost audio sequence was reused after a transient send error");
      }
      // The legacy video path must preserve cached partial frames when the
      // socket briefly refuses a datagram. No screen/encoder is opened here.
      static unsigned videoCalls=0,failVideoAt=0;
      static int videoError=0;
      UdpVideoClient video(endpoint,20000000,false,crypto,0,{},
        +[](SOCKET fd,const char* data,int length,int flags)->int {
          if(++videoCalls==failVideoAt) { WSASetLastError(videoError); return SOCKET_ERROR; }
          return ::send(fd,data,length,flags);
        });
      const std::vector<std::uint8_t> picture(2400,0x62);
      for(int error:{WSAEWOULDBLOCK,WSAENOBUFS,WSAENETUNREACH,WSAECONNRESET}) {
        videoCalls=0; failVideoAt=2; videoError=error;
        if(video.sendPacket(picture)!=1) throw std::runtime_error("Transient video failure lost its successful fragment prefix");
        std::array<char,1500> receivedPacket{};
        if(recv(listener.fd,receivedPacket.data(),static_cast<int>(receivedPacket.size()),0)<=0)
          throw std::runtime_error("Video prefix did not reach the receiver");
        UdpVideoAuthenticatedFragmentHeader header{}; std::memcpy(&header,receivedPacket.data(),sizeof(header));
        if(header.fragmentIndex!=0) throw std::runtime_error("Video prefix offset mismatch");
        const auto repaired=video.resendPacketChunk(header.packetId,video.retransmitGeneration(),1,32,std::chrono::microseconds(1000));
        if(!repaired.cacheHit || repaired.fragmentsSent!=2 || repaired.nextFragment!=3 || !repaired.complete)
          throw std::runtime_error("Transient video failure could not resume at its missing fragment");
        for(unsigned fragment=1;fragment<=2;++fragment) {
          if(recv(listener.fd,receivedPacket.data(),static_cast<int>(receivedPacket.size()),0)<=0)
            throw std::runtime_error("Repaired video fragment did not reach the receiver");
          std::memcpy(&header,receivedPacket.data(),sizeof(header));
          if(header.fragmentIndex!=fragment) throw std::runtime_error("Video repair skipped or replayed the wrong fragment");
        }
      }
      videoCalls=0; failVideoAt=1; videoError=WSAENOTSOCK;
      bool fatal=false;
      try { (void)video.sendPacket(picture); } catch(const std::runtime_error&) { fatal=true; }
      if(!fatal) throw std::runtime_error("Invalid legacy video socket was hidden as packet loss");
      const bool oldUltra=gUltraLowLatency;
      gUltraLowLatency=true;
      UdpVideoClient paced(endpoint,20000000,true,crypto,0,{},
        +[](SOCKET,const char*,int length,int)->int { return length; });
      paced.sendPacket(std::vector<std::uint8_t>(48000,0x63));
      const auto pacedStats=paced.takePacingStats();
      gUltraLowLatency=oldUltra;
      // Report the runner's actual waits without a flaky latency threshold.
      // Virtual-clock tests enforce the advance/group/bandwidth contracts.
      std::cout<<"Legacy pacing runner: waitCalls="<<pacedStats.waitCalls
        <<" groupedDatagrams="<<pacedStats.groupedDatagrams<<" overshootMs="<<pacedStats.overshootMs<<'\n';
      std::cout<<"Legacy media: authenticated Opus/PCM, route reset and partial UDP video repair after transient errors passed\n";
      return 0;
    }
#endif
    for (int i = 1; i < argc; ++i) {
      if (std::string_view(argv[i]) == "--snv2") return sanser::desktop::runWindows(true, argc, argv);
    }
    if (argc == 2 && std::string_view(argv[1]) == "--version") {
      std::cout << sanser::kProductName << " " << sanser::kVersion
                << " protocol=" << static_cast<unsigned>(sanser::kProtocolVersion)
                << " engine=host-windows\n";
      return 0;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--capabilities-json") {
      std::cout << "{\"product\":\"Sanser\",\"version\":\"" << sanser::kVersion
                << "\",\"protocolVersion\":" << static_cast<unsigned>(sanser::kProtocolVersion)
                << ",\"engine\":\"host-windows\","
                   "\"nativeSnv2\":true,\"nativeDirect\":true,\"crossPlatform\":true,\"multiViewerHost\":true,"
                   "\"h264EncoderImplementation\":true,"
                   "\"hevcEncoderImplementation\":true,\"audioImplementation\":true,\"externalVoiceGate\":true,\"groupVoiceImplementation\":true,\"groupVoiceFloatingControls\":true,\"snv2AudioImplementation\":true,"
                   "\"inputImplementation\":true,\"clipboardImplementation\":true,\"unicodeInputImplementation\":true,\"gamepadImplementation\":true}\n";
      return 0;
    }
    makeProcessDpiAware();
    // Host-local privacy screen flags (set only from this host's own
    // preferences). The legacy path has one viewer per engine process, so the
    // overlay lives for the process: Windows removes it on exit or crash.
    bool privacyScreen=false, privacyBlockInput=false;
    sanser::blocked::List blockedApps;
    sanser::blocked::Region sharedRegion;
    std::vector<char*> legacyArgs;
    for (int i = 0; i < argc; ++i) {
      const std::string_view arg(argv[i]);
      if (i > 0 && arg == "--privacy-screen") { privacyScreen = true; continue; }
      if (i > 0 && arg == "--privacy-block-input") { privacyBlockInput = true; continue; }
      if (i > 0 && arg == "--blocked-app") {
        if (i + 1 >= argc) throw std::runtime_error("Missing --blocked-app value");
        blockedApps.add(argv[++i]);
        continue;
      }
      if (i > 0 && arg == "--shared-region") {
        if (i + 1 >= argc) throw std::runtime_error("Missing --shared-region value");
        sharedRegion = sanser::blocked::Region::parse(argv[++i]);
        continue;
      }
      legacyArgs.push_back(argv[i]);
    }
    sanser::blocked::configureWindows(blockedApps, sharedRegion);
    Options options = parseOptions(static_cast<int>(legacyArgs.size()), legacyArgs.data());
    std::unique_ptr<sanser::desktop::WindowsPrivacyScreen> privacy;
    if (privacyScreen && options.encodePipe) {
      privacy = std::make_unique<sanser::desktop::WindowsPrivacyScreen>(true, privacyBlockInput);
      privacy->update(true);
    }
    gRemoteInputAllowed.store(options.remoteInputEnabled, std::memory_order_relaxed);
    // Ctrl+Alt+K at this PC ends remote input for the session.
    std::unique_ptr<sanser::desktop::WindowsControlCutoff> controlCutoff;
    if (options.encodePipe && options.remoteInputEnabled)
      controlCutoff = std::make_unique<sanser::desktop::WindowsControlCutoff>(true);
    if (options.sessionToken.empty()) {
      if (const char* token = std::getenv("SANSER_NATIVE_SESSION_TOKEN")) {
        options.sessionToken = token;
      }
    }

    if (options.listEncoders) {
      listHardwareVideoEncoders(std::cout);
      return 0;
    }

    DesktopDuplicator duplicator;
    duplicator.initialize(options.adapterIndex, options.outputIndex);
    sanser::blocked::setWindowsOutputBounds(duplicator.left(), duplicator.top(), duplicator.width(), duplicator.height());
    if (sanser::blocked::windowsEnabled()) {
      duplicator.setMaskProvider([] { return sanser::blocked::windowsMask(); });
      std::cerr << "SNBLOCKED apps=" << blockedApps.size() << " region=" << (sharedRegion.active() ? 1 : 0) << " platform=windows path=legacy\n";
    }
    {
      std::lock_guard<std::mutex> lock(gInputBoundsMutex);
      gInputBounds = {
        static_cast<int>(duplicator.left()),
        static_cast<int>(duplicator.top()),
        static_cast<int>(duplicator.width()),
        static_cast<int>(duplicator.height())
      };
    }
    std::cerr << "SNINPUT target bounds left=" << gInputBounds.left
              << " top=" << gInputBounds.top
              << " width=" << gInputBounds.width
              << " height=" << gInputBounds.height
              << "\n";

    if (options.pipe) {
      return runPipeMode(duplicator, options);
    }

    if (options.encodePipe) {
      return runEncodedPipeMode(duplicator, options);
    }

    if (options.encode) {
      return runEncodeMode(duplicator, options);
    }

    std::filesystem::create_directories(options.outputDir);

    std::cout << "Desktop Duplication initialized: "
              << duplicator.width() << "x" << duplicator.height() << "\n";

    std::uint32_t saved = 0;
    while (saved < options.frames) {
      FrameBgra frame;
      if (!duplicator.captureFrame(frame, 1000)) {
        std::cout << "Timed out waiting for a changed frame.\n";
        continue;
      }

      auto file = options.outputDir / ("frame_" + std::to_string(saved) + ".bmp");
      writeBmp(file, frame);
      std::cout << "Wrote " << file.string() << "\n";
      ++saved;

      if (options.intervalMs > 0) {
        std::this_thread::sleep_for(std::chrono::milliseconds(options.intervalMs));
      }
    }

    return 0;
  } catch (const std::exception& error) {
    std::cerr << "sanser-host-windows error: " << error.what() << "\n";
    return 1;
  }
}

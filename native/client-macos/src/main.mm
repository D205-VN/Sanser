#include "udp_io_policy.h"
#include "engine.h"
#include "latency_policy.h"
#include "legacy_video_repair.h"
#include "control_timing.h"
#include "input_retry.h"
#include "udp_echo.h"
#include "audio_playout.h"
#include "opus_audio.h"
#import <Cocoa/Cocoa.h>
#import <CoreHaptics/CoreHaptics.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <dispatch/dispatch.h>

#include <chrono>
#include "sanser_version.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <cmath>
#include <deque>
#include <queue>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <sstream>
#include <span>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <netdb.h>
#include <poll.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>
#include "legacy_host_shortcut.h"
#import "../../platforms/macos/shortcuts_panel.h"

namespace {

sanser::LatencyPolicy gLatencyPolicy;
// 0 hidden, 1 compact one-line status, 2 full stage table. Control+Option+8 cycles.
std::atomic<int> gOverlayMode{0};
bool gViewOnly = false;
bool gShortcutInputReleased = false; // Main-thread physical input/focus gate.
std::atomic<bool> gHostCapturePaused{false};
struct HostHelperFailure {
  bool known=false;
  std::uint64_t failures=0,stage=0,status=0,error=0,check=0;
};
std::mutex gHostHelperMutex;
HostHelperFailure gHostHelperFailure;
std::string hostHelperFailureText(const HostHelperFailure& failure) {
  if(!failure.known || !failure.failures) return {};
  const char* reason="Helper response failed";
  switch(failure.stage) {
    case 1: reason="Cannot connect to Windows helper"; break;
    case 2: reason="Windows helper verification failed"; break;
    case 3: reason="Windows worker was not ready"; break;
    case 4: reason="Cannot send to Windows helper"; break;
    case 5: reason="Windows helper response failed"; break;
    case 6: reason="Windows helper frame failed"; break;
    default: break;
  }
  if(failure.stage==2) {
    switch(failure.check) {
      case 2: reason="Cannot query Windows service manager"; break;
      case 3: reason="Cannot query helper service status/config"; break;
      case 4: reason="Helper endpoint does not match the service"; break;
      case 5: reason="Helper service configuration is unavailable"; break;
      case 6: reason="Helper service identity does not match"; break;
      case 7: reason="Helper service installation path does not match"; break;
      default: break;
    }
  }
  if(failure.status==4) reason="Host console session is unavailable";
  if(failure.status==5) reason="Helper cannot access the input desktop";
  if(failure.status==6) reason="Windows helper input was rejected";
  if(failure.status==8) reason="Helper cannot capture the protected desktop";
  return std::string("\n\nLast helper failure:\n")+reason+"\nError code: "+std::to_string(failure.error)
    +"\nCheck UAC support on the Windows host.";
}
bool gOverlayShortcutDown = false;
constexpr unsigned short kOverlayShortcutKeyCode = 0x1C; // macOS ANSI 8 (number row)
struct LiveLatency {
  std::atomic<double> capture{-1}, captureWait{-1}, encode{-1}, send{-1}, rtt{-1}, inputRtt{-1}, hostInput{-1};
  std::atomic<double> jitter{-1}, decode{-1}, renderGpu{-1};
  std::atomic<double> pacingWait{-1}, pacingOvershoot{-1}, socketSend{-1};
  std::atomic<double> echoRtt{-1}, echoHostHold{-1};
  std::atomic<std::uint64_t> echoUpdated{0};
  std::atomic<double> receiveVideoQueueMax{-1};
  std::atomic<std::uint64_t> receiveQueueUpdated{0};
  std::atomic<double> hostControlSendLock{-1}, hostControlSendCall{-1};
  std::atomic<double> wireEstimate{-1}, controlApp{-1}, controlSocket{-1};
  std::atomic<double> macSendQueue{-1}, hostControlQueue{-1}, hostControlWork{-1}, macReceiveQueue{-1};
  std::atomic<std::uint64_t> controlTimingUpdated{0};
  std::atomic<int> gpuInput{-1};
  std::atomic<std::uint64_t> hostUpdated{0}, inputUpdated{0}, decodeUpdated{0};
} gLiveLatency;
sanser::ControlTimingTracker gControlTiming;


constexpr std::uint32_t kSnvCodecH264 = 1;
constexpr std::uint32_t kSnvCodecHevc = 2;
constexpr std::size_t kMaxControlHeaderBytes = 64 * 1024;
constexpr std::size_t kMaxControlPayloadBytes = 4 * 1024 * 1024;
constexpr std::size_t kMaxSnvHeaderBytes = 64 * 1024;
constexpr std::size_t kMaxSnvPayloadBytes = 64 * 1024 * 1024;
constexpr std::size_t kMaxUdpVideoDatagramBytes = 1500;
constexpr std::size_t kMaxUdpVideoPacketBytes = 32 * 1024 * 1024;
constexpr std::size_t kMaxUdpVideoFragments = 32 * 1024;
constexpr std::size_t kMaxUdpVideoAssemblyBytes = 128 * 1024 * 1024;

CMVideoCodecType fourcc(char a, char b, char c, char d) {
  return (static_cast<CMVideoCodecType>(a) << 24)
       | (static_cast<CMVideoCodecType>(b) << 16)
       | (static_cast<CMVideoCodecType>(c) << 8)
       | static_cast<CMVideoCodecType>(d);
}

std::string jsonEscape(const char* value) {
  std::ostringstream escaped;
  for (const char* cursor = value ? value : ""; *cursor; ++cursor) {
    const char ch = *cursor;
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

std::string nsStringToUtf8(NSString* value) {
  return value ? std::string([value UTF8String] ?: "") : "";
}

std::string cfStringToUtf8(CFStringRef value) {
  if (!value) return "";
  char buffer[1024]{};
  if (CFStringGetCString(value, buffer, sizeof(buffer), kCFStringEncodingUTF8)) {
    return buffer;
  }
  const CFIndex length = CFStringGetLength(value);
  const CFIndex maxSize = CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8) + 1;
  std::string out(static_cast<std::size_t>(std::max<CFIndex>(maxSize, 1)), '\0');
  if (!CFStringGetCString(value, out.data(), out.size(), kCFStringEncodingUTF8)) {
    return "";
  }
  out.resize(std::strlen(out.c_str()));
  return out;
}

std::string boolText(bool value) {
  return value ? "yes" : "no";
}

id<MTLDevice> defaultMetalDevice() {
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  if (device) return device;

  NSArray<id<MTLDevice>>* devices = MTLCopyAllDevices();
  if ([devices count] > 0) return [devices objectAtIndex:0];
  return nil;
}

void printMetalDevices() {
  NSArray<id<MTLDevice>>* devices = MTLCopyAllDevices();
  std::cout << "Metal devices found: " << [devices count] << "\n";
  for (id<MTLDevice> device in devices) {
    std::cout << "  - " << nsStringToUtf8([device name]) << "\n";
  }
}

void printHelp() {
  std::cout
    << "sanser-client-macos --probe\n"
    << "sanser-client-macos --decode-snv capture_h264.snv [--max-packets N]\n"
    << "sanser-client-macos --listen-snv PORT [--max-packets N]\n"
    << "sanser-client-macos --listen-render-snv PORT [--control-port PORT] [--audio-port PORT] [--audio-jitter-ms N] [--max-packets N] [--session-token TOKEN] [--log-input] [--fullscreen] [--hide-cursor] [--relative-mouse]\n"
    << "sanser-client-macos --metal-test [--seconds 5]\n"
    << "sanser-client-macos --clipboard-read\n"
    << "sanser-client-macos --clipboard-write \"text\"\n"
    << "\n"
    << "Phase 5 prototype:\n"
    << "  --probe           Print VideoToolbox hardware decode and Metal availability\n"
    << "  --decode-snv P    Decode an SNV1 H.264 packet file with VideoToolbox\n"
    << "  --listen-snv P    Listen for SNV1 H.264 packets over TCP and decode them\n"
    << "  --listen-render-snv P Listen over TCP, render with Metal, send native input back\n"
    << "  --ultra-low-latency Latest decoded frame, zero base pacing, adaptive UDP repair\n"
    << "  --udp-video      Listen for SNU1/SNU2 UDP video instead of TCP video\n"
    << "  --session-token T Require host control proof and HMAC-authenticated control packets\n"
    << "  --control-port P  Dedicated native input/stats TCP port; defaults to render port + 1, 0 disables\n"
    << "  --audio-port P   Listen for SNA1/SNA2 float32 or negotiated SNA3/SNA4 PCM16 audio; defaults to render port + 2, 0 disables\n"
    << "  --audio-jitter-ms N Target SNA1 audio jitter buffer, default 24 ms\n"
    << "  --audio-device UID Output audio device UID; default uses the current macOS output\n"
    << "  --audio-volume N Client playback volume 0.0-1.0, default 1.0\n"
    << "  --audio-muted    Start client audio muted\n"
    << "  --disable-audio  Disable client audio output, including multiplexed UDP\n"
    << "  --list-audio-devices Print macOS output audio device UIDs\n"
    << "  --max-packets N   Stop SNV decode after N packets\n"
    << "  --log-input       Print each native input event for debugging\n"
    << "  --fullscreen      Open the Metal renderer fullscreen\n"
    << "  --hide-cursor     Hide the local cursor while the renderer is open\n"
    << "  --relative-mouse  Grab macOS mouse movement and send relative dx/dy input\n"
    << "  --metal-test      Open a Metal window and log native input events to stdout\n"
    << "  --seconds N       Auto-close Metal test after N seconds; 0 keeps it open\n"
    << "  --clipboard-read  Print macOS pasteboard text\n"
    << "  --clipboard-write Write text into macOS pasteboard\n";
}

void printCodecSupport(const char* label, CMVideoCodecType codec) {
  bool supported = false;
  if (@available(macOS 10.13, *)) {
    supported = VTIsHardwareDecodeSupported(codec);
  }
  std::cout << "VideoToolbox " << label << " hardware decode: " << boolText(supported) << "\n";
}

std::string audioObjectString(AudioObjectID objectId, AudioObjectPropertySelector selector) {
  AudioObjectPropertyAddress address{selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  CFStringRef value = nullptr;
  UInt32 size = sizeof(value);
  if (AudioObjectGetPropertyData(objectId, &address, 0, nullptr, &size, &value) != noErr || !value) {
    return "";
  }
  std::string out = cfStringToUtf8(value);
  CFRelease(value);
  return out;
}

std::uint32_t audioOutputChannelCount(AudioDeviceID deviceId) {
  AudioObjectPropertyAddress address{
    kAudioDevicePropertyStreamConfiguration,
    kAudioDevicePropertyScopeOutput,
    kAudioObjectPropertyElementMain
  };
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(deviceId, &address, 0, nullptr, &size) != noErr || size == 0) {
    return 0;
  }
  std::vector<std::uint8_t> storage(size);
  auto* bufferList = reinterpret_cast<AudioBufferList*>(storage.data());
  if (AudioObjectGetPropertyData(deviceId, &address, 0, nullptr, &size, bufferList) != noErr) {
    return 0;
  }

  std::uint32_t channels = 0;
  for (UInt32 i = 0; i < bufferList->mNumberBuffers; ++i) {
    channels += bufferList->mBuffers[i].mNumberChannels;
  }
  return channels;
}

AudioDeviceID defaultOutputAudioDevice() {
  AudioDeviceID deviceId = kAudioObjectUnknown;
  UInt32 size = sizeof(deviceId);
  AudioObjectPropertyAddress address{
    kAudioHardwarePropertyDefaultOutputDevice,
    kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain
  };
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &deviceId) != noErr) {
    return kAudioObjectUnknown;
  }
  return deviceId;
}

int listAudioOutputDevices() {
  AudioObjectPropertyAddress address{
    kAudioHardwarePropertyDevices,
    kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain
  };
  UInt32 size = 0;
  OSStatus status = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, nullptr, &size);
  if (status != noErr) {
    throw std::runtime_error("AudioObjectGetPropertyDataSize(devices): OSStatus " + std::to_string(status));
  }
  std::vector<AudioDeviceID> devices(size / sizeof(AudioDeviceID));
  if (!devices.empty()) {
    status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, devices.data());
    if (status != noErr) {
      throw std::runtime_error("AudioObjectGetPropertyData(devices): OSStatus " + std::to_string(status));
    }
  }

  const AudioDeviceID defaultDevice = defaultOutputAudioDevice();
  std::cout << "macOS output audio devices:\n";
  for (AudioDeviceID deviceId : devices) {
    const std::uint32_t channels = audioOutputChannelCount(deviceId);
    if (channels == 0) continue;
    const std::string uid = audioObjectString(deviceId, kAudioDevicePropertyDeviceUID);
    const std::string name = audioObjectString(deviceId, kAudioObjectPropertyName);
    std::cout << "  " << (deviceId == defaultDevice ? "* " : "- ")
              << (name.empty() ? "Unknown" : name)
              << " uid=\"" << uid << "\""
              << " channels=" << channels
              << "\n";
  }
  return 0;
}

int runProbe() {
  @autoreleasepool {
    id<MTLDevice> device = defaultMetalDevice();
    std::cout << "Sanser native mac client probe\n";
    std::cout << "Metal device: " << (device ? nsStringToUtf8([device name]) : "unavailable") << "\n";
    printMetalDevices();
    printCodecSupport("H.264", kCMVideoCodecType_H264);
    printCodecSupport("H.265/HEVC", kCMVideoCodecType_HEVC);
    printCodecSupport("AV1", fourcc('a', 'v', '0', '1'));
  }
  return 0;
}

int clipboardRead() {
  @autoreleasepool {
    NSString* value = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    if (value) std::cout << [value UTF8String] << "\n";
  }
  return 0;
}

int clipboardWrite(const std::string& value) {
  @autoreleasepool {
    NSPasteboard* pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    NSString* text = [NSString stringWithUTF8String:value.c_str()];
    if (![pasteboard setString:text forType:NSPasteboardTypeString]) {
      throw std::runtime_error("Failed to write text to macOS pasteboard.");
    }
  }
  return 0;
}

double secondsSince(std::chrono::steady_clock::time_point start) {
  const auto now = std::chrono::steady_clock::now();
  return std::chrono::duration<double>(now - start).count();
}

std::uint64_t steadyMicros() {
  const auto now = std::chrono::steady_clock::now().time_since_epoch();
  return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(now).count());
}

std::uint64_t unixMicros() {
  const auto now = std::chrono::system_clock::now().time_since_epoch();
  return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(now).count());
}

void writeLe32Raw(std::uint8_t* target, std::uint32_t value) {
  target[0] = static_cast<std::uint8_t>(value & 0xff);
  target[1] = static_cast<std::uint8_t>((value >> 8) & 0xff);
  target[2] = static_cast<std::uint8_t>((value >> 16) & 0xff);
  target[3] = static_cast<std::uint8_t>((value >> 24) & 0xff);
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

std::string hmacSha256Hex(const std::string& key, const std::string& message) {
  unsigned char digest[CC_SHA256_DIGEST_LENGTH]{};
  CCHmac(kCCHmacAlgSHA256,
         key.data(),
         key.size(),
         message.data(),
         message.size(),
         digest);
  return bytesToHex(digest, sizeof(digest));
}

std::string randomHex(std::size_t bytes) {
  std::vector<unsigned char> data(bytes);
  if (!data.empty()) arc4random_buf(data.data(), data.size());
  return bytesToHex(data.data(), data.size());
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
      << ",\"payload\":\"" << jsonEscape(payload.c_str()) << "\""
      << ",\"authMac\":\"" << mac << "\""
      << "}";
  return out.str();
}

static constexpr std::size_t kUdpAuthTagHexSize = 32;

bool verifyUdpDatagramMac(const std::string& token,
                          const char* media,
                          std::span<const std::uint8_t> datagram,
                          std::size_t tagOffset) {
  if (token.empty() || tagOffset + kUdpAuthTagHexSize > datagram.size()) return false;
  const std::string received(reinterpret_cast<const char*>(datagram.data() + tagOffset), kUdpAuthTagHexSize);
  const std::string prefix = std::string("sanser-udp-v1|") + media + "|";
  const std::array<std::uint8_t, kUdpAuthTagHexSize> zeroTag{};
  CCHmacContext context;
  CCHmacInit(&context, kCCHmacAlgSHA256, token.data(), token.size());
  CCHmacUpdate(&context, prefix.data(), prefix.size());
  if (tagOffset > 0) {
    CCHmacUpdate(&context, datagram.data(), tagOffset);
  }
  CCHmacUpdate(&context, zeroTag.data(), zeroTag.size());
  const std::size_t suffixOffset = tagOffset + kUdpAuthTagHexSize;
  if (suffixOffset < datagram.size()) {
    CCHmacUpdate(&context, datagram.data() + suffixOffset, datagram.size() - suffixOffset);
  }
  std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> digest{};
  CCHmacFinal(&context, digest.data());
  const std::string expected = bytesToHex(digest.data(), kUdpAuthTagHexSize / 2);
  return constantTimeEqual(received, expected);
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

struct UdpEndpoint {
  sockaddr_storage address{};
  socklen_t length = 0;
};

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

class NativeInputSender {
#ifdef SANSER_LATENCY_TEST
  friend struct NativeInputPolicyTest;
#endif
public:
  NativeInputSender() : inputSessionId_(randomHex(8)) {
    // Start after all connection/capability/queue members are initialized.
    worker_=std::thread(&NativeInputSender::workerLoop,this);
  }
  void setViewOnly(bool enabled) {
    std::lock_guard<std::mutex> lock(mutex_);
    viewOnly_ = enabled;
    if(enabled)invalidateShortcutsLocked();
    if (enabled) { queue_.clear(); urgentQueue_.clear(); pendingBatches_.clear(); }
  }

  void setUdpTarget(int fd, const UdpEndpoint& endpoint) {
    std::lock_guard<std::mutex> lock(mutex_);
    invalidateShortcutsLocked();hostShortcuts_=false;
    udpFd_ = fd;
    hostEndpoint_ = endpoint;
    isUdp_ = true;
    condition_.notify_all();
  }

  ~NativeInputSender() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stopped_ = true;
      queue_.clear();
      urgentQueue_.clear();
      pendingBatches_.clear();
    }
    condition_.notify_all();
    if (worker_.joinable()) {
      worker_.join();
    }
  }

  void setFd(int fd) {
    std::lock_guard<std::mutex> lock(mutex_);
    fd_ = fd;
    fdGeneration_ += 1;
    invalidateShortcutsLocked();hostShortcuts_=false;
    queue_.clear();
    urgentQueue_.clear();
    pausePendingBatchesLocked("fd-set");
    batchEnabled_ = false;
    controlAuthenticated_ = !authRequired_;
    packetAuthEnabled_ = false;
    packetAuthSequence_ = 0;
    condition_.notify_all();
  }

  void clearFd(int fd) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (fd_ == fd) {
      fd_ = -1;
      fdGeneration_ += 1;
      invalidateShortcutsLocked();hostShortcuts_=false;
      queue_.clear();
      urgentQueue_.clear();
      pausePendingBatchesLocked("fd-clear");
      controlAuthenticated_ = !authRequired_;
      packetAuthEnabled_ = false;
      packetAuthSequence_ = 0;
    }
    condition_.notify_all();
  }

  void setAuthRequired(bool required, const std::string& packetAuthToken = {}) {
    std::lock_guard<std::mutex> lock(mutex_);
    authRequired_ = required;
    invalidateShortcutsLocked();hostShortcuts_=false;
    packetAuthToken_ = packetAuthToken;
    controlAuthenticated_ = !authRequired_;
    packetAuthEnabled_ = false;
    packetAuthSequence_ = 0;
    batchEnabled_ = false;
    queue_.clear();
    urgentQueue_.clear();
    pendingBatches_.clear();
  }

  void setControlAuthenticated(bool authenticated, bool preservePending = true) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (controlAuthenticated_ == authenticated) {
      if (!authenticated && !preservePending) {
        pendingBatches_.clear();
      }
      return;
    }
    controlAuthenticated_ = authenticated;
    invalidateShortcutsLocked();
    if (!controlAuthenticated_) {
      batchEnabled_ = false;
      packetAuthEnabled_ = false;
      queue_.clear();
      urgentQueue_.clear();
      if (preservePending) {
        pausePendingBatchesLocked("auth-blocked");
      } else {
        pendingBatches_.clear();
      }
    }
    std::cout << "SNCONTROL sessionAuth=" << (controlAuthenticated_ ? "authenticated" : "blocked") << "\n";
    condition_.notify_all();
  }

  void setPacketAuthEnabled(bool enabled) {
    std::lock_guard<std::mutex> lock(mutex_);
    const bool next = enabled && !packetAuthToken_.empty();
    if (packetAuthEnabled_ == next) return;
    invalidateShortcutsLocked();
    packetAuthEnabled_ = next;
    packetAuthSequence_ = 0;
    std::cout << "SNCONTROL packetAuth=" << (packetAuthEnabled_ ? "enabled" : "disabled") << "\n";
  }

  void setBatchEnabled(bool enabled) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (authRequired_ && !controlAuthenticated_) enabled = false;
    if (batchEnabled_ == enabled) return;
    invalidateShortcutsLocked();
    batchEnabled_ = enabled;
    std::cout << "SNCONTROL inputBatch=" << (enabled ? "enabled" : "disabled") << "\n";
    condition_.notify_all();
  }

  std::string inputSessionId() const {
    return inputSessionId_;
  }

  void setShortcutCapability(bool enabled) {
    std::lock_guard<std::mutex> lock(mutex_);
    if(hostShortcuts_==enabled)return;
    invalidateShortcutsLocked();hostShortcuts_=enabled;
  }
  std::uint32_t shortcutGeneration() {
    std::lock_guard<std::mutex> lock(mutex_);
    return shortcutReadyLocked() ? shortcutEpoch_:0;
  }
  bool beginShortcuts(std::uint32_t epoch) {
    std::lock_guard<std::mutex> lock(mutex_);
    if(!shortcutReadyLocked() || !epoch || epoch!=shortcutEpoch_)return false;
    // Replace old physical work with a monotonic reliable reset. Once the
    // host sees it, delayed older batches cannot resurrect held input.
    queue_.clear();urgentQueue_.clear();pendingBatches_.clear();
    shortcutMode_=true;
    urgentQueue_.push_back("{\"type\":\"input-reset\",\"reason\":\"shortcut-panel\"}");
    condition_.notify_one();return true;
  }
  void resumePhysicalInput() {
    std::lock_guard<std::mutex> lock(mutex_);
    invalidateShortcutsLocked();shortcutMode_=false;
  }
  void cancelShortcuts() {
    std::lock_guard<std::mutex> lock(mutex_);
    invalidateShortcutsLocked();
  }
  bool sendHostShortcut(std::span<const std::uint16_t> keys,std::uint32_t epoch) {
    const auto id=sanser::legacyHostShortcutId(keys);if(!id)return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if(!shortcutReadyLocked() || !shortcutMode_ || !epoch || epoch!=shortcutEpoch_ ||
       urgentQueue_.size()+pendingBatches_.size()>=maxPendingBatches_)return false;
    urgentQueue_.push_back("{\"type\":\"host-shortcut\",\"action\":\""+std::string(*id)+"\"}");
    condition_.notify_one();return true;
  }

  bool sendJson(const std::string& original) {
    const auto queuedAt = steadyMicros(); // T0 includes waiting for sender mutex.
    std::lock_guard<std::mutex> lock(mutex_);
    if(inputTypeName(original)=="host-shortcut")return false;
    if(shortcutMode_ && (isBatchable(original) || inputTypeName(original)=="gamepad-state") &&
       inputTypeName(original)!="input-reset")return false;
    if (viewOnly_ && !(isControlHello(original) || isControlPing(original) ||
        isStreamStats(original) || isUdpRepairStats(original) || isRenderStats(original) ||
        isKeyframeRequest(original) || isVideoNack(original))) return false;
    std::string json = original;
    if (isUdp_ && !json.empty() && json.front() == '{')
      json.insert(1, "\"clientQueuedMicros\":" + std::to_string(queuedAt) + ",");
    if ((fd_ < 0 && (!isUdp_ || udpFd_ < 0)) || stopped_) return false;
    if (authRequired_ && !controlAuthenticated_ && !isAllowedBeforeAuth(json)) return false;
    if (inputTypeName(json) == "gamepad-state") {
      const auto slot = jsonIntField(json, "index");
      for (auto it = queue_.begin(); it != queue_.end();) {
        if (inputTypeName(*it) == "gamepad-state" && jsonIntField(*it, "index") == slot) it = queue_.erase(it);
        else ++it;
      }
      if (jsonBoolField(json, "connected")) {
        queue_.push_back(json);
        condition_.notify_one();
        return true;
      }
      // Disconnect is reliable; clear the old snapshot before queueing it.
    }
    if (isPriorityInput(json)) {
      const MoveFlushResult flush = flushPointerMovesToUrgentLocked();
      trimUrgentQueueLocked();
      urgentQueue_.push_back(json);
      priorityQueuedEvents_ += 1;
      if (flush.pushed > 0 || flush.compacted > 0 || flush.dropped > 0 ||
          priorityQueuedEvents_ == 1 || priorityQueuedEvents_ % 120 == 0) {
        std::cout << "SNINPUT_PRIORITY type=" << inputTypeName(json)
                  << " queued=" << priorityQueuedEvents_
                  << " dragging=" << boolText(jsonBoolField(json, "dragging"))
                  << " buttons=" << jsonUint64Field(json, "buttons")
                  << " flushedMoves=" << flush.pushed
                  << " compactedMoves=" << flush.compacted
                  << " droppedMoves=" << flush.dropped
                  << " urgentPending=" << urgentQueue_.size()
                  << " normalPending=" << queue_.size()
                  << "\n";
      }
      condition_.notify_one();
      return true;
    }
    const bool isMove = isPointerMove(json);
    if (isMove && applyPointerBackpressureLocked(json, std::chrono::steady_clock::now())) {
      condition_.notify_one();
      return true;
    }
    bool queued = false;
    if (isMove && !queue_.empty() && isPointerMove(queue_.back())) {
      if (mergePointerMove(queue_.back(), json)) {
        relativeCoalescedMoves_ += 1;
        if (relativeCoalescedMoves_ == 1 || relativeCoalescedMoves_ % 240 == 0) {
          std::cout << "SNINPUT_RELATIVE_COALESCE merged=" << relativeCoalescedMoves_
                    << " pending=" << queue_.size()
                    << "\n";
        }
        queued = true;
      } else if (!isRelativePointerMove(json) && !isRelativePointerMove(queue_.back())) {
        queue_.back() = json;
        queued = true;
      }
    }
    if (!queued) {
      while (queue_.size() >= maxQueueSize_) {
        if (!dropOldestPointerMoveLocked()) {
          queue_.pop_front();
        }
      }
      queue_.push_back(json);
    }
    condition_.notify_one();
    return true;
  }

  void observeInputAck(std::uint64_t sequence,
                       std::uint64_t applied,
                       std::uint64_t events,
                       double rttMs,
                       double hostProcessMs,
                       bool duplicate,
                       bool stale,
                       bool sessionMismatch,
                       bool priorityAck) {
    if (sequence == 0) return;
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = pendingBatches_.find(sequence);
    if (it == pendingBatches_.end()) return;
    if(strictShortcut(it->second.json) &&
       (stale || sessionMismatch || applied<it->second.events)) {
      // A rejected Copy must not silently unlock a queued Paste.
      invalidateShortcutsLocked();
      condition_.notify_one();
      return;
    }
    const std::uint32_t attempts = it->second.attempts;
    const std::uint64_t sentSteadyMicros = it->second.sentSteadyMicros;
    const bool priority = it->second.priority || priorityAck;
    if (sentSteadyMicros > 0) {
      const std::uint64_t nowMicros = steadyMicros();
      if (nowMicros >= sentSteadyMicros) {
        rttMs = static_cast<double>(nowMicros - sentSteadyMicros) / 1000.0;
      }
    }
    const std::size_t pendingAfterAck = pendingBatches_.size() - 1;
    pendingBatches_.erase(it);
    const bool latencySpike = rttMs >= 80.0 || hostProcessMs >= 8.0 || pendingAfterAck > maxPendingBatches_ / 2;
    inputAckWindowSamples_ += 1;
    inputAckWindowRttSumMs_ += rttMs;
    inputAckWindowRttMaxMs_ = std::max(inputAckWindowRttMaxMs_, rttMs);
    inputAckWindowHostProcessMaxMs_ = std::max(inputAckWindowHostProcessMaxMs_, hostProcessMs);
    if (priority || attempts > 1 || duplicate || stale || sessionMismatch || sequence == 1 || sequence % 120 == 0 || latencySpike) {
      std::cout << "SNINPUT_ACKED sequence=" << sequence
                << " applied=" << applied
                << " events=" << events
                << " priority=" << boolText(priority)
                << " attempts=" << attempts
                << " pending=" << pendingAfterAck
                << " duplicate=" << boolText(duplicate)
                << " stale=" << boolText(stale)
                << " sessionMismatch=" << boolText(sessionMismatch)
                << " rttMs=" << std::fixed << std::setprecision(1) << rttMs
                << " hostProcessMs=" << hostProcessMs
                << "\n";
    }
    if (inputAckWindowSamples_ >= 60 || latencySpike) {
      const double avgRttMs = inputAckWindowSamples_ > 0
        ? inputAckWindowRttSumMs_ / static_cast<double>(inputAckWindowSamples_)
        : 0.0;
      std::cout << "SNINPUT_LATENCY samples=" << inputAckWindowSamples_
                << " avgRttMs=" << std::fixed << std::setprecision(1) << avgRttMs
                << " maxRttMs=" << inputAckWindowRttMaxMs_
                << " hostProcessMaxMs=" << inputAckWindowHostProcessMaxMs_
                << " pending=" << pendingAfterAck
                << "\n";
      if (inputAckWindowSamples_ >= 60) {
        inputAckWindowSamples_ = 0;
        inputAckWindowRttSumMs_ = 0.0;
        inputAckWindowRttMaxMs_ = 0.0;
        inputAckWindowHostProcessMaxMs_ = 0.0;
      }
    }
    condition_.notify_one();
  }

private:
  static bool strictShortcut(const std::string& json) {
    return json.find("\"type\":\"host-shortcut\"")!=std::string::npos ||
        json.find("\"reason\":\"shortcut-panel\"")!=std::string::npos;
  }
  bool shortcutReadyLocked() const {
    return shortcutEpoch_ && hostShortcuts_ && !gHostCapturePaused.load() && !viewOnly_ && !stopped_ &&
        batchEnabled_ && authRequired_ && controlAuthenticated_ && packetAuthEnabled_ &&
        (fd_>=0 || (isUdp_ && udpFd_>=0));
  }
  void invalidateShortcutsLocked() {
    if(shortcutEpoch_==UINT32_MAX)shortcutEpoch_=0;else if(shortcutEpoch_)++shortcutEpoch_;
    for(auto* queue:{&queue_,&urgentQueue_})
      std::erase_if(*queue,[](const auto& value){return strictShortcut(value);});
    std::erase_if(pendingBatches_,[](const auto& entry){return strictShortcut(entry.second.json);});
  }
  bool shortcutPendingLocked() const {
    return std::any_of(pendingBatches_.begin(),pendingBatches_.end(),[](const auto& entry){return strictShortcut(entry.second.json);});
  }
  struct PendingBatch {
    std::string json;
    std::size_t events = 0;
    std::uint64_t sentSteadyMicros = 0;
    std::uint32_t attempts = 0;
    bool priority = false;
    std::chrono::steady_clock::time_point lastSentAt;
  };

  struct MoveFlushResult {
    std::size_t pushed = 0;
    std::size_t compacted = 0;
    std::size_t dropped = 0;
  };

  static std::string inputTypeName(const std::string& json) {
    const std::string needle = "\"type\"";
    const std::size_t keyOffset = json.find(needle);
    if (keyOffset == std::string::npos) return "unknown";
    const std::size_t colon = json.find(':', keyOffset + needle.size());
    if (colon == std::string::npos) return "unknown";
    std::size_t offset = json.find_first_not_of(" \t\r\n", colon + 1);
    if (offset == std::string::npos || json[offset] != '"') return "unknown";
    ++offset;
    const std::size_t end = json.find('"', offset);
    if (end == std::string::npos || end <= offset) return "unknown";
    return json.substr(offset, end - offset);
  }

  static bool isPointerMove(const std::string& json) {
    return json.find("\"type\":\"pointer-move\"") != std::string::npos;
  }

  static bool jsonBoolField(const std::string& json, const char* key) {
    const std::string needle = std::string("\"") + key + "\"";
    const std::size_t keyOffset = json.find(needle);
    if (keyOffset == std::string::npos) return false;
    const std::size_t colon = json.find(':', keyOffset + needle.size());
    if (colon == std::string::npos) return false;
    std::size_t valueOffset = json.find_first_not_of(" \t\r\n", colon + 1);
    if (valueOffset == std::string::npos) return false;
    return json.compare(valueOffset, 4, "true") == 0;
  }

  static double jsonDoubleField(const std::string& json, const char* key, double fallback = 0.0) {
    const std::string needle = std::string("\"") + key + "\"";
    const std::size_t keyOffset = json.find(needle);
    if (keyOffset == std::string::npos) return fallback;
    const std::size_t colon = json.find(':', keyOffset + needle.size());
    if (colon == std::string::npos) return fallback;
    const char* start = json.c_str() + colon + 1;
    char* end = nullptr;
    const double value = std::strtod(start, &end);
    return end != start && std::isfinite(value) ? value : fallback;
  }

  static std::uint64_t jsonUint64Field(const std::string& json, const char* key, std::uint64_t fallback = 0) {
    const double value = jsonDoubleField(json, key, static_cast<double>(fallback));
    return value > 0.0 ? static_cast<std::uint64_t>(std::llround(value)) : fallback;
  }

  static int jsonIntField(const std::string& json, const char* key, int fallback = 0) {
    const double value = jsonDoubleField(json, key, static_cast<double>(fallback));
    return std::isfinite(value) ? static_cast<int>(std::lround(value)) : fallback;
  }

  static bool isRelativePointerMove(const std::string& json) {
    return isPointerMove(json) && jsonBoolField(json, "relative");
  }

  struct PointerMoveFields {
    double x = 0.0;
    double y = 0.0;
    double dx = 0.0;
    double dy = 0.0;
    int button = 0;
    std::uint64_t buttons = 0;
    std::uint64_t coalesced = 0;
    bool dragging = false;
  };

  static PointerMoveFields pointerMoveFields(const std::string& json) {
    PointerMoveFields fields;
    fields.x = jsonDoubleField(json, "x");
    fields.y = jsonDoubleField(json, "y");
    fields.dx = jsonDoubleField(json, "dx");
    fields.dy = jsonDoubleField(json, "dy");
    fields.button = jsonIntField(json, "button");
    fields.buttons = jsonUint64Field(json, "buttons");
    fields.coalesced = jsonUint64Field(json, "coalesced");
    fields.dragging = jsonBoolField(json, "dragging");
    return fields;
  }

  static std::string relativePointerMoveJson(const PointerMoveFields& fields) {
    std::ostringstream out;
    out << "{\"type\":\"pointer-move\""
        << ",\"x\":" << fields.x
        << ",\"y\":" << fields.y
        << ",\"button\":" << fields.button
        << ",\"buttons\":" << fields.buttons
        << ",\"dx\":" << fields.dx
        << ",\"dy\":" << fields.dy
        << ",\"relative\":true"
        << ",\"dragging\":" << (fields.dragging ? "true" : "false")
        << ",\"coalesced\":" << fields.coalesced
        << "}";
    return out.str();
  }

  static bool mergeRelativePointerMove(std::string& queued, const std::string& incoming) {
    if (!isRelativePointerMove(queued) || !isRelativePointerMove(incoming)) return false;
    PointerMoveFields merged = pointerMoveFields(incoming);
    const PointerMoveFields previous = pointerMoveFields(queued);
    merged.dx += previous.dx;
    merged.dy += previous.dy;
    merged.buttons |= previous.buttons;
    merged.dragging = merged.dragging || previous.dragging;
    merged.coalesced += previous.coalesced + 1;
    queued = relativePointerMoveJson(merged);
    return true;
  }

  static bool mergePointerMove(std::string& queued, const std::string& incoming) {
    if (!isPointerMove(queued) || !isPointerMove(incoming)) return false;
    const bool queuedRelative = isRelativePointerMove(queued);
    const bool incomingRelative = isRelativePointerMove(incoming);
    if (queuedRelative || incomingRelative) {
      return mergeRelativePointerMove(queued, incoming);
    }
    queued = incoming;
    return true;
  }

  static bool isControlPing(const std::string& json) {
    return json.find("\"type\":\"control-ping\"") != std::string::npos;
  }

  static bool isStreamStats(const std::string& json) {
    return json.find("\"type\":\"stream-stats\"") != std::string::npos;
  }

  static bool isUdpRepairStats(const std::string& json) {
    return json.find("\"type\":\"udp-repair-stats\"") != std::string::npos;
  }

  static bool isRenderStats(const std::string& json) {
    return json.find("\"source\":\"render\"") != std::string::npos;
  }

  static bool isKeyframeRequest(const std::string& json) {
    return json.find("\"type\":\"keyframe-request\"") != std::string::npos;
  }

  static bool isVideoNack(const std::string& json) {
    return json.find("\"type\":\"video-nack\"") != std::string::npos;
  }

  static bool isControlHello(const std::string& json) {
    return json.find("\"type\":\"control-hello\"") != std::string::npos;
  }

  static bool isPriorityInput(const std::string& json) {
    if (gLatencyPolicy.ultra && (isVideoNack(json) || isKeyframeRequest(json))) return true;
    if (isPointerMove(json) && jsonBoolField(json, "dragging")) return true;
    const std::string type = inputTypeName(json);
    return type == "pointer-down" ||
           type == "pointer-up" ||
           type == "wheel" ||
           type == "input-reset" ||
           type == "key-down" ||
           type == "key-up" ||
           type == "modifiers" ||
           type == "clipboard" ||
           type == "copy" ||
           type == "cut" ||
           type == "paste" ||
           type == "select-all" ||
           type == "gamepad-state";
  }

  static bool isAllowedBeforeAuth(const std::string& json) {
    return isControlHello(json) || isControlPing(json);
  }

  static bool isBatchable(const std::string& json) {
    return !(inputTypeName(json) == "gamepad-state" && jsonBoolField(json, "connected")) && !isControlPing(json) && !isStreamStats(json) && !isUdpRepairStats(json) && !isRenderStats(json) &&
           !isKeyframeRequest(json) && !isVideoNack(json) && !isControlHello(json);
  }

  void trimUrgentQueueLocked() {
    while (urgentQueue_.size() >= maxUrgentQueueSize_) {
      const auto discard=std::find_if(urgentQueue_.begin(),urgentQueue_.end(),[](const auto& json){return !strictShortcut(json);});
      if(discard==urgentQueue_.end())return; // Strict admission is bounded below this limit.
      urgentQueue_.erase(discard);
      droppedPriorityEvents_ += 1;
      if (droppedPriorityEvents_ == 1 || droppedPriorityEvents_ % 16 == 0) {
        std::cout << "SNINPUT_PRIORITY_DROP dropped=" << droppedPriorityEvents_
                  << " urgentPending=" << urgentQueue_.size()
                  << "\n";
      }
    }
  }

  MoveFlushResult flushPointerMovesToUrgentLocked() {
    MoveFlushResult result;
    std::deque<std::string> compactedMoves;
    for (auto it = queue_.begin(); it != queue_.end();) {
      if (!isPointerMove(*it)) {
        ++it;
        continue;
      }
      if (!compactedMoves.empty() && mergePointerMove(compactedMoves.back(), *it)) {
        result.compacted += 1;
      } else {
        compactedMoves.push_back(std::move(*it));
      }
      it = queue_.erase(it);
    }
    while (compactedMoves.size() > maxPriorityMoveFlush_) {
      compactedMoves.pop_front();
      result.dropped += 1;
    }
    while (!compactedMoves.empty()) {
      trimUrgentQueueLocked();
      urgentQueue_.push_back(std::move(compactedMoves.front()));
      compactedMoves.pop_front();
      result.pushed += 1;
    }
    if (result.compacted > 0 || result.dropped > 0) {
      priorityFlushedMoveCompacted_ += result.compacted;
      priorityFlushedMoveDropped_ += result.dropped;
      std::cout << "SNINPUT_PRIORITY_MOVE_FLUSH pushed=" << result.pushed
                << " compacted=" << result.compacted
                << " dropped=" << result.dropped
                << " totalCompacted=" << priorityFlushedMoveCompacted_
                << " totalDropped=" << priorityFlushedMoveDropped_
                << " urgentPending=" << urgentQueue_.size()
                << " normalPending=" << queue_.size()
                << "\n";
    }
    return result;
  }

  bool inputPressureLocked(std::chrono::steady_clock::time_point now, std::string& reason) const {
    if (urgentQueue_.size() >= backpressureUrgentThreshold_) {
      reason = "urgent-queue";
      return true;
    }
    if (queue_.size() >= backpressureQueueThreshold_) {
      reason = "normal-queue";
      return true;
    }
    if (pendingBatches_.size() >= backpressurePendingThreshold_) {
      reason = "pending-batches";
      return true;
    }
    for (const auto& entry : pendingBatches_) {
      const auto age = now - entry.second.lastSentAt;
      if (entry.second.priority && age >= backpressurePriorityAge_) {
        reason = "priority-stall";
        return true;
      }
      if (age >= backpressurePendingAge_) {
        reason = "pending-age";
        return true;
      }
    }
    return false;
  }

  bool coalescePointerMoveIntoQueueLocked(const std::string& json) {
    for (auto it = queue_.rbegin(); it != queue_.rend(); ++it) {
      if (mergePointerMove(*it, json)) return true;
    }
    return false;
  }

  std::size_t compactPointerMovesLocked(const char* reason) {
    std::deque<std::string> compactedQueue;
    std::string pendingMove;
    std::size_t compactedMoves = 0;

    auto flushPendingMove = [&]() {
      if (!pendingMove.empty()) {
        compactedQueue.push_back(std::move(pendingMove));
        pendingMove.clear();
      }
    };

    for (auto& entry : queue_) {
      if (!isPointerMove(entry)) {
        flushPendingMove();
        compactedQueue.push_back(std::move(entry));
        continue;
      }
      if (pendingMove.empty()) {
        pendingMove = std::move(entry);
      } else if (mergePointerMove(pendingMove, entry)) {
        compactedMoves += 1;
      } else {
        flushPendingMove();
        pendingMove = std::move(entry);
      }
    }
    flushPendingMove();

    if (compactedMoves > 0) {
      queue_ = std::move(compactedQueue);
      backpressureCompactedMoves_ += compactedMoves;
      std::cout << "SNINPUT_BACKPRESSURE action=compact"
                << " reason=" << reason
                << " compacted=" << compactedMoves
                << " totalCompacted=" << backpressureCompactedMoves_
                << " normalPending=" << queue_.size()
                << " urgentPending=" << urgentQueue_.size()
                << " pending=" << pendingBatches_.size()
                << "\n";
    }
    return compactedMoves;
  }

  bool applyPointerBackpressureLocked(const std::string& json, std::chrono::steady_clock::time_point now) {
    std::string reason;
    if (!inputPressureLocked(now, reason)) return false;

    compactPointerMovesLocked(reason.c_str());
    if (coalescePointerMoveIntoQueueLocked(json)) {
      backpressureCoalescedMoves_ += 1;
      if (backpressureCoalescedMoves_ == 1 || backpressureCoalescedMoves_ % 120 == 0) {
        std::cout << "SNINPUT_BACKPRESSURE action=coalesce"
                  << " reason=" << reason
                  << " coalesced=" << backpressureCoalescedMoves_
                  << " normalPending=" << queue_.size()
                  << " urgentPending=" << urgentQueue_.size()
                  << " pending=" << pendingBatches_.size()
                  << "\n";
      }
      return true;
    }

    if (queue_.size() >= maxBackpressureQueueSize_) {
      backpressureDroppedMoves_ += 1;
      if (backpressureDroppedMoves_ == 1 || backpressureDroppedMoves_ % 60 == 0) {
        std::cout << "SNINPUT_BACKPRESSURE action=drop"
                  << " reason=" << reason
                  << " dropped=" << backpressureDroppedMoves_
                  << " normalPending=" << queue_.size()
                  << " urgentPending=" << urgentQueue_.size()
                  << " pending=" << pendingBatches_.size()
                  << "\n";
      }
      return true;
    }
    return false;
  }

  static bool priorityBatchHasAction(const std::vector<std::string>& batch) {
    for (const auto& event : batch) {
      if (!isPointerMove(event)) return true;
    }
    return false;
  }

  static std::size_t priorityBatchPointerMoves(const std::vector<std::string>& batch) {
    return static_cast<std::size_t>(
      std::count_if(batch.begin(), batch.end(), [](const std::string& event) {
        return isPointerMove(event);
      }));
  }

  static bool shouldAppendPriorityBatchEvent(const std::vector<std::string>& batch,
                                             const std::string& next) {
    if (batch.empty()) return true;
    if (priorityBatchHasAction(batch)) return false;
    if (isPointerMove(next)) {
      return priorityBatchPointerMoves(batch) < maxPriorityPointerPrefix_;
    }
    return true;
  }

  bool dropOldestPointerMoveLocked() {
    for (auto it = queue_.begin(); it != queue_.end(); ++it) {
      if (isPointerMove(*it)) {
        queue_.erase(it);
        droppedPointerMoves_ += 1;
        if (droppedPointerMoves_ == 1 || droppedPointerMoves_ % 120 == 0) {
          std::cout << "SNINPUT_QUEUE droppedPointerMoves=" << droppedPointerMoves_
                    << " pending=" << queue_.size()
                    << "\n";
        }
        return true;
      }
    }
    return false;
  }

  void workerLoop() {
    while (true) {
      std::string json;
      std::uint64_t batchSequence = 0;
      std::uint64_t batchSentSteadyMicros = 0;
      std::size_t batchEvents = 0;
      std::uint32_t retryAttempt = 0;
      bool priorityBatch = false;
      bool retry = false;
      std::uint64_t generation = 0;
      std::uint32_t shortcutEpoch=0;
      int sendFd = -1;
      bool isUdp = false;
      int udpFd = -1;
      UdpEndpoint hostEndpoint{};
      {
        std::unique_lock<std::mutex> lock(mutex_);
        condition_.wait_for(lock, std::chrono::milliseconds(isUdp_ ? 2 : 20), [&] {
          const auto now = std::chrono::steady_clock::now();
          return stopped_ || ((fd_ >= 0 || (isUdp_ && udpFd_ >= 0)) && (!urgentQueue_.empty() || !queue_.empty() || hasRetryWorkLocked(now)));
        });
        if (stopped_) return;
        isUdp = isUdp_ && udpFd_ >= 0;
        if (isUdp) {
          udpFd = udpFd_;
          hostEndpoint = hostEndpoint_;
        } else {
          if (fd_ < 0) continue;
        }
        const auto wakeNow = std::chrono::steady_clock::now();
        observePendingHealthLocked(wakeNow);
        if (urgentQueue_.empty() && queue_.empty() && !hasRetryWorkLocked(wakeNow)) continue;
        generation = fdGeneration_;
        if (!isUdp) {
          sendFd = dup(fd_);
          if (sendFd < 0) {
            fd_ = -1;
            fdGeneration_ += 1;
            invalidateShortcutsLocked();hostShortcuts_=false;
            queue_.clear();
            urgentQueue_.clear();
            pausePendingBatchesLocked("dup-failed");
            std::cerr << "SNINPUT async dup failed; waiting for reconnect.\n";
            continue;
          }
        }

        const auto now = std::chrono::steady_clock::now();
        auto takeBatchFromQueue = [&](std::deque<std::string>& sourceQueue) {
          std::vector<std::string> batch;
          const bool batchEnabled = batchEnabled_;
          const std::size_t maxEvents = priorityBatch ? maxPriorityBatchEvents_ : (gLatencyPolicy.ultra ? 4 : maxBatchEvents_);
          batch.push_back(std::move(sourceQueue.front()));
          sourceQueue.pop_front();
          if (batchEnabled && isBatchable(batch.front())) {
            while (batch.size() < maxEvents && !sourceQueue.empty() && isBatchable(sourceQueue.front())) {
              if (priorityBatch && !shouldAppendPriorityBatchEvent(batch, sourceQueue.front())) {
                break;
              }
              batch.push_back(std::move(sourceQueue.front()));
              sourceQueue.pop_front();
            }
          }
          const bool shouldBatch = batchEnabled &&
            isBatchable(batch.front()) &&
            (batch.size() > 1 || !isPointerMove(batch.front()));
          if (shouldBatch) {
            batchEvents = batch.size();
            json = makeInputBatch(batch, batchSequence, batchSentSteadyMicros, priorityBatch);
            trackPendingBatchLocked(batchSequence, json, batchEvents, batchSentSteadyMicros, priorityBatch, now);
          } else {
            json = std::move(batch.front());
          }
        };

        const bool shortcutBlocked=!urgentQueue_.empty() && strictShortcut(urgentQueue_.front()) && shortcutPendingLocked();
        if (!urgentQueue_.empty() && !shortcutBlocked) {
          priorityBatch = true;
          takeBatchFromQueue(urgentQueue_);
        } else if (prepareRetryLocked(now, json, batchSequence, batchEvents, retryAttempt, priorityBatch)) {
          retry = true;
        } else if (!queue_.empty()) {
          takeBatchFromQueue(queue_);
        } else {
          if(sendFd>=0)close(sendFd);
          if(shortcutBlocked)condition_.wait_for(lock,std::chrono::milliseconds(2));
          continue;
        }
        if(strictShortcut(json))shortcutEpoch=shortcutEpoch_;
      }

      if (retry) {
        std::cout << "SNINPUT_RETRY_TX sequence=" << batchSequence
                  << " attempt=" << retryAttempt
                  << " events=" << batchEvents
                  << " priority=" << boolText(priorityBatch)
                  << "\n";
      }

      // Ping every second; sample input at most four times/sec. Every retry gets
      // a NEW probe, so late ACKs cannot be paired with a newer send attempt.
      static thread_local std::uint64_t lastInputProbe = 0;
      std::uint64_t timingProbe = 0;
      const auto probeNow = steadyMicros();
      const auto kind = inputTypeName(json);
      const bool inputProbe = kind == "input-batch" && probeNow - lastInputProbe >= 250000;
      if (isUdp && (kind == "control-ping" || inputProbe)) {
        auto queued = jsonUint64Field(json, "clientQueuedMicros");
        if (!queued) queued = probeNow;
        timingProbe = gControlTiming.prepare(queued, inputProbe);
        json.insert(1, "\"timingProbe\":" + std::to_string(timingProbe) + ",");
        if (inputProbe) lastInputProbe = probeNow;
      }
      std::string outbound = json;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        if(shortcutEpoch && (shortcutEpoch!=shortcutEpoch_ || !shortcutMode_ || !shortcutReadyLocked())) {
          if(batchSequence)pendingBatches_.erase(batchSequence);
          if(sendFd>=0)close(sendFd);
          continue;
        }
        if (packetAuthEnabled_) {
          outbound = makeSecureControlEnvelope(packetAuthToken_, "c2h", ++packetAuthSequence_, json);
        }
      }
      bool sent = false;
      if (isUdp) {
        std::vector<std::uint8_t> payload;
        payload.push_back(0x02); // Control Byte
        payload.insert(payload.end(), outbound.begin(), outbound.end());
        if (timingProbe) gControlTiming.sending(timingProbe, [] { return steadyMicros(); }); // T1
        const int s = sendto(udpFd,
                             reinterpret_cast<const char*>(payload.data()),
                             payload.size(),
                             0,
                             reinterpret_cast<const sockaddr*>(&hostEndpoint.address),
                             hostEndpoint.length);
        sent = (s == static_cast<int>(payload.size()));
      } else {
        sent = sendJsonToFd(sendFd, outbound);
        close(sendFd);
      }
      if (!sent) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (generation == fdGeneration_) {
          if (!isUdp) {
            fd_ = -1;
            fdGeneration_ += 1;
            invalidateShortcutsLocked();hostShortcuts_=false;
            queue_.clear();
            urgentQueue_.clear();
            pausePendingBatchesLocked("send-failed");
          }
        }
        std::cerr << "SNINPUT async send failed; waiting for reconnect.\n";
      }
    }
  }

  bool canRetryPendingLocked() const {
    return batchEnabled_ && (!authRequired_ || controlAuthenticated_);
  }

  bool hasRetryWorkLocked(std::chrono::steady_clock::time_point now) const {
    if (!canRetryPendingLocked()) return false;
    for (const auto& entry : pendingBatches_) {
      if (now - entry.second.lastSentAt >= retryDelay(entry.second.attempts)) return true;
    }
    return false;
  }

  void observePendingHealthLocked(std::chrono::steady_clock::time_point now) {
    if (pendingBatches_.empty() && urgentQueue_.empty() && queue_.empty()) return;

    std::size_t priorityPending = 0;
    std::size_t retryReady = 0;
    double oldestMs = 0.0;
    double priorityOldestMs = 0.0;
    std::uint64_t oldestPrioritySequence = 0;
    std::uint32_t oldestPriorityAttempts = 0;
    std::size_t oldestPriorityEvents = 0;
    for (const auto& entry : pendingBatches_) {
      const double ageMs = std::chrono::duration<double, std::milli>(now - entry.second.lastSentAt).count();
      oldestMs = std::max(oldestMs, ageMs);
      if (ageMs >= static_cast<double>(retryDelay(entry.second.attempts).count())) {
        retryReady += 1;
      }
      if (entry.second.priority) {
        priorityPending += 1;
        if (ageMs > priorityOldestMs) {
          priorityOldestMs = ageMs;
          oldestPrioritySequence = entry.first;
          oldestPriorityAttempts = entry.second.attempts;
          oldestPriorityEvents = entry.second.events;
        }
      }
    }

    const bool priorityStalled = priorityOldestMs >= 250.0;
    const bool pressure = priorityStalled ||
      priorityPending >= backpressurePriorityPendingThreshold_ ||
      urgentQueue_.size() >= backpressureUrgentThreshold_ ||
      queue_.size() >= backpressureQueueThreshold_ ||
      pendingBatches_.size() >= backpressurePendingThreshold_;
    if (pressure) {
      compactPointerMovesLocked(priorityStalled ? "priority-stall" : "pressure");
    }
    if (priorityStalled &&
        now - lastPriorityStallLogAt_ >= std::chrono::milliseconds(250)) {
      lastPriorityStallLogAt_ = now;
      std::cout << "SNINPUT_PRIORITY_STALL sequence=" << oldestPrioritySequence
                << " ageMs=" << std::fixed << std::setprecision(1) << priorityOldestMs
                << " attempts=" << oldestPriorityAttempts
                << " events=" << oldestPriorityEvents
                << " pending=" << pendingBatches_.size()
                << "\n";
    }

    if (now - lastInputHealthLogAt_ >= std::chrono::seconds(1) || priorityStalled) {
      lastInputHealthLogAt_ = now;
      std::cout << "SNINPUT_HEALTH pending=" << pendingBatches_.size()
                << " priorityPending=" << priorityPending
                << " urgentPending=" << urgentQueue_.size()
                << " normalPending=" << queue_.size()
                << " retryReady=" << retryReady
                << " oldestMs=" << std::fixed << std::setprecision(1) << oldestMs
                << " priorityOldestMs=" << priorityOldestMs
                << "\n";
    }
  }

  bool prepareRetryLocked(std::chrono::steady_clock::time_point now,
                          std::string& json,
                          std::uint64_t& sequence,
                          std::size_t& events,
                          std::uint32_t& attempt,
                          bool& priority) {
    if (!canRetryPendingLocked()) return false;
    for (auto it = pendingBatches_.begin(); it != pendingBatches_.end();) {
      if (now - it->second.lastSentAt < retryDelay(it->second.attempts)) {
        ++it;
        continue;
      }
      if (it->second.attempts >= maxBatchRetryAttempts_) {
        if(strictShortcut(it->second.json)) {
          // Delivery became uncertain. Cancel the dependent named actions on
          // TCP as well as UDP; never advance them after an unconfirmed reset.
          invalidateShortcutsLocked();
          urgentQueue_.clear();queue_.clear();
          urgentQueue_.push_front("{\"type\":\"input-reset\",\"reason\":\"retry-deadline\"}");
          condition_.notify_one();
          return false;
        }
        if (isUdp_) {
          // A key-up that missed every ACK must not leave a held key behind.
          // The reset is itself acknowledged/retried; never send it only once.
          urgentQueue_.clear(); queue_.clear(); pendingBatches_.clear();
          urgentQueue_.push_front("{\"type\":\"input-reset\",\"reason\":\"retry-deadline\"}");
          condition_.notify_one();
          std::cerr << "SNINPUT_RESET reason=reliable-input-deadline\n";
          return false;
        }
        std::cout << "SNINPUT_RETRY_DROP sequence=" << it->first
                  << " attempts=" << it->second.attempts
                  << " events=" << it->second.events
                  << " pending=" << (pendingBatches_.size() - 1)
                  << "\n";
        it = pendingBatches_.erase(it);
        continue;
      }
      sequence = it->first;
      json = it->second.json;
      events = it->second.events;
      priority = it->second.priority;
      it->second.attempts += 1;
      attempt = it->second.attempts;
      it->second.lastSentAt = now;
      return true;
    }
    return false;
  }

  void trackPendingBatchLocked(std::uint64_t sequence,
                               const std::string& json,
                               std::size_t events,
                               std::uint64_t sentSteadyMicros,
                               bool priority,
                               std::chrono::steady_clock::time_point now) {
    while (pendingBatches_.size() >= maxPendingBatches_) {
      const auto dropped = pendingBatches_.begin();
      std::cout << "SNINPUT_RETRY_DROP sequence=" << dropped->first
                << " attempts=" << dropped->second.attempts
                << " events=" << dropped->second.events
                << " reason=pending-limit"
                << "\n";
      pendingBatches_.erase(dropped);
    }
    pendingBatches_[sequence] = PendingBatch{json, events, sentSteadyMicros, 1, priority, now};
  }

  void pausePendingBatchesLocked(const char* reason) {
    if (pendingBatches_.empty()) return;
    const auto now = std::chrono::steady_clock::now();
    for (auto& entry : pendingBatches_) {
      entry.second.lastSentAt = now;
    }
    std::cout << "SNINPUT_PENDING preserved=" << pendingBatches_.size()
              << " reason=" << reason
              << "\n";
  }

  std::string makeInputBatch(const std::vector<std::string>& events,
                             std::uint64_t& sequence,
                             std::uint64_t& sentSteadyMicros,
                             bool priority) {
    std::ostringstream out;
    sequence = ++batchSequence_;
    sentSteadyMicros = steadyMicros();
    auto queuedAt = sentSteadyMicros;
    for (const auto& event : events) {
      const auto at = jsonUint64Field(event, "clientQueuedMicros");
      if (at) queuedAt = std::min(queuedAt, at);
    }
    out << "{\"type\":\"input-batch\""
        << ",\"clientQueuedMicros\":" << queuedAt
        << ",\"inputSessionId\":\"" << inputSessionId_ << "\""
        << ",\"sequence\":" << sequence
        << ",\"sentSteadyMicros\":" << sentSteadyMicros
        << ",\"priority\":" << (priority ? "true" : "false")
        << ",\"events\":[";
    for (std::size_t i = 0; i < events.size(); ++i) {
      if (i > 0) out << ",";
      out << events[i];
    }
    out << "]}";
    if (priority || (events.size() > 1 && (sequence == 1 || sequence % 120 == 0))) {
      std::cout << "SNINPUT_BATCH_TX sequence=" << sequence
                << " events=" << events.size()
                << " priority=" << boolText(priority)
                << " firstType=" << (events.empty() ? "none" : inputTypeName(events.front()))
                << " lastType=" << (events.empty() ? "none" : inputTypeName(events.back()))
                << " pointerMoves=" << priorityBatchPointerMoves(events)
                << "\n";
    }
    return out.str();
  }

  bool sendJsonToFd(int fd, const std::string& json) {
    std::array<std::uint8_t, 12> header{};
    std::memcpy(header.data(), "SNI1", 4);
    writeLe32Raw(header.data() + 4, static_cast<std::uint32_t>(header.size()));
    writeLe32Raw(header.data() + 8, static_cast<std::uint32_t>(json.size()));

    if (!sendAllToFd(fd, header.data(), header.size())) return false;
    if (!json.empty() && !sendAllToFd(fd, json.data(), json.size())) return false;
    return true;
  }

  bool sendAllToFd(int fd, const void* data, std::size_t size) {
    const auto* cursor = static_cast<const std::uint8_t*>(data);
    std::size_t remaining = size;
    while (remaining > 0) {
      const ssize_t sent = send(fd, cursor, remaining, 0);
      if (sent < 0) {
        if (errno == EINTR) continue;
        return false;
      }
      if (sent == 0) return false;
      cursor += sent;
      remaining -= static_cast<std::size_t>(sent);
    }
    return true;
  }

  std::mutex mutex_;
  std::condition_variable condition_;
  std::deque<std::string> queue_;
  std::deque<std::string> urgentQueue_;
  std::map<std::uint64_t, PendingBatch> pendingBatches_;
  const std::string inputSessionId_;
  std::thread worker_;
  std::uint64_t droppedPointerMoves_ = 0;
  std::uint64_t relativeCoalescedMoves_ = 0;
  std::uint64_t priorityQueuedEvents_ = 0;
  std::uint64_t droppedPriorityEvents_ = 0;
  std::uint64_t priorityFlushedMoveCompacted_ = 0;
  std::uint64_t priorityFlushedMoveDropped_ = 0;
  std::uint64_t backpressureCoalescedMoves_ = 0;
  std::uint64_t backpressureDroppedMoves_ = 0;
  std::uint64_t backpressureCompactedMoves_ = 0;
  std::uint64_t batchSequence_ = 0;
  std::uint64_t inputAckWindowSamples_ = 0;
  double inputAckWindowRttSumMs_ = 0.0;
  double inputAckWindowRttMaxMs_ = 0.0;
  double inputAckWindowHostProcessMaxMs_ = 0.0;
  std::chrono::steady_clock::time_point lastInputHealthLogAt_{};
  std::chrono::steady_clock::time_point lastPriorityStallLogAt_{};
  std::uint64_t fdGeneration_ = 0;
  int fd_ = -1;
  int udpFd_ = -1;
  UdpEndpoint hostEndpoint_{};
  bool isUdp_ = false;
  bool batchEnabled_ = false;
  bool hostShortcuts_=false,shortcutMode_=false;
  std::uint32_t shortcutEpoch_=1;
  bool authRequired_ = false;
  bool controlAuthenticated_ = true;
  bool packetAuthEnabled_ = false;
  bool stopped_ = false;
  std::string packetAuthToken_;
  std::uint64_t packetAuthSequence_ = 0;
  static constexpr std::size_t maxQueueSize_ = 512;
  static constexpr std::size_t maxUrgentQueueSize_ = 256;
  static constexpr std::size_t maxPriorityMoveFlush_ = 2;
  bool viewOnly_ = false;
  static constexpr std::size_t maxPriorityPointerPrefix_ = 2;
  static constexpr std::size_t maxPriorityBatchEvents_ = 4;
  static constexpr std::size_t maxBackpressureQueueSize_ = 96;
  static constexpr std::size_t backpressureQueueThreshold_ = 160;
  static constexpr std::size_t backpressurePendingThreshold_ = 48;
  static constexpr std::size_t backpressureUrgentThreshold_ = 16;
  static constexpr std::size_t backpressurePriorityPendingThreshold_ = 4;
  static constexpr std::size_t maxBatchEvents_ = 24;
  static constexpr std::size_t maxPendingBatches_ = 128;
  static constexpr std::uint32_t maxBatchRetryAttempts_ = 4;
  static constexpr auto backpressurePriorityAge_ = std::chrono::milliseconds(160);
  static constexpr auto backpressurePendingAge_ = std::chrono::milliseconds(450);
  static std::chrono::milliseconds retryDelay(unsigned attempts=1) {
    // ACK delay follows the path RTT, not the selected video profile. A fixed
    // 12 ms timer retransmits prematurely on WAN; 85 ms wastes a LAN round trip.
    const double rtt = gLiveLatency.rtt.load();
    const auto updated = gLiveLatency.hostUpdated.load();
    const auto now = steadyMicros();
    if (!std::isfinite(rtt) || rtt < 0 || updated == 0 || now < updated || now - updated > 5000000)
      return sanser::inputRetryDelay(-1,0,attempts);
    return sanser::inputRetryDelay(rtt,0,attempts);
  }
};

class MediaReplayWindow {
public:
  bool accept(std::uint64_t epoch, std::uint64_t sequence) {
    if (sequence == 0) return false;

    std::lock_guard<std::mutex> lock(mutex_);
    if (!hasEpoch_ || epoch != epoch_) {
      resetLocked(epoch);
    }

    if (hasHighest_ && highest_ >= windowSize_ && sequence <= highest_ - windowSize_) {
      return false;
    }

    const std::size_t slot = static_cast<std::size_t>(sequence % windowSize_);
    if (seenSequences_[slot] == sequence) {
      return false;
    }

    seenSequences_[slot] = sequence;
    if (!hasHighest_ || sequence > highest_) {
      highest_ = sequence;
      hasHighest_ = true;
    }
    return true;
  }

  void reset(std::uint64_t epoch) {
    std::lock_guard<std::mutex> lock(mutex_);
    resetLocked(epoch);
  }

private:
  void resetLocked(std::uint64_t epoch) {
    epoch_ = epoch;
    highest_ = 0;
    hasEpoch_ = true;
    hasHighest_ = false;
    seenSequences_.fill(0);
  }

  std::mutex mutex_;
  static constexpr std::size_t windowSize_ = 4096;
  std::array<std::uint64_t, windowSize_> seenSequences_{};
  std::uint64_t epoch_ = 0;
  std::uint64_t highest_ = 0;
  bool hasEpoch_ = false;
  bool hasHighest_ = false;
};

std::string udpPeerString(const UdpEndpoint& peer) {
  char ip[INET6_ADDRSTRLEN]{};
  std::uint16_t port = 0;
  if (peer.address.ss_family == AF_INET) {
    const auto* address = reinterpret_cast<const sockaddr_in*>(&peer.address);
    inet_ntop(AF_INET, &address->sin_addr, ip, sizeof(ip));
    port = ntohs(address->sin_port);
  } else if (peer.address.ss_family == AF_INET6) {
    const auto* address = reinterpret_cast<const sockaddr_in6*>(&peer.address);
    inet_ntop(AF_INET6, &address->sin6_addr, ip, sizeof(ip));
    port = ntohs(address->sin6_port);
  }
  std::ostringstream out;
  if (peer.address.ss_family == AF_INET6) out << "[";
  out << (ip[0] ? ip : "unknown");
  if (peer.address.ss_family == AF_INET6) out << "]";
  out << ":" << port;
  return out.str();
}

bool sameUdpPeer(const UdpEndpoint& left, const UdpEndpoint& right) {
  if (left.address.ss_family != right.address.ss_family) return false;
  if (left.address.ss_family == AF_INET) {
    const auto* a = reinterpret_cast<const sockaddr_in*>(&left.address);
    const auto* b = reinterpret_cast<const sockaddr_in*>(&right.address);
    return a->sin_addr.s_addr == b->sin_addr.s_addr && a->sin_port == b->sin_port;
  }
  if (left.address.ss_family == AF_INET6) {
    const auto* a = reinterpret_cast<const sockaddr_in6*>(&left.address);
    const auto* b = reinterpret_cast<const sockaddr_in6*>(&right.address);
    return std::memcmp(&a->sin6_addr, &b->sin6_addr, sizeof(in6_addr)) == 0 &&
           a->sin6_port == b->sin6_port && a->sin6_scope_id == b->sin6_scope_id;
  }
  return false;
}

class UdpPeerLock {
public:
  explicit UdpPeerLock(const char* label) : label_(label) {}

  bool isLocked() const {
    return locked_;
  }

  void observeGeneration(std::uint64_t generation) {
    if (generation == generation_) return;
    if (locked_) {
      std::cout << label_ << "_PEER_REBIND old=" << udpPeerString(peer_)
                << " generation=" << generation_
                << " nextGeneration=" << generation
                << "\n";
    }
    generation_ = generation;
    locked_ = false;
    peer_ = {};
  }

  bool acceptKnownPeer(const UdpEndpoint& peer) {
    if (!locked_ || sameUdpPeer(peer_, peer)) return true;
    logReject(peer);
    return false;
  }

  bool lockOrAccept(const UdpEndpoint& peer) {
    if (locked_) return acceptKnownPeer(peer);
    peer_ = peer;
    locked_ = true;
    std::cout << label_ << "_PEER_LOCK peer=" << udpPeerString(peer_) << "\n";
    return true;
  }

private:
  void logReject(const UdpEndpoint& peer) {
    const auto now = std::chrono::steady_clock::now();
    if (now - lastRejectLogAt_ < std::chrono::seconds(1)) return;
    lastRejectLogAt_ = now;
    std::cout << label_ << "_PEER_REJECT peer=" << udpPeerString(peer)
              << " locked=" << udpPeerString(peer_)
              << "\n";
  }

  const char* label_ = "SNU1";
  UdpEndpoint peer_{};
  std::uint64_t generation_ = 0;
  bool locked_ = false;
  std::chrono::steady_clock::time_point lastRejectLogAt_{};
};

// Multiplexed packets have already passed the main socket's peer filter.
// The demux queue contains bytes only, not a second recvfrom address.
bool acceptAudioPeer(UdpPeerLock& lock,bool multiplexed,const UdpEndpoint& peer) {
  return multiplexed || lock.lockOrAccept(peer);
}

std::shared_ptr<NativeInputSender> gNativeInputSender;

struct ControlRttWindow {
  std::uint64_t samples = 0;
  double avgMs = -1.0;
  double maxMs = -1.0;
  double smoothedMs = -1.0;
};

std::mutex gControlRttMutex;
std::uint64_t gControlRttSamples = 0;
double gControlRttSumMs = 0.0;
double gControlRttMaxMs = 0.0;
double gControlRttSmoothedMs = -1.0;
bool gLogInputEvents = false;
bool gRelativeMouse = false;
bool gMouseGrabbed = false;
std::uint32_t gMacModifierKeyMask = 0;
std::string gExpectedSessionToken;
std::string gControlSessionNonce;
bool gHostPacketAuthVerified = false;
std::uint64_t gLastHostSecureSequence = 0;
bool gMediaCryptoEnabled = false;
std::uint64_t gMediaCryptoEpoch = 0;
std::atomic<std::uint64_t> gMediaPeerGeneration{0};
std::array<std::uint8_t, 32> gVideoMediaCryptoKey{};
std::array<std::uint8_t, 32> gAudioMediaCryptoKey{};
std::string gVideoMediaAuthKey;
std::string gAudioMediaAuthKey;
MediaReplayWindow gVideoMediaReplay;
MediaReplayWindow gAudioMediaReplay;
MediaReplayWindow gPreviousVideoMediaReplay;
MediaReplayWindow gPreviousAudioMediaReplay;

struct MediaCryptoKeySlot {
  bool enabled = false;
  std::uint64_t epoch = 0;
  std::array<std::uint8_t, 32> videoCryptoKey{};
  std::array<std::uint8_t, 32> audioCryptoKey{};
  std::string videoAuthKey;
  std::string audioAuthKey;
  std::chrono::steady_clock::time_point activatedAt{};
};

struct ResolvedMediaCrypto {
  bool enabled = false;
  bool rekeyGrace = false;
  std::uint64_t epoch = 0;
  std::array<std::uint8_t, 32> cryptoKey{};
  std::string authKey;
};

std::mutex gMediaCryptoMutex;
MediaCryptoKeySlot gCurrentMediaKeys;
MediaCryptoKeySlot gPreviousMediaKeys;
std::chrono::steady_clock::time_point gPreviousMediaKeysExpireAt{};
static constexpr auto kMediaRekeyGraceDuration = std::chrono::seconds(3);

MediaCryptoKeySlot makeMediaCryptoKeySlot(std::uint64_t epoch, const std::string& nonce) {
  MediaCryptoKeySlot slot;
  slot.enabled = true;
  slot.epoch = epoch;
  slot.videoCryptoKey = deriveMediaCryptoKey(gExpectedSessionToken, "video", epoch, nonce);
  slot.audioCryptoKey = deriveMediaCryptoKey(gExpectedSessionToken, "audio", epoch, nonce);
  slot.videoAuthKey = deriveMediaAuthKey(gExpectedSessionToken, "video", epoch, nonce);
  slot.audioAuthKey = deriveMediaAuthKey(gExpectedSessionToken, "audio", epoch, nonce);
  slot.activatedAt = std::chrono::steady_clock::now();
  return slot;
}

ResolvedMediaCrypto resolveMediaCryptoForEpoch(std::uint64_t epoch, bool video) {
  std::lock_guard<std::mutex> lock(gMediaCryptoMutex);
  const auto now = std::chrono::steady_clock::now();
  if (gPreviousMediaKeys.enabled && now > gPreviousMediaKeysExpireAt) {
    gPreviousMediaKeys = {};
    gPreviousMediaKeysExpireAt = {};
  }

  const MediaCryptoKeySlot* slot = nullptr;
  bool rekeyGrace = false;
  if (gCurrentMediaKeys.enabled && gCurrentMediaKeys.epoch == epoch) {
    slot = &gCurrentMediaKeys;
  } else if (gPreviousMediaKeys.enabled && gPreviousMediaKeys.epoch == epoch) {
    slot = &gPreviousMediaKeys;
    rekeyGrace = true;
  }
  if (!slot) return {};

  ResolvedMediaCrypto resolved;
  resolved.enabled = true;
  resolved.rekeyGrace = rekeyGrace;
  resolved.epoch = slot->epoch;
  resolved.cryptoKey = video ? slot->videoCryptoKey : slot->audioCryptoKey;
  resolved.authKey = video ? slot->videoAuthKey : slot->audioAuthKey;
  return resolved;
}

void activateMediaCryptoKeys(std::uint64_t epoch, const std::string& nonce) {
  if (gExpectedSessionToken.empty() || nonce.empty()) {
    std::lock_guard<std::mutex> lock(gMediaCryptoMutex);
    gMediaCryptoEnabled = false;
    gMediaCryptoEpoch = 0;
    gVideoMediaAuthKey.clear();
    gAudioMediaAuthKey.clear();
    gCurrentMediaKeys = {};
    gPreviousMediaKeys = {};
    gPreviousMediaKeysExpireAt = {};
    return;
  }
  const MediaCryptoKeySlot nextKeys = makeMediaCryptoKeySlot(epoch, nonce);
  {
    std::lock_guard<std::mutex> lock(gMediaCryptoMutex);
    if (gCurrentMediaKeys.enabled && gCurrentMediaKeys.epoch != epoch) {
      gPreviousMediaKeys = gCurrentMediaKeys;
      gPreviousMediaKeysExpireAt = nextKeys.activatedAt + kMediaRekeyGraceDuration;
      gPreviousVideoMediaReplay.reset(gPreviousMediaKeys.epoch);
      gPreviousAudioMediaReplay.reset(gPreviousMediaKeys.epoch);
    } else if (!gCurrentMediaKeys.enabled) {
      gPreviousMediaKeys = {};
      gPreviousMediaKeysExpireAt = {};
    }
    gCurrentMediaKeys = nextKeys;
  }
  gMediaCryptoEnabled = true;
  gMediaCryptoEpoch = epoch;
  gVideoMediaCryptoKey = nextKeys.videoCryptoKey;
  gAudioMediaCryptoKey = nextKeys.audioCryptoKey;
  gVideoMediaAuthKey = nextKeys.videoAuthKey;
  gAudioMediaAuthKey = nextKeys.audioAuthKey;
  gVideoMediaReplay.reset(epoch);
  gAudioMediaReplay.reset(epoch);
  const std::uint64_t peerGeneration = gMediaPeerGeneration.fetch_add(1, std::memory_order_relaxed) + 1;
  std::cout << "SNMEDIA_KEY_ROTATE epoch=" << gMediaCryptoEpoch
            << " nonce=" << (nonce == "bootstrap" ? "bootstrap" : "control")
            << " peerGeneration=" << peerGeneration
            << " rekeyGraceMs=" << std::chrono::duration_cast<std::chrono::milliseconds>(kMediaRekeyGraceDuration).count()
            << "\n";
}

const char* jsonBool(bool value) {
  return value ? "true" : "false";
}

std::size_t skipJsonWhitespace(const std::string& json, std::size_t offset) {
  while (offset < json.size()) {
    const char ch = json[offset];
    if (ch != ' ' && ch != '\n' && ch != '\r' && ch != '\t') break;
    ++offset;
  }
  return offset;
}

std::uint64_t jsonUint64Value(const std::string& json, const char* key, std::uint64_t fallback = 0) {
  const std::string needle = std::string("\"") + key + "\"";
  const std::size_t keyOffset = json.find(needle);
  if (keyOffset == std::string::npos) return fallback;
  const std::size_t colon = json.find(':', keyOffset + needle.size());
  if (colon == std::string::npos) return fallback;
  const std::size_t valueOffset = skipJsonWhitespace(json, colon + 1);
  try {
    return static_cast<std::uint64_t>(std::stoull(json.substr(valueOffset)));
  } catch (...) {
    return fallback;
  }
}

double jsonDoubleValue(const std::string& json, const char* key, double fallback = 0.0) {
  const std::string needle = std::string("\"") + key + "\"";
  const std::size_t keyOffset = json.find(needle);
  if (keyOffset == std::string::npos) return fallback;
  const std::size_t colon = json.find(':', keyOffset + needle.size());
  if (colon == std::string::npos) return fallback;
  const std::size_t valueOffset = skipJsonWhitespace(json, colon + 1);
  try {
    return std::stod(json.substr(valueOffset));
  } catch (...) {
    return fallback;
  }
}

int jsonIntValue(const std::string& json, const char* key, int fallback = 0) {
  return static_cast<int>(std::lround(jsonDoubleValue(json, key, static_cast<double>(fallback))));
}

bool jsonBoolValue(const std::string& json, const char* key, bool fallback = false) {
  const std::string needle = std::string("\"") + key + "\"";
  const std::size_t keyOffset = json.find(needle);
  if (keyOffset == std::string::npos) return fallback;
  const std::size_t colon = json.find(':', keyOffset + needle.size());
  if (colon == std::string::npos) return fallback;
  const std::size_t valueOffset = skipJsonWhitespace(json, colon + 1);
  if (json.compare(valueOffset, 4, "true") == 0) return true;
  if (json.compare(valueOffset, 5, "false") == 0) return false;
  return fallback;
}

std::string jsonStringValue(const std::string& json, const char* key, const std::string& fallback = {}) {
  const std::string needle = std::string("\"") + key + "\"";
  const std::size_t keyOffset = json.find(needle);
  if (keyOffset == std::string::npos) return fallback;
  const std::size_t colon = json.find(':', keyOffset + needle.size());
  if (colon == std::string::npos) return fallback;
  std::size_t offset = skipJsonWhitespace(json, colon + 1);
  if (offset >= json.size() || json[offset] != '"') return fallback;
  ++offset;

  std::string raw;
  while (offset < json.size()) {
    const char ch = json[offset++];
    if (ch == '"') return raw;
    if (ch == '\\' && offset < json.size()) {
      const char escaped = json[offset++];
      switch (escaped) {
        case 'n': raw.push_back('\n'); break;
        case 'r': raw.push_back('\r'); break;
        case 't': raw.push_back('\t'); break;
        case '\\': raw.push_back('\\'); break;
        case '"': raw.push_back('"'); break;
        default: raw.push_back(escaped); break;
      }
    } else {
      raw.push_back(ch);
    }
  }
  return fallback;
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

double backingScaleForView(NSView* view) {
  NSWindow* window = [view window];
  if (window) return std::max<double>([window backingScaleFactor], 1.0);
  NSScreen* screen = [NSScreen mainScreen];
  return screen ? std::max<double>([screen backingScaleFactor], 1.0) : 1.0;
}

std::uint32_t pointerButtonMask(NSInteger button) {
  if (button < 0) return 0;
  const auto capped = static_cast<std::uint32_t>(std::min<NSInteger>(button, 7));
  return 1u << capped;
}

enum MacModifierKeyBits : std::uint32_t {
  kMacModLeftShift = 1u << 0,
  kMacModRightShift = 1u << 1,
  kMacModLeftControl = 1u << 2,
  kMacModRightControl = 1u << 3,
  kMacModLeftOption = 1u << 4,
  kMacModRightOption = 1u << 5,
  kMacModLeftCommand = 1u << 6,
  kMacModRightCommand = 1u << 7
};

std::uint32_t modifierKeyBitForMacKeyCode(unsigned short keyCode) {
  switch (keyCode) {
    case 56: return kMacModLeftShift;
    case 60: return kMacModRightShift;
    case 59: return kMacModLeftControl;
    case 62: return kMacModRightControl;
    case 58: return kMacModLeftOption;
    case 61: return kMacModRightOption;
    case 55: return kMacModLeftCommand;
    case 54: return kMacModRightCommand;
    default: return 0;
  }
}

std::uint32_t modifierFamilyBitsForMacKeyCode(unsigned short keyCode) {
  switch (keyCode) {
    case 56:
    case 60:
      return kMacModLeftShift | kMacModRightShift;
    case 59:
    case 62:
      return kMacModLeftControl | kMacModRightControl;
    case 58:
    case 61:
      return kMacModLeftOption | kMacModRightOption;
    case 55:
    case 54:
      return kMacModLeftCommand | kMacModRightCommand;
    default:
      return 0;
  }
}

NSEventModifierFlags modifierFamilyFlagForMacKeyCode(unsigned short keyCode) {
  switch (keyCode) {
    case 56:
    case 60:
      return NSEventModifierFlagShift;
    case 59:
    case 62:
      return NSEventModifierFlagControl;
    case 58:
    case 61:
      return NSEventModifierFlagOption;
    case 55:
    case 54:
      return NSEventModifierFlagCommand;
    default:
      return 0;
  }
}

std::uint32_t normalizeModifierSnapshot(NSEventModifierFlags flags, std::uint32_t mask) {
  auto syncFamily = [&](NSEventModifierFlags familyFlag,
                        std::uint32_t familyBits,
                        std::uint32_t fallbackBit) {
    if ((flags & familyFlag) == 0) {
      mask &= ~familyBits;
    } else if ((mask & familyBits) == 0) {
      mask |= fallbackBit;
    }
  };

  syncFamily(NSEventModifierFlagShift, kMacModLeftShift | kMacModRightShift, kMacModLeftShift);
  syncFamily(NSEventModifierFlagControl, kMacModLeftControl | kMacModRightControl, kMacModLeftControl);
  syncFamily(NSEventModifierFlagOption, kMacModLeftOption | kMacModRightOption, kMacModLeftOption);
  syncFamily(NSEventModifierFlagCommand, kMacModLeftCommand | kMacModRightCommand, kMacModLeftCommand);
  return mask;
}

std::uint32_t modifierSnapshotForEvent(NSEvent* event, bool flagsChanged) {
  const auto flags = [event modifierFlags];
  std::uint32_t mask = gMacModifierKeyMask;
  if (flagsChanged) {
    const std::uint32_t bit = modifierKeyBitForMacKeyCode([event keyCode]);
    const std::uint32_t familyBits = modifierFamilyBitsForMacKeyCode([event keyCode]);
    const NSEventModifierFlags familyFlag = modifierFamilyFlagForMacKeyCode([event keyCode]);
    if (bit != 0 && familyBits != 0 && familyFlag != 0) {
      const bool familyActive = (flags & familyFlag) != 0;
      const bool wasDown = (mask & bit) != 0;
      const bool anotherSideDown = (mask & (familyBits & ~bit)) != 0;
      const bool down = familyActive && (!wasDown || !anotherSideDown);
      mask &= ~bit;
      if (down) mask |= bit;
    }
  }
  mask = normalizeModifierSnapshot(flags, mask);
  gMacModifierKeyMask = mask;
  return mask;
}

void setRelativeMouseGrab(bool enabled) {
  if (gMouseGrabbed == enabled) return;
  const CGError error = CGAssociateMouseAndMouseCursorPosition(enabled ? false : true);
  if (error == kCGErrorSuccess) {
    gMouseGrabbed = enabled;
    std::cout << "SNINPUT mouse grab " << (enabled ? "enabled" : "disabled") << "\n";
  } else {
    std::cerr << "SNINPUT mouse grab failed: CGError " << error << "\n";
  }
}

void restoreRelativeMouseGrab() {
  if (!gMouseGrabbed) return;
  CGAssociateMouseAndMouseCursorPosition(true);
  gMouseGrabbed = false;
  std::cout << "SNINPUT mouse grab disabled\n";
}

bool sendNativeInputJson(const std::string& json) {
  const bool sent = gNativeInputSender && gNativeInputSender->sendJson(json);
  if (gLogInputEvents) {
    const bool isMove = json.find("\"type\":\"pointer-move\"") != std::string::npos;
    const bool isControlPing = json.find("\"type\":\"control-ping\"") != std::string::npos;
    static auto lastMoveLog = std::chrono::steady_clock::time_point{};
    const auto now = std::chrono::steady_clock::now();
    if (!isControlPing && (!isMove || now - lastMoveLog > std::chrono::milliseconds(250))) {
      if (isMove) lastMoveLog = now;
      std::cout << (sent ? "SNINPUT_TX " : "SNINPUT_LOCAL ") << json << "\n";
    }
  }
  return sent;
}

void recordControlRtt(double rttMs) {
  if (!std::isfinite(rttMs) || rttMs < 0.0 || rttMs > 5000.0) return;
  std::lock_guard<std::mutex> lock(gControlRttMutex);
  if (gControlRttSmoothedMs < 0.0 || std::abs(rttMs - gControlRttSmoothedMs) > 250.0) {
    gControlRttSmoothedMs = rttMs;
  } else {
    gControlRttSmoothedMs = (gControlRttSmoothedMs * 0.82) + (rttMs * 0.18);
  }
  gControlRttSamples += 1;
  gControlRttSumMs += rttMs;
  gControlRttMaxMs = std::max(gControlRttMaxMs, rttMs);
}

ControlRttWindow takeControlRttWindow() {
  std::lock_guard<std::mutex> lock(gControlRttMutex);
  ControlRttWindow window;
  window.samples = gControlRttSamples;
  window.avgMs = gControlRttSamples > 0
    ? gControlRttSumMs / static_cast<double>(gControlRttSamples)
    : gControlRttSmoothedMs;
  window.maxMs = gControlRttSamples > 0 ? gControlRttMaxMs : gControlRttSmoothedMs;
  window.smoothedMs = gControlRttSmoothedMs;
  gControlRttSamples = 0;
  gControlRttSumMs = 0.0;
  gControlRttMaxMs = 0.0;
  return window;
}

double packetLossPercent(std::uint64_t lost, std::uint64_t received) {
  const std::uint64_t total = lost + received;
  if (total == 0) return 0.0;
  return (static_cast<double>(lost) * 100.0) / static_cast<double>(total);
}

bool sendInputReset(const char* reason) {
  std::ostringstream out;
  out << "{\"type\":\"input-reset\""
      << ",\"reason\":\"" << jsonEscape(reason ? reason : "unknown") << "\""
      << ",\"sentSteadyMicros\":" << steadyMicros()
      << "}";
  const bool sent = sendNativeInputJson(out.str());
  std::cout << "SNINPUT_RESET_TX reason=" << (reason ? reason : "unknown")
            << " sent=" << boolText(sent)
            << "\n";
  return sent;
}

void sendControlPing(std::uint64_t sequence) {
  std::ostringstream out;
  out << "{\"type\":\"control-ping\""
      << ",\"sequence\":" << sequence
      << ",\"sentSteadyMicros\":" << steadyMicros()
      << "}";
  sendNativeInputJson(out.str());
}

enum GamepadButtonBits : std::uint32_t {
  kGamepadButtonA = 1u << 0,
  kGamepadButtonB = 1u << 1,
  kGamepadButtonX = 1u << 2,
  kGamepadButtonY = 1u << 3,
  kGamepadButtonLeftShoulder = 1u << 4,
  kGamepadButtonRightShoulder = 1u << 5,
  kGamepadButtonMenu = 1u << 6,
  kGamepadButtonOptions = 1u << 7,
  kGamepadButtonLeftThumbstick = 1u << 8,
  kGamepadButtonRightThumbstick = 1u << 9,
  kGamepadDpadUp = 1u << 10,
  kGamepadDpadDown = 1u << 11,
  kGamepadDpadLeft = 1u << 12,
  kGamepadDpadRight = 1u << 13,
  kGamepadLeftTriggerPressed = 1u << 14,
  kGamepadRightTriggerPressed = 1u << 15
};

constexpr std::size_t kMaxGamepadSlots = 4;

struct GamepadSnapshot {
  bool connected = false;
  std::uintptr_t controllerKey = 0;
  std::string name;
  std::uint32_t buttons = 0;
  double lx = 0.0;
  double ly = 0.0;
  double rx = 0.0;
  double ry = 0.0;
  double lt = 0.0;
  double rt = 0.0;
};

double gamepadAxisDeadzone(double value) {
  return std::abs(value) < 0.08 ? 0.0 : std::clamp(value, -1.0, 1.0);
}

bool gamepadButtonPressed(GCControllerButtonInput* button, double threshold = 0.5) {
  return button && [button value] >= threshold;
}

GCControllerButtonInput* optionalGamepadButton(id source, NSString* key) {
  if (!source || !key) return nil;
  @try {
    id value = [source valueForKey:key];
    if ([value isKindOfClass:[GCControllerButtonInput class]]) {
      return (GCControllerButtonInput*)value;
    }
  } @catch (NSException*) {
    return nil;
  }
  return nil;
}

std::uintptr_t gamepadControllerKey(GCController* controller) {
  return controller ? reinterpret_cast<std::uintptr_t>((__bridge const void*)controller) : 0;
}

std::array<std::uintptr_t, kMaxGamepadSlots>& gamepadSlotKeys() {
  static std::array<std::uintptr_t, kMaxGamepadSlots> slotKeys{};
  return slotKeys;
}

GCController* gamepadControllerForSlot(std::size_t slot) {
  if (slot >= kMaxGamepadSlots) return nil;
  const std::uintptr_t key = gamepadSlotKeys()[slot];
  if (key == 0) return nil;
  NSArray<GCController*>* controllers = [GCController controllers];
  for (GCController* controller in controllers) {
    if (gamepadControllerKey(controller) == key) return controller;
  }
  return nil;
}

GamepadSnapshot readGamepadSnapshot(GCController* selected) {
  GamepadSnapshot snapshot;
  if (!selected) return snapshot;

  GCExtendedGamepad* pad = [selected extendedGamepad];
  if (!pad) return snapshot;

  snapshot.connected = true;
  snapshot.controllerKey = gamepadControllerKey(selected);
  snapshot.name = nsStringToUtf8([selected vendorName] ?: [selected productCategory]);
  snapshot.lx = gamepadAxisDeadzone([[pad.leftThumbstick xAxis] value]);
  snapshot.ly = gamepadAxisDeadzone([[pad.leftThumbstick yAxis] value]);
  snapshot.rx = gamepadAxisDeadzone([[pad.rightThumbstick xAxis] value]);
  snapshot.ry = gamepadAxisDeadzone([[pad.rightThumbstick yAxis] value]);
  snapshot.lt = std::clamp(static_cast<double>([[pad leftTrigger] value]), 0.0, 1.0);
  snapshot.rt = std::clamp(static_cast<double>([[pad rightTrigger] value]), 0.0, 1.0);

  if (gamepadButtonPressed([pad buttonA])) snapshot.buttons |= kGamepadButtonA;
  if (gamepadButtonPressed([pad buttonB])) snapshot.buttons |= kGamepadButtonB;
  if (gamepadButtonPressed([pad buttonX])) snapshot.buttons |= kGamepadButtonX;
  if (gamepadButtonPressed([pad buttonY])) snapshot.buttons |= kGamepadButtonY;
  if (gamepadButtonPressed([pad leftShoulder])) snapshot.buttons |= kGamepadButtonLeftShoulder;
  if (gamepadButtonPressed([pad rightShoulder])) snapshot.buttons |= kGamepadButtonRightShoulder;
  if (snapshot.lt >= 0.5) snapshot.buttons |= kGamepadLeftTriggerPressed;
  if (snapshot.rt >= 0.5) snapshot.buttons |= kGamepadRightTriggerPressed;
  if (gamepadButtonPressed([[pad dpad] up])) snapshot.buttons |= kGamepadDpadUp;
  if (gamepadButtonPressed([[pad dpad] down])) snapshot.buttons |= kGamepadDpadDown;
  if (gamepadButtonPressed([[pad dpad] left])) snapshot.buttons |= kGamepadDpadLeft;
  if (gamepadButtonPressed([[pad dpad] right])) snapshot.buttons |= kGamepadDpadRight;
  if (gamepadButtonPressed(optionalGamepadButton(pad, @"buttonMenu"))) snapshot.buttons |= kGamepadButtonMenu;
  if (gamepadButtonPressed(optionalGamepadButton(pad, @"buttonOptions"))) snapshot.buttons |= kGamepadButtonOptions;
  if (gamepadButtonPressed(optionalGamepadButton([pad leftThumbstick], @"button"))) {
    snapshot.buttons |= kGamepadButtonLeftThumbstick;
  }
  if (gamepadButtonPressed(optionalGamepadButton([pad rightThumbstick], @"button"))) {
    snapshot.buttons |= kGamepadButtonRightThumbstick;
  }
  return snapshot;
}

std::array<GamepadSnapshot, kMaxGamepadSlots> readGamepadSnapshots() {
  auto& slotKeys = gamepadSlotKeys();
  std::array<GamepadSnapshot, kMaxGamepadSlots> snapshots{};
  NSArray<GCController*>* controllers = [GCController controllers];
  std::vector<GCController*> activeControllers;
  std::vector<std::uintptr_t> activeKeys;

  for (GCController* controller in controllers) {
    if (![controller extendedGamepad]) continue;
    const std::uintptr_t key = gamepadControllerKey(controller);
    if (key == 0) continue;
    activeControllers.push_back(controller);
    activeKeys.push_back(key);
  }

  for (std::size_t slot = 0; slot < slotKeys.size(); ++slot) {
    if (slotKeys[slot] == 0) continue;
    const bool stillPresent = std::find(activeKeys.begin(), activeKeys.end(), slotKeys[slot]) != activeKeys.end();
    if (!stillPresent) {
      std::cout << "SNINPUT_GAMEPAD_SLOT action=release"
                << " index=" << slot
                << " key=" << slotKeys[slot]
                << "\n";
      slotKeys[slot] = 0;
    }
  }

  for (std::size_t activeIndex = 0; activeIndex < activeControllers.size(); ++activeIndex) {
    GCController* controller = activeControllers[activeIndex];
    const std::uintptr_t key = activeKeys[activeIndex];
    auto slotIt = std::find(slotKeys.begin(), slotKeys.end(), key);
    if (slotIt == slotKeys.end()) {
      slotIt = std::find(slotKeys.begin(), slotKeys.end(), static_cast<std::uintptr_t>(0));
      if (slotIt == slotKeys.end()) continue;
      *slotIt = key;
      const std::size_t slot = static_cast<std::size_t>(std::distance(slotKeys.begin(), slotIt));
      std::cout << "SNINPUT_GAMEPAD_SLOT action=assign"
                << " index=" << slot
                << " key=" << key
                << " name=\"" << nsStringToUtf8([controller vendorName] ?: [controller productCategory])
                << "\"\n";
    }

    const std::size_t slot = static_cast<std::size_t>(std::distance(slotKeys.begin(), slotIt));
    snapshots[slot] = readGamepadSnapshot(controller);
  }
  return snapshots;
}

bool gamepadSnapshotChanged(const GamepadSnapshot& left, const GamepadSnapshot& right) {
  constexpr double axisEpsilon = 0.025;
  constexpr double triggerEpsilon = 0.025;
  return left.connected != right.connected ||
         left.controllerKey != right.controllerKey ||
         left.buttons != right.buttons ||
         std::abs(left.lx - right.lx) > axisEpsilon ||
         std::abs(left.ly - right.ly) > axisEpsilon ||
         std::abs(left.rx - right.rx) > axisEpsilon ||
         std::abs(left.ry - right.ry) > axisEpsilon ||
         std::abs(left.lt - right.lt) > triggerEpsilon ||
         std::abs(left.rt - right.rt) > triggerEpsilon ||
         left.name != right.name;
}

void pollAndSendGamepadState() {
  if(gShortcutInputReleased)return;
  static std::array<GamepadSnapshot, kMaxGamepadSlots> lastSnapshots{};
  static std::array<bool, kMaxGamepadSlots> hasLastSnapshots{};
  static std::array<std::chrono::steady_clock::time_point, kMaxGamepadSlots> lastSentAts{};
  static std::array<std::chrono::steady_clock::time_point, kMaxGamepadSlots> lastLogAts{};
  static std::uint64_t sequence = 0;

  const auto snapshots = readGamepadSnapshots();
  const auto now = std::chrono::steady_clock::now();

  for (std::size_t index = 0; index < snapshots.size(); ++index) {
    const GamepadSnapshot& snapshot = snapshots[index];
    const bool hadSnapshot = hasLastSnapshots[index];
    const GamepadSnapshot previous = lastSnapshots[index];
    if (!hadSnapshot && !snapshot.connected) {
      hasLastSnapshots[index] = true;
      lastSnapshots[index] = snapshot;
      continue;
    }

    const bool changed = !hadSnapshot || gamepadSnapshotChanged(snapshot, previous);
    const bool heartbeat = snapshot.connected && now - lastSentAts[index] >= std::chrono::milliseconds(gLatencyPolicy.ultra ? 50 : 500);
    const bool disconnectNotice = hadSnapshot && previous.connected && !snapshot.connected;
    if (!changed && !heartbeat && !disconnectNotice) continue;

    lastSnapshots[index] = snapshot;
    hasLastSnapshots[index] = true;
    lastSentAts[index] = now;

    std::ostringstream out;
    out << "{\"type\":\"gamepad-state\""
        << ",\"sequence\":" << ++sequence
        << ",\"index\":" << index
        << ",\"slotCount\":" << snapshots.size()
        << ",\"controllerKey\":" << snapshot.controllerKey
        << ",\"connected\":" << jsonBool(snapshot.connected)
        << ",\"name\":\"" << jsonEscape(snapshot.name.c_str()) << "\""
        << ",\"buttons\":" << snapshot.buttons
        << ",\"lx\":" << snapshot.lx
        << ",\"ly\":" << snapshot.ly
        << ",\"rx\":" << snapshot.rx
        << ",\"ry\":" << snapshot.ry
        << ",\"lt\":" << snapshot.lt
        << ",\"rt\":" << snapshot.rt
        << ",\"preferredBackend\":\"virtual-xinput\""
        << ",\"fallback\":\"keyboard-mouse\""
        << ",\"sentSteadyMicros\":" << steadyMicros()
        << "}";
    const bool sent = sendNativeInputJson(out.str());

    const bool important = !hadSnapshot ||
                           previous.connected != snapshot.connected ||
                           previous.buttons != snapshot.buttons;
    if (important || now - lastLogAts[index] >= std::chrono::milliseconds(500)) {
      lastLogAts[index] = now;
      std::cout << "SNINPUT_GAMEPAD_STATE sequence=" << sequence
                << " index=" << index
                << " slots=" << snapshots.size()
                << " key=" << snapshot.controllerKey
                << " sent=" << boolText(sent)
                << " connected=" << boolText(snapshot.connected)
                << " name=\"" << snapshot.name << "\""
                << " buttons=" << snapshot.buttons
                << " lx=" << std::fixed << std::setprecision(2) << snapshot.lx
                << " ly=" << snapshot.ly
                << " rx=" << snapshot.rx
                << " ry=" << snapshot.ry
                << " lt=" << snapshot.lt
                << " rt=" << snapshot.rt
                << " preferredBackend=virtual-xinput"
                << "\n";
    }
  }
}

NSMutableDictionary<NSNumber*, CHHapticEngine*>* gamepadHapticEngines() {
  static NSMutableDictionary<NSNumber*, CHHapticEngine*>* engines = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    engines = [NSMutableDictionary dictionary];
  });
  return engines;
}

void applyGamepadRumbleOnMain(std::size_t index,
                              double lowFrequency,
                              double highFrequency,
                              double durationMs,
                              std::uint64_t sequence) {
  if (index >= kMaxGamepadSlots) return;
  if (@available(macOS 11.0, *)) {
    GCController* controller = gamepadControllerForSlot(index);
    if (!controller || ![controller haptics]) {
      std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
                << " index=" << index
                << " applied=no"
                << " reason=no-haptics"
                << "\n";
      return;
    }

    NSNumber* key = [NSNumber numberWithUnsignedLongLong:static_cast<unsigned long long>(index)];
    NSMutableDictionary<NSNumber*, CHHapticEngine*>* engines = gamepadHapticEngines();
    CHHapticEngine* engine = [engines objectForKey:key];
    if (!engine) {
      engine = [[controller haptics] createEngineWithLocality:GCHapticsLocalityDefault];
      if (engine) [engines setObject:engine forKey:key];
    }
    if (!engine) {
      std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
                << " index=" << index
                << " applied=no"
                << " reason=engine-unavailable"
                << "\n";
      return;
    }

    const double low = std::clamp(lowFrequency, 0.0, 1.0);
    const double high = std::clamp(highFrequency, 0.0, 1.0);
    if (low <= 0.001 && high <= 0.001) {
      [engine stopWithCompletionHandler:nil];
      std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
                << " index=" << index
                << " applied=yes"
                << " action=stop"
                << "\n";
      return;
    }

    NSError* error = nil;
    if (![engine startAndReturnError:&error]) {
      std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
                << " index=" << index
                << " applied=no"
                << " reason=start-failed"
                << "\n";
      return;
    }

    const double intensity = std::clamp(std::max(low, high), 0.0, 1.0);
    const double sharpness = std::clamp(high / std::max(0.001, low + high), 0.0, 1.0);
    const NSTimeInterval duration = std::clamp(durationMs / 1000.0, 0.03, 0.5);
    NSArray<CHHapticEventParameter*>* parameters = @[
      [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:static_cast<float>(intensity)],
      [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:static_cast<float>(sharpness)]
    ];
    CHHapticEvent* event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                         parameters:parameters
                                                       relativeTime:0
                                                           duration:duration];
    CHHapticPattern* pattern = [[CHHapticPattern alloc] initWithEvents:@[event]
                                                            parameters:@[]
                                                                 error:&error];
    if (!pattern || error) {
      std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
                << " index=" << index
                << " applied=no"
                << " reason=pattern-failed"
                << "\n";
      return;
    }

    id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pattern error:&error];
    if (!player || error || ![player startAtTime:0 error:&error]) {
      std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
                << " index=" << index
                << " applied=no"
                << " reason=player-failed"
                << "\n";
      return;
    }

    std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
              << " index=" << index
              << " applied=yes"
              << " low=" << low
              << " high=" << high
              << " durationMs=" << durationMs
              << "\n";
  } else {
    std::cout << "SNINPUT_GAMEPAD_RUMBLE sequence=" << sequence
              << " index=" << index
              << " applied=no"
              << " reason=macos-unavailable"
              << "\n";
  }
}

void applyGamepadRumblePayload(const std::string& payload) {
  const std::size_t index = static_cast<std::size_t>(std::clamp(jsonIntValue(payload, "index", 0), 0, 3));
  const std::uint64_t sequence = jsonUint64Value(payload, "sequence");
  const double low = std::clamp(jsonDoubleValue(payload, "lowFrequency"), 0.0, 1.0);
  const double high = std::clamp(jsonDoubleValue(payload, "highFrequency"), 0.0, 1.0);
  const double durationMs = std::clamp(jsonDoubleValue(payload, "durationMs", 120.0), 20.0, 500.0);
  dispatch_async(dispatch_get_main_queue(), ^{
    applyGamepadRumbleOnMain(index, low, high, durationMs, sequence);
  });
}

bool sendKeyframeRequest(const std::string& reason,
                         std::uint64_t videoSequence,
                         std::uint64_t dropped,
                         std::uint64_t decodeErrors,
                         std::chrono::milliseconds cooldown = std::chrono::milliseconds(500),
                         bool* suppressedOut = nullptr) {
  if (gLatencyPolicy.ultra) cooldown = std::min(cooldown, std::chrono::milliseconds(100));
  static std::mutex mutex;
  static auto lastSentAt = std::chrono::steady_clock::time_point{};
  static std::uint64_t requestSequence = 0;

  if (suppressedOut) {
    *suppressedOut = false;
  }
  const auto now = std::chrono::steady_clock::now();
  std::uint64_t sequence = 0;
  {
    std::lock_guard<std::mutex> lock(mutex);
    if (lastSentAt.time_since_epoch().count() != 0 &&
        now - lastSentAt < cooldown) {
      const auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(now - lastSentAt);
      const auto remainingMs = cooldown > elapsedMs ? cooldown - elapsedMs : std::chrono::milliseconds(0);
      if (suppressedOut) {
        *suppressedOut = true;
      }
      std::cout << "SNV1_KEYFRAME_REQUEST_SUPPRESS reason=" << reason
                << " cooldownMs=" << cooldown.count()
                << " remainingMs=" << remainingMs.count()
                << " videoSequence=" << videoSequence
                << " dropped=" << dropped
                << " decodeErrors=" << decodeErrors
                << "\n";
      return false;
    }
    lastSentAt = now;
    sequence = ++requestSequence;
  }

  std::ostringstream out;
  out << "{\"type\":\"keyframe-request\""
      << ",\"sequence\":" << sequence
      << ",\"reason\":\"" << jsonEscape(reason.c_str()) << "\""
      << ",\"videoSequence\":" << videoSequence
      << ",\"dropped\":" << dropped
      << ",\"decodeErrors\":" << decodeErrors
      << ",\"cooldownMs\":" << cooldown.count()
      << ",\"sentSteadyMicros\":" << steadyMicros()
      << "}";
  const bool sent = sendNativeInputJson(out.str());
  std::cout << "SNV1_KEYFRAME_REQUEST_TX sequence=" << sequence
            << " reason=" << reason
            << " sent=" << boolText(sent)
            << " videoSequence=" << videoSequence
            << " dropped=" << dropped
            << " decodeErrors=" << decodeErrors
            << " cooldownMs=" << cooldown.count()
            << "\n";
  return sent;
}

std::string videoNackPayload(const std::string& reason,
                             const std::vector<std::uint64_t>& packetIds,
                             const std::vector<sanser::video::FragmentRange>& ranges,
                             std::uint64_t sequence) {
  std::ostringstream out;
  out << "{\"type\":\"video-nack\""
      << ",\"sequence\":" << sequence
      << ",\"reason\":\"" << jsonEscape(reason.c_str()) << "\""
      << ",\"packetIds\":[";
  const auto count = std::min(packetIds.size(), sanser::video::maxNackPackets);
  for (std::size_t i = 0; i < count; ++i) {
    if (i > 0) out << ",";
    out << packetIds[i];
  }
  out << "],\"missingRanges\":[";
  bool first = true;
  std::size_t written = 0;
  const auto& boundedRanges = ranges.size() <= sanser::video::maxNackRanges
    ? ranges : std::vector<sanser::video::FragmentRange>{};
  for (const auto& range : boundedRanges) {
    if (std::find(packetIds.begin(), packetIds.begin() + count, range.packetId) == packetIds.begin() + count) continue;
    if (++written > sanser::video::maxNackRanges) break;
    if (!first) out << ",";
    first = false;
    out << range.packetId << "," << range.first << "," << range.last;
  }
  out << "],\"sentSteadyMicros\":" << steadyMicros() << "}";
  return out.str();
}

bool sendVideoNackRequest(const std::string& reason,
                          const std::vector<std::uint64_t>& packetIds,
                          const std::vector<sanser::video::FragmentRange>& ranges) {
  if (packetIds.empty()) return false;

  static std::mutex mutex;
  static auto lastSentAt = std::chrono::steady_clock::time_point{};
  static std::uint64_t requestSequence = 0;

  const auto now = std::chrono::steady_clock::now();
  std::uint64_t sequence = 0;
  {
    std::lock_guard<std::mutex> lock(mutex);
    if (lastSentAt.time_since_epoch().count() != 0 &&
        now - lastSentAt < std::chrono::milliseconds(gLatencyPolicy.ultra ? 3 : 15)) {
      return false;
    }
    lastSentAt = now;
    sequence = ++requestSequence;
  }

  const auto payload = videoNackPayload(reason, packetIds, ranges, sequence);
  const auto count = std::min(packetIds.size(), sanser::video::maxNackPackets);
  const bool sent = sendNativeInputJson(payload);
  std::cout << "SNU1_NACK_TX sequence=" << sequence
            << " reason=" << reason
            << " sent=" << boolText(sent)
            << " packetIds=" << count
            << " missingRanges=" << ranges.size()
            << " first=" << packetIds.front()
            << "\n";
  return sent;
}

void sendControlHello() {
  if (!gExpectedSessionToken.empty()) {
    gControlSessionNonce = randomHex(16);
    gHostPacketAuthVerified = false;
    gLastHostSecureSequence = 0;
  }
  std::ostringstream out;
  out << "{\"type\":\"control-hello\""
      << ",\"protocolVersion\":2"
      << ",\"sentSteadyMicros\":" << steadyMicros()
      << ",\"inputSessionId\":\""
      << (gNativeInputSender ? gNativeInputSender->inputSessionId() : std::string())
      << "\""
      << ",\"inputBatch\":true"
      << ",\"inputAck\":true"
      << ",\"audioUdp\":true"
      << ",\"audioPcm16\":true"
      << ",\"audioOpus\":true"
      << ",\"videoUdp\":true"
      << ",\"keyframeRequest\":true"
      << ",\"videoNack\":true"
      << ",\"udpRepairStats\":true"
      << ",\"gamepadRumble\":true"
      << ",\"sessionAuth\":" << jsonBool(!gExpectedSessionToken.empty())
      << ",\"packetAuth\":" << jsonBool(!gExpectedSessionToken.empty())
      << ",\"mediaCrypto\":" << jsonBool(!gExpectedSessionToken.empty());
  if (!gControlSessionNonce.empty()) {
    out << ",\"sessionNonce\":\"" << gControlSessionNonce << "\"";
  }
  out << "}";
  sendNativeInputJson(out.str());
  std::cout << "SNCONTROL_HELLO protocol=2 inputBatch=requested sessionAuth="
            << boolText(!gExpectedSessionToken.empty())
            << " packetAuth=" << boolText(!gExpectedSessionToken.empty())
            << " mediaCrypto=" << boolText(!gExpectedSessionToken.empty())
            << " fallback=single-event-until-ack\n";
}

enum class HostControlEvent {
  None,
  HelloAck,
  Pong,
  InputAck,
  Other
};

void publishControlTiming(const std::optional<sanser::ControlTiming>& sample) {
  if (!sample) return;
  const auto& t = *sample;
  const auto now = steadyMicros();
  if (now < t.t6 || now - t.t6 > 3000000) return; // Delayed receipts are not fresh measurements.
  if (!t.input) {
    gLiveLatency.controlApp = t.appMs;
    gLiveLatency.controlSocket = t.socketMs;
    gLiveLatency.wireEstimate = t.residualMs;
    gLiveLatency.macSendQueue = t.sendQueueMs;
    gLiveLatency.hostControlQueue = t.hostQueueMs;
    gLiveLatency.hostControlWork = t.hostWorkMs;
    gLiveLatency.macReceiveQueue = t.receiveQueueMs;
    gLiveLatency.hostControlSendLock = t.hostSendLockMicros / 1000.0;
    gLiveLatency.hostControlSendCall = t.hostSendCallMicros / 1000.0;
    gLiveLatency.controlTimingUpdated = steadyMicros();
  }
  std::cout << (t.input ? "SNINPUT_TIMING" : "SNCONTROL_TIMING")
            << " appRttMs=" << t.appMs << " socketRttMs=" << t.socketMs
            << " wireEstimateMs=" << t.residualMs
            << " macSendQueueMs=" << t.sendQueueMs << " hostReceiveQueueMs=" << t.hostQueueMs
            << " hostControlWorkMs=" << t.hostWorkMs << " macReceiveQueueMs=" << t.receiveQueueMs
            << " hostSendLockMs=" << t.hostSendLockMicros / 1000.0
            << " hostSendCallMs=" << t.hostSendCallMicros / 1000.0
            << " t0=" << t.t0 << " t1=" << t.t1 << " t2=" << t.t2
            << " t3=" << t.t3 << " t4=" << t.t4 << " t5=" << t.t5 << " t6=" << t.t6 << "\n";
}

HostControlEvent handleHostControlPayload(const std::string& rawPayload, std::uint64_t receivedMicros = 0) {
  std::string payload = rawPayload;
  const std::string rawType = jsonStringValue(rawPayload, "type");
  bool securePayload = false;
  if (rawType == "secure-control") {
    securePayload = unwrapSecureControlEnvelope(rawPayload,
                                                gExpectedSessionToken,
                                                "h2c",
                                                gLastHostSecureSequence,
                                                payload);
    if (!securePayload) return HostControlEvent::None;
  } else if (gHostPacketAuthVerified && rawType != "control-hello-ack") {
    std::cerr << "SNCONTROL_PACKET_AUTH rejected reason=missing-envelope type="
              << (rawType.empty() ? "unknown" : rawType)
              << "\n";
    return HostControlEvent::None;
  }

  if (payload.find("\"type\":\"control-hello-ack\"") != std::string::npos) {
    const bool inputBatch = jsonBoolValue(payload, "inputBatch");
    const bool inputAck = jsonBoolValue(payload, "inputAck");
    const bool audioPcm16 = jsonBoolValue(payload, "audioPcm16");
    const bool audioOpus = jsonBoolValue(payload,"audioOpus");
    const bool keyframeRequest = jsonBoolValue(payload, "keyframeRequest");
    const bool videoNack = jsonBoolValue(payload, "videoNack");
    const bool udpRepairStats = jsonBoolValue(payload, "udpRepairStats");
    const bool gamepadRumble = jsonBoolValue(payload, "gamepadRumble");
    const bool sessionAuth = jsonBoolValue(payload, "sessionAuth");
    const bool packetAuth = jsonBoolValue(payload, "packetAuth");
    const bool mediaCrypto = jsonBoolValue(payload, "mediaCrypto");
    const std::uint64_t mediaEpoch = jsonUint64Value(payload, "mediaEpoch");
    const std::string sessionProof = jsonStringValue(payload, "sessionProof");
    const std::string legacyAckToken = jsonStringValue(payload, "sessionToken");
    const bool needsSessionAuth = !gExpectedSessionToken.empty();
    const bool proofAccepted = sessionAuth &&
      !gControlSessionNonce.empty() &&
      constantTimeEqual(sessionProof, controlSessionProof(gExpectedSessionToken, gControlSessionNonce));
    const bool legacyAccepted = sessionAuth && legacyAckToken == gExpectedSessionToken;
    const bool sessionAccepted = !needsSessionAuth || proofAccepted || legacyAccepted;
    gHostPacketAuthVerified = sessionAccepted && packetAuth && proofAccepted;
    gLastHostSecureSequence = 0;
    if (sessionAccepted && proofAccepted && mediaCrypto && mediaEpoch > 0) {
      activateMediaCryptoKeys(mediaEpoch, gControlSessionNonce);
    }
    if (gNativeInputSender) {
      gNativeInputSender->setControlAuthenticated(sessionAccepted, sessionAccepted || !needsSessionAuth);
      gNativeInputSender->setPacketAuthEnabled(gHostPacketAuthVerified);
      gNativeInputSender->setBatchEnabled(sessionAccepted && inputBatch && inputAck);
      if(!gHostPacketAuthVerified)gNativeInputSender->setShortcutCapability(false);
    }
    if (sessionAccepted && proofAccepted && mediaCrypto && mediaEpoch > 0) {
      // The host may have encoded its first epoch frame before this ACK
      // reached the client. Request a fresh keyframe only after outbound
      // control authentication is active, otherwise the sender rejects it.
      sendKeyframeRequest("media-crypto-ready",
                          0,
                          0,
                          0,
                          std::chrono::milliseconds(0));
    }
    if (needsSessionAuth && !sessionAccepted) {
      std::cerr << "SNCONTROL_AUTH failed sessionAuth=" << boolText(sessionAuth)
                << " proofReceived=" << boolText(!sessionProof.empty())
                << " legacyTokenReceived=" << boolText(!legacyAckToken.empty())
                << "; input/control feedback blocked until a matching native host reconnects.\n";
      return HostControlEvent::HelloAck;
    }
    std::cout << "SNCONTROL_HELLO_ACK protocol=" << jsonUint64Value(payload, "protocolVersion")
              << " inputBatch=" << boolText(inputBatch)
              << " inputAck=" << boolText(inputAck)
              << " audioPcm16=" << boolText(audioPcm16)
              << " audioOpus=" << boolText(audioOpus)
              << " keyframeRequest=" << boolText(keyframeRequest)
              << " videoNack=" << boolText(videoNack)
              << " udpRepairStats=" << boolText(udpRepairStats)
              << " gamepadRumble=" << boolText(gamepadRumble)
              << " sessionAuth=" << (needsSessionAuth ? "verified" : "disabled")
              << " packetAuth=" << boolText(gHostPacketAuthVerified)
              << " mediaEpoch=" << gMediaCryptoEpoch
              << "\n";
    return HostControlEvent::HelloAck;
  }

  if (payload.find("\"type\":\"gamepad-rumble\"") != std::string::npos) {
    applyGamepadRumblePayload(payload);
    return HostControlEvent::Other;
  }

  const auto processedMicros = steadyMicros(); // T6: after demux + authentication
  const auto type = jsonStringValue(payload, "type");
  const auto probe = jsonUint64Value(payload, "timingProbe");
  if (receivedMicros && probe) {
    if (type == "control-timing") {
      publishControlTiming(gControlTiming.receipt(probe,
        jsonUint64Value(payload, "hostReceivedMicros"),
        jsonUint64Value(payload, "hostDequeuedMicros"),
        jsonUint64Value(payload, "hostSentMicros"),
        jsonUint64Value(payload, "hostSendLockMicros"),
        jsonUint64Value(payload, "hostSendCallMicros")));
      return HostControlEvent::Other;
    }
    if (type == "control-pong" || type == "input-ack")
      publishControlTiming(gControlTiming.received(probe, receivedMicros, processedMicros));
  }
  const std::uint64_t sentSteadyMicros = jsonUint64Value(payload, "sentSteadyMicros");
  if (sentSteadyMicros == 0 || sentSteadyMicros > processedMicros) return HostControlEvent::Other;
  const double rttMs = static_cast<double>(processedMicros - sentSteadyMicros) / 1000.0;
  if (payload.find("\"type\":\"control-pong\"") != std::string::npos) {
    if(gNativeInputSender)gNativeInputSender->setShortcutCapability(securePayload &&
        jsonBoolValue(payload,"hostShortcuts") && jsonUint64Value(payload,"capturePaused")!=1);
    // Keep retry/congestion feedback conservative (application RTT), but do not
    // mix input ACK/retry latencies into the control-ping estimator.
    recordControlRtt(rttMs);
    gLiveLatency.rtt = rttMs;
    gLiveLatency.capture = jsonDoubleValue(payload, "captureMs", -1);
    gLiveLatency.captureWait = jsonDoubleValue(payload, "captureWaitMs", -1);
    gHostCapturePaused = jsonUint64Value(payload, "capturePaused") == 1;
    gLiveLatency.encode = jsonDoubleValue(payload, "encodeMs", -1);
    gLiveLatency.send = jsonDoubleValue(payload, "sendMs", -1);
    gLiveLatency.pacingWait = jsonDoubleValue(payload, "pacingWaitMs", -1);
    gLiveLatency.pacingOvershoot = jsonDoubleValue(payload, "pacingOvershootMs", -1);
    gLiveLatency.socketSend = jsonDoubleValue(payload, "socketSendMs", -1);
    gLiveLatency.gpuInput = static_cast<int>(jsonDoubleValue(payload, "gpuInput", -1));
    gLiveLatency.hostUpdated = steadyMicros();
    std::cout << "SNV1_HOST_TIMING captureAvgMs=" << gLiveLatency.capture.load()
              << " capturePaused=" << (gHostCapturePaused.load() ? 1 : 0)
              << " captureWaitAvgMs=" << gLiveLatency.captureWait.load()
              << " encodeAvgMs=" << gLiveLatency.encode.load()
              << " sendAvgMs=" << gLiveLatency.send.load()
              << " udpPacedAvgMs=" << gLiveLatency.pacingWait.load()
              << " udpWaitOvershootAvgMs=" << gLiveLatency.pacingOvershoot.load()
              << " udpSocketAvgMs=" << gLiveLatency.socketSend.load() << "\n";
    std::cout << "SNINPUT_RTT rttMs=" << std::fixed << std::setprecision(1) << rttMs << "\n";
    if(payload.find("\"uacFailures\"")!=std::string::npos) {
      { std::lock_guard lock(gHostHelperMutex);
        gHostHelperFailure={true,jsonUint64Value(payload,"uacFailures"),jsonUint64Value(payload,"uacStage"),
          jsonUint64Value(payload,"uacStatus"),jsonUint64Value(payload,"uacError"),jsonUint64Value(payload,"uacCheck")}; }
      std::cout<<"SNUAC_HEALTH uacFailures="<<jsonUint64Value(payload,"uacFailures")
        <<" uacReady="<<jsonUint64Value(payload,"uacReady")
        <<" uacFrames="<<jsonUint64Value(payload,"uacFrames")
        <<" uacIdle="<<jsonUint64Value(payload,"uacIdle")
        <<" uacStage="<<jsonUint64Value(payload,"uacStage")
        <<" uacError="<<jsonUint64Value(payload,"uacError")
        <<" uacStatus="<<jsonUint64Value(payload,"uacStatus")
        <<" uacCheck="<<jsonUint64Value(payload,"uacCheck")<<'\n';
    }
    if(payload.find("\"inputOsRejected\"")!=std::string::npos) {
      std::cout<<"SNINPUT_OS_HEALTH inputOsDirect="<<jsonUint64Value(payload,"inputOsDirect")
        <<" inputOsPrivileged="<<jsonUint64Value(payload,"inputOsPrivileged")
        <<" inputOsRejected="<<jsonUint64Value(payload,"inputOsRejected")
        <<" inputSourceIntegrity="<<jsonUint64Value(payload,"inputSourceIntegrity")
        <<" inputTargetIntegrity="<<jsonUint64Value(payload,"inputTargetIntegrity")
        <<" inputFailureStatus="<<jsonUint64Value(payload,"inputFailureStatus")
        <<" inputFailureError="<<jsonUint64Value(payload,"inputFailureError")
        <<" inputAllowed="<<jsonUint64Value(payload,"inputAllowed")<<'\n';
    }
    return HostControlEvent::Pong;
  }
  if (payload.find("\"type\":\"input-ack\"") != std::string::npos) {
    const std::uint64_t sequence = jsonUint64Value(payload, "sequence");
    const std::uint64_t applied = jsonUint64Value(payload, "applied");
    const std::uint64_t events = jsonUint64Value(payload, "events");
    const std::uint64_t processedMicros = jsonUint64Value(payload, "processedMicros");
    const double hostProcessMs = static_cast<double>(processedMicros) / 1000.0;
    gLiveLatency.inputRtt = rttMs;
    gLiveLatency.hostInput = hostProcessMs;
    gLiveLatency.inputUpdated = steadyMicros();
    const bool duplicate = jsonBoolValue(payload, "duplicate");
    const bool stale = jsonBoolValue(payload, "stale");
    const bool sessionMismatch = jsonBoolValue(payload, "sessionMismatch");
    const bool priority = jsonBoolValue(payload, "priority");
    if (gNativeInputSender) {
      gNativeInputSender->observeInputAck(sequence,
                                          applied,
                                          events,
                                          rttMs,
                                          hostProcessMs,
                                          duplicate,
                                          stale,
                                          sessionMismatch,
                                          priority);
    }
    static auto lastAckLog = std::chrono::steady_clock::time_point{};
    const auto now = std::chrono::steady_clock::now();
    if (now - lastAckLog > std::chrono::milliseconds(250)) {
      lastAckLog = now;
      std::cout << "SNINPUT_ACK sequence=" << sequence
                << " applied=" << applied
                << " events=" << events
                << " duplicate=" << boolText(duplicate)
                << " stale=" << boolText(stale)
                << " sessionMismatch=" << boolText(sessionMismatch)
                << " priority=" << boolText(priority)
                << " rttMs=" << std::fixed << std::setprecision(1) << rttMs
                << " hostProcessMs=" << hostProcessMs
                << "\n";
    }
    return HostControlEvent::InputAck;
  }
  return HostControlEvent::Other;
}

std::string pointerJsonFromPoint(const char* type,
                                 NSPoint point,
                                 NSView* view,
                                 NSInteger button,
                                 CGFloat dx,
                                 CGFloat dy,
                                 bool relative,
                                 bool dragging,
                                 std::uint32_t buttons,
                                 bool preciseWheel = false) {
  const NSRect bounds = [view bounds];
  const double width = std::max<double>(bounds.size.width, 1.0);
  const double height = std::max<double>(bounds.size.height, 1.0);
  const double x = std::clamp(point.x / width, 0.0, 1.0);
  const double y = std::clamp(1.0 - (point.y / height), 0.0, 1.0);
  std::ostringstream out;
  out << "{\"type\":\"" << type
      << "\",\"x\":" << x
      << ",\"y\":" << y
      << ",\"button\":" << button
      << ",\"buttons\":" << buttons
      << ",\"dx\":" << dx
      << ",\"dy\":" << dy
      << ",\"relative\":" << jsonBool(relative)
      << ",\"dragging\":" << jsonBool(dragging);
  if (std::strcmp(type, "wheel") == 0) {
    out << ",\"precise\":" << jsonBool(preciseWheel);
  }
  out << "}";
  return out.str();
}

std::string pointerEventJson(const char* type,
                             NSEvent* event,
                             NSView* view,
                             std::uint32_t buttons,
                             bool dragging) {
  const NSPoint point = [view convertPoint:[event locationInWindow] fromView:nil];
  const bool wheel = std::strcmp(type, "wheel") == 0;
  const double scale = backingScaleForView(view);
  const CGFloat dx = wheel ? [event scrollingDeltaX] : [event deltaX] * scale;
  const CGFloat dy = wheel ? [event scrollingDeltaY] : -[event deltaY] * scale;
  return pointerJsonFromPoint(type,
                              point,
                              view,
                              [event buttonNumber],
                              dx,
                              dy,
                              gRelativeMouse,
                              dragging,
                              buttons,
                              wheel && [event hasPreciseScrollingDeltas]);
}

std::string keyEventJson(const char* type, NSEvent* event) {
  const std::string text = jsonEscape([[event charactersIgnoringModifiers] UTF8String]);
  const std::string characters = jsonEscape([[event characters] UTF8String]);
  const bool flagsChanged = std::strcmp(type, "modifiers") == 0;
  const bool repeat = [event type] == NSEventTypeKeyDown && [event isARepeat];
  const std::uint32_t modifierKeys = modifierSnapshotForEvent(event, flagsChanged);
  std::ostringstream out;
  out << "{\"type\":\"" << type
      << "\",\"key\":\"" << text
      << "\",\"characters\":\"" << characters
      << "\",\"keyCode\":" << [event keyCode]
      << ",\"modifiers\":" << static_cast<unsigned long long>([event modifierFlags])
      << ",\"modifierKeys\":" << modifierKeys
      << ",\"repeat\":" << jsonBool(repeat)
      << "}";
  return out.str();
}

std::string pasteboardText() {
  NSString* value = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
  return value ? std::string([value UTF8String] ?: "") : "";
}

bool sendCommandShortcut(NSEvent* event) {
  if (gViewOnly || gShortcutInputReleased) return false;
  if (([event modifierFlags] & NSEventModifierFlagCommand) == 0) return false;
  NSString* key = [[[event charactersIgnoringModifiers] lowercaseString] copy];
  if (!key || [key length] == 0) return false;

  if ([key isEqualToString:@"v"]) {
    sendNativeInputJson("{\"type\":\"clipboard\",\"text\":\"" + jsonEscape(pasteboardText().c_str()) + "\"}");
    sendNativeInputJson("{\"type\":\"paste\"}");
    return true;
  }
  if ([key isEqualToString:@"c"]) {
    sendNativeInputJson("{\"type\":\"copy\"}");
    return true;
  }
  if ([key isEqualToString:@"x"]) {
    sendNativeInputJson("{\"type\":\"cut\"}");
    return true;
  }
  if ([key isEqualToString:@"a"]) {
    sendNativeInputJson("{\"type\":\"select-all\"}");
    return true;
  }
  return false;
}

void logPointerEvent(const char* type,
                     NSEvent* event,
                     NSView* view,
                     std::uint32_t buttons = 0,
                     bool dragging = false) {
  if (gViewOnly || gShortcutInputReleased) return;
  sendNativeInputJson(pointerEventJson(type, event, view, buttons, dragging));
}

void logKeyEvent(const char* type, NSEvent* event) {
  if (gViewOnly || gShortcutInputReleased) return;
  sendNativeInputJson(keyEventJson(type, event));
}

std::string osStatusString(OSStatus status) {
  std::ostringstream out;
  out << "OSStatus " << status;
  return out.str();
}

void checkStatus(OSStatus status, const char* label) {
  if (status != noErr) {
    throw std::runtime_error(std::string(label) + ": " + osStatusString(status));
  }
}

std::uint32_t readLe32(const std::vector<std::uint8_t>& data, std::size_t offset) {
  if (offset + 4 > data.size()) throw std::runtime_error("Unexpected EOF reading uint32.");
  return static_cast<std::uint32_t>(data[offset])
       | (static_cast<std::uint32_t>(data[offset + 1]) << 8)
       | (static_cast<std::uint32_t>(data[offset + 2]) << 16)
       | (static_cast<std::uint32_t>(data[offset + 3]) << 24);
}

std::uint32_t readLe32Raw(const std::uint8_t* data) {
  return static_cast<std::uint32_t>(data[0])
       | (static_cast<std::uint32_t>(data[1]) << 8)
       | (static_cast<std::uint32_t>(data[2]) << 16)
       | (static_cast<std::uint32_t>(data[3]) << 24);
}

std::uint16_t readLe16Raw(const std::uint8_t* data) {
  return static_cast<std::uint16_t>(data[0])
       | static_cast<std::uint16_t>(static_cast<std::uint16_t>(data[1]) << 8);
}

std::uint64_t readLe64Raw(const std::uint8_t* data) {
  std::uint64_t value = 0;
  for (int i = 0; i < 8; ++i) {
    value |= static_cast<std::uint64_t>(data[i]) << (8 * i);
  }
  return value;
}

std::uint64_t readLe64(const std::vector<std::uint8_t>& data, std::size_t offset) {
  if (offset + 8 > data.size()) throw std::runtime_error("Unexpected EOF reading uint64.");
  std::uint64_t value = 0;
  for (int i = 0; i < 8; ++i) {
    value |= static_cast<std::uint64_t>(data[offset + i]) << (8 * i);
  }
  return value;
}

std::uint32_t readBe32(const std::vector<std::uint8_t>& data, std::size_t offset) {
  if (offset + 4 > data.size()) return 0;
  return (static_cast<std::uint32_t>(data[offset]) << 24)
       | (static_cast<std::uint32_t>(data[offset + 1]) << 16)
       | (static_cast<std::uint32_t>(data[offset + 2]) << 8)
       | static_cast<std::uint32_t>(data[offset + 3]);
}

void appendBe32(std::vector<std::uint8_t>& data, std::uint32_t value) {
  data.push_back(static_cast<std::uint8_t>((value >> 24) & 0xff));
  data.push_back(static_cast<std::uint8_t>((value >> 16) & 0xff));
  data.push_back(static_cast<std::uint8_t>((value >> 8) & 0xff));
  data.push_back(static_cast<std::uint8_t>(value & 0xff));
}

struct SnvPacket {
  std::uint32_t codec = 0;
  std::uint32_t packetFormat = 0;
  std::uint32_t width = 0;
  std::uint32_t height = 0;
  std::uint64_t sequence = 0;
  std::uint64_t timestampMicros = 0;
  std::uint32_t durationMicros = 0;
  std::uint32_t flags = 0;
  std::uint64_t hostUnixMicros = 0;
  // Local-only timestamp; never serialized or compared to the host clock.
  std::uint64_t receivedAtMicros = 0;
  std::vector<std::uint8_t> payload;
};

struct DecodedVideoFrameMetadata {
  std::uint64_t sequence = 0;
  std::uint64_t timestampMicros = 0;
  std::uint64_t durationMicros = 0;
  std::uint64_t hostUnixMicros = 0;
  std::uint64_t decodeSubmittedAtMicros = 0;
};

#pragma pack(push, 1)
struct UdpVideoFragmentHeader {
  char magic[4] = {'S', 'N', 'U', '1'};
  std::uint16_t headerSize = sizeof(UdpVideoFragmentHeader);
  std::uint16_t fragmentCount = 0;
  std::uint16_t fragmentIndex = 0;
  std::uint16_t flags = 0;
  std::uint64_t packetId = 0;
  std::uint32_t packetSize = 0;
  std::uint32_t fragmentOffset = 0;
  std::uint32_t payloadSize = 0;
};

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

struct NalUnit {
  std::vector<std::uint8_t> bytes;
  std::uint8_t type = 0;
};

std::uint8_t nalUnitType(const std::vector<std::uint8_t>& bytes, std::uint32_t codec) {
  if (bytes.empty()) return 0;
  if (codec == kSnvCodecHevc) {
    return bytes.size() >= 2 ? static_cast<std::uint8_t>((bytes[0] >> 1) & 0x3f) : 0;
  }
  return static_cast<std::uint8_t>(bytes[0] & 0x1f);
}

SnvPacket parseSnvHeader(const std::uint8_t* header, std::size_t headerSize) {
  if (headerSize < 52) {
    throw std::runtime_error("SNV1 header too small.");
  }
  if (std::memcmp(header, "SNV1", 4) != 0) {
    throw std::runtime_error("Invalid SNV1 magic in stream.");
  }

  SnvPacket packet;
  packet.codec = readLe32Raw(header + 8);
  packet.packetFormat = readLe32Raw(header + 12);
  packet.width = readLe32Raw(header + 16);
  packet.height = readLe32Raw(header + 20);
  packet.sequence = readLe64Raw(header + 24);
  packet.timestampMicros = readLe64Raw(header + 32);
  packet.durationMicros = readLe32Raw(header + 40);
  packet.flags = readLe32Raw(header + 44);
  return packet;
}

SnvPacket parseSnvPacketBytes(const std::vector<std::uint8_t>& data) {
  if (data.size() < 52) {
    throw std::runtime_error("Truncated SNV1 packet bytes.");
  }
  const std::uint32_t headerSize = readLe32Raw(data.data() + 4);
  if (headerSize < 52 || headerSize > kMaxSnvHeaderBytes || headerSize > data.size()) {
    throw std::runtime_error("Invalid SNV1 packet header size.");
  }

  SnvPacket packet = parseSnvHeader(data.data(), headerSize);
  if (headerSize >= 60) {
    packet.hostUnixMicros = readLe64Raw(data.data() + 52);
  }
  const std::uint32_t payloadSize = readLe32Raw(data.data() + 48);
  if (payloadSize > kMaxSnvPayloadBytes) {
    throw std::runtime_error("SNV1 packet payload exceeds the decoder limit.");
  }
  const std::size_t nextOffset = static_cast<std::size_t>(headerSize) + payloadSize;
  if (nextOffset != data.size()) {
    throw std::runtime_error("SNV1 packet size does not match its header.");
  }
  packet.payload.assign(data.begin() + static_cast<std::ptrdiff_t>(headerSize),
                        data.begin() + static_cast<std::ptrdiff_t>(nextOffset));
  return packet;
}

std::vector<SnvPacket> readSnvPackets(const std::string& file, std::uint64_t maxPackets) {
  std::ifstream input(file, std::ios::binary);
  if (!input.is_open()) {
    throw std::runtime_error("Could not open SNV file: " + file);
  }

  input.seekg(0, std::ios::end);
  const auto fileSize = input.tellg();
  input.seekg(0, std::ios::beg);
  if (fileSize <= 0) {
    throw std::runtime_error("SNV file is empty: " + file);
  }

  std::vector<std::uint8_t> data(static_cast<std::size_t>(fileSize));
  input.read(reinterpret_cast<char*>(data.data()), static_cast<std::streamsize>(data.size()));

  std::vector<SnvPacket> packets;
  std::size_t offset = 0;
  while (offset < data.size() && (maxPackets == 0 || packets.size() < maxPackets)) {
    if (offset + 52 > data.size()) {
      throw std::runtime_error("Truncated SNV header at byte " + std::to_string(offset));
    }
    if (std::memcmp(data.data() + offset, "SNV1", 4) != 0) {
      throw std::runtime_error("Invalid SNV1 magic at byte " + std::to_string(offset));
    }

    const std::uint32_t headerSize = readLe32(data, offset + 4);
    if (headerSize < 52 || headerSize > kMaxSnvHeaderBytes ||
        offset + headerSize > data.size()) {
      throw std::runtime_error("Invalid SNV1 header size at byte " + std::to_string(offset));
    }

    SnvPacket packet;
    packet.codec = readLe32(data, offset + 8);
    packet.packetFormat = readLe32(data, offset + 12);
    packet.width = readLe32(data, offset + 16);
    packet.height = readLe32(data, offset + 20);
    packet.sequence = readLe64(data, offset + 24);
    packet.timestampMicros = readLe64(data, offset + 32);
    packet.durationMicros = readLe32(data, offset + 40);
    packet.flags = readLe32(data, offset + 44);
    if (headerSize >= 60) {
      packet.hostUnixMicros = readLe64(data, offset + 52);
    }
    const std::uint32_t payloadSize = readLe32(data, offset + 48);
    if (payloadSize > kMaxSnvPayloadBytes) {
      throw std::runtime_error("SNV1 packet payload exceeds the decoder limit.");
    }
    const std::size_t payloadOffset = offset + headerSize;
    const std::size_t nextOffset = payloadOffset + payloadSize;
    if (nextOffset > data.size()) {
      throw std::runtime_error("SNV1 packet payload exceeds file length.");
    }

    packet.payload.assign(data.begin() + static_cast<std::ptrdiff_t>(payloadOffset),
                          data.begin() + static_cast<std::ptrdiff_t>(nextOffset));
    packets.push_back(std::move(packet));
    offset = nextOffset;
  }

  return packets;
}

std::size_t annexBStartCodeSize(const std::vector<std::uint8_t>& data, std::size_t offset) {
  if (offset + 3 <= data.size() && data[offset] == 0 && data[offset + 1] == 0 && data[offset + 2] == 1) {
    return 3;
  }
  if (offset + 4 <= data.size() && data[offset] == 0 && data[offset + 1] == 0 && data[offset + 2] == 0 && data[offset + 3] == 1) {
    return 4;
  }
  return 0;
}

std::vector<NalUnit> parseAnnexBNalUnits(const std::vector<std::uint8_t>& payload, std::uint32_t codec) {
  std::vector<NalUnit> nals;
  std::size_t offset = 0;
  while (offset < payload.size()) {
    while (offset < payload.size() && annexBStartCodeSize(payload, offset) == 0) {
      ++offset;
    }
    if (offset >= payload.size()) break;

    const std::size_t startCode = annexBStartCodeSize(payload, offset);
    std::size_t nalStart = offset + startCode;
    std::size_t next = nalStart;
    while (next < payload.size() && annexBStartCodeSize(payload, next) == 0) {
      ++next;
    }

    if (next > nalStart) {
      NalUnit nal;
      nal.bytes.assign(payload.begin() + static_cast<std::ptrdiff_t>(nalStart),
                       payload.begin() + static_cast<std::ptrdiff_t>(next));
      nal.type = nalUnitType(nal.bytes, codec);
      nals.push_back(std::move(nal));
    }
    offset = next;
  }
  return nals;
}

std::vector<NalUnit> parseAvccNalUnits(const std::vector<std::uint8_t>& payload, std::uint32_t codec) {
  std::vector<NalUnit> nals;
  std::size_t offset = 0;
  while (offset + 4 <= payload.size()) {
    const std::uint32_t size = readBe32(payload, offset);
    offset += 4;
    if (size == 0 || offset + size > payload.size()) {
      nals.clear();
      return nals;
    }
    NalUnit nal;
    nal.bytes.assign(payload.begin() + static_cast<std::ptrdiff_t>(offset),
                     payload.begin() + static_cast<std::ptrdiff_t>(offset + size));
    nal.type = nalUnitType(nal.bytes, codec);
    nals.push_back(std::move(nal));
    offset += size;
  }
  if (offset != payload.size()) nals.clear();
  return nals;
}

std::vector<NalUnit> parseNalUnits(const std::vector<std::uint8_t>& payload, std::uint32_t codec) {
  auto nals = parseAnnexBNalUnits(payload, codec);
  if (!nals.empty()) return nals;
  return parseAvccNalUnits(payload, codec);
}

std::vector<std::uint8_t> buildAvccSample(const std::vector<NalUnit>& nals, std::uint32_t codec) {
  std::vector<std::uint8_t> sample;
  for (const auto& nal : nals) {
    if (nal.bytes.empty()) continue;
    if (codec == kSnvCodecHevc) {
      if (nal.type == 32 || nal.type == 33 || nal.type == 34 || nal.type == 35) continue;
    } else {
      if (nal.type == 7 || nal.type == 8 || nal.type == 9) continue;
    }
    appendBe32(sample, static_cast<std::uint32_t>(nal.bytes.size()));
    sample.insert(sample.end(), nal.bytes.begin(), nal.bytes.end());
  }
  return sample;
}

class VtH264Decoder {
public:
  using FrameCallback = void (*)(void* context,
                                 CVImageBufferRef imageBuffer,
                                 const DecodedVideoFrameMetadata& metadata);

  VtH264Decoder(FrameCallback callback = nullptr, void* callbackContext = nullptr)
    : frameCallback_(callback), frameCallbackContext_(callbackContext) {}

  ~VtH264Decoder() {
    if (session_) {
      VTDecompressionSessionWaitForAsynchronousFrames(session_);
      VTDecompressionSessionInvalidate(session_);
      CFRelease(session_);
    }
    if (format_) {
      CFRelease(format_);
    }
  }

  void observeParameterSets(std::uint32_t codec, const std::vector<NalUnit>& nals) {
    bool changed = false;
    if (codec_ != codec) {
      resetSession();
      codec_ = codec;
      vps_.clear();
      sps_.clear();
      pps_.clear();
      changed = true;
    }
    for (const auto& nal : nals) {
      if (codec == kSnvCodecHevc) {
        if (nal.type == 32 && nal.bytes != vps_) {
          vps_ = nal.bytes;
          changed = true;
        } else if (nal.type == 33 && nal.bytes != sps_) {
          sps_ = nal.bytes;
          changed = true;
        } else if (nal.type == 34 && nal.bytes != pps_) {
          pps_ = nal.bytes;
          changed = true;
        }
      } else {
        if (nal.type == 7 && nal.bytes != sps_) {
          sps_ = nal.bytes;
          changed = true;
        } else if (nal.type == 8 && nal.bytes != pps_) {
          pps_ = nal.bytes;
          changed = true;
        }
      }
    }
    if (changed) {
      resetSession();
    }
  }

  bool ready() const {
    if (codec_ == kSnvCodecHevc) return !vps_.empty() && !sps_.empty() && !pps_.empty();
    return codec_ == kSnvCodecH264 && !sps_.empty() && !pps_.empty();
  }

  bool decode(const SnvPacket& packet, const std::vector<std::uint8_t>& avccSample) {
    if (!ready() || avccSample.empty()) return false;
    ensureSession(packet.width, packet.height);

    CMBlockBufferRef blockBuffer = nullptr;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,
                                                         nullptr,
                                                         avccSample.size(),
                                                         kCFAllocatorDefault,
                                                         nullptr,
                                                         0,
                                                         avccSample.size(),
                                                         0,
                                                         &blockBuffer);
    if (status != noErr) {
      decodeErrors_.fetch_add(1, std::memory_order_relaxed);
      std::cerr << "CMBlockBufferCreate failed: " << osStatusString(status) << "\n";
      return false;
    }

    status = CMBlockBufferReplaceDataBytes(avccSample.data(), blockBuffer, 0, avccSample.size());
    if (status != noErr) {
      CFRelease(blockBuffer);
      decodeErrors_.fetch_add(1, std::memory_order_relaxed);
      std::cerr << "CMBlockBufferReplaceDataBytes failed: " << osStatusString(status) << "\n";
      return false;
    }

    CMSampleTimingInfo timing{};
    timing.presentationTimeStamp = CMTimeMake(static_cast<int64_t>(packet.timestampMicros), 1000000);
    timing.duration = CMTimeMake(static_cast<int64_t>(packet.durationMicros ? packet.durationMicros : 16667), 1000000);
    timing.decodeTimeStamp = kCMTimeInvalid;

    CMSampleBufferRef sampleBuffer = nullptr;
    status = CMSampleBufferCreateReady(kCFAllocatorDefault,
                                       blockBuffer,
                                       format_,
                                       1,
                                       1,
                                       &timing,
                                       0,
                                       nullptr,
                                       &sampleBuffer);
    CFRelease(blockBuffer);
    if (status != noErr) {
      decodeErrors_.fetch_add(1, std::memory_order_relaxed);
      std::cerr << "CMSampleBufferCreateReady failed: " << osStatusString(status) << "\n";
      return false;
    }

    auto* frameMetadata = new DecodedVideoFrameMetadata{
      packet.sequence,
      packet.timestampMicros,
      packet.durationMicros ? packet.durationMicros : 16667,
      packet.hostUnixMicros,
      steadyMicros()
    };

    VTDecodeInfoFlags infoFlags = 0;
    const VTDecodeFrameFlags decodeFlags = kVTDecodeFrame_EnableAsynchronousDecompression
                                         | kVTDecodeFrame_1xRealTimePlayback;
    status = VTDecompressionSessionDecodeFrame(session_, sampleBuffer, decodeFlags, frameMetadata, &infoFlags);
    CFRelease(sampleBuffer);
    if (status != noErr) {
      delete frameMetadata;
      decodeErrors_.fetch_add(1, std::memory_order_relaxed);
      std::cerr << "VTDecompressionSessionDecodeFrame failed at packet "
                << packet.sequence << ": " << osStatusString(status) << "\n";
      return false;
    }
    submittedFrames_ += 1;
    return true;
  }

  void flush() {
    if (session_) {
      VTDecompressionSessionWaitForAsynchronousFrames(session_);
    }
  }

  std::uint64_t decodedFrames() const { return decodedFrames_.load(std::memory_order_relaxed); }
  std::uint64_t submittedFrames() const { return submittedFrames_; }
  std::uint64_t decodeErrors() const { return decodeErrors_.load(std::memory_order_relaxed); }

private:
  void resetSession() {
    if (session_) {
      VTDecompressionSessionWaitForAsynchronousFrames(session_);
      VTDecompressionSessionInvalidate(session_);
      CFRelease(session_);
      session_ = nullptr;
    }
    if (format_) {
      CFRelease(format_);
      format_ = nullptr;
    }
  }

  void ensureSession(std::uint32_t width, std::uint32_t height) {
    if (session_) return;

    if (codec_ == kSnvCodecHevc) {
      if (@available(macOS 10.13, *)) {
        const uint8_t* parameterSets[] = { vps_.data(), sps_.data(), pps_.data() };
        const size_t parameterSetSizes[] = { vps_.size(), sps_.size(), pps_.size() };
        checkStatus(CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault,
                                                                        3,
                                                                        parameterSets,
                                                                        parameterSetSizes,
                                                                        4,
                                                                        nullptr,
                                                                        &format_),
                    "CMVideoFormatDescriptionCreateFromHEVCParameterSets");
      } else {
        throw std::runtime_error("HEVC decode requires macOS 10.13 or newer.");
      }
    } else {
      const uint8_t* parameterSets[] = { sps_.data(), pps_.data() };
      const size_t parameterSetSizes[] = { sps_.size(), pps_.size() };
      checkStatus(CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,
                                                                      2,
                                                                      parameterSets,
                                                                      parameterSetSizes,
                                                                      4,
                                                                      &format_),
                  "CMVideoFormatDescriptionCreateFromH264ParameterSets");
    }

    VTDecompressionOutputCallbackRecord callback{};
    callback.decompressionOutputCallback = &VtH264Decoder::outputCallback;
    callback.decompressionOutputRefCon = this;

    NSDictionary* attributes = @{
      (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
      (id)kCVPixelBufferWidthKey: @(width),
      (id)kCVPixelBufferHeightKey: @(height)
    };

    NSDictionary* decoderSpecification = @{
      (id)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @YES
    };

    checkStatus(VTDecompressionSessionCreate(kCFAllocatorDefault,
                                             format_,
                                             (__bridge CFDictionaryRef)decoderSpecification,
                                             (__bridge CFDictionaryRef)attributes,
                                             &callback,
                                             &session_),
                "VTDecompressionSessionCreate");
    VTSessionSetProperty(session_, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
  }

  static void outputCallback(void* decompressionOutputRefCon,
                             void* sourceFrameRefCon,
                             OSStatus status,
                             VTDecodeInfoFlags infoFlags,
                             CVImageBufferRef imageBuffer,
                             CMTime presentationTimeStamp,
                             CMTime presentationDuration) {
    (void)infoFlags;
    std::unique_ptr<DecodedVideoFrameMetadata> metadata(
      static_cast<DecodedVideoFrameMetadata*>(sourceFrameRefCon));
    DecodedVideoFrameMetadata fallbackMetadata;
    if (!metadata) {
      if (CMTIME_IS_VALID(presentationTimeStamp)) {
        fallbackMetadata.timestampMicros = static_cast<std::uint64_t>(
          CMTimeGetSeconds(presentationTimeStamp) * 1000000.0);
      }
      if (CMTIME_IS_VALID(presentationDuration)) {
        fallbackMetadata.durationMicros = static_cast<std::uint64_t>(
          CMTimeGetSeconds(presentationDuration) * 1000000.0);
      }
      fallbackMetadata.decodeSubmittedAtMicros = steadyMicros();
    }
    const DecodedVideoFrameMetadata& frameMetadata = metadata ? *metadata : fallbackMetadata;
    auto* self = static_cast<VtH264Decoder*>(decompressionOutputRefCon);
    if (status == noErr && imageBuffer) {
      const std::uint64_t decodedFrame =
        self->decodedFrames_.fetch_add(1, std::memory_order_relaxed) + 1;
      if (self->frameCallback_) {
        self->frameCallback_(self->frameCallbackContext_, imageBuffer, frameMetadata);
      }
      if (decodedFrame == 1) {
        self->decodedWidth_ = static_cast<std::uint32_t>(CVPixelBufferGetWidth(imageBuffer));
        self->decodedHeight_ = static_cast<std::uint32_t>(CVPixelBufferGetHeight(imageBuffer));
      }
    } else {
      self->decodeErrors_.fetch_add(1, std::memory_order_relaxed);
    }
  }

  std::uint32_t codec_ = 0;
  std::vector<std::uint8_t> vps_;
  std::vector<std::uint8_t> sps_;
  std::vector<std::uint8_t> pps_;
  CMVideoFormatDescriptionRef format_ = nullptr;
  VTDecompressionSessionRef session_ = nullptr;
  std::uint64_t submittedFrames_ = 0;
  std::atomic<std::uint64_t> decodedFrames_{0};
  std::atomic<std::uint64_t> decodeErrors_{0};
  std::uint32_t decodedWidth_ = 0;
  std::uint32_t decodedHeight_ = 0;
  FrameCallback frameCallback_ = nullptr;
  void* frameCallbackContext_ = nullptr;
};

struct DecodeSummary {
  std::uint64_t packets = 0;
  std::uint64_t keyframes = 0;
  std::uint64_t nalUnits = 0;
  std::uint64_t skippedNoParameters = 0;
  std::uint64_t skippedEmptySamples = 0;
  std::uint64_t firstSequence = 0;
  std::uint64_t lastSequence = 0;
  bool hasFirstSequence = false;
};

struct ClientStreamStats {
  std::uint64_t windowPackets = 0;
  std::uint64_t windowDropped = 0;
  std::uint64_t totalDropped = 0;
  std::uint64_t lastSequence = 0;
  std::uint64_t lastArrivalMicros = 0;
  std::uint64_t lastMediaTimestampMicros = 0;
  bool hasLastSequence = false;
  double jitterMs = 0.0;
  double ageSumMs = 0.0;
  double ageMaxMs = 0.0;
  std::uint64_t ageSamples = 0;
  double decodeWorkSumMs = 0.0;
  double decodeWorkMaxMs = 0.0;
  std::uint64_t decodeWorkSamples = 0;
  std::uint64_t decodeWorkOverBudget = 0;
  std::uint64_t latencyDropped = 0;
  std::uint64_t totalLatencyDropped = 0;
  std::uint64_t keyframeWaitDropped = 0;
  std::uint64_t latencyKeyframeRequests = 0;
  std::uint64_t latencyKeyframeSuppressed = 0;
  double latencyLateMaxMs = 0.0;
  std::uint64_t latencyBaseMediaMicros = 0;
  std::uint64_t latencyBaseSteadyMicros = 0;
  bool hasLatencyBase = false;
  bool waitingForLatencyKeyframe = false;

  void observe(const SnvPacket& packet) {
    ++windowPackets;
    if (hasLastSequence && packet.sequence > lastSequence + 1) {
      const std::uint64_t missed = packet.sequence - lastSequence - 1;
      windowDropped += missed;
      totalDropped += missed;
      if (gLatencyPolicy.ultra) waitingForLatencyKeyframe = true;
    }
    lastSequence = packet.sequence;
    hasLastSequence = true;

    if (packet.receivedAtMicros == 0) observeArrival(packet, steadyMicros());

    if (packet.hostUnixMicros > 0) {
      const double ageMs = (static_cast<double>(unixMicros()) -
                            static_cast<double>(packet.hostUnixMicros)) / 1000.0;
      if (ageMs > -5000.0 && ageMs < 600000.0) {
        ageSumMs += ageMs;
        ageMaxMs = std::max(ageMaxMs, ageMs);
        ageSamples += 1;
      }
    }
  }

  void observeArrival(const SnvPacket& packet, std::uint64_t arrival) {
    // RFC 3550 transit variation: use sender timestamp DELTAS, not nominal FPS.
    // UDP invokes this at assembly completion, before reordering/decode waits.
    if (lastArrivalMicros > 0) {
      const double arrivalDelta = static_cast<double>(arrival) - static_cast<double>(lastArrivalMicros);
      const double mediaDelta = static_cast<double>(packet.timestampMicros) - static_cast<double>(lastMediaTimestampMicros);
      const double sampleJitter = std::abs(arrivalDelta - mediaDelta) / 1000.0;
      jitterMs += (sampleJitter - jitterMs) / 16.0;
      gLiveLatency.jitter = jitterMs;
    }
    lastArrivalMicros = arrival;
    lastMediaTimestampMicros = packet.timestampMicros;
  }

  void observeDecodeWork(std::uint64_t durationMicros, std::uint64_t workMicros) {
    const double workMs = static_cast<double>(workMicros) / 1000.0;
    decodeWorkSumMs += workMs;
    decodeWorkMaxMs = std::max(decodeWorkMaxMs, workMs);
    decodeWorkSamples += 1;

    const std::uint64_t budgetMicros = std::clamp<std::uint64_t>(
      durationMicros > 0 ? durationMicros : 16667,
      4000,
      50000);
    if (workMicros > budgetMicros) {
      decodeWorkOverBudget += 1;
    }
  }

  void observeLatencyKeyframeRequest(bool sent, bool suppressed) {
    if (sent) {
      latencyKeyframeRequests += 1;
    } else if (suppressed) {
      latencyKeyframeSuppressed += 1;
    }
  }

  bool shouldDropBeforeDecode(const SnvPacket& packet, std::string& reason,
                             std::uint64_t now = steadyMicros()) {
    const bool keyframe = (packet.flags & 1u) != 0;
    const std::uint64_t durationMicros = std::clamp<std::uint64_t>(
      packet.durationMicros > 0 ? packet.durationMicros : 16667,
      4000,
      50000);
    const std::uint64_t maxLateMicros = gLatencyPolicy.ultra ? 15000 : std::clamp<std::uint64_t>(
      durationMicros * 7,
      70000,
      180000);

    if (gLatencyPolicy.ultra && waitingForLatencyKeyframe && !keyframe) {
      ++keyframeWaitDropped;
      reason = "waiting-for-keyframe";
      return true;
    }
    if (!hasLatencyBase || packet.timestampMicros == 0 ||
        packet.timestampMicros + maxLateMicros < latencyBaseMediaMicros ||
        keyframe) {
      hasLatencyBase = packet.timestampMicros > 0;
      latencyBaseMediaMicros = packet.timestampMicros;
      latencyBaseSteadyMicros = now;
      if (keyframe) {
        waitingForLatencyKeyframe = false;
      }
      return false;
    }

    if (waitingForLatencyKeyframe) {
      latencyDropped += 1;
      totalLatencyDropped += 1;
      keyframeWaitDropped += 1;
      reason = "await-keyframe";
      return true;
    }

    if (packet.timestampMicros < latencyBaseMediaMicros) {
      return false;
    }
    const std::uint64_t expectedSteadyMicros =
      latencyBaseSteadyMicros + (packet.timestampMicros - latencyBaseMediaMicros);
    if (now <= expectedSteadyMicros + maxLateMicros) {
      return false;
    }

    const double lateMs = static_cast<double>(now - expectedSteadyMicros) / 1000.0;
    latencyLateMaxMs = std::max(latencyLateMaxMs, lateMs);
    if (gLatencyPolicy.ultra) {
      // Arrival jitter is not a lost reference. Discarding an intact P-frame
      // here stalled all subsequent frames until an IDR, repeatedly on Wi-Fi.
      // Decode the intact chain and let the newest-frame renderer discard old
      // decoded images. Actual sequence gaps still gate decoding above.
      latencyBaseMediaMicros = packet.timestampMicros;
      latencyBaseSteadyMicros = now;
      return false;
    }
    latencyDropped += 1;
    totalLatencyDropped += 1;
    waitingForLatencyKeyframe = true;
    reason = "late";
    return true;
  }

  void resetWindow() {
    windowPackets = 0;
    windowDropped = 0;
    ageSumMs = 0.0;
    ageMaxMs = 0.0;
    ageSamples = 0;
    decodeWorkSumMs = 0.0;
    decodeWorkMaxMs = 0.0;
    decodeWorkSamples = 0;
    decodeWorkOverBudget = 0;
    latencyDropped = 0;
    keyframeWaitDropped = 0;
    latencyKeyframeRequests = 0;
    latencyKeyframeSuppressed = 0;
    latencyLateMaxMs = 0.0;
  }

  void resetSequencing() {
    windowPackets = 0;
    windowDropped = 0;
    lastSequence = 0;
    lastArrivalMicros = 0;
    lastMediaTimestampMicros = 0;
    gLiveLatency.jitter = -1;
    hasLastSequence = false;
    jitterMs = 0.0;
    ageSumMs = 0.0;
    ageMaxMs = 0.0;
    ageSamples = 0;
    decodeWorkSumMs = 0.0;
    decodeWorkMaxMs = 0.0;
    decodeWorkSamples = 0;
    decodeWorkOverBudget = 0;
    latencyDropped = 0;
    totalLatencyDropped = 0;
    keyframeWaitDropped = 0;
    latencyKeyframeRequests = 0;
    latencyKeyframeSuppressed = 0;
    latencyLateMaxMs = 0.0;
    latencyBaseMediaMicros = 0;
    latencyBaseSteadyMicros = 0;
    hasLatencyBase = false;
    waitingForLatencyKeyframe = false;
  }
};

void recordSkippedSnvPacket(DecodeSummary& summary, const SnvPacket& packet) {
  if (!summary.hasFirstSequence) {
    summary.firstSequence = packet.sequence;
    summary.hasFirstSequence = true;
  }
  summary.lastSequence = packet.sequence;
  summary.packets += 1;
}

void processSnvPacket(VtH264Decoder& decoder, DecodeSummary& summary, const SnvPacket& packet) {
  if (packet.codec != kSnvCodecH264 && packet.codec != kSnvCodecHevc) {
    throw std::runtime_error("Only H.264 and H.265/HEVC SNV1 codec packets are supported.");
  }
  if (packet.packetFormat != 1) {
    throw std::runtime_error("Unsupported SNV1 compressed packet format.");
  }
  if (packet.width == 0 || packet.height == 0 ||
      packet.width > 7680 || packet.height > 4320) {
    throw std::runtime_error("SNV1 frame dimensions are outside decoder limits.");
  }
  if (packet.durationMicros > 1000000) {
    throw std::runtime_error("SNV1 frame duration is outside decoder limits.");
  }
  if ((packet.flags & ~3u) != 0) {
    throw std::runtime_error("SNV1 packet contains unsupported flags.");
  }
  if (packet.payload.size() > kMaxSnvPayloadBytes) {
    throw std::runtime_error("SNV1 packet payload exceeds the decoder limit.");
  }
  if (!summary.hasFirstSequence) {
    summary.firstSequence = packet.sequence;
    summary.hasFirstSequence = true;
  }
  summary.lastSequence = packet.sequence;
  summary.packets += 1;
  if (packet.flags & 1) ++summary.keyframes;

  const auto nals = parseNalUnits(packet.payload, packet.codec);
  summary.nalUnits += nals.size();
  decoder.observeParameterSets(packet.codec, nals);
  if (!decoder.ready()) {
    ++summary.skippedNoParameters;
    return;
  }

  const auto sample = buildAvccSample(nals, packet.codec);
  if (sample.empty()) {
    ++summary.skippedEmptySamples;
    return;
  }
  decoder.decode(packet, sample);
}

void printDecodeSummary(const std::string& label,
                        const DecodeSummary& summary,
                        const VtH264Decoder& decoder) {
  std::cout << "{\n"
            << "  \"source\": \"" << jsonEscape(label.c_str()) << "\",\n"
            << "  \"packets\": " << summary.packets << ",\n"
            << "  \"keyframes\": " << summary.keyframes << ",\n"
            << "  \"nalUnits\": " << summary.nalUnits << ",\n"
            << "  \"submittedFrames\": " << decoder.submittedFrames() << ",\n"
            << "  \"decodedFrames\": " << decoder.decodedFrames() << ",\n"
            << "  \"decodeErrors\": " << decoder.decodeErrors() << ",\n"
            << "  \"skippedNoParameters\": " << summary.skippedNoParameters << ",\n"
            << "  \"skippedEmptySamples\": " << summary.skippedEmptySamples << ",\n"
            << "  \"firstSequence\": " << summary.firstSequence << ",\n"
            << "  \"lastSequence\": " << summary.lastSequence << "\n"
            << "}\n";
}

void maybeRequestDecoderRecoveryKeyframe(const char* transport,
                                          const DecodeSummary& summary,
                                          const VtH264Decoder& decoder,
                                          std::uint64_t& lastNoParameterSkipped,
                                          std::uint64_t& lastEmptySampleSkipped) {
  const std::uint64_t noParameterDelta = summary.skippedNoParameters >= lastNoParameterSkipped
    ? summary.skippedNoParameters - lastNoParameterSkipped
    : summary.skippedNoParameters;
  const std::uint64_t emptySampleDelta = summary.skippedEmptySamples >= lastEmptySampleSkipped
    ? summary.skippedEmptySamples - lastEmptySampleSkipped
    : summary.skippedEmptySamples;
  if (noParameterDelta == 0 && emptySampleDelta == 0) return;

  const bool missingParameters = noParameterDelta > 0;
  const char* reason = missingParameters ? "await-parameter-sets" : "empty-video-sample";
  const std::uint64_t dropped = missingParameters ? noParameterDelta : emptySampleDelta;
  const bool sent = sendKeyframeRequest(reason,
                                        summary.lastSequence,
                                        dropped,
                                        decoder.decodeErrors(),
                                        std::chrono::milliseconds(250));
  if (sent) {
    std::cout << "SNV1_DECODER_RECOVERY transport=" << (transport ? transport : "unknown")
              << " reason=" << reason
              << " skippedNoParameters=" << summary.skippedNoParameters
              << " skippedEmptySamples=" << summary.skippedEmptySamples
              << " decoded=" << decoder.decodedFrames()
              << "\n";
    lastNoParameterSkipped = summary.skippedNoParameters;
    lastEmptySampleSkipped = summary.skippedEmptySamples;
  }
}

int decodeSnvFile(const std::string& file, std::uint64_t maxPackets) {
  @autoreleasepool {
    const auto packets = readSnvPackets(file, maxPackets);
    VtH264Decoder decoder;
    DecodeSummary summary;

    for (const auto& packet : packets) {
      processSnvPacket(decoder, summary, packet);
    }

    decoder.flush();
    printDecodeSummary(file, summary, decoder);

    if (decoder.decodedFrames() == 0) {
      std::cerr << "No frames decoded. The SNV file may not contain SPS/PPS in H.264 Annex B or AVCC form yet.\n";
      return 2;
    }
  }
  return 0;
}

bool readExactFd(int fd, void* target, std::size_t size) {
  auto* cursor = static_cast<std::uint8_t*>(target);
  std::size_t remaining = size;
  while (remaining > 0) {
    const ssize_t received = recv(fd, cursor, remaining, 0);
    if (received == 0) return false;
    if (received < 0) {
      if (errno == EINTR) continue;
      throw std::runtime_error("Socket receive failed.");
    }
    cursor += received;
    remaining -= static_cast<std::size_t>(received);
  }
  return true;
}

bool readControlPayloadFromFd(int fd, std::string& payload) {
  std::array<std::uint8_t, 12> header{};
  if (!readExactFd(fd, header.data(), header.size())) return false;
  if (std::memcmp(header.data(), "SNI1", 4) != 0) {
    throw std::runtime_error("Invalid SNI1 control magic from host.");
  }

  const std::uint32_t headerSize = readLe32Raw(header.data() + 4);
  const std::uint32_t payloadSize = readLe32Raw(header.data() + 8);
  if (headerSize < header.size() || headerSize > kMaxControlHeaderBytes) {
    throw std::runtime_error("Invalid SNI1 control header size from host.");
  }
  if (payloadSize > kMaxControlPayloadBytes) {
    throw std::runtime_error("SNI1 control payload too large from host.");
  }
  if (headerSize > header.size()) {
    std::vector<std::uint8_t> extra(headerSize - header.size());
    if (!readExactFd(fd, extra.data(), extra.size())) return false;
  }

  payload.assign(payloadSize, '\0');
  if (!payload.empty() && !readExactFd(fd, payload.data(), payload.size())) return false;
  return true;
}

bool readSnvPacketFromFd(int fd, SnvPacket& packet) {
  std::array<std::uint8_t, 52> header{};
  if (!readExactFd(fd, header.data(), header.size())) {
    return false;
  }
  if (std::memcmp(header.data(), "SNV1", 4) != 0) {
    throw std::runtime_error("Invalid SNV1 magic from TCP stream.");
  }

  const std::uint32_t headerSize = readLe32Raw(header.data() + 4);
  if (headerSize < header.size() || headerSize > kMaxSnvHeaderBytes) {
    throw std::runtime_error("Invalid SNV1 header size from TCP stream.");
  }
  packet = parseSnvHeader(header.data(), header.size());

  if (headerSize > header.size()) {
    std::vector<std::uint8_t> extraHeader(headerSize - header.size());
    if (!readExactFd(fd, extraHeader.data(), extraHeader.size())) {
      throw std::runtime_error("TCP stream ended inside SNV1 extended header.");
    }
    if (extraHeader.size() >= 8) {
      packet.hostUnixMicros = readLe64Raw(extraHeader.data());
    }
  }

  const std::uint32_t payloadSize = readLe32Raw(header.data() + 48);
  if (payloadSize > kMaxSnvPayloadBytes) {
    throw std::runtime_error("SNV1 payload too large from TCP stream.");
  }
  packet.payload.resize(payloadSize);
  if (payloadSize > 0 && !readExactFd(fd, packet.payload.data(), packet.payload.size())) {
    throw std::runtime_error("TCP stream ended inside SNV1 payload.");
  }
  return true;
}

struct UdpVideoStats {
  std::uint64_t deliveredBytes = 0;
  std::uint64_t datagrams = 0;
  std::uint64_t fragments = 0;
  std::uint64_t retransmitFragments = 0;
  std::uint64_t completedPackets = 0;
  std::uint64_t retransmitCompletedPackets = 0;
  std::uint64_t droppedAssemblies = 0;
  std::uint64_t malformedDatagrams = 0;
  std::uint64_t authDatagrams = 0;
  std::uint64_t authRejectedDatagrams = 0;
  std::uint64_t replayRejectedDatagrams = 0;
  std::uint64_t peerRejectedDatagrams = 0;
  std::uint64_t rekeyGraceDatagrams = 0;
  std::uint64_t rekeyGraceCompletedPackets = 0;
  std::uint64_t epochResetAssemblies = 0;
  std::uint64_t duplicateFragments = 0;
  std::uint64_t completedDuplicateFragments = 0;
  std::uint64_t staleVideoFragments = 0;
  std::vector<std::uint64_t> nackPacketIds;
  std::vector<std::uint64_t> newNackPacketIds;
};

struct UdpAssemblyKey {
  std::uint64_t mediaEpoch = 0;
  std::uint64_t packetId = 0;

  bool operator<(const UdpAssemblyKey& other) const {
    if (mediaEpoch != other.mediaEpoch) return mediaEpoch < other.mediaEpoch;
    return packetId < other.packetId;
  }
};

struct UdpPacketAssembly {
  std::vector<std::uint8_t> data;
  std::vector<std::uint8_t> received;
  std::chrono::steady_clock::time_point createdAt;
  std::chrono::steady_clock::time_point lastFragmentAt;
  std::uint32_t receivedBytes = 0;
  std::uint16_t receivedFragments = 0;
  std::uint16_t fragmentCount = 0;
  std::uint16_t highestFragment = 0;
  std::uint64_t mediaEpoch = 0;
  bool rekeyGrace = false;
  bool hadRetransmit = false;
  bool lastFragmentSeen = false;
  bool nackNotified = false;
  std::chrono::steady_clock::time_point gapDetectedAt{};
  bool repairDue(std::chrono::steady_clock::time_point now,bool laterFrame) {
    // An interior hole is observable before the frame's tail or its successor
    // arrives. Tail loss is observable after the sender's <=5ms Ultra burst
    // stops. Do not wait an entire RTT-sized jitter hold before starting NACK.
    const bool gap=receivedFragments<static_cast<unsigned>(highestFragment)+1;
    const bool stalled=now-lastFragmentAt>=std::chrono::milliseconds(6);
    if(!laterFrame && !gap && !stalled) { gapDetectedAt={}; return false; }
    if(gapDetectedAt.time_since_epoch().count()==0) gapDetectedAt=now;
    return !nackNotified && now-gapDetectedAt>=std::chrono::milliseconds(3);
  }
};

class UdpVideoReassembler {
public:
  std::vector<sanser::video::FragmentRange> missingRanges(
      const std::vector<std::uint64_t>& packetIds) const {
    std::vector<sanser::video::FragmentRange> ranges;
    for (const auto id : packetIds) {
      // Newest epoch wins if the short rekey grace still contains this ID.
      for (auto it = assemblies_.rbegin(); it != assemblies_.rend(); ++it) {
        if (it->first.packetId != id) continue;
        const auto& assembly = it->second;
        const auto high = highestPacketIdByEpoch_.find(it->first.mediaEpoch);
        const bool later = high != highestPacketIdByEpoch_.end() && high->second > id;
        const bool inFlight = !later && !assembly.lastFragmentSeen &&
          std::chrono::steady_clock::now() - assembly.lastFragmentAt < std::chrono::milliseconds(6);
        const auto count = inFlight ? std::min(assembly.received.size(),
          static_cast<std::size_t>(assembly.highestFragment) + 1) : assembly.received.size();
        sanser::video::appendMissingRanges(id, std::span(assembly.received).first(count), ranges);
        break;
      }
    }
    return ranges;
  }
  void resetForMediaGeneration(std::uint64_t generation, UdpVideoStats& stats) {
    observeMediaGeneration(generation, stats);
  }
  std::size_t incompletePackets() const { return assemblies_.size(); }
  std::uint64_t missingFragments() const {
    std::uint64_t missing = 0;
    for (const auto& [key, assembly] : assemblies_) {
      missing += assembly.fragmentCount - assembly.receivedFragments;
    }
    return missing;
  }
  // A later frame or the final fragment proves a potential hole. Allow 3 ms
  // for reordering, then request repair while retaining the partial assembly.
  void pollRepairs(UdpVideoStats& stats,
                   std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now()) {
    prune(stats, now);
    for (auto& [key, assembly] : assemblies_) {
      const auto highest = highestPacketIdByEpoch_.find(key.mediaEpoch);
      const bool laterFrame = highest != highestPacketIdByEpoch_.end() && highest->second > key.packetId;
      if (assembly.repairDue(now,laterFrame)) {
        recordNackPacket(stats, key.packetId);
        assembly.nackNotified = true;
      }
    }
  }

  bool push(std::span<std::uint8_t> datagram,
            std::vector<std::uint8_t>& packetBytes,
            UdpVideoStats& stats,
            std::uint64_t& completedPacketId,
            std::uint64_t& completedMediaEpoch,
            bool& completedRekeyGrace,
            const UdpEndpoint& peerAddress,
            UdpPeerLock& peerLock) {
    completedPacketId = 0;
    completedMediaEpoch = 0;
    completedRekeyGrace = false;
    const std::uint64_t mediaGeneration = gMediaPeerGeneration.load(std::memory_order_relaxed);
    peerLock.observeGeneration(mediaGeneration);
    observeMediaGeneration(mediaGeneration, stats);
    if (peerLock.isLocked() && !peerLock.acceptKnownPeer(peerAddress)) {
      stats.peerRejectedDatagrams += 1;
      return false;
    }
    stats.datagrams += 1;
    if (datagram.size() < sizeof(UdpVideoFragmentHeader)) {
      stats.malformedDatagrams += 1;
      return false;
    }

    UdpVideoFragmentHeader header{};
    UdpVideoAuthenticatedFragmentHeader authenticatedHeader{};
    ResolvedMediaCrypto videoCrypto;
    std::uint64_t fragmentMediaEpoch = 0;
    bool authenticatedVideo = false;
    if (std::memcmp(datagram.data(), "SNU2", 4) == 0) {
      if (datagram.size() < sizeof(UdpVideoAuthenticatedFragmentHeader)) {
        stats.malformedDatagrams += 1;
        return false;
      }
      std::memcpy(&authenticatedHeader, datagram.data(), sizeof(authenticatedHeader));
      fragmentMediaEpoch = authenticatedHeader.authEpoch;
      videoCrypto = resolveMediaCryptoForEpoch(authenticatedHeader.authEpoch, true);
      if (!videoCrypto.enabled) {
        stats.authRejectedDatagrams += 1;
        return false;
      }
      if (!verifyUdpDatagramMac(videoCrypto.authKey,
                                "video",
                                datagram,
                                offsetof(UdpVideoAuthenticatedFragmentHeader, authTag))) {
        stats.authRejectedDatagrams += 1;
        return false;
      }
      authenticatedVideo = true;
      std::memcpy(header.magic, "SNU1", 4);
      header.headerSize = authenticatedHeader.headerSize;
      header.fragmentCount = authenticatedHeader.fragmentCount;
      header.fragmentIndex = authenticatedHeader.fragmentIndex;
      header.flags = authenticatedHeader.flags;
      header.packetId = authenticatedHeader.packetId;
      header.packetSize = authenticatedHeader.packetSize;
      header.fragmentOffset = authenticatedHeader.fragmentOffset;
      header.payloadSize = authenticatedHeader.payloadSize;
      stats.authDatagrams += 1;
      if (videoCrypto.rekeyGrace) {
        stats.rekeyGraceDatagrams += 1;
      }
    } else if (std::memcmp(datagram.data(), "SNU1", 4) == 0) {
      if (!gExpectedSessionToken.empty()) {
        stats.authRejectedDatagrams += 1;
        return false;
      }
      std::memcpy(&header, datagram.data(), sizeof(header));
      fragmentMediaEpoch = 0;
    } else {
      stats.malformedDatagrams += 1;
      return false;
    }

    const std::size_t minimumHeaderBytes = authenticatedVideo
      ? sizeof(UdpVideoAuthenticatedFragmentHeader)
      : sizeof(UdpVideoFragmentHeader);
    const std::uint64_t maxBytesForFragmentCount =
      static_cast<std::uint64_t>(header.fragmentCount) *
      static_cast<std::uint64_t>(kMaxUdpVideoDatagramBytes - minimumHeaderBytes);
    if (std::memcmp(header.magic, "SNU1", 4) != 0 ||
        header.headerSize < minimumHeaderBytes ||
        header.headerSize > datagram.size() ||
        header.fragmentCount == 0 ||
        header.fragmentCount > kMaxUdpVideoFragments ||
        header.fragmentIndex >= header.fragmentCount ||
        header.packetSize == 0 ||
        header.packetSize > kMaxUdpVideoPacketBytes ||
        header.packetSize < header.fragmentCount ||
        header.packetSize > maxBytesForFragmentCount ||
        header.payloadSize == 0 ||
        static_cast<std::size_t>(header.headerSize) + header.payloadSize > datagram.size() ||
        static_cast<std::uint64_t>(header.fragmentOffset) + header.payloadSize > header.packetSize) {
      stats.malformedDatagrams += 1;
      return false;
    }
    if (!peerLock.lockOrAccept(peerAddress)) {
      stats.peerRejectedDatagrams += 1;
      return false;
    }
    if (authenticatedVideo) {
      MediaReplayWindow& replayWindow = videoCrypto.rekeyGrace
        ? gPreviousVideoMediaReplay
        : gVideoMediaReplay;
      if (!replayWindow.accept(authenticatedHeader.authEpoch, authenticatedHeader.authSeq)) {
        stats.replayRejectedDatagrams += 1;
        return false;
      }
      chacha20Xor(datagram.data() + header.headerSize,
                  header.payloadSize,
                  videoCrypto.cryptoKey,
                  "video",
                  authenticatedHeader.authSeq);
    }

    // A whole-frame repair can finish a partial frame before its remaining
    // retransmitted fragments arrive. Authenticate/replay-check first, then
    // retire those fragments instead of allocating a phantom assembly or
    // emitting the same complete frame into arrival timing a second time.
    const UdpAssemblyKey assemblyKey{fragmentMediaEpoch, header.packetId};
    if(retireCompletedFragment(assemblyKey,stats)) return false;
    prune(stats);
    auto highestIt = highestPacketIdByEpoch_.find(fragmentMediaEpoch);
    const bool hasHighestPacketId = highestIt != highestPacketIdByEpoch_.end();
    const std::uint64_t highestPacketId = hasHighestPacketId ? highestIt->second : 0;
    if (hasHighestPacketId && header.packetId > highestPacketId + 1) {
      for (std::uint64_t missing = highestPacketId + 1;
           missing < header.packetId && missing - highestPacketId <= 256;
           ++missing) {
        recordNackPacket(stats, missing);
      }
    }
    if (!hasHighestPacketId || header.packetId > highestPacketId) {
      highestPacketIdByEpoch_[fragmentMediaEpoch] = header.packetId;
    }
    stats.fragments += 1;
    if (header.flags & 4u) {
      stats.retransmitFragments += 1;
    }
    const auto existingAssembly = assemblies_.find(assemblyKey);
    const bool needsAllocation = existingAssembly == assemblies_.end() ||
      existingAssembly->second.data.size() != header.packetSize ||
      existingAssembly->second.fragmentCount != header.fragmentCount;
    if (needsAllocation) {
      std::uint64_t allocatedBytes = header.packetSize;
      for (const auto& entry : assemblies_) {
        if (!(entry.first.mediaEpoch == assemblyKey.mediaEpoch &&
              entry.first.packetId == assemblyKey.packetId)) {
          allocatedBytes += entry.second.data.size();
        }
      }
      if (allocatedBytes > kMaxUdpVideoAssemblyBytes) {
        stats.malformedDatagrams += 1;
        return false;
      }
    }
    auto& assembly = assemblies_[assemblyKey];
    if (assembly.data.empty() ||
        assembly.data.size() != header.packetSize ||
        assembly.fragmentCount != header.fragmentCount) {
      if (!assembly.data.empty()) {
        stats.droppedAssemblies += 1;
        recordNackPacket(stats, header.packetId);
      }
      assembly.data.assign(header.packetSize, 0);
      assembly.received.assign(header.fragmentCount, 0);
      assembly.createdAt = std::chrono::steady_clock::now();
      assembly.receivedBytes = 0;
      assembly.receivedFragments = 0;
      assembly.highestFragment = 0;
      assembly.fragmentCount = header.fragmentCount;
      assembly.mediaEpoch = fragmentMediaEpoch;
      assembly.rekeyGrace = authenticatedVideo && videoCrypto.rekeyGrace;
      assembly.hadRetransmit = false;
      assembly.lastFragmentSeen = false;
      assembly.nackNotified = false;
      assembly.gapDetectedAt = {};
    }
    if (header.flags & 4u) {
      assembly.hadRetransmit = true;
    }

    if (assembly.received[header.fragmentIndex]) {
      stats.duplicateFragments += 1;
      return false;
    }

    stats.deliveredBytes += header.payloadSize;
    const auto* payload = datagram.data() + header.headerSize;
    std::memcpy(assembly.data.data() + header.fragmentOffset, payload, header.payloadSize);
    assembly.received[header.fragmentIndex] = 1;
    assembly.receivedBytes += header.payloadSize;
    assembly.receivedFragments += 1;
    assembly.highestFragment = std::max(assembly.highestFragment,header.fragmentIndex);
    assembly.lastFragmentAt = std::chrono::steady_clock::now();
    if (header.fragmentIndex + 1 == header.fragmentCount) assembly.lastFragmentSeen = true;

    if (assembly.receivedFragments == assembly.fragmentCount &&
        assembly.receivedBytes == assembly.data.size()) {
      packetBytes = std::move(assembly.data);
      if (assembly.hadRetransmit) {
        stats.retransmitCompletedPackets += 1;
      }
      completedPacketId = header.packetId;
      completedMediaEpoch = assembly.mediaEpoch;
      completedRekeyGrace = assembly.rekeyGrace;
      if (completedRekeyGrace) {
        stats.rekeyGraceCompletedPackets += 1;
      }
      rememberCompleted(assemblyKey);
      assemblies_.erase(assemblyKey);
      stats.completedPackets += 1;
      return true;
    }

    if (assemblies_.size() > 256) {
      recordNackPacket(stats, assemblies_.begin()->first.packetId);
      assemblies_.erase(assemblies_.begin());
      stats.droppedAssemblies += 1;
    }
    return false;
  }

private:
  struct CompletionWindow {
    static constexpr std::size_t capacity=512;
    std::array<std::uint64_t,capacity> packetIds{};
    std::uint64_t highest=0;
  };
  bool retireCompletedFragment(const UdpAssemblyKey& key,UdpVideoStats& stats) const {
    if(!key.packetId) return false;
    const auto found=completed_.find(key.mediaEpoch);
    if(found==completed_.end()) return false;
    const auto& window=found->second;
    if(window.highest>=CompletionWindow::capacity && key.packetId<=window.highest-CompletionWindow::capacity) {
      ++stats.staleVideoFragments;return true;
    }
    if(window.packetIds[key.packetId%CompletionWindow::capacity]==key.packetId) {
      ++stats.duplicateFragments;++stats.completedDuplicateFragments;return true;
    }
    return false;
  }
  void rememberCompleted(const UdpAssemblyKey& key) {
    if(!key.packetId) return;
    auto& window=completed_[key.mediaEpoch];
    window.highest=std::max(window.highest,key.packetId);
    window.packetIds[key.packetId%CompletionWindow::capacity]=key.packetId;
    // Current/previous authenticated epoch only; old key slots already have
    // their own short cryptographic grace deadline. No unbounded history.
    while(completed_.size()>2) completed_.erase(completed_.begin());
  }
  void observeMediaGeneration(std::uint64_t generation, UdpVideoStats& stats) {
    if (!hasMediaGeneration_) {
      mediaGeneration_ = generation;
      hasMediaGeneration_ = true;
      return;
    }
    if (generation == mediaGeneration_) return;

    const std::size_t dropped = assemblies_.size();
    if (dropped > 0) {
      stats.epochResetAssemblies += dropped;
      stats.droppedAssemblies += dropped;
    }
    assemblies_.clear();
    completed_.clear();
    highestPacketIdByEpoch_.clear();
    stats.newNackPacketIds.clear();
    stats.nackPacketIds.clear();
    std::cout << "SNU1_EPOCH_RESET generation=" << mediaGeneration_
              << " nextGeneration=" << generation
              << " droppedAssemblies=" << dropped
              << "\n";
    mediaGeneration_ = generation;
  }

  void recordNackPacket(UdpVideoStats& stats, std::uint64_t packetId) {
    if (packetId == 0) return;
    if (stats.nackPacketIds.size() < 128 &&
        std::find(stats.nackPacketIds.begin(), stats.nackPacketIds.end(), packetId) == stats.nackPacketIds.end()) {
      stats.nackPacketIds.push_back(packetId);
    }
    if (stats.newNackPacketIds.size() >= 128) {
      return;
    }
    if (std::find(stats.newNackPacketIds.begin(), stats.newNackPacketIds.end(), packetId) != stats.newNackPacketIds.end()) {
      return;
    }
    stats.newNackPacketIds.push_back(packetId);
  }

  void prune(UdpVideoStats& stats,
             std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now()) {
    for (auto it = assemblies_.begin(); it != assemblies_.end();) {
      if (now - it->second.createdAt > std::chrono::milliseconds(gLatencyPolicy.ultra ? 80 : 850)) {
        recordNackPacket(stats, it->first.packetId);
        it = assemblies_.erase(it);
        stats.droppedAssemblies += 1;
      } else {
        ++it;
      }
    }
  }

  std::map<UdpAssemblyKey, UdpPacketAssembly> assemblies_;
  std::map<std::uint64_t,CompletionWindow> completed_;
  std::map<std::uint64_t, std::uint64_t> highestPacketIdByEpoch_;
  std::uint64_t mediaGeneration_ = 0;
  bool hasMediaGeneration_ = false;
};

struct UdpVideoNackWindowStats {
  std::uint64_t sentBatches = 0;
  std::uint64_t sentPackets = 0;
  std::uint64_t recoveredPackets = 0;
  std::uint64_t timedOutPackets = 0;
};

class UdpVideoNackController {
public:
  bool resetForMediaGeneration(std::uint64_t generation) {
    if (!hasMediaGeneration_) {
      mediaGeneration_ = generation;
      hasMediaGeneration_ = true;
      return false;
    }
    if (generation == mediaGeneration_) return false;

    const std::size_t dropped = pending_.size();
    pending_.clear();
    std::cout << "SNU1_NACK_RESET generation=" << mediaGeneration_
              << " nextGeneration=" << generation
              << " droppedPending=" << dropped
              << "\n";
    mediaGeneration_ = generation;
    return true;
  }

  void observeMissing(const std::vector<std::uint64_t>& packetIds) {
    if (packetIds.empty()) return;
    const auto now = std::chrono::steady_clock::now();
    for (std::uint64_t packetId : packetIds) {
      if (packetId == 0 || pending_.find(packetId) != pending_.end()) continue;
      if (pending_.size() >= maxPendingPackets_) {
        pending_.erase(pending_.begin());
        windowTimedOutPackets_ += 1;
      }
      pending_.emplace(packetId, MissingPacket{now, {}, 0});
    }
  }

  void markRecovered(std::uint64_t packetId) {
    if (packetId == 0) return;
    const auto erased = pending_.erase(packetId);
    if (erased > 0) {
      windowRecoveredPackets_ += 1;
    }
  }

  bool maybeSend(const std::string& reason, const UdpVideoReassembler& reassembler) {
    if (pending_.empty()) return false;
    const auto now = std::chrono::steady_clock::now();
    std::vector<std::uint64_t> packetIds;
    for (const auto& item : pending_) {
      const MissingPacket& missing = item.second;
      const bool neverSent = missing.sendCount == 0;
      const bool retryDue = missing.sendCount < maxRetries_ &&
        now - missing.lastSentAt >= std::chrono::milliseconds(gLatencyPolicy.ultra ? 20 : 55);
      if ((neverSent || retryDue) && now - missing.firstSeenAt < std::chrono::milliseconds(gLatencyPolicy.repairDeadlineMs())) {
        packetIds.push_back(item.first);
        if (packetIds.size() >= maxBatchPackets_) break;
      }
    }
    if (packetIds.empty()) return false;
    if (!sendVideoNackRequest(reason, packetIds, reassembler.missingRanges(packetIds))) return false;

    const auto sentAt = std::chrono::steady_clock::now();
    for (std::uint64_t packetId : packetIds) {
      auto found = pending_.find(packetId);
      if (found == pending_.end()) continue;
      found->second.lastSentAt = sentAt;
      found->second.sendCount += 1;
    }
    windowSentBatches_ += 1;
    windowSentPackets_ += packetIds.size();
    return true;
  }

  bool maybeRequestKeyframe(std::uint64_t videoSequence,
                            std::uint64_t decodeErrors) {
    if (pending_.empty()) return false;
    const auto now = std::chrono::steady_clock::now();
    bool needsKeyframe = pending_.size() >= maxPendingPackets_;
    for (const auto& item : pending_) {
      const MissingPacket& missing = item.second;
      if ((gLatencyPolicy.ultra && now - missing.firstSeenAt >= std::chrono::milliseconds(gLatencyPolicy.repairDeadlineMs())) ||
          (missing.sendCount >= maxRetries_ &&
           now - missing.firstSeenAt >= std::chrono::milliseconds(450)) ||
          now - missing.firstSeenAt >= std::chrono::milliseconds(1100)) {
        needsKeyframe = true;
        break;
      }
    }
    if (!needsKeyframe) return false;

    const std::uint64_t missingPackets = pending_.size();
    const bool sent = sendKeyframeRequest("udp-nack-timeout",
                                          videoSequence,
                                          missingPackets,
                                          decodeErrors);
    if (sent) {
      windowTimedOutPackets_ += missingPackets;
      pending_.clear();
    }
    return sent;
  }

  std::size_t pendingCount() const {
    return pending_.size();
  }

  UdpVideoNackWindowStats takeWindowStats() {
    UdpVideoNackWindowStats stats;
    stats.sentBatches = windowSentBatches_;
    stats.sentPackets = windowSentPackets_;
    stats.recoveredPackets = windowRecoveredPackets_;
    stats.timedOutPackets = windowTimedOutPackets_;
    windowSentBatches_ = 0;
    windowSentPackets_ = 0;
    windowRecoveredPackets_ = 0;
    windowTimedOutPackets_ = 0;
    return stats;
  }

private:
  struct MissingPacket {
    std::chrono::steady_clock::time_point firstSeenAt;
    std::chrono::steady_clock::time_point lastSentAt;
    std::uint32_t sendCount = 0;
  };

  std::map<std::uint64_t, MissingPacket> pending_;
  std::uint64_t windowSentBatches_ = 0;
  std::uint64_t windowSentPackets_ = 0;
  std::uint64_t windowRecoveredPackets_ = 0;
  std::uint64_t windowTimedOutPackets_ = 0;
  std::uint64_t mediaGeneration_ = 0;
  bool hasMediaGeneration_ = false;
  static constexpr std::size_t maxPendingPackets_ = 256;
  static constexpr std::size_t maxBatchPackets_ = sanser::video::maxNackPackets;
  static constexpr std::uint32_t maxRetries_ = 4;
};

struct UdpVideoJitterWindowStats {
  std::uint64_t releasedPackets = 0;
  std::uint64_t heldTicks = 0;
  std::uint64_t skippedSequences = 0;
  std::uint64_t lateDrops = 0;
  std::uint64_t duplicateDrops = 0;
  std::uint64_t keyframeResets = 0;
  std::uint64_t generationResets = 0;
  std::uint64_t epochStaleDrops = 0;
  std::uint64_t epochGraceReleases = 0;
};

class UdpVideoPacketJitterBuffer {
public:
  bool resetForMediaGeneration(std::uint64_t generation) {
    if (!hasMediaGeneration_) {
      mediaGeneration_ = generation;
      hasMediaGeneration_ = true;
      return false;
    }
    if (generation == mediaGeneration_) return false;

    const std::size_t dropped = packets_.size();
    packets_.clear();
    nextSequence_ = 0;
    hasNextSequence_ = false;
    activeMediaEpoch_ = 0;
    hasActiveMediaEpoch_ = false;
    windowGenerationResets_ += 1;
    std::cout << "SNU1_JITTER_RESET reason=media-generation"
              << " generation=" << mediaGeneration_
              << " nextGeneration=" << generation
              << " droppedPackets=" << dropped
              << "\n";
    mediaGeneration_ = generation;
    return true;
  }

  bool push(SnvPacket&& packet, std::uint64_t mediaEpoch, bool rekeyGrace,
            std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now()) {
    if (hasActiveMediaEpoch_ && mediaEpoch < activeMediaEpoch_) {
      windowEpochStaleDrops_ += 1;
      return false;
    }
    if (!rekeyGrace && (!hasActiveMediaEpoch_ || mediaEpoch > activeMediaEpoch_)) {
      activeMediaEpoch_ = mediaEpoch;
      hasActiveMediaEpoch_ = true;
      dropStaleEpochPackets();
    }
    if (hasNextSequence_ && packet.sequence < nextSequence_) {
      windowLateDrops_ += 1;
      return false;
    }
    if ((packet.flags & 1u) && hasNextSequence_ &&
        packet.sequence > nextSequence_ + maxBufferedPackets_) {
      packets_.clear();
      nextSequence_ = packet.sequence;
      windowKeyframeResets_ += 1;
    }

    const std::uint64_t sequence = packet.sequence;
    auto inserted = packets_.emplace(sequence, Entry{std::move(packet), now, mediaEpoch, rekeyGrace});
    if (!inserted.second) {
      windowDuplicateDrops_ += 1;
      return false;
    }
    return true;
  }

  bool popReady(SnvPacket& packet,
                std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now()) {
    if (packets_.empty()) return false;
    dropStaleEpochPackets();
    if (packets_.empty()) return false;
    if (!hasNextSequence_) {
      nextSequence_ = packets_.begin()->first;
      hasNextSequence_ = true;
    }

    auto exact = packets_.find(nextSequence_);
    if (exact != packets_.end()) {
      const bool rekeyGrace = exact->second.rekeyGrace;
      packet = std::move(exact->second.packet);
      packets_.erase(exact);
      nextSequence_ = packet.sequence + 1;
      windowReleasedPackets_ += 1;
      if (rekeyGrace) {
        windowEpochGraceReleases_ += 1;
      }
      return true;
    }

    auto oldest = packets_.begin();
    const bool holdExpired = now - oldest->second.arrivedAt >= std::chrono::milliseconds(gLatencyPolicy.jitterHoldMs(gLiveLatency.jitter.load(), gLiveLatency.rtt.load()));
    const bool bufferFull = packets_.size() >= maxBufferedPackets_;
    if (!holdExpired && !bufferFull) {
      windowHeldTicks_ += 1;
      return false;
    }

    if (oldest->first > nextSequence_) {
      windowSkippedSequences_ += oldest->first - nextSequence_;
      nextSequence_ = oldest->first;
    }
    const bool rekeyGrace = oldest->second.rekeyGrace;
    packet = std::move(oldest->second.packet);
    packets_.erase(oldest);
    nextSequence_ = packet.sequence + 1;
    windowReleasedPackets_ += 1;
    if (rekeyGrace) {
      windowEpochGraceReleases_ += 1;
    }
    return true;
  }

  std::size_t pendingCount() const {
    return packets_.size();
  }

  UdpVideoJitterWindowStats takeWindowStats() {
    UdpVideoJitterWindowStats stats;
    stats.releasedPackets = windowReleasedPackets_;
    stats.heldTicks = windowHeldTicks_;
    stats.skippedSequences = windowSkippedSequences_;
    stats.lateDrops = windowLateDrops_;
    stats.duplicateDrops = windowDuplicateDrops_;
    stats.keyframeResets = windowKeyframeResets_;
    stats.generationResets = windowGenerationResets_;
    stats.epochStaleDrops = windowEpochStaleDrops_;
    stats.epochGraceReleases = windowEpochGraceReleases_;
    windowReleasedPackets_ = 0;
    windowHeldTicks_ = 0;
    windowSkippedSequences_ = 0;
    windowLateDrops_ = 0;
    windowDuplicateDrops_ = 0;
    windowKeyframeResets_ = 0;
    windowGenerationResets_ = 0;
    windowEpochStaleDrops_ = 0;
    windowEpochGraceReleases_ = 0;
    return stats;
  }

private:
  struct Entry {
    SnvPacket packet;
    std::chrono::steady_clock::time_point arrivedAt;
    std::uint64_t mediaEpoch = 0;
    bool rekeyGrace = false;
  };

  std::size_t dropStaleEpochPackets() {
    if (!hasActiveMediaEpoch_) return 0;
    std::size_t dropped = 0;
    for (auto it = packets_.begin(); it != packets_.end();) {
      if (it->second.mediaEpoch < activeMediaEpoch_) {
        it = packets_.erase(it);
        windowEpochStaleDrops_ += 1;
        dropped += 1;
      } else {
        ++it;
      }
    }
    if (dropped > 0 && packets_.empty()) {
      nextSequence_ = 0;
      hasNextSequence_ = false;
    }
    return dropped;
  }

  std::map<std::uint64_t, Entry> packets_;
  std::uint64_t nextSequence_ = 0;
  bool hasNextSequence_ = false;
  std::uint64_t windowReleasedPackets_ = 0;
  std::uint64_t windowHeldTicks_ = 0;
  std::uint64_t windowSkippedSequences_ = 0;
  std::uint64_t windowLateDrops_ = 0;
  std::uint64_t windowDuplicateDrops_ = 0;
  std::uint64_t windowKeyframeResets_ = 0;
  std::uint64_t windowGenerationResets_ = 0;
  std::uint64_t windowEpochStaleDrops_ = 0;
  std::uint64_t windowEpochGraceReleases_ = 0;
  std::uint64_t mediaGeneration_ = 0;
  bool hasMediaGeneration_ = false;
  std::uint64_t activeMediaEpoch_ = 0;
  bool hasActiveMediaEpoch_ = false;
  static constexpr std::size_t maxBufferedPackets_ = 90;

};

struct UdpAudioStats {
  std::uint64_t datagrams = 0;
  std::uint64_t malformed = 0;
  std::uint64_t authDatagrams = 0;
  std::uint64_t authRejected = 0;
  std::uint64_t replayRejected = 0;
  std::uint64_t peerRejected = 0;
  std::uint64_t rekeyGrace = 0;
  std::uint64_t rekeyGraceAccepted = 0;
  std::uint64_t pcm16Datagrams = 0;
};

class AvSyncClock {
public:
  void observeVideoPacket(std::uint64_t hostUnixMicros) {
    if (hostUnixMicros == 0) return;
    std::lock_guard<std::mutex> lock(mutex_);
    const std::uint64_t nowSteadyMicros = steadyMicros();
    const double sampleOffsetMicros = static_cast<double>(hostUnixMicros) -
      static_cast<double>(nowSteadyMicros);
    if (!valid_ ||
        !hasHostOffset_ ||
        std::abs(sampleOffsetMicros - hostMinusSteadyMicros_) > 500000.0) {
      hostMinusSteadyMicros_ = sampleOffsetMicros;
      hasHostOffset_ = true;
    } else {
      hostMinusSteadyMicros_ = (hostMinusSteadyMicros_ * 0.90) + (sampleOffsetMicros * 0.10);
    }
    lastVideoHostUnixMicros_ = hostUnixMicros;
    lastVideoSteadyMicros_ = nowSteadyMicros;
    valid_ = true;
  }

  bool audioLeadMs(std::uint64_t audioHostUnixMicros, double& leadMs) const {
    if (audioHostUnixMicros == 0) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (!valid_ || lastVideoHostUnixMicros_ == 0 || lastVideoSteadyMicros_ == 0) return false;

    const std::uint64_t nowSteady = steadyMicros();
    const std::uint64_t elapsedMicros = nowSteady >= lastVideoSteadyMicros_
      ? nowSteady - lastVideoSteadyMicros_
      : 0;
    if (elapsedMicros > 1500000) return false;

    const double estimatedVideoHostNow = hasHostOffset_
      ? static_cast<double>(nowSteady) + hostMinusSteadyMicros_
      : static_cast<double>(lastVideoHostUnixMicros_ + elapsedMicros);
    leadMs = (static_cast<double>(audioHostUnixMicros) - estimatedVideoHostNow) / 1000.0;
    return leadMs > -5000.0 && leadMs < 5000.0;
  }

private:
  mutable std::mutex mutex_;
  std::uint64_t lastVideoHostUnixMicros_ = 0;
  std::uint64_t lastVideoSteadyMicros_ = 0;
  double hostMinusSteadyMicros_ = 0.0;
  bool hasHostOffset_ = false;
  bool valid_ = false;
};

struct AudioPayloadPacket {
  std::uint64_t sequence = 0;
  std::uint64_t mediaEpoch = 0;
  std::uint64_t hostUnixMicros = 0;
  std::uint32_t sampleRate = 0;
  std::uint16_t channels = 0;
  std::uint32_t frameCount = 0;
  double avLeadMs = 0.0;
  bool hasAvLead = false;
  bool rekeyGrace = false;
  std::vector<std::uint8_t> payload;
  std::chrono::steady_clock::time_point receivedAt;
};

struct AudioJitterStats {
  std::uint64_t submittedPackets = 0;
  std::uint64_t submittedFrames = 0;
  std::uint64_t lostPackets = 0;
  std::uint64_t duplicatePackets = 0;
  std::uint64_t reorderedPackets = 0;
  std::uint64_t staleDrops = 0;
  std::uint64_t latencyDrops = 0;
  std::uint64_t underflows = 0;
  std::uint64_t queueDrops = 0;
  std::uint64_t resets = 0;
  std::uint64_t generationResets = 0;
  std::uint64_t epochSequenceResets = 0;
  std::uint64_t ageSamples = 0;
  double ageSumMs = 0.0;
  double ageMaxMs = 0.0;
  std::uint64_t avLeadSamples = 0;
  double avLeadSumMs = 0.0;
  double avLeadMinMs = 0.0;
  double avLeadMaxMs = 0.0;
  std::uint64_t avHoldDecisions = 0;
  std::uint64_t avSyncDrops = 0;
  std::uint64_t avClockMisses = 0;
  std::uint64_t driftSamples = 0;
  double driftRatioSum = 0.0;
  double driftRatioMin = 1.0;
  double driftRatioMax = 1.0;
  std::int64_t driftFrameDelta = 0;
  std::uint64_t epochStaleDrops = 0;
  std::uint64_t epochGraceSubmitted = 0;
  double bufferMs = 0.0;
  std::size_t queuedPackets = 0;
};

struct AudioDriftCorrectionResult {
  bool adjusted = false;
  double ratio = 1.0;
  int frameDelta = 0;
};

struct AudioOutputSettings {
  std::string deviceUid;
  double volume = 1.0;
  bool muted = false;
  bool enabled = true;
};

// Port zero selects the audio demux queue in single-socket UDP mode. It
// disables only a dedicated listener, not playback of multiplexed audio.
template<class Start>
void startAudioListener(const AudioOutputSettings& settings,bool udpVideo,
                        std::uint16_t controlPort,std::uint16_t audioPort,Start start) {
  if(settings.enabled && (audioPort>0 || (udpVideo && controlPort==0))) start();
}

struct AudioOutputRoute {
  AudioDeviceID device=kAudioObjectUnknown;
  UInt32 source=0;
  Float64 rate=0;
  bool sourceKnown=true,rateKnown=true;
  // USB drivers may briefly fail an optional property read or report tiny
  // nominal-rate rounding differences. Neither means a different output.
  bool changedFrom(const AudioOutputRoute& previous) const {
    return device!=previous.device ||
      (sourceKnown && previous.sourceKnown && source!=previous.source) ||
      (rateKnown && previous.rateKnown && std::abs(rate-previous.rate)>1.0);
  }
  void retainKnownProperties(const AudioOutputRoute& previous) {
    if(device!=previous.device) return;
    if(!sourceKnown) { source=previous.source; sourceKnown=previous.sourceKnown; }
    if(!rateKnown) { rate=previous.rate; rateKnown=previous.rateKnown; }
  }
};

AudioOutputRoute audioOutputRoute(const std::string& requestedUid) {
  AudioOutputRoute route;
  if(!requestedUid.empty()) {
    CFStringRef uid=CFStringCreateWithCString(kCFAllocatorDefault,requestedUid.c_str(),kCFStringEncodingUTF8);
    if(uid) {
      AudioValueTranslation value{&uid,sizeof(uid),&route.device,sizeof(route.device)};
      UInt32 size=sizeof(value);
      AudioObjectPropertyAddress address{kAudioHardwarePropertyTranslateUIDToDevice,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
      (void)AudioObjectGetPropertyData(kAudioObjectSystemObject,&address,0,nullptr,&size,&value);
      CFRelease(uid);
    }
  }
  if(route.device==kAudioObjectUnknown) route.device=defaultOutputAudioDevice();
  if(route.device!=kAudioObjectUnknown) {
    // Built-in headphones and speakers can share a device ID. Track the
    // output data source and nominal rate too, not just the default ID.
    AudioObjectPropertyAddress address{kAudioDevicePropertyDataSource,kAudioDevicePropertyScopeOutput,kAudioObjectPropertyElementMain};
    UInt32 size=sizeof(route.source);
    route.sourceKnown=AudioObjectGetPropertyData(route.device,&address,0,nullptr,&size,&route.source)==noErr;
    address={kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    size=sizeof(route.rate);
    route.rateKnown=AudioObjectGetPropertyData(route.device,&address,0,nullptr,&size,&route.rate)==noErr &&
      std::isfinite(route.rate) && route.rate>0;
  }
  return route;
}

// Injectable Core Audio calls let recovery tests simulate a drained/stopped
// device without opening a speaker or depending on OS callback timing.
struct AudioQueueFunctions {
  decltype(&AudioQueueNewOutput) create=AudioQueueNewOutput;
  decltype(&AudioQueueAllocateBuffer) allocate=AudioQueueAllocateBuffer;
  decltype(&AudioQueueEnqueueBuffer) enqueue=AudioQueueEnqueueBuffer;
  decltype(&AudioQueueStart) start=AudioQueueStart;
  decltype(&AudioQueueStop) stop=AudioQueueStop;
  decltype(&AudioQueueDispose) dispose=AudioQueueDispose;
  decltype(&AudioQueueGetProperty) getProperty=AudioQueueGetProperty;
  decltype(&AudioQueueSetProperty) setProperty=AudioQueueSetProperty;
  decltype(&AudioQueueSetParameter) setParameter=AudioQueueSetParameter;
  decltype(&AudioQueueGetParameter) getParameter=AudioQueueGetParameter;
  decltype(&AudioQueueDeviceGetCurrentTime) deviceTime=AudioQueueDeviceGetCurrentTime;
  AudioOutputRoute (*route)(const std::string&)=audioOutputRoute;
  std::string (*deviceUid)(AudioDeviceID)=+[](AudioDeviceID device) {
    return audioObjectString(device,kAudioDevicePropertyDeviceUID);
  };
  std::chrono::steady_clock::time_point (*now)()=+[] { return std::chrono::steady_clock::now(); };
};

class AudioQueuePcmPlayer {
public:
  explicit AudioQueuePcmPlayer(AudioOutputSettings settings = {},AudioQueueFunctions functions = {},bool continuous=false)
    : functions_(functions),outputDeviceUid_(std::move(settings.deviceUid)),
      volume_(std::clamp(settings.volume, 0.0, 1.0)),
      muted_(settings.muted),continuous_(continuous) {}

  ~AudioQueuePcmPlayer() {
    AudioQueueRef oldQueue = nullptr;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      oldQueue = queue_;
      queue_ = nullptr;
      freeBuffers_.clear();
    }
    disposeQueue(oldQueue);
    available_.notify_all();
  }

  AudioQueuePcmPlayer(const AudioQueuePcmPlayer&) = delete;
  AudioQueuePcmPlayer& operator=(const AudioQueuePcmPlayer&) = delete;

  bool submit(std::uint32_t sampleRate,
              std::uint16_t channels,
              const std::uint8_t* payload,
              std::uint32_t payloadSize,
              std::uint32_t frameCount) {
    if (sampleRate < 8000 || sampleRate > 384000 || channels == 0 || channels > 8 || frameCount == 0) {
      return false;
    }
    const std::uint32_t bytesPerFrame = static_cast<std::uint32_t>(channels) * sizeof(float);
    if (!payload || payloadSize < static_cast<std::uint64_t>(frameCount) * bytesPerFrame) {
      return false;
    }

    // Only producers take this lock. Core Audio callbacks never do, so all
    // enqueue/start/property calls can run outside the callback's mutex.
    std::lock_guard serial(submitMutex_);
    const auto now=functions_.now();
    bool routeChanged=false;
    if(lastRouteCheck_.time_since_epoch().count()==0 || now-lastRouteCheck_>=std::chrono::milliseconds(250)) {
      lastRouteCheck_=now;
      auto route=functions_.route(outputDeviceUid_);
      if(route.device!=kAudioObjectUnknown) {
        route.retainKnownProperties(outputRoute_);
        routeChanged=outputRoute_.device!=kAudioObjectUnknown && route.changedFrom(outputRoute_);
        outputRoute_=route;
      }
    }
    std::unique_lock<std::mutex> lock(mutex_);
    if(routeChanged && queue_) {
      ++outputRouteChanges_;
      ++outputRecoveries_;
      std::cout<<"SNA1_AUDIO_ROUTE_CHANGE action=recreate-output\n";
      configureLocked(lock,sampleRate,channels,payloadSize);
    }
    if(requiresRecovery_) {
      if(functions_.now()<recoveryDue_) { ++queueDrops_; return false; }
      ++outputRecoveries_;
    }
    if (!queue_ || requiresRecovery_ || sampleRate_ != sampleRate || channels_ != channels || maxBufferBytes_ < payloadSize) {
      configureLocked(lock, sampleRate, channels, payloadSize);
    }
    if(continuous_) {
      if(functions_.now()-lastProgress_>=std::chrono::milliseconds(250)) {
        ++outputRecoveries_;
        configureLocked(lock,sampleRate,channels,payloadSize);
      }
      const auto samples=static_cast<std::size_t>(frameCount)*channels;
      if(samples>ring_.size()-ringCount_) { ++queueDrops_; ringGap_=true; return false; }
      for(std::size_t i=0;i<samples;++i) {
        float value=0;std::memcpy(&value,payload+i*sizeof(float),sizeof(value));
        if(!std::isfinite(value)) value=0;
        ring_[(ringRead_+ringCount_+i)%ring_.size()]=static_cast<std::int16_t>(
          std::clamp(std::lround(std::clamp(value,-1.0F,1.0F)*32768.0F),-32768L,32767L));
      }
      ringCount_+=samples;
      const auto queue=queue_;
      auto initial=std::move(freeBuffers_);freeBuffers_.clear();
      const bool checkRunning=!initial.empty() || functions_.now()-lastRunningCheck_>=std::chrono::milliseconds(100);
      if(checkRunning) lastRunningCheck_=functions_.now();
      lock.unlock();
      // Prime both fixed 10ms buffers once. Completion keeps them circulating,
      // including silence during network gaps; OS output never relies on the
      // next UDP payload arriving to keep its render cycle alive.
      for(auto* buffer:initial) renderContinuous(queue,buffer);
      if(checkRunning) {
        UInt32 running=0,size=sizeof(running);
        const auto query=functions_.getProperty(queue,kAudioQueueProperty_IsRunning,&running,&size);
        UInt32 converterError=0;size=sizeof(converterError);
        const auto converterQuery=functions_.getProperty(queue,kAudioQueueProperty_ConverterError,&converterError,&size);
        Float32 actualGain=0;
        const auto gainQuery=functions_.getParameter(queue,kAudioQueueParam_Volume,&actualGain);
        const Float32 expectedGain=muted_ ? 0.0F : static_cast<Float32>(volume_);
        if(gainQuery==noErr && std::isfinite(actualGain) && std::abs(actualGain-expectedGain)>0.001F) {
          const auto restored=functions_.setParameter(queue,kAudioQueueParam_Volume,expectedGain);
          std::lock_guard stateLock(mutex_);
          if(restored!=noErr) outputFailureLocked(restored); else ++outputGainRestores_;
        }
        std::array<AudioQueueLevelMeterState,8> levels{};size=static_cast<UInt32>(channels*sizeof(levels[0]));
        const auto meterQuery=functions_.getProperty(queue,kAudioQueueProperty_CurrentLevelMeter,levels.data(),&size);
        {
          std::lock_guard stateLock(mutex_);
          outputGain_=gainQuery==noErr && std::isfinite(actualGain) ? actualGain : -1;
          outputMeterPeak_=-1;
          if(meterQuery==noErr) for(unsigned i=0;i<channels;++i)
            if(std::isfinite(levels[i].mPeakPower)) outputMeterPeak_=std::max(outputMeterPeak_,levels[i].mPeakPower);
        }
        if(converterQuery==noErr && converterError) {
          std::lock_guard stateLock(mutex_);++outputConverterErrors_;
          outputFailureLocked(static_cast<OSStatus>(converterError));
        } else if(query!=noErr || !running) {
          const auto status=functions_.start(queue,nullptr);
          std::lock_guard stateLock(mutex_);
          if(status!=noErr) outputFailureLocked(status); else ++outputStarts_;
        }
      }
      return true;
    }
    // Keep jitter buffering in software. Do not drain it into 48 variable-size
    // hardware buffers or drop each next packet merely because output is busy.
    if (!available_.wait_for(lock, std::chrono::milliseconds(25), [&] {
          return !queue_ || (!freeBuffers_.empty() && budget_.fits(sampleRate, frameCount));
        })) {
      if(functions_.now()-lastProgress_>=std::chrono::milliseconds(250)) {
        ++outputRecoveries_;
        configureLocked(lock,sampleRate,channels,payloadSize);
      } else { ++queueDrops_; return false; }
    }
    if(!queue_) { ++queueDrops_; return false; }

    const bool drained=budget_.empty();
    AudioQueueBufferRef buffer = freeBuffers_.front();
    freeBuffers_.pop_front();
    // Keep float PCM at the decode boundary, but hand Core Audio PCM16 like
    // the shared macOS player. This avoids the legacy float-output converter
    // path while preserving the wire format, sample rate and queue budget.
    outputScratch_.resize(static_cast<std::size_t>(frameCount)*channels);
    std::memcpy(outputScratch_.data(),payload,outputScratch_.size()*sizeof(float));
    outputContinuity_.process(outputScratch_.data(),frameCount,channels,sampleRate,outputGap_);
    auto* output=static_cast<std::int16_t*>(buffer->mAudioData);
    for(std::size_t i=0;i<outputScratch_.size();++i) {
      const float sample=std::isfinite(outputScratch_[i]) ? std::clamp(outputScratch_[i],-1.0F,1.0F) : 0.0F;
      output[i]=static_cast<std::int16_t>(std::clamp(std::lround(sample*32768.0F),-32768L,32767L));
    }
    outputGap_=false;
    buffer->mAudioDataByteSize = static_cast<UInt32>(outputScratch_.size()*sizeof(std::int16_t));
    // Retire exactly what was admitted, independently of any driver changes to
    // the mutable byte-size field on a returned buffer.
    buffer->mUserData=reinterpret_cast<void*>(static_cast<std::uintptr_t>(frameCount));
    const auto queue=queue_;
    bool hasSignal=false;
    for(std::size_t i=0;i<static_cast<std::size_t>(frameCount)*channels;++i) {
      float sample=0; std::memcpy(&sample,payload+i*sizeof(float),sizeof(sample));
      if(std::isfinite(sample) && std::abs(sample)>0.0001F) { hasSignal=true; break; }
    }
    // Account before enqueue: a fast callback may recycle before enqueue
    // returns. Neither callback nor producer calls Core Audio under mutex_.
    budget_.submitted(frameCount);
    if(drained) lastProgress_=functions_.now();
    lock.unlock();
    const OSStatus status = functions_.enqueue(queue, buffer, 0, nullptr);
    if (status != noErr) {
      lock.lock(); budget_.completed(frameCount);
      buffer->mUserData=nullptr;
      freeBuffers_.push_back(buffer);
      ++queueDrops_; outputFailureLocked(status);
      return false;
    }
    lock.lock(); outputSubmittedFrames_+=frameCount;
    if(hasSignal) outputSignalFrames_+=frameCount;
    const bool checkRunning=drained || functions_.now()-lastRunningCheck_>=std::chrono::milliseconds(100);
    if(checkRunning) lastRunningCheck_=functions_.now();
    lock.unlock();
    if(checkRunning) {
      UInt32 running=0,size=sizeof(running);
      const auto query=functions_.getProperty(queue,kAudioQueueProperty_IsRunning,&running,&size);
      UInt32 converterError=0; size=sizeof(converterError);
      const auto converterQuery=functions_.getProperty(queue,kAudioQueueProperty_ConverterError,&converterError,&size);
      const bool converterFailed=converterQuery==noErr && converterError!=0;
      AudioTimeStamp deviceTime{};
      const auto clockStatus=query==noErr && running
        ? functions_.deviceTime(queue,&deviceTime) : kAudioQueueErr_InvalidRunState;
      const auto started=converterFailed || (query==noErr && running) ? noErr : functions_.start(queue,nullptr);
      std::lock_guard stateLock(mutex_);
      // IsRunning and enqueue success do not report the queue's internal
      // sample-format converter error. Headphone output can fail there separately.
      if(converterFailed) { ++outputConverterErrors_; outputFailureLocked(static_cast<OSStatus>(converterError)); }
      else if(started!=noErr) outputFailureLocked(started);
      else if(deviceClockStalledLocked(clockStatus,deviceTime)) {
        ++outputClockStalls_;
        scheduleRecoveryLocked();
      }
      else if(query!=noErr || !running) ++outputStarts_;
    }
    return true;
  }

  struct Stats {
    std::uint64_t submittedFrames,completedFrames,queuedFrames,starts,recoveries,errors,drops,signalFrames,routeChanges,converterErrors,clockStalls;
    OSStatus lastError;
    float gain,meterPeak;
    std::uint64_t gainRestores;
  };
  Stats stats() {
    std::lock_guard lock(mutex_);
    return {outputSubmittedFrames_,outputCompletedFrames_,budget_.queuedFrames()+(channels_ ? ringCount_/channels_ : 0),outputStarts_,outputRecoveries_,outputErrors_,queueDrops_,outputSignalFrames_,outputRouteChanges_,outputConverterErrors_,outputClockStalls_,lastOutputError_,outputGain_,outputMeterPeak_,outputGainRestores_};
  }

  std::uint64_t takeQueueDrops() {
    std::lock_guard<std::mutex> lock(mutex_);
    const std::uint64_t value = queueDrops_;
    queueDrops_ = 0;
    return value;
  }
  bool hasQueuedAudio() {
    std::lock_guard<std::mutex> lock(mutex_);
    return !budget_.empty() || ringCount_!=0;
  }

private:
  void scheduleRecoveryLocked() {
    if(!requiresRecovery_) recoveryDue_=functions_.now()+std::chrono::milliseconds(250);
    requiresRecovery_=true;
  }
  void outputFailureLocked(OSStatus status) {
    ++outputErrors_; lastOutputError_=status;
    scheduleRecoveryLocked();
  }
  bool deviceClockStalledLocked(OSStatus status,const AudioTimeStamp& time) {
    // Returned buffers are not proof that the physical output clock advances.
    // Ignore unsupported/invalid clock queries, and never use remote clocks.
    if(status!=noErr || !(time.mFlags&kAudioTimeStampSampleTimeValid) || !std::isfinite(time.mSampleTime)) {
      hasDeviceSampleTime_=false; return false;
    }
    const auto now=functions_.now();
    if(!hasDeviceSampleTime_ || time.mSampleTime!=lastDeviceSampleTime_) {
      hasDeviceSampleTime_=true; lastDeviceSampleTime_=time.mSampleTime; lastDeviceProgress_=now;
      return false;
    }
    return now-lastDeviceProgress_>=std::chrono::milliseconds(250);
  }
  static void callback(void* userData, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    auto* player = static_cast<AudioQueuePcmPlayer*>(userData);
    if (player) player->recycle(queue,buffer);
  }

  void disposeQueue(AudioQueueRef queue) {
    if (!queue) return;
    functions_.stop(queue, true);
    functions_.dispose(queue, true);
  }

  void configureLocked(std::unique_lock<std::mutex>& lock,
                       std::uint32_t sampleRate,
                       std::uint16_t channels,
                       std::uint32_t requiredBytes) {
    AudioQueueRef oldQueue = queue_;
    queue_ = nullptr;
    freeBuffers_.clear();
    sampleRate_ = 0;
    channels_ = 0;
    maxBufferBytes_ = 0;
    budget_.clear();
    requiresRecovery_=false;
    hasDeviceSampleTime_=false;
    outputContinuity_=sanser::AudioContinuity{};
    outputGap_=true;
    lastProgress_=functions_.now();

    lock.unlock();
    disposeQueue(oldQueue);
    lock.lock();
    ringRead_=ringCount_=0;ringGap_=true;ringSilent_=true;
    renderContinuity_=sanser::AudioContinuity{};
    const auto ringFrames=std::max<std::size_t>(sampleRate/50,requiredBytes/(channels*sizeof(float)));
    ring_.assign(continuous_ ? ringFrames*channels : 0,0);

    AudioStreamBasicDescription description{};
    description.mSampleRate = static_cast<Float64>(sampleRate);
    description.mFormatID = kAudioFormatLinearPCM;
    description.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    description.mBytesPerPacket = static_cast<UInt32>(channels * sizeof(std::int16_t));
    description.mFramesPerPacket = 1;
    description.mBytesPerFrame = static_cast<UInt32>(channels * sizeof(std::int16_t));
    description.mChannelsPerFrame = channels;
    description.mBitsPerChannel = 16;

    try {
      AudioQueueRef createdQueue = createOutputQueue(description, false);
      queue_ = createdQueue;
      sampleRate_ = sampleRate;
      channels_ = channels;
      maxBufferBytes_ = std::max<std::uint32_t>({requiredBytes,4096,
        continuous_ ? static_cast<std::uint32_t>(sampleRate/100*channels*sizeof(std::int16_t)) : 0});

      const int bufferCount = continuous_ ? 2 : 48;
      for (int i = 0; i < bufferCount; ++i) {
        AudioQueueBufferRef buffer = nullptr;
        checkStatus(functions_.allocate(queue_, maxBufferBytes_, &buffer), "AudioQueueAllocateBuffer");
        buffer->mUserData=nullptr;
        freeBuffers_.push_back(buffer);
      }
    } catch(...) {
      ++outputErrors_; requiresRecovery_=true;
      recoveryDue_=functions_.now()+std::chrono::milliseconds(250);
      throw;
    }
    // Start only after the first payload has been enqueued. Empty-start is
    // device-dependent, and a later underrun must be allowed to restart.
    std::cout << "SNA1_AUDIO_PLAYBACK sampleRate=" << sampleRate_
              << " channels=" << channels_
              << " format=pcm16"
              << " mode=" << (continuous_ ? "continuous-callback" : "packet-enqueue")
              << " buffers=" << freeBuffers_.size()
              << " bufferBytes=" << maxBufferBytes_
              << " device=\"" << (activeOutputDeviceUid_.empty() ? "default" : activeOutputDeviceUid_) << "\""
              << " requestedDevice=\"" << (outputDeviceUid_.empty() ? "default" : outputDeviceUid_) << "\""
              << " deviceFallback=" << boolText(deviceFallback_)
              << " volume=" << std::fixed << std::setprecision(2) << volume_
              << " muted=" << boolText(muted_)
              << "\n";
  }

  AudioQueueRef createOutputQueue(const AudioStreamBasicDescription& description, bool forceDefault) {
    AudioQueueRef createdQueue = nullptr;
    checkStatus(functions_.create(&description, callback, this, nullptr, nullptr, 0, &createdQueue),
                "AudioQueueNewOutput");

    activeOutputDeviceUid_ = "";
    deviceFallback_ = false;
    const auto resolvedUid=outputDeviceUid_.empty() ? functions_.deviceUid(outputRoute_.device) : outputDeviceUid_;
    if (!forceDefault && !resolvedUid.empty()) {
      CFStringRef uid = CFStringCreateWithCString(kCFAllocatorDefault,
                                                  resolvedUid.c_str(),
                                                  kCFStringEncodingUTF8);
      const OSStatus deviceStatus = uid
        ? functions_.setProperty(createdQueue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid))
        : paramErr;
      if (uid) CFRelease(uid);
      if (deviceStatus == noErr) {
        activeOutputDeviceUid_ = resolvedUid;
      } else {
        std::cerr << "SNA1_AUDIO_DEVICE_FALLBACK requested=\"" << outputDeviceUid_
                  << "\" status=" << deviceStatus
                  << " fallback=default\n";
        disposeQueue(createdQueue);
        createdQueue = nullptr;
        deviceFallback_ = true;
        checkStatus(functions_.create(&description, callback, this, nullptr, nullptr, 0, &createdQueue),
                    "AudioQueueNewOutput(default)");
      }
    }

    const Float32 effectiveVolume = muted_ ? 0.0f : static_cast<Float32>(volume_);
    const OSStatus volumeStatus = functions_.setParameter(createdQueue, kAudioQueueParam_Volume, effectiveVolume);
    if (volumeStatus != noErr) {
      std::cerr << "SNA1_AUDIO_VOLUME warning status=" << volumeStatus << "\n";
    }
    const UInt32 meterEnabled=1;
    (void)functions_.setProperty(createdQueue,kAudioQueueProperty_EnableLevelMetering,&meterEnabled,sizeof(meterEnabled));
    return createdQueue;
  }

  void recycle(AudioQueueRef queue,AudioQueueBufferRef buffer) {
    if(continuous_) { renderContinuous(queue,buffer);return; }
    std::lock_guard<std::mutex> lock(mutex_);
    if (queue_!=queue || !queue_) return;
    if (channels_) {
      const auto frames=static_cast<std::uint32_t>(reinterpret_cast<std::uintptr_t>(buffer->mUserData));
      buffer->mUserData=nullptr;
      budget_.completed(frames); outputCompletedFrames_+=frames;
    }
    lastProgress_=functions_.now();
    freeBuffers_.push_back(buffer);
    available_.notify_one();
  }

  void renderContinuous(AudioQueueRef queue,AudioQueueBufferRef buffer) {
    // Storage is allocated at configuration, never in the callback. Core Audio
    // calls remain outside mutex_, including a synchronous stop/dispose.
    std::unique_lock lock(mutex_);
    if(queue_!=queue || !queue_ || !channels_) return;
    const auto completed=static_cast<std::uint32_t>(reinterpret_cast<std::uintptr_t>(buffer->mUserData));
    budget_.completed(completed);outputCompletedFrames_+=completed;
    buffer->mUserData=nullptr;lastProgress_=functions_.now();
    const auto frames=sampleRate_/100;
    const auto count=static_cast<std::size_t>(frames)*channels_;
    const auto realCount=std::min(count,ringCount_);
    auto* output=static_cast<std::int16_t*>(buffer->mAudioData);
    for(std::size_t i=0;i<realCount;++i) output[i]=ring_[(ringRead_+i)%ring_.size()];
    ringRead_=(ringRead_+realCount)%ring_.size();ringCount_-=realCount;
    const auto realFrames=static_cast<std::uint32_t>(realCount/channels_);
    if(realFrames) renderContinuity_.process(output,realFrames,channels_,sampleRate_,ringSilent_ || ringGap_);
    std::fill(output+realCount,output+count,0);
    if(realFrames<frames) renderContinuity_.process(output+realCount,frames-realFrames,channels_,sampleRate_,true);
    ringSilent_=realFrames<frames;ringGap_=false;
    bool signal=false;
    for(std::size_t i=0;i<realCount;++i) if(std::abs(static_cast<int>(output[i]))>3) { signal=true;break; }
    buffer->mAudioDataByteSize=static_cast<UInt32>(count*sizeof(std::int16_t));
    buffer->mUserData=reinterpret_cast<void*>(static_cast<std::uintptr_t>(realFrames));
    budget_.submitted(realFrames);outputSubmittedFrames_+=realFrames;
    if(signal) outputSignalFrames_+=realFrames;
    lock.unlock();
    const auto status=functions_.enqueue(queue,buffer,0,nullptr);
    if(status!=noErr) {
      lock.lock();
      if(queue_!=queue) return;
      budget_.completed(realFrames);buffer->mUserData=nullptr;
      ++queueDrops_;outputFailureLocked(status);
    }
  }

  AudioQueueFunctions functions_;
  std::mutex submitMutex_,mutex_;
  std::condition_variable available_;
  sanser::AudioDeviceBudget budget_;
  std::deque<AudioQueueBufferRef> freeBuffers_;
  AudioQueueRef queue_ = nullptr;
  std::uint32_t sampleRate_ = 0;
  std::uint16_t channels_ = 0;
  std::uint32_t maxBufferBytes_ = 0;
  std::uint64_t queueDrops_ = 0;
  std::uint64_t outputSubmittedFrames_=0,outputCompletedFrames_=0,outputStarts_=0,outputRecoveries_=0,outputErrors_=0,outputSignalFrames_=0;
  std::uint64_t outputRouteChanges_=0;
  std::uint64_t outputConverterErrors_=0;
  std::uint64_t outputClockStalls_=0;
  OSStatus lastOutputError_=noErr;
  bool requiresRecovery_=false;
  std::chrono::steady_clock::time_point lastProgress_{},lastRunningCheck_{};
  std::chrono::steady_clock::time_point recoveryDue_{};
  std::chrono::steady_clock::time_point lastDeviceProgress_{};
  Float64 lastDeviceSampleTime_=0;
  bool hasDeviceSampleTime_=false;
  std::chrono::steady_clock::time_point lastRouteCheck_{};
  AudioOutputRoute outputRoute_;
  sanser::AudioContinuity outputContinuity_;
  std::vector<float> outputScratch_;
  bool outputGap_=true;
  std::string outputDeviceUid_;
  std::string activeOutputDeviceUid_;
  double volume_ = 1.0;
  bool muted_ = false;
  bool deviceFallback_ = false;
  bool continuous_=false,ringGap_=true,ringSilent_=true;
  float outputGain_=-1,outputMeterPeak_=-1;
  std::uint64_t outputGainRestores_=0;
  std::vector<std::int16_t> ring_;
  std::size_t ringRead_=0,ringCount_=0;
  sanser::AudioContinuity renderContinuity_;
};

class AudioJitterBuffer {
public:
  AudioJitterBuffer(std::shared_ptr<AudioQueuePcmPlayer> player,
                    std::shared_ptr<AvSyncClock> avClock,
                    double targetJitterMs)
    : player_(std::move(player)),
      avClock_(std::move(avClock)),
      targetJitterMs_(std::clamp(targetJitterMs, 0.0, 120.0)),
      maxDelayMs_(std::max(80.0, targetJitterMs_ * 3.0)),
      worker_(&AudioJitterBuffer::pumpLoop, this) {}

  ~AudioJitterBuffer() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stopped_ = true;
    }
    condition_.notify_all();
    if (worker_.joinable()) worker_.join();
  }

  AudioJitterBuffer(const AudioJitterBuffer&) = delete;
  AudioJitterBuffer& operator=(const AudioJitterBuffer&) = delete;

  bool resetForMediaGeneration(std::uint64_t generation) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!hasMediaGeneration_) {
      mediaGeneration_ = generation;
      hasMediaGeneration_ = true;
      return false;
    }
    if (generation == mediaGeneration_) return false;

    const std::size_t dropped = buffer_.size();
    buffer_.clear();
    resetSequenceTrackingLocked();
    activeMediaEpoch_ = 0;
    hasActiveMediaEpoch_ = false;
    sequencingMediaEpoch_ = 0;
    hasSequencingMediaEpoch_ = false;
    stats_.resets += 1;
    stats_.generationResets += 1;
    std::cout << "SNA1_JITTER_RESET reason=media-generation"
              << " generation=" << mediaGeneration_
              << " nextGeneration=" << generation
              << " droppedPackets=" << dropped
              << "\n";
    mediaGeneration_ = generation;
    condition_.notify_one();
    return true;
  }

  void discardAudio() {
    std::lock_guard<std::mutex> lock(mutex_);
    buffer_.clear(); resetSequenceTrackingLocked();
    activeMediaEpoch_=0; hasActiveMediaEpoch_=false;
    sequencingMediaEpoch_=0; hasSequencingMediaEpoch_=false;
  }

  void push(AudioPayloadPacket packet) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (stopped_) return;

    if (hasActiveMediaEpoch_ && packet.mediaEpoch < activeMediaEpoch_) {
      stats_.epochStaleDrops += 1;
      return;
    }
    if (!packet.rekeyGrace && (!hasActiveMediaEpoch_ || packet.mediaEpoch > activeMediaEpoch_)) {
      activeMediaEpoch_ = packet.mediaEpoch;
      hasActiveMediaEpoch_ = true;
      dropStaleEpochPacketsLocked();
    }
    switchSequencingMediaEpochLocked(packet.mediaEpoch);

    if ((sampleRate_ != 0 && sampleRate_ != packet.sampleRate) ||
        (channels_ != 0 && channels_ != packet.channels)) {
      buffer_.clear();
      resetSequenceTrackingLocked();
      stats_.resets += 1;
      std::cout << "SNA1_JITTER_RESET sampleRate=" << packet.sampleRate
                << " channels=" << packet.channels
                << "\n";
    }
    sampleRate_ = packet.sampleRate;
    channels_ = packet.channels;

    if (hasExpectedSequence_ && packet.sequence < expectedSequence_) {
      stats_.staleDrops += 1;
      return;
    }
    if (hasHighestSequence_ && packet.sequence < highestSequence_) {
      stats_.reorderedPackets += 1;
    }
    if (!hasHighestSequence_ || packet.sequence > highestSequence_) {
      highestSequence_ = packet.sequence;
      hasHighestSequence_ = true;
    }

    const auto inserted = buffer_.emplace(packet.sequence, std::move(packet));
    if (!inserted.second) {
      stats_.duplicatePackets += 1;
      return;
    }

    pruneBoundsLocked();
    pruneLatencyLocked();
    condition_.notify_one();
  }

  AudioJitterStats takeStats() {
    std::lock_guard<std::mutex> lock(mutex_);
    AudioJitterStats snapshot = stats_;
    snapshot.bufferMs = bufferedDurationMsLocked();
    snapshot.queuedPackets = buffer_.size();
    stats_ = {};
    return snapshot;
  }

  double targetJitterMs() const {
    return targetJitterMs_;
  }

private:
  double packetDurationMs(const AudioPayloadPacket& packet) const {
    if (packet.sampleRate == 0) return 0.0;
    return (static_cast<double>(packet.frameCount) * 1000.0) / static_cast<double>(packet.sampleRate);
  }

  double bufferedDurationMsLocked() const {
    double durationMs = 0.0;
    for (const auto& entry : buffer_) {
      durationMs += packetDurationMs(entry.second);
    }
    return durationMs;
  }

  std::size_t bufferedBytesLocked() const {
    std::size_t bytes = 0;
    for (const auto& entry : buffer_) {
      if (entry.second.payload.size() > maxBufferedBytes_ - std::min(bytes, maxBufferedBytes_)) {
        return maxBufferedBytes_ + 1;
      }
      bytes += entry.second.payload.size();
    }
    return bytes;
  }

  void pruneBoundsLocked() {
    while (!buffer_.empty() &&
           (buffer_.size() > maxQueuedPackets_ || bufferedBytesLocked() > maxBufferedBytes_)) {
      const std::uint64_t droppedSequence = buffer_.begin()->first;
      buffer_.erase(buffer_.begin());
      stats_.queueDrops += 1;
      if (!hasExpectedSequence_ || expectedSequence_ <= droppedSequence) {
        expectedSequence_ = droppedSequence + 1;
        hasExpectedSequence_ = true;
      }
      missingStartedAt_ = {};
    }
  }

  void pruneLatencyLocked() {
    while (buffer_.size() > 1 && bufferedDurationMsLocked() > maxDelayMs_) {
      const auto droppedSequence = buffer_.begin()->first;
      buffer_.erase(buffer_.begin());
      stats_.latencyDrops += 1;
      if (!hasExpectedSequence_ || expectedSequence_ <= droppedSequence) {
        expectedSequence_ = droppedSequence + 1;
        hasExpectedSequence_ = true;
      }
      started_ = true;
      missingStartedAt_ = {};
    }
  }

  void resetSequenceTrackingLocked() {
    started_ = false;
    expectedSequence_ = 0;
    highestSequence_ = 0;
    hasExpectedSequence_ = false;
    hasHighestSequence_ = false;
    missingStartedAt_ = {};
    hasSmoothedAvLead_ = false;
    smoothedAvLeadMs_ = 0.0;
  }

  void switchSequencingMediaEpochLocked(std::uint64_t mediaEpoch) {
    if (!hasSequencingMediaEpoch_) {
      sequencingMediaEpoch_ = mediaEpoch;
      hasSequencingMediaEpoch_ = true;
      return;
    }
    if (sequencingMediaEpoch_ == mediaEpoch) return;

    const std::size_t dropped = buffer_.size();
    buffer_.clear();
    resetSequenceTrackingLocked();
    stats_.resets += 1;
    stats_.epochSequenceResets += 1;
    std::cout << "SNA1_JITTER_RESET reason=media-epoch"
              << " mediaEpoch=" << sequencingMediaEpoch_
              << " nextMediaEpoch=" << mediaEpoch
              << " droppedPackets=" << dropped
              << "\n";
    sequencingMediaEpoch_ = mediaEpoch;
  }

  void dropStaleEpochPacketsLocked() {
    if (!hasActiveMediaEpoch_) return;
    std::size_t dropped = 0;
    for (auto it = buffer_.begin(); it != buffer_.end();) {
      if (it->second.mediaEpoch < activeMediaEpoch_) {
        it = buffer_.erase(it);
        stats_.epochStaleDrops += 1;
        dropped += 1;
      } else {
        ++it;
      }
    }
    if (dropped > 0 && buffer_.empty()) {
      resetSequenceTrackingLocked();
    }
  }

  bool shouldStartLocked() const {
    if (buffer_.empty()) return false;
    return targetJitterMs_ <= 0.0 || bufferedDurationMsLocked() >= targetJitterMs_;
  }

  void recordAvLeadLocked(double leadMs) {
    if (stats_.avLeadSamples == 0) {
      stats_.avLeadMinMs = leadMs;
      stats_.avLeadMaxMs = leadMs;
    } else {
      stats_.avLeadMinMs = std::min(stats_.avLeadMinMs, leadMs);
      stats_.avLeadMaxMs = std::max(stats_.avLeadMaxMs, leadMs);
    }
    stats_.avLeadSumMs += leadMs;
    stats_.avLeadSamples += 1;
  }

  double smoothedAvLeadLocked(double leadMs) {
    if (!hasSmoothedAvLead_ || std::abs(leadMs - smoothedAvLeadMs_) > 250.0) {
      smoothedAvLeadMs_ = leadMs;
      hasSmoothedAvLead_ = true;
      return smoothedAvLeadMs_;
    }
    smoothedAvLeadMs_ = (smoothedAvLeadMs_ * 0.82) + (leadMs * 0.18);
    return smoothedAvLeadMs_;
  }

  void recordDriftCorrectionLocked(const AudioDriftCorrectionResult& result) {
    if (!result.adjusted) return;
    if (stats_.driftSamples == 0) {
      stats_.driftRatioMin = result.ratio;
      stats_.driftRatioMax = result.ratio;
    } else {
      stats_.driftRatioMin = std::min(stats_.driftRatioMin, result.ratio);
      stats_.driftRatioMax = std::max(stats_.driftRatioMax, result.ratio);
    }
    stats_.driftRatioSum += result.ratio;
    stats_.driftFrameDelta += result.frameDelta;
    stats_.driftSamples += 1;
  }

  static float readFloatSample(const std::uint8_t* data, std::size_t sampleIndex) {
    float value = 0.0f;
    std::memcpy(&value, data + sampleIndex * sizeof(float), sizeof(float));
    return value;
  }

  static void writeFloatSample(std::uint8_t* data, std::size_t sampleIndex, float value) {
    std::memcpy(data + sampleIndex * sizeof(float), &value, sizeof(float));
  }

  AudioDriftCorrectionResult correctAudioDrift(const AudioPayloadPacket& packet,
                                               std::vector<std::uint8_t>& payload,
                                               std::uint32_t& frameCount) const {
    AudioDriftCorrectionResult result;
    if (!packet.hasAvLead ||
        packet.channels == 0 ||
        packet.sampleRate == 0 ||
        frameCount < 8 ||
        std::abs(packet.avLeadMs) <= driftDeadbandMs_) {
      return result;
    }

    const std::size_t channels = packet.channels;
    const std::size_t bytesPerFrame = channels * sizeof(float);
    const std::size_t inputBytes = static_cast<std::size_t>(frameCount) * bytesPerFrame;
    if (bytesPerFrame == 0 || payload.size() < inputBytes) {
      return result;
    }

    const double effectiveLeadMs = std::abs(packet.avLeadMs) - driftDeadbandMs_;
    const double correctionRangeMs = std::max(1.0, driftFullScaleMs_ - driftDeadbandMs_);
    const double correctionWeight = std::clamp(effectiveLeadMs / correctionRangeMs, 0.0, 1.0);
    const double adjust = correctionWeight * maxDriftAdjustRatio_;
    const double ratio = packet.avLeadMs > 0.0 ? 1.0 + adjust : 1.0 - adjust;
    const double roundedFrames = static_cast<double>(
      std::llround(static_cast<double>(frameCount) * ratio));
    const auto requestedFrames = static_cast<std::uint32_t>(std::max(1.0, roundedFrames));
    if (requestedFrames == frameCount) {
      return result;
    }

    std::vector<std::uint8_t> corrected(static_cast<std::size_t>(requestedFrames) * bytesPerFrame);
    const double inputLastFrame = static_cast<double>(frameCount - 1);
    const double outputLastFrame = static_cast<double>(requestedFrames > 1 ? requestedFrames - 1 : 1);

    for (std::uint32_t outFrame = 0; outFrame < requestedFrames; ++outFrame) {
      const double sourcePosition = requestedFrames > 1
        ? (static_cast<double>(outFrame) * inputLastFrame / outputLastFrame)
        : 0.0;
      const auto leftFrame = static_cast<std::uint32_t>(sourcePosition);
      const std::uint32_t rightFrame = std::min<std::uint32_t>(leftFrame + 1, frameCount - 1);
      const float mix = static_cast<float>(sourcePosition - static_cast<double>(leftFrame));
      for (std::size_t channel = 0; channel < channels; ++channel) {
        const std::size_t leftIndex = (static_cast<std::size_t>(leftFrame) * channels) + channel;
        const std::size_t rightIndex = (static_cast<std::size_t>(rightFrame) * channels) + channel;
        const float left = readFloatSample(payload.data(), leftIndex);
        const float right = readFloatSample(payload.data(), rightIndex);
        writeFloatSample(corrected.data(),
                         (static_cast<std::size_t>(outFrame) * channels) + channel,
                         left + ((right - left) * mix));
      }
    }

    result.adjusted = true;
    result.ratio = static_cast<double>(requestedFrames) / static_cast<double>(frameCount);
    result.frameDelta = static_cast<int>(requestedFrames) - static_cast<int>(frameCount);
    payload = std::move(corrected);
    frameCount = requestedFrames;
    return result;
  }

  bool shouldHoldOrDropForAvSyncLocked(std::map<std::uint64_t, AudioPayloadPacket>::iterator it) {
    if (!avClock_ || it->second.hostUnixMicros == 0) {
      stats_.avClockMisses += 1;
      return false;
    }

    double leadMs = 0.0;
    if (!avClock_->audioLeadMs(it->second.hostUnixMicros, leadMs)) {
      stats_.avClockMisses += 1;
      return false;
    }
    recordAvLeadLocked(leadMs);
    const double decisionLeadMs = smoothedAvLeadLocked(leadMs);
    it->second.avLeadMs = decisionLeadMs;
    it->second.hasAvLead = true;

    if (decisionLeadMs > audioLeadHoldMs_ && bufferedDurationMsLocked() < maxDelayMs_) {
      stats_.avHoldDecisions += 1;
      return true;
    }

    if (decisionLeadMs < -audioLagDropMs_ && buffer_.size() > 1) {
      const std::uint64_t droppedSequence = it->first;
      buffer_.erase(it);
      expectedSequence_ = droppedSequence + 1;
      hasExpectedSequence_ = true;
      missingStartedAt_ = {};
      stats_.avSyncDrops += 1;
      stats_.latencyDrops += 1;
      return true;
    }

    return false;
  }

  bool popNextLocked(AudioPayloadPacket& packet) {
    const auto now = std::chrono::steady_clock::now();
    pruneLatencyLocked();
    dropStaleEpochPacketsLocked();
    if (buffer_.empty()) {
      // Empty software storage is not a device underrun. Re-priming the full
      // jitter target while the last hardware blocks play would cause a new
      // gap every time a capture callback delivers audio in a small burst.
      if(!player_ || !player_->hasQueuedAudio()) {
        if(started_) stats_.underflows += 1;
        started_ = false;
      }
      missingStartedAt_ = {};
      return false;
    }

    if (!started_) {
      if (!shouldStartLocked()) return false;
      expectedSequence_ = buffer_.begin()->first;
      hasExpectedSequence_ = true;
      started_ = true;
      missingStartedAt_ = {};
      stats_.resets += 1;
      std::cout << "SNA1_JITTER_READY targetMs=" << std::fixed << std::setprecision(1)
                << targetJitterMs_
                << " bufferedMs=" << bufferedDurationMsLocked()
                << " packets=" << buffer_.size()
                << "\n";
    }

    while (!buffer_.empty() && buffer_.begin()->first < expectedSequence_) {
      buffer_.erase(buffer_.begin());
      stats_.staleDrops += 1;
    }
    if (buffer_.empty()) return false;

    auto it = buffer_.find(expectedSequence_);
    if (it == buffer_.end()) {
      const std::uint64_t firstSequence = buffer_.begin()->first;
      if (firstSequence > expectedSequence_) {
        if (missingStartedAt_.time_since_epoch().count() == 0) {
          missingStartedAt_ = now;
          return false;
        }
        const double waitedMs = std::chrono::duration<double, std::milli>(now - missingStartedAt_).count();
        if (waitedMs < missingWaitMs_ && bufferedDurationMsLocked() < maxDelayMs_) {
          return false;
        }
        stats_.lostPackets += firstSequence - expectedSequence_;
        expectedSequence_ = firstSequence;
        missingStartedAt_ = {};
        it = buffer_.begin();
      } else {
        return false;
      }
    } else {
      missingStartedAt_ = {};
    }

    if (shouldHoldOrDropForAvSyncLocked(it)) return false;

    packet = std::move(it->second);
    buffer_.erase(it);
    expectedSequence_ = packet.sequence + 1;
    hasExpectedSequence_ = true;
    return true;
  }

  void pumpLoop() {
    sanser::AudioContinuity continuity;
    bool played=false;
    std::uint64_t playedSequence=0,playedEpoch=0;
    std::uint32_t playedRate=0;
    std::uint16_t playedChannels=0;
    while (true) {
      AudioPayloadPacket packet;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        if (buffer_.empty()) {
          (void)popNextLocked(packet);
          condition_.wait(lock, [&] {
            return stopped_ || !buffer_.empty();
          });
        }
        if (stopped_) return;
        if (!popNextLocked(packet)) {
          condition_.wait_for(lock, std::chrono::milliseconds(3));
          if (stopped_) return;
          continue;
        }
      }

      bool submitted = false;
      AudioDriftCorrectionResult driftCorrection;
      std::vector<std::uint8_t> playbackPayload = std::move(packet.payload);
      std::uint32_t playbackFrameCount = packet.frameCount;
      driftCorrection = correctAudioDrift(packet, playbackPayload, playbackFrameCount);
      const bool formatChanged=packet.sampleRate!=playedRate || packet.channels!=playedChannels;
      if(formatChanged) continuity=sanser::AudioContinuity{};
      auto nextContinuity=continuity;
      nextContinuity.floats(playbackPayload.data(),playbackFrameCount,packet.channels,packet.sampleRate,
        !played || formatChanged || packet.mediaEpoch!=playedEpoch || packet.sequence!=playedSequence+1);
      try {
        submitted = player_ && player_->submit(packet.sampleRate,
                                               packet.channels,
                                               playbackPayload.data(),
                                               static_cast<std::uint32_t>(playbackPayload.size()),
                                               playbackFrameCount);
      } catch (const std::exception& error) {
        std::cerr << "SNA1_JITTER submit error: " << error.what() << "\n";
      }

      std::lock_guard<std::mutex> lock(mutex_);
      if (submitted) {
        continuity=nextContinuity; played=true; playedSequence=packet.sequence;
        playedEpoch=packet.mediaEpoch; playedRate=packet.sampleRate; playedChannels=packet.channels;
        stats_.submittedPackets += 1;
        stats_.submittedFrames += playbackFrameCount;
        if (packet.rekeyGrace) {
          stats_.epochGraceSubmitted += 1;
        }
        recordDriftCorrectionLocked(driftCorrection);
        if (packet.hostUnixMicros > 0) {
          const double ageMs = (static_cast<double>(unixMicros()) -
                                static_cast<double>(packet.hostUnixMicros)) / 1000.0;
          if (ageMs > -5000.0 && ageMs < 600000.0) {
            stats_.ageSumMs += ageMs;
            stats_.ageMaxMs = std::max(stats_.ageMaxMs, ageMs);
            stats_.ageSamples += 1;
          }
        }
      } else {
        played=false;
        stats_.queueDrops += 1;
      }
    }
  }

  std::shared_ptr<AudioQueuePcmPlayer> player_;
  std::shared_ptr<AvSyncClock> avClock_;
  const double targetJitterMs_;
  const double maxDelayMs_;
  static constexpr double missingWaitMs_ = 6.0;
  static constexpr double audioLeadHoldMs_ = 90.0;
  static constexpr double audioLagDropMs_ = 180.0;
  static constexpr double driftDeadbandMs_ = 12.0;
  static constexpr double driftFullScaleMs_ = 120.0;
  static constexpr double maxDriftAdjustRatio_ = 0.0125;
  static constexpr std::size_t maxQueuedPackets_ = 128;
  static constexpr std::size_t maxBufferedBytes_ = 4 * 1024 * 1024;
  std::mutex mutex_;
  std::condition_variable condition_;
  std::map<std::uint64_t, AudioPayloadPacket> buffer_;
  AudioJitterStats stats_;
  std::uint64_t expectedSequence_ = 0;
  std::uint64_t highestSequence_ = 0;
  std::uint64_t mediaGeneration_ = 0;
  std::uint64_t activeMediaEpoch_ = 0;
  std::uint64_t sequencingMediaEpoch_ = 0;
  std::uint32_t sampleRate_ = 0;
  std::uint16_t channels_ = 0;
  std::chrono::steady_clock::time_point missingStartedAt_{};
  bool hasExpectedSequence_ = false;
  bool hasHighestSequence_ = false;
  bool hasMediaGeneration_ = false;
  bool hasActiveMediaEpoch_ = false;
  bool hasSequencingMediaEpoch_ = false;
  bool hasSmoothedAvLead_ = false;
  bool started_ = false;
  bool stopped_ = false;
  double smoothedAvLeadMs_ = 0.0;
  // The worker reads all of the above immediately; start it only after their
  // default initialization is complete.
  std::thread worker_;
};

template <typename T>
class ThreadSafeQueue {
private:
    std::queue<T> queue_;
    mutable std::mutex mutex_;
    std::condition_variable cond_;
    bool stopped_ = false;
    std::size_t maxSize_ = 1024;
public:
    explicit ThreadSafeQueue(std::size_t maxSize = 1024) : maxSize_(std::max<std::size_t>(1, maxSize)) {}
    void push(T value) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (queue_.size() >= maxSize_) queue_.pop();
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
    bool pop_with_timeout(T& value, std::chrono::milliseconds timeout) {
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
    bool stopped() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return stopped_;
    }
};

static ThreadSafeQueue<std::vector<std::uint8_t>> gAudioUdpQueue(256);
static ThreadSafeQueue<sanser::ReceivedControl> gControlUdpQueue(128);

class ScopedFd {
public:
  explicit ScopedFd(int fd = -1) : fd_(fd) {}
  ~ScopedFd() {
    if (fd_ >= 0) close(fd_);
  }

  ScopedFd(const ScopedFd&) = delete;
  ScopedFd& operator=(const ScopedFd&) = delete;
  ScopedFd(ScopedFd&& other) noexcept : fd_(other.release()) {}
  ScopedFd& operator=(ScopedFd&& other) noexcept {
    if (this != &other) {
      if (fd_ >= 0) close(fd_);
      fd_ = other.release();
    }
    return *this;
  }

  int get() const { return fd_; }
  int release() {
    const int fd = fd_;
    fd_ = -1;
    return fd;
  }

private:
  int fd_ = -1;
};

ScopedFd createTcpListener(std::uint16_t port, const char* label) {
  ScopedFd server(socket(AF_INET, SOCK_STREAM, 0));
  if (server.get() < 0) {
    throw std::runtime_error(std::string("Could not create ") + label + " TCP listener socket.");
  }

  int reuse = 1;
  setsockopt(server.get(), SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

  sockaddr_in address{};
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_ANY);
  address.sin_port = htons(port);
  if (bind(server.get(), reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) {
    throw std::runtime_error(std::string("Could not bind ") + label + " TCP listener on port " + std::to_string(port));
  }
  if (listen(server.get(), 2) != 0) {
    throw std::runtime_error(std::string("Could not listen on ") + label + " TCP port " + std::to_string(port));
  }
  return server;
}

UdpEndpoint resolveUdpAddress(const std::string& endpoint) {
  std::string host;
  std::string port;
  if (!endpoint.empty() && endpoint.front() == '[') {
    const auto closing = endpoint.find(']');
    if (closing == std::string::npos || closing + 2 >= endpoint.size() || endpoint[closing + 1] != ':') {
      throw std::runtime_error("IPv6 UDP endpoint must be [ADDRESS]:PORT");
    }
    host = endpoint.substr(1, closing - 1);
    port = endpoint.substr(closing + 2);
  } else {
    const auto separator = endpoint.rfind(':');
    if (separator == std::string::npos || separator == 0 || separator == endpoint.size() - 1) {
      throw std::runtime_error("UDP endpoint must be HOST:PORT");
    }
    host = endpoint.substr(0, separator);
    port = endpoint.substr(separator + 1);
  }

  addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_DGRAM;
  hints.ai_protocol = IPPROTO_UDP;
  hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
  addrinfo* resolved = nullptr;
  const int status = getaddrinfo(host.c_str(), port.c_str(), &hints, &resolved);
  if (status != 0 || !resolved) {
    throw std::runtime_error("Invalid numeric UDP endpoint: " + endpoint);
  }
  UdpEndpoint result{};
  if (resolved->ai_addrlen > sizeof(result.address)) {
    freeaddrinfo(resolved);
    throw std::runtime_error("UDP endpoint address is too large");
  }
  std::memcpy(&result.address, resolved->ai_addr, resolved->ai_addrlen);
  result.length = static_cast<socklen_t>(resolved->ai_addrlen);
  freeaddrinfo(resolved);
  return result;
}

ScopedFd createUdpListener(std::uint16_t port, const char* label, int family = AF_INET) {
  if (family != AF_INET && family != AF_INET6) {
    throw std::runtime_error(std::string("Unsupported ") + label + " UDP address family.");
  }
  ScopedFd server(socket(family, SOCK_DGRAM, 0));
  if (server.get() < 0) {
    throw std::runtime_error(std::string("Could not create ") + label + " UDP listener socket.");
  }

  int reuse = 1;
  setsockopt(server.get(), SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

  int receiveBufferBytes = 4 * 1024 * 1024;
  setsockopt(server.get(), SOL_SOCKET, SO_RCVBUF, &receiveBufferBytes, sizeof(receiveBufferBytes));

  UdpEndpoint endpoint{};
  if (family == AF_INET6) {
    auto* address = reinterpret_cast<sockaddr_in6*>(&endpoint.address);
    address->sin6_family = AF_INET6;
    address->sin6_addr = in6addr_any;
    address->sin6_port = htons(port);
    endpoint.length = sizeof(sockaddr_in6);
  } else {
    auto* address = reinterpret_cast<sockaddr_in*>(&endpoint.address);
    address->sin_family = AF_INET;
    address->sin_addr.s_addr = htonl(INADDR_ANY);
    address->sin_port = htons(port);
    endpoint.length = sizeof(sockaddr_in);
  }
  if (bind(server.get(), reinterpret_cast<sockaddr*>(&endpoint.address), endpoint.length) != 0) {
    throw std::runtime_error(std::string("Could not bind ") + label + " UDP listener on port " + std::to_string(port));
  }
  return server;
}

void configureAcceptedTcpSocket(int fd) {
  if (fd < 0) return;

  int noDelay = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));
#ifdef SO_NOSIGPIPE
  int noSigPipe = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
#endif
}

void serviceControlSocket(int fd) {
  constexpr auto pingInterval = std::chrono::seconds(1);
  constexpr auto helloAckTimeout = std::chrono::seconds(2);
  constexpr auto pongTimeout = std::chrono::seconds(5);
  constexpr auto watchdogLogInterval = std::chrono::seconds(2);

  std::uint64_t pingSequence = 0;
  auto lastPingAt = std::chrono::steady_clock::now() - pingInterval;
  auto lastHelloAt = std::chrono::steady_clock::now();
  auto lastPongAt = lastHelloAt;
  auto lastWatchdogLogAt = std::chrono::steady_clock::time_point{};
  bool helloAcked = false;
  bool controlDegraded = false;
  bool authenticatedRouteSeen = false;
  auto lastRouteHealthAt = std::chrono::steady_clock::time_point{};
  sendControlHello();
  while (true) {
    const auto now = std::chrono::steady_clock::now();
    if (authenticatedRouteSeen && now-lastRouteHealthAt >= std::chrono::seconds(2)) {
      // Silence of authenticated responses, NOT video inactivity or a slow RTT.
      // The shell may reopen an accepted session only after sustained silence.
      lastRouteHealthAt=now;
      std::fprintf(stdout,"SNROUTE_HEALTH controlSilenceMs=%.0f\n",
        std::chrono::duration<double,std::milli>(now-lastPongAt).count());
      std::fflush(stdout);
    }
    if (now - lastPingAt >= pingInterval) {
      lastPingAt = now;
      sendControlPing(++pingSequence);
    }
    if (!helloAcked && now - lastHelloAt >= helloAckTimeout) {
      lastHelloAt = now;
      std::cout << "SNCONTROL_WATCHDOG state=hello-timeout action=resend-hello\n";
      sendControlHello();
    } else if (helloAcked && now - lastPongAt >= pongTimeout) {
      const double silenceMs = std::chrono::duration<double, std::milli>(now - lastPongAt).count();
      if (!controlDegraded || now - lastWatchdogLogAt >= watchdogLogInterval) {
        lastWatchdogLogAt = now;
        std::cout << "SNCONTROL_WATCHDOG state=pong-timeout silenceMs="
                  << std::fixed << std::setprecision(0) << silenceMs
                  << " action=rehandshake\n";
      }
      if (!controlDegraded && gNativeInputSender) {
        sendInputReset("control-pong-timeout");
        gNativeInputSender->setControlAuthenticated(false);
        gNativeInputSender->setPacketAuthEnabled(false);
        gNativeInputSender->setBatchEnabled(false);
      }
      controlDegraded = true;
      helloAcked = false;
      lastHelloAt = now;
      sendControlHello();
    }

    std::string payload;
    bool hasPacket = false;
    sanser::ReceivedControl receivedControl;
    if (fd <= 0) {
      hasPacket = gControlUdpQueue.pop_with_timeout(receivedControl, std::chrono::milliseconds(200));
      if (hasPacket) payload = std::move(receivedControl.payload);
    } else {
      fd_set readSet;
      FD_ZERO(&readSet);
      FD_SET(fd, &readSet);
      timeval timeout{};
      timeout.tv_sec = 0;
      timeout.tv_usec = 200000;
      const int ready = select(fd + 1, &readSet, nullptr, nullptr, &timeout);
      if (ready == 0) continue;
      if (ready < 0) {
        if (errno == EINTR) continue;
        return;
      }
      hasPacket = readControlPayloadFromFd(fd, payload);
    }

    if (!hasPacket) continue;
    const HostControlEvent event = handleHostControlPayload(payload, receivedControl.receivedMicros);
    const auto receivedAt = std::chrono::steady_clock::now();
    if (event == HostControlEvent::HelloAck) {
      helloAcked = true;
      authenticatedRouteSeen = gHostPacketAuthVerified;
      lastPongAt = receivedAt;
      if (controlDegraded) {
        std::cout << "SNCONTROL_WATCHDOG state=recovered action=resume-control\n";
      }
      controlDegraded = false;
    } else if (event == HostControlEvent::Pong) {
      lastPongAt = receivedAt;
      if (controlDegraded) {
        std::cout << "SNCONTROL_WATCHDOG state=recovered action=resume-control\n";
        controlDegraded = false;
      }
    }
  }
}

int listenSnvTcp(std::uint16_t port, std::uint64_t maxPackets) {
  @autoreleasepool {
    ScopedFd server = createTcpListener(port, "SNV1");

    std::cout << "SNV1 TCP listener ready on 0.0.0.0:" << port << "\n";
    std::cout << "Start Windows host with: --encode-pipe h264 --tcp-connect <MAC_IP>:" << port << "\n";

    sockaddr_in peerAddress{};
    socklen_t peerLength = sizeof(peerAddress);
    ScopedFd client(accept(server.get(), reinterpret_cast<sockaddr*>(&peerAddress), &peerLength));
    if (client.get() < 0) {
      throw std::runtime_error("TCP accept failed.");
    }
    configureAcceptedTcpSocket(client.get());

    char peerIp[INET_ADDRSTRLEN]{};
    inet_ntop(AF_INET, &peerAddress.sin_addr, peerIp, sizeof(peerIp));
    std::cout << "SNV1 TCP client connected from " << peerIp << ":" << ntohs(peerAddress.sin_port) << "\n";

    VtH264Decoder decoder;
    DecodeSummary summary;
    while (maxPackets == 0 || summary.packets < maxPackets) {
      SnvPacket packet;
      if (!readSnvPacketFromFd(client.get(), packet)) {
        break;
      }
      processSnvPacket(decoder, summary, packet);
      if (summary.packets % 60 == 0) {
        std::cout << "SNV1 TCP packets=" << summary.packets
                  << " decoded=" << decoder.decodedFrames()
                  << " errors=" << decoder.decodeErrors()
                  << "\n";
      }
    }

    decoder.flush();
    printDecodeSummary("tcp-listen:" + std::to_string(port), summary, decoder);
    if (decoder.decodedFrames() == 0) {
      std::cerr << "No frames decoded from TCP stream yet.\n";
      return 2;
    }
  }
  return 0;
}

} // namespace

@interface SanserMetalView : MTKView {
  NSTrackingArea* _trackingArea;
  NSTimer* _mousePollTimer;
  NSPoint _lastPolledPoint;
  BOOL _hasPolledPoint;
  std::uint32_t _activeMouseButtons;
}
- (void)clearActiveMouseButtons;
@end

@implementation SanserMetalView

- (void)clearActiveMouseButtons {
  _activeMouseButtons = 0;
}

- (BOOL)acceptsFirstResponder {
  return YES;
}

- (BOOL)canBecomeKeyView {
  return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent*)event {
  (void)event;
  return YES;
}

- (NSView*)hitTest:(NSPoint)point {
  return NSPointInRect(point, [self bounds]) ? self : nil;
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (![self window]) {
    [_mousePollTimer invalidate];
    _mousePollTimer = nil;
    _hasPolledPoint = NO;
    return;
  }

  [[self window] makeFirstResponder:self];
  [[self window] setAcceptsMouseMovedEvents:YES];
  if (!_mousePollTimer) {
    __weak SanserMetalView* weakSelf = self;
    _mousePollTimer = [NSTimer timerWithTimeInterval:(1.0 / 120.0)
                                             repeats:YES
                                               block:^(NSTimer*) {
                                                 [weakSelf pollMouseLocation];
                                               }];
    [[NSRunLoop mainRunLoop] addTimer:_mousePollTimer forMode:NSRunLoopCommonModes];
  }
}

- (void)dealloc {
  [_mousePollTimer invalidate];
}

- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  if (_trackingArea) {
    [self removeTrackingArea:_trackingArea];
  }
  _trackingArea = [[NSTrackingArea alloc] initWithRect:[self bounds]
                                               options:NSTrackingMouseMoved
                                                     | NSTrackingMouseEnteredAndExited
                                                     | NSTrackingActiveAlways
                                                     | NSTrackingEnabledDuringMouseDrag
                                                     | NSTrackingInVisibleRect
                                                 owner:self
                                              userInfo:nil];
  [self addTrackingArea:_trackingArea];
}

- (void)mouseEntered:(NSEvent*)event {
  (void)event;
  if(gShortcutInputReleased)return;
  [[self window] makeFirstResponder:self];
  [[self window] setAcceptsMouseMovedEvents:YES];
}

- (void)pollMouseLocation {
  if (gViewOnly || gShortcutInputReleased) return;
  NSWindow* window = [self window];
  if (!window || ![window isVisible] || !window.isKeyWindow || !NSApp.active) return;
  if (gRelativeMouse && gMouseGrabbed) {
    _hasPolledPoint = NO;
    return;
  }

  const NSPoint windowPoint = [window mouseLocationOutsideOfEventStream];
  const NSPoint point = [self convertPoint:windowPoint fromView:nil];
  if (!NSPointInRect(point, [self bounds])) {
    _hasPolledPoint = NO;
    return;
  }

  if (_hasPolledPoint &&
      std::abs(point.x - _lastPolledPoint.x) < 0.5 &&
      std::abs(point.y - _lastPolledPoint.y) < 0.5) {
    return;
  }

  const double scale = backingScaleForView(self);
  const CGFloat dx = _hasPolledPoint ? static_cast<CGFloat>((point.x - _lastPolledPoint.x) * scale) : 0;
  const CGFloat dy = _hasPolledPoint ? static_cast<CGFloat>((_lastPolledPoint.y - point.y) * scale) : 0;
  _lastPolledPoint = point;
  _hasPolledPoint = YES;
  [[self window] makeFirstResponder:self];
  sendNativeInputJson(pointerJsonFromPoint("pointer-move", point, self, 0, dx, dy, gRelativeMouse, false, 0));
}

- (void)keyDown:(NSEvent*)event {
  if ([event keyCode] == kOverlayShortcutKeyCode && ([event modifierFlags] & NSEventModifierFlagControl) &&
      ([event modifierFlags] & NSEventModifierFlagOption)) {
    gOverlayShortcutDown = true;
    if (![event isARepeat]) gOverlayMode = (gOverlayMode.load() + 1) % 3;
    return;
  }
  if (sendCommandShortcut(event)) return;
  if (gViewOnly) { [super keyDown:event]; return; }
  logKeyEvent("key-down", event);
}

- (void)keyUp:(NSEvent*)event {
  if ([event keyCode] == kOverlayShortcutKeyCode && gOverlayShortcutDown) { gOverlayShortcutDown = false; return; }
  logKeyEvent("key-up", event);
}

- (void)flagsChanged:(NSEvent*)event {
  logKeyEvent("modifiers", event);
}

- (BOOL)performKeyEquivalent:(NSEvent*)event {
  if ([event type] == NSEventTypeKeyDown && sendCommandShortcut(event)) return YES;
  return [super performKeyEquivalent:event];
}

- (void)mouseMoved:(NSEvent*)event {
  if(gShortcutInputReleased)return;
  [[self window] makeFirstResponder:self];
  logPointerEvent("pointer-move", event, self, _activeMouseButtons, _activeMouseButtons != 0);
}

- (void)mouseDragged:(NSEvent*)event {
  _activeMouseButtons |= pointerButtonMask([event buttonNumber]);
  logPointerEvent("pointer-move", event, self, _activeMouseButtons, true);
}

- (void)rightMouseDragged:(NSEvent*)event {
  _activeMouseButtons |= pointerButtonMask([event buttonNumber]);
  logPointerEvent("pointer-move", event, self, _activeMouseButtons, true);
}

- (void)otherMouseDragged:(NSEvent*)event {
  _activeMouseButtons |= pointerButtonMask([event buttonNumber]);
  logPointerEvent("pointer-move", event, self, _activeMouseButtons, true);
}

- (void)mouseDown:(NSEvent*)event {
  if(gShortcutInputReleased) {
    if(gViewOnly || gHostCapturePaused.load())return;
    if(gNativeInputSender)gNativeInputSender->resumePhysicalInput();
    gShortcutInputReleased=false;[self clearActiveMouseButtons];
    if(gRelativeMouse)setRelativeMouseGrab(true);
  }
  [[self window] makeFirstResponder:self];
  _activeMouseButtons |= pointerButtonMask([event buttonNumber]);
  logPointerEvent("pointer-down", event, self, _activeMouseButtons, false);
}

- (void)mouseUp:(NSEvent*)event {
  logPointerEvent("pointer-up", event, self, _activeMouseButtons, false);
  _activeMouseButtons &= ~pointerButtonMask([event buttonNumber]);
}

- (void)rightMouseDown:(NSEvent*)event {
  [[self window] makeFirstResponder:self];
  _activeMouseButtons |= pointerButtonMask([event buttonNumber]);
  logPointerEvent("pointer-down", event, self, _activeMouseButtons, false);
}

- (void)rightMouseUp:(NSEvent*)event {
  logPointerEvent("pointer-up", event, self, _activeMouseButtons, false);
  _activeMouseButtons &= ~pointerButtonMask([event buttonNumber]);
}

- (void)otherMouseDown:(NSEvent*)event {
  [[self window] makeFirstResponder:self];
  _activeMouseButtons |= pointerButtonMask([event buttonNumber]);
  logPointerEvent("pointer-down", event, self, _activeMouseButtons, false);
}

- (void)otherMouseUp:(NSEvent*)event {
  logPointerEvent("pointer-up", event, self, _activeMouseButtons, false);
  _activeMouseButtons &= ~pointerButtonMask([event buttonNumber]);
}

- (void)scrollWheel:(NSEvent*)event {
  if (std::abs([event scrollingDeltaX]) < 0.01 && std::abs([event scrollingDeltaY]) < 0.01) return;
  logPointerEvent("wheel", event, self);
}

@end

@interface SanserMetalRenderer : NSObject <MTKViewDelegate>
- (instancetype)initWithDevice:(id<MTLDevice>)device view:(MTKView*)view;
@end

@implementation SanserMetalRenderer {
  id<MTLCommandQueue> _commandQueue;
  id<MTLRenderPipelineState> _pipeline;
  std::chrono::steady_clock::time_point _startedAt;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device view:(MTKView*)view {
  self = [super init];
  if (!self) return nil;

  _startedAt = std::chrono::steady_clock::now();
  _commandQueue = [device newCommandQueue];

  NSString* shaderSource =
    @"#include <metal_stdlib>\n"
     @"using namespace metal;\n"
     @"struct VertexOut { float4 position [[position]]; float2 uv; };\n"
     @"vertex VertexOut vertex_main(uint vid [[vertex_id]]) {\n"
     @"  float2 pos[6] = { {-1,-1}, {1,-1}, {-1,1}, {-1,1}, {1,-1}, {1,1} };\n"
     @"  float2 uv[6] = { {0,1}, {1,1}, {0,0}, {0,0}, {1,1}, {1,0} };\n"
     @"  VertexOut out;\n"
     @"  out.position = float4(pos[vid], 0, 1);\n"
     @"  out.uv = uv[vid];\n"
     @"  return out;\n"
     @"}\n"
     @"fragment float4 fragment_main(VertexOut in [[stage_in]], constant float& time [[buffer(0)]]) {\n"
     @"  float scan = 0.08 * sin((in.uv.y + time * 0.18) * 90.0);\n"
     @"  float3 color = mix(float3(0.02, 0.03, 0.07), float3(0.12, 0.72, 0.58), in.uv.x);\n"
     @"  color += float3(0.42, 0.25, 0.92) * (0.35 + 0.25 * sin(time + in.uv.y * 7.0));\n"
     @"  return float4(color + scan, 1.0);\n"
     @"}\n";

  NSError* error = nil;
  id<MTLLibrary> library = [device newLibraryWithSource:shaderSource options:nil error:&error];
  if (!library) {
    std::cerr << "Metal shader compile failed: " << nsStringToUtf8([error localizedDescription]) << "\n";
    return nil;
  }

  MTLRenderPipelineDescriptor* descriptor = [[MTLRenderPipelineDescriptor alloc] init];
  descriptor.vertexFunction = [library newFunctionWithName:@"vertex_main"];
  descriptor.fragmentFunction = [library newFunctionWithName:@"fragment_main"];
  descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat;

  _pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
  if (!_pipeline) {
    std::cerr << "Metal pipeline creation failed: " << nsStringToUtf8([error localizedDescription]) << "\n";
    return nil;
  }

  return self;
}

- (void)mtkView:(MTKView*)view drawableSizeWillChange:(CGSize)size {
  (void)view;
  (void)size;
}

- (void)drawInMTKView:(MTKView*)view {
  MTLRenderPassDescriptor* pass = [view currentRenderPassDescriptor];
  id<CAMetalDrawable> drawable = [view currentDrawable];
  if (!pass || !drawable) return;

  id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
  id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];

  float time = static_cast<float>(secondsSince(_startedAt));
  [encoder setRenderPipelineState:_pipeline];
  [encoder setFragmentBytes:&time length:sizeof(time) atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
  [encoder endEncoding];

  [commandBuffer presentDrawable:drawable];
  [commandBuffer commit];
}

@end

struct QueuedVideoFrame {
  CVPixelBufferRef pixelBuffer = nullptr;
  std::uint64_t queuedAtMicros = 0;
  std::uint64_t presentAtMicros = 0;
  std::uint64_t sequence = 0;
  std::uint64_t packetSequence = 0;
  std::uint64_t mediaTimestampMicros = 0;
  std::uint64_t durationMicros = 0;
  std::uint64_t hostUnixMicros = 0;
  std::uint64_t decodeSubmittedAtMicros = 0;
};

std::uint64_t normalizedVideoDurationMicros(std::uint64_t durationMicros) {
  if (durationMicros == 0) return 16667;
  return std::clamp<std::uint64_t>(durationMicros, 4000, 50000);
}

std::uint64_t videoPacingTargetDelayMicros(std::uint64_t durationMicros) {
  const std::uint64_t normalized = normalizedVideoDurationMicros(durationMicros);
  return gLatencyPolicy.baseDelay(normalized);
}

std::uint64_t videoPacingAdaptiveDelayMaxMicros(std::uint64_t durationMicros) {
  const std::uint64_t normalized = normalizedVideoDurationMicros(durationMicros);
  return gLatencyPolicy.adaptiveLimit(normalized);
}

std::uint64_t videoPacingMaxLateMicros(std::uint64_t durationMicros) {
  const std::uint64_t normalized = normalizedVideoDurationMicros(durationMicros);
  return std::clamp<std::uint64_t>(normalized * 3, 50000, 120000);
}

@interface SanserVideoRenderer : NSObject <MTKViewDelegate>
- (instancetype)initWithDevice:(id<MTLDevice>)device view:(MTKView*)view;
- (void)submitPixelBuffer:(CVPixelBufferRef)pixelBuffer metadata:(const DecodedVideoFrameMetadata*)metadata;
- (void)schedulePendingDraw;
- (void)scheduleDrawFromCompletion:(BOOL)completion;
- (void)renderCompleted;
#ifdef SANSER_LATENCY_TEST
- (instancetype)initForQueueTest;
- (std::size_t)testQueueSize;
- (std::uint64_t)testQueuedSequence;
- (std::uint64_t)testNewestHoldMicros;
- (void)testBlockGpuWithView:(MTKView*)view;
- (void)testCompleteGpu;
#endif
@end

@implementation SanserVideoRenderer {
  id<MTLDevice> _device;
  id<MTLCommandQueue> _commandQueue;
  id<MTLRenderPipelineState> _pipeline;
  CVMetalTextureCacheRef _textureCache;
  CVPixelBufferRef _currentPixelBuffer;
  std::uint64_t _currentQueuedAtMicros;
  std::deque<QueuedVideoFrame> _frameQueue;
  NSLock* _lock;
  NSTextField* _latencyOverlay;
  __weak MTKView* _renderView;
  dispatch_semaphore_t _renderSlot;
  bool _drawScheduled;
  bool _drawDeferred;
  std::uint64_t _renderBusyDeferrals,_renderCompletionWakeups;
  std::uint64_t _submittedBuffers;
  std::uint64_t _renderedBuffers;
  std::uint64_t _drawCalls;
  std::uint64_t _droppedQueueFrames;
  std::uint64_t _droppedLateFrames;
	  std::uint64_t _coalescedFrames;
	  std::uint64_t _heldForPacing;
	  std::uint64_t _pacingResets;
  std::uint64_t _queuePressurePacingResets;
  std::uint64_t _queuePressureResetLogMicros;
	  std::uint64_t _lastTargetDelayMicros;
  std::uint64_t _adaptiveDelayMicros;
  std::uint64_t _adaptiveIncreases;
  std::uint64_t _adaptiveDecreases;
  std::uint32_t _adaptiveClearWindows;
  std::uint64_t _pacingBaseMediaMicros;
  std::uint64_t _pacingBaseSteadyMicros;
  std::uint64_t _lastSubmittedMediaMicros;
  std::uint64_t _lastSubmittedPacketSequence;
  std::uint64_t _lastDecodedSubmissionMicros;
  double _renderAgeSumMs;
  double _renderAgeMaxMs;
  std::uint64_t _renderAgeSamples;
  double _presentLateSumMs;
  double _presentLateMaxMs;
  std::uint64_t _presentLateSamples;
  bool _pacingTimelineValid;
  std::chrono::steady_clock::time_point _statsStartedAt;
}

#ifdef SANSER_LATENCY_TEST
- (instancetype)initForQueueTest {
  self = [super init];
  if (self) { _lock = [[NSLock alloc] init]; _drawScheduled = true; }
  return self;
}
- (std::size_t)testQueueSize { return _frameQueue.size(); }
- (std::uint64_t)testQueuedSequence { return _frameQueue.empty() ? 0 : _frameQueue.front().packetSequence; }
- (std::uint64_t)testNewestHoldMicros {
  if (_frameQueue.empty()) return 0;
  const QueuedVideoFrame& newest = _frameQueue.back();
  return newest.presentAtMicros > newest.queuedAtMicros ? newest.presentAtMicros - newest.queuedAtMicros : 0;
}
- (void)testBlockGpuWithView:(MTKView*)view {
  _renderView=view; _renderSlot=dispatch_semaphore_create(0); _drawScheduled=false;
}
- (void)testCompleteGpu { dispatch_semaphore_signal(_renderSlot); [self renderCompleted]; }
#endif

- (instancetype)initWithDevice:(id<MTLDevice>)device view:(MTKView*)view {
  self = [super init];
  if (!self) return nil;

  _device = device;
  _commandQueue = [device newCommandQueue];
  _lock = [[NSLock alloc] init];
  _statsStartedAt = std::chrono::steady_clock::now();
  _lastTargetDelayMicros = videoPacingTargetDelayMicros(16667);
  _renderView = view;
  _renderSlot = dispatch_semaphore_create(1);
  _latencyOverlay = [NSTextField labelWithString:@"Waiting for latency measurements…"];
  _latencyOverlay.frame = NSMakeRect(16, view.bounds.size.height - 570, 420, 552);
  _latencyOverlay.autoresizingMask = NSViewMinYMargin | NSViewMaxXMargin;
  _latencyOverlay.font = [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightMedium];
  _latencyOverlay.textColor = NSColor.whiteColor;
  _latencyOverlay.backgroundColor = [NSColor colorWithWhite:0.05 alpha:0.88];
  _latencyOverlay.drawsBackground = YES;
  _latencyOverlay.hidden = gOverlayMode.load() == 0;
  [view addSubview:_latencyOverlay];

  CVReturn cacheResult = CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, device, nullptr, &_textureCache);
  if (cacheResult != kCVReturnSuccess || !_textureCache) {
    std::cerr << "CVMetalTextureCacheCreate failed: " << cacheResult << "\n";
    return nil;
  }

  NSString* shaderSource =
    @"#include <metal_stdlib>\n"
     @"using namespace metal;\n"
     @"struct VertexOut { float4 position [[position]]; float2 uv; };\n"
     @"vertex VertexOut vertex_main(uint vid [[vertex_id]]) {\n"
     @"  float2 pos[6] = { {-1,-1}, {1,-1}, {-1,1}, {-1,1}, {1,-1}, {1,1} };\n"
     @"  float2 uv[6] = { {0,1}, {1,1}, {0,0}, {0,0}, {1,1}, {1,0} };\n"
     @"  VertexOut out;\n"
     @"  out.position = float4(pos[vid], 0, 1);\n"
     @"  out.uv = uv[vid];\n"
     @"  return out;\n"
     @"}\n"
     @"fragment float4 fragment_video(VertexOut in [[stage_in]], texture2d<float> yTex [[texture(0)]], texture2d<float> uvTex [[texture(1)]]) {\n"
     @"  constexpr sampler s(address::clamp_to_edge, filter::linear);\n"
     @"  float y = yTex.sample(s, in.uv).r;\n"
     @"  float2 uv = uvTex.sample(s, in.uv).rg - float2(0.5, 0.5);\n"
     @"  y = max((y - 0.0625) * 1.164383, 0.0);\n"
     @"  float3 rgb;\n"
     @"  rgb.r = y + 1.792741 * uv.y;\n"
     @"  rgb.g = y - 0.213249 * uv.x - 0.532909 * uv.y;\n"
     @"  rgb.b = y + 2.112402 * uv.x;\n"
     @"  return float4(saturate(rgb), 1.0);\n"
     @"}\n";

  NSError* error = nil;
  id<MTLLibrary> library = [device newLibraryWithSource:shaderSource options:nil error:&error];
  if (!library) {
    std::cerr << "Video Metal shader compile failed: " << nsStringToUtf8([error localizedDescription]) << "\n";
    return nil;
  }

  MTLRenderPipelineDescriptor* descriptor = [[MTLRenderPipelineDescriptor alloc] init];
  descriptor.vertexFunction = [library newFunctionWithName:@"vertex_main"];
  descriptor.fragmentFunction = [library newFunctionWithName:@"fragment_video"];
  descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat;

  _pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
  if (!_pipeline) {
    std::cerr << "Video Metal pipeline creation failed: " << nsStringToUtf8([error localizedDescription]) << "\n";
    return nil;
  }

  std::cout << (gLatencyPolicy.ultra
    ? "SNV1_PACING_CONFIG mode=ultra-low-latency baseDelayMs=0 adaptiveMaxMs=4 maxQueue=1\n"
    : "SNV1_PACING_CONFIG mode=media-timeline minDelayMs=6 maxDelayMs=18 adaptiveMaxMs=24 maxQueue=5\n");
  return self;
}

- (void)dealloc {
  [_lock lock];
  if (_currentPixelBuffer) {
    CVPixelBufferRelease(_currentPixelBuffer);
    _currentPixelBuffer = nullptr;
  }
  for (const auto& frame : _frameQueue) {
    if (frame.pixelBuffer) CVPixelBufferRelease(frame.pixelBuffer);
  }
  _frameQueue.clear();
  [_lock unlock];
  if (_textureCache) {
    CFRelease(_textureCache);
    _textureCache = nullptr;
  }
}

- (void)submitPixelBuffer:(CVPixelBufferRef)pixelBuffer metadata:(const DecodedVideoFrameMetadata*)metadata {
  if (!pixelBuffer) return;
  CVPixelBufferRetain(pixelBuffer);
  QueuedVideoFrame frame;
  frame.pixelBuffer = pixelBuffer;
  frame.queuedAtMicros = steadyMicros();
  if (metadata) {
    frame.packetSequence = metadata->sequence;
    frame.mediaTimestampMicros = metadata->timestampMicros;
    frame.durationMicros = metadata->durationMicros;
    frame.hostUnixMicros = metadata->hostUnixMicros;
    frame.decodeSubmittedAtMicros = metadata->decodeSubmittedAtMicros;
  }
  if (frame.decodeSubmittedAtMicros > 0 && frame.queuedAtMicros >= frame.decodeSubmittedAtMicros) {
    const double sample = (frame.queuedAtMicros - frame.decodeSubmittedAtMicros) / 1000.0;
    const double previous = gLiveLatency.decode.load();
    gLiveLatency.decode = previous < 0 ? sample : previous * 0.8 + sample * 0.2;
    gLiveLatency.decodeUpdated = frame.queuedAtMicros;
  }
  frame.durationMicros = normalizedVideoDurationMicros(frame.durationMicros);
  [_lock lock];
  frame.sequence = ++_submittedBuffers;
  if (gLatencyPolicy.ultra && frame.decodeSubmittedAtMicros > 0 &&
      frame.decodeSubmittedAtMicros <= _lastDecodedSubmissionMicros) {
    CVPixelBufferRelease(frame.pixelBuffer);
    ++_droppedLateFrames;
    [_lock unlock];
    return;
  }
  _lastDecodedSubmissionMicros = frame.decodeSubmittedAtMicros;
  const std::uint64_t baseTargetDelayMicros = videoPacingTargetDelayMicros(frame.durationMicros);
  const std::uint64_t targetDelayMicros = baseTargetDelayMicros +
    std::min<std::uint64_t>(_adaptiveDelayMicros, videoPacingAdaptiveDelayMaxMicros(frame.durationMicros));
  const std::uint64_t maxLateMicros = videoPacingMaxLateMicros(frame.durationMicros);
  bool shouldResetTimeline = !_pacingTimelineValid || frame.mediaTimestampMicros == 0;
  if (_lastSubmittedMediaMicros > 0 &&
      frame.mediaTimestampMicros > 0 &&
      frame.mediaTimestampMicros + maxLateMicros < _lastSubmittedMediaMicros) {
    shouldResetTimeline = true;
  }
  if (_lastSubmittedPacketSequence > 0 &&
      frame.packetSequence > 0 &&
      frame.packetSequence + 1 < _lastSubmittedPacketSequence) {
    shouldResetTimeline = true;
  }

  if (shouldResetTimeline) {
    _pacingTimelineValid = frame.mediaTimestampMicros > 0;
    _pacingBaseMediaMicros = frame.mediaTimestampMicros;
    _pacingBaseSteadyMicros = frame.queuedAtMicros + targetDelayMicros;
    _pacingResets += 1;
  }

  if (_pacingTimelineValid && frame.mediaTimestampMicros >= _pacingBaseMediaMicros) {
    frame.presentAtMicros = _pacingBaseSteadyMicros + (frame.mediaTimestampMicros - _pacingBaseMediaMicros);
    if (frame.queuedAtMicros > frame.presentAtMicros + maxLateMicros) {
      _pacingBaseMediaMicros = frame.mediaTimestampMicros;
      _pacingBaseSteadyMicros = frame.queuedAtMicros + targetDelayMicros;
      frame.presentAtMicros = _pacingBaseSteadyMicros;
      _pacingResets += 1;
    }
  } else {
    frame.presentAtMicros = frame.queuedAtMicros + targetDelayMicros;
  }

  const std::uint64_t timelinePresentMicros = frame.presentAtMicros;
  frame.presentAtMicros = gLatencyPolicy.presentAt(frame.queuedAtMicros, timelinePresentMicros, _adaptiveDelayMicros, targetDelayMicros);
  if (!gLatencyPolicy.ultra && frame.presentAtMicros < timelinePresentMicros && frame.mediaTimestampMicros > 0) {
    // The sender timeline ran ahead of arrivals; follow this frame from now on.
    _pacingTimelineValid = true;
    _pacingBaseMediaMicros = frame.mediaTimestampMicros;
    _pacingBaseSteadyMicros = frame.presentAtMicros;
    _pacingResets += 1;
  }
  _lastTargetDelayMicros = targetDelayMicros;
	  if (frame.mediaTimestampMicros > 0) _lastSubmittedMediaMicros = frame.mediaTimestampMicros;
	  if (frame.packetSequence > 0) _lastSubmittedPacketSequence = frame.packetSequence;
  const std::size_t queueDepthBeforeSubmit = _frameQueue.size();
  std::uint64_t queuePressureCoalesced = 0;
  bool queuePressureReset = false;
	  auto frameIsNewerThan = [&](const QueuedVideoFrame& queued) {
    if (frame.decodeSubmittedAtMicros > 0 && queued.decodeSubmittedAtMicros > 0) {
      return frame.decodeSubmittedAtMicros > queued.decodeSubmittedAtMicros;
    }
	    if (frame.packetSequence > 0 && queued.packetSequence > 0) {
	      return frame.packetSequence > queued.packetSequence;
    }
    if (frame.mediaTimestampMicros > 0 && queued.mediaTimestampMicros > 0) {
      return frame.mediaTimestampMicros > queued.mediaTimestampMicros;
    }
    return frame.sequence > queued.sequence;
  };
	  auto dropQueuedFrontAsCoalesced = [&]() {
	    if (_frameQueue.front().pixelBuffer) CVPixelBufferRelease(_frameQueue.front().pixelBuffer);
	    _frameQueue.pop_front();
	    _coalescedFrames += 1;
    queuePressureCoalesced += 1;
	  };
  // Decode callbacks may complete out of order. Do not replace a newer image
  // with an older one. Local decode submission order survives sender restarts.
  if (gLatencyPolicy.ultra && !_frameQueue.empty() && !frameIsNewerThan(_frameQueue.back())) {
    CVPixelBufferRelease(frame.pixelBuffer);
    _droppedLateFrames += 1;
    [_lock unlock];
    return;
  }
  const std::size_t lowLatencyQueueDepth = gLatencyPolicy.ultra ? 1 : 2;
  while (!_frameQueue.empty() && frameIsNewerThan(_frameQueue.front())) {
    const bool queueIsDeep = _frameQueue.size() >= lowLatencyQueueDepth;
    const bool frontIsAlreadyLate = frame.queuedAtMicros > _frameQueue.front().presentAtMicros &&
      frame.queuedAtMicros - _frameQueue.front().presentAtMicros > (maxLateMicros / 2);
	    if (!queueIsDeep && !frontIsAlreadyLate) {
	      break;
	    }
    queuePressureReset = true;
	    dropQueuedFrontAsCoalesced();
	  }
  if ((queuePressureReset || queueDepthBeforeSubmit >= 3) &&
      !_frameQueue.empty() &&
      frameIsNewerThan(_frameQueue.front())) {
    while (!_frameQueue.empty() && frameIsNewerThan(_frameQueue.front())) {
      dropQueuedFrontAsCoalesced();
    }
    queuePressureReset = true;
  }

  if (queuePressureReset) {
    const std::uint64_t lowLatencyDelayMicros = baseTargetDelayMicros;
    frame.presentAtMicros = frame.queuedAtMicros + lowLatencyDelayMicros;
    if (frame.mediaTimestampMicros > 0) {
      _pacingTimelineValid = true;
      _pacingBaseMediaMicros = frame.mediaTimestampMicros;
      _pacingBaseSteadyMicros = frame.presentAtMicros;
    } else {
      _pacingTimelineValid = false;
    }
    _pacingResets += 1;
    _queuePressurePacingResets += 1;
    if (_queuePressureResetLogMicros == 0 ||
        frame.queuedAtMicros - _queuePressureResetLogMicros > 250000) {
      _queuePressureResetLogMicros = frame.queuedAtMicros;
      std::cout << "SNV1_RENDER_QUEUE_RESET reason=queue-pressure"
                << " queueBefore=" << queueDepthBeforeSubmit
                << " coalescedNow=" << queuePressureCoalesced
                << " targetDelayMs=" << std::fixed << std::setprecision(1)
                << (static_cast<double>(targetDelayMicros) / 1000.0)
                << " lowLatencyDelayMs=" << (static_cast<double>(lowLatencyDelayMicros) / 1000.0)
                << " packetSequence=" << frame.packetSequence
                << "\n";
    }
  }

	  _frameQueue.push_back(frame);
  const std::size_t maxQueueDepth = gLatencyPolicy.ultra ? 1 : 5;
  while (_frameQueue.size() > maxQueueDepth) {
    if (_frameQueue.front().pixelBuffer) CVPixelBufferRelease(_frameQueue.front().pixelBuffer);
    _frameQueue.pop_front();
    _droppedQueueFrames += 1;
  }
  [_lock unlock];
  [self schedulePendingDraw];
}

- (void)schedulePendingDraw {
  [self scheduleDrawFromCompletion:NO];
}

- (void)scheduleDrawFromCompletion:(BOOL)completion {
  [_lock lock];
  if(!gLatencyPolicy.ultra || _drawScheduled || (_frameQueue.empty() && !_drawDeferred)) {
    [_lock unlock]; return;
  }
  _drawScheduled=true;
  if(completion) ++_renderCompletionWakeups;
  const auto now=steadyMicros();
  const auto due=_frameQueue.empty() ? now : _frameQueue.front().presentAtMicros;
  const auto delay=due>now ? due-now : 0;
  [_lock unlock];
  void (^draw)(void)=^{
    [self->_lock lock];
    self->_drawScheduled = false;
    [self->_lock unlock];
    [self->_renderView draw];
  };
  if(delay) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,static_cast<int64_t>(delay*1000)),dispatch_get_main_queue(),draw);
  else dispatch_async(dispatch_get_main_queue(),draw);
}

- (void)renderCompleted {
  // A decoder callback may already have attempted a draw while the GPU slot
  // was occupied. Wake that newest frame now instead of waiting for a timer.
  [self scheduleDrawFromCompletion:YES];
}

- (void)mtkView:(MTKView*)view drawableSizeWillChange:(CGSize)size {
  (void)view;
  (void)size;
}

- (void)drawInMTKView:(MTKView*)view {
  [_lock lock];
  if (dispatch_semaphore_wait(_renderSlot, DISPATCH_TIME_NOW) != 0) {
    if(!_frameQueue.empty()) { _drawDeferred=true; ++_renderBusyDeferrals; }
    [_lock unlock]; return;
  }
  _drawDeferred=false;
  [_lock unlock];
  MTLRenderPassDescriptor* pass = [view currentRenderPassDescriptor];
  id<CAMetalDrawable> drawable = [view currentDrawable];
  if (!pass || !drawable) { dispatch_semaphore_signal(_renderSlot); return; }

  CVPixelBufferRef pixelBuffer = nullptr;
  [_lock lock];
  _drawCalls += 1;
  const std::uint64_t nowMicrosValue = steadyMicros();
  while (_frameQueue.size() > 1 &&
         nowMicrosValue > _frameQueue.front().presentAtMicros &&
         nowMicrosValue - _frameQueue.front().presentAtMicros > videoPacingMaxLateMicros(_frameQueue.front().durationMicros)) {
    if (_frameQueue.front().pixelBuffer) CVPixelBufferRelease(_frameQueue.front().pixelBuffer);
    _frameQueue.pop_front();
    _droppedLateFrames += 1;
  }

  if (!_frameQueue.empty()) {
    const bool ready = nowMicrosValue >= _frameQueue.front().presentAtMicros
                    || _frameQueue.size() >= 4;
    if (ready) {
      QueuedVideoFrame frame = _frameQueue.front();
      _frameQueue.pop_front();
      if (_currentPixelBuffer) CVPixelBufferRelease(_currentPixelBuffer);
      _currentPixelBuffer = frame.pixelBuffer;
      _currentQueuedAtMicros = frame.queuedAtMicros;
      _renderedBuffers += 1;
      if (nowMicrosValue >= frame.presentAtMicros) {
        const double presentLateMs = static_cast<double>(nowMicrosValue - frame.presentAtMicros) / 1000.0;
        _presentLateSumMs += presentLateMs;
        _presentLateMaxMs = std::max(_presentLateMaxMs, presentLateMs);
        _presentLateSamples += 1;
      }
      if (nowMicrosValue > _currentQueuedAtMicros) {
        const double frameAgeMs = static_cast<double>(nowMicrosValue - _currentQueuedAtMicros) / 1000.0;
        _renderAgeSumMs += frameAgeMs;
        _renderAgeMaxMs = std::max(_renderAgeMaxMs, frameAgeMs);
        _renderAgeSamples += 1;
      }
    } else {
      _heldForPacing += 1;
    }
  }

  if (_currentPixelBuffer) {
    pixelBuffer = CVPixelBufferRetain(_currentPixelBuffer);
  }
  [_lock unlock];

  id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
  if (!commandBuffer) {
    if (pixelBuffer) CVPixelBufferRelease(pixelBuffer);
    dispatch_semaphore_signal(_renderSlot);
    return;
  }
  id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];

  if (pixelBuffer && CVPixelBufferGetPlaneCount(pixelBuffer) >= 2) {
    const std::size_t width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0);
    const std::size_t height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0);
    const std::size_t uvWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1);
    const std::size_t uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1);

    CVMetalTextureRef yTextureRef = nullptr;
    CVMetalTextureRef uvTextureRef = nullptr;
    CVReturn yResult = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                 _textureCache,
                                                                 pixelBuffer,
                                                                 nullptr,
                                                                 MTLPixelFormatR8Unorm,
                                                                 width,
                                                                 height,
                                                                 0,
                                                                 &yTextureRef);
    CVReturn uvResult = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                  _textureCache,
                                                                  pixelBuffer,
                                                                  nullptr,
                                                                  MTLPixelFormatRG8Unorm,
                                                                  uvWidth,
                                                                  uvHeight,
                                                                  1,
                                                                  &uvTextureRef);
    if (yResult == kCVReturnSuccess && uvResult == kCVReturnSuccess && yTextureRef && uvTextureRef) {
      id<MTLTexture> yTexture = CVMetalTextureGetTexture(yTextureRef);
      id<MTLTexture> uvTexture = CVMetalTextureGetTexture(uvTextureRef);
      [encoder setRenderPipelineState:_pipeline];
      [encoder setFragmentTexture:yTexture atIndex:0];
      [encoder setFragmentTexture:uvTexture atIndex:1];
      [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    }
    if (yTextureRef) CFRelease(yTextureRef);
    if (uvTextureRef) CFRelease(uvTextureRef);
  }

  [encoder endEncoding];
  [commandBuffer presentDrawable:drawable];
  const auto renderSlot = _renderSlot;
  __weak SanserVideoRenderer* weakRenderer=self;
  [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
    if (pixelBuffer) CVPixelBufferRelease(pixelBuffer);
    dispatch_semaphore_signal(renderSlot);
    SanserVideoRenderer* renderer=weakRenderer;
    [renderer renderCompleted];
    if (completed.status == MTLCommandBufferStatusCompleted && completed.GPUEndTime >= completed.GPUStartTime) {
      gLiveLatency.renderGpu = (completed.GPUEndTime - completed.GPUStartTime) * 1000.0;
    }
  }];
  [commandBuffer commit];


  const auto statsNow = std::chrono::steady_clock::now();
  const double statsSeconds = std::chrono::duration<double>(statsNow - _statsStartedAt).count();
  if (statsSeconds >= 1.0) {
    std::uint64_t draws = 0;
    std::uint64_t rendered = 0;
    std::size_t queueDepth = 0;
	    std::uint64_t droppedQueue = 0;
	    std::uint64_t droppedLate = 0;
	    std::uint64_t coalesced = 0;
	    std::uint64_t held = 0;
	    std::uint64_t pacingReset = 0;
    std::uint64_t queuePressureReset = 0;
    std::uint64_t renderBusyDeferrals=0,renderCompletionWakeups=0;
	    double targetDelayMs = 0.0;
    double avgRenderAgeMs = -1.0;
    double maxRenderAgeMs = 0.0;
    double avgPresentLateMs = -1.0;
    double maxPresentLateMs = 0.0;
    double adaptiveDelayMs = 0.0;
    std::uint64_t adaptiveUp = 0;
    std::uint64_t adaptiveDown = 0;

    [_lock lock];
    draws = _drawCalls;
    rendered = _renderedBuffers;
    queueDepth = _frameQueue.size();
	    droppedQueue = _droppedQueueFrames;
	    droppedLate = _droppedLateFrames;
	    coalesced = _coalescedFrames;
	    held = _heldForPacing;
	    pacingReset = _pacingResets;
    queuePressureReset = _queuePressurePacingResets;
    renderBusyDeferrals=_renderBusyDeferrals; renderCompletionWakeups=_renderCompletionWakeups;
    _renderBusyDeferrals=_renderCompletionWakeups=0;
	    targetDelayMs = static_cast<double>(_lastTargetDelayMicros) / 1000.0;
    avgRenderAgeMs = _renderAgeSamples > 0
      ? _renderAgeSumMs / static_cast<double>(_renderAgeSamples)
      : -1.0;
    maxRenderAgeMs = _renderAgeMaxMs;
    avgPresentLateMs = _presentLateSamples > 0
      ? _presentLateSumMs / static_cast<double>(_presentLateSamples)
      : -1.0;
    maxPresentLateMs = _presentLateMaxMs;
	    const bool renderCongested = droppedQueue > 0 ||
	      droppedLate > 0 ||
	      coalesced > 0 ||
	      queueDepth >= 4 ||
      pacingReset > 1 ||
      queuePressureReset > 0 ||
	      (avgPresentLateMs >= 0.0 && avgPresentLateMs > 9.0) ||
      maxPresentLateMs > 20.0 ||
      maxRenderAgeMs > 85.0;
    const bool renderClear = rendered > 0 &&
	      droppedQueue == 0 &&
	      droppedLate == 0 &&
	      coalesced == 0 &&
	      queueDepth <= 1 &&
      pacingReset == 0 &&
      queuePressureReset == 0 &&
	      (avgPresentLateMs < 0.0 || avgPresentLateMs < 4.0) &&
      maxPresentLateMs < 12.0 &&
      maxRenderAgeMs < 55.0;
    const std::uint64_t oldAdaptiveDelayMicros = _adaptiveDelayMicros;
    if (renderCongested && !gLatencyPolicy.ultra) {
      _adaptiveClearWindows = 0;
      _adaptiveDelayMicros = std::min<std::uint64_t>(_adaptiveDelayMicros + 2000, gLatencyPolicy.ultra ? 4000 : 24000);
      if (_adaptiveDelayMicros != oldAdaptiveDelayMicros) {
        _adaptiveIncreases += 1;
      }
    } else if (renderClear) {
      _adaptiveClearWindows += 1;
      if (_adaptiveClearWindows >= 3 && _adaptiveDelayMicros > 0) {
        _adaptiveDelayMicros = _adaptiveDelayMicros > 1000 ? _adaptiveDelayMicros - 1000 : 0;
        _adaptiveClearWindows = 0;
        if (_adaptiveDelayMicros != oldAdaptiveDelayMicros) {
          _adaptiveDecreases += 1;
        }
      }
    } else {
      _adaptiveClearWindows = 0;
    }
    if (_adaptiveDelayMicros != oldAdaptiveDelayMicros) {
      _pacingTimelineValid = false;
      std::cout << "SNV1_RENDER_ADAPT adaptiveDelayMs="
                << std::fixed << std::setprecision(1)
                << (static_cast<double>(_adaptiveDelayMicros) / 1000.0)
                << " previousMs=" << (static_cast<double>(oldAdaptiveDelayMicros) / 1000.0)
                << " reason=" << (renderCongested ? "congested" : "clear")
	                << " droppedQueue=" << droppedQueue
	                << " droppedLate=" << droppedLate
	                << " coalesced=" << coalesced
	                << " queueDepth=" << queueDepth
                << " avgPresentLateMs=" << avgPresentLateMs
                << " maxPresentLateMs=" << maxPresentLateMs
                << "\n";
    }
    adaptiveDelayMs = static_cast<double>(_adaptiveDelayMicros) / 1000.0;
    adaptiveUp = _adaptiveIncreases;
    adaptiveDown = _adaptiveDecreases;
    _drawCalls = 0;
    _renderedBuffers = 0;
	    _droppedQueueFrames = 0;
	    _droppedLateFrames = 0;
	    _coalescedFrames = 0;
	    _heldForPacing = 0;
	    _pacingResets = 0;
    _queuePressurePacingResets = 0;
	    _adaptiveIncreases = 0;
    _adaptiveDecreases = 0;
    _renderAgeSumMs = 0.0;
    _renderAgeMaxMs = 0.0;
    _renderAgeSamples = 0;
    _presentLateSumMs = 0.0;
    _presentLateMaxMs = 0.0;
    _presentLateSamples = 0;
    _statsStartedAt = statsNow;
    [_lock unlock];

    std::cout << "SNV1_RENDER_STATS draws=" << draws
              << " rendered=" << rendered
	              << " queueDepth=" << queueDepth
	              << " droppedQueue=" << droppedQueue
	              << " droppedLate=" << droppedLate
	              << " coalesced=" << coalesced
	              << " held=" << held
	              << " pacingReset=" << pacingReset
              << " queuePressureReset=" << queuePressureReset
              << " renderBusyDeferrals=" << renderBusyDeferrals
              << " renderCompletionWakeups=" << renderCompletionWakeups
	              << std::fixed << std::setprecision(1)
              << " targetDelayMs=" << targetDelayMs
              << " adaptiveDelayMs=" << adaptiveDelayMs
              << " adaptiveUp=" << adaptiveUp
              << " adaptiveDown=" << adaptiveDown
              << " renderGpuMs=" << gLiveLatency.renderGpu.load()
              << " avgRenderAgeMs=" << avgRenderAgeMs
              << " maxRenderAgeMs=" << maxRenderAgeMs
              << " avgPresentLateMs=" << avgPresentLateMs
              << " maxPresentLateMs=" << maxPresentLateMs
              << "\n";

    const int overlayMode = gOverlayMode.load();
    bool overlayFull = overlayMode == 2;
    _latencyOverlay.hidden = overlayMode == 0;
    const auto now = steadyMicros();
    const bool hostFresh = now - gLiveLatency.hostUpdated.load() < 3000000;
    const bool decodeFresh = now - gLiveLatency.decodeUpdated.load() < 3000000;
    NSMutableAttributedString* overlay = [[NSMutableAttributedString alloc] initWithString:
      gLatencyPolicy.ultra ? @"ULTRA LOW LATENCY · Ctrl+Opt+8\n" : @"LATENCY · Ctrl+Opt+8\n"];
    auto row = [&](NSString* name, double value, double budget) {
      NSString* text = value >= 0 && std::isfinite(value)
        ? [NSString stringWithFormat:@"%-16s %6.1f ms\n", name.UTF8String, value]
        : [NSString stringWithFormat:@"%-16s      —\n", name.UTF8String];
      [overlay appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:
        @{NSForegroundColorAttributeName: value > budget ? NSColor.systemRedColor : NSColor.whiteColor}]];
    };
    row(@"Capture work", hostFresh ? gLiveLatency.capture.load() : -1, 5);
    row(@"Capture wait", hostFresh ? gLiveLatency.captureWait.load() : -1, std::numeric_limits<double>::infinity());
    row(@"Encode", hostFresh ? gLiveLatency.encode.load() : -1, 5);
    row(@"Send total", hostFresh ? gLiveLatency.send.load() : -1, 5);
    row(@"Pacing wait", hostFresh ? gLiveLatency.pacingWait.load() : -1, 5);
    row(@"Timer overshoot", hostFresh ? gLiveLatency.pacingOvershoot.load() : -1, 1);
    const bool timingFresh = now - gLiveLatency.controlTimingUpdated.load() < 3000000;
    row(@"Control app RTT", timingFresh ? gLiveLatency.controlApp.load() : (hostFresh ? gLiveLatency.rtt.load() : -1), 30);
    row(@"Socket RTT", timingFresh ? gLiveLatency.controlSocket.load() : -1, 25);
    const bool echoFresh = now - gLiveLatency.echoUpdated.load() < 3000000;
    row(@"UDP echo RTT*", echoFresh ? gLiveLatency.echoRtt.load() : -1, 25);
    row(@"Echo host hold", echoFresh ? gLiveLatency.echoHostHold.load() : -1, 3);
    row(@"Wire RTT est.*", timingFresh ? gLiveLatency.wireEstimate.load() : -1, 25);
    row(@"Mac send queue", timingFresh ? gLiveLatency.macSendQueue.load() : -1, 3);
    row(@"Host recv queue", timingFresh ? gLiveLatency.hostControlQueue.load() : -1, 3);
    row(@"Host ctrl work", timingFresh ? gLiveLatency.hostControlWork.load() : -1, 5);
    row(@"Host send lock", timingFresh ? gLiveLatency.hostControlSendLock.load() : -1, 1);
    row(@"Host send call", timingFresh ? gLiveLatency.hostControlSendCall.load() : -1, 2);
    row(@"Mac recv queue", timingFresh ? gLiveLatency.macReceiveQueue.load() : -1, 3);
    row(@"UDP video queue", now - gLiveLatency.receiveQueueUpdated.load() < 3000000 ? gLiveLatency.receiveVideoQueueMax.load() : -1, 5);
    row(@"Arrival jitter", decodeFresh ? gLiveLatency.jitter.load() : -1, 4);
    row(@"Decode", decodeFresh ? gLiveLatency.decode.load() : -1, 5);
    row(@"Frame queue", avgRenderAgeMs, 4);
    row(@"Render GPU", decodeFresh ? gLiveLatency.renderGpu.load() : -1, 4);
    row(@"Input ACK RTT", now - gLiveLatency.inputUpdated.load() < 3000000 ? gLiveLatency.inputRtt.load() : -1, 15);
    row(@"Host input", now - gLiveLatency.inputUpdated.load() < 3000000 ? gLiveLatency.hostInput.load() : -1, 5);
    if (gLatencyPolicy.ultra && hostFresh && gLiveLatency.gpuInput.load() == 0) {
      [overlay appendAttributedString:[[NSAttributedString alloc] initWithString:@"⚠ CPU FALLBACK — higher latency\n" attributes:
        @{NSForegroundColorAttributeName:NSColor.systemOrangeColor, NSFontAttributeName:[NSFont boldSystemFontOfSize:15]}]];
      _latencyOverlay.hidden = NO;
      overlayFull = true;
    }
    [overlay appendAttributedString:[[NSAttributedString alloc] initWithString:@"* Includes OS queues / receive scheduling\nLocal timings; excludes display scan-out"]];
    if (!overlayFull) {
      // Everyday view: three numbers a person can act on, red only when over
      // the same budgets as the full table.
      overlay = [[NSMutableAttributedString alloc] initWithString:@" "];
      auto item = [&](NSString* name, double value, double budget, bool last) {
        NSString* text = value >= 0 && std::isfinite(value)
          ? [NSString stringWithFormat:@"%@ %.0f ms%@", name, value, last ? @" " : @"  ·  "]
          : [NSString stringWithFormat:@"%@ —%@", name, last ? @" " : @"  ·  "];
        [overlay appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:
          @{NSForegroundColorAttributeName: value > budget ? NSColor.systemRedColor : NSColor.whiteColor}]];
      };
      item(@"Ping", timingFresh ? gLiveLatency.controlApp.load() : (hostFresh ? gLiveLatency.rtt.load() : -1), 30, false);
      item(@"Jitter", decodeFresh ? gLiveLatency.jitter.load() : -1, 4, false);
      item(@"Decode", decodeFresh ? gLiveLatency.decode.load() : -1, 5, true);
    }
    _latencyOverlay.attributedStringValue = overlay;
    if (hostFresh && gHostCapturePaused.load()) {
      HostHelperFailure failure;
      { std::lock_guard lock(gHostHelperMutex); failure=gHostHelperFailure; }
      const auto text=std::string("Screen capture temporarily unavailable.\nWindows may be showing UAC, a locked screen,\nor switching displays.\n\nWaiting for the desktop to return…")+hostHelperFailureText(failure);
      _latencyOverlay.attributedStringValue = [[NSAttributedString alloc]
        initWithString:[NSString stringWithUTF8String:text.c_str()]
        attributes:@{NSForegroundColorAttributeName:NSColor.systemOrangeColor}];
      _latencyOverlay.hidden = NO;
      overlayFull = true;
    }
    if (NSView* overlayParent = _latencyOverlay.superview) {
      const CGFloat top = overlayParent.bounds.size.height;
      _latencyOverlay.frame = overlayFull ? NSMakeRect(16, top - 570, 420, 552) : NSMakeRect(16, top - 42, 400, 24);
    }

    const ControlRttWindow controlRtt = takeControlRttWindow();
    std::ostringstream feedback;
    feedback << std::fixed << std::setprecision(1)
             << "{\"type\":\"stream-stats\""
             << ",\"source\":\"render\""
             << ",\"rttMs\":" << controlRtt.avgMs
             << ",\"rttMaxMs\":" << controlRtt.maxMs
             << ",\"rttSmoothedMs\":" << controlRtt.smoothedMs
             << ",\"rttSamples\":" << controlRtt.samples
             << ",\"draws\":" << draws
             << ",\"rendered\":" << rendered
             << ",\"queueDepth\":" << queueDepth
	             << ",\"droppedQueue\":" << droppedQueue
	             << ",\"droppedLate\":" << droppedLate
	             << ",\"coalesced\":" << coalesced
	             << ",\"held\":" << held
	             << ",\"pacingReset\":" << pacingReset
             << ",\"queuePressureReset\":" << queuePressureReset
	             << ",\"targetDelayMs\":" << targetDelayMs
             << ",\"adaptiveDelayMs\":" << adaptiveDelayMs
             << ",\"adaptiveUp\":" << adaptiveUp
             << ",\"adaptiveDown\":" << adaptiveDown
             << ",\"avgRenderAgeMs\":" << avgRenderAgeMs
             << ",\"maxRenderAgeMs\":" << maxRenderAgeMs
             << ",\"avgPresentLateMs\":" << avgPresentLateMs
             << ",\"maxPresentLateMs\":" << maxPresentLateMs
             << "}";
    const bool feedbackSent = sendNativeInputJson(feedback.str());
    std::cout << "SNV1_RENDER_FEEDBACK sent=" << boolText(feedbackSent)
	              << " source=render"
	              << " pressureFields=droppedQueue,droppedLate,coalesced,presentLate,queueDepth,adaptiveDelay\n";
  }
}

@end

namespace {

void submitFrameToVideoRenderer(void* context,
                                CVImageBufferRef imageBuffer,
                                const DecodedVideoFrameMetadata& metadata) {
  auto* renderer = (__bridge SanserVideoRenderer*)context;
  [renderer submitPixelBuffer:(CVPixelBufferRef)imageBuffer metadata:&metadata];
}

void startDedicatedControlListener(std::uint16_t controlPort,
                                   std::shared_ptr<NativeInputSender> inputSender) {
  if (controlPort == 0) return;
  auto controlServer = std::make_shared<ScopedFd>(createTcpListener(controlPort, "SNINPUT control"));
  std::cout << "SNINPUT dedicated control listener ready on 0.0.0.0:" << controlPort << "\n";
  std::thread controlWorker([controlServer, inputSender, controlPort]() {
    while (true) {
      sockaddr_in peerAddress{};
      socklen_t peerLength = sizeof(peerAddress);
      ScopedFd control(accept(controlServer->get(), reinterpret_cast<sockaddr*>(&peerAddress), &peerLength));
      if (control.get() < 0) {
        std::cerr << "SNINPUT control accept failed on port " << controlPort << ".\n";
        return;
      }
      configureAcceptedTcpSocket(control.get());

      char peerIp[INET_ADDRSTRLEN]{};
      inet_ntop(AF_INET, &peerAddress.sin_addr, peerIp, sizeof(peerIp));
      std::cout << "SNINPUT dedicated control connected from "
                << peerIp << ":" << ntohs(peerAddress.sin_port) << "\n";
      if (inputSender) {
        inputSender->setFd(control.get());
      }
      serviceControlSocket(control.get());
      if (inputSender) {
        inputSender->clearFd(control.get());
      }
      std::cout << "SNINPUT dedicated control disconnected; waiting for reconnect.\n";
    }
  });
  controlWorker.detach();
}

void listenUdpAudio(std::uint16_t audioPort,
                    double audioJitterMs,
                    std::shared_ptr<AudioQueuePcmPlayer> player,
                    std::shared_ptr<AvSyncClock> avSyncClock) {
  if (!player) return;
  const bool useQueue = (audioPort == 0);
  @autoreleasepool {
    try {
      ScopedFd server;
      if (!useQueue) {
        server = createUdpListener(audioPort, "SNA1 audio");
        std::cout << "SNA1 audio listener ready on 0.0.0.0:" << audioPort
                  << " mediaCrypto=" << boolText(gMediaCryptoEnabled)
                  << "\n";
      } else {
        std::cout << "SNA1 audio queue receiver ready (multiplexed UDP)"
                  << " mediaCrypto=" << boolText(gMediaCryptoEnabled)
                  << "\n";
      }

      AudioJitterBuffer jitter(player, avSyncClock, audioJitterMs);
      // Opus already has a 10ms sequence/reorder playout reserve. Retain A/V
      // synchronization and bounded device submission without a second reserve.
      AudioJitterBuffer opusJitter(player,avSyncClock,0);
      sanser::audio::ReceiveWorker opusReceiver([&](sanser::audio::Decoded decoded) {
        AudioPayloadPacket packet; packet.sequence=decoded.sequence; packet.mediaEpoch=decoded.generation;
        packet.hostUnixMicros=decoded.unixMicros; packet.sampleRate=48000; packet.channels=2; packet.frameCount=240;
        packet.payload.resize(decoded.samples.size()*sizeof(float));
        for(std::size_t i=0;i<decoded.samples.size();++i) { const float value=decoded.samples[i]/32768.0F; std::memcpy(packet.payload.data()+i*sizeof(float),&value,sizeof(value)); }
        packet.receivedAt=std::chrono::steady_clock::now(); opusJitter.push(std::move(packet));
      });
      bool receivingOpus=false;
      std::uint64_t opusMediaGeneration=0,opusEpoch=UINT64_MAX,opusGeneration=0;
      std::cout << "SNA1_JITTER_CONFIG targetMs=" << std::fixed << std::setprecision(1)
                << jitter.targetJitterMs()
                << "\n";
      std::cout << "SNAV_SYNC audioLeadHoldMs=90.0 audioLagDropMs=180.0 clock=video-host-unix-ewma\n";
      std::cout << "SNAV_DRIFT mode=soft-resample deadbandMs=12.0 fullScaleMs=120.0 maxAdjustPct=1.25\n";

      std::array<std::uint8_t, 65536> datagramBuffer{};
      UdpAudioStats stats;
      UdpPeerLock audioPeerLock("SNA1");
      auto statsStartedAt = std::chrono::steady_clock::now();
      auto lastDatagramAt=statsStartedAt,lastValidAt=statsStartedAt;
      // Report independently of successful decode. Otherwise every rejected
      // packet (or a stopped sender) hides its own failure behind a continue.
      const auto reportStats=[&] {
        const auto statsNow = std::chrono::steady_clock::now();
        const double statsSeconds = std::chrono::duration<double>(statsNow - statsStartedAt).count();
        if (statsSeconds >= 1.0) {
          const AudioJitterStats jitterStats = receivingOpus ? opusJitter.takeStats() : jitter.takeStats();
          const auto opusStats=opusReceiver.stats();
          const auto outputStats=player->stats();
          const double avgAgeMs = jitterStats.ageSamples > 0
            ? jitterStats.ageSumMs / static_cast<double>(jitterStats.ageSamples)
            : -1.0;
          const double avgAvLeadMs = jitterStats.avLeadSamples > 0
            ? jitterStats.avLeadSumMs / static_cast<double>(jitterStats.avLeadSamples)
            : 0.0;
          const double avgDriftRatio = jitterStats.driftSamples > 0
            ? jitterStats.driftRatioSum / static_cast<double>(jitterStats.driftSamples)
            : 1.0;
          std::ostringstream line;
          line << std::fixed << std::setprecision(1)
               << "SNA1_AUDIO_STATS datagrams=" << stats.datagrams
               << " audioReceiveIdleMs=" << std::chrono::duration_cast<std::chrono::milliseconds>(statsNow-lastDatagramAt).count()
               << " audioValidIdleMs=" << std::chrono::duration_cast<std::chrono::milliseconds>(statsNow-lastValidAt).count()
               << " opusDecoded=" << opusStats.decoded << " opusPlc=" << opusStats.concealed
               << " opusLate=" << opusStats.late << " opusReordered=" << opusStats.reordered << " opusDropped=" << opusStats.dropped << " opusErrors=" << opusStats.errors
               << " opusFreshnessResets=" << opusStats.freshnessResets
               << " played=" << jitterStats.submittedPackets
               << " frames=" << jitterStats.submittedFrames
               << " outputSubmittedFrames=" << outputStats.submittedFrames
               << " outputCompletedFrames=" << outputStats.completedFrames
               << " outputSignalFrames=" << outputStats.signalFrames
               << " outputQueuedFrames=" << outputStats.queuedFrames
               << " outputStarts=" << outputStats.starts
               << " outputRecoveries=" << outputStats.recoveries
               << " outputRouteChanges=" << outputStats.routeChanges
               << " outputConverterErrors=" << outputStats.converterErrors
               << " outputClockStalls=" << outputStats.clockStalls
               << " outputErrors=" << outputStats.errors
               << " outputQueueDrops=" << outputStats.drops
               << " outputLastError=" << outputStats.lastError
               << std::setprecision(5)
               << " outputGain=" << outputStats.gain
               << " outputMeterPeak=" << outputStats.meterPeak
               << " outputGainRestores=" << outputStats.gainRestores
               << std::setprecision(1)
               << " lost=" << jitterStats.lostPackets
               << " reorder=" << jitterStats.reorderedPackets
               << " dup=" << jitterStats.duplicatePackets
               << " stale=" << jitterStats.staleDrops
               << " lateDrop=" << jitterStats.latencyDrops
               << " underflow=" << jitterStats.underflows
               << " queueDrop=" << jitterStats.queueDrops
               << " resets=" << jitterStats.resets
               << " generationResets=" << jitterStats.generationResets
               << " epochSequenceResets=" << jitterStats.epochSequenceResets
               << " avHold=" << jitterStats.avHoldDecisions
               << " avDrop=" << jitterStats.avSyncDrops
               << " avClockMiss=" << jitterStats.avClockMisses
               << " malformed=" << stats.malformed
               << " auth=" << stats.authDatagrams
               << " pcm16=" << stats.pcm16Datagrams
               << " authRejected=" << stats.authRejected
               << " replayRejected=" << stats.replayRejected
               << " peerRejected=" << stats.peerRejected
               << " rekeyGrace=" << stats.rekeyGrace
               << " rekeyGraceAccepted=" << stats.rekeyGraceAccepted
               << " epochStaleDrop=" << jitterStats.epochStaleDrops
               << " epochGracePlayed=" << jitterStats.epochGraceSubmitted
               << " bufferMs=" << jitterStats.bufferMs
               << " queued=" << jitterStats.queuedPackets;
          if (jitterStats.avLeadSamples > 0) {
            line << " avLeadMs=" << avgAvLeadMs
                 << " avMinMs=" << jitterStats.avLeadMinMs
                 << " avMaxMs=" << jitterStats.avLeadMaxMs;
          } else {
            line << " avLeadMs=-- avMinMs=-- avMaxMs=--";
          }
          if (jitterStats.driftSamples > 0) {
            line << std::setprecision(2)
                 << " driftPct=" << ((avgDriftRatio - 1.0) * 100.0)
                 << " driftMinPct=" << ((jitterStats.driftRatioMin - 1.0) * 100.0)
                 << " driftMaxPct=" << ((jitterStats.driftRatioMax - 1.0) * 100.0)
                 << std::setprecision(1)
                 << " driftFrames=" << jitterStats.driftFrameDelta;
          } else {
            line << " driftPct=-- driftMinPct=-- driftMaxPct=-- driftFrames=0";
          }
          if (avgAgeMs >= 0.0) {
            line << " avgAgeMs=" << avgAgeMs
                 << " maxAgeMs=" << jitterStats.ageMaxMs;
          } else {
            line << " avgAgeMs=-- maxAgeMs=--";
          }
          std::cerr << line.str() << "\n";

          stats = {};
          statsStartedAt = statsNow;
        }
      };
      while (true) {
        reportStats();
        std::vector<std::uint8_t> queuePacket;
        ssize_t received = 0;
        UdpEndpoint peerAddress{};
        peerAddress.length = sizeof(peerAddress.address);
        if (useQueue) {
          if (!gAudioUdpQueue.pop_with_timeout(queuePacket,std::chrono::milliseconds(200))) {
            if(gAudioUdpQueue.stopped()) break;
            continue;
          }
          if (queuePacket.size() > datagramBuffer.size()) {
            continue;
          }
          std::memcpy(datagramBuffer.data(), queuePacket.data(), queuePacket.size());
          received = static_cast<ssize_t>(queuePacket.size());
        } else {
          pollfd descriptor{server.get(),POLLIN,0};
          const int ready=poll(&descriptor,1,200);
          if(ready==0) continue;
          if(ready<0) { if(errno==EINTR) continue; throw std::runtime_error("SNA1 UDP poll failed."); }
          received = recvfrom(server.get(),
                              datagramBuffer.data(),
                              datagramBuffer.size(),
                              0,
                              reinterpret_cast<sockaddr*>(&peerAddress.address),
                              &peerAddress.length);
          if (received < 0) {
            if (errno == EINTR) continue;
            throw std::runtime_error("SNA1 UDP receive failed.");
          }
          if (received == 0) continue;
        }

        const std::uint64_t mediaGeneration = gMediaPeerGeneration.load(std::memory_order_relaxed);
        audioPeerLock.observeGeneration(mediaGeneration);
        jitter.resetForMediaGeneration(mediaGeneration);
        if (!useQueue && audioPeerLock.isLocked() && !audioPeerLock.acceptKnownPeer(peerAddress)) {
          stats.peerRejected += 1;
          continue;
        }
        stats.datagrams += 1;
        lastDatagramAt=std::chrono::steady_clock::now();
        std::uint8_t* data = datagramBuffer.data();
        const std::size_t size = static_cast<std::size_t>(received);
        if (size < sizeof(AudioPacketHeader)) {
          stats.malformed += 1;
          continue;
        }
        const bool pcm16Audio = std::memcmp(data, "SNA3", 4) == 0 ||
          std::memcmp(data, "SNA4", 4) == 0;
        const bool opusAudio=std::memcmp(data,"SNA5",4)==0 || std::memcmp(data,"SNA6",4)==0;
        const bool authenticatedAudio = std::memcmp(data, "SNA2", 4) == 0 ||
          std::memcmp(data, "SNA4", 4) == 0 || std::memcmp(data,"SNA6",4)==0;
        ResolvedMediaCrypto audioCrypto;
        std::uint64_t audioAuthSeq = 0;
        std::uint64_t audioAuthEpoch = 0;
        std::uint64_t packetMediaEpoch = 0;
        bool packetRekeyGrace = false;
        if (authenticatedAudio) {
          audioAuthSeq = size >= sizeof(AudioAuthenticatedPacketHeader)
            ? readLe64Raw(data + offsetof(AudioAuthenticatedPacketHeader, authSeq))
            : 0;
          audioAuthEpoch = size >= sizeof(AudioAuthenticatedPacketHeader)
            ? readLe64Raw(data + offsetof(AudioAuthenticatedPacketHeader, authEpoch))
            : 0;
          audioCrypto = resolveMediaCryptoForEpoch(audioAuthEpoch, false);
          if (size < sizeof(AudioAuthenticatedPacketHeader) ||
              !audioCrypto.enabled ||
              !verifyUdpDatagramMac(audioCrypto.authKey,
                                    "audio",
                                    std::span<const std::uint8_t>(data, size),
                                    offsetof(AudioAuthenticatedPacketHeader, authTag))) {
            stats.authRejected += 1;
            continue;
          }
          stats.authDatagrams += 1;
          if (audioCrypto.rekeyGrace) {
            stats.rekeyGrace += 1;
          }
          packetMediaEpoch = audioAuthEpoch;
          packetRekeyGrace = audioCrypto.rekeyGrace;
        } else if (std::memcmp(data, "SNA1", 4) == 0 ||
                   std::memcmp(data, "SNA3", 4) == 0 || std::memcmp(data,"SNA5",4)==0) {
          if (!gExpectedSessionToken.empty()) {
            stats.authRejected += 1;
            continue;
          }
        } else {
          stats.malformed += 1;
          continue;
        }

        const std::uint16_t headerSize = readLe16Raw(data + 4);
        const std::uint16_t channels = readLe16Raw(data + 6);
        const std::uint32_t sampleRate = readLe32Raw(data + 8);
        const std::uint32_t frameCount = readLe32Raw(data + 12);
        const std::uint64_t sequence = readLe64Raw(data + 16);
        const std::uint64_t hostUnixMicros = readLe64Raw(data + 24);
        const std::uint32_t payloadSize = readLe32Raw(data + 32);
        const std::size_t sampleCount = static_cast<std::size_t>(frameCount)
          * static_cast<std::size_t>(channels);
        const std::size_t wireBytesPerSample = pcm16Audio ? sizeof(std::int16_t) : sizeof(float);
        const std::size_t expectedWirePayloadBytes = opusAudio ? payloadSize : sampleCount * wireBytesPerSample;
        const std::uint32_t maxFramesPerPacket = std::max<std::uint32_t>(1, sampleRate / 10);

        if (headerSize < (authenticatedAudio ? sizeof(AudioAuthenticatedPacketHeader) : sizeof(AudioPacketHeader)) ||
            headerSize > size ||
            payloadSize == 0 ||
            static_cast<std::size_t>(headerSize) + payloadSize != size ||
            channels == 0 ||
            channels > 8 ||
            sampleRate < 8000 ||
            sampleRate > 384000 ||
            frameCount == 0 ||
            frameCount > maxFramesPerPacket ||
            (opusAudio && (sampleRate!=48000 || channels!=2 || frameCount!=240 || payloadSize<=20 || payloadSize>1020)) ||
            expectedWirePayloadBytes == 0 ||
            static_cast<std::size_t>(payloadSize) != expectedWirePayloadBytes) {
          stats.malformed += 1;
          continue;
        }
        if (!acceptAudioPeer(audioPeerLock,useQueue,peerAddress)) {
          stats.peerRejected += 1;
          continue;
        }
        if (authenticatedAudio) {
          if (!audioCrypto.enabled) {
            stats.authRejected += 1;
            continue;
          }
          MediaReplayWindow& replayWindow = audioCrypto.rekeyGrace
            ? gPreviousAudioMediaReplay
            : gAudioMediaReplay;
          if (!replayWindow.accept(audioAuthEpoch, audioAuthSeq)) {
            stats.replayRejected += 1;
            continue;
          }
          chacha20Xor(data + headerSize,
                      expectedWirePayloadBytes,
                      audioCrypto.cryptoKey,
                      "audio",
                      audioAuthSeq);
          if (audioCrypto.rekeyGrace) {
            stats.rekeyGraceAccepted += 1;
          }
        }

        lastValidAt=std::chrono::steady_clock::now();
        const auto* payload = data + headerSize;
        if(opusMediaGeneration!=mediaGeneration) {
          opusMediaGeneration=mediaGeneration; opusEpoch=UINT64_MAX; receivingOpus=false;
          opusReceiver.reset(++opusGeneration); opusJitter.discardAudio();
        }
        if(opusAudio) {
          if(packetRekeyGrace) continue; // Never roll the decoder back to a retired epoch.
          auto packet=sanser::audio::unpack({payload,payloadSize});
          if(!packet || packet->sequence!=sequence) { ++stats.malformed; continue; }
          if(opusEpoch!=packetMediaEpoch) {
            opusEpoch=packetMediaEpoch; opusReceiver.reset(++opusGeneration); opusJitter.discardAudio();
          }
          if(!receivingOpus) { jitter.discardAudio(); receivingOpus=true; std::cout<<"SNA1_AUDIO_CODEC codec=opus rate=48000 channels=2 frameMs=5 bitrate=96000"<<std::endl; }
          packet->unixMicros=hostUnixMicros;
          opusReceiver.push(std::move(*packet),opusGeneration);
        } else if(!receivingOpus) {
        AudioPayloadPacket packet;
        packet.sequence = sequence;
        packet.mediaEpoch = packetMediaEpoch;
        packet.hostUnixMicros = hostUnixMicros;
        packet.sampleRate = sampleRate;
        packet.channels = channels;
        packet.frameCount = frameCount;
        packet.rekeyGrace = packetRekeyGrace;
        if (pcm16Audio) {
          packet.payload.resize(sampleCount * sizeof(float));
          for (std::size_t sampleIndex = 0; sampleIndex < sampleCount; ++sampleIndex) {
            const std::uint16_t rawSample = readLe16Raw(payload + sampleIndex * sizeof(std::int16_t));
            const std::int32_t signedSample = rawSample >= 0x8000u
              ? static_cast<std::int32_t>(rawSample) - 0x10000
              : static_cast<std::int32_t>(rawSample);
            const float floatSample = static_cast<float>(signedSample) / 32768.0f;
            std::memcpy(packet.payload.data() + sampleIndex * sizeof(float),
                        &floatSample,
                        sizeof(floatSample));
          }
          stats.pcm16Datagrams += 1;
        } else {
          packet.payload.assign(payload, payload + expectedWirePayloadBytes);
        }
        packet.receivedAt = std::chrono::steady_clock::now();
        jitter.push(std::move(packet));
        }


      }
    } catch (const std::exception& error) {
      std::cerr << "SNA1 audio listener error: " << error.what() << "\n";
    }
  }
}

void decodeTcpStreamToRenderer(std::uint16_t port,
                               std::uint16_t controlPort,
                               std::uint16_t audioPort,
                               std::uint64_t maxPackets,
                               void* retainedRendererContext,
                               std::shared_ptr<NativeInputSender> inputSender,
                               std::shared_ptr<AvSyncClock> avSyncClock) {
  @autoreleasepool {
    try {
      ScopedFd server = createTcpListener(port, "SNV1 render");

      std::cout << "SNV1 Metal render listener ready on 0.0.0.0:" << port << "\n";
      std::cout << "Start Windows host with: --encode-pipe h264 --tcp-connect <MAC_IP>:" << port;
      if (controlPort > 0) {
        std::cout << " --control-connect <MAC_IP>:" << controlPort;
        startDedicatedControlListener(controlPort, inputSender);
      }
      if (audioPort > 0) {
        std::cout << " --audio-udp-connect <MAC_IP>:" << audioPort;
      }
      std::cout << "\n";

      std::uint64_t totalPackets = 0;
      while (maxPackets == 0 || totalPackets < maxPackets) {
        sockaddr_in peerAddress{};
        socklen_t peerLength = sizeof(peerAddress);
        ScopedFd client(accept(server.get(), reinterpret_cast<sockaddr*>(&peerAddress), &peerLength));
        if (client.get() < 0) {
          throw std::runtime_error("TCP accept failed.");
        }
        configureAcceptedTcpSocket(client.get());

        char peerIp[INET_ADDRSTRLEN]{};
        inet_ntop(AF_INET, &peerAddress.sin_addr, peerIp, sizeof(peerIp));
        std::cout << "SNV1 render client connected from " << peerIp << ":" << ntohs(peerAddress.sin_port) << "\n";
        if (inputSender && controlPort == 0) {
          inputSender->setFd(client.get());
          std::cout << "SNINPUT fallback control enabled on render TCP socket.\n";
        } else if (inputSender) {
          std::cout << "SNINPUT waiting for dedicated control socket.\n";
        }

        VtH264Decoder decoder(submitFrameToVideoRenderer, retainedRendererContext);
        DecodeSummary summary;
        ClientStreamStats stats;
        std::uint64_t lastFeedbackDecodeErrors = 0;
        std::uint64_t lastNoParameterSkipped = 0;
        std::uint64_t lastEmptySampleSkipped = 0;
        try {
          while (maxPackets == 0 || totalPackets < maxPackets) {
          SnvPacket packet;
          if (!readSnvPacketFromFd(client.get(), packet)) {
            break;
          }
	          if (avSyncClock) avSyncClock->observeVideoPacket(packet.hostUnixMicros);
            const std::uint64_t droppedBeforeObserve = stats.windowDropped;
	          stats.observe(packet);
            if (stats.windowDropped > droppedBeforeObserve) {
              sendKeyframeRequest("tcp-sequence-gap-immediate",
                                  packet.sequence,
                                  stats.windowDropped - droppedBeforeObserve,
                                  decoder.decodeErrors(),
                                  std::chrono::milliseconds(350));
            }
	          std::string latencyDropReason;
	          if (stats.shouldDropBeforeDecode(packet, latencyDropReason)) {
	            recordSkippedSnvPacket(summary, packet);
	          } else {
	            const std::uint64_t decodeWorkStartedAt = steadyMicros();
	            processSnvPacket(decoder, summary, packet);
	            stats.observeDecodeWork(packet.durationMicros, steadyMicros() - decodeWorkStartedAt);
	          }
	          totalPackets += 1;
          if (summary.packets == 1 || summary.packets % 30 == 0) {
            maybeRequestDecoderRecoveryKeyframe("tcp-render",
                                                 summary,
                                                 decoder,
                                                 lastNoParameterSkipped,
                                                 lastEmptySampleSkipped);
          }
          if (summary.packets % 60 == 0) {
            std::cout << "SNV1 render packets=" << summary.packets
                      << " total=" << totalPackets
                      << " decoded=" << decoder.decodedFrames()
                      << " errors=" << decoder.decodeErrors()
                      << "\n";
            const double avgAgeMs = stats.ageSamples > 0
              ? stats.ageSumMs / static_cast<double>(stats.ageSamples)
              : -1.0;
            const double decodeAvgMs = stats.decodeWorkSamples > 0
              ? stats.decodeWorkSumMs / static_cast<double>(stats.decodeWorkSamples)
              : -1.0;
            const std::uint64_t currentDecodeErrors = decoder.decodeErrors();
            const std::uint64_t decodeErrorDelta = currentDecodeErrors >= lastFeedbackDecodeErrors
              ? currentDecodeErrors - lastFeedbackDecodeErrors
              : currentDecodeErrors;
            std::ostringstream statLine;
            statLine << std::fixed << std::setprecision(1)
                     << "SNV1_CLIENT_STATS packets=" << stats.windowPackets
                     << " decoded=" << decoder.decodedFrames()
                     << " dropped=" << stats.windowDropped
                     << " totalDropped=" << stats.totalDropped
	                     << " decodeErrors=" << currentDecodeErrors
	                     << " jitterMs=" << stats.jitterMs
	                     << " decodeAvgMs=" << decodeAvgMs
	                     << " decodeMaxMs=" << stats.decodeWorkMaxMs
	                     << " decodeOverBudget=" << stats.decodeWorkOverBudget
	                     << " latencyDropped=" << stats.latencyDropped
	                     << " keyframeWaitDropped=" << stats.keyframeWaitDropped
	                     << " latencyKeyframeReq=" << stats.latencyKeyframeRequests
	                     << " latencyKeyframeSuppress=" << stats.latencyKeyframeSuppressed
	                     << " latencyLateMaxMs=" << stats.latencyLateMaxMs;
            if (avgAgeMs >= 0.0) {
              statLine << " avgAgeMs=" << avgAgeMs
                       << " maxAgeMs=" << stats.ageMaxMs;
            } else {
              statLine << " avgAgeMs=-- maxAgeMs=--";
            }
            std::cout << statLine.str() << "\n";

	            if (stats.keyframeWaitDropped > 0) {
	              bool suppressed = false;
	              const bool sent = sendKeyframeRequest("await-keyframe",
	                                                    summary.lastSequence,
	                                                    stats.keyframeWaitDropped,
	                                                    currentDecodeErrors,
	                                                    std::chrono::milliseconds(650),
	                                                    &suppressed);
	              stats.observeLatencyKeyframeRequest(sent, suppressed);
	            } else if (stats.latencyDropped > 0) {
	              bool suppressed = false;
	              const bool sent = sendKeyframeRequest("client-latency-drop",
	                                                    summary.lastSequence,
	                                                    stats.latencyDropped,
	                                                    currentDecodeErrors,
	                                                    std::chrono::milliseconds(1000),
	                                                    &suppressed);
	              stats.observeLatencyKeyframeRequest(sent, suppressed);
	            } else if (stats.windowDropped > 0) {
	              sendKeyframeRequest("tcp-sequence-gap",
	                                  summary.lastSequence,
	                                  stats.windowDropped,
                                  currentDecodeErrors,
                                  std::chrono::milliseconds(350));
            } else if (decodeErrorDelta > 0) {
              sendKeyframeRequest("decode-error",
                                  summary.lastSequence,
                                  decodeErrorDelta,
                                  currentDecodeErrors);
            }

            const ControlRttWindow controlRtt = takeControlRttWindow();
            const double lossPct = packetLossPercent(stats.windowDropped, stats.windowPackets);
            std::ostringstream feedback;
            feedback << std::fixed << std::setprecision(1)
                     << "{\"type\":\"stream-stats\""
                     << ",\"source\":\"tcp\""
                     << ",\"packets\":" << stats.windowPackets
                     << ",\"decoded\":" << decoder.decodedFrames()
                     << ",\"dropped\":" << stats.windowDropped
                     << ",\"totalDropped\":" << stats.totalDropped
                     << ",\"lossPercent\":" << lossPct
                     << ",\"rttMs\":" << controlRtt.avgMs
                     << ",\"rttMaxMs\":" << controlRtt.maxMs
                     << ",\"rttSmoothedMs\":" << controlRtt.smoothedMs
                     << ",\"rttSamples\":" << controlRtt.samples
                     << ",\"decodeErrors\":" << currentDecodeErrors
                     << ",\"jitterMs\":" << stats.jitterMs
                     << ",\"avgAgeMs\":" << avgAgeMs
                     << ",\"maxAgeMs\":" << (avgAgeMs >= 0.0 ? stats.ageMaxMs : -1.0)
                     << ",\"decodeAvgMs\":" << decodeAvgMs
	                     << ",\"decodeMaxMs\":" << stats.decodeWorkMaxMs
	                     << ",\"decodeSamples\":" << stats.decodeWorkSamples
	                     << ",\"decodeOverBudget\":" << stats.decodeWorkOverBudget
	                     << ",\"latencyDropped\":" << stats.latencyDropped
	                     << ",\"totalLatencyDropped\":" << stats.totalLatencyDropped
	                     << ",\"keyframeWaitDropped\":" << stats.keyframeWaitDropped
	                     << ",\"latencyKeyframeRequests\":" << stats.latencyKeyframeRequests
	                     << ",\"latencyKeyframeSuppressed\":" << stats.latencyKeyframeSuppressed
	                     << ",\"latencyLateMaxMs\":" << stats.latencyLateMaxMs
	                     << "}";
            sendNativeInputJson(feedback.str());
            lastFeedbackDecodeErrors = currentDecodeErrors;
            stats.resetWindow();
          }
          }
        } catch (const std::exception& error) {
          std::cerr << "SNV1 render client rejected: " << error.what() << "\n";
        }

        decoder.flush();
        printDecodeSummary("tcp-render:" + std::to_string(port), summary, decoder);
        if (inputSender && controlPort == 0) {
          inputSender->clearFd(client.get());
        }
        std::cout << "SNV1 render client disconnected; listener stays open for reconnect.\n";
      }
    } catch (const std::exception& error) {
      std::cerr << "SNV1 render listener error: " << error.what() << "\n";
    }

    CFRelease((CFTypeRef)retainedRendererContext);
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSApp terminate:nil];
    });
  }
}

// A successful NAT probe is not proof that the native host is sending video.
// One owner reads the socket. Only fixed-size diagnostic HMAC runs here;
// media reassembly/decryption and decoder work remain on the consumer.
// The socket outlives this object; destruction joins before the owner closes it.
class UdpReceivePump {
public:
  struct Datagram {
    std::array<std::uint8_t, kMaxUdpVideoDatagramBytes + 1> bytes{};
    std::size_t size = 0;
    UdpEndpoint peer{};
    std::uint64_t receivedMicros = 0;
  };
  struct Window {
    std::size_t depth = 0, highWater = 0;
    std::uint64_t samples = 0;
    double ageSumMs = 0, ageMaxMs = 0;
  };
  std::atomic<std::uint64_t> raw{0}, unexpectedPeer{0}, control{0}, video{0};
  std::atomic<std::uint64_t> dropped{0}, expired{0}, oversized{0};
  std::atomic<std::uint64_t> receiveTransientErrors{0};

  UdpReceivePump(int fd, bool multiplexed, const UdpEndpoint* peer,
                 std::size_t capacity = 1024, std::uint64_t maxAgeMicros = 50000,
                 const std::string& echoToken = {},decltype(&::recvfrom) receiveFunction = ::recvfrom)
      : fd_(fd), multiplexed_(multiplexed), hasPeer_(peer != nullptr),
        peer_(peer ? *peer : UdpEndpoint{}), capacity_(std::clamp<std::size_t>(capacity, 1, 1024)),
        maxAgeMicros_(std::max<std::uint64_t>(1, maxAgeMicros)),receiveFunction_(receiveFunction) {
    if (hasPeer_ && multiplexed_ && !echoToken.empty()) {
      std::uint64_t nonce = 0;
      do { arc4random_buf(&nonce, sizeof(nonce)); } while (!nonce);
      try { echo_ = std::make_unique<sanser::echo::Client>(echoToken, nonce); }
      catch (...) { std::cerr << "UDP echo diagnostics unavailable\n"; }
    }
    worker_ = std::thread([this] { receiveLoop(); });
  }
  ~UdpReceivePump() { stop(); }
  UdpReceivePump(const UdpReceivePump&) = delete;
  UdpReceivePump& operator=(const UdpReceivePump&) = delete;

  void stop() {
    stopped_ = true;
    ready_.notify_all();
    if (worker_.joinable()) worker_.join();
  }
  bool pop(Datagram& value, std::chrono::milliseconds timeout) {
    std::unique_lock<std::mutex> lock(mutex_);
    ready_.wait_for(lock, timeout, [&] { return stopped_ || !error_.empty() || !queue_.empty(); });
    if (!error_.empty()) throw std::runtime_error(error_);
    const auto now = steadyMicros();
    expireLocked(now);
    if (queue_.empty() || stopped_) return false;
    value = std::move(queue_.front());
    queue_.pop_front();
    const double age = (now - value.receivedMicros) / 1000.0;
    ++window_.samples;
    window_.ageSumMs += age;
    window_.ageMaxMs = std::max(window_.ageMaxMs, age);
    return true;
  }
  std::optional<sanser::echo::Sample> takeEchoSample() {
    std::lock_guard<std::mutex> lock(mutex_);
    return std::exchange(echoSample_, std::nullopt);
  }
  Window takeWindow() {
    std::lock_guard<std::mutex> lock(mutex_);
    Window result = window_;
    result.depth = queue_.size();
    window_ = {};
    window_.highWater = queue_.size();
    return result;
  }
private:
  void expireLocked(std::uint64_t now) {
    while (!queue_.empty() && now - queue_.front().receivedMicros > maxAgeMicros_) {
      queue_.pop_front(); ++dropped; ++expired;
    }
  }
  void receiveLoop() {
    try {
      while (!stopped_) {
        if (echo_) {
          try {
            if (auto probe = echo_->prepare(steadyMicros())) {
              const auto before = steadyMicros();
              echo_->sending(before);
              const auto sent = sendto(fd_, probe->data(), probe->size(), MSG_DONTWAIT,
                reinterpret_cast<const sockaddr*>(&peer_.address), peer_.length);
              echo_->sent(sent == static_cast<ssize_t>(probe->size()), steadyMicros() - before);
            }
          } catch (...) { echo_.reset(); }
        }
        pollfd readable{fd_, POLLIN, 0};
        const int ready = poll(&readable, 1, 10);
        if (stopped_) break;
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || (readable.revents & (POLLHUP | POLLNVAL)))
          throw std::runtime_error("UDP receive pump socket failed.");
        if (!ready) continue;
        if(readable.revents & POLLERR) {
          int error=0; socklen_t size=sizeof(error);
          if(getsockopt(fd_,SOL_SOCKET,SO_ERROR,&error,&size)!=0 ||
              (error && sanser::udp::receiveFailure(error)==sanser::udp::ReceiveFailure::Fatal))
            throw std::runtime_error("UDP receive pump socket failed.");
          if(error) ++receiveTransientErrors;
          // Reading SO_ERROR consumes pending datagram errors. A brief route
          // failure must not permanently kill video/control demultiplexing.
          if(!(readable.revents & POLLIN)) { std::this_thread::sleep_for(std::chrono::milliseconds(1)); continue; }
        }
        Datagram packet;
        packet.peer.length = sizeof(packet.peer.address);
        const auto received = receiveFunction_(fd_, packet.bytes.data(), packet.bytes.size(), MSG_DONTWAIT,
          reinterpret_cast<sockaddr*>(&packet.peer.address), &packet.peer.length);
        packet.receivedMicros = steadyMicros(); // T5 stays at the actual socket read.
        if (received < 0) {
          const auto action=sanser::udp::receiveFailure(errno);
          if(action==sanser::udp::ReceiveFailure::Idle) continue;
          if(action==sanser::udp::ReceiveFailure::Retry) {
            ++receiveTransientErrors;
            std::this_thread::sleep_for(std::chrono::milliseconds(1)); continue;
          }
          throw std::runtime_error("UDP receive pump read failed.");
        }
        if (!received) continue;
        ++raw;
        if (hasPeer_ && !sameUdpPeer(packet.peer, peer_)) { ++unexpectedPeer; continue; }
        if (static_cast<std::size_t>(received) > kMaxUdpVideoDatagramBytes) { ++oversized; continue; }
        packet.size = static_cast<std::size_t>(received);
        if (multiplexed_) {
          const auto type = packet.bytes[0];
          if (type == sanser::echo::kLane) {
            if (echo_) {
              try {
                if (auto sample = echo_->receive(std::span(packet.bytes).first(packet.size), packet.receivedMicros)) {
                  gLiveLatency.echoRtt = sample->rttMs;
                  gLiveLatency.echoHostHold = sample->hostHoldMs;
                  gLiveLatency.echoUpdated = packet.receivedMicros;
                  // Logging is done by the video consumer, never by the socket reader.
                  std::lock_guard<std::mutex> lock(mutex_);
                  echoSample_ = *sample;
                }
              } catch (...) { echo_.reset(); }
            }
            continue;
          }
          if (type == 0x02) {
            ++control;
            gControlUdpQueue.push({std::string(reinterpret_cast<const char*>(packet.bytes.data()+1),
                                              packet.size-1), packet.receivedMicros});
            continue;
          }
          if (type == 0x01) {
            gAudioUdpQueue.push(std::vector<std::uint8_t>(packet.bytes.begin()+1,
                                                         packet.bytes.begin()+packet.size));
            continue;
          }
          if (type != 0x00) continue;
        }
        ++video;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          expireLocked(packet.receivedMicros);
          if (queue_.size() >= capacity_) { queue_.pop_front(); ++dropped; }
          queue_.push_back(std::move(packet));
          window_.highWater = std::max(window_.highWater, queue_.size());
        }
        ready_.notify_one();
      }
    } catch (const std::exception& error) {
      std::lock_guard<std::mutex> lock(mutex_);
      error_ = error.what();
    }
    ready_.notify_all();
  }
  std::unique_ptr<sanser::echo::Client> echo_;
  std::optional<sanser::echo::Sample> echoSample_;
  const int fd_;
  const bool multiplexed_, hasPeer_;
  const UdpEndpoint peer_;
  const std::size_t capacity_;
  const std::uint64_t maxAgeMicros_;
  decltype(&::recvfrom) receiveFunction_=::recvfrom;
  std::atomic<bool> stopped_{false};
  std::mutex mutex_;
  std::condition_variable ready_;
  std::deque<Datagram> queue_;
  Window window_;
  std::string error_;
  std::thread worker_;
};

// Bound startup only for a negotiated connection; standalone listeners may wait
// for a host indefinitely. Once decoded, an idle desktop is not a startup error.
struct UdpVideoStartup {
  using Clock = std::chrono::steady_clock;
  Clock::time_point startedAt;
  Clock::time_point reportedAt;
  bool enabled;
  bool decoded = false;
  std::uint64_t rawDatagrams = 0;
  std::uint64_t unexpectedPeer = 0;
  std::uint64_t controlDatagrams = 0;
  std::uint64_t videoDatagrams = 0;
  std::uint64_t completed = 0;
  std::uint64_t authRejected = 0;
  Clock::time_point lastRecoveryAt{};

  bool recoveryDue(std::uint64_t decodedFrames, Clock::time_point now = Clock::now()) {
    if (!enabled || decoded || decodedFrames > 0 || videoDatagrams == 0 ||
        now - startedAt < std::chrono::seconds(1) ||
        (lastRecoveryAt != Clock::time_point{} && now - lastRecoveryAt < std::chrono::seconds(1))) return false;
    lastRecoveryAt = now;
    return true;
  }

  explicit UdpVideoStartup(bool negotiated, Clock::time_point now = Clock::now())
      : startedAt(now), reportedAt(now), enabled(negotiated) {}

  const char* failure(std::uint64_t decodedFrames, Clock::time_point now = Clock::now()) {
    decoded = decoded || decodedFrames > 0;
    if (!enabled || decoded || now - startedAt < std::chrono::seconds(20)) return nullptr;
    if (rawDatagrams == 0)
      return "[startup:no-udp] No UDP packets received from the host within 20 seconds. Check the Windows Host error and firewall, then retry the connection.";
    if (rawDatagrams == unexpectedPeer)
      return "[startup:unexpected-peer] UDP packets arrived only from an unexpected peer. Retry the connection to negotiate fresh endpoints.";
    if (videoDatagrams == 0)
      return "[startup:no-video] UDP traffic arrived but no video arrived within 20 seconds. Check the Windows Host capture/encoder error, then retry.";
    if (authRejected > 0 && completed == 0)
      return "[startup:auth-rejected] Video authentication failed before the first frame. Retry the connection on both devices to refresh session credentials.";
    if (completed == 0)
      return "[startup:incomplete-video] Video fragments arrived but no complete video packet was recovered within 20 seconds. Retry the connection and check packet loss.";
    return "[startup:decode-failed] Video packets arrived but no frame could be decoded within 20 seconds. Check the host encoder and retry the connection.";
  }

  void report(bool timedOut, std::uint64_t decodedFrames) const {
    // Numeric, bounded diagnostics only: no addresses, credentials or input.
    std::cout << "SNU1_STARTUP rawDatagrams=" << rawDatagrams
              << " unexpectedPeer=" << unexpectedPeer
              << " controlDatagrams=" << controlDatagrams
              << " videoDatagrams=" << videoDatagrams
              << " completed=" << completed << " authRejected=" << authRejected
              << " decoded=" << decodedFrames << " startupTimeout=" << (timedOut ? 1 : 0) << std::endl;
  }
};

void decodeUdpStreamToRenderer(std::uint16_t port,
                               std::uint16_t controlPort,
                               std::uint16_t audioPort,
                               std::uint64_t maxPackets,
                               void* retainedRendererContext,
                               std::shared_ptr<NativeInputSender> inputSender,
                               std::shared_ptr<AvSyncClock> avSyncClock,
                               const std::string& udpConnect = "") {
  @autoreleasepool {
    try {
      const bool isSingleSocket = (controlPort == 0 && audioPort == 0);
      UdpEndpoint negotiatedPeer{};
      bool hasNegotiatedPeer = false;
      if (isSingleSocket && !udpConnect.empty()) {
        negotiatedPeer = resolveUdpAddress(udpConnect);
        hasNegotiatedPeer = true;
      }
      const int udpFamily = hasNegotiatedPeer ? negotiatedPeer.address.ss_family : AF_INET;
      ScopedFd server = createUdpListener(port, "SNU1 render", udpFamily);

      std::cout << "SNU1 UDP render listener ready on "
                << (udpFamily == AF_INET6 ? "[::]:" : "0.0.0.0:") << port
                << " mediaCrypto=" << boolText(gMediaCryptoEnabled)
                << " singleSocket=" << boolText(isSingleSocket)
                << "\n";
      if (isSingleSocket) {
        std::cout << "Start Windows host in Single Socket UDP mode with: --encode-pipe h264 --udp-connect <MAC_IP>:" << port << "\n";
        
        if (!udpConnect.empty()) {
          try {
            inputSender->setUdpTarget(server.get(), negotiatedPeer);
            std::cout << "P2P Hole Punching: initialized target to " << udpConnect << "\n";
          } catch (const std::exception& e) {
            std::cerr << "P2P Hole Punching target initialization failed: " << e.what() << "\n";
          }
        }

        std::thread controlWorker([]() {
          serviceControlSocket(0);
        });
        controlWorker.detach();
      } else {
        std::cout << "Start Windows host with: --encode-pipe h264 --udp-connect <MAC_IP>:" << port;
        if (controlPort > 0) {
          std::cout << " --control-connect <MAC_IP>:" << controlPort;
          startDedicatedControlListener(controlPort, inputSender);
        }
        if (audioPort > 0) {
          std::cout << " --audio-udp-connect <MAC_IP>:" << audioPort;
        }
        std::cout << "\n";
      }

      VtH264Decoder decoder(submitFrameToVideoRenderer, retainedRendererContext);
      DecodeSummary summary;
      ClientStreamStats stats;
      UdpVideoReassembler reassembler;
      UdpVideoNackController nackController;
      UdpVideoPacketJitterBuffer jitterBuffer;
      UdpPeerLock videoPeerLock("SNU1");
      UdpVideoStats udpStats;
      auto udpStatsStartedAt = std::chrono::steady_clock::now();
      UdpReceivePump receiver(server.get(), isSingleSocket, hasNegotiatedPeer ? &negotiatedPeer : nullptr,
                              1024, 50000, gExpectedSessionToken);
      std::uint64_t observedReceiveDrops = 0;
      std::uint64_t lastFeedbackDecodeErrors = 0;
      std::uint64_t lastNoParameterSkipped = 0;
      std::uint64_t lastEmptySampleSkipped = 0;
      std::uint64_t repairFeedbackSequence = 0;
      auto lastMalformedPacketLogAt = std::chrono::steady_clock::time_point{};
      UdpVideoStartup startup(!udpConnect.empty());
      while (maxPackets == 0 || summary.packets < maxPackets) {
        startup.rawDatagrams = receiver.raw.load();
        startup.unexpectedPeer = receiver.unexpectedPeer.load();
        startup.controlDatagrams = receiver.control.load();
        startup.videoDatagrams = receiver.video.load();
        const auto startupNow = std::chrono::steady_clock::now();
        const auto decodedFrames = decoder.decodedFrames();
        if (startup.recoveryDue(decodedFrames, startupNow)) {
          sendKeyframeRequest("udp-startup-recovery", summary.lastSequence, 0,
                              decoder.decodeErrors(), std::chrono::milliseconds(1000));
        }
        const bool firstDecodedFrame = !startup.decoded && decodedFrames > 0;
        if (const char* failure = startup.failure(decodedFrames, startupNow)) {
          startup.report(true, decodedFrames);
          throw std::runtime_error(failure);
        }
        if (startup.enabled && (firstDecodedFrame ||
            (!startup.decoded && startupNow - startup.reportedAt >= std::chrono::seconds(1)))) {
          startup.report(false, decodedFrames);
          startup.reportedAt = startupNow;
        }
        if (auto echo = receiver.takeEchoSample()) {
          std::cout << "SNU1_ECHO rttMs=" << echo->rttMs << " hostHoldMs=" << echo->hostHoldMs
                    << " residualMs=" << echo->residualMs << " sendCallMs=" << echo->sendCallMs << "\n";
        }
        UdpReceivePump::Datagram datagram;
        const bool hasVideo = receiver.pop(datagram, std::chrono::milliseconds(gLatencyPolicy.ultra ? 3 : 10));
        const auto received = hasVideo ? datagram.size : 0;
        const auto receivedAtMicros = datagram.receivedMicros;
        auto& datagramBuffer = datagram.bytes;
        const auto& peerAddress = datagram.peer;
        const auto receiveDrops = receiver.dropped.load();
        if (receiveDrops != observedReceiveDrops) {
          observedReceiveDrops = receiveDrops;
          // Never decode partial frames or discard reference dependencies blindly.
          // Existing reassembly/NACK/sequence recovery handles holes; request a
          // fresh reference frame at a bounded rate after local overload.
          sendKeyframeRequest("udp-receive-queue-overflow", summary.lastSequence,
                              receiveDrops, decoder.decodeErrors(), std::chrono::milliseconds(1000));
        }

        const std::uint64_t mediaGeneration = gMediaPeerGeneration.load(std::memory_order_relaxed);
        reassembler.resetForMediaGeneration(mediaGeneration, udpStats);
        const bool jitterGenerationReset = jitterBuffer.resetForMediaGeneration(mediaGeneration);
        const bool nackGenerationReset = nackController.resetForMediaGeneration(mediaGeneration);
        if (jitterGenerationReset || nackGenerationReset) {
          stats.resetSequencing();
        }

        std::vector<std::uint8_t> packetBytes;
        std::uint64_t completedPacketId = 0;
        std::uint64_t completedMediaEpoch = 0;
        bool completedRekeyGrace = false;

        bool completedPacket = false;
        const auto authRejectedBefore = udpStats.authRejectedDatagrams;
        if (received > 0) {
          const std::size_t offset = isSingleSocket ? 1 : 0;
          completedPacket = reassembler.push(
              std::span(datagramBuffer.data() + offset, received - offset),
              packetBytes, udpStats, completedPacketId, completedMediaEpoch,
              completedRekeyGrace, peerAddress, videoPeerLock);
        }
        startup.authRejected += udpStats.authRejectedDatagrams - authRejectedBefore;
        if (completedPacket) ++startup.completed;
        reassembler.pollRepairs(udpStats);
        nackController.observeMissing(udpStats.newNackPacketIds);
        udpStats.newNackPacketIds.clear();
        if (completedPacketId != 0) {
          nackController.markRecovered(completedPacketId);
        }
        nackController.maybeSend("udp-loss", reassembler);
        nackController.maybeRequestKeyframe(summary.lastSequence, decoder.decodeErrors());

        if (completedPacket) {
          try {
            auto receivedPacket = parseSnvPacketBytes(packetBytes);
            receivedPacket.receivedAtMicros = receivedAtMicros;
            stats.observeArrival(receivedPacket, receivedAtMicros);
            jitterBuffer.push(std::move(receivedPacket), completedMediaEpoch, completedRekeyGrace);
          } catch (const std::exception& error) {
            udpStats.malformedDatagrams += 1;
            const auto now = std::chrono::steady_clock::now();
            if (lastMalformedPacketLogAt.time_since_epoch().count() == 0 ||
                now - lastMalformedPacketLogAt > std::chrono::seconds(1)) {
              lastMalformedPacketLogAt = now;
              std::cerr << "SNU1 packet rejected: " << error.what() << "\n";
            }
          }
        }

        SnvPacket packet;
	        while (jitterBuffer.popReady(packet)) {
	          if (avSyncClock) avSyncClock->observeVideoPacket(packet.hostUnixMicros);
            const std::uint64_t droppedBeforeObserve = stats.windowDropped;
	          stats.observe(packet);
            if (stats.windowDropped > droppedBeforeObserve) {
              sendKeyframeRequest("udp-sequence-gap-immediate",
                                  packet.sequence,
                                  stats.windowDropped - droppedBeforeObserve,
                                  decoder.decodeErrors(),
                                  std::chrono::milliseconds(350));
            }
	          std::string latencyDropReason;
	          if (stats.shouldDropBeforeDecode(packet, latencyDropReason)) {
	            recordSkippedSnvPacket(summary, packet);
		          } else {
		            const std::uint64_t decodeWorkStartedAt = steadyMicros();
                try {
		              processSnvPacket(decoder, summary, packet);
		              stats.observeDecodeWork(packet.durationMicros, steadyMicros() - decodeWorkStartedAt);
                } catch (const std::exception& error) {
                  udpStats.malformedDatagrams += 1;
                  const auto now = std::chrono::steady_clock::now();
                  if (lastMalformedPacketLogAt.time_since_epoch().count() == 0 ||
                      now - lastMalformedPacketLogAt > std::chrono::seconds(1)) {
                    lastMalformedPacketLogAt = now;
                    std::cerr << "SNU1 decode packet rejected: " << error.what() << "\n";
                  }
                  continue;
                }
		          }

          if (summary.packets == 1 || summary.packets % 60 == 0) {
            maybeRequestDecoderRecoveryKeyframe("udp-render",
                                                 summary,
                                                 decoder,
                                                 lastNoParameterSkipped,
                                                 lastEmptySampleSkipped);
            std::cout << "SNU1 render packets=" << summary.packets
                      << " decoded=" << decoder.decodedFrames()
                      << " errors=" << decoder.decodeErrors()
                      << "\n";
            const double avgAgeMs = stats.ageSamples > 0
              ? stats.ageSumMs / static_cast<double>(stats.ageSamples)
              : -1.0;
            const double decodeAvgMs = stats.decodeWorkSamples > 0
              ? stats.decodeWorkSumMs / static_cast<double>(stats.decodeWorkSamples)
              : -1.0;
            const std::uint64_t currentDecodeErrors = decoder.decodeErrors();
            const std::uint64_t decodeErrorDelta = currentDecodeErrors >= lastFeedbackDecodeErrors
              ? currentDecodeErrors - lastFeedbackDecodeErrors
              : currentDecodeErrors;
            std::ostringstream statLine;
            statLine << std::fixed << std::setprecision(1)
                     << "SNV1_CLIENT_STATS packets=" << stats.windowPackets
                     << " decoded=" << decoder.decodedFrames()
                     << " dropped=" << stats.windowDropped
                     << " totalDropped=" << stats.totalDropped
	                     << " decodeErrors=" << currentDecodeErrors
	                     << " jitterMs=" << stats.jitterMs
	                     << " decodeAvgMs=" << decodeAvgMs
	                     << " decodeMaxMs=" << stats.decodeWorkMaxMs
	                     << " decodeOverBudget=" << stats.decodeWorkOverBudget
	                     << " latencyDropped=" << stats.latencyDropped
	                     << " keyframeWaitDropped=" << stats.keyframeWaitDropped
	                     << " latencyKeyframeReq=" << stats.latencyKeyframeRequests
	                     << " latencyKeyframeSuppress=" << stats.latencyKeyframeSuppressed
	                     << " latencyLateMaxMs=" << stats.latencyLateMaxMs;
            if (avgAgeMs >= 0.0) {
              statLine << " avgAgeMs=" << avgAgeMs
                       << " maxAgeMs=" << stats.ageMaxMs;
            } else {
              statLine << " avgAgeMs=-- maxAgeMs=--";
            }
            std::cout << statLine.str() << "\n";

	            if (stats.keyframeWaitDropped > 0) {
	              bool suppressed = false;
	              const bool sent = sendKeyframeRequest("await-keyframe",
	                                                    summary.lastSequence,
	                                                    stats.keyframeWaitDropped,
	                                                    currentDecodeErrors,
	                                                    std::chrono::milliseconds(650),
	                                                    &suppressed);
	              stats.observeLatencyKeyframeRequest(sent, suppressed);
	            } else if (stats.latencyDropped > 0) {
	              bool suppressed = false;
	              const bool sent = sendKeyframeRequest("client-latency-drop",
	                                                    summary.lastSequence,
	                                                    stats.latencyDropped,
	                                                    currentDecodeErrors,
	                                                    std::chrono::milliseconds(1000),
	                                                    &suppressed);
	              stats.observeLatencyKeyframeRequest(sent, suppressed);
	            } else if (stats.windowDropped > 0) {
	              sendKeyframeRequest("udp-sequence-gap",
	                                  summary.lastSequence,
	                                  stats.windowDropped,
                                  currentDecodeErrors,
                                  std::chrono::milliseconds(350));
            } else if (decodeErrorDelta > 0) {
              sendKeyframeRequest("decode-error",
                                  summary.lastSequence,
                                  decodeErrorDelta,
                                  currentDecodeErrors);
            }

            const ControlRttWindow controlRtt = takeControlRttWindow();
            const double lossPct = packetLossPercent(stats.windowDropped, stats.windowPackets);
            std::ostringstream feedback;
            feedback << std::fixed << std::setprecision(1)
                     << "{\"type\":\"stream-stats\""
                     << ",\"source\":\"udp\""
                     << ",\"packets\":" << stats.windowPackets
                     << ",\"decoded\":" << decoder.decodedFrames()
                     << ",\"dropped\":" << stats.windowDropped
                     << ",\"totalDropped\":" << stats.totalDropped
                     << ",\"lossPercent\":" << lossPct
                     << ",\"rttMs\":" << controlRtt.avgMs
                     << ",\"rttMaxMs\":" << controlRtt.maxMs
                     << ",\"rttSmoothedMs\":" << controlRtt.smoothedMs
                     << ",\"rttSamples\":" << controlRtt.samples
                     << ",\"decodeErrors\":" << currentDecodeErrors
                     << ",\"jitterMs\":" << stats.jitterMs
                     << ",\"avgAgeMs\":" << avgAgeMs
                     << ",\"maxAgeMs\":" << (avgAgeMs >= 0.0 ? stats.ageMaxMs : -1.0)
                     << ",\"decodeAvgMs\":" << decodeAvgMs
	                     << ",\"decodeMaxMs\":" << stats.decodeWorkMaxMs
	                     << ",\"decodeSamples\":" << stats.decodeWorkSamples
	                     << ",\"decodeOverBudget\":" << stats.decodeWorkOverBudget
	                     << ",\"latencyDropped\":" << stats.latencyDropped
	                     << ",\"totalLatencyDropped\":" << stats.totalLatencyDropped
	                     << ",\"keyframeWaitDropped\":" << stats.keyframeWaitDropped
	                     << ",\"latencyKeyframeRequests\":" << stats.latencyKeyframeRequests
	                     << ",\"latencyKeyframeSuppressed\":" << stats.latencyKeyframeSuppressed
	                     << ",\"latencyLateMaxMs\":" << stats.latencyLateMaxMs
	                     << "}";
            sendNativeInputJson(feedback.str());
            lastFeedbackDecodeErrors = currentDecodeErrors;
            stats.resetWindow();
          }
        }

        const auto statsNow = std::chrono::steady_clock::now();
        const double statsSeconds = std::chrono::duration<double>(statsNow - udpStatsStartedAt).count();
        if (statsSeconds >= 1.0) {
          const auto receiveWindow = receiver.takeWindow();
          gLiveLatency.receiveVideoQueueMax = receiveWindow.samples ? receiveWindow.ageMaxMs : -1;
          gLiveLatency.receiveQueueUpdated = steadyMicros();
          std::cout << "SNU1_RX_QUEUE queuedDatagrams=" << receiveWindow.depth
                    << " highWaterDatagrams=" << receiveWindow.highWater
                    << " receiveDropped=" << receiver.dropped.load()
                    << " receiveExpired=" << receiver.expired.load()
                    << " receiveOversized=" << receiver.oversized.load()
                    << " receiveTransientErrors=" << receiver.receiveTransientErrors.load()
                    << " receiveQueueAvgMs=" << (receiveWindow.samples ? receiveWindow.ageSumMs / receiveWindow.samples : -1)
                    << " receiveQueueMaxMs=" << (receiveWindow.samples ? receiveWindow.ageMaxMs : -1) << "\n";
          const UdpVideoNackWindowStats nackWindow = nackController.takeWindowStats();
          const UdpVideoJitterWindowStats jitterWindow = jitterBuffer.takeWindowStats();
          const ControlRttWindow controlRtt = takeControlRttWindow();
          const double repairLossPct = packetLossPercent(nackWindow.sentPackets + nackWindow.timedOutPackets,
                                                         udpStats.completedPackets);
          std::cerr << "SNU1_STATS datagrams=" << udpStats.datagrams
                    << " incomplete=" << reassembler.incompletePackets()
                    << " missingFragments=" << reassembler.missingFragments()
                    << " fragments=" << udpStats.fragments
                    << " retransmitFragments=" << udpStats.retransmitFragments
                    << " completed=" << udpStats.completedPackets
                    << " retransmitCompleted=" << udpStats.retransmitCompletedPackets
                    << " droppedAssemblies=" << udpStats.droppedAssemblies
                    << " malformed=" << udpStats.malformedDatagrams
                    << " auth=" << udpStats.authDatagrams
                    << " authRejected=" << udpStats.authRejectedDatagrams
                    << " replayRejected=" << udpStats.replayRejectedDatagrams
                    << " peerRejected=" << udpStats.peerRejectedDatagrams
                    << " rekeyGrace=" << udpStats.rekeyGraceDatagrams
                    << " rekeyGraceCompleted=" << udpStats.rekeyGraceCompletedPackets
                    << " epochResetAssemblies=" << udpStats.epochResetAssemblies
                    << " duplicateFragments=" << udpStats.duplicateFragments
                    << " completedDuplicateFragments=" << udpStats.completedDuplicateFragments
                    << " staleVideoFragments=" << udpStats.staleVideoFragments
                    << " nackPackets=" << udpStats.nackPacketIds.size()
                    << " nackPending=" << nackController.pendingCount()
                    << " nackSent=" << nackWindow.sentPackets
                    << " nackRecovered=" << nackWindow.recoveredPackets
                    << " nackTimedOut=" << nackWindow.timedOutPackets
                    << " jitterPending=" << jitterBuffer.pendingCount()
                    << " jitterReleased=" << jitterWindow.releasedPackets
                    << " jitterHeld=" << jitterWindow.heldTicks
                    << " jitterSkipped=" << jitterWindow.skippedSequences
                    << " jitterLate=" << jitterWindow.lateDrops
                    << " jitterDup=" << jitterWindow.duplicateDrops
                    << " jitterKeyframeReset=" << jitterWindow.keyframeResets
                    << " jitterGenerationReset=" << jitterWindow.generationResets
                    << " jitterEpochStaleDrop=" << jitterWindow.epochStaleDrops
                    << " jitterEpochGraceRelease=" << jitterWindow.epochGraceReleases
                    << "\n";
          const std::uint64_t repairSequence = ++repairFeedbackSequence;
          std::ostringstream repairFeedback;
          repairFeedback << "{\"type\":\"udp-repair-stats\""
	                         << ",\"sequence\":" << repairSequence
                         << ",\"deliveredBytes\":" << udpStats.deliveredBytes
                         << ",\"deliveryWindowMs\":" << (statsSeconds * 1000.0)
                         << ",\"datagrams\":" << udpStats.datagrams
                         << ",\"fragments\":" << udpStats.fragments
                         << ",\"retransmitFragments\":" << udpStats.retransmitFragments
                         << ",\"completed\":" << udpStats.completedPackets
                         << ",\"retransmitCompleted\":" << udpStats.retransmitCompletedPackets
                         << ",\"droppedAssemblies\":" << udpStats.droppedAssemblies
                         << ",\"malformed\":" << udpStats.malformedDatagrams
                         << ",\"authDatagrams\":" << udpStats.authDatagrams
                         << ",\"authRejected\":" << udpStats.authRejectedDatagrams
                         << ",\"replayRejected\":" << udpStats.replayRejectedDatagrams
                         << ",\"peerRejected\":" << udpStats.peerRejectedDatagrams
                         << ",\"rekeyGrace\":" << udpStats.rekeyGraceDatagrams
                         << ",\"rekeyGraceCompleted\":" << udpStats.rekeyGraceCompletedPackets
                         << ",\"epochResetAssemblies\":" << udpStats.epochResetAssemblies
                         << ",\"duplicateFragments\":" << udpStats.duplicateFragments
                         << ",\"completedDuplicateFragments\":" << udpStats.completedDuplicateFragments
                         << ",\"staleVideoFragments\":" << udpStats.staleVideoFragments
                         << ",\"nackPackets\":" << udpStats.nackPacketIds.size()
                         << ",\"nackPending\":" << nackController.pendingCount()
                         << ",\"nackSent\":" << nackWindow.sentPackets
                         << ",\"nackRecovered\":" << nackWindow.recoveredPackets
	                         << ",\"nackTimedOut\":" << nackWindow.timedOutPackets
                         << ",\"lossPercent\":" << std::fixed << std::setprecision(1) << repairLossPct
                         << ",\"rttMs\":" << controlRtt.avgMs
                         << ",\"rttMaxMs\":" << controlRtt.maxMs
                         << ",\"rttSmoothedMs\":" << controlRtt.smoothedMs
                         << ",\"rttSamples\":" << controlRtt.samples
	                         << ",\"jitterPending\":" << jitterBuffer.pendingCount()
                         << ",\"jitterReleased\":" << jitterWindow.releasedPackets
                         << ",\"jitterHeld\":" << jitterWindow.heldTicks
                         << ",\"jitterSkipped\":" << jitterWindow.skippedSequences
                         << ",\"jitterLate\":" << jitterWindow.lateDrops
                         << ",\"jitterDup\":" << jitterWindow.duplicateDrops
                         << ",\"jitterKeyframeReset\":" << jitterWindow.keyframeResets
                         << ",\"jitterGenerationReset\":" << jitterWindow.generationResets
                         << ",\"jitterEpochStaleDrop\":" << jitterWindow.epochStaleDrops
                         << ",\"jitterEpochGraceRelease\":" << jitterWindow.epochGraceReleases
                         << ",\"decoded\":" << decoder.decodedFrames()
                         << ",\"decodeErrors\":" << decoder.decodeErrors()
                         << ",\"videoSequence\":" << summary.lastSequence
                         << ",\"sentSteadyMicros\":" << steadyMicros()
                         << "}";
          const bool repairSent = sendNativeInputJson(repairFeedback.str());
          std::cout << "SNU1_REPAIR_FEEDBACK sequence=" << repairSequence
                    << " sent=" << boolText(repairSent)
	                    << " nackSent=" << nackWindow.sentPackets
	                    << " nackRecovered=" << nackWindow.recoveredPackets
	                    << " nackTimedOut=" << nackWindow.timedOutPackets
                    << " lossPercent=" << std::fixed << std::setprecision(1) << repairLossPct
                    << " rttMs=" << controlRtt.avgMs
	                    << " jitterSkipped=" << jitterWindow.skippedSequences
                    << " replayRejected=" << udpStats.replayRejectedDatagrams
                    << " peerRejected=" << udpStats.peerRejectedDatagrams
                    << " rekeyGrace=" << udpStats.rekeyGraceDatagrams
                    << " rekeyGraceCompleted=" << udpStats.rekeyGraceCompletedPackets
                    << " epochResetAssemblies=" << udpStats.epochResetAssemblies
                    << " jitterEpochStaleDrop=" << jitterWindow.epochStaleDrops
                    << " jitterEpochGraceRelease=" << jitterWindow.epochGraceReleases
                    << "\n";
          if (udpStats.malformedDatagrams > 0 && udpStats.nackPacketIds.empty()) {
            sendKeyframeRequest("udp-loss",
                                summary.lastSequence,
                                udpStats.malformedDatagrams,
                                decoder.decodeErrors());
          }
          udpStats = {};
          udpStatsStartedAt = statsNow;
        }
      }

      receiver.stop();
      decoder.flush();
      printDecodeSummary("udp-render:" + std::to_string(port), summary, decoder);
    } catch (const std::exception& error) {
      std::cerr << "SNU1 UDP render listener error: " << error.what() << "\n";
    }

    CFRelease((CFTypeRef)retainedRendererContext);
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSApp terminate:nil];
    });
  }
}

int runVideoRenderTcp(std::uint16_t port,
                      std::uint16_t controlPort,
                      std::uint16_t audioPort,
                      double audioJitterMs,
                      AudioOutputSettings audioSettings,
                      bool udpVideo,
                      std::uint64_t maxPackets,
                      bool fullscreen,
                      bool hideCursor,
                      bool relativeMouse,
                      const std::string& udpConnect = "") {
  if (gLatencyPolicy.ultra && (!udpVideo || controlPort != 0))
    throw std::runtime_error("Ultra Low Latency requires multiplexed UDP video and input (--udp-video --control-port 0)");
  @autoreleasepool {
    id<MTLDevice> device = defaultMetalDevice();
    if (!device) {
      throw std::runtime_error("Metal is not available on this Mac.");
    }

    relativeMouse = relativeMouse && !gViewOnly;
    hideCursor = hideCursor && !gViewOnly;
    gRelativeMouse = relativeMouse;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    const NSRect frame = NSMakeRect(0, 0, 1280, 720);
    const NSWindowStyleMask style = NSWindowStyleMaskTitled
                                  | NSWindowStyleMaskClosable
                                  | NSWindowStyleMaskMiniaturizable
                                  | NSWindowStyleMaskResizable;
    NSWindow* window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:style
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    [window setTitle:gViewOnly ? @"Sanser · View only" : @"Sanser Native Client - SNV1 Metal Render"];
    [window setCollectionBehavior:NSWindowCollectionBehaviorFullScreenPrimary
                                  | NSWindowCollectionBehaviorFullScreenAllowsTiling];

    SanserMetalView* view = [[SanserMetalView alloc] initWithFrame:frame device:device];
    [view setColorPixelFormat:MTLPixelFormatBGRA8Unorm];
    [view setPreferredFramesPerSecond:120];
    [view setPaused:NO];
    [view setEnableSetNeedsDisplay:NO];

    if (gLatencyPolicy.ultra) {
      CAMetalLayer* layer = (CAMetalLayer*)view.layer;
      layer.maximumDrawableCount = 2;
      layer.displaySyncEnabled = NO;
    }
    SanserVideoRenderer* renderer = [[SanserVideoRenderer alloc] initWithDevice:device view:view];
    if (!renderer) {
      throw std::runtime_error("Failed to create video Metal renderer.");
    }

    [view setDelegate:renderer];
    [window setContentView:view];
    [window center];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    [NSApp activateIgnoringOtherApps:YES];
    if (fullscreen) {
      [window toggleFullScreen:nil];
    }
    if (hideCursor) {
      [NSCursor hide];
    }
    if (relativeMouse) {
      setRelativeMouseGrab(true);
    }

    id resignObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidResignActiveNotification
                                                                           object:nil
                                                                            queue:[NSOperationQueue mainQueue]
                                                                       usingBlock:^(NSNotification* notification) {
                                                                         (void)notification;
                                                                         sendInputReset("mac-resign-active");
                                                                         [view clearActiveMouseButtons];
                                                                         restoreRelativeMouseGrab();
                                                                       }];
    // AppKit does not deliver keyUp to the view while Command is held. Keys
    // pressed inside a Command chord (Cmd+Z, Cmd+S, Cmd+arrow...) were sent
    // down to the host but never up, leaving them stuck. Local monitors see
    // every dequeued keyUp, so forward those here. A duplicate release is
    // harmless on the host.
    id commandKeyUpMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyUp handler:^NSEvent*(NSEvent* event) {
      if (event.window == window && ([event modifierFlags] & NSEventModifierFlagCommand) &&
          !([event keyCode] == kOverlayShortcutKeyCode && gOverlayShortcutDown)) {
        logKeyEvent("key-up", event);
      }
      return event;
    }];
    id activeObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidBecomeActiveNotification
                                                                          object:nil
                                                                           queue:[NSOperationQueue mainQueue]
                                                                      usingBlock:^(NSNotification* notification) {
                                                                        (void)notification;
                                                                        if (gRelativeMouse && !gShortcutInputReleased) setRelativeMouseGrab(true);
                                                                      }];
    id gamepadConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidConnectNotification
                                                                                  object:nil
                                                                                   queue:[NSOperationQueue mainQueue]
                                                                              usingBlock:^(NSNotification* notification) {
                                                                                GCController* controller = (GCController*)[notification object];
                                                                                std::cout << "SNINPUT_GAMEPAD connected name=\""
                                                                                          << nsStringToUtf8([controller vendorName] ?: [controller productCategory])
                                                                                          << "\"\n";
                                                                                pollAndSendGamepadState();
                                                                              }];
    id gamepadDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidDisconnectNotification
                                                                                     object:nil
                                                                                      queue:[NSOperationQueue mainQueue]
                                                                                 usingBlock:^(NSNotification* notification) {
                                                                                   GCController* controller = (GCController*)[notification object];
                                                                                   std::cout << "SNINPUT_GAMEPAD disconnected name=\""
                                                                                             << nsStringToUtf8([controller vendorName] ?: [controller productCategory])
                                                                                             << "\"\n";
                                                                                   pollAndSendGamepadState();
                                                                                 }];
    id closeObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification
                                                                          object:window
                                                                           queue:[NSOperationQueue mainQueue]
                                                                      usingBlock:^(NSNotification* notification) {
                                                                        (void)notification;
                                                                        std::cerr << "SNU1_VIEWER_CLOSED" << std::endl;
                                                                        sendInputReset("window-close");
                                                                        [view clearActiveMouseButtons];
                                                                        restoreRelativeMouseGrab();
                                                                        [NSApp terminate:nil];
                                                                      }];
    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
    NSTimer* gamepadPollTimer = [NSTimer timerWithTimeInterval:(1.0 / 60.0)
                                                       repeats:YES
                                                         block:^(NSTimer*) {
                                                           pollAndSendGamepadState();
                                                         }];
    [[NSRunLoop mainRunLoop] addTimer:gamepadPollTimer forMode:NSRunLoopCommonModes];

    auto inputSender = std::make_shared<NativeInputSender>();
    inputSender->setViewOnly(gViewOnly);
    inputSender->setAuthRequired(!gExpectedSessionToken.empty(), gExpectedSessionToken);
    gNativeInputSender = inputSender;
    SanserShortcuts* shortcuts=nil;
    sanser::desktop::ShortcutSession shortcutSession({
      [&]{return !gViewOnly && inputSender->shortcutGeneration()!=0;},
      [&]{return NSApp.active && (window.isKeyWindow || shortcuts.panel.isKeyWindow);},
      [&]{return inputSender->shortcutGeneration();},
      [&]{gShortcutInputReleased=true;gMacModifierKeyMask=0;[view clearActiveMouseButtons];restoreRelativeMouseGrab();return inputSender->beginShortcuts(inputSender->shortcutGeneration());},
      [&](auto keys,auto epoch){return inputSender->sendHostShortcut(keys,epoch);},
      [](auto host){return host==sanser::desktop::ShortcutHost::Windows;},
      [&]{inputSender->cancelShortcuts();}
    });
    if(!gViewOnly)shortcuts=[[SanserShortcuts alloc] initWithOwner:window session:&shortcutSession];
    struct ShortcutCleanup {SanserShortcuts* __strong panel;~ShortcutCleanup(){[panel detach];}} shortcutCleanup{shortcuts};
    NSTimer* shortcutRefresh=[NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer*){[shortcuts refresh];}];
    [[NSRunLoop mainRunLoop] addTimer:shortcutRefresh forMode:NSRunLoopCommonModes];
    auto avSyncClock = std::make_shared<AvSyncClock>();

    startAudioListener(audioSettings,udpVideo,controlPort,audioPort,[&] {
      auto audioPlayer = std::make_shared<AudioQueuePcmPlayer>(audioSettings,AudioQueueFunctions{},true);
      std::thread audioWorker([audioPort, audioJitterMs, audioPlayer, avSyncClock]() {
        listenUdpAudio(audioPort, audioJitterMs, audioPlayer, avSyncClock);
      });
      audioWorker.detach();
    });

    void* rendererContext = (__bridge_retained void*)renderer;
    std::string captureUdpConnect = udpConnect;
    std::thread worker([port, controlPort, audioPort, udpVideo, maxPackets, rendererContext, inputSender, avSyncClock, captureUdpConnect]() {
      if (udpVideo) {
        decodeUdpStreamToRenderer(port, controlPort, audioPort, maxPackets, rendererContext, inputSender, avSyncClock, captureUdpConnect);
      } else {
        decodeTcpStreamToRenderer(port, controlPort, audioPort, maxPackets, rendererContext, inputSender, avSyncClock);
      }
    });
    worker.detach();

    std::cout << "Metal video renderer running on " << nsStringToUtf8([device name]) << "\n";
    std::cout << "Native renderer mode fullscreen=" << boolText(fullscreen)
              << " hideCursor=" << boolText(hideCursor)
              << " relativeMouse=" << boolText(relativeMouse)
              << " videoTransport=" << (udpVideo ? "udp" : "tcp")
              << " sessionAuth=" << boolText(!gExpectedSessionToken.empty())
              << " controlPort=" << controlPort
              << " audioPort=" << audioPort
              << " audioJitterMs=" << std::fixed << std::setprecision(1) << audioJitterMs
              << " audioDevice=\"" << (audioSettings.deviceUid.empty() ? "default" : audioSettings.deviceUid) << "\""
              << " audioVolume=" << std::setprecision(2) << audioSettings.volume
              << " audioMuted=" << boolText(audioSettings.muted)
              << "\n";
    [NSApp run];
    [[NSNotificationCenter defaultCenter] removeObserver:resignObserver];
    [NSEvent removeMonitor:commandKeyUpMonitor];
    [[NSNotificationCenter defaultCenter] removeObserver:activeObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:gamepadConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:gamepadDisconnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:closeObserver];
    [gamepadPollTimer invalidate];
    [shortcutRefresh invalidate];[shortcuts detach];
    [GCController stopWirelessControllerDiscovery];
    sendInputReset("renderer-exit");
    [view clearActiveMouseButtons];
    restoreRelativeMouseGrab();
    if (hideCursor) {
      [NSCursor unhide];
    }
  }
  return 0;
}

int runMetalTest(double seconds) {
  @autoreleasepool {
    id<MTLDevice> device = defaultMetalDevice();
    if (!device) {
      throw std::runtime_error("Metal is not available on this Mac.");
    }

    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    const NSRect frame = NSMakeRect(0, 0, 960, 540);
    const NSWindowStyleMask style = NSWindowStyleMaskTitled
                                  | NSWindowStyleMaskClosable
                                  | NSWindowStyleMaskMiniaturizable
                                  | NSWindowStyleMaskResizable;
    NSWindow* window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:style
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    [window setTitle:@"Sanser Native Client - Metal Render Test"];

    SanserMetalView* view = [[SanserMetalView alloc] initWithFrame:frame device:device];
    [view setColorPixelFormat:MTLPixelFormatBGRA8Unorm];
    [view setPreferredFramesPerSecond:60];
    [view setPaused:NO];
    [view setEnableSetNeedsDisplay:NO];

    SanserMetalRenderer* renderer = [[SanserMetalRenderer alloc] initWithDevice:device view:view];
    if (!renderer) {
      throw std::runtime_error("Failed to create Metal renderer.");
    }
    [view setDelegate:renderer];
    [window setContentView:view];
    [window center];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];
    [NSApp activateIgnoringOtherApps:YES];

    std::cout << "Metal render test running on " << nsStringToUtf8([device name]) << "\n";
    std::cout << "Move mouse, click, type, or scroll to see SNINPUT events.\n";

    if (seconds > 0) {
      [NSTimer scheduledTimerWithTimeInterval:seconds
                                      repeats:NO
                                        block:^(NSTimer*) {
                                          [NSApp terminate:nil];
                                        }];
    }

    [NSApp run];
  }
  return 0;
}

struct Options {
  bool probe = false;
  bool decodeSnv = false;
  bool listenSnv = false;
  bool listenRenderSnv = false;
  bool metalTest = false;
  bool clipboardRead = false;
  bool clipboardWrite = false;
  bool logInput = false;
  bool fullscreen = false;
  bool hideCursor = false;
  bool relativeMouse = false;
  bool udpVideo = false;
  bool listAudioDevices = false;
  bool help = false;
  std::uint64_t maxPackets = 0;
  std::uint16_t listenPort = 0;
  std::uint16_t listenRenderPort = 0;
  std::uint16_t controlPort = 0;
  std::uint16_t audioPort = 0;
  bool controlPortProvided = false;
  bool audioPortProvided = false;
  double audioJitterMs = 24.0;
  double audioVolume = 1.0;
  bool audioMuted = false;
  bool audioEnabled = true;
  double seconds = 5;
  std::string snvFile;
  std::string clipboardText;
  std::string sessionToken;
  std::string audioDeviceUid;
  std::string udpConnect;
};

Options parseOptions(int argc, char** argv) {
  Options options;
  if (argc <= 1) {
    options.probe = true;
    return options;
  }

  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--disable-input") {
      gViewOnly = true;
    } else if (arg == "--ultra-low-latency") {
      gLatencyPolicy.ultra = true;
      // Ultra shows only the compact status; the full table stays one shortcut away.
      if (gOverlayMode.load() == 0) gOverlayMode = 1;
    } else if (arg == "--stats-overlay") {
      gOverlayMode = 2;
    } else if (arg == "--probe") {
      options.probe = true;
    } else if (arg == "--decode-snv") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --decode-snv");
      options.decodeSnv = true;
      options.snvFile = argv[++i];
    } else if (arg == "--listen-snv") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --listen-snv");
      const auto port = std::stoul(argv[++i]);
      if (port == 0 || port > 65535) throw std::runtime_error("--listen-snv port must be 1-65535");
      options.listenSnv = true;
      options.listenPort = static_cast<std::uint16_t>(port);
    } else if (arg == "--listen-render-snv") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --listen-render-snv");
      const auto port = std::stoul(argv[++i]);
      if (port == 0 || port > 65535) throw std::runtime_error("--listen-render-snv port must be 1-65535");
      options.listenRenderSnv = true;
      options.listenRenderPort = static_cast<std::uint16_t>(port);
    } else if (arg == "--max-packets") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --max-packets");
      options.maxPackets = static_cast<std::uint64_t>(std::stoull(argv[++i]));
    } else if (arg == "--control-port") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --control-port");
      const auto port = std::stoul(argv[++i]);
      if (port > 65535) throw std::runtime_error("--control-port must be 0-65535");
      options.controlPort = static_cast<std::uint16_t>(port);
      options.controlPortProvided = true;
    } else if (arg == "--audio-port") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --audio-port");
      const auto port = std::stoul(argv[++i]);
      if (port > 65535) throw std::runtime_error("--audio-port must be 0-65535");
      options.audioPort = static_cast<std::uint16_t>(port);
      options.audioPortProvided = true;
    } else if (arg == "--audio-jitter-ms") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --audio-jitter-ms");
      options.audioJitterMs = std::clamp(std::atof(argv[++i]), 0.0, 120.0);
    } else if (arg == "--audio-device") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --audio-device");
      options.audioDeviceUid = argv[++i];
    } else if (arg == "--audio-volume") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --audio-volume");
      options.audioVolume = std::clamp(std::atof(argv[++i]), 0.0, 1.0);
    } else if (arg == "--disable-audio") {
      options.audioEnabled = false;
    } else if (arg == "--audio-muted" || arg == "--audio-mute") {
      options.audioMuted = true;
    } else if (arg == "--list-audio-devices") {
      options.listAudioDevices = true;
    } else if (arg == "--session-token") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --session-token");
      options.sessionToken = argv[++i];
    } else if (arg == "--metal-test") {
      options.metalTest = true;
    } else if (arg == "--log-input") {
      options.logInput = true;
    } else if (arg == "--fullscreen") {
      options.fullscreen = true;
    } else if (arg == "--hide-cursor") {
      options.hideCursor = true;
    } else if (arg == "--relative-mouse") {
      options.relativeMouse = true;
    } else if (arg == "--udp-video") {
      options.udpVideo = true;
    } else if (arg == "--udp-connect") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --udp-connect");
      options.udpConnect = argv[++i];
    } else if (arg == "--clipboard-read") {
      options.clipboardRead = true;
    } else if (arg == "--clipboard-write") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --clipboard-write");
      options.clipboardWrite = true;
      options.clipboardText = argv[++i];
    } else if (arg == "--seconds") {
      if (i + 1 >= argc) throw std::runtime_error("Missing value for --seconds");
      options.seconds = std::atof(argv[++i]);
    } else if (arg == "--help" || arg == "-h") {
      options.help = true;
    } else {
      throw std::runtime_error("Unknown argument: " + arg);
    }
  }
  return options;
}

std::uint16_t defaultControlPort(std::uint16_t videoPort) {
  return videoPort < 65535 ? static_cast<std::uint16_t>(videoPort + 1) : 0;
}

std::uint16_t defaultAudioPort(std::uint16_t videoPort) {
  return videoPort < 65534 ? static_cast<std::uint16_t>(videoPort + 2) : 0;
}

} // namespace

#ifndef SANSER_LATENCY_TEST
int main(int argc, char** argv) {
  if (std::getenv("SANSER_TELEMETRY")) std::cout.setf(std::ios::unitbuf);
  try {
    for (int i = 1; i < argc; ++i) {
      if (std::string_view(argv[i]) == "--snv2") return sanser::desktop::runMac(false, argc, argv);
    }
    if (argc == 2 && std::string_view(argv[1]) == "--version") {
      std::cout << sanser::kProductName << " " << sanser::kVersion
                << " protocol=" << static_cast<unsigned>(sanser::kProtocolVersion)
                << " engine=client-macos\n";
      return 0;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--capabilities-json") {
      std::cout << "{\"product\":\"Sanser\",\"version\":\"" << sanser::kVersion
                << "\",\"protocolVersion\":" << static_cast<unsigned>(sanser::kProtocolVersion)
                << ",\"engine\":\"client-macos\","
                   "\"nativeSnv2\":true,\"nativeDirect\":true,\"crossPlatform\":true,"
                   "\"h264DecoderImplementation\":true,"
                   "\"hevcDecoderImplementation\":true,\"metalImplementation\":true,"
                   "\"audioImplementation\":true,\"externalVoiceGate\":true,\"groupVoiceImplementation\":true,\"groupVoiceFloatingControls\":true,\"snv2AudioImplementation\":true,\"inputImplementation\":true,\"clipboardImplementation\":true,\"unicodeInputImplementation\":true,"
                   "\"gamepadImplementation\":true}\n";
      return 0;
    }
    Options options = parseOptions(argc, argv);
    if (options.sessionToken.empty()) {
      if (const char* token = std::getenv("SANSER_NATIVE_SESSION_TOKEN")) {
        options.sessionToken = token;
      }
    }
    gLogInputEvents = options.logInput;
    gExpectedSessionToken = options.sessionToken;
    if (!gExpectedSessionToken.empty()) {
      activateMediaCryptoKeys(0, "bootstrap");
    }
    if (options.help) {
      printHelp();
      return 0;
    }
    if (options.listAudioDevices) return listAudioOutputDevices();
    if (options.probe) return runProbe();
    if (options.decodeSnv) return decodeSnvFile(options.snvFile, options.maxPackets);
    if (options.listenSnv) return listenSnvTcp(options.listenPort, options.maxPackets);
    if (options.listenRenderSnv) {
      const std::uint16_t controlPort = options.controlPortProvided
        ? options.controlPort
        : defaultControlPort(options.listenRenderPort);
      const std::uint16_t audioPort = options.audioPortProvided
        ? options.audioPort
        : defaultAudioPort(options.listenRenderPort);
      if (controlPort > 0 && controlPort == options.listenRenderPort) {
        throw std::runtime_error("--control-port must differ from --listen-render-snv port, or use 0 to disable.");
      }
      if (audioPort > 0 && audioPort == options.listenRenderPort) {
        throw std::runtime_error("--audio-port must differ from --listen-render-snv port, or use 0 to disable.");
      }
      if (audioPort > 0 && controlPort > 0 && audioPort == controlPort) {
        throw std::runtime_error("--audio-port must differ from --control-port, or use 0 to disable.");
      }
      return runVideoRenderTcp(options.listenRenderPort,
                               controlPort,
                               audioPort,
                               options.audioJitterMs,
                               AudioOutputSettings{options.audioDeviceUid, options.audioVolume, options.audioMuted,options.audioEnabled},
                               options.udpVideo,
                               options.maxPackets,
                               options.fullscreen,
                               options.hideCursor,
                               options.relativeMouse,
                               options.udpConnect);
    }
    if (options.clipboardRead) return clipboardRead();
    if (options.clipboardWrite) return clipboardWrite(options.clipboardText);
    if (options.metalTest) return runMetalTest(options.seconds);

    printHelp();
    return 0;
  } catch (const std::exception& error) {
    std::cerr << "sanser-client-macos error: " << error.what() << "\n";
    return 1;
  }
}

#endif

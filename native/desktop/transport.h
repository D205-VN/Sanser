#pragma once
#include "blocked_apps_policy.h"
#include "delay_rate_policy.h"
#include "snv2.h"
#include "snv2_auth.h"
#include "tx_scheduler.h"
#include "input_delivery_policy.h"
#include "input_worker.h"
#include "round_trip_probe.h"
#include "audio.h"
#include "opus_audio.h"
#include "voice.h"
#include "external_voice.h"
#include "user_messages.h"
#include "display_select.h"
#include "collab.h"
#include <deque>
#include <condition_variable>
#include <cstddef>
#include <atomic>
#include <chrono>
#include <functional>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>
#include <bitset>
#include <set>
#include <span>
#include <memory>

namespace sanser::desktop {
using Bytes = std::vector<std::uint8_t>;
using Clock = std::chrono::steady_clock;
// Optional socket adapter for fault injection with real authenticated peers.
// Production uses the platform socket calls when these pointers are null.
struct DatagramIo {
  struct Result { std::ptrdiff_t bytes; int error; };
  Result (*send)(std::intptr_t,const std::uint8_t*,std::size_t)=nullptr;
  Result (*receive)(std::intptr_t,std::uint8_t*,std::size_t)=nullptr;
};
struct Options {
  bool host = false;
  bool ultraLowLatency = false;
  // Windows viewer: start in a normal window instead of full screen.
  bool windowed = false;
  bool input = true;
  bool audio = true;
  bool audioOpus = true;
  bool sharedAudioEncoder = false;
  bool audioMuted = false;
  bool sharing = false;
  bool groupVoice = false;
  bool clipboard = false;
  bool files = false;
  // Host-local privacy screen. Only the host's own launch arguments set these;
  // no SNV2 message can enable them from the viewer.
  bool privacyScreen = false;
  bool privacyBlockInput = false;
  // Host-local blocked apps (--blocked-app, repeated): hidden from capture
  // and not usable remotely. Never set by the viewer. See blocked_apps_policy.h.
  sanser::blocked::List blockedApps;
  // Optional host shared screen region (--shared-region x,y,w,h in 0..10000).
  sanser::blocked::Region sharedRegion;
  // Optional chat/annotation lane. Enabled whenever the shell owns stdin.
  bool collab = false;
  // Source label for collab records: the sharing viewer id, or "-" for a single peer.
  std::string collabSource;
  unsigned voiceSlot = 255;
  std::string viewerId;
  std::string peer;
  std::uint16_t port = 0;
  std::uint32_t width = 1920, height = 1080, fps = 60, bitrate = 20000000;
  std::string token;
};
Options parseOptions(bool host, int argc, char** argv);
std::vector<std::string> takeVoiceCommands();
std::vector<std::string> takeCollabCommands();
/** Chat lines for the floating panel (`panel-chat` stdin commands). */
std::vector<std::string> takePanelChatCommands();
// Latest macOS host overlay-exclusion request, if any (collab-exclude).
std::optional<bool> takeCollabExclude();
Bytes encodeInput(const Input& input);
std::optional<Input> decodeInput(const Bytes& bytes);
struct Frame { Bytes data; std::uint32_t width = 0, height = 0; bool keyframe = false; std::uint64_t id = 0; };
// Prefix and encoded payload are prepared once, then authenticated per peer.
struct PreparedFrame { Bytes payload; bool keyframe = false; };
PreparedFrame prepareFrame(Frame frame);
// Serialization is work, not a fixed jitter buffer. Large IDRs need enough
// time to pass through the configured pacer before they can be declared stale.
std::chrono::milliseconds videoSendBudget(std::size_t bytes,std::uint32_t bitrate,bool ultra,bool mobileKeyframe=false);
class PacketCodec {
public:
  PacketCodec(const std::string& token, bool host);
  Bytes seal(snv2::Header header, const Bytes& payload) const;
  std::optional<std::pair<snv2::Header, Bytes>> open(const Bytes& packet) const;
private:
  snv2::DirectionKey sendAuth_{}, receiveAuth_{}, sendCipher_{}, receiveCipher_{};
  snv2::SessionId session_{};
};
class ReplayWindow {
public:
  bool accept(std::uint64_t sequence);
private:
  std::uint64_t newest_ = 0;
  std::bitset<2048> seen_;
};
class Reassembler {
public:
  explicit Reassembler(std::uint32_t bitrate=20000000,bool ultra=false,bool mobile=false):bitrate_(bitrate),ultra_(ultra),mobile_(mobile) {}
  void wireBitrate(std::uint32_t bitrate) { bitrate_=bitrate; }
  std::optional<Frame> push(const snv2::Header& header, const Bytes& payload,Clock::time_point now=Clock::now());
  // Drain dependent pictures in order after a delayed reference is repaired.
  std::optional<Frame> take();
  std::uint64_t lostFragments() const { return lostFragments_; }
  std::uint64_t receivedBytes() const { return receivedBytes_; }
  bool awaitingReference() const { return !haveReference_; }
  struct Repair { std::uint64_t frame; std::vector<std::uint16_t> missing; };
  std::vector<Repair> repairs(bool& expired,Clock::time_point now=Clock::now(),std::chrono::milliseconds retry=std::chrono::milliseconds(20));
  bool assemblingKeyframe() const {
    for(const auto& [id,partial]:frames_) { (void)id; if(partial.keyframe) return true; }
    return false;
  }
private:
  struct Partial { Bytes data; std::vector<bool> seen; std::uint16_t received = 0; Clock::time_point started; bool keyframe = false; Clock::time_point lastRepair{}; unsigned repairAttempts=0; std::size_t highestSeen=0; Clock::time_point progressed{}; };
  std::uint32_t bitrate_;
  bool ultra_;
  bool mobile_;
  std::map<std::uint64_t, Partial> frames_;
  std::size_t bufferedBytes_=0;
  std::uint64_t lastFrame_ = 0;
  std::uint64_t lostFragments_=0;
  std::uint64_t receivedBytes_=0;
  bool haveReference_=false;
  // A picture with no received fragment has no Partial to NACK from.
  struct MissingFrame { Clock::time_point noticed; Clock::time_point lastRepair{}; unsigned attempts=0; };
  std::map<std::uint64_t, MissingFrame> missingFrames_;
  void discardThrough(std::uint64_t id,bool lost=false);
};
class Peer {
public:
  explicit Peer(const Options& options,DatagramIo io = {});
  ~Peer();
  Peer(const Peer&) = delete;
  Peer& operator=(const Peer&) = delete;
  void start();
  void stop();
  void cancel() { running_=false; userMailbox_->alive=false; sendReady_.notify_all(); }
  bool running() const { return running_.load(); }
  unsigned stopReason() const { return stopReason_.load(); }
  bool ready() const { return ready_.load(); }
  // Called before encoding RAW captures. Never discard encoded references to
  // make space: a negotiated mobile receiver can instead skip superseded raw
  // captures while an IDR or transient wire backlog drains.
  bool acceptsCapture() {
    if(!ready_ || !running_ || videoPaused_ || peerVideoHidden_) return false;
    if(!peerVideoLimit_) return true;
    std::lock_guard lock(sendMutex_);
    const auto queued=tx_.queuedVideoBytes();
    const auto budget=std::max(1000000U,videoBudget_.load());
    return static_cast<double>(queued)*8000.0/(budget*1.2)<=std::max(20.0,2000.0/std::max(1U,options_.fps));
  }
  bool inputAvailable() const { return options_.input && !options_.sharing && !inputSuspended_.load() && !remoteCapturePaused_.load() && !remoteControlOff_.load(); }
  // The person at the host turned remote control off (Ctrl+Alt+K / Control+Command+K).
  bool remoteControlOff() const { return remoteControlOff_.load(); }
  bool capturePaused() const { return remoteCapturePaused_.load(); }
  void setCapturePaused(bool paused);
  // Last authenticated application RTT; absent until a supporting peer replies.
  std::optional<double> controlRoundTripMs() const { const auto ms=controlAppRtt_.load(); return ms<0 ? std::nullopt : std::optional<double>{ms}; }
  void video(const Frame& frame);
  void videoPrepared(std::shared_ptr<const PreparedFrame> frame);
  void pauseVideo(bool paused);
  struct VideoFeedback {
    std::uint64_t serial=0, deliveredBytes=0;
    std::uint64_t completedFrame=0, sentFrame=0;
    bool congested=false;
    Clock::time_point received{};
  };
  VideoFeedback videoFeedback() const;
  void input(const Input& input);
  // Optional single analog controller. Caller sends a full snapshot at least
  // every 50 ms while captured, neutral first; no virtual capability is assumed.
  bool gamepadAvailable() const;
  bool gamepad(const GamepadState& state,std::uint32_t expectedGeneration);
  std::function<bool()> onGamepadAvailable;
  // Explicit native UI action. Whole reliable sequence is accepted or none is
  // queued. The negotiated modern control permission and generation must match.
  bool shortcut(std::span<const std::uint16_t> keys,std::uint32_t expectedGeneration);
  bool releaseForShortcuts(std::uint32_t expectedGeneration);
  bool releaseForController(std::uint32_t expectedGeneration);
  // Negotiated capability stays known during a temporary capture/input pause.
  // text() separately checks live availability, so the UI never silently falls
  // back to unacknowledged ASCII typing merely because a capable host paused.
  bool textAvailable() const { return !options_.host && !options_.sharing && options_.input && running_ && ready_ && peerUnicode_; }
  // True means queued, not that the foreground application accepted the edit.
  bool text(const std::string& utf8,std::uint32_t expectedGeneration=0);
  bool preciseScrollAvailable() const { return !options_.host && !options_.sharing && options_.input && running_ && ready_ && peerPreciseScroll_; }
  bool clipboardAvailable() const { return !options_.host && options_.input && !options_.sharing && running_ && ready_ && peerClipboard_; }
  bool macHost() const { return !options_.host && ready_ && peerMacHost_; }
  using ClipboardResult=std::function<void(unsigned,std::string)>;
  bool clipboard(bool write,const std::string& utf8,ClipboardResult completed);
  bool localClipboardAvailable() const {return !options_.host && options_.input && !options_.sharing && running_ && ready_ && static_cast<bool>(onClipboard);}
  void localClipboard(bool write,const std::string& utf8,ClipboardResult completed);
  using ClipboardHandler=std::function<void(bool,std::string,std::function<bool()>,ClipboardResult)>;
  ClipboardHandler onClipboard;
  // Desktop shell owns consent, disk I/O and hashing. The media worker only
  // relays bounded authenticated messages through the low-priority data lane.
  bool filesAvailable() const {return options_.files && options_.input && !options_.sharing && running_ && ready_ && peerFiles_;}
  bool fileMessage(const Bytes& body,std::uint32_t expectedGeneration=0);
  bool configureFiles(bool enabled) {if(running_)return false;options_.files=enabled;return true;}
  // Updated on every authenticated peer generation, even with files disabled.
  std::uint32_t remoteGeneration() const {return fileGeneration_.load();}
  std::uint32_t fileGeneration() const {return remoteGeneration();}
  std::function<void(Bytes)> onFile;
  // Chat/annotation payloads are allowed in view-only sharing and control sessions.
  bool collabAvailable() const { return options_.collab && running_ && ready_ && peerCollab_; }
  bool collab(const Bytes& payload);
  std::function<void(Bytes)> onCollab;
  void audio(const AudioSamples& samples);
  void audioPrepared(const Bytes& packet, bool opus);
  void setAudioMuted(bool muted);
  // Viewer only: the picture is not on screen (app in the background). Asks a
  // supporting host to stop sending fresh video ("SVH1"); old hosts ignore it.
  // Showing again requests a keyframe.
  void setVideoHidden(bool hidden);
  bool peerVideoHidden() const { return peerVideoHidden_.load(); }
  void setVoiceState(voice::State state);
  void voicePacket(voice::Packet packet);
  void forwardVoice(const voice::Packet& packet);
  bool voiceListening() const;
  unsigned voiceSpeaker() const { return options_.host ? options_.voiceSlot : voiceSlot_.load(); }
  bool audioReady() const { return options_.audio && options_.host && peerAudio_ && !peerAudioMuted_ && ready_ && running_; }
  bool opusAudioReady() const { return audioReady() && peerAudioOpus_; }
  void requestKeyframe();
  // Receiver ceiling and nominated RTT are optional backward-compatible hints.
  void receiveVideoLimit(std::uint32_t bitrate,double baselineRttMs=0) {
    receiveVideoLimit_=bitrate>=1000000 && bitrate<=50000000 ? bitrate:0;
    receiveBaselineMs_=std::isfinite(baselineRttMs) && baselineRttMs>0 && baselineRttMs<=3000 ? baselineRttMs:0;
  }
  // Host: advertise its capturable displays (control sessions only) and take
  // the latest validated viewer choice. Viewer: the host's last list and a
  // request to switch; the host remains the authority for what is captured.
  void setDisplays(display::List list);
  std::optional<std::uint8_t> takeDisplayRequest();
  std::optional<display::List> displays() const { std::lock_guard lock(displayMutex_); return peerDisplays_; }
  bool selectDisplay(std::uint8_t index);
  std::function<void(Frame)> onFrame;
  // Viewer-local stdin commands (e.g. recording) handled outside the peer.
  std::function<bool(const std::string&)> onNativeCommand;
  std::function<void(Input)> onInput;
  std::function<void(AudioSamples)> onAudio;
  std::function<void()> onAudioReset;
  std::function<void()> onKeyframe;
  std::function<void()> onStopped;
  std::function<void()> onReady;
  std::function<void(voice::Packet)> onVoice;
  std::uint64_t videoQueueDrops() const { return videoQueueDrops_.load(); }
  std::uint64_t repairedDatagrams() const { return repairedDatagrams_.load(); }
  std::uint64_t repairCacheMisses() const { return repairCacheMisses_.load(); }
  struct SocketStats { std::uint64_t sendTransientErrors,receiveTransientErrors; };
  SocketStats socketStats() const { return {sendTransientErrors_.load(),receiveTransientErrors_.load()}; }
  std::uint32_t recommendedBitrate() const { return videoBudget_.load(); }
  // True once the viewer declared a receive limit (mobile clients).
  bool videoLimited() const { return peerVideoLimit_.load()!=0; }
  struct ReceiveHealth {
    std::uint64_t videoPackets=0,videoFrames=0,nackRequests=0,lostFragments=0,referenceDrops=0;
    std::uint64_t audioDecoded=0,audioConcealed=0,audioLate=0;
    std::uint64_t sampleTimeMs=0;
  };
  ReceiveHealth receiveHealth() const {std::lock_guard lock(healthMutex_);return receiveHealth_;}
private:
  mutable std::mutex healthMutex_;
  ReceiveHealth receiveHealth_{};
  void loop();
  void sendLoop();
  void acknowledgeInput();
  void logHealth();
  bool queueInput(const Input& input);
  bool queueShortcut(std::span<const std::uint16_t> keys,std::uint32_t expectedGeneration,bool controller=false);
  bool transmit(snv2::PacketType type, const Bytes& payload, std::uint32_t stream = 0,
                std::uint64_t frame = 0, std::uint16_t flags = 0, bool reliable = false,
                Clock::time_point deadline = {},std::shared_ptr<std::atomic<std::uint32_t>> originalSent = {});
  bool datagram(const Bytes& bytes);
  void process(const Bytes& bytes);
  void deliverVideo(std::optional<Frame> frame = {});
  void queueVideoRepair(const Bytes& bytes);
  void serviceVideoRepairs();
  void announceVideoRate();
  void processUserMessage(Bytes body);
  void serviceUserMessages(Clock::time_point now);
  void sendVideoFragment(const PreparedFrame& frame,std::uint64_t id,std::size_t index,bool repair,Clock::time_point deadline = {},std::shared_ptr<std::atomic<std::uint32_t>> originalSent = {});
  Options options_;
  DatagramIo io_;
  std::atomic<std::uint64_t> sendTransientErrors_{0},receiveTransientErrors_{0};
  PacketCodec codec_;
  std::intptr_t socket_ = -1;
  bool timerResolution_=false;
  std::thread worker_;
  std::thread sender_;
  std::unique_ptr<InputWorker> inputWorker_;
  std::atomic<bool> running_{false}, ready_{false};
  std::mutex sendMutex_, videoMutex_;
  std::condition_variable sendReady_;
  TxScheduler tx_;
  std::atomic<bool> peerSack_{false}, outgoingNeedsKeyframe_{false};
  std::atomic<bool> peerAudio_{false};
  std::atomic<bool> peerAudioOpus_{false};
  std::atomic<bool> peerAudioMuted_{false}, audioMuted_{false};
  std::atomic<bool> peerVideoHidden_{false}, videoHidden_{false};
  void observeVideoHidden(bool hidden);
  std::atomic<bool> voiceJoined_{false},voiceMic_{false},voiceDeaf_{false};
  std::atomic<bool> peerVoiceJoined_{false},peerVoiceMic_{false},peerVoiceDeaf_{false},peerVoiceRedundant_{false};
  std::atomic<std::int64_t> peerVoiceAt_{0};
  std::atomic<unsigned> voiceSlot_{255};
  std::uint64_t lastVoicePreference_=0;
  Clock::time_point voiceRateAt_{};
  unsigned voiceRateCount_=0;
  std::mutex audioMutex_;
  std::unique_ptr<sanser::audio::Encoder> audioEncoder_;
  std::unique_ptr<sanser::audio::ReceiveWorker> audioReceiver_;
  std::uint64_t audioSequence_=0;
  std::atomic<std::uint64_t> opusTxPackets_{0},opusTxBytes_{0};
  bool receivingOpus_=false;
  std::atomic<std::uint64_t> queuedKeys_{0},queuedButtons_{0};
  std::atomic<std::uint64_t> deliveredKeys_{0},deliveredButtons_{0};
  std::uint64_t lastAudio_=0;
  std::uint64_t lastAudioPreference_=0, lastVideoHidden_=0;
  std::atomic<bool> videoPaused_{false};
  mutable std::mutex feedbackMutex_;
  VideoFeedback feedback_{};
  std::atomic<std::uint64_t> videoQueueDrops_{0};
  std::atomic<std::uint64_t> repairedDatagrams_{0}, repairCacheMisses_{0},repairUnsentIgnored_{0};
  std::atomic<std::uint64_t> offeredBytes_{0};
  std::atomic<std::uint64_t> sentVideoPayloadBytes_{0};
  VideoDeliveryWindow deliveryWindow_;
  VideoDeliveryWindow::Sample lastDelivery_;
  std::atomic<std::uint32_t> videoBudget_{0},receiveVideoLimit_{0};
  std::atomic<double> receiveBaselineMs_{0};
  std::atomic<std::uint32_t> peerVideoLimit_{0};
  std::uint64_t lastVideoRateSequence_=0;
  std::uint64_t lastDelayFeedbackSequence_=0;
  double minimumControlRtt_=0;
  DelayRatePolicy delayRate_;
  std::uint32_t videoCeiling() const { const auto limit=peerVideoLimit_.load();return limit ? std::min(options_.bitrate,limit):options_.bitrate; }
  std::uint64_t receivedVideoDatagrams_=0, lastReportedBytes_=0, lastReportedLoss_=0, lastFeedbackDrops_=0;
  unsigned congestionWindows_=0, recoveryWindows_=0, busyWindows_=0;
  bool peerVideoProgress_=false;
  Clock::time_point lastVideoFeedback_{};
  Clock::time_point lastVideoProgress_{};
  std::uint32_t generation_ = 0, peerGeneration_ = 0;
  std::set<std::uint32_t> previousGenerations_;
  std::uint64_t lastVideo_ = 0, lastMouse_ = 0;
  std::uint64_t sequences_[3]{}, deliveredInput_ = 0, completedVideoFrame_=0;
  std::atomic<std::uint64_t> frame_{0};
  ReplayWindow replay_[3];
  struct Pending { Bytes bytes; Clock::time_point sent, created; unsigned attempts; bool sacked = false, queued = true; Input::Kind kind = Input::Reset; };
  std::map<std::uint64_t, Pending> pending_;
  // Optional authenticated input-only reset. Acknowledging its sequence fence
  // is required before input resumes; video/control keep their own lifetime.
  bool peerInputRecovery_=false, inputRecoveryPending_=false, inputLeaseArmed_=false;
  std::atomic<bool> peerUnicode_{false};
  std::atomic<bool> peerPreciseScroll_{false};
  std::atomic<bool> peerClipboard_{false};
  std::atomic<bool> peerMacHost_{false};
  std::atomic<bool> peerFiles_{false};
  std::atomic<bool> peerCollab_{false};
  int announcedCollab_=-1;
  CollabRate collabRate_;
  std::atomic<bool> peerGamepad_{false};
  std::atomic<std::int64_t> peerGamepadAt_{0};
  std::uint64_t lastGamepad_=0,lastGamepadCapability_=0;
  std::atomic<std::uint32_t> fileGeneration_{0};
  int announcedFiles_=-1;
  struct UserMailbox {
    std::mutex mutex;std::atomic<bool> alive{true};std::uint64_t epoch=0;unsigned hostJobs=0,localJobs=0,servicing=0;
    std::deque<Bytes> replies;
  };
  std::shared_ptr<UserMailbox> userMailbox_=std::make_shared<UserMailbox>();
  struct ClipboardPending { Clock::time_point created;ClipboardResult result; };
  std::mutex userMutex_;
  UserMessages userMessages_;
  std::map<std::uint64_t,ClipboardPending> clipboardPending_;
  std::uint64_t clipboardSerial_=0;
  Clock::time_point lastUserPoll_{},lastClipboardRequest_{};
  int announcedUserCapabilities_=-1;
  std::atomic<bool> inputSuspended_{false};
  std::atomic<bool> localCapturePaused_{false}, remoteCapturePaused_{false}, remoteControlOff_{false};
  bool controlOffSent_=false; // host: worker thread only
  std::uint64_t inputRecoverySerial_=0, inputRecoveryFence_=0, receivedRecoverySerial_=0, receivedRecoveryFence_=0;
  Clock::time_point inputRecoveryStarted_{}, inputRecoverySent_{}, inputLeaseAt_{};
  std::uint64_t lastInputAck_=0;
  InputDeliveryPolicy inputDelivery_;
  RoundTripProbe controlProbe_;
  std::atomic<double> controlAppRtt_{-1};
  std::uint64_t inputRttUs_=0,inputRttSamples_=0;
  std::uint64_t inputSendQueueUs_=0,inputSendSamples_=0,inputRetryCount_=0;
  std::mutex keyframeRequestMutex_;
  std::map<std::uint64_t, Input> receivedInputs_;
  Reassembler reassembler_;
  struct CachedVideo { std::shared_ptr<const PreparedFrame> frame; Clock::time_point sent; std::deque<std::uint16_t> repair; Clock::time_point lastRequest{}; std::shared_ptr<std::atomic<std::uint32_t>> originalSent; };
  std::map<std::uint64_t,CachedVideo> videoCache_;
  std::size_t videoCacheBytes_=0;
  Clock::time_point lastReceived_ = Clock::now(), lastKeyframe_{};
  Clock::time_point lastVideoReceived_ = Clock::now();
  bool needKeyframe_ = true;
  std::uint64_t rawDatagrams_=0, authRejected_=0, videoDatagrams_=0, completedFrames_=0, keyframeWaitDropped_=0, nackSent_=0;
  std::atomic<unsigned> stopReason_{0};
  mutable std::mutex displayMutex_;
  std::optional<display::List> localDisplays_, peerDisplays_;
  std::optional<std::uint8_t> requestedDisplay_;
  display::Request displayRequest_;
  std::uint64_t lastDisplaySequence_=0;
  std::string announcedDisplay_;
  void announceDisplays();
};
struct PeerStop { Peer& peer; ~PeerStop() { peer.stop(); } };
}

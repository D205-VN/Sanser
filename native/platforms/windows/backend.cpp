#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <shellapi.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <wmcodecdsp.h>
#include <codecapi.h>
#include <wrl/client.h>
#include "nv12_convert.h"
#include "transport.h"
#include "clipboard.h"
#include "windows_mac_clipboard.h"
#include "clipboard_paste_gate.h"
#include "wheel_input.h"
#include "telemetry.h"
#include "broadcast.h"
#include "gamepad.h"
#include "voice_runtime.h"
#include "voice_panel.h"
#include "decode_worker.h"
#include "recording_tap.h"
#include "latest_frame_worker.h"
#include "audio_player.h"
#include "audio_capture.h"
#include "engine.h"
#include "keyboard.h"
#include "window_presenter.h"
#include "ime_panel.h"
#include "shortcuts_panel.h"
#include "controller_input.h"
#include "desktop_duplication.h"
#include "privacy_screen.h"
#include "control_cutoff.h"
#include "collab.h"
#include "blocked_apps.h"
#include "../../windows-uac/client.h"
#include "mf_video_packet_encoder.h"
#include <algorithm>
#include <memory>
#include <mutex>
#include <optional>
#include <iostream>
#include <set>
#include <stdexcept>
#include <fstream>
#include <cstdlib>
#include <functional>
#include "text_input.h"
using Microsoft::WRL::ComPtr;
namespace sanser::desktop {
namespace {
void check(HRESULT hr,const char* operation) { if(FAILED(hr)) throw std::runtime_error(std::string(operation)+" failed ("+std::to_string(static_cast<unsigned long>(hr))+")"); }
struct Runtime {
  Runtime() { check(CoInitializeEx(nullptr,COINIT_MULTITHREADED),"COM startup"); check(MFStartup(MF_VERSION),"Media Foundation startup"); }
  ~Runtime() { MFShutdown(); CoUninitialize(); }
};
class Injector {
public:
  using Send=std::function<UINT(UINT,INPUT*,int)>;
  // Blocked apps: a dropped batch counts as delivered, so releases are not retried.
  explicit Injector(const DesktopDuplicator& display,Send send=[](UINT count,INPUT* input,int size) { return sanser::blocked::windowsInputAllowed(input,count) ? sanser::uac::sendInput(count,input,size) : count; })
    : send_(std::move(send)) { setViewport(display.left(),display.top(),display.width(),display.height()); }
  ~Injector() { reset(); }
  void setViewport(long left,long top,std::uint32_t width,std::uint32_t height) {
    std::lock_guard lock(viewportMutex_);
    viewport_={left,top,std::max(1U,width),std::max(1U,height)};
  }
  void apply(const Input& event) {
    // Privacy screen: apply/release the helper's local-input block on this
    // injecting thread (session start delivers a Reset here first).
    sanser::uac::syncLocalInputBlock();
    if(event.kind==Input::Reset) { reset(); return; }
    if(event.kind==Input::Text) {
      const auto text=sanser::textInputUtf16(event.text); if(!text) return;
      reset();
      // Do not turn a literal edit into shortcuts if a modifier release failed.
      if(!keys_.empty() || !buttons_.empty() || !unicodeUps_.empty()) return;
      for(const auto unit:*text) {
        INPUT pair[2]{};
        for(auto& input:pair) {
          input.type=INPUT_KEYBOARD;
          if(unit=='\n' || unit=='\t') input.ki.wVk=unit=='\n' ? VK_RETURN:VK_TAB;
          else { input.ki.wScan=unit; input.ki.dwFlags=KEYEVENTF_UNICODE; }
        }
        pair[1].ki.dwFlags|=KEYEVENTF_KEYUP;
        const auto sent=send_(2,pair,sizeof(INPUT));
        if(sent!=2) {
          if(sent==1) unicodeUps_.push_back(pair[1]);
          std::cerr<<"SNINPUT_TEXT_REJECTED inputRejected=1"<<std::endl;
          return;
        }
      }
      return;
    }
    INPUT input{};
    if(event.kind==Input::Key) {
      const auto scan=windowsKey(event.code); if(!scan) return;
      input.type=INPUT_KEYBOARD; input.ki.wScan=scan&255; input.ki.dwFlags=KEYEVENTF_SCANCODE|(scan&256?KEYEVENTF_EXTENDEDKEY:0)|(event.down?0:KEYEVENTF_KEYUP);
    } else {
      Viewport viewport;
      { std::lock_guard lock(viewportMutex_); viewport=viewport_; }
      input.type=INPUT_MOUSE;
      const auto vx=GetSystemMetrics(SM_XVIRTUALSCREEN),vy=GetSystemMetrics(SM_YVIRTUALSCREEN);
      const auto vw=std::max(1,GetSystemMetrics(SM_CXVIRTUALSCREEN)-1),vh=std::max(1,GetSystemMetrics(SM_CYVIRTUALSCREEN)-1);
      double targetX=viewport.left+event.x/65535.0*(viewport.width-1);
      double targetY=viewport.top+event.y/65535.0*(viewport.height-1);
      if(const auto allowed=sanser::blocked::windowsAllowedRegion()) {
        const long px=static_cast<long>(targetX),py=static_cast<long>(targetY);
        if(!sanser::blocked::Region::contains(*allowed,px,py)) {
          if(event.kind==Input::Move && buttons_.empty()) return;
          if((event.kind==Input::Move && !buttons_.empty()) || (event.kind==Input::Button && !event.down)) {
            const auto clamped=sanser::blocked::Region::clampPoint(*allowed,px,py);
            targetX=static_cast<double>(clamped.first); targetY=static_cast<double>(clamped.second);
          }
        }
      }
      input.mi.dx=static_cast<LONG>((targetX-vx)*65535/vw);
      input.mi.dy=static_cast<LONG>((targetY-vy)*65535/vh);
      input.mi.dwFlags=MOUSEEVENTF_MOVE|MOUSEEVENTF_ABSOLUTE|MOUSEEVENTF_VIRTUALDESK;
      if(event.kind==Input::Button) {
        if(event.code>2) return;
        static constexpr DWORD down[]={MOUSEEVENTF_LEFTDOWN,MOUSEEVENTF_RIGHTDOWN,MOUSEEVENTF_MIDDLEDOWN};
        static constexpr DWORD up[]={MOUSEEVENTF_LEFTUP,MOUSEEVENTF_RIGHTUP,MOUSEEVENTF_MIDDLEUP};
        input.mi.dwFlags|=event.down?down[event.code]:up[event.code];
      }
      if(event.kind==Input::Scroll) {
        // Codes 2/3 are already in 1/120 notch (WHEEL_DELTA) units.
        if(event.code>3)return; input.mi.dwFlags=event.code%2 ? MOUSEEVENTF_HWHEEL:MOUSEEVENTF_WHEEL;
        input.mi.mouseData=static_cast<DWORD>(event.code>1 ? static_cast<int>(event.delta):static_cast<int>(event.delta)*WHEEL_DELTA);
      }
    }
    // Only track transitions accepted by the OS/helper. A failed release must
    // remain owned so Reset can retry after an elevated app/desktop returns.
    if(send_(1,&input,sizeof(input))==1) {
      if(event.kind==Input::Key) { if(event.down) keys_.insert(event.code); else keys_.erase(event.code); }
      if(event.kind==Input::Button) { if(event.down) buttons_.insert(event.code); else buttons_.erase(event.code); }
    } else {
      const auto now=Clock::now();
      if(lastFailure_.time_since_epoch().count()==0 || now-lastFailure_>=std::chrono::seconds(1)) {
        std::cerr<<"SNINPUT_OS_REJECTED inputRejected=1 kind="<<static_cast<unsigned>(event.kind)<<" retryHeldRelease=1"<<std::endl;
        lastFailure_=now;
      }
    }
  }
private:
  void reset() {
    for(auto it=unicodeUps_.begin();it!=unicodeUps_.end();) {
      if(send_(1,&*it,sizeof(INPUT))==1) it=unicodeUps_.erase(it); else ++it;
    }
    for(auto it=keys_.begin();it!=keys_.end();) {
      const auto scan=windowsKey(*it); INPUT input{}; input.type=INPUT_KEYBOARD; input.ki.wScan=scan&255;
      input.ki.dwFlags=KEYEVENTF_SCANCODE|KEYEVENTF_KEYUP|(scan&256?KEYEVENTF_EXTENDEDKEY:0);
      if(send_(1,&input,sizeof(input))==1) it=keys_.erase(it); else ++it;
    }
    static constexpr DWORD up[]={MOUSEEVENTF_LEFTUP,MOUSEEVENTF_RIGHTUP,MOUSEEVENTF_MIDDLEUP};
    for(auto it=buttons_.begin();it!=buttons_.end();) {
      INPUT input{}; input.type=INPUT_MOUSE; input.mi.dwFlags=up[*it];
      if(send_(1,&input,sizeof(input))==1) it=buttons_.erase(it); else ++it;
    }
  }
  struct Viewport { long left=0,top=0; std::uint32_t width=1,height=1; };
  std::mutex viewportMutex_; Viewport viewport_;
  std::set<std::uint16_t> keys_,buttons_;
  std::vector<INPUT> unicodeUps_;
  Send send_;
  Clock::time_point lastFailure_{};
};
struct Image { Bytes pixels; std::uint32_t width=0,height=0; Clock::time_point decodedAt=Clock::now(); };
struct Nv12Image { Bytes pixels; std::uint32_t width=0,height=0,stride=0,rows=0,left=0,top=0; Clock::time_point decodedAt=Clock::now(); };
Image convertNv12(const Nv12Image& source) {
  const auto width=source.width,height=source.height,stride=source.stride;
  if(!width || !height || source.left+width>stride || source.top+height>source.rows || source.rows%2
      || source.pixels.size()<static_cast<std::size_t>(stride)*source.rows*3/2)
    throw std::runtime_error("Invalid NV12 display aperture");
  Image image{Bytes(static_cast<std::size_t>(width)*height*4),width,height,source.decodedAt};
  // Banded across a few threads: this runs on every displayed frame.
  convertNv12ToBgra(source.pixels.data(),stride,source.rows,source.left,source.top,width,height,image.pixels.data());
  return image;
}
void setDisplayAperture(IMFMediaType* type,Nv12Image& image,std::uint32_t codedWidth,std::uint32_t codedHeight) {
  image.width=codedWidth; image.height=codedHeight; image.rows=codedHeight;
  // MF_MT_FRAME_SIZE includes H.264 macroblock padding (e.g. 1846 -> 1856).
  // UV still starts after all coded rows, even when only a smaller aperture
  // is displayed. Keep its storage geometry separate from visible dimensions.
  for(const auto& key:{MF_MT_MINIMUM_DISPLAY_APERTURE,MF_MT_GEOMETRIC_APERTURE}) {
    MFVideoArea area{}; UINT32 size=0;
    if(FAILED(type->GetBlob(key,reinterpret_cast<UINT8*>(&area),sizeof(area),&size)) || size!=sizeof(area)) continue;
    if(area.OffsetX.value<0 || area.OffsetY.value<0 || area.Area.cx<=0 || area.Area.cy<=0
        || static_cast<std::uint32_t>(area.OffsetX.value)+static_cast<std::uint32_t>(area.Area.cx)>codedWidth
        || static_cast<std::uint32_t>(area.OffsetY.value)+static_cast<std::uint32_t>(area.Area.cy)>codedHeight)
      throw std::runtime_error("Invalid decoder display aperture");
    image.left=static_cast<std::uint32_t>(area.OffsetX.value); image.top=static_cast<std::uint32_t>(area.OffsetY.value);
    image.width=static_cast<std::uint32_t>(area.Area.cx); image.height=static_cast<std::uint32_t>(area.Area.cy); return;
  }
}
class Decoder {
public:
  Decoder(std::uint32_t width, std::uint32_t height, std::function<void(Nv12Image)> output) : output_(std::move(output)) {
    check(CoCreateInstance(CLSID_CMSH264DecoderMFT,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&decoder_)),"Create H.264 decoder");
    ComPtr<IMFMediaType> input; check(MFCreateMediaType(&input),"Create video type");
    check(input->SetGUID(MF_MT_MAJOR_TYPE,MFMediaType_Video),"Set video type"); check(input->SetGUID(MF_MT_SUBTYPE,MFVideoFormat_H264),"Set H.264 type");
    check(MFSetAttributeSize(input.Get(), MF_MT_FRAME_SIZE, width, height), "Set H.264 frame size");
    check(decoder_->SetInputType(0,input.Get(),0),"Configure H.264 decoder");
    configureOutput();
    ComPtr<ICodecAPI> codec; bool lowLatency=false;
    if(SUCCEEDED(decoder_.As(&codec))) { VARIANT low{}; low.vt=VT_UI4; low.ulVal=1; lowLatency=SUCCEEDED(codec->SetValue(&CODECAPI_AVLowLatencyMode,&low)); }
    ComPtr<IMFAttributes> attributes;
    if(SUCCEEDED(decoder_->GetAttributes(&attributes))) (void)attributes->SetUINT32(MF_LOW_LATENCY,TRUE);
    std::cout<<"SNV2_DECODER lowLatency="<<(lowLatency ? 1 : 0)<<std::endl;
    decoder_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING,0); decoder_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM,0);
  }
  void decode(const Frame& frame) {
    ComPtr<IMFSample> sample; ComPtr<IMFMediaBuffer> buffer;
    check(MFCreateSample(&sample),"Create sample"); check(MFCreateMemoryBuffer(static_cast<DWORD>(frame.data.size()),&buffer),"Allocate sample");
    BYTE* target=nullptr; check(buffer->Lock(&target,nullptr,nullptr),"Lock sample"); std::copy(frame.data.begin(),frame.data.end(),target); buffer->Unlock();
    buffer->SetCurrentLength(static_cast<DWORD>(frame.data.size())); sample->AddBuffer(buffer.Get()); sample->SetSampleTime(time_); sample->SetSampleDuration(166667); time_+=166667;
    sample->SetUINT32(MFSampleExtension_CleanPoint,frame.keyframe ? TRUE : FALSE);
    if(firstInput_) { sample->SetUINT32(MFSampleExtension_Discontinuity,TRUE); firstInput_=false; }
    auto status=decoder_->ProcessInput(0,sample.Get(),0);
    if(status==MF_E_NOTACCEPTING) { drain(); status=decoder_->ProcessInput(0,sample.Get(),0); }
    check(status,"Submit H.264 frame"); drain();
  }
private:
  void configureOutput() {
    for(DWORD index=0;;++index) { ComPtr<IMFMediaType> type; const auto status=decoder_->GetOutputAvailableType(0,index,&type); if(status==MF_E_NO_MORE_TYPES) break; check(status,"Get decoder output type"); GUID subtype{}; type->GetGUID(MF_MT_SUBTYPE,&subtype); if(subtype!=MFVideoFormat_NV12) continue; if(SUCCEEDED(decoder_->SetOutputType(0,type.Get(),0))) { type_=type; return; } }
    throw std::runtime_error("H.264 decoder does not provide NV12 output");
  }
  void drain() {
    for(unsigned iteration=0;iteration<16;++iteration) {
      MFT_OUTPUT_STREAM_INFO info{}; check(decoder_->GetOutputStreamInfo(0,&info),"Get decoder buffer size");
      MFT_OUTPUT_DATA_BUFFER output{}; output.dwStreamID=0;
      ComPtr<IMFSample> sample; ComPtr<IMFMediaBuffer> buffer;
      if(!(info.dwFlags&MFT_OUTPUT_STREAM_PROVIDES_SAMPLES)) { check(MFCreateSample(&sample),"Create output sample"); check(MFCreateMemoryBuffer(info.cbSize,&buffer),"Allocate output sample"); sample->AddBuffer(buffer.Get()); output.pSample=sample.Get(); }
      DWORD flags=0; auto status=decoder_->ProcessOutput(0,1,&output,&flags); if(output.pEvents) output.pEvents->Release();
      ComPtr<IMFSample> owned;
      if(!sample && output.pSample) owned.Attach(output.pSample);
      if(status==MF_E_TRANSFORM_STREAM_CHANGE) { configureOutput(); continue; }
      if(status==MF_E_TRANSFORM_NEED_MORE_INPUT) return;
      check(status,"Decode H.264 frame");
      if(!output.pSample) return;
      check(output.pSample->ConvertToContiguousBuffer(&buffer),"Read decoded frame");
      UINT32 width=0,height=0; check(MFGetAttributeSize(type_.Get(),MF_MT_FRAME_SIZE,&width,&height),"Get decoded size");
      if(width<64||height<64||width>3840||height>2160||width%2||height%2) throw std::runtime_error("Invalid decoded dimensions");
      UINT32 strideValue=width; type_->GetUINT32(MF_MT_DEFAULT_STRIDE,&strideValue); const auto stride=static_cast<LONG>(strideValue);
      if(stride<static_cast<LONG>(width)||stride>16384) throw std::runtime_error("Invalid decoder stride");
      Nv12Image image; image.stride=static_cast<std::uint32_t>(stride); setDisplayAperture(type_.Get(),image,width,height);
      BYTE* data=nullptr; DWORD size=0; check(buffer->Lock(&data,nullptr,&size),"Lock decoded frame");
      if(static_cast<std::size_t>(size)<static_cast<std::size_t>(stride)*height*3/2) { buffer->Unlock(); throw std::runtime_error("Truncated decoded image"); }
      image.pixels.assign(data,data+static_cast<std::size_t>(stride)*height*3/2);
      buffer->Unlock(); output_(std::move(image)); if(!reported_) { reported_=true; std::cout<<"SNV2_FIRST_FRAME decoded=1"<<std::endl; }
    }
  }
  ComPtr<IMFTransform> decoder_; ComPtr<IMFMediaType> type_; std::function<void(Nv12Image)> output_; LONGLONG time_=0; bool reported_=false,firstInput_=true;
};
struct WindowState {
  static constexpr UINT macClipboardCommand=0x1eb0;
  static constexpr UINT macEditingCommand=0x1ea0;
  bool viewOnly=false;
  bool userClosed=false;
  bool inputPaused=false;
  bool pointerHidden=false; // the host turned remote control off
  std::unique_ptr<WindowsTextInput> textInput;
  std::unique_ptr<WindowsShortcuts> shortcuts;
  std::unique_ptr<WindowsControllerInput> controller;
  std::function<void(Input)> sendInput; std::mutex mutex; std::shared_ptr<const Image> image;
  bool released=false; RECT video{};
  // Borderless full screen over the window's monitor (covers the taskbar).
  static constexpr UINT fullscreenCommand=0x1ec0;
  bool fullscreen=false; WINDOWPLACEMENT windowed{sizeof(WINDOWPLACEMENT)};
  std::set<std::uint16_t> capturedButtons;
  WheelInput wheel;
  bool macClipboardShortcuts=true;
  // On by default: a Windows user expects Ctrl+X/A/Z/S to work on a Mac.
  // The window menu restores raw Control for Terminal and games.
  bool macEditingShortcuts=true;
  std::function<bool()> macHost=[] {return false;};
  WindowPresenter presenter;
  std::weak_ptr<const Image> lastPresented;
  std::uint64_t painted=0,paintUs=0,decodedToPaintUs=0;
  // Auto-reset event coalesces decoded frames instead of queuing a UI message
  // for every frame. Painting retains a snapshot without blocking decoding.
  HANDLE frameReady=CreateEventW(nullptr,FALSE,FALSE,nullptr);
  WindowState() { if(!frameReady) throw std::runtime_error("Unable to create frame notification"); }
  ~WindowState() { if(controller)controller->detach();if(shortcuts)shortcuts->detach();if(textInput) { textInput->detach(); textInput.reset(); } CloseHandle(frameReady); }
};
std::uint16_t windowsHid(WPARAM key,LPARAM detail) {
  auto scan=static_cast<std::uint16_t>((detail>>16)&0xff);
  bool extended=(detail&(1LL<<24))!=0;
  // Some IMEs and injected Windows keyboard messages omit lParam's scan code.
  // Resolve their virtual key rather than silently dropping ordinary typing.
  if(!scan) {
    const auto mapped=MapVirtualKeyW(static_cast<UINT>(key),MAPVK_VK_TO_VSC_EX);
    scan=static_cast<std::uint16_t>(mapped&255); extended=(mapped&0xff00)==0xe000;
  }
  return hidFromWindows(static_cast<std::uint16_t>(scan|(extended ? 0x100 : 0)));
}
void setFullscreen(HWND window,WindowState& state,bool enabled) {
  if(state.fullscreen==enabled) return;
  const auto style=GetWindowLongPtrW(window,GWL_STYLE);
  if(enabled) {
    MONITORINFO monitor{sizeof(MONITORINFO)};
    if(!GetWindowPlacement(window,&state.windowed) || !GetMonitorInfoW(MonitorFromWindow(window,MONITOR_DEFAULTTONEAREST),&monitor)) return;
    SetWindowLongPtrW(window,GWL_STYLE,(style&~WS_OVERLAPPEDWINDOW)|WS_POPUP);
    const auto& area=monitor.rcMonitor;
    SetWindowPos(window,HWND_TOP,area.left,area.top,area.right-area.left,area.bottom-area.top,SWP_NOOWNERZORDER|SWP_FRAMECHANGED|SWP_NOACTIVATE);
  } else {
    SetWindowLongPtrW(window,GWL_STYLE,(style&~WS_POPUP)|WS_OVERLAPPEDWINDOW);
    SetWindowPlacement(window,&state.windowed);
    SetWindowPos(window,nullptr,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOZORDER|SWP_NOOWNERZORDER|SWP_FRAMECHANGED);
  }
  state.fullscreen=enabled;
  if(auto menu=GetSystemMenu(window,FALSE)) CheckMenuItem(menu,WindowState::fullscreenCommand,MF_BYCOMMAND|(enabled ? MF_CHECKED:MF_UNCHECKED));
  InvalidateRect(window,nullptr,FALSE);
}
LRESULT CALLBACK windowProc(HWND window,UINT message,WPARAM w,LPARAM l) {
  auto* state=reinterpret_cast<WindowState*>(GetWindowLongPtrW(window,GWLP_USERDATA));
  if(message==WM_NCCREATE) { state=static_cast<WindowState*>(reinterpret_cast<CREATESTRUCTW*>(l)->lpCreateParams); SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(state)); }
  if(!state) return DefWindowProcW(window,message,w,l);
  if(message==WM_DROPFILES) {
    // A file dragged from Explorer onto the remote picture: offer the first
    // plain file to the other computer, which still has to accept it.
    const auto drop=reinterpret_cast<HDROP>(w);
    const auto count=DragQueryFileW(drop,0xFFFFFFFF,nullptr,0);
    for(UINT index=0;index<count;++index) {
      const auto length=DragQueryFileW(drop,index,nullptr,0);
      if(!length || length>=sanser::desktop::fileDropMaxPath) continue;
      std::wstring path(length+1,L'\0');
      DragQueryFileW(drop,index,path.data(),length+1); path.resize(length);
      const auto attributes=GetFileAttributesW(path.c_str());
      if(attributes==INVALID_FILE_ATTRIBUTES || (attributes&FILE_ATTRIBUTE_DIRECTORY)) continue;
      const int bytes=WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,path.c_str(),static_cast<int>(path.size()),nullptr,0,nullptr,nullptr);
      if(bytes<=0) continue;
      std::string utf8(static_cast<std::size_t>(bytes),'\0');
      WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,path.c_str(),static_cast<int>(path.size()),utf8.data(),bytes,nullptr,nullptr);
      sanser::desktop::fileDropSend(utf8);
      break;
    }
    DragFinish(drop); return 0;
  }
  if(message==WM_SYSCOMMAND && (w&0xfff0)==WindowState::fullscreenCommand) {
    if(!state->viewOnly) state->sendInput(Input{});
    setFullscreen(window,*state,!state->fullscreen); return 0;
  }
  if(message==WM_SYSCOMMAND && ((w&0xfff0)==WindowState::macClipboardCommand || (w&0xfff0)==WindowState::macEditingCommand)) {
    if(!state->viewOnly && state->macHost()) {
      state->sendInput(Input{});
      if((w&0xfff0)==WindowState::macEditingCommand) {
        state->macEditingShortcuts=!state->macEditingShortcuts;
        if(state->macEditingShortcuts)state->macClipboardShortcuts=true;
      } else {
        state->macClipboardShortcuts=!state->macClipboardShortcuts;
        if(!state->macClipboardShortcuts)state->macEditingShortcuts=false;
      }
      if(auto menu=GetSystemMenu(window,FALSE)) {
        CheckMenuItem(menu,WindowState::macClipboardCommand,MF_BYCOMMAND|(state->macClipboardShortcuts ? MF_CHECKED:MF_UNCHECKED));
        CheckMenuItem(menu,WindowState::macEditingCommand,MF_BYCOMMAND|(state->macEditingShortcuts ? MF_CHECKED:MF_UNCHECKED));
      }
    }
    return 0;
  }
  if(message==WM_SYSCOMMAND && (w&0xfff0)==WindowsControllerInput::menuCommand && state->controller) {state->controller->toggle();return 0;}
  if(message==WM_TIMER && w==WindowsControllerInput::timerId && state->controller) {state->controller->refresh();return 0;}
  if((message==WM_KILLFOCUS || (message==WM_ACTIVATE && LOWORD(w)==WA_INACTIVE) || message==WM_ENTERMENULOOP || message==WM_ENTERSIZEMOVE || message==WM_CLOSE) && state->controller)state->controller->stop();
  if(message==WM_NCDESTROY && state->controller)state->controller->detach();
  if(message==WM_SYSCOMMAND && (w&0xfff0)==WindowsShortcuts::menuCommand && state->shortcuts) {state->shortcuts->toggle();return 0;}
  if(message==WM_SYSCOMMAND && (w&0xfff0)==WindowsTextInput::menuCommand && state->textInput) { state->textInput->toggle(); return 0; }
  if(message==WM_ACTIVATE && LOWORD(w)==WA_INACTIVE && state->textInput) state->textInput->cancel();
  if(message==WM_NCDESTROY && state->textInput) state->textInput->detach();
  if(message==WM_NCDESTROY && state->shortcuts)state->shortcuts->detach();
  if(message==WM_CAPTURECHANGED && reinterpret_cast<HWND>(l)!=window && !state->capturedButtons.empty()) {
    state->capturedButtons.clear();state->wheel.reset();
    if(!state->viewOnly)state->sendInput(Input{});
    state->released=true;return 0;
  }
  if(message==WM_SETCURSOR && state->pointerHidden && LOWORD(l)==HTCLIENT) { SetCursor(nullptr); return TRUE; }
  if((state->viewOnly || state->inputPaused) && ((message>=WM_KEYFIRST && message<=WM_KEYLAST) || (message>=WM_MOUSEFIRST && message<=WM_MOUSELAST))) return DefWindowProcW(window,message,w,l);
  if(message==WM_CLOSE) { if(state->shortcuts)state->shortcuts->cancel();if(state->textInput) state->textInput->cancel();if(!state->viewOnly)state->sendInput(Input{}); state->userClosed=true; DestroyWindow(window); return 0; }
  if(message==WM_DESTROY) { PostQuitMessage(0); return 0; }
  if(message==WM_ERASEBKGND) return 1;
  if(message==WM_PAINT) {
    const auto began=Clock::now();
    PAINTSTRUCT paint{}; HDC dc=BeginPaint(window,&paint); RECT area{}; GetClientRect(window,&area);
    std::shared_ptr<const Image> snapshot;
    { std::lock_guard lock(state->mutex); snapshot=state->image; }
    const auto* pixels=snapshot && !snapshot->pixels.empty() ? snapshot->pixels.data() : nullptr;
    const bool presented=state->presenter.paint(dc,area.right,area.bottom,pixels,snapshot ? snapshot->width : 0,snapshot ? snapshot->height : 0,state->video);
    if(!presented)
      std::cerr<<"Unable to paint the remote desktop frame"<<std::endl;
    // Do not call repeated paints of an unchanged idle picture frame latency.
    if(presented && pixels && area.right>0 && area.bottom>0 && state->lastPresented.lock()!=snapshot) {
      ++state->painted;
      state->paintUs+=static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-began).count());
      state->decodedToPaintUs+=static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-snapshot->decodedAt).count());
      state->lastPresented=snapshot;
    }
    EndPaint(window,&paint); return 0;
  }
  // Windows runs its own modal loop while a window is dragged or resized.
  // Its loop cannot wait on frameReady, so keep repainting the latest frame
  // with a short-lived timer until normal event processing resumes.
  if(message==WM_ENTERMENULOOP || message==WM_ENTERSIZEMOVE) {
    state->capturedButtons.clear();state->wheel.reset();
    if(!state->viewOnly)state->sendInput(Input{});
    state->released=true;if(GetCapture()==window)ReleaseCapture();
    if(message==WM_ENTERSIZEMOVE)SetTimer(window,1,16,nullptr);
    return 0;
  }
  if(message==WM_EXITSIZEMOVE) { KillTimer(window,1); InvalidateRect(window,nullptr,FALSE); return 0; }
  if(message==WM_TIMER && w==1) { if(WaitForSingleObject(state->frameReady,0)==WAIT_OBJECT_0) InvalidateRect(window,nullptr,FALSE); return 0; }
  if(message==WM_SIZE) { if(state->shortcuts)state->shortcuts->resize();if(state->textInput) state->textInput->resize(); InvalidateRect(window,nullptr,FALSE); return 0; }
  if(message==WM_KILLFOCUS) {
    state->capturedButtons.clear();state->wheel.reset();
    if(state->shortcuts && state->shortcuts->owns(reinterpret_cast<HWND>(w))) {state->released=true;if(GetCapture()==window)ReleaseCapture();return 0;}
    if(state->textInput && state->textInput->owns(reinterpret_cast<HWND>(w))) { state->released=true; if(GetCapture()==window) ReleaseCapture(); return 0; }
    if(state->textInput && !state->textInput->owns(reinterpret_cast<HWND>(w))) state->textInput->cancel();
    if(!state->viewOnly) state->sendInput(Input{}); state->released=true; if(GetCapture()==window) ReleaseCapture(); return 0;
  }
  if(message==WM_KEYDOWN || message==WM_SYSKEYDOWN || message==WM_KEYUP || message==WM_SYSKEYUP) {
    const bool down=message==WM_KEYDOWN||message==WM_SYSKEYDOWN;
    // Ctrl+Alt+Enter: full screen on/off (never sent to the remote computer).
    if(down && w==VK_RETURN && (GetKeyState(VK_CONTROL)&0x8000) && (GetKeyState(VK_MENU)&0x8000) && !(GetKeyState(VK_RMENU)&0x8000)) {
      if(!(l&(1LL<<30))) { if(!state->viewOnly) state->sendInput(Input{}); setFullscreen(window,*state,!state->fullscreen); }
      return 0;
    }
    if(down && w=='G' && state->controller && (GetKeyState(VK_CONTROL)&0x8000) && (GetKeyState(VK_MENU)&0x8000) && !(GetKeyState(VK_RMENU)&0x8000)) {if(!(l&(1LL<<30)))state->controller->toggle();return 0;}
    if(down && w=='K' && state->shortcuts && (GetKeyState(VK_CONTROL)&0x8000) && (GetKeyState(VK_MENU)&0x8000) && !(GetKeyState(VK_RMENU)&0x8000)) {if(!(l&(1LL<<30)))state->shortcuts->toggle();return 0;}
    if(down && w=='I' && state->textInput && (GetKeyState(VK_CONTROL)&0x8000) && (GetKeyState(VK_MENU)&0x8000) && !(GetKeyState(VK_RMENU)&0x8000)) { if(!(l&(1LL<<30))) state->textInput->toggle(); return 0; }
    if(state->textInput && state->textInput->isOpen()) return 0;
    if(state->shortcuts && state->shortcuts->panel())return 0;
    if(down && w==VK_ESCAPE && (GetKeyState(VK_CONTROL)&0x8000) && (GetKeyState(VK_MENU)&0x8000)) { state->sendInput(Input{}); state->released=true; ReleaseCapture(); SetWindowTextW(window,L"Sanser · Input released · Click to resume"); return 0; }
    if(!state->released) { const auto hid=windowsHid(w,l); if(hid) state->sendInput(Input{Input::Key,0,0,hid,0,down}); }
    return 0;
  }
  if(message==WM_MOUSEMOVE || message==WM_LBUTTONDOWN || message==WM_LBUTTONUP || message==WM_RBUTTONDOWN || message==WM_RBUTTONUP || message==WM_MBUTTONDOWN || message==WM_MBUTTONUP || message==WM_MOUSEWHEEL || message==WM_MOUSEHWHEEL) {
    if((message==WM_LBUTTONDOWN || message==WM_RBUTTONDOWN || message==WM_MBUTTONDOWN) && state->shortcuts)state->shortcuts->cancel();
    if((message==WM_LBUTTONDOWN || message==WM_RBUTTONDOWN || message==WM_MBUTTONDOWN) && state->textInput) state->textInput->cancel();
    if(message==WM_LBUTTONDOWN && state->released) { SetFocus(window); state->released=false; SetWindowTextW(window,L"Sanser · Remote desktop · Ctrl+Alt+Enter: full screen · Ctrl+Alt+I: text input · Ctrl+Alt+Escape: release"); }
    if(state->released) return 0;
    const bool wheel=message==WM_MOUSEWHEEL || message==WM_MOUSEHWHEEL;
    POINT point{static_cast<short>(LOWORD(l)),static_cast<short>(HIWORD(l))}; if(wheel) ScreenToClient(window,&point);
    const auto& r=state->video; if(r.right<=r.left || r.bottom<=r.top) return 0;
    Input event; event.kind=Input::Move; event.x=static_cast<std::uint16_t>(std::clamp((point.x-r.left)/static_cast<double>(r.right-r.left),0.0,1.0)*65535); event.y=static_cast<std::uint16_t>(std::clamp((point.y-r.top)/static_cast<double>(r.bottom-r.top),0.0,1.0)*65535);
    if(wheel) { event.kind=Input::Scroll; event.code=message==WM_MOUSEHWHEEL ? 1:0; event.delta=state->wheel.steps(event.code,static_cast<short>(HIWORD(w))); if(!event.delta)return 0; }
    else if(message!=WM_MOUSEMOVE) {
      event.kind=Input::Button; event.down=message==WM_LBUTTONDOWN||message==WM_RBUTTONDOWN||message==WM_MBUTTONDOWN;
      event.code=(message==WM_RBUTTONDOWN||message==WM_RBUTTONUP)?1:(message==WM_MBUTTONDOWN||message==WM_MBUTTONUP)?2:0;
      if(event.down) {state->capturedButtons.insert(event.code);SetCapture(window);}
      else {state->capturedButtons.erase(event.code);if(state->capturedButtons.empty())ReleaseCapture();}
    }
    state->sendInput(event); return 0;
  }
  return DefWindowProcW(window,message,w,l);
}
bool pumpWindowMessages(MSG& message,WindowsTextInput* textInput=nullptr,WindowsShortcuts* shortcuts=nullptr) {
  // A busy input queue must yield to frameReady. WM_PAINT is normally below
  // mouse/key messages in priority, so pumping until empty can starve video.
  const auto deadline=Clock::now()+std::chrono::milliseconds(2);
  for(unsigned count=0;count<64 && PeekMessageW(&message,nullptr,0,0,PM_REMOVE);++count) {
    if(message.message==WM_QUIT) return false;
    if(shortcuts && shortcuts->preTranslate(message)) {if(Clock::now()>=deadline)break;continue;}
    if(textInput && textInput->preTranslate(message)) { if(Clock::now()>=deadline) break; continue; }
    TranslateMessage(&message); DispatchMessageW(&message);
    if(Clock::now()>=deadline) break;
  }
  return true;
}
void presentReadyFrame(HWND window) {
  // Send WM_PAINT now, including when mouse traffic keeps the queue nonempty.
  RedrawWindow(window,nullptr,nullptr,RDW_INVALIDATE|RDW_UPDATENOW|RDW_NOERASE);
}
}
#ifdef SANSER_CODEC_TEST
void testWindowsInput() {
  const auto require=[](bool value,const char* message) { if(!value) throw std::runtime_error(message); };
  {
    // No real desktop capture or input. Model SendInput being denied during an
    // elevated app transition and recovering afterward on the same session.
    DesktopDuplicator unused;
    bool allowed=false; std::vector<INPUT> attempts;
    Injector injector(unused,[&](UINT count,INPUT* input,int) {
      attempts.insert(attempts.end(),input,input+count); return allowed ? count : 0U;
    });
    injector.apply({Input::Key,0,0,225,0,true});
    attempts.clear(); allowed=true; injector.apply(Input{});
    require(attempts.empty(),"A rejected key-down must not create an owned key to release");
    injector.apply({Input::Key,0,0,225,0,true});
    allowed=false; injector.apply({Input::Key,0,0,225,0,false});
    attempts.clear(); allowed=true; injector.apply(Input{});
    require(attempts.size()==1 && attempts[0].type==INPUT_KEYBOARD && (attempts[0].ki.dwFlags&KEYEVENTF_KEYUP),"Failed modifier release must be retried after desktop recovery");
    injector.apply({Input::Button,100,100,0,0,true});
    allowed=false; injector.apply({Input::Button,100,100,0,0,false});
    attempts.clear(); allowed=true; injector.apply(Input{});
    require(attempts.size()==1 && attempts[0].type==INPUT_MOUSE && attempts[0].mi.dwFlags==MOUSEEVENTF_LEFTUP,"Failed mouse-up must survive until recovery Reset");
    attempts.clear(); injector.apply(Input{});
    require(attempts.empty(),"Successful recovery must not replay presses or repeat releases");
    Input edit; edit.kind=Input::Text; edit.text="ế😀";
    injector.apply(edit);
    require(attempts.size()==6,"Unicode must emit a down/up pair per UTF-16 unit");
    const WORD units[]={0x1ebf,0xd83d,0xde00};
    for(unsigned i=0;i<6;++i) require(attempts[i].type==INPUT_KEYBOARD && attempts[i].ki.wVk==0 &&
      attempts[i].ki.wScan==units[i/2] && attempts[i].ki.dwFlags==(KEYEVENTF_UNICODE|(i%2?KEYEVENTF_KEYUP:0)),"Unicode did not use VK_PACKET UTF-16 input");
    attempts.clear(); injector.apply({Input::Scroll,0,0,1,-2,false}); injector.apply({Input::Scroll,0,0,2,-37,false}); injector.apply({Input::Scroll,0,0,3,45,false}); injector.apply({Input::Scroll,0,0,4,1,false});
    require(attempts.size()==3 && attempts[0].mi.dwFlags==MOUSEEVENTF_HWHEEL && static_cast<int>(attempts[0].mi.mouseData)==-240 &&
      attempts[1].mi.dwFlags==MOUSEEVENTF_WHEEL && static_cast<int>(attempts[1].mi.mouseData)==-37 &&
      attempts[2].mi.dwFlags==MOUSEEVENTF_HWHEEL && static_cast<int>(attempts[2].mi.mouseData)==45,"Smooth wheel must pass 1/120 notch units unchanged");
    attempts.clear(); edit.text="a\xed\xa0\x80"; injector.apply(edit);
    require(attempts.empty(),"Invalid Unicode injected a partial prefix");
    injector.setViewport(0,0,640,480);
    injector.apply({Input::Move,65535,65535});
    const auto oldTarget=attempts.back().mi;
    injector.setViewport(0,0,320,240);
    injector.apply({Input::Move,65535,65535});
    require(attempts.back().mi.dx<oldTarget.dx && attempts.back().mi.dy<oldTarget.dy,
      "Display mode recovery must update input geometry instead of retaining the old resolution");
    injector.setViewport(0,0,0,0);
    injector.apply({Input::Move,65535,65535});
    const auto origin=attempts.back().mi;
    injector.apply({Input::Move,0,0});
    require(attempts.back().mi.dx==origin.dx && attempts.back().mi.dy==origin.dy,
      "Unavailable display dimensions must not underflow the input target");
  }
  WindowState state; std::vector<Input> events; WindowsMacClipboard clipboardKeys;
  state.sendInput=[&](Input input) {for(const auto& event:clipboardKeys.apply(std::move(input),state.macHost() && state.macClipboardShortcuts,state.macEditingShortcuts))events.push_back(event);};
  WNDCLASSW klass{}; klass.lpfnWndProc=windowProc; klass.hInstance=GetModuleHandleW(nullptr); klass.lpszClassName=L"SanserInputRegression"; RegisterClassW(&klass);
  HWND window=CreateWindowW(klass.lpszClassName,L"Input test",WS_OVERLAPPEDWINDOW,0,0,640,480,nullptr,nullptr,klass.hInstance,&state);
  require(window!=nullptr,"Create native input test window");
  struct Close { HWND window; ~Close() { if(IsWindow(window)) DestroyWindow(window); } } close{window};
  // A real click is permitted only after a picture exists. Focus changes may
  // synchronously paint the window; a waiting/empty picture clears video bounds.
  state.image=std::make_shared<const Image>(Image{Bytes(64*48*4,127),64,48});
  state.video={0,0,640,480}; state.released=true; events.clear();
  SendMessageW(window,WM_LBUTTONDOWN,MK_LBUTTON,MAKELPARAM(100,50));
  SendMessageW(window,WM_LBUTTONUP,0,MAKELPARAM(100,50));
  std::vector<Input> clicks;
  for(const auto& event:events) if(event.kind==Input::Button) clicks.push_back(event);
  if(state.released || clicks.size()!=2) {
    std::cerr<<"Resume input released="<<state.released<<" events="<<events.size()<<" clickEvents="<<clicks.size()<<" video="<<state.video.right<<'x'<<state.video.bottom<<'\n';
    for(const auto& event:events) std::cerr<<"Input kind="<<static_cast<int>(event.kind)<<" down="<<event.down<<'\n';
  }
  require(!state.released && clicks.size()==2 && clicks[0].down && !clicks[1].down,"Resume click must forward both down and up");
  events.clear();
  SendMessageW(window,WM_KEYDOWN,'A',0); SendMessageW(window,WM_KEYUP,'A',0);
  require(events.size()==2 && events[0].kind==Input::Key && events[0].code==4 && events[0].down && !events[1].down,"Windows virtual-key fallback did not forward ordinary typing");
  events.clear();
  for(const auto scan:{0x2a,0x36}) {
    SendMessageW(window,WM_KEYDOWN,VK_SHIFT,static_cast<LPARAM>(scan)<<16);
    SendMessageW(window,WM_KEYDOWN,'A',0x1eLL<<16);
    SendMessageW(window,WM_KEYUP,'A',(0x1eLL<<16)|(1LL<<30)|(1LL<<31));
    SendMessageW(window,WM_KEYUP,VK_SHIFT,(static_cast<LPARAM>(scan)<<16)|(1LL<<30)|(1LL<<31));
  }
  require(events.size()==8 && events[0].code==225 && events[0].down && events[1].code==4 && events[1].down && !events[2].down && events[3].code==225 && !events[3].down
    && events[4].code==229 && events[4].down && events[5].code==4 && events[5].down && !events[6].down && events[7].code==229 && !events[7].down,
    "Windows must forward both Shift+A chords in press/release order");
  require(windowsHid(VK_LSHIFT,0)==225 && windowsHid(VK_RSHIFT,0)==229,"Scan-less Shift messages lost their side");
  require(windowsHid(VK_RETURN,(0x1cLL<<16)|(1LL<<24))==88,"Keypad Enter lost its extended scan code");
  events.clear();state.macHost=[] {return true;};
  SendMessageW(window,WM_KEYDOWN,VK_CONTROL,0x1dLL<<16);
  SendMessageW(window,WM_KEYDOWN,'C',0x2eLL<<16);
  SendMessageW(window,WM_KEYUP,'C',(0x2eLL<<16)|(1LL<<31));
  SendMessageW(window,WM_KEYUP,VK_CONTROL,(0x1dLL<<16)|(1LL<<31));
  require(events.size()==8 && events[1].code==224 && !events[1].down && events[2].code==227 && events[2].down && events[3].code==6 && events[3].down && events[5].code==227 && !events[5].down,"Windows messages did not produce the Mac Copy chord");
  SendMessageW(window,WM_SYSCOMMAND,WindowState::macClipboardCommand,0);events.clear();
  SendMessageW(window,WM_KEYDOWN,VK_CONTROL,0x1dLL<<16);SendMessageW(window,WM_KEYDOWN,'C',0x2eLL<<16);
  SendMessageW(window,WM_KEYUP,'C',(0x2eLL<<16)|(1LL<<31));SendMessageW(window,WM_KEYUP,VK_CONTROL,(0x1dLL<<16)|(1LL<<31));
  require(!state.macClipboardShortcuts && events.size()==4 && events[0].code==224 && events[1].code==6,"Raw Control mode for terminal/game shortcuts was ignored");
  SendMessageW(window,WM_SYSCOMMAND,WindowState::macEditingCommand,0);events.clear();
  SendMessageW(window,WM_KEYDOWN,VK_CONTROL,0x1dLL<<16);SendMessageW(window,WM_KEYDOWN,'A',0x1eLL<<16);
  SendMessageW(window,WM_KEYUP,'A',(0x1eLL<<16)|(1LL<<31));SendMessageW(window,WM_KEYUP,VK_CONTROL,(0x1dLL<<16)|(1LL<<31));
  require(state.macEditingShortcuts && state.macClipboardShortcuts && events.size()==8 && events[2].code==227 && events[3].code==4,"Opt-in Mac editing profile did not translate Select All");
  state.macHost=[] {return false;};events.clear();
  POINT wheelPoint{100,50};ClientToScreen(window,&wheelPoint);
  for(unsigned i=0;i<4;++i)SendMessageW(window,WM_MOUSEWHEEL,MAKEWPARAM(0,30),MAKELPARAM(wheelPoint.x,wheelPoint.y));
  SendMessageW(window,WM_MOUSEHWHEEL,MAKEWPARAM(0,static_cast<WORD>(-120)),MAKELPARAM(wheelPoint.x,wheelPoint.y));
  require(events.size()==2 && events[0].kind==Input::Scroll && events[0].code==0 && events[0].delta==1 && events[1].code==1 && events[1].delta==-1,"High-resolution vertical/horizontal Windows wheel messages were dropped");
  events.clear();
  SendMessageW(window,WM_LBUTTONDOWN,MK_LBUTTON,MAKELPARAM(100,50));
  SendMessageW(window,WM_RBUTTONDOWN,MK_LBUTTON|MK_RBUTTON,MAKELPARAM(100,50));
  SendMessageW(window,WM_RBUTTONUP,MK_LBUTTON,MAKELPARAM(100,50));
  require(GetCapture()==window && state.capturedButtons==std::set<std::uint16_t>{0},"Releasing one of two buttons broke the remaining drag");
  SendMessageW(window,WM_CAPTURECHANGED,0,0);
  require(state.released && state.capturedButtons.empty() && events.back().kind==Input::Reset,"Stolen capture left remote buttons pressed");
  SendMessageW(window,WM_KILLFOCUS,0,0);
  require(state.released && events.back().kind==Input::Reset,"Focus loss did not release remote keys/buttons");
  {
    // Full screen covers the monitor without a frame and restores the window.
    ShowWindow(window,SW_SHOWNOACTIVATE);
    RECT original{};GetWindowRect(window,&original);
    const auto keys=events.size();
    SendMessageW(window,WM_SYSCOMMAND,WindowState::fullscreenCommand,0);
    MONITORINFO monitor{sizeof(MONITORINFO)};GetMonitorInfoW(MonitorFromWindow(window,MONITOR_DEFAULTTONEAREST),&monitor);
    RECT full{};GetWindowRect(window,&full);
    require(state.fullscreen && !(GetWindowLongPtrW(window,GWL_STYLE)&WS_CAPTION) && EqualRect(&full,&monitor.rcMonitor),"Full screen did not cover the monitor");
    SendMessageW(window,WM_SYSCOMMAND,WindowState::fullscreenCommand,0);
    RECT restored{};GetWindowRect(window,&restored);
    require(!state.fullscreen && (GetWindowLongPtrW(window,GWL_STYLE)&WS_CAPTION) && EqualRect(&restored,&original),"Leaving full screen did not restore the window");
    require(events.size()==keys+2 && events.back().kind==Input::Reset,"Full screen toggle must release remote keys and never forward the shortcut");
  }
  state.viewOnly=true; const auto before=events.size();
  SendMessageW(window,WM_KEYDOWN,'A',0); SendMessageW(window,WM_LBUTTONDOWN,0,MAKELPARAM(100,50));
  SendMessageW(window,WM_KILLFOCUS,0,0);
  require(events.size()==before,"View-only window forwarded input");
  ShowWindow(window,SW_SHOWNOACTIVATE);
  // Posted app messages are not coalesced like physical WM_MOUSEMOVE events.
  // Keep the queue provably nonempty while testing scheduling fairness.
  constexpr UINT floodMessage=WM_APP+17;
  for(unsigned i=0;i<256;++i) require(PostMessageW(window,floodMessage,0,0),"Unable to queue message flood");
  MSG message{};
  require(pumpWindowMessages(message),"Input pump unexpectedly quit");
  require(PeekMessageW(&message,window,floodMessage,floodMessage,PM_NOREMOVE),"Input pump must yield while messages remain queued");
  state.video={}; presentReadyFrame(window);
  require(state.video.right>state.video.left,"A ready picture was not painted during queued input");
  while(PeekMessageW(&message,window,floodMessage,floodMessage,PM_REMOVE)) {}
  SendMessageW(window,WM_CLOSE,0,0);
  require(state.userClosed && !IsWindow(window),"Viewer X must emit a deliberate close, independently of main-shell tray behavior");
  std::cout<<"Windows input: resume click, keyboard fallback, keypad, focus reset and view-only enforcement passed\n";
}
void testWindowsMacFixture(const char* path,bool lowDelay) {
  // A padded/cropped decoder surface must use coded height for the UV plane,
  // not the smaller display height, and must not paint macroblock padding.
  Nv12Image padded{Bytes(8*6*3/2,128),2,2,8,6,2,2};
  std::fill(padded.pixels.begin(),padded.pixels.begin()+8*6,16);
  for(unsigned y=2;y<4;++y) for(unsigned x=2;x<4;++x) padded.pixels[y*8+x]=41;
  padded.pixels[8*6+8+2]=240; padded.pixels[8*6+8+3]=110;
  const auto cropped=convertNv12(padded);
  for(std::size_t pixel=0;pixel<cropped.pixels.size();pixel+=4)
    if(cropped.pixels[pixel]<240 || cropped.pixels[pixel+1]>10 || cropped.pixels[pixel+2]>10)
      throw std::runtime_error("Padded NV12 conversion used the wrong image/chroma aperture");
  std::ifstream file(path,std::ios::binary);
  const auto read=[&]() { std::uint32_t value=0; for(unsigned i=0;i<4;++i) { const auto c=file.get(); if(c==EOF) throw std::runtime_error("Truncated Mac fixture"); value=(value<<8)|static_cast<unsigned char>(c); } return value; };
  char magic[4]{}; file.read(magic,4); if(std::string(magic,4)!="SVC1") throw std::runtime_error("Invalid Mac fixture");
  const auto width=read(),height=read(),count=read();
  if(width>3840 || height>2160 || count!=45) throw std::runtime_error("Invalid Mac fixture dimensions/count");
  std::mutex mutex; std::condition_variable changed; std::shared_ptr<const Image> latest;
  std::atomic<unsigned> decoded{0},converted{0},keyframes{0}; std::atomic<bool> conversionError{false},firstInputConsumed{false};
  LatestFrameWorker<Nv12Image> conversion([&](Nv12Image frame) {
    try {
      auto image=std::make_shared<const Image>(convertNv12(frame));
      { std::lock_guard lock(mutex); latest=std::move(image); }
      ++converted; changed.notify_all();
    } catch(...) { conversionError=true; changed.notify_all(); }
  });
  std::unique_ptr<Runtime> runtime; std::unique_ptr<Decoder> decoder;
  unsigned decodedBase=0;
  DecodeWorker worker([&](Frame frame) {
    if(!runtime) runtime=std::make_unique<Runtime>();
    if(!decoder) decoder=std::make_unique<Decoder>(width,height,[&](Nv12Image image) { conversion.submit(std::move(image)); ++decoded; changed.notify_all(); });
    decoder->decode(frame);
    firstInputConsumed=true; changed.notify_all();
  },[&] { decoder.reset(); runtime.reset(); decodedBase=decoded.load(); },[&] { ++keyframes; changed.notify_all(); },true,false,
    [] { return Clock::now(); },[&] { return decoded.load()>decodedBase; });
  for(unsigned i=0;i<count;++i) {
    const auto size=read(); const auto key=file.get();
    if(size==0 || size>4*1024*1024 || (key!=0 && key!=1)) throw std::runtime_error("Invalid Mac access unit");
    Frame frame{Bytes(size),width,height,key==1}; file.read(reinterpret_cast<char*>(frame.data.data()),size);
    if(!file) throw std::runtime_error("Truncated Mac access unit");
    worker.submit(std::move(frame));
    if(i==0 && !lowDelay) {
      // This prerecorded source cannot answer an IDR request after a cold MF
      // initialization exceeds the bounded live queue. Start its frame clock
      // after first input acceptance, not after the first decoded picture
      // (which may legitimately need more reference frames). DecodeWorker's
      // fault-injection tests separately exercise cold queue overflow/expiry.
      std::unique_lock lock(mutex);
      if(!changed.wait_for(lock,std::chrono::seconds(5),[&] { return firstInputConsumed || worker.failures()>0; }) || worker.failures()>0)
        throw std::runtime_error("Windows decoder did not accept the initial Mac access unit");
    }
    if(lowDelay) {
      // Submit exactly one access unit, then stop feeding. An idle remote
      // desktop must not wait for another mouse movement to expose this frame.
      std::unique_lock lock(mutex);
      const auto expected=i+1;
      if(!changed.wait_for(lock,std::chrono::seconds(2),[&] { return converted>=expected || conversionError; }) || conversionError)
        throw std::runtime_error("Low-delay Windows decoder held frame "+std::to_string(i)+" waiting for future input");
      if(decoded!=expected || converted!=expected || !latest)
        throw std::runtime_error("Low-delay stream did not produce one picture for one input");
      const auto* pixel=latest->pixels.data();
      const auto channel=i<15 ? 2 : i<30 ? 1 : 0;
      if(latest->width!=width || latest->height!=height || pixel[channel]<150 || pixel[(channel+1)%3]>80 || pixel[(channel+2)%3]>80)
        throw std::runtime_error("Paused Mac stream displayed a stale or incorrect picture");
    }
    // Feed a live stream, not one picture followed by silence: a compliant MF
    // decoder may retain a small startup/reference delay even in low-latency
    // mode. Require continuous output and the final changed picture below.
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    if(worker.failures()>0)
      throw std::runtime_error("Windows stalled decoding Mac frame "+std::to_string(i)+": "+worker.error());
  }
  {
    std::unique_lock lock(mutex);
    const auto blue=[&] { return latest && latest->width==width && latest->height==height && latest->pixels[0]>150 && latest->pixels[1]<80 && latest->pixels[2]<80; };
    if(!changed.wait_for(lock,std::chrono::seconds(3),[&] { return blue() || conversionError; }) || !blue()) {
      const auto timing=worker.takeTiming();
      std::cerr<<"Mac fixture progress decoded="<<decoded<<" converted="<<converted<<" keyframeRequests="<<keyframes
        <<" latest="<<(latest ? latest->width : 0)<<'x'<<(latest ? latest->height : 0)
        <<" inputs="<<timing.samples<<" dropped="<<worker.dropped()<<" expired="<<worker.expired()
        <<" workUs="<<timing.workUs<<" queueMaxUs="<<timing.queueMaxUs<<" lastError="<<worker.error()<<'\n';
      throw std::runtime_error("Windows picture did not advance to the final blue Mac frame");
    }
  }
  worker.stop(); conversion.stop();
  if(decoded<40 || converted<2 || keyframes!=0) throw std::runtime_error("Mac stream lost decoder progress or reset references under conversion load");
  std::cout<<"Mac VideoToolbox -> Windows MF: decoded="<<decoded<<" converted="<<converted<<" dimensions="<<width<<'x'<<height<<" final changing picture verified\n";
}
#endif
int runWindows(bool host,int argc,char** argv) {
  SetProcessDPIAware(); const auto options=parseOptions(host,argc,argv);
  if(host) {
    DesktopDuplicator display; display.initialize(); HostOutput peer(options); Injector injector(display);
    // Host-local blocked apps and shared screen region: masked in capture, confined in input.
    sanser::blocked::configureWindows(options.blockedApps,options.sharedRegion);
    sanser::blocked::setWindowsOutputBounds(display.left(),display.top(),display.width(),display.height());
    if(sanser::blocked::windowsEnabled()) {
      display.setMaskProvider([] { return sanser::blocked::windowsMask(); });
      std::cerr<<"SNBLOCKED apps="<<options.blockedApps.size()<<" region="<<(options.sharedRegion.active()?1:0)<<" platform=windows"<<std::endl;
    }
    // Display list for one-to-one control sessions. Index 0/0 stays the
    // default capture target, exactly as before.
    const auto outputs=options.sharing ? std::vector<DisplayOutput>{} : enumerateDisplayOutputs(sanser::desktop::display::maxDisplays);
    sanser::desktop::display::List displays;
    for(std::size_t i=0;i<outputs.size();++i) {
      const auto& out=outputs[i];
      if(out.adapter==0 && out.output==0) displays.selected=static_cast<std::uint8_t>(i);
      displays.displays.push_back({static_cast<std::uint16_t>(std::min<std::uint32_t>(out.width,65535)),static_cast<std::uint16_t>(std::min<std::uint32_t>(out.height,65535)),out.primary});
    }
    if(displays.valid()) peer.setDisplays(displays);
    WindowsPrivacyScreen privacy(options.privacyScreen,options.privacyBlockInput);
    WindowsGamepad gamepad(options.input && !options.sharing);
    // Ctrl+Alt+K at this PC ends remote input for the session.
    WindowsControlCutoff controlCutoff(options.input);
    VideoPacketEncodeOptions encoding; encoding.fps=options.fps; encoding.bitrate=options.bitrate; encoding.codec=VideoCodec::H264;
    encoding.live=options.sharing || options.ultraLowLatency;
    encoding.gpuDevice=encoding.live ? display.gpuDevice() : nullptr;
    auto encoder=std::make_unique<MfVideoPacketEncoder>(options.width,options.height,encoding);
    display.setGpuCapture(encoder->usingGpuInput());
    if(options.ultraLowLatency && !encoder->usingGpuInput())
      throw std::runtime_error("Ultra Low Latency requires GPU capture and hardware encoding on Windows. Choose Balanced if the GPU path is unavailable.");
    VoiceRuntime voice(options.groupVoice,[&](voice::Packet packet) { peer.voicePacket(std::move(packet)); },[&](voice::State state) { peer.setVoiceState(state); });
    VoicePanel voicePanel(options.groupVoice,voice,options.sharing ? std::function<void()>([&] { peer.stop(); }) : std::function<void()>{},false);
    peer.onVoice=[&](voice::Packet packet) { voice.receive(std::move(packet)); };
    peer.onGamepadAvailable=[&]{return gamepad.available();};
    peer.onInput=[&](Input event) {
      if(event.kind==Input::Gamepad){(void)gamepad.apply(sanser::cutoff::revoked() ? decltype(event.gamepad){} : event.gamepad);return;}
      if(event.kind==Input::Reset)(void)gamepad.apply({});
      injector.apply(event);
    };peer.onClipboard=platformClipboard; HostOutputStop shutdown{peer}; peer.start();
    std::atomic<bool> loopbackExcludesVoice{!options.groupVoice};
    AudioCapture audio(options.audio,[&](const AudioSamples& samples) {
      // Older Windows releases cannot exclude the voice playback process.
      // Never feed that playback back into the shared screen sound.
      if(loopbackExcludesVoice || !voice.listening()) peer.audio(samples);
    },options.groupVoice,[&](bool excluded) { loopbackExcludesVoice=excluded; });
    FrameBgra cached; bool hasCached=false, force=false,capturePaused=false;
    auto generation=display.generation();
    const auto mediaStart=Clock::now();
    auto bitrate=options.bitrate;
    while(peer.running()) {
      const auto began=Clock::now();
      peer.pumpControl();
      voicePanel.pump(); if(!peer.running()) break;
      privacy.update(peer.ready());
      if(const auto index=peer.takeDisplayRequest(); index && displays.valid() && *index<outputs.size() && *index!=displays.selected) {
        // Re-target Desktop Duplication. A new generation below refreshes the
        // pointer viewport, rebuilds the encoder on another adapter and forces
        // an IDR. On failure the previous output stays active.
        try {
          display.initialize(outputs[*index].adapter,outputs[*index].output);
          displays.selected=*index; peer.setDisplays(displays);
          std::cerr<<"SNV2_DISPLAY_SWITCHED index="<<static_cast<unsigned>(*index)<<" adapter="<<outputs[*index].adapter<<" output="<<outputs[*index].output<<" keyframeRequested=1"<<std::endl;
        } catch(const std::exception& error) {
          std::cerr<<"SNV2_DISPLAY_SWITCH_FAILED index="<<static_cast<unsigned>(*index)<<" reason="<<error.what()<<std::endl;
        }
      }
      const auto target=peer.bitrate();
      if(target!=bitrate && encoder->setBitrate(target)) bitrate=target;
      force=peer.takeKeyframeRequest() || force;
      if(peer.ready() && peer.acceptsCapture()) {
        FrameBgra frame;
        const bool captured=display.captureFrame(frame, options.ultraLowLatency ? 2 : 16);
        if(display.recovering()) {
          if(!capturePaused) {
            capturePaused=true; peer.setCapturePaused(true); cached=FrameBgra{}; hasCached=false;
            std::cerr<<"SNV2_CAPTURE_PAUSED reason=desktop-unavailable possibleSecureDesktop=yes control=alive"<<std::endl;
          }
          std::this_thread::sleep_for(std::chrono::milliseconds(10)); continue;
        }
        if(generation!=display.generation()) {
          injector.setViewport(display.left(),display.top(),display.width(),display.height());
          sanser::blocked::setWindowsOutputBounds(display.left(),display.top(),display.width(),display.height());
          if(encoding.gpuDevice && encoding.gpuDevice!=display.gpuDevice()) {
            encoding.gpuDevice=display.gpuDevice();
            encoder=std::make_unique<MfVideoPacketEncoder>(options.width,options.height,encoding);
            bitrate=options.bitrate;
            display.setGpuCapture(encoder->usingGpuInput());
          }
          generation=display.generation(); hasCached=false; cached=FrameBgra{}; force=true;
        }
        if(capturePaused) {
          capturePaused=false; peer.setCapturePaused(false); force=true;
          std::cerr<<"SNV2_CAPTURE_RESUMED generation="<<generation<<" keyframeRequested=1"<<std::endl;
        }
        if(captured && options.ultraLowLatency && !frame.texture)
          throw std::runtime_error("Ultra Low Latency requires GPU capture. The display is using CPU capture; choose Balanced.");
        if(captured) { cached=frame; hasCached=true; }
        // Late viewers receive a fresh IDR even if the desktop is unchanged.
        const bool refresh=force && hasCached;
        if(refresh) { encoder->requestKeyframe(); force=false; }
        const auto timestamp=static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-mediaStart).count())+1;
        auto packets=captured || refresh ? encoder->encodeFrame(captured ? frame : cached,timestamp) : encoder->drain();
        for(auto& packet:packets) peer.video(Frame{std::move(packet.payload),options.width,options.height,packet.keyframe});
      }
      std::this_thread::sleep_until(began+std::chrono::microseconds(1000000/options.fps));
    }
    peer.stop(); return 0;
  }
  Peer peer(options);peer.onClipboard=platformClipboard; WindowState state; WindowsMacClipboard clipboardKeys;
  state.macHost=[&]{return peer.macHost();};
  // Text clipboard follows the Mac editing chords: Ctrl+V first copies the
  // Windows text to the Mac, Ctrl+C/X brings the Mac text back afterwards.
  // Callbacks run on detached clipboard/peer threads and may outlive this
  // function, so they only touch this shared state, guarded by its mutex.
  struct ClipboardSync {
    std::mutex mutex; Peer* peer=nullptr; HWND window=nullptr;
    ClipboardPasteGate gate;
    void wake() { std::lock_guard lock(mutex); if(window) PostMessageW(window,WM_NULL,0,0); }
  };
  const auto clipboardSync=std::make_shared<ClipboardSync>();
  clipboardSync->peer=&peer;
  struct ClipboardSyncStop { std::shared_ptr<ClipboardSync> sync; ~ClipboardSyncStop() { std::lock_guard lock(sync->mutex); sync->peer=nullptr; sync->window=nullptr; } } clipboardSyncStop{clipboardSync};
  std::optional<Clock::time_point> macClipboardReadAt;
  std::uint32_t keyboardGeneration=0;
  state.sendInput=[&](Input input) {
    if(input.kind==Input::Reset && state.controller)state.controller->stop();
    const auto generation=peer.remoteGeneration();
    if(generation!=keyboardGeneration) { (void)clipboardKeys.apply(Input{},false); keyboardGeneration=generation; }
    const bool copyRelease=clipboardKeys.commandActive() && input.kind==Input::Key && !input.down && (input.code==6 || input.code==27);
    auto batch=clipboardKeys.apply(std::move(input),peer.macHost() && state.macClipboardShortcuts,state.macEditingShortcuts);
    if(copyRelease && peer.clipboardAvailable()) macClipboardReadAt=Clock::now()+std::chrono::milliseconds(250);
    if(peer.clipboardAvailable() && !clipboardSync->gate.waiting() && ClipboardPasteGate::startsPaste(batch,clipboardKeys.commandActive())) {
      const auto ticket=clipboardSync->gate.hold(std::move(batch),Clock::now());
      const std::weak_ptr<ClipboardSync> weak=clipboardSync;
      const auto finish=[weak,ticket] { if(const auto sync=weak.lock()) { sync->gate.complete(ticket); sync->wake(); } };
      platformClipboard(false,{},[] { return true; },[weak,finish](unsigned status,std::string text) {
        const auto sync=weak.lock(); if(!sync) return;
        bool queued=false;
        if(status==0 && !text.empty()) {
          std::lock_guard lock(sync->mutex);
          if(sync->peer) queued=sync->peer->clipboard(true,text,[finish](unsigned,std::string) { finish(); });
        }
        if(!queued) finish();
      });
      return;
    }
    for(const auto& event:clipboardSync->gate.route(std::move(batch))) peer.input(event);
  }; state.viewOnly=!options.input;
  VoiceRuntime voice(options.groupVoice,[&](voice::Packet packet) { peer.voicePacket(std::move(packet)); },[&](voice::State value) { peer.setVoiceState(value); });
  // Chat lives in the app's Chat & voice corner only; this panel is voice.
    VoicePanel voicePanel(options.groupVoice,voice,{},false);
  peer.onVoice=[&](voice::Packet packet) { voice.receive(std::move(packet)); };
  AudioPlayer audio(options.audio);
  // Viewer-side recording of the already-received stream (no re-encode).
  RecordingTap recording([&] { peer.requestKeyframe(); });
  peer.onNativeCommand=[&](const std::string& line) { return recording.command(line); };
  if(std::getenv("SANSER_CONTROL_STDIN")) recording.announce();
  if(options.audio) peer.onAudio=[&](AudioSamples samples) { recording.audio(samples); audio.submit(std::move(samples)); };
  if(options.audio) peer.onAudioReset=[&] { audio.reset(); };
  // Decoder COM objects belong to the decode worker, not the socket/UI threads.
  std::atomic<bool> conversionFailed{false};
  std::atomic<std::uint64_t> decodedFrames{0},convertedFrames{0};
  std::atomic<std::uint64_t> conversionUs{0};
  LatestFrameWorker<Nv12Image> conversion([&](Nv12Image pixels) {
    try {
      const auto began=Clock::now();
      auto snapshot=std::make_shared<const Image>(convertNv12(pixels));
      conversionUs+=static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-began).count());
      { std::lock_guard lock(state.mutex); state.image=std::move(snapshot); }
      ++convertedFrames;
      SetEvent(state.frameReady);
    } catch(const std::exception& error) { std::cerr<<"SNV2_COLOR_CONVERSION failed: "<<error.what()<<std::endl; conversionFailed=true; }
  });
  std::unique_ptr<Runtime> runtime; std::unique_ptr<Decoder> decoder;
  std::uint64_t decodedBase=0;
  DecodeWorker decode([&](Frame frame) {
    if(!runtime) runtime=std::make_unique<Runtime>();
    if(!decoder) decoder=std::make_unique<Decoder>(frame.width,frame.height,[&](Nv12Image image) { ++decodedFrames; conversion.submit(std::move(image)); });
    decoder->decode(frame);
  },[&] { decoder.reset(); runtime.reset(); conversion.clear(); decodedBase=decodedFrames.load(); },[&] { peer.requestKeyframe(); },true,options.ultraLowLatency,
    [] { return Clock::now(); },[&] { return decodedFrames.load()>decodedBase; });
  peer.onFrame=[&](Frame frame) { recording.frame(frame); decode.submit(std::move(frame)); };
  PeerStop shutdown{peer};
  const auto instance=GetModuleHandleW(nullptr); WNDCLASSW klass{}; klass.lpfnWndProc=windowProc; klass.hInstance=instance; klass.lpszClassName=L"SanserRemoteDesktop"; klass.hCursor=LoadCursor(nullptr,IDC_ARROW); RegisterClassW(&klass);
  HWND window=CreateWindowExW(0,klass.lpszClassName,options.input ? L"Sanser · Remote desktop · Ctrl+Alt+Enter: full screen · Ctrl+Alt+I: text input · Ctrl+Alt+Escape: release" : L"Sanser · View only · Ctrl+Alt+Enter: full screen",WS_OVERLAPPEDWINDOW|WS_CLIPCHILDREN,CW_USEDEFAULT,CW_USEDEFAULT,1280,760,nullptr,nullptr,instance,&state);
  if(!window) throw std::runtime_error("Unable to create remote desktop window");
  if(options.input) DragAcceptFiles(window,TRUE);
  if(auto menu=GetSystemMenu(window,FALSE)) AppendMenuW(menu,MF_STRING,WindowState::fullscreenCommand,L"Full screen\tCtrl+Alt+Enter");
  // Open full screen like the macOS viewer's full-screen mode; Ctrl+Alt+Enter
  // or the window menu returns to a normal window.
  ShowWindow(window,SW_SHOW); if(!options.windowed) setFullscreen(window,state,true);
  SetForegroundWindow(window); SetFocus(window); peer.start();
  { std::lock_guard lock(clipboardSync->mutex); clipboardSync->window=window; }
  if(options.input)if(auto menu=GetSystemMenu(window,FALSE)) {
    AppendMenuW(menu,MF_STRING|MF_GRAYED|MF_CHECKED,WindowState::macClipboardCommand,L"Mac Copy/Paste (Ctrl+C / Ctrl+V)");
    AppendMenuW(menu,MF_STRING|MF_GRAYED|MF_CHECKED,WindowState::macEditingCommand,L"Use Windows editing shortcuts on Mac (Ctrl+X/A/Z/S…)");
  }
  ControllerSession controllerSession({
    [&]{return options.input && peer.inputAvailable() && peer.gamepadAvailable();},
    [&]{return peer.remoteGeneration();},
    [&](auto epoch){
      if(state.textInput)state.textInput->cancel();if(state.shortcuts)state.shortcuts->cancel();
      if(!peer.releaseForController(epoch))return false;
      (void)clipboardKeys.apply(Input{},peer.macHost());
      state.released=false;return true;
    },
    [&](auto sample,auto epoch){return peer.gamepad(sample,epoch);}
  });
  struct ControllerCleanup {WindowState& state;~ControllerCleanup(){if(state.controller){state.controller->detach();state.controller.reset();}}} controllerCleanup{state};
  if(options.input)state.controller=std::make_unique<WindowsControllerInput>(window,controllerSession,[&]{
    return GetForegroundWindow()==window && GetFocus()==window && !state.viewOnly && !state.inputPaused &&
      !(state.textInput && state.textInput->isOpen()) && !(state.shortcuts && state.shortcuts->panel());
  });
  if(options.input) state.textInput=std::make_unique<WindowsTextInput>(window,WindowsTextInput::Callbacks{
    [&] { return !state.viewOnly && !state.inputPaused && peer.inputAvailable() && peer.textAvailable(); },
    [&] { const auto focus=GetFocus(); return GetForegroundWindow()==window && GetActiveWindow()==window && (focus==window || IsChild(window,focus)); },
    [&] { return peer.remoteGeneration(); },
    [&](const std::string& text,std::uint32_t epoch) { return peer.text(text,epoch); },
    [&] { if(state.shortcuts)state.shortcuts->cancel();state.sendInput(Input{}); state.released=true; if(GetCapture()==window) ReleaseCapture(); }
  });
  if(options.input)state.shortcuts=std::make_unique<WindowsShortcuts>(window,ShortcutSession::Callbacks{
    [&] {return !state.viewOnly && !state.inputPaused && peer.inputAvailable() && peer.textAvailable();},
    [&] {const auto focus=GetFocus();return GetForegroundWindow()==window && GetActiveWindow()==window && (focus==window || IsChild(window,focus));},
    [&] {return peer.remoteGeneration();},
    [&] {if(state.controller)state.controller->stop();if(state.textInput)state.textInput->cancel();state.released=true;if(GetCapture()==window)ReleaseCapture();const auto released=peer.releaseForShortcuts(peer.remoteGeneration());if(released)(void)clipboardKeys.apply(Input{},peer.macHost());return released;},
    [&](auto keys,auto epoch){return peer.shortcut(keys,epoch);}
  });
  MSG message{}; bool open=true;
  auto lastProgress=Clock::now();bool macClipboardAvailable=false;
  CollabViewReport viewReport; const bool reportView=std::getenv("SANSER_CONTROL_STDIN")!=nullptr;
  while(open && peer.running() && decode.failures()<10 && !conversionFailed) {
    const bool available=options.input && peer.macHost();
    if(available!=macClipboardAvailable) {
      if(auto menu=GetSystemMenu(window,FALSE)) {
        EnableMenuItem(menu,WindowState::macClipboardCommand,MF_BYCOMMAND|(available ? MF_ENABLED:MF_GRAYED));
        EnableMenuItem(menu,WindowState::macEditingCommand,MF_BYCOMMAND|(available ? MF_ENABLED:MF_GRAYED));
      }
      macClipboardAvailable=available;
    }
    if(options.input && state.inputPaused==peer.inputAvailable()) {
      state.inputPaused=!peer.inputAvailable(); state.released=true;
      (void)clipboardKeys.apply(Input{},peer.macHost());state.capturedButtons.clear();state.wheel.reset();
      if(state.textInput) state.textInput->cancel();
      if(GetCapture()==window) ReleaseCapture();
      SetWindowTextW(window,state.inputPaused ? peer.remoteControlOff() ? L"Sanser \u00b7 M\u00e1y host \u0111\u00e3 t\u1eaft \u0111i\u1ec1u khi\u1ec3n t\u1eeb xa \u00b7 The host turned remote control off" : peer.capturePaused() ? L"Sanser · Host capture temporarily unavailable · Check UAC on the host" : L"Sanser · Input paused · Waiting for authenticated reset; reconnect if it persists" : L"Sanser · Input restored · Click to resume");
    }
    if(options.input && state.pointerHidden!=peer.remoteControlOff()) {
      state.pointerHidden=peer.remoteControlOff();
      POINT at{}; GetCursorPos(&at); SetCursorPos(at.x,at.y); // re-evaluate WM_SETCURSOR now
    }
    for(const auto& event:clipboardSync->gate.release(Clock::now())) peer.input(event);
    if(macClipboardReadAt && Clock::now()>=*macClipboardReadAt) {
      macClipboardReadAt.reset();
      if(peer.clipboardAvailable()) (void)peer.clipboard(false,{},[](unsigned status,std::string text) {
        if(status==0 && !text.empty()) platformClipboard(true,std::move(text),[] { return true; },[](unsigned,std::string) {});
      });
    }
    if(reportView) {
      // The painted, aspect-fit video rectangle in physical screen pixels.
      POINT origin{state.video.left,state.video.top};
      const bool painted=state.video.right>state.video.left && state.video.bottom>state.video.top && ClientToScreen(window,&origin);
      const int width=painted ? state.video.right-state.video.left:0,height=painted ? state.video.bottom-state.video.top:0;
      viewReport.publish({origin.x,origin.y,width,height,static_cast<unsigned>(width),static_cast<unsigned>(height),
        painted && IsWindowVisible(window) && !IsIconic(window)},"px");
    }
    if(state.controller)state.controller->refresh();
    if(state.textInput) state.textInput->refresh();
    if(state.shortcuts)state.shortcuts->refresh();
    if(std::getenv("SANSER_TELEMETRY") && Clock::now()-lastProgress>=std::chrono::seconds(1)) {
      std::ostringstream line; line<<"SNV2_VIDEO_HEALTH decoded="<<decodedFrames.load()<<" converted="<<convertedFrames.load()
        <<" encodedQueueDrops="<<decode.dropped()<<" decodeQueueExpired="<<decode.expired()<<" decodeErrors="<<decode.failures()<<" rendered="<<state.painted;
      const auto timing=decode.takeTiming(); const auto converted=convertedFrames.load();
      if(timing.samples) line<<" decodeWorkAvgMs="<<timing.workUs/1000.0/timing.samples
        <<" decodeQueueAvgMs="<<timing.queueUs/1000.0/timing.samples<<" decodeQueueMaxMs="<<timing.queueMaxUs/1000.0;
      if(converted) line<<" conversionAvgMs="<<conversionUs.load()/1000.0/converted;
      if(state.painted) line<<" paintAvgMs="<<state.paintUs/1000.0/state.painted<<" decodedToPaintAvgMs="<<state.decodedToPaintUs/1000.0/state.painted;
      writeTelemetry(line);
      if(options.audio) writeAudioOutputHealth(audio.stats());
      lastProgress=Clock::now();
    }
    const auto wake=MsgWaitForMultipleObjectsEx(1,&state.frameReady,100,QS_ALLINPUT,MWMO_INPUTAVAILABLE);
    if(wake==WAIT_FAILED) { peer.stop(); DestroyWindow(window); throw std::runtime_error("Remote window event wait failed"); }
    if(wake==WAIT_OBJECT_0) presentReadyFrame(window);
    open=pumpWindowMessages(message,state.textInput.get(),state.shortcuts.get());
  }
  if(state.userClosed) std::cerr<<"SNV2_VIEWER_CLOSED"<<std::endl;
  if(state.controller)state.controller->detach();
  peer.stop(); decode.stop(); conversion.stop(); if(IsWindow(window)) DestroyWindow(window);
  if(decode.failures()>=10) throw std::runtime_error("Unable to decode the remote video: "+decode.error());
  if(conversionFailed) throw std::runtime_error("Unable to convert the remote video frame");
  return 0;
}
}

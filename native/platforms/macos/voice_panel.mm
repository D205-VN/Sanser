#include "voice_panel.h"
#include "external_voice.h"
#include "collab.h"
#include "transport.h"
#include "../../common/design_tokens.h"
#import <Cocoa/Cocoa.h>
#include <cstdlib>
#include <stdexcept>
#include "../../desktop/panel_text.h"

static NSString* panelString(const char* english) { return [NSString stringWithUTF8String:sanser::desktop::panelText(english)]; }
using sanser::desktop::VoiceRuntime;

static NSColor* panelColor(std::uint32_t rgb) {
  return [NSColor colorWithSRGBRed:((rgb>>16)&255)/255.0 green:((rgb>>8)&255)/255.0 blue:(rgb&255)/255.0 alpha:1];
}
static NSColor* panelInk() { return panelColor(sanser::design::text); }
static NSColor* panelMuted() { return panelColor(sanser::design::muted); }
static NSColor* panelAccent() { return panelColor(sanser::design::success); }
static NSColor* panelRed() { return panelColor(sanser::design::danger); }

// Clicking floating controls must not take keyboard focus from the desktop.
// Only the open chat box may take it, and only when its field is clicked.
@interface SanserCallPanel : NSPanel
@property(nonatomic,assign) BOOL allowKey;
@end
@implementation SanserCallPanel
- (BOOL)canBecomeKeyWindow { return self.allowKey; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface SanserCallSurface : NSView
@property(nonatomic,assign) CGFloat chatDivider;
@end
@implementation SanserCallSurface
- (void)drawRect:(NSRect)dirty {
  (void)dirty;
  NSBezierPath* shape=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,0.5,0.5) xRadius:sanser::design::panelRadius yRadius:sanser::design::panelRadius];
  NSGradient* gradient=[[NSGradient alloc] initWithStartingColor:panelColor(sanser::design::surface) endingColor:panelColor(sanser::design::surface)];
  [gradient drawInBezierPath:shape angle:90];
  [panelColor(sanser::design::borderStrong) setStroke]; [shape stroke];
  if(self.bounds.size.height>52) {
    [[NSColor colorWithWhite:1 alpha:0.08] setStroke];
    NSBezierPath* line=[NSBezierPath bezierPath];
    [line moveToPoint:NSMakePoint(14,self.bounds.size.height-52)];
    [line lineToPoint:NSMakePoint(self.bounds.size.width-14,self.bounds.size.height-52)];
    if(self.chatDivider>0 && self.chatDivider<self.bounds.size.height-52) {
      [line moveToPoint:NSMakePoint(14,self.chatDivider)];
      [line lineToPoint:NSMakePoint(self.bounds.size.width-14,self.chatDivider)];
    }
    [line stroke];
  }
}
@end

@interface SanserCallButton : NSButton
@property(nonatomic,strong) NSColor* fill;
@property(nonatomic,assign) BOOL hovering;
@end
@implementation SanserCallButton
- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  for(NSTrackingArea* area in [self.trackingAreas copy]) [self removeTrackingArea:area];
  [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds options:NSTrackingMouseEnteredAndExited|NSTrackingActiveAlways|NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent*)event { (void)event; self.hovering=YES; self.needsDisplay=YES; }
- (void)mouseExited:(NSEvent*)event { (void)event; self.hovering=NO; self.needsDisplay=YES; }
- (void)drawRect:(NSRect)dirty {
  [(self.hovering && self.enabled ? [self.fill blendedColorWithFraction:0.12 ofColor:NSColor.whiteColor] : self.fill) setFill];
  [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:8 yRadius:8] fill];
  [super drawRect:dirty];
}
@end

@interface SanserCallLabel : NSTextField
@property(nonatomic,weak) NSButton* control;
@end
@implementation SanserCallLabel
- (void)mouseDown:(NSEvent*)event { (void)event; [self.control performClick:nil]; }
@end

@interface SanserVoicePanelActions : NSObject {
@public
  std::function<VoiceRuntime::Status()> read;
  std::function<void(sanser::voice::State)> write;
  std::function<void()> stop;
  std::function<std::vector<std::string>()> chatLines;
  std::function<void(std::string)> chatSend;
  VoiceRuntime::Status previous;
  bool hasSnapshot,lastExpanded;
  unsigned unread,lastUnread;
}
@property(nonatomic,weak) NSPanel* panel;
@property(nonatomic,strong) NSButton* toggle;
@property(nonatomic,strong) NSButton* shortcut;
@property(nonatomic,strong) NSButton* chevron;
@property(nonatomic,strong) NSButton* stopButton;
@property(nonatomic,strong) NSButton* join;
@property(nonatomic,strong) NSButton* microphone;
@property(nonatomic,strong) NSButton* deafen;
@property(nonatomic,strong) NSButton* leave;
@property(nonatomic,strong) NSTextField* titleLabel;
@property(nonatomic,strong) NSTextField* subtitle;
@property(nonatomic,strong) NSTextField* status;
@property(nonatomic,strong) NSTextField* section;
@property(nonatomic,strong) NSTextField* badge;
@property(nonatomic,strong) NSTextField* chatSection;
@property(nonatomic,strong) NSScrollView* chatScroll;
@property(nonatomic,strong) NSTextView* chatView;
@property(nonatomic,strong) NSTextField* chatInput;
@property(nonatomic,strong) NSButton* chatButton;
@property(nonatomic,strong) NSMutableArray<NSAttributedString*>* chatMessages;
@property(nonatomic,assign) BOOL expanded;
@property(nonatomic,assign) BOOL voiceEnabled;
@property(nonatomic,assign) BOOL chatEnabled;
- (void)activateVoice:(NSButton*)sender;
- (void)sendChat:(id)sender;
- (void)refreshVoice:(id)sender;
@end

static void callIcon(NSButton* button,NSString* symbol,NSString* label,NSColor* tint,BOOL active=NO) {
  button.title=@""; button.imagePosition=NSImageOnly;
  button.image=[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:label];
  button.symbolConfiguration=[NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightMedium];
  button.contentTintColor=tint; button.toolTip=label;
  [button setAccessibilityLabel:label];
  ((SanserCallButton*)button).fill=active ? [tint colorWithAlphaComponent:0.16] : [NSColor colorWithWhite:1 alpha:0.045];
  button.needsDisplay=YES;
}
static void callControl(NSButton* button,NSString* symbol,NSString* title,NSString* hint,NSColor* tint,BOOL active=NO) {
  callIcon(button,symbol,hint,tint,active);
  button.imagePosition=NSImageLeft; button.imageHugsTitle=YES; button.title=title;
  button.font=[NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
}
static constexpr CGFloat voiceSectionHeight=112,chatSectionHeight=168;
@implementation SanserVoicePanelActions
- (CGFloat)expandedHeight {
  return 52+(self.voiceEnabled ? voiceSectionHeight : 0)+(self.chatEnabled ? chatSectionHeight : 0);
}
- (void)showChat {
  NSMutableAttributedString* text=[NSMutableAttributedString new];
  if(!self.chatMessages.count)
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:panelString("No messages yet. Chat is kept only for this session.")
      attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:11],NSForegroundColorAttributeName:panelMuted()}]];
  for(NSAttributedString* line in self.chatMessages) {
    if(text.length) [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
    [text appendAttributedString:line];
  }
  [self.chatView.textStorage setAttributedString:text];
  [self.chatView scrollToEndOfDocument:nil];
}
- (void)receiveChat {
  if(!chatLines) return;
  bool changed=false;
  for(const auto& raw:chatLines()) {
    const auto line=sanser::desktop::parsePanelChat(raw); if(!line) continue;
    NSString* name=line->own ? panelString("You") : [NSString stringWithUTF8String:line->name.c_str()];
    NSString* body=[NSString stringWithUTF8String:line->text.c_str()];
    if(!name.length) name=panelString("Viewer");
    if(!body) continue;
    NSMutableAttributedString* entry=[[NSMutableAttributedString alloc] initWithString:[name stringByAppendingString:@": "]
      attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:11 weight:NSFontWeightSemibold],NSForegroundColorAttributeName:line->own ? panelAccent() : panelInk()}];
    [entry appendAttributedString:[[NSAttributedString alloc] initWithString:body
      attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:11],NSForegroundColorAttributeName:panelInk()}]];
    [self.chatMessages addObject:entry];
    while(self.chatMessages.count>50) [self.chatMessages removeObjectAtIndex:0];
    if(!line->own && !self.expanded) ++unread;
    changed=true;
  }
  if(changed) [self showChat];
}
- (void)sendChat:(id)sender {
  (void)sender;
  NSString* text=[self.chatInput.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if(!text.length || !chatSend) return;
  const char* utf8=text.UTF8String; if(!utf8) return;
  std::string value(utf8); if(value.size()>sanser::desktop::panelChatMaxText) { NSBeep(); return; }
  chatSend(value); self.chatInput.stringValue=@"";
}
- (void)activateVoice:(NSButton*)sender {
  if(sender.tag==5) { if(stop) { write({false,false,false}); stop(); } return; }
  if(sender.tag==6) { [self sendChat:sender]; return; }
  if(sender.tag==0) {
    if(!self.voiceEnabled && !self.chatEnabled) return;
    self.expanded=!self.expanded;
    if(self.expanded) unread=0;
    ((SanserCallPanel*)self.panel).allowKey=self.expanded && self.chatEnabled;
    if(!self.expanded && self.panel.isKeyWindow) [self.panel resignKeyWindow];
    NSRect frame=self.panel.frame; const auto height=self.expanded ? [self expandedHeight] : 52.0;
    frame.origin.y=NSMaxY(frame)-height; frame.size.height=height;
    [self.panel setFrame:frame display:YES]; [self refreshVoice:nil]; return;
  }
  if(!self.voiceEnabled || !read || !write) return;
  auto next=read().state;
  if(sender.tag==1 && !next.joined) next={true,false,false};
  if(sender.tag==2 && next.joined) { next.microphone=!next.microphone; next.deafened=false; }
  if(sender.tag==3 && next.joined) { next.deafened=!next.deafened; next.microphone=false; }
  if(sender.tag==4) next={false,false,false};
  write(next); [self refreshVoice:nil];
}
- (void)refreshVoice:(id)sender {
  (void)sender; if(!read) return;
  [self receiveChat];
  const auto value=read(); const auto& state=value.state;
  if(hasSnapshot && lastUnread==unread && lastExpanded==static_cast<bool>(self.expanded) && previous.state.joined==state.joined && previous.state.microphone==state.microphone && previous.state.deafened==state.deafened && previous.capturing==value.capturing && previous.code==value.code) return;
  previous=value; hasSnapshot=true; lastExpanded=self.expanded; lastUnread=unread;
  const bool sharing=static_cast<bool>(stop);
  const auto width=self.panel.frame.size.width,height=self.panel.frame.size.height;
  self.titleLabel.stringValue=sharing ? panelString("Screen sharing") : self.voiceEnabled ? panelString("Voice chat") : panelString("Chat");
  self.subtitle.stringValue=!self.voiceEnabled ? (sharing ? panelString("Sharing is active") : panelString("Messages for this session")) : value.capturing ? panelString("Microphone on") : state.microphone ? panelString("Opening microphone…") : state.deafened ? panelString("Voice muted · mic off") : state.joined ? panelString("Listening · mic off") : panelString("Voice is off");
  self.subtitle.textColor=value.capturing ? panelAccent() : panelMuted();
  if(unread) {
    self.subtitle.stringValue=[NSString stringWithUTF8String:sanser::desktop::panelUnread(unread).c_str()];
    self.subtitle.textColor=panelAccent();
  }
  self.titleLabel.frame=NSMakeRect(48,height-25,124,17); self.subtitle.frame=NSMakeRect(48,height-40,124,13);
  self.toggle.frame=NSMakeRect(12,height-40,28,28);
  callIcon(self.toggle,sharing ? @"display" : self.voiceEnabled ? @"waveform" : @"bubble.left.and.bubble.right",sharing ? panelString("Screen sharing active · open voice controls") : self.voiceEnabled ? panelString("Open voice controls") : panelString("Open chat"),sharing || state.joined ? panelAccent() : panelInk(),YES);
  self.shortcut.frame=NSMakeRect(width-(sharing ? 164 : 132),height-40,78,28);
  self.chevron.frame=NSMakeRect(width-(sharing ? 78 : 42),height-40,28,28);
  self.stopButton.frame=NSMakeRect(width-42,height-40,28,28);
  self.stopButton.hidden=!sharing;
  self.shortcut.hidden=!self.voiceEnabled;
  self.chevron.hidden=!self.voiceEnabled && !self.chatEnabled;
  self.toggle.enabled=self.voiceEnabled || self.chatEnabled; self.shortcut.enabled=YES;
  self.shortcut.tag=state.joined ? 2 : 1;
  const auto micLabel=state.microphone ? panelString("Mute microphone") : panelString("Unmute microphone");
  callControl(self.shortcut,!state.joined ? @"headphones" : state.microphone ? @"mic.fill" : @"mic.slash",!state.joined ? panelString("Join") : value.capturing ? panelString("Mic on") : state.microphone ? @"…" : panelString("Muted"),!state.joined ? panelString("Join voice · listen only") : micLabel,value.capturing ? panelAccent() : panelInk(),state.microphone);
  self.shortcut.symbolConfiguration=[NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightMedium];
  callIcon(self.chevron,self.expanded ? @"chevron.up" : @"chevron.down",self.expanded ? panelString("Collapse voice and chat") : panelString("Expand voice and chat"),unread ? panelAccent() : panelMuted());
  ((SanserCallButton*)self.chevron).fill=NSColor.clearColor;
  callIcon(self.stopButton,@"stop.fill",panelString("Stop screen sharing"),panelRed(),YES);
  const auto actionWidth=(width-92)/2;
  const CGFloat base=self.chatEnabled ? chatSectionHeight : 0;
  const bool voiceShown=self.expanded && self.voiceEnabled;
  self.join.frame=NSMakeRect(16,base+40,width-32,36);
  self.microphone.frame=NSMakeRect(16,base+40,actionWidth,36);
  self.deafen.frame=NSMakeRect(24+actionWidth,base+40,actionWidth,36);
  self.leave.frame=NSMakeRect(width-52,base+40,36,36);
  self.join.hidden=!voiceShown || state.joined;
  self.microphone.hidden=self.deafen.hidden=self.leave.hidden=!voiceShown || !state.joined;
  self.section.hidden=self.badge.hidden=self.status.hidden=!voiceShown;
  self.section.frame=NSMakeRect(16,base+85,150,16); self.badge.frame=NSMakeRect(width-88,base+85,72,16);
  const bool chatShown=self.expanded && self.chatEnabled;
  self.chatSection.hidden=self.chatScroll.hidden=self.chatInput.hidden=self.chatButton.hidden=!chatShown;
  self.chatSection.frame=NSMakeRect(16,chatSectionHeight-24,150,16);
  self.chatScroll.frame=NSMakeRect(12,50,width-24,chatSectionHeight-78);
  self.chatInput.frame=NSMakeRect(16,14,width-32-64,26);
  self.chatButton.frame=NSMakeRect(width-74,13,58,28);
  callControl(self.chatButton,@"paperplane.fill",panelString("Send"),panelString("Send message"),panelAccent(),YES);
  ((SanserCallSurface*)self.panel.contentView).chatDivider=self.voiceEnabled && self.chatEnabled ? chatSectionHeight : 0;
  self.section.stringValue=panelString("VOICE CHAT");
  self.badge.stringValue=value.capturing ? panelString("MIC LIVE") : state.microphone ? panelString("OPENING") : state.joined ? panelString("MIC OFF") : panelString("NOT JOINED");
  self.badge.textColor=value.capturing ? panelAccent() : panelMuted();
  self.status.frame=NSMakeRect(16,base+8,width-32,24);
  self.join.enabled=YES; self.microphone.enabled=self.deafen.enabled=self.leave.enabled=state.joined;
  callControl(self.join,@"headphones",panelString("Join voice"),panelString("Join voice · listen only"),panelAccent(),YES);
  callControl(self.microphone,state.microphone ? @"mic.fill" : @"mic.slash",state.microphone ? panelString("Mute mic") : panelString("Unmute"),micLabel,value.capturing ? panelAccent() : panelInk(),state.microphone);
  callControl(self.deafen,state.deafened ? @"speaker.slash" : @"headphones",state.deafened ? panelString("Hear voice") : panelString("Mute voice"),state.deafened ? panelString("Hear voice") : panelString("Deafen voice and mute microphone"),state.deafened ? panelRed() : panelInk(),state.deafened);
  callIcon(self.leave,@"phone.down",panelString("Leave voice"),panelRed());
  self.status.stringValue=value.code=="permission-denied" ? panelString("Allow Microphone in System Settings.") : value.code=="no-device" ? panelString("No microphone available.") : value.code=="unavailable" ? panelString("Microphone unavailable. Unmute to retry.") : value.capturing ? panelString("Your microphone is on.") : state.microphone ? panelString("Opening your microphone…") : state.deafened ? panelString("Voice muted. Your microphone is off.") : state.joined ? panelString("You're listening. Your microphone is off.") : panelString("Join to listen. Your mic stays off.");
  [self.panel.contentView setNeedsDisplay:YES];
}
@end

namespace sanser::desktop {
struct VoicePanel::Impl {
  NSPanel* __strong panel=nil;
  SanserVoicePanelActions* __strong action=nil;
  NSTimer* __strong timer=nil;
  Impl(bool enabled,VoiceRuntime& voice,std::function<void()> stop,bool chat):Impl([&voice] { return voice.snapshot(); },[&voice](sanser::voice::State state) { voice.configure(state); },enabled,std::move(stop),
    chat ? std::function<std::vector<std::string>()>([] { return takePanelChatCommands(); }) : std::function<std::vector<std::string>()>{},
    chat ? std::function<void(std::string)>([](std::string text) { panelChatSend(text); }) : std::function<void(std::string)>{}) {}
  Impl(std::function<VoiceRuntime::Status()> read,std::function<void(sanser::voice::State)> write,bool enabled=true,std::function<void()> stop={},
       std::function<std::vector<std::string>()> chatLines={},std::function<void(std::string)> chatSend={}) {
    if(stop) [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    const auto area=NSScreen.mainScreen.visibleFrame; const auto width=stop ? 352.0 : 312.0;
    panel=[[SanserCallPanel alloc] initWithContentRect:NSMakeRect(NSMaxX(area)-width-20,NSMaxY(area)-72,width,52) styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    panel.releasedWhenClosed=NO; panel.level=NSFloatingWindowLevel; panel.movableByWindowBackground=YES; panel.hidesOnDeactivate=NO;
    panel.opaque=NO; panel.backgroundColor=NSColor.clearColor; panel.hasShadow=YES;
    panel.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    panel.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary;
    panel.contentView=[[SanserCallSurface alloc] initWithFrame:NSMakeRect(0,0,width,52)];
    action=[SanserVoicePanelActions new]; action->read=std::move(read); action->write=std::move(write); action->stop=std::move(stop); action.panel=panel; action.voiceEnabled=enabled;
    action->chatLines=std::move(chatLines); action->chatSend=std::move(chatSend); action.chatEnabled=action->chatLines && action->chatSend;
    action.chatMessages=[NSMutableArray new];
    panel.becomesKeyOnlyIfNeeded=YES;
    const auto button=[&](NSInteger tag) {
      SanserCallButton* result=[[SanserCallButton alloc] initWithFrame:NSZeroRect];
      result.target=action; result.action=@selector(activateVoice:); result.bordered=NO; result.imagePosition=NSImageOnly;
      result.tag=tag; [panel.contentView addSubview:result]; return result;
    };
    action.toggle=button(0); action.shortcut=button(2); action.chevron=button(0); action.stopButton=button(5);
    action.join=button(1); action.microphone=button(2); action.deafen=button(3); action.leave=button(4);
    const auto label=[&](CGFloat size,NSColor* color) {
      SanserCallLabel* result=[SanserCallLabel labelWithString:@""]; result.font=[NSFont systemFontOfSize:size weight:NSFontWeightMedium]; result.textColor=color;
      result.control=action.toggle;
      [panel.contentView addSubview:result]; return result;
    };
    action.titleLabel=label(12,panelInk()); action.subtitle=label(10,panelMuted());
    action.section=label(9,panelMuted()); action.badge=label(8,panelMuted()); action.badge.alignment=NSTextAlignmentCenter;
    action.badge.wantsLayer=YES; action.badge.layer.cornerRadius=4; action.badge.layer.backgroundColor=[NSColor colorWithWhite:1 alpha:0.045].CGColor;
    ((SanserCallLabel*)action.section).control=nil; ((SanserCallLabel*)action.badge).control=nil;
    action.status=label(10,panelMuted()); action.status.alignment=NSTextAlignmentLeft; action.status.maximumNumberOfLines=2;
    ((SanserCallLabel*)action.status).control=nil;
    action.chatSection=label(9,panelMuted()); action.chatSection.stringValue=panelString("CHAT"); ((SanserCallLabel*)action.chatSection).control=nil;
    action.chatScroll=[[NSScrollView alloc] initWithFrame:NSMakeRect(0,0,width-24,90)];
    action.chatScroll.drawsBackground=NO; action.chatScroll.hasVerticalScroller=YES; action.chatScroll.autohidesScrollers=YES; action.chatScroll.borderType=NSNoBorder;
    action.chatView=[[NSTextView alloc] initWithFrame:NSMakeRect(0,0,width-24,90)];
    action.chatView.editable=NO; action.chatView.selectable=YES; action.chatView.drawsBackground=NO; action.chatView.textContainerInset=NSMakeSize(4,2);
    action.chatView.verticallyResizable=YES; action.chatView.horizontallyResizable=NO; action.chatView.autoresizingMask=NSViewWidthSizable;
    action.chatView.textContainer.widthTracksTextView=YES;
    action.chatScroll.documentView=action.chatView; [panel.contentView addSubview:action.chatScroll];
    action.chatInput=[NSTextField textFieldWithString:@""]; action.chatInput.placeholderString=panelString("Message everyone…");
    action.chatInput.font=[NSFont systemFontOfSize:12]; action.chatInput.bezelStyle=NSTextFieldRoundedBezel;
    action.chatInput.target=action; action.chatInput.action=@selector(sendChat:);
    [action.chatInput setAccessibilityLabel:panelString("Chat message")]; [panel.contentView addSubview:action.chatInput];
    action.chatButton=button(6);
    [action showChat];
    [action refreshVoice:nil];
    timer=[NSTimer timerWithTimeInterval:0.1 target:action selector:@selector(refreshVoice:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes]; [panel orderFrontRegardless];
  }
  ~Impl() { [timer invalidate]; action->read={}; action->write={}; action->stop={}; [panel close]; }
};
VoicePanel::VoicePanel(bool enabled,VoiceRuntime& voice,std::function<void()> stopSharing,bool chat) {
  if(enabled || stopSharing || chat) impl_=std::make_unique<Impl>(enabled,voice,std::move(stopSharing),chat);
}
VoicePanel::~VoicePanel()=default;
void VoicePanel::pump() {
  if(!impl_) return;
  if(externalVoiceActive()) {if(impl_->panel.isVisible) [impl_->panel orderOut:nil];}
  else if(!impl_->panel.isVisible) [impl_->panel orderFrontRegardless];
  for(unsigned count=0;count<64;++count) {
    NSEvent* event=[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast] inMode:NSDefaultRunLoopMode dequeue:YES];
    if(!event) break; [NSApp sendEvent:event];
  }
}
#ifdef SANSER_CODEC_TEST
void testVoicePanelControls() {
  @autoreleasepool {
    [NSApplication sharedApplication];
    const auto preview=[](VoicePanel::Impl& panel,const char* name) {
      const auto dir=std::getenv("SANSER_PANEL_PREVIEW_DIR"); if(!dir) return;
      [panel.panel.contentView display];
      auto* bitmap=[panel.panel.contentView bitmapImageRepForCachingDisplayInRect:panel.panel.contentView.bounds];
      [panel.panel.contentView cacheDisplayInRect:panel.panel.contentView.bounds toBitmapImageRep:bitmap];
      NSString* path=[[NSString stringWithUTF8String:dir] stringByAppendingPathComponent:[NSString stringWithUTF8String:name]];
      [[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
    };
    VoiceRuntime::Status status; unsigned changes=0,stops=0;
    VoicePanel::Impl panel([&] { return status; },[&](voice::State next) { status.state=next; ++changes; });
    if(changes || panel.action.expanded || !panel.action.stopButton.hidden || panel.panel.canBecomeKeyWindow) throw std::runtime_error("Viewer must start voice-only, without joining, capture or focus stealing");
    preview(panel,"viewer-compact.png");
    [panel.action.toggle performClick:nil];
    if(!panel.action.expanded || changes) throw std::runtime_error("Expanding voice controls opened capture");
    [panel.action.join performClick:nil]; [panel.action refreshVoice:nil];
    if(!status.state.joined || status.state.microphone) throw std::runtime_error("Floating Join must listen only");
    [panel.action.microphone performClick:nil]; [panel.action refreshVoice:nil];
    if(!status.state.microphone) throw std::runtime_error("Floating Unmute did not request capture");
    const auto beforeCollapse=changes;
    [panel.action.toggle performClick:nil]; [panel.action.toggle performClick:nil];
    if(changes!=beforeCollapse || !status.state.microphone) throw std::runtime_error("Collapsing floating controls must not leave the call");
    [panel.action.shortcut performClick:nil]; [panel.action refreshVoice:nil];
    if(status.state.microphone) throw std::runtime_error("Compact Mute did not revoke microphone consent");
    [panel.action.microphone performClick:nil]; [panel.action refreshVoice:nil];
    [panel.action.deafen performClick:nil]; [panel.action refreshVoice:nil];
    if(!status.state.deafened || status.state.microphone) throw std::runtime_error("Floating Deafen must mute capture");
    [panel.action.leave performClick:nil];
    if(status.state.joined || status.state.microphone) throw std::runtime_error("Floating Leave did not revoke consent");
    [panel.action.toggle performClick:nil];
    [panel.action.shortcut performClick:nil];
    if(panel.action.expanded || !status.state.joined || status.state.microphone) throw std::runtime_error("Compact Join must listen only without opening capture");
    [panel.action.chevron performClick:nil];
    if(!panel.action.join.hidden || panel.action.microphone.hidden) throw std::runtime_error("Joined voice must show mic/sound actions instead of Join");
    [panel.action.leave performClick:nil];
    if(panel.action.join.hidden || !panel.action.microphone.hidden) throw std::runtime_error("Leaving voice must restore the Join action");
    VoicePanel::Impl host([&] { return status; },[&](voice::State next) { status.state=next; ++changes; },true,[&] { ++stops; });
    if(host.action.stopButton.hidden || host.action.titleLabel.stringValue.length==0) throw std::runtime_error("Sharing host needs a combined screen/voice panel");
    preview(host,"host-compact.png");
    [host.action.chevron performClick:nil]; preview(host,"host-expanded.png");
    [host.action.join performClick:nil]; [host.action.microphone performClick:nil]; status.capturing=true; [host.action refreshVoice:nil];
    preview(host,"host-talking.png");
    [host.action.stopButton performClick:nil];
    if(stops!=1 || status.state.joined || status.state.microphone) throw std::runtime_error("Stop sharing must also leave voice");
    VoicePanel::Impl screenOnly([&] { return status; },[&](voice::State next) { status.state=next; },false,[&] { ++stops; });
    if(screenOnly.action.stopButton.hidden || !screenOnly.action.shortcut.hidden || !screenOnly.action.chevron.hidden) throw std::runtime_error("Host without voice must retain sharing indicator and stop");
    [screenOnly.action.stopButton performClick:nil]; if(stops!=2) throw std::runtime_error("Screen-only Stop did not stop sharing");
    std::vector<std::string> incoming,sent;
    VoicePanel::Impl chatting([&] { return status; },[&](voice::State next) { status.state=next; },true,[&] { ++stops; },
      [&] { auto lines=std::move(incoming); incoming.clear(); return lines; },[&](std::string text) { sent.push_back(std::move(text)); });
    if(chatting.panel.canBecomeKeyWindow) throw std::runtime_error("Collapsed panel must not take keyboard focus");
    incoming.push_back("panel-chat\t0\t"+userHex("iPhone")+"\t"+userHex("xin chào"));
    [chatting.action refreshVoice:nil];
    if(chatting.action->unread!=1 || ![chatting.action.subtitle.stringValue isEqualToString:@"1 new message"]) throw std::runtime_error("Panel chat must count unread messages while collapsed");
    [chatting.action.chevron performClick:nil];
    if(chatting.action->unread || chatting.action.chatInput.hidden || !chatting.panel.canBecomeKeyWindow) throw std::runtime_error("Opening the panel must show chat, clear unread and allow typing");
    if(chatting.panel.frame.size.height!=52+112+168) throw std::runtime_error("Chat must sit below the voice controls");
    chatting.action.chatInput.stringValue=@"  ok thấy rồi  "; [chatting.action.chatButton performClick:nil];
    if(sent.size()!=1 || sent[0]!="ok thấy rồi" || chatting.action.chatInput.stringValue.length) throw std::runtime_error("Send must post trimmed UTF-8 text and clear the box");
    incoming.push_back("panel-chat\t1\t"+userHex("MacBook")+"\t"+userHex("ok thấy rồi"));
    [chatting.action refreshVoice:nil];
    if(chatting.action.chatMessages.count!=2 || chatting.action->unread) throw std::runtime_error("Own messages must show without counting as unread");
    preview(chatting,"host-chat.png");
    [chatting.action.chevron performClick:nil];
    if(chatting.panel.canBecomeKeyWindow) throw std::runtime_error("Collapsing must give keyboard focus back");
    // The panel follows the app's language.
    setenv("SANSER_UI_LANG","vi",1); status={};
    {
      VoicePanel::Impl vietnamese([&] { return status; },[&](voice::State next) { status.state=next; },true,[&] { ++stops; });
      if(![vietnamese.action.titleLabel.stringValue isEqualToString:@"Đang chia sẻ"] || ![vietnamese.action.subtitle.stringValue isEqualToString:@"Chưa tham gia voice"] || ![vietnamese.action.shortcut.title isEqualToString:@"Tham gia"])
        throw std::runtime_error("Vietnamese app must show a Vietnamese floating panel");
      preview(vietnamese,"vi-host-compact.png");
      [vietnamese.action.chevron performClick:nil]; preview(vietnamese,"vi-host-expanded.png");
      [vietnamese.action.join performClick:nil]; [vietnamese.action.microphone performClick:nil]; status.capturing=true; [vietnamese.action refreshVoice:nil];
      if(![vietnamese.action.badge.stringValue isEqualToString:@"ĐANG NÓI"]) throw std::runtime_error("Vietnamese live microphone badge missing");
      preview(vietnamese,"vi-host-talking.png");
    }
    unsetenv("SANSER_UI_LANG");
  }
}
#endif
}

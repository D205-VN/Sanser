#pragma once

#include <cstdlib>
#include <cstring>
#include <string>

// Text for the floating voice panel. The app passes its own language in SANSER_UI_LANG
// ("vi" or "en"); without it the panel stays in English, as older apps expect.
namespace sanser::desktop {

inline bool panelVietnamese() {
  const char* value = std::getenv("SANSER_UI_LANG");
  return value && std::strcmp(value, "vi") == 0;
}

/// Returns the UTF-8 Vietnamese text for an English panel string, or the English itself.
inline const char* panelText(const char* english, bool vietnamese = panelVietnamese()) {
  if (!vietnamese) return english;
  static constexpr const char* table[][2] = {
    {"Screen sharing", "Đang chia sẻ"},
    {"Voice chat", "Trò chuyện voice"},
    {"Chat", "Trò chuyện"},
    {"Sharing is active", "Đang chia sẻ màn hình"},
    {"Messages for this session", "Tin nhắn trong phiên"},
    {"Microphone on", "Micro đang bật"},
    {"Opening microphone…", "Đang mở micro…"},
    {"Voice muted · mic off", "Đã tắt tiếng · micro tắt"},
    {"Listening · mic off", "Đang nghe · micro tắt"},
    {"Voice is off", "Chưa tham gia voice"},
    {"1 new message", "1 tin nhắn mới"},
    {"new messages", "tin nhắn mới"},
    {"Screen sharing active · open voice controls", "Đang chia sẻ · mở điều khiển voice"},
    {"Open voice controls", "Mở điều khiển voice"},
    {"Open chat", "Mở trò chuyện"},
    {"Mute microphone", "Tắt micro"},
    {"Unmute microphone", "Bật micro"},
    {"Join", "Tham gia"},
    {"Mic on", "Micro bật"},
    {"Muted", "Micro tắt"},
    {"Join voice · listen only", "Tham gia voice · chỉ nghe"},
    {"Collapse voice and chat", "Thu gọn"},
    {"Expand voice and chat", "Mở rộng"},
    {"Collapse voice controls", "Thu gọn"},
    {"Expand voice controls", "Mở rộng"},
    {"Stop screen sharing", "Dừng chia sẻ màn hình"},
    {"Send", "Gửi"},
    {"Send message", "Gửi tin nhắn"},
    {"VOICE CHAT", "VOICE"},
    {"MIC LIVE", "ĐANG NÓI"},
    {"OPENING", "ĐANG MỞ"},
    {"MIC OFF", "MICRO TẮT"},
    {"NOT JOINED", "CHƯA VÀO"},
    {"Join voice", "Tham gia voice"},
    {"Mute mic", "Tắt micro"},
    {"Unmute", "Bật micro"},
    {"Hear voice", "Nghe lại"},
    {"Mute voice", "Tắt tiếng"},
    {"Deafen voice and mute microphone", "Tắt tiếng voice và tắt micro"},
    {"Leave voice", "Rời voice"},
    {"Allow Microphone in System Settings.", "Hãy cho phép Micro trong Cài đặt hệ thống."},
    {"No microphone available.", "Không tìm thấy micro."},
    {"Microphone unavailable. Unmute to retry.", "Micro không dùng được. Bật micro để thử lại."},
    {"Your microphone is on.", "Micro của bạn đang bật."},
    {"Opening your microphone…", "Đang mở micro…"},
    {"Voice muted. Your microphone is off.", "Đã tắt tiếng. Micro của bạn đang tắt."},
    {"You're listening. Your microphone is off.", "Bạn đang nghe. Micro đang tắt."},
    {"Join to listen. Your mic stays off.", "Tham gia để nghe. Micro vẫn tắt."},
    {"You’re listening. Your microphone is off.", "Bạn đang nghe. Micro đang tắt."},
    {"Allow microphone in Windows privacy settings.", "Hãy cho phép micro trong cài đặt quyền riêng tư của Windows."},
    {"Screen sharing active · collapse voice and chat", "Đang chia sẻ · thu gọn"},
    {"Screen sharing active · expand voice and chat", "Đang chia sẻ · mở rộng"},
    {"No messages yet. Chat is kept only for this session.", "Chưa có tin nhắn. Tin nhắn chỉ giữ trong phiên này."},
    {"CHAT", "TRÒ CHUYỆN"},
    {"Message everyone…", "Nhắn cho mọi người…"},
    {"Chat message", "Tin nhắn"},
    {"You", "Bạn"},
    {"Viewer", "Người xem"},
  };
  for (const auto& row : table)
    if (std::strcmp(row[0], english) == 0) return row[1];
  return english;
}

inline std::string panelUnread(unsigned count, bool vietnamese = panelVietnamese()) {
  if (count == 1) return panelText("1 new message", vietnamese);
  return std::to_string(count) + " " + panelText("new messages", vietnamese);
}

}  // namespace sanser::desktop

/// The server answers in English. These are the messages a person can meet
/// in the phone app; anything else falls back to a plain Vietnamese line for
/// its error code, so no English sentence reaches the screen.
const Map<String, String> _exact = {
  'authentication is required': 'Vui lòng đăng nhập lại.',
  'you are not allowed to perform this action':
      'Bạn không có quyền làm việc này.',
  'the requested resource was not found':
      'Không tìm thấy. Máy hoặc phiên có thể đã bị xoá.',
  'too many requests': 'Bạn thao tác hơi nhanh. Vui lòng thử lại sau ít phút.',
  'request payload is too large': 'Dữ liệu gửi lên quá lớn.',
  'service is temporarily unavailable':
      'Máy chủ đang tạm bận. Vui lòng thử lại.',
  'internal server error': 'Máy chủ gặp lỗi. Vui lòng thử lại.',
  'The code is incorrect. Check the latest Sanser email.':
      'Mã không đúng. Hãy xem email Sanser mới nhất.',
  'The host computer is offline. Ask the host to bring it online.':
      'Máy host đang ngoại tuyến. Nhờ người dùng máy đó bật lại.',
  'the host computer is offline': 'Máy host đang ngoại tuyến.',
  'Your friend\'s computer is offline.': 'Máy của bạn bè đang ngoại tuyến.',
  'Your friend\'s computer needs a newer Sanser version.':
      'Máy của bạn bè cần cập nhật Sanser.',
  'Your friend\'s computer is busy with another session. Try again when it is free.':
      'Máy của bạn bè đang có phiên khác. Hãy thử lại khi máy rảnh.',
  'This computer already has an active session.':
      'Máy này đang có một phiên khác.',
  'the session is no longer active': 'Phiên này đã kết thúc.',
  'one of the devices already has an active session':
      'Một trong hai máy đang có phiên khác.',
  'one of the session devices changed while the request was being created':
      'Một trong hai máy vừa thay đổi. Vui lòng thử lại.',
  'this computer changed while the request was being created':
      'Máy này vừa thay đổi. Vui lòng thử lại.',
  'Cross-platform sessions currently require H.264 or Auto':
      'Kết nối giữa Mac và Windows cần codec H.264 hoặc Tự động.',
  'View-only sessions require Sanser 2.1.22 or newer on both computers':
      'Chế độ chỉ xem cần Sanser 2.1.22 trở lên trên cả hai máy.',
  'Install the bidirectional Sanser engines on both computers':
      'Hãy cập nhật Sanser trên cả hai máy.',
  'both session devices must support the native transport':
      'Cả hai máy cần cập nhật Sanser để kết nối.',
  'native session credential has expired; announce readiness again':
      'Khoá phiên đã hết hạn. Đang kết nối lại…',
  'session state changed concurrently': 'Phiên vừa thay đổi. Vui lòng thử lại.',
  'session state changed before native readiness was recorded':
      'Phiên vừa thay đổi. Vui lòng thử lại.',
  'only a pending session can be accepted':
      'Yêu cầu này không còn chờ chấp nhận.',
  'only a pending session can be rejected':
      'Yêu cầu này không còn chờ trả lời.',
  'relay requires an accepted session':
      'Phiên chưa được chấp nhận nên chưa dùng relay được.',
  'sharing generation is no longer active':
      'Phiên chia sẻ màn hình đã kết thúc.',
  'sharing group has stopped': 'Phiên chia sẻ màn hình đã dừng.',
  'sharing group is full (maximum 3 viewers)':
      'Phiên chia sẻ đã đủ người (tối đa 3 người xem).',
  'invitation is no longer pending': 'Lời mời này không còn hiệu lực.',
  'invitation belongs to another viewer': 'Lời mời này dành cho máy khác.',
  'email address is invalid': 'Địa chỉ email không hợp lệ.',
  'an account with this email already exists': 'Email này đã có tài khoản.',
  'password must be 10–128 characters and contain upper-case, lower-case, and numeric characters':
      'Mật khẩu cần 10–128 ký tự, có chữ hoa, chữ thường và chữ số.',
  'newPassword must differ from currentPassword':
      'Mật khẩu mới phải khác mật khẩu hiện tại.',
  'Wait a minute before asking for another code. After five codes, sign in again.':
      'Hãy đợi một phút rồi xin mã mới. Sau năm lần, hãy đăng nhập lại.',
  'enter the 8-character friend code': 'Nhập mã bạn bè gồm 8 ký tự.',
  'no account uses this friend code':
      'Không có tài khoản nào dùng mã bạn bè này.',
  'this is your own friend code': 'Đây là mã bạn bè của chính bạn.',
  'you are already friends': 'Hai bạn đã là bạn bè.',
  'your request is waiting for an answer': 'Lời mời của bạn đang chờ trả lời.',
  'a request between you was just created; refresh the list':
      'Vừa có lời mời giữa hai bạn. Hãy làm mới danh sách.',
  'only a computer that can be connected to can be shared':
      'Chỉ chia sẻ được máy có thể nhận kết nối.',
  'disconnect active sessions before deleting this device':
      'Hãy ngắt các phiên đang chạy trước khi xoá máy này.',
  'this computer is taking an exam; it can be deleted after the exam ends':
      'Máy này đang trong bài thi; xoá được sau khi thi xong.',
  'enter the 6-character exam code': 'Nhập mã bài thi gồm 6 ký tự.',
  'no open exam uses this code': 'Không có bài thi nào đang mở dùng mã này.',
  'this exam has ended': 'Bài thi này đã kết thúc.',
  'the unlock code is not right': 'Mã mở khoá không đúng.',
  'this computer is already taking another exam':
      'Máy này đang làm một bài thi khác.',
  'end an open exam before starting another':
      'Hãy kết thúc bài thi đang mở trước khi tạo bài mới.',
  'The host computer needs a newer Sanser version for guest access.':
      'Máy host cần cập nhật Sanser để khách truy cập.',
  'This request is from a guest. Update Sanser on this computer to review and accept it.':
      'Yêu cầu này đến từ khách. Hãy cập nhật Sanser trên máy này để xem và chấp nhận.',
};

const Map<String, String> _byCode = {
  'unauthorized': 'Vui lòng đăng nhập lại.',
  'forbidden': 'Bạn không có quyền làm việc này.',
  'not_found': 'Không tìm thấy. Máy hoặc phiên có thể đã bị xoá.',
  'rate_limited': 'Bạn thao tác hơi nhanh. Vui lòng thử lại sau ít phút.',
  'payload_too_large': 'Dữ liệu gửi lên quá lớn.',
  'unavailable': 'Máy chủ đang tạm bận. Vui lòng thử lại.',
  'internal_error': 'Máy chủ gặp lỗi. Vui lòng thử lại.',
  'conflict': 'Trạng thái vừa thay đổi. Vui lòng thử lại.',
  'validation_error': 'Thông tin gửi lên không hợp lệ.',
};

final RegExp _offline = RegExp(r'^device \S+ is offline$');
final RegExp _codec = RegExp(r'^both devices must support (\w+)$');
final RegExp _vietnamese = RegExp(r'[À-ỹĐđ]');

/// A Vietnamese message for a server error.
String vietnameseServerError(String message, String? code, int status) {
  final text = message.trim();
  final exact = _exact[text];
  if (exact != null) return exact;
  if (_offline.hasMatch(text)) return 'Máy kia đang ngoại tuyến.';
  final codec = _codec.firstMatch(text);
  if (codec != null) {
    return 'Cả hai máy cần hỗ trợ ${codec.group(1)!.toUpperCase()}.';
  }
  if (text.startsWith('native readiness requires') ||
      text.startsWith('native credentials require')) {
    return 'Phiên chưa sẵn sàng. Vui lòng thử lại.';
  }
  // Already Vietnamese (a newer server, or a message from this app).
  if (text.isNotEmpty && _vietnamese.hasMatch(text)) return text;
  return _byCode[code] ?? 'Yêu cầu không thành công ($status).';
}

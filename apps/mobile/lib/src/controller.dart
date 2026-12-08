import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'api.dart';
import 'session_quality.dart';
import 'native_engine.dart';
import 'preferences.dart';
import 'direct_connection.dart';
import 'chat.dart';

enum SessionPhase {
  idle,
  approval,
  connecting,
  reconnecting,
  streaming,
  failed,
}

/// Plain words for a native stop ("Engine native đã dừng (N)."). Returns the
/// text and whether the computer simply ended the session (not an error).
(String, bool) stopMessage(String? raw, {required bool sharing}) {
  final reason = RegExp(r'\((\d)\)').firstMatch(raw ?? '')?.group(1);
  return switch (reason) {
    '1' => (
      sharing
          ? 'Máy tính đã dừng chia sẻ màn hình.'
          : 'Máy tính đã kết thúc phiên điều khiển.',
      true,
    ),
    '2' => (
      'Mất kết nối với máy tính: không còn nhận được hình. Kiểm tra mạng rồi kết nối lại.',
      false,
    ),
    '3' ||
    '4' => ('Kết nối chập chờn nên phiên đã dừng. Hãy kết nối lại.', false),
    '5' => ('Mạng trên điện thoại bị lỗi. Hãy kết nối lại.', false),
    _ => (raw ?? 'Luồng từ xa đã kết thúc.', false),
  };
}

class _MobileRouteChanged implements Exception {
  const _MobileRouteChanged();
}

class MobileController extends ChangeNotifier {
  final SanserApi api;
  final NativeEngine engine;
  Json? account;
  Json? active;
  Json capabilities = {};
  List<Json> devices = [];
  List<Json> sharing = [];

  /// Screen-sharing invitations announced once each (by member id).
  final Set<String> _announcedInvitations = {};

  /// Bumped when a new invitation arrives, so the UI can alert once.
  int invitationSignal = 0;
  String? newInvitationHost;
  String deviceId = '';

  /// Friends: the overview (code and friends) and each friend's computers.
  Json? friends;
  Map<String, List<Json>> friendComputers = {};

  /// Set while this phone is on a friend's computer: the session runs with
  /// a token scoped to it and the temporary device the server made for it.
  ({String token, String deviceId, String hostName})? friendSession;
  String get _sessionDeviceId => friendSession?.deviceId ?? deviceId;
  Future<Json> _sessionRequest(
    String path, {
    String method = 'GET',
    Json? body,
  }) => api.request(
    path,
    method: method,
    body: body,
    bearer: friendSession?.token,
  );
  Future<String> _sessionToken() async =>
      friendSession?.token ?? await api.accessToken();
  String? error;

  /// A normal ending (for example the computer stopped sharing), shown
  /// without the error styling until the next connection or dismissal.
  String? notice;

  /// Set while the emailed sign-in or sign-up code is awaited.
  EmailCodeRequired? emailCode;

  /// A short status after a new code was sent.
  String? emailNotice;

  /// Forgot password: the code, once the server has confirmed it. The new
  /// password is asked for only then.
  String? resetCode;
  bool busy = false;
  bool sound = true;
  bool voiceJoined = false, microphone = false, deafened = false;

  /// In-session chat (memory only, cleared when the session ends).
  final SessionChat chat = SessionChat();
  int unreadChat = 0;
  bool chatOpen = false;

  /// The newest message from someone else, shown briefly over the picture
  /// while the chat is closed. Tapping it opens the chat.
  ChatMessage? chatPreview;
  Timer? _previewTimer;
  static const chatPreviewDuration = Duration(seconds: 6);

  /// Group voice is offered in multi-viewer sharing sessions.
  bool get voiceAvailable =>
      phase == SessionPhase.streaming &&
      active?['sharingId'] != null &&
      capabilities['voice'] == true;

  /// The platform is showing the picture in a floating window.
  bool pictureInPicture = false;
  bool get chatAvailable =>
      phase == SessionPhase.streaming && telemetry['collab'] == true;
  String get chatName {
    final name = account?['displayName'];
    return name is String && name.trim().isNotEmpty ? name : 'Sanser $platform';
  }

  bool _background = false, _resumePending = false, _backgroundRecovery = false;
  bool _notificationsAsked = false, _pipArmed = false;
  int _pipWidth = 0, _pipHeight = 0;
  DateTime? _foregroundAt;
  Timer? _backgroundLimit;
  SessionPhase phase = SessionPhase.idle;
  Json telemetry = {};
  Json networkDetails = {};
  String get networkLabel => switch (networkDetails['networkKind']) {
    'wifi' => 'Wi‑Fi',
    'cellular' => 'Di động',
    'mixed' => 'Wi‑Fi/Di động',
    'ethernet' => 'Ethernet',
    'offline' => 'Mất mạng',
    _ => '',
  };
  final Stopwatch _diagnosticClock = Stopwatch()..start();
  final List<Json> _diagnosticSamples = [];
  final SessionQualityTracker _quality = SessionQualityTracker();
  int? _lastVideoFrames, _lastVideoAt;
  Json _lastMediaCounters = {};
  Json diagnosticReport() => {
    'schemaVersion': 1,
    'version': mobileVersion,
    'platform': platform,
    'transport': selectedTransport,
    'videoBitrateMbps': preferences.videoBitrateMbps,
    'ultraLowLatency': preferences.ultraLowLatency,
    'direct': Map<String, dynamic>.from(connectionDiagnostics),
    'network': Map<String, dynamic>.from(networkDetails),
    'samples': List<Json>.from(_diagnosticSamples),
    'recovery': {'networkChanges': _pathRevision, 'attempts': recoveryAttempts},
  };
  MobilePreferences preferences = const MobilePreferences();
  Future<void> _preferenceWrites = Future.value();
  Future<void>? _disconnecting;
  DirectConnection? _direct;
  String selectedTransport = 'relay';
  String? routeNotice;
  Json connectionDiagnostics = {};
  bool _disposed = false;
  Timer? _timer;
  StreamSubscription<Json>? _events;
  bool _refreshing = false;
  int _generation = 0;
  int get engineAttempt => _engineAttempt;
  int mediaRevision = 0, recoveryAttempts = 0;
  int _engineAttempt = 0,
      _pathRevision = 0,
      _networkRevision = 0,
      _recoveryEpisode = 0;
  bool _acceptNative = true, _networkAvailable = true, _foreground = true;
  bool _recovering = false, _recoveryRunning = false, _retryAfterRun = false;
  Timer? _recoveryTimer, _recoveryDeadline;
  bool get recovering => _recovering;
  String get recoveryStatus => !_networkAvailable
      ? 'Mất mạng · đang chờ Wi-Fi hoặc dữ liệu di động…'
      : _backgroundRecovery
      ? 'Đang kết nối lại sau khi quay lại Sanser ($recoveryAttempts/2)…'
      : 'Mạng đã thay đổi · đang xác minh lại kết nối ($recoveryAttempts/2)…';
  MobileController(this.api, this.engine);
  String get platform =>
      defaultTargetPlatform == TargetPlatform.iOS ? 'iOS' : 'Android';
  Future<void> initialize() async {
    try {
      final raw = await api.secrets.read('mobile.preferences');
      if (raw != null) {
        preferences = MobilePreferences.fromJson(
          Map<String, dynamic>.from(jsonDecode(raw) as Map),
        );
      }
    } catch (_) {
      /* Invalid/old preferences fall back to safe defaults. */
    }
    _syncSmoothVideo();
    try {
      capabilities = await engine.capabilities();
      _events = engine.updates.listen(
        _nativeEvent,
        onError: (Object e) {
          error = 'Mất kết nối engine native.';
          phase = SessionPhase.failed;
          unawaited(disconnect(keepError: true));
        },
      );
    } on MissingPluginException {
      capabilities = {'available': false};
    }
    await api.loadServer(
      const String.fromEnvironment(
        'SANSER_SERVER_URL',
        defaultValue: 'https://sanser.onrender.com',
      ),
    );
    try {
      if (await api.restore()) await _signedIn();
    } catch (e) {
      error = e.toString();
    }
    notifyListeners();
  }

  Future<void> login(
    String email,
    String password,
    String server, {
    bool register = false,
  }) async {
    busy = true;
    error = null;
    emailCode = null;
    emailNotice = null;
    notifyListeners();
    try {
      api.useServer(server);
      await api.login(
        email,
        password,
        deviceName: 'Sanser $platform',
        platform: platform,
        register: register,
      );
      await _signedIn();
    } on EmailCodeRequired catch (challenge) {
      emailCode = challenge;
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Finishes sign-in or sign-up with the 6-digit code from the email.
  Future<void> verifyEmailCode(String code) async {
    final challenge = emailCode;
    if (challenge == null || busy) return;
    busy = true;
    error = null;
    emailNotice = null;
    notifyListeners();
    try {
      await api.verifyEmailCode(challenge.challengeToken, code);
      emailCode = null;
      await _signedIn();
    } on ApiFailure catch (failure) {
      if (failure.status == 401) {
        // Expired, used or tried too often: start the sign-in again.
        emailCode = null;
        error = 'Mã đã hết hạn. Vui lòng đăng nhập lại.';
      } else if (failure.status == 409) {
        emailCode = null;
        error = 'Email này đã có tài khoản. Hãy đăng nhập.';
      } else if (failure.status == 422) {
        error = 'Mã không đúng. Hãy xem email Sanser mới nhất.';
      } else {
        error = failure.message;
      }
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Forgot password: emails a reset code to the address, if it has an account.
  Future<void> forgotPassword(String email, String server) async {
    busy = true;
    error = null;
    emailCode = null;
    emailNotice = null;
    notifyListeners();
    try {
      api.useServer(server);
      emailCode = await api.forgotPassword(
        email,
        deviceName: 'Sanser $platform',
        platform: platform,
      );
    } on ApiFailure catch (failure) {
      error = failure.status == 503
          ? 'Máy chủ chưa bật gửi email nên chưa đặt lại mật khẩu được.'
          : failure.status == 429
          ? 'Bạn đã xin quá nhiều mã. Hãy thử lại sau.'
          : failure.message;
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Forgot password, step 1: checks the emailed code.
  Future<void> checkResetCode(String code) async {
    final challenge = emailCode;
    if (challenge == null || !challenge.reset || busy) return;
    busy = true;
    error = null;
    emailNotice = null;
    notifyListeners();
    try {
      await api.checkResetCode(challenge.challengeToken, code);
      if (emailCode == challenge) {
        resetCode = code.replaceAll(RegExp(r'[\s-]'), '');
      }
    } on ApiFailure catch (failure) {
      if (failure.status == 401) {
        emailCode = null;
        error = 'Mã đã hết hạn. Hãy xin mã đặt lại mới.';
      } else if (failure.status == 422) {
        error = 'Mã không đúng. Hãy xem email Sanser mới nhất.';
      } else {
        error = failure.message;
      }
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Forgot password: go back and type the code again.
  void enterAnotherResetCode() {
    resetCode = null;
    error = null;
    notifyListeners();
  }

  /// Forgot password, step 2: sets the new password with the checked code,
  /// then signs in here.
  Future<void> resetPassword(String newPassword) async {
    final challenge = emailCode;
    final code = resetCode;
    if (challenge == null || !challenge.reset || code == null || busy) return;
    busy = true;
    error = null;
    emailNotice = null;
    notifyListeners();
    try {
      await api.resetPassword(challenge.challengeToken, code, newPassword);
      emailCode = null;
      resetCode = null;
      await _signedIn();
    } on ApiFailure catch (failure) {
      if (failure.status == 401) {
        emailCode = null;
        resetCode = null;
        error = 'Mã đã hết hạn. Hãy xin mã đặt lại mới.';
      } else if (failure.status == 422 &&
          (failure.serverMessage ?? failure.message).contains('password')) {
        error = 'Mật khẩu cần 10–128 ký tự, có chữ hoa, chữ thường và số.';
      } else if (failure.status == 422) {
        resetCode = null;
        error = 'Mã không đúng. Hãy xem email Sanser mới nhất.';
      } else {
        error = failure.message;
      }
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Emails a new code (the server allows one a minute, five in all).
  Future<void> resendEmailCode() async {
    final challenge = emailCode;
    if (challenge == null || busy) return;
    error = null;
    emailNotice = null;
    try {
      await api.resendEmailCode(challenge.challengeToken);
      resetCode = null;
      emailNotice = 'Đã gửi mã mới. Các mã trước không còn dùng được.';
    } on ApiFailure catch (failure) {
      error = failure.status == 409
          ? 'Hãy chờ một phút trước khi xin mã mới. Sau năm mã, hãy đăng nhập lại.'
          : failure.message;
    }
    notifyListeners();
  }

  void cancelEmailCode() {
    emailCode = null;
    resetCode = null;
    emailNotice = null;
    error = null;
    notifyListeners();
  }

  Future<void> _signedIn() async {
    final signedInAccount = await api.request('/api/v2/account');
    if (capabilities['available'] == true) {
      deviceId = await api.registerClientDevice(
        {
          'computerId': await api.identity('computer'),
          'deviceRole': 'client',
          'crossPlatform': true,
          'name': 'Sanser $platform',
          'platform': platform,
          'osVersion': platform,
          'gpu': 'Native H.264 decoder',
          'version': mobileVersion,
          'protocolVersion': 2,
          'codecs': ['h264'],
          'nativeTransport': true,
          'webRtc': false,
          'audio': true,
          'gamepad': false,
        },
        accountId:
            (signedInAccount['id'] ?? signedInAccount['email']) as String? ??
            '',
      );
    }
    account = signedInAccount;
    await refresh();
    _timer?.cancel();
    _timer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(refresh()),
    );
  }

  /// Invitations for this phone that still wait for an answer.
  List<(Json, Json)> get pendingInvitations => [
    for (final group in sharing)
      if (group['state'] != 'stopped')
        for (final member
            in (group['members'] as List? ?? []).whereType<Json>())
          if (member['viewerDeviceId'] == deviceId &&
              member['state'] == 'invited')
            (group, member),
  ];

  void _announceInvitations() {
    String? host;
    for (final (group, member) in pendingInvitations) {
      final id = member['id'] as String? ?? '';
      if (id.isEmpty || !_announcedInvitations.add(id)) continue;
      host = group['hostName'] as String? ?? 'Một máy tính';
    }
    if (host == null) return;
    newInvitationHost = host;
    invitationSignal++;
    if (preferences.haptics) {
      unawaited(HapticFeedback.mediumImpact().catchError((Object _) {}));
    }
  }

  Future<void> refresh() async {
    if (account == null || _refreshing) return;
    _refreshing = true;
    final generation = _generation;
    try {
      final all = await api.list('/api/v2/devices');
      final groups = await api.list('/api/v2/sharing');
      if (generation != _generation) return;
      devices = all
          .where((d) => d['deviceRole'] == 'host' && d['id'] != deviceId)
          .toList();
      sharing = groups;
      _announceInvitations();
      if (capabilities['available'] == true) {
        await api.request(
          '/api/v2/devices/heartbeat',
          method: 'POST',
          body: {
            'deviceId': deviceId,
            'streaming': phase == SessionPhase.streaming,
          },
        );
      }
      final scope = friendSession;
      if (scope != null) {
        // The friend's temporary device must look online to be accepted.
        await _sessionRequest(
          '/api/v2/devices/heartbeat',
          method: 'POST',
          body: {
            'deviceId': scope.deviceId,
            'streaming': phase == SessionPhase.streaming,
          },
        ).catchError((Object _) => <String, dynamic>{});
      }
      if (active != null && phase == SessionPhase.approval) {
        Json session;
        try {
          session = await _sessionRequest('/api/v2/sessions/${active!['id']}');
        } on ApiFailure catch (failure) {
          // A friend's token ends with the session (declined or expired).
          if (scope == null || ![401, 403, 404].contains(failure.status)) {
            rethrow;
          }
          error = 'Máy tính đã từ chối hoặc phiên đã kết thúc.';
          await disconnect(keepError: true);
          return;
        }
        if (generation != _generation) return;
        active = {...active!, ...session};
        if ((session['status'] ?? session['state']) == 'accepted') {
          await _start(active!, generation);
        } else if ([
          'rejected',
          'expired',
          'disconnected',
          'closed',
          'failed',
        ].contains(session['status'] ?? session['state'])) {
          error = 'Máy tính đã từ chối hoặc phiên đã kết thúc.';
          await disconnect(keepError: true);
        }
      }
    } catch (e) {
      if (generation == _generation) error = e.toString();
    } finally {
      _refreshing = false;
      notifyListeners();
    }
  }

  Future<void> connect(Json device, {bool viewOnly = false}) async {
    if (active != null || busy) return;
    if (capabilities['available'] != true) {
      error = 'Engine mobile chưa sẵn sàng trong bản build này.';
      notifyListeners();
      return;
    }
    if (preferences.networkMode == 'direct' && capabilities['direct'] != true) {
      error =
          'Bản build này chưa có Direct. Cập nhật ứng dụng hoặc chọn Relay.';
      notifyListeners();
      return;
    }
    final generation = ++_generation;
    busy = true;
    error = null;
    notice = null;
    sound = preferences.soundOnConnect;
    notifyListeners();
    try {
      final result = await api.request(
        '/api/v2/sessions',
        method: 'POST',
        body: {
          'hostDeviceId': device['id'],
          'requesterDeviceId': deviceId,
          'networkMode': capabilities['direct'] == true
              ? preferences.networkMode
              : 'relay',
          'qualityProfile': 'balanced',
          'requestedCodec': 'h264',
          'accessMode': viewOnly ? 'view-only' : 'control',
        },
      );
      if (generation != _generation) {
        await api.request(
          '/api/v2/sessions/${result['id']}/disconnect',
          method: 'POST',
        );
        return;
      }
      active = result;
      phase = SessionPhase.approval;
      if ((result['status'] ?? result['state']) == 'accepted') {
        await _start(result, generation);
      }
    } catch (e) {
      if (generation == _generation) {
        error = e.toString();
        await disconnect(keepError: true);
      }
    } finally {
      if (generation == _generation) busy = false;
      notifyListeners();
    }
  }

  Future<void> _start(Json session, int generation, {int? pathRevision}) async {
    bool current() {
      if (_disposed || generation != _generation) return false;
      if (pathRevision != null && pathRevision != _pathRevision) {
        throw const _MobileRouteChanged();
      }
      return true;
    }

    try {
      if (pathRevision == null) {
        _diagnosticSamples.clear();
        _diagnosticClock.reset();
        _quality.reset();
      }
      _lastVideoAt = null;
      _lastVideoFrames = null;
      _lastMediaCounters = {};
      phase = pathRevision == null
          ? SessionPhase.connecting
          : SessionPhase.reconnecting;
      notifyListeners();
      final id = session['id'];
      final ready = await _sessionRequest(
        '/api/v2/sessions/$id/native-ready',
        method: 'POST',
        body: {'deviceId': _sessionDeviceId},
      );
      if (!current()) return;
      active = {...session, ...ready};
      final credentials = await _sessionRequest(
        '/api/v2/sessions/$id/credentials?deviceId=$_sessionDeviceId',
      );
      if (!current()) return;
      if (credentials['wireProtocol'] != 'snv2') {
        throw const ApiFailure(
          0,
          'Máy tính cần hỗ trợ giao thức SNV2 để kết nối mobile.',
        );
      }
      final accessToken = await _sessionToken();
      if (!current()) return;
      final mode =
          session['networkMode'] as String? ??
          (capabilities['direct'] == true ? preferences.networkMode : 'relay');
      Json route = {'transport': 'relay'};
      routeNotice = null;
      connectionDiagnostics = {};
      if (mode != 'relay') {
        if (capabilities['direct'] != true) {
          if (mode == 'direct') {
            throw const ApiFailure(0, 'Bản build này chưa hỗ trợ Direct.');
          }
        } else {
          final direct = DirectConnection(engine);
          _direct = direct;
          try {
            route = await direct.connect(
              api: api,
              sessionId: id as String,
              deviceId: _sessionDeviceId,
              peerDeviceId: credentials['peerDeviceId'] as String,
              sessionToken: credentials['sessionToken'] as String,
              accessToken: accessToken,
              readyAt: active?['requesterReadyAt'],
            );
            connectionDiagnostics = direct.diagnostics;
          } catch (_) {
            connectionDiagnostics = direct.diagnostics;
            final reason = direct.failureReason;
            await direct.cancel();
            if (!current()) return;
            _direct = null;
            if (mode == 'direct') {
              throw ApiFailure(0, 'Không thiết lập được Direct. $reason');
            }
            routeNotice = 'Đã chuyển sang Relay. $reason';
          }
        }
      }
      if (!current()) return;
      selectedTransport = route['transport'] as String;
      notifyListeners();
      _acceptNative = true;
      final attempt = ++_engineAttempt;
      await engine.connect({
        'engineAttempt': attempt,
        'serverUrl': api.base.toString(),
        'sessionId': id,
        'deviceId': _sessionDeviceId,
        'peerDeviceId': credentials['peerDeviceId'],
        'accessToken': accessToken,
        'sessionToken': credentials['sessionToken'],
        'inputEnabled': credentials['accessMode'] != 'view-only',
        'sharingId': session['sharingId'],
        'viewerId': session['sharingViewerId'] ?? '',
        'audioMuted': !sound,
        'videoBitrateMbps': preferences.videoBitrateMbps,
        'baselineRttMs': (route['probe'] as Map?)?['medianMs'] ?? 0.0,
        'ultraLowLatency': preferences.ultraLowLatency,
        'transport': selectedTransport,
        'endpoint': route['endpoint'],
        'localPort': route['localPort'] ?? 0,
      });
      current();
    } catch (e) {
      if (pathRevision != null) rethrow;
      if (generation == _generation) {
        error = e.toString();
        await disconnect(keepError: true);
      }
    }
  }

  /// Friend code, friends and the computers each friend shares with you.
  Future<void> loadFriends() async {
    if (account == null) return;
    final generation = _generation;
    try {
      final overview = await api.request('/api/v2/friends');
      final list = (overview['friends'] as List? ?? []).whereType<Json>();
      final computers = <String, List<Json>>{};
      for (final friend in list) {
        if (friend['state'] != 'accepted') continue;
        final id = friend['id'] as String;
        computers[id] = await api
            .list('/api/v2/friends/${Uri.encodeComponent(id)}/computers')
            .catchError((Object _) => <Json>[]);
      }
      if (generation != _generation && active != null) return;
      friends = overview;
      friendComputers = computers;
    } catch (e) {
      error = e.toString();
    }
    notifyListeners();
  }

  /// Friend requests waiting for this account's answer.
  int get incomingFriendRequests => (friends?['friends'] as List? ?? [])
      .whereType<Json>()
      .where((friend) => friend['state'] == 'incoming')
      .length;

  Future<bool> _friendAction(Future<Object?> Function() action) async {
    if (busy) return false;
    busy = true;
    error = null;
    notifyListeners();
    try {
      await action();
      busy = false;
      await loadFriends();
      return true;
    } catch (e) {
      error = e.toString();
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Sends a request with a friend code, or answers theirs.
  Future<bool> addFriend(String code) => _friendAction(() async {
    final friend = await api.request(
      '/api/v2/friends',
      method: 'POST',
      body: {'code': code.trim()},
    );
    notice = friend['state'] == 'accepted'
        ? 'Bạn và ${friend['name']} đã là bạn bè.'
        : 'Đã gửi lời mời tới ${friend['name']}. Người đó cần chấp nhận.';
    return friend;
  });

  Future<bool> acceptFriend(String id) => _friendAction(
    () => api.request(
      '/api/v2/friends/${Uri.encodeComponent(id)}/accept',
      method: 'POST',
    ),
  );

  /// Declines, cancels or ends a friendship.
  Future<bool> removeFriend(String id) => _friendAction(
    () => api.request(
      '/api/v2/friends/${Uri.encodeComponent(id)}',
      method: 'DELETE',
    ),
  );

  Future<bool> newFriendCode() =>
      _friendAction(() => api.request('/api/v2/friends/code', method: 'POST'));

  /// `level`: `none`, `view` or `control`.
  Future<bool> setFriendAccess(String id, String hostDeviceId, String level) =>
      _friendAction(
        () => api.request(
          '/api/v2/friends/${Uri.encodeComponent(id)}/access',
          method: 'PUT',
          body: {
            'hostDeviceId': hostDeviceId,
            'shared': level != 'none',
            'allowControl': level == 'control',
          },
        ),
      );

  /// What `friend` may do on one of your computers.
  static String shareLevel(Json friend, String hostDeviceId) {
    for (final share in (friend['shared'] as List? ?? []).whereType<Json>()) {
      if (share['hostDeviceId'] == hostDeviceId) {
        return share['allowControl'] == true ? 'control' : 'view';
      }
    }
    return 'none';
  }

  /// Asks to connect to a computer a friend shares. The owner still accepts.
  Future<void> connectFriend(Json computer) async {
    if (active != null || busy) return;
    if (capabilities['available'] != true || deviceId.isEmpty) {
      error = 'Engine mobile chưa sẵn sàng trong bản build này.';
      notifyListeners();
      return;
    }
    final generation = ++_generation;
    busy = true;
    error = null;
    notice = null;
    sound = preferences.soundOnConnect;
    notifyListeners();
    try {
      final result = await api.request(
        '/api/v2/friends/connect',
        method: 'POST',
        body: {
          'hostDeviceId': computer['id'],
          'requesterDeviceId': deviceId,
          'networkMode': capabilities['direct'] == true
              ? preferences.networkMode
              : 'relay',
        },
      );
      final token = result['accessToken'];
      final temporary = result['deviceId'];
      final session = result['session'];
      if (token is! String || temporary is! String || session is! Json) {
        throw const ApiFailure(0, 'Máy chủ trả dữ liệu kết nối không hợp lệ.');
      }
      friendSession = (
        token: token,
        deviceId: temporary,
        hostName: result['hostName'] as String? ?? '',
      );
      active = session;
      if (generation != _generation) {
        await disconnect();
        return;
      }
      phase = SessionPhase.approval;
    } catch (e) {
      if (generation == _generation) {
        error = e.toString();
        if (friendSession != null) await disconnect(keepError: true);
      }
    } finally {
      if (generation == _generation) busy = false;
      notifyListeners();
    }
  }

  Future<void> respond(Json group, Json member, bool accept) async {
    if (active != null || busy) return;
    final generation = ++_generation;
    busy = true;
    error = null;
    notifyListeners();
    try {
      final updated = await api.request(
        '/api/v2/sharing/${group['id']}/members/${member['id']}/respond',
        method: 'POST',
        body: {'viewerDeviceId': deviceId, 'accept': accept},
      );
      if (generation != _generation) return;
      if (accept) {
        notice = null;
        sound = preferences.soundOnConnect;
        final members = updated['members'] as List? ?? [];
        final joined = members
            .whereType<Json>()
            .where((m) => m['id'] == member['id'])
            .first;
        final session = await api.request(
          '/api/v2/sessions/${joined['sessionId']}',
        );
        if (generation != _generation) return;
        active = {
          ...session,
          'networkMode':
              session['networkMode'] ?? group['networkMode'] ?? 'auto',
          'sharingId': group['id'],
          'sharingViewerId': member['id'],
        };
        await _start(active!, generation);
      }
      await refresh();
    } catch (e) {
      if (generation == _generation) {
        error = e.toString();
        await disconnect(keepError: true);
      }
    } finally {
      if (generation == _generation) busy = false;
      notifyListeners();
    }
  }

  void _nativeEvent(Json event) {
    if (_disposed) return;
    if (event['state'] == 'pip') {
      pictureInPicture = event['active'] == true;
      notifyListeners();
      return;
    }
    if (event['state'] == 'network') {
      _networkEvent(event);
      return;
    }
    // High-rate local controller snapshots have their own focused consumer.
    // They are not session telemetry or a reason to rebuild the workspace.
    if (event['state'] == 'controller') return;
    final current = active;
    if (current == null || event['sessionId'] != current['id']) return;
    if (!_acceptNative ||
        (capabilities['networkRecovery'] == true &&
            event['engineAttempt'] != _engineAttempt)) {
      return;
    }
    if (event['state'] == 'collab') {
      _collabEvent(event);
      return;
    }
    final frames = event['videoFrames'];
    if (frames is num) {
      // Native health is sampled independently of Flutter's event timer.
      // Repeated snapshots must not become artificial 0/120 FPS oscillations.
      final nativeTime = event['sampleTimeMs'];
      final now = nativeTime is num && nativeTime > 0
          ? nativeTime.toInt()
          : _diagnosticClock.elapsedMilliseconds;
      if (_lastVideoFrames != null &&
          _lastVideoAt != null &&
          now - _lastVideoAt! >= 250 &&
          frames >= _lastVideoFrames!) {
        event = {
          ...event,
          'videoFps':
              (frames - _lastVideoFrames!) * 1000 / (now - _lastVideoAt!),
        };
        for (final key in ['nackRequests', 'audioConcealed', 'audioLate']) {
          final current = event[key], previous = _lastMediaCounters[key];
          if (current is num && previous is num && current >= previous) {
            event['${key}PerSecond'] =
                (current - previous) * 1000 / (now - _lastVideoAt!);
          }
        }
        final shown = event['iOSPresentedFrames'];
        final previousShown = _lastMediaCounters['iOSPresentedFrames'];
        if (shown is num && previousShown is num && shown >= previousShown) {
          event['displayFps'] =
              (shown - previousShown) * 1000 / (now - _lastVideoAt!);
        }
      }
      // Dimension-only events do not advance the one-second sampling clock.
      if (_lastVideoAt == null || now - _lastVideoAt! >= 250) {
        _lastVideoFrames = frames.toInt();
        _lastVideoAt = now;
        _lastMediaCounters = Map<String, dynamic>.from(event);
      }
    }
    if (event['rttMs'] is num) {
      final sample = <String, dynamic>{
        'atMs': _diagnosticClock.elapsedMilliseconds,
      };
      for (final key in [
        'rttMs',
        'videoFps',
        'displayFps',
        'iOSDecodedFrames',
        'iOSDecodedReplaced',
        'iOSDecodeExpired',
        'iOSDecodeOverflows',
        'iOSDecodeAvgUs',
        'iOSDecodeQueueAvgUs',
        'iOSPresentWaitAvgUs',
        'iOSPresentedFrames',
        'iOSDisplayBusyTicks',
        'iOSDisplayFailures',
        'videoPackets',
        'videoFrames',
        'nackRequests',
        'lostFragments',
        'referenceDrops',
        'audioDecoded',
        'audioConcealed',
        'audioLate',
        'nackRequestsPerSecond',
        'audioConcealedPerSecond',
        'audioLatePerSecond',
      ]) {
        final value = event[key];
        if (value is num && value.isFinite) sample[key] = value;
      }
      _diagnosticSamples.add(sample);
      _quality.add(
        atMs: sample['atMs'] as int,
        rttMs: sample['rttMs'] as num?,
        fps: sample['videoFps'] as num?,
      );
      if (_diagnosticSamples.length > 120) _diagnosticSamples.removeAt(0);
    }
    telemetry = {...telemetry, ...event};
    if (event['state'] == 'dimensions') _syncPictureInPicture();
    switch (event['state']) {
      case 'frame':
        if (phase != SessionPhase.streaming && current['sharingId'] != null) {
          final readyAt = current['requesterReadyAt'];
          final seconds = readyAt is num
              ? readyAt.toInt()
              : readyAt is String
              ? DateTime.tryParse(readyAt)?.millisecondsSinceEpoch
              : null;
          if (seconds != null) {
            unawaited(
              api
                  .request(
                    '/api/v2/sessions/${current['id']}/native-started',
                    method: 'POST',
                    body: {
                      'deviceId': deviceId,
                      'requesterReadyAt': seconds > 10000000000
                          ? seconds ~/ 1000
                          : seconds,
                    },
                  )
                  .catchError((Object _) => <String, dynamic>{}),
            );
          }
        }
        if (phase != SessionPhase.streaming) {
          _askNotifications();
          _syncKeepAlive();
        }
        phase = SessionPhase.streaming;
        if (_recovering) {
          _recovering = false;
          busy = false;
          _retryAfterRun = false;
          _recoveryTimer?.cancel();
          _recoveryDeadline?.cancel();
          routeNotice = _backgroundRecovery
              ? 'Đã kết nối lại sau khi quay lại Sanser.'
              : routeNotice == null
              ? 'Đã khôi phục kết nối trên mạng hiện tại.'
              : 'Đã khôi phục kết nối. $routeNotice';
          _backgroundRecovery = false;
        }
      case 'stopped':
        if (_recovering) {
          _acceptNative = false;
          phase = SessionPhase.reconnecting;
          _scheduleRecovery();
          break;
        }
        // The host or network dropped the session while Sanser was in the
        // background (or the OS paused it): reconnect instead of ending.
        final foregroundAt = _foregroundAt;
        if (preferences.backgroundMinutes > 0 &&
            phase == SessionPhase.streaming &&
            (_background ||
                (foregroundAt != null &&
                    DateTime.now().difference(foregroundAt) <
                        const Duration(seconds: 30)))) {
          _acceptNative = false;
          if (_background) {
            _resumePending = true;
            phase = SessionPhase.reconnecting;
            telemetry = {};
            _notify(
              'Sanser mất kết nối',
              'Mở Sanser để kết nối lại với máy tính.',
            );
          } else {
            _resumeFromBackground();
          }
          break;
        }
        final (text, ended) = stopMessage(
          event['message'] as String?,
          sharing: active?['sharingId'] != null,
        );
        if (ended) {
          notice = text;
          unawaited(disconnect());
        } else {
          phase = SessionPhase.failed;
          error = text;
          unawaited(disconnect(keepError: true));
        }
    }
    _syncPictureInPicture();
    notifyListeners();
  }

  void _collabEvent(Json event) {
    final payload = event['payload'];
    if (payload is! String) return;
    final message = chat.receive(payload);
    if (message == null) return;
    if (!chatOpen || _background) unreadChat++;
    if (_background) _notify(message.name, message.text);
    if (!chatOpen && !_background) {
      chatPreview = message;
      _previewTimer?.cancel();
      _previewTimer = Timer(chatPreviewDuration, dismissChatPreview);
    }
    notifyListeners();
  }

  /// Sends one chat message. Returns false when the host has no chat yet,
  /// the text is not allowed or the native rate limit refused it.
  Future<bool> sendChat(String text) async {
    final id = active?['id'];
    if (id is! String || !chatAvailable) return false;
    final composed = chat.compose(text, chatName);
    if (composed == null) return false;
    bool sent;
    try {
      sent = await engine.collabSend(id, composed.payload);
    } catch (_) {
      sent = false;
    }
    if (!sent || _disposed || active?['id'] != id) return false;
    chat.add(composed.message);
    notifyListeners();
    return true;
  }

  void dismissNotice() {
    notice = null;
    notifyListeners();
  }

  void setChatOpen(bool open) {
    chatOpen = open;
    if (open) {
      unreadChat = 0;
      _previewTimer?.cancel();
      chatPreview = null;
    }
    notifyListeners();
  }

  void dismissChatPreview() {
    _previewTimer?.cancel();
    if (chatPreview == null || _disposed) return;
    chatPreview = null;
    notifyListeners();
  }

  void _notify(String title, String body) {
    if (!preferences.notifications || !_background) return;
    unawaited(engine.notify(title, body).catchError((Object _) {}));
  }

  void _askNotifications() {
    if (_notificationsAsked ||
        !preferences.notifications ||
        preferences.backgroundMinutes <= 0) {
      return;
    }
    _notificationsAsked = true;
    unawaited(
      engine.requestNotifications().then((_) {}).catchError((Object _) {}),
    );
  }

  /// Tells the platform whether this session may continue in the background
  /// (Android starts its ongoing-notification service while still visible).
  void _syncKeepAlive() {
    if (active == null || _background) return;
    unawaited(
      engine
          .background(
            background: false,
            keepAlive: preferences.backgroundMinutes > 0,
          )
          .catchError((Object _) {}),
    );
  }

  void _syncSmoothVideo() {
    unawaited(
      engine.smoothVideo(preferences.smoothVideo).catchError((Object _) {}),
    );
  }

  void _syncPictureInPicture({bool force = false}) {
    final want =
        preferences.pictureInPicture &&
        active != null &&
        phase == SessionPhase.streaming;
    final w = telemetry['videoWidth'], h = telemetry['videoHeight'];
    final width = w is num ? w.toInt() : 0, height = h is num ? h.toInt() : 0;
    if (!force &&
        want == _pipArmed &&
        (!want || (width == _pipWidth && height == _pipHeight))) {
      return;
    }
    _pipArmed = want;
    _pipWidth = width;
    _pipHeight = height;
    unawaited(
      engine
          .pictureInPicture(want, width: width, height: height)
          .catchError((Object _) {}),
    );
  }

  /// Sanser left the screen. Keeps the session (sound, voice and chat go on,
  /// the host stops sending video) for the chosen number of minutes.
  Future<void> backgrounded() async {
    if (_background) return;
    _background = true;
    final current = active;
    if (current == null) return;
    final minutes = preferences.backgroundMinutes;
    if (minutes <= 0) {
      await disconnect();
      return;
    }
    _backgroundLimit?.cancel();
    _backgroundLimit = Timer(Duration(minutes: minutes), () {
      if (!_background || active?['id'] != current['id']) return;
      _notify(
        'Sanser đã ngắt kết nối',
        'Phiên đã ở nền $minutes phút. Bạn có thể đổi thời gian trong Cài đặt.',
      );
      unawaited(disconnect());
    });
    try {
      await engine.background(background: true, keepAlive: true);
    } catch (_) {
      /* Older engines keep sending video; the session still continues. */
    }
  }

  Future<void> foregrounded() async {
    if (!_background) return;
    _background = false;
    _foregroundAt = DateTime.now();
    _backgroundLimit?.cancel();
    _backgroundLimit = null;
    if (active == null) return;
    try {
      await engine.background(background: false, keepAlive: true);
    } catch (_) {}
    if (_resumePending && active != null) _resumeFromBackground();
  }

  void _resumeFromBackground() {
    _resumePending = false;
    _backgroundRecovery = true;
    _pathRevision++;
    _beginRecovery();
  }

  void setForeground(bool value) {
    _foreground = value;
    if (!value) {
      _recoveryTimer?.cancel();
    } else if (_recovering) {
      _scheduleRecovery();
    }
  }

  void _networkEvent(Json event) {
    if (capabilities['networkRecovery'] != true ||
        event['networkAvailable'] is! bool) {
      return;
    }
    final revision = event['networkRevision'];
    if (revision is! int || revision <= 0) return;
    if (revision < _networkRevision) return;
    if ([
      'wifi',
      'cellular',
      'mixed',
      'ethernet',
      'offline',
      'other',
    ].contains(event['networkKind'])) {
      networkDetails = {
        'networkKind': event['networkKind'],
        for (final key in ['supportsIPv4', 'supportsIPv6'])
          if (event[key] is bool) key: event[key],
      };
    }
    if (event['networkChanged'] != true) {
      _networkRevision = revision;
      _networkAvailable = event['networkAvailable'] as bool;
      return;
    }
    if (revision <= _networkRevision) return;
    _networkRevision = revision;
    _networkAvailable = event['networkAvailable'] as bool;
    if (active == null || (!_recovering && phase != SessionPhase.streaming)) {
      return;
    }
    _pathRevision++;
    _beginRecovery();
  }

  void _beginRecovery() {
    if (!_recovering) {
      _recovering = true;
      _generation++;
      voiceJoined = false;
      microphone = false;
      deafened = false;
      recoveryAttempts = 0;
      final episode = ++_recoveryEpisode;
      // Recreate input/file UI ownership; never inherit held keys or drafts.
      mediaRevision++;
      _recoveryDeadline = Timer(const Duration(seconds: 45), () {
        if (_recovering && episode == _recoveryEpisode) _failRecovery();
      });
      unawaited(engine.resetInput().catchError((Object _) {}));
    }
    _acceptNative = false;
    phase = SessionPhase.reconnecting;
    busy = true;
    telemetry = {};
    _retryAfterRun = true;
    _recoveryTimer?.cancel();
    // A new network invalidates in-flight gather/check work as well.
    final direct = _direct;
    if (direct != null) unawaited(direct.cancel());
    if (_networkAvailable) _scheduleRecovery();
    notifyListeners();
  }

  void _scheduleRecovery() {
    if (_disposed ||
        !_recovering ||
        !_foreground ||
        !_networkAvailable ||
        active == null) {
      return;
    }
    _recoveryTimer?.cancel();
    _recoveryTimer = Timer(const Duration(milliseconds: 700), () {
      if (_recoveryRunning) {
        _retryAfterRun = true;
      } else {
        unawaited(_recover());
      }
    });
  }

  Future<void> _recover() async {
    if (_disposed ||
        !_recovering ||
        !_foreground ||
        !_networkAvailable ||
        active == null ||
        _recoveryRunning) {
      return;
    }
    if (recoveryAttempts >= 2) {
      _failRecovery();
      return;
    }
    _recoveryRunning = true;
    _retryAfterRun = false;
    final episode = _recoveryEpisode, id = active!['id'];
    final generation = ++_generation;
    bool current() =>
        !_disposed &&
        _recovering &&
        episode == _recoveryEpisode &&
        active?['id'] == id &&
        generation == _generation;
    try {
      _acceptNative = false;
      final oldDirect = _direct;
      _direct = null;
      final closingDirect = oldDirect?.cancel();
      try {
        await engine.disconnect().timeout(const Duration(seconds: 5));
        await closingDirect?.timeout(const Duration(seconds: 5));
      } catch (_) {
        if (current()) _failRecovery();
        return;
      }
      if (!current() || !_foreground || !_networkAvailable) return;
      recoveryAttempts++;
      notifyListeners();
      await _start(
        Map<String, dynamic>.from(active!),
        generation,
        pathRevision: _pathRevision,
      );
    } catch (e) {
      if (!current()) return;
      _acceptNative = false;
      if (e is ApiFailure && [401, 403, 404, 409].contains(e.status)) {
        _failRecovery();
      } else {
        _retryAfterRun = true;
      }
    } finally {
      if (episode == _recoveryEpisode) {
        _recoveryRunning = false;
        if (current() && _retryAfterRun) _scheduleRecovery();
      }
    }
  }

  void _failRecovery() {
    final old = active;
    final fresh =
        _backgroundRecovery &&
        old != null &&
        old['sharingId'] == null &&
        _foreground;
    final wasBackground = _backgroundRecovery;
    _backgroundRecovery = false;
    error = wasBackground
        ? 'Phiên cũ đã kết thúc khi Sanser ở nền. Hãy kết nối lại.'
        : 'Không khôi phục được kết nối sau khi đổi mạng. Kiểm tra mạng và kết nối lại.';
    if (!fresh) {
      unawaited(disconnect(keepError: true));
      return;
    }
    // The host already closed the old session: ask for a new one to the same
    // computer instead of sending the user back to the list.
    unawaited(() async {
      await disconnect(keepError: true);
      Json? device;
      for (final item in devices) {
        if (item['id'] == old['hostDeviceId']) device = item;
      }
      if (device == null || _disposed || active != null) return;
      error = null;
      await connect(device, viewOnly: old['accessMode'] == 'view-only');
    }());
  }

  Future<void> disconnect({bool keepError = false}) async {
    if (_disconnecting != null) return _disconnecting;
    final completion = Completer<void>();
    _disconnecting = completion.future;
    try {
      await _disconnect(keepError: keepError);
    } finally {
      _disconnecting = null;
      completion.complete();
    }
  }

  Future<void> _disconnect({required bool keepError}) async {
    _recoveryTimer?.cancel();
    _recoveryDeadline?.cancel();
    _recovering = false;
    _recoveryRunning = false;
    _retryAfterRun = false;
    _acceptNative = false;
    _recoveryEpisode++;
    final old = active;
    final scope = friendSession;
    final direct = _direct;
    _direct = null;
    if (direct != null && !direct.active) unawaited(direct.cancel());
    final generation = ++_generation;
    busy = true;
    active = null;
    phase = keepError ? SessionPhase.failed : SessionPhase.idle;
    if (!keepError) error = null;
    voiceJoined = false;
    microphone = false;
    deafened = false;
    telemetry = {};
    chat.clear();
    unreadChat = 0;
    _previewTimer?.cancel();
    chatPreview = null;
    _resumePending = false;
    _backgroundRecovery = false;
    _backgroundLimit?.cancel();
    _backgroundLimit = null;
    if (_pipArmed) _syncPictureInPicture();
    notifyListeners();
    try {
      await engine.disconnect();
    } catch (_) {
      /* server cleanup must still run */
    }
    await direct?.cancel();
    // Only sessions on this account; a friend's session belongs to theirs.
    final quality = _quality.take();
    if (old != null &&
        scope == null &&
        quality != null &&
        deviceId.isNotEmpty) {
      unawaited(
        api
            .request(
              '/api/v2/sessions/${old['id']}/quality',
              method: 'POST',
              body: {'deviceId': deviceId, ...quality},
            )
            .then((_) {}, onError: (_) {}),
      );
    }
    try {
      if (old != null) {
        await api.request(
          '/api/v2/sessions/${old['id']}/disconnect',
          method: 'POST',
          bearer: scope?.token,
        );
      }
    } on ApiFailure catch (e) {
      // A friend's token is already gone when the host ended the session.
      if (scope == null || e.status != 401) error ??= e.toString();
    } catch (e) {
      error ??= e.toString();
    }
    if (identical(friendSession, scope)) friendSession = null;
    if (generation != _generation) return;
    busy = false;
    if (!keepError) {
      phase = SessionPhase.idle;
      error = null;
    }
    notifyListeners();
  }

  Future<void> setSound(bool value) async {
    final generation = _generation, id = active?['id'];
    if (id == null ||
        phase != SessionPhase.streaming ||
        capabilities['audio'] != true) {
      return;
    }
    try {
      await engine.mute(!value);
      if (generation != _generation || active?['id'] != id || _disposed) return;
      sound = value;
    } catch (e) {
      if (generation != _generation || active?['id'] != id || _disposed) return;
      error = e.toString();
    }
    notifyListeners();
  }

  Future<void> setPreferences(MobilePreferences value) async {
    final keepAliveChanged =
        (value.backgroundMinutes > 0) != (preferences.backgroundMinutes > 0);
    final smoothChanged = value.smoothVideo != preferences.smoothVideo;
    preferences = value;
    _syncPictureInPicture();
    if (smoothChanged) _syncSmoothVideo();
    if (keepAliveChanged && phase == SessionPhase.streaming) _syncKeepAlive();
    notifyListeners();
    final encoded = jsonEncode(value.toJson());
    _preferenceWrites = _preferenceWrites
        .catchError((Object _) {})
        .then((_) => api.secrets.write('mobile.preferences', encoded));
    try {
      await _preferenceWrites;
    } catch (_) {
      error = 'Không lưu được cài đặt. Vui lòng thử lại.';
      notifyListeners();
    }
  }

  Future<void> setVoice({bool? joined, bool? mic, bool? deaf}) async {
    final generation = _generation, id = active?['id'];
    final join = joined ?? voiceJoined;
    final deafen = join && (deaf ?? deafened);
    final microphoneOn = join && !deafen && (mic ?? microphone);
    try {
      await engine.voice(
        joined: join,
        microphone: microphoneOn,
        deafened: deafen,
      );
      if (_disposed || generation != _generation || active?['id'] != id) return;
      voiceJoined = join;
      microphone = microphoneOn;
      deafened = deafen;
      error = null;
    } catch (e) {
      if (_disposed || generation != _generation || active?['id'] != id) return;
      error = e is PlatformException ? (e.message ?? e.code) : e.toString();
    }
    notifyListeners();
  }

  Future<void> logout() async {
    _timer?.cancel();
    await disconnect();
    try {
      if (deviceId.isNotEmpty && capabilities['available'] == true) {
        await api.request(
          '/api/v2/devices/offline',
          method: 'POST',
          body: {'deviceId': deviceId},
        );
      }
    } finally {
      try {
        await api.logout();
      } finally {
        account = null;
        devices = [];
        friends = null;
        friendComputers = {};
        friendSession = null;
        sharing = [];
        _announcedInvitations.clear();
        newInvitationHost = null;
        notifyListeners();
      }
    }
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _previewTimer?.cancel();
    _events?.cancel();
    _recoveryTimer?.cancel();
    _recoveryDeadline?.cancel();
    _backgroundLimit?.cancel();
    _recoveryEpisode++;
    final direct = _direct;
    if (direct != null) unawaited(direct.cancel());
    api.close();
    super.dispose();
  }
}

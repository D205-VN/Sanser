import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import 'server_errors.dart';

typedef Json = Map<String, dynamic>;
const mobileVersion = '2.3.37';

abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class DeviceSecrets implements SecretStore {
  final _storage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

class ApiFailure implements Exception {
  final int status;
  final String message;

  /// The server's error code, such as `email_verification_required`.
  final String? code;
  final Json? error;

  /// The server's own English text, for matching; [message] is for people.
  final String? serverMessage;
  const ApiFailure(
    this.status,
    this.message, {
    this.code,
    this.error,
    this.serverMessage,
  });
  @override
  String toString() => message;
}

/// The password was correct, but this phone has not signed in to the account
/// before (or this is a sign-up): a 6-digit code was emailed. The challenge
/// token stays in memory only.
class EmailCodeRequired implements Exception {
  final String challengeToken;
  final String emailHint;
  final bool register;

  /// Forgot password: the code comes with a new password.
  final bool reset;
  const EmailCodeRequired(
    this.challengeToken,
    this.emailHint,
    this.register, {
    this.reset = false,
  });
  @override
  String toString() => 'Mã xác nhận đã được gửi đến $emailHint.';
}

Uri serverUri(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      !uri.hasAuthority ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.scheme != 'https') {
    throw const ApiFailure(
      0,
      'Địa chỉ máy chủ phải dùng HTTPS, không chứa tài khoản hoặc tham số.',
    );
  }
  return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
}

class SanserApi {
  final SecretStore secrets;
  final http.Client client;
  late Uri base;
  String? _access;
  String? _refresh;
  Future<bool>? _renewing;
  Future<void> _secretWrites = Future.value();
  int _generation = 0;
  SanserApi(this.secrets, {http.Client? client})
    : client = client ?? http.Client();
  void useServer(String url) {
    base = serverUri(url);
    _access = null;
    _refresh = null;
    _renewing = null;
    _generation++;
  }

  String _key(String name) => 'mobile.${base.toString()}.$name';
  Future<void> _refreshSecret(String key, String? value, {int? generation}) {
    final operation = _secretWrites.catchError((Object _) {}).then((_) async {
      if (generation != null && generation != _generation) return;
      if (value == null) {
        await secrets.delete(key);
      } else {
        await secrets.write(key, value);
      }
    });
    _secretWrites = operation;
    return operation;
  }

  Future<void> loadServer(String fallback) async {
    final selected = await secrets.read('mobile.selected-server');
    useServer(selected ?? fallback);
  }

  Future<String> identity(String name) async {
    final key = _key(name);
    final existing = await secrets.read(key);
    if (existing != null && RegExp(r'^[0-9a-f-]{36}$').hasMatch(existing)) {
      return existing;
    }
    final id = const Uuid().v4();
    await secrets.write(key, id);
    return id;
  }

  Future<String> registerClientDevice(
    Json device, {
    required String accountId,
  }) async {
    if (accountId.trim().isEmpty) {
      throw const ApiFailure(0, 'Máy chủ chưa xác định được tài khoản.');
    }
    // Installation/computer identity can be shared locally, but a device row
    // belongs to one account. Keychain entries survive reinstalls and logout.
    final generation = _generation;
    final name = 'client-device.account.${Uri.encodeComponent(accountId)}';
    final key = _key(name);
    var candidate = await identity(name);
    void checkServer() {
      if (generation != _generation) {
        throw const ApiFailure(0, 'Máy chủ đã thay đổi. Vui lòng thử lại.');
      }
    }

    Future<Json> register() {
      checkServer();
      return request(
        '/api/v2/devices/register',
        method: 'POST',
        body: {...device, 'id': candidate},
      );
    }

    Json registered;
    try {
      registered = await register();
    } on ApiFailure catch (error) {
      if (error.status != 409 ||
          (error.serverMessage ?? error.message).trim().toLowerCase() !=
              'device id is already registered') {
        rethrow;
      }
      // Repair a conflicting restored ID once, without touching the foreign
      // registration or changing the server's ownership checks.
      candidate = const Uuid().v4();
      registered = await register();
    }
    final canonical = registered['id'] ?? candidate;
    if (canonical is! String ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
          caseSensitive: false,
        ).hasMatch(canonical)) {
      throw const ApiFailure(0, 'Máy chủ trả ID thiết bị không hợp lệ.');
    }
    // The server may return an existing row for this computer/account/role.
    // Heartbeat and session requests must use that returned canonical ID.
    checkServer();
    await secrets.write(key, canonical);
    checkServer();
    return canonical;
  }

  Future<void> _tokens(Json result, int generation) async {
    if (generation != _generation) return;
    final access = result['accessToken'];
    final refresh = result['refreshToken'];
    if (access is! String || refresh is! String) {
      throw const ApiFailure(0, 'Máy chủ trả dữ liệu đăng nhập không hợp lệ.');
    }
    final key = _key('refresh');
    await _refreshSecret(key, refresh, generation: generation);
    if (generation != _generation) return;
    _access = access;
    _refresh = refresh;
  }

  Future<bool> restore() async {
    final generation = _generation;
    final refresh = await secrets.read(_key('refresh'));
    if (generation != _generation) return false;
    _refresh = refresh;
    return _refresh != null && await renew();
  }

  Future<Json> login(
    String email,
    String password, {
    required String deviceName,
    required String platform,
    bool register = false,
  }) async {
    final generation = ++_generation;
    final Json result;
    try {
      result = await request(
        register ? '/api/v2/auth/register' : '/api/v2/auth/login',
        method: 'POST',
        auth: false,
        body: {
          'email': email.trim(),
          'password': password,
          'deviceName': deviceName,
          'platform': platform,
          'installationId': await identity('installation'),
          if (register) 'displayName': email.split('@').first,
        },
      );
    } on ApiFailure catch (failure) {
      final token = failure.error?['challengeToken'];
      if (failure.code == 'email_verification_required' && token is String) {
        final hint = failure.error?['emailHint'];
        throw EmailCodeRequired(token, hint is String ? hint : '', register);
      }
      rethrow;
    }
    await _signedIn(result, generation);
    return result;
  }

  /// Finishes a sign-in from a new phone, or a sign-up, with the emailed code.
  Future<Json> verifyEmailCode(String challengeToken, String code) async {
    final generation = ++_generation;
    final result = await request(
      '/api/v2/auth/email/verify',
      method: 'POST',
      auth: false,
      body: {
        'challengeToken': challengeToken,
        'code': code.replaceAll(RegExp(r'[\s-]'), ''),
      },
    );
    await _signedIn(result, generation);
    return result;
  }

  /// Forgot password: emails a reset code. The answer is the same whether or
  /// not the address has an account.
  Future<EmailCodeRequired> forgotPassword(
    String email, {
    required String deviceName,
    required String platform,
  }) async {
    final result = await request(
      '/api/v2/auth/password/forgot',
      method: 'POST',
      auth: false,
      body: {
        'email': email.trim().toLowerCase(),
        'deviceName': deviceName,
        'platform': platform,
        'installationId': await identity('installation'),
      },
    );
    final token = result['challengeToken'];
    if (token is! String) {
      throw const ApiFailure(0, 'Máy chủ trả dữ liệu không hợp lệ.');
    }
    final hint = result['emailHint'];
    return EmailCodeRequired(
      token,
      hint is String ? hint : '',
      false,
      reset: true,
    );
  }

  /// Checks a reset code before the new password is asked for. Counts as one
  /// of the code's attempts; the code stays usable for [resetPassword].
  Future<void> checkResetCode(String challengeToken, String code) async {
    await request(
      '/api/v2/auth/password/check',
      method: 'POST',
      auth: false,
      body: {
        'challengeToken': challengeToken,
        'code': code.replaceAll(RegExp(r'[\s-]'), ''),
      },
    );
  }

  /// Sets a new password with the emailed code. Every other session of the
  /// account is signed out; this phone is signed in.
  Future<Json> resetPassword(
    String challengeToken,
    String code,
    String newPassword,
  ) async {
    final generation = ++_generation;
    final result = await request(
      '/api/v2/auth/password/reset',
      method: 'POST',
      auth: false,
      body: {
        'challengeToken': challengeToken,
        'code': code.replaceAll(RegExp(r'[\s-]'), ''),
        'newPassword': newPassword,
      },
    );
    await _signedIn(result, generation);
    return result;
  }

  /// Emails a fresh code; the previous one stops working.
  Future<Json> resendEmailCode(String challengeToken) => request(
    '/api/v2/auth/email/resend',
    method: 'POST',
    auth: false,
    body: {'challengeToken': challengeToken},
  );

  Future<void> _signedIn(Json result, int generation) async {
    await _tokens(result, generation);
    if (generation == _generation) {
      await secrets.write('mobile.selected-server', base.toString());
    }
  }

  Future<bool> renew() =>
      _renewing ??= _renew().whenComplete(() => _renewing = null);
  Future<bool> _renew() async {
    final token = _refresh;
    if (token == null) return false;
    final generation = _generation;
    final refreshKey = _key('refresh');
    try {
      final result = await request(
        '/api/v2/auth/refresh',
        method: 'POST',
        auth: false,
        body: {'refreshToken': token},
      );
      if (generation != _generation) return false;
      await _tokens(result, generation);
      return true;
    } on ApiFailure catch (error) {
      if (generation == _generation &&
          (error.status == 401 || error.status == 403)) {
        _access = null;
        _refresh = null;
        await _refreshSecret(refreshKey, null);
      }
      return false;
    }
  }

  Future<String> accessToken() async {
    if (_access == null && !await renew()) {
      throw const ApiFailure(401, 'Vui lòng đăng nhập lại.');
    }
    return _access!;
  }

  Future<void> logout() async {
    ++_generation;
    final token = _refresh;
    final refreshKey = _key('refresh');
    try {
      if (_access != null) {
        await request(
          '/api/v2/auth/logout',
          method: 'POST',
          body: {'refreshToken': token},
          retry: false,
        );
      }
    } finally {
      _access = null;
      _refresh = null;
      await _refreshSecret(refreshKey, null);
    }
  }

  Future<Json> request(
    String path, {
    String method = 'GET',
    Json? body,
    bool auth = true,
    bool retry = true,

    /// A session-scoped token (a friend's connection) used instead of the
    /// account's. It has no refresh, so a 401 is final.
    String? bearer,
  }) async {
    if (!path.startsWith('/api/v2/') || path.startsWith('//')) {
      throw ArgumentError('API path');
    }
    final generation = _generation;
    final uri = Uri.parse('${base.toString()}$path');
    final request = http.Request(method, uri)
      ..headers['Accept'] = 'application/json';
    if (bearer != null) {
      request.headers['Authorization'] = 'Bearer $bearer';
    } else if (auth) {
      request.headers['Authorization'] = 'Bearer ${await accessToken()}';
    }
    if (generation != _generation) {
      throw const ApiFailure(0, 'Máy chủ đã thay đổi. Vui lòng thử lại.');
    }
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    http.StreamedResponse response;
    try {
      response = await client
          .send(request)
          .timeout(const Duration(seconds: 15));
    } on TimeoutException {
      throw const ApiFailure(0, 'Máy chủ phản hồi quá lâu. Vui lòng thử lại.');
    } on http.ClientException {
      throw const ApiFailure(
        0,
        'Không thể liên hệ máy chủ. Kiểm tra kết nối mạng.',
      );
    }
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 15),
    )) {
      bytes.addAll(chunk);
      if (bytes.length > 1024 * 1024) {
        throw const ApiFailure(0, 'Phản hồi máy chủ vượt giới hạn.');
      }
    }
    if (response.statusCode == 401 &&
        auth &&
        bearer == null &&
        retry &&
        await renew()) {
      return requestAgain(path, method, body);
    }
    dynamic decoded;
    try {
      decoded = bytes.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const ApiFailure(0, 'Phản hồi máy chủ không phải JSON hợp lệ.');
    }
    if (response.statusCode >= 400) {
      final raw = decoded is Map ? decoded['error'] : null;
      final message = raw is Map
          ? raw['message']
          : decoded is Map
          ? decoded['message']
          : null;
      final code = raw is Map ? raw['code'] : null;
      throw ApiFailure(
        response.statusCode,
        vietnameseServerError(
          message is String ? message : '',
          code is String ? code : null,
          response.statusCode,
        ),
        code: code is String ? code : null,
        error: raw is Map<String, dynamic> ? raw : null,
        serverMessage: message is String ? message : null,
      );
    }
    if (decoded is List) return {'items': decoded};
    if (decoded is! Map<String, dynamic>) {
      throw const ApiFailure(0, 'Cấu trúc phản hồi không hợp lệ.');
    }
    return decoded;
  }

  Future<Json> requestAgain(String path, String method, Json? body) =>
      request(path, method: method, body: body, retry: false);
  Future<List<Json>> list(String path) async {
    final result = await request(path);
    final items = result['items'];
    if (items is! List) {
      throw const ApiFailure(0, 'Danh sách từ máy chủ không hợp lệ.');
    }
    return items.whereType<Json>().toList();
  }

  void close() => client.close();
}

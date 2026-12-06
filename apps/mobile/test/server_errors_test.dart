import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sanser_mobile/src/api.dart';
import 'package:sanser_mobile/src/server_errors.dart';

import 'widget_test.dart' show MemorySecrets;

void main() {
  test('known server messages read in Vietnamese', () {
    expect(
      vietnameseServerError('the session is no longer active', 'conflict', 409),
      'Phiên này đã kết thúc.',
    );
    expect(
      vietnameseServerError('device 1234 is offline', 'conflict', 409),
      'Máy kia đang ngoại tuyến.',
    );
    expect(
      vietnameseServerError('both devices must support hevc', 'conflict', 409),
      'Cả hai máy cần hỗ trợ HEVC.',
    );
  });

  test('no English sentence reaches the screen', () {
    expect(
      vietnameseServerError('cursor is invalid', 'validation_error', 422),
      'Thông tin gửi lên không hợp lệ.',
    );
    expect(
      vietnameseServerError(
        'name must contain 1–80 printable characters',
        'validation_error',
        422,
      ),
      'Thông tin gửi lên không hợp lệ.',
    );
    expect(
      vietnameseServerError('', null, 502),
      'Yêu cầu không thành công (502).',
    );
    // A message that is already Vietnamese stays as it is.
    expect(
      vietnameseServerError('Máy đang bận', 'conflict', 409),
      'Máy đang bận',
    );
  });

  test(
    'the API keeps the server text for matching and shows Vietnamese',
    () async {
      final api = SanserApi(
        MemorySecrets(),
        client: MockClient(
          (request) async => http.Response(
            jsonEncode({
              'error': {
                'code': 'conflict',
                'message': 'one of the devices already has an active session',
              },
            }),
            409,
          ),
        ),
      );
      await api.loadServer('https://server.example');
      final failure = await api
          .request('/api/v2/sessions', method: 'POST', auth: false)
          .then<ApiFailure?>(
            (_) => null,
            onError: (Object e) => e as ApiFailure,
          );
      expect(failure?.message, 'Một trong hai máy đang có phiên khác.');
      expect(
        failure?.serverMessage,
        'one of the devices already has an active session',
      );
      expect(failure?.code, 'conflict');
    },
  );
}

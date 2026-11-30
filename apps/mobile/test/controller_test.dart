import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sanser_mobile/src/api.dart';
import 'package:sanser_mobile/src/controller.dart';
import 'package:sanser_mobile/src/native_engine.dart';
import 'package:sanser_mobile/src/preferences.dart';
import 'widget_test.dart' show MemorySecrets;

class TestEngine extends NativeEngine {
  final events = StreamController<Json>.broadcast(sync: true);
  Json? config;
  int disconnects = 0;
  bool failConnect = false;
  bool direct = false;
  final operations = <String>[];
  Completer<void>? closing;
  @override
  Stream<Json> get updates => events.stream;
  @override
  Future<Json> capabilities() async => {'available': true, 'direct': direct};
  @override
  Future<Json> p2p(Json request) async {
    operations.add(request['operation'] as String);
    if (request['operation'] == 'gather') throw StateError('UDP unavailable');
    return {};
  }

  @override
  Future<void> connect(Json configuration) async {
    config = configuration;
    if (failConnect) throw StateError('relay unavailable');
  }

  @override
  Future<void> disconnect() async {
    disconnects++;
    await closing?.future;
  }
}

void main() {
  test(
    'restored login uses canonical registration for heartbeat and session',
    () async {
      const canonical = '6b02e0b1-8b6d-44df-b3c1-428dc78ca7c6';
      final secrets = MemorySecrets();
      secrets.values['mobile.https://sanser.onrender.com.refresh'] = 'saved';
      final used = <String>[];
      final native = TestEngine();
      final api = SanserApi(
        secrets,
        client: MockClient((request) async {
          final path = request.url.path;
          if (path == '/api/v2/devices/heartbeat' ||
              path == '/api/v2/sessions') {
            final body = jsonDecode(request.body) as Json;
            used.add((body['deviceId'] ?? body['requesterDeviceId']) as String);
          }
          final result = switch (path) {
            '/api/v2/auth/refresh' => {'accessToken': 'a', 'refreshToken': 'r'},
            '/api/v2/account' => {
              'id': 'account-A',
              'email': 'phone@example.test',
            },
            '/api/v2/devices/register' => {'id': canonical},
            '/api/v2/devices' || '/api/v2/sharing' => {'items': []},
            '/api/v2/sessions' => {'id': 'session', 'state': 'requested'},
            _ => <String, dynamic>{},
          };
          return http.Response(jsonEncode(result), 200);
        }),
      );
      final c = MobileController(api, native);
      await c.initialize();
      expect(c.error, isNull);
      expect(c.deviceId, canonical);
      await c.connect({'id': 'host'});
      expect(used, [canonical, canonical]);
      await c.disconnect();
      c.dispose();
      await native.events.close();
    },
  );

  Future<MobileController> connected(
    TestEngine native, {
    String mode = 'auto',
  }) async {
    final api = SanserApi(
      MemorySecrets(),
      client: MockClient((request) async {
        final body = switch (request.url.path) {
          '/api/v2/auth/login' => {'accessToken': 'a', 'refreshToken': 'r'},
          '/api/v2/account' => {'email': 'test@example.com'},
          '/api/v2/devices' || '/api/v2/sharing' => {'items': []},
          '/api/v2/sessions' => {'id': 'session', 'state': 'accepted'},
          '/api/v2/sessions/session/native-ready' => {
            'requesterReadyAt': 1700000000,
          },
          '/api/v2/sessions/session/credentials' => {
            'wireProtocol': 'snv2',
            'peerDeviceId': 'host',
            'sessionToken': 'token',
          },
          _ => <String, dynamic>{},
        };
        return http.Response(jsonEncode(body), 200);
      }),
    );
    final c = MobileController(api, native);
    await c.initialize();
    await c.login('test@example.com', 'password', 'https://server.example');
    c.preferences = c.preferences.copyWith(networkMode: mode);
    await c.connect({'id': 'host'});
    return c;
  }

  test('Auto falls back to Relay and releases failed Direct attempt', () async {
    final native = TestEngine()..direct = true;
    final c = await connected(native);
    expect(native.config?['videoBitrateMbps'], 6);
    expect(native.config?['ultraLowLatency'], isFalse);
    expect(native.config?['baselineRttMs'], 0.0);
    expect(native.operations, ['gather', 'close']);
    expect(native.config?['transport'], 'relay');
    expect(c.routeNotice, contains('Relay'));
    await c.disconnect();
    c.dispose();
    await native.events.close();
  });
  test(
    'native sample clock prevents false FPS drops and reports loss rates',
    () async {
      final native = TestEngine(), c = await connected(native);
      void sample(int time, int frames, int nack, int concealed) {
        native.events.add({
          'sessionId': 'session',
          'state': 'frame',
          'sampleTimeMs': time,
          'videoFrames': frames,
          'nackRequests': nack,
          'audioConcealed': concealed,
          'iOSPresentedFrames': frames ~/ 2,
        });
      }

      sample(1000, 30, 812, 3100);
      sample(2000, 60, 822, 3120);
      expect(c.telemetry['videoFps'], 30);
      expect(c.telemetry['displayFps'], 15);
      expect(c.telemetry['nackRequestsPerSecond'], 10);
      expect(c.telemetry['audioConcealedPerSecond'], 20);
      // Flutter can poll the same one-second snapshot twice. It is not a stall.
      sample(2000, 60, 822, 3120);
      expect(c.telemetry['videoFps'], 30);
      expect(c.telemetry['displayFps'], 15);
      expect(c.telemetry['nackRequestsPerSecond'], 10);
      // A genuinely newer native snapshot without progress must still show 0.
      sample(3000, 60, 822, 3120);
      expect(c.telemetry['videoFps'], 0);
      expect(c.telemetry['displayFps'], 0);
      expect(c.telemetry['nackRequestsPerSecond'], 0);
      expect(c.telemetry['audioConcealedPerSecond'], 0);
      await c.disconnect();
      c.dispose();
      await native.events.close();
    },
  );
  test(
    'numeric mobile diagnostics keep dimensions and exclude credentials',
    () async {
      final native = TestEngine(), c = await connected(native);
      native.events.add({
        'sessionId': 'session',
        'state': 'dimensions',
        'videoWidth': 1600,
        'videoHeight': 1000,
      });
      native.events.add({
        'sessionId': 'session',
        'state': 'frame',
        'rttMs': 88.0,
        'videoFrames': 14,
        'audioConcealed': 3,
        'token': 'secret',
        'endpoint': 'private-address',
        'pcm': 'private-audio',
      });
      expect(c.telemetry['videoWidth'], 1600);
      final encoded = jsonEncode(c.diagnosticReport());
      expect(encoded, contains('audioConcealed'));
      expect(encoded, contains('88.0'));
      for (final secret in [
        'secret',
        'private-address',
        'private-audio',
        'sessionId',
        'token',
      ]) {
        expect(encoded, isNot(contains(secret)));
      }
      await c.disconnect();
      expect(c.diagnosticReport()['samples'], isNotEmpty);
      c.dispose();
      await native.events.close();
    },
  );
  test('forced Direct failure never silently starts Relay', () async {
    final native = TestEngine()..direct = true;
    final c = await connected(native, mode: 'direct');
    expect(native.config, isNull);
    expect(c.active, isNull);
    expect(c.error, contains('Direct'));
    expect(c.phase, SessionPhase.failed);
    c.dispose();
    await native.events.close();
  });
  test('explicit Relay skips candidate gathering', () async {
    final native = TestEngine()..direct = true;
    final c = await connected(native, mode: 'relay');
    expect(native.operations, isEmpty);
    expect(native.config?['transport'], 'relay');
    await c.disconnect();
    c.dispose();
    await native.events.close();
  });
  test('network preference is validated and round trips', () {
    expect(
      MobilePreferences.fromJson({'networkMode': 'invalid'}).networkMode,
      'auto',
    );
    expect(
      MobilePreferences.fromJson(
        const MobilePreferences(networkMode: 'direct').toJson(),
      ).networkMode,
      'direct',
    );
  });

  test(
    'failed native connection clears session and keeps error visible',
    () async {
      final native = TestEngine()..failConnect = true;
      final c = await connected(native);
      expect(c.active, isNull);
      expect(c.busy, false);
      expect(c.phase, SessionPhase.failed);
      expect(c.error, contains('relay unavailable'));
      expect(native.disconnects, 1);
      c.dispose();
      await native.events.close();
    },
  );

  test(
    'remote stop and simultaneous disconnect tear down exactly once',
    () async {
      final native = TestEngine();
      final c = await connected(native);
      native.closing = Completer<void>();
      native.events.add({
        'sessionId': 'session',
        'state': 'stopped',
        'message': 'Host disconnected',
      });
      final second = c.disconnect(keepError: true);
      expect(c.active, isNull);
      expect(native.disconnects, 1);
      native.closing!.complete();
      await second;
      expect(c.phase, SessionPhase.failed);
      expect(c.error, 'Host disconnected');
      expect(c.busy, false);
      c.dispose();
      await native.events.close();
    },
  );

  test(
    'server state accepted announces ready before credentials; view-only stays read-only',
    () async {
      final paths = <String>[];
      final native = TestEngine();
      final api = SanserApi(
        MemorySecrets(),
        client: MockClient((request) async {
          paths.add(request.url.path);
          final result = switch (request.url.path) {
            '/api/v2/auth/login' => {'accessToken': 'a', 'refreshToken': 'r'},
            '/api/v2/account' => {'email': 'a@example.com'},
            '/api/v2/devices' || '/api/v2/sharing' => {'items': []},
            '/api/v2/sessions' => {
              'id': 'test-session',
              'state': 'accepted',
              'hostDeviceId': 'host',
              'accessMode': 'view-only',
            },
            '/api/v2/sessions/test-session/native-ready' => {
              'id': 'test-session',
              'state': 'accepted',
              'requesterReadyAt': 123,
            },
            '/api/v2/sessions/test-session/credentials' => {
              'wireProtocol': 'snv2',
              'sessionToken': 'token',
              'peerDeviceId': 'host',
              'accessMode': 'view-only',
            },
            _ => <String, dynamic>{},
          };
          return http.Response(jsonEncode(result), 200);
        }),
      );
      final c = MobileController(api, native);
      await c.initialize();
      await c.login('a@example.com', 'secret', 'https://server.example');
      await c.connect({'id': 'host'}, viewOnly: true);
      expect(
        paths.indexOf('/api/v2/sessions/test-session/native-ready'),
        lessThan(paths.indexOf('/api/v2/sessions/test-session/credentials')),
      );
      expect(native.config?['inputEnabled'], false);
      expect(c.phase, SessionPhase.connecting);
      native.events.add({'sessionId': 'wrong', 'state': 'frame'});
      expect(c.phase, SessionPhase.connecting);
      native.events.add({'sessionId': 'test-session', 'state': 'frame'});
      expect(c.phase, SessionPhase.streaming);
      await c.disconnect();
      expect(c.active, isNull);
      expect(paths, contains('/api/v2/sessions/test-session/disconnect'));
      native.events.add({'sessionId': 'test-session', 'state': 'frame'});
      expect(c.phase, SessionPhase.idle);
      c.dispose();
      await native.events.close();
    },
  );

  test(
    "a friend's computer runs on the scoped token and temporary device",
    () async {
      final calls = <String>[];
      var sessionState = 'pending';
      final native = TestEngine();
      final api = SanserApi(
        MemorySecrets(),
        client: MockClient((request) async {
          final path = request.url.path;
          final bearer = request.headers['Authorization'] ?? '';
          final body = request.body.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(request.body) as Json;
          calls.add(
            '$path ${bearer.replaceFirst('Bearer ', '')} ${body['deviceId'] ?? body['requesterDeviceId'] ?? request.url.queryParameters['deviceId'] ?? ''}'
                .trim(),
          );
          final result = switch (path) {
            '/api/v2/auth/login' => {'accessToken': 'a', 'refreshToken': 'r'},
            '/api/v2/account' => {'id': 'bob', 'email': 'bob@example.test'},
            '/api/v2/devices/register' => {
              'id': '6b02e0b1-8b6d-44df-b3c1-428dc78ca7c6',
            },
            '/api/v2/devices' || '/api/v2/sharing' => {'items': []},
            '/api/v2/friends/connect' => {
              'accessToken': 'friend-token',
              'deviceId': 'temp-device',
              'hostName': 'Alice PC',
              'session': {'id': 'fs', 'state': 'pending'},
            },
            '/api/v2/sessions/fs' => {'id': 'fs', 'state': sessionState},
            '/api/v2/sessions/fs/native-ready' => {
              'requesterReadyAt': 1700000000,
            },
            '/api/v2/sessions/fs/credentials' => {
              'wireProtocol': 'snv2',
              'peerDeviceId': 'alice-host',
              'sessionToken': 'media',
              'accessMode': 'control',
            },
            _ => <String, dynamic>{},
          };
          return http.Response(jsonEncode(result), 200);
        }),
      );
      final c = MobileController(api, native);
      await c.initialize();
      await c.login(
        'bob@example.test',
        'StrongPass123',
        'https://sanser.onrender.com',
      );
      await c.connectFriend({'id': 'alice-host', 'online': true});
      expect(c.friendSession?.deviceId, 'temp-device');
      expect(c.active?['id'], 'fs');
      expect(
        calls,
        contains(
          '/api/v2/friends/connect a 6b02e0b1-8b6d-44df-b3c1-428dc78ca7c6',
        ),
      );
      calls.clear();
      sessionState = 'accepted';
      await c.refresh();
      // Account calls keep the account token; the session uses the friend's.
      expect(calls, contains('/api/v2/devices a'));
      expect(
        calls,
        contains('/api/v2/devices/heartbeat friend-token temp-device'),
      );
      expect(calls, contains('/api/v2/sessions/fs friend-token'));
      expect(
        calls,
        contains('/api/v2/sessions/fs/native-ready friend-token temp-device'),
      );
      expect(
        calls,
        contains('/api/v2/sessions/fs/credentials friend-token temp-device'),
      );
      expect(native.config?['accessToken'], 'friend-token');
      expect(native.config?['deviceId'], 'temp-device');
      calls.clear();
      await c.disconnect();
      expect(calls, contains('/api/v2/sessions/fs/disconnect friend-token'));
      expect(c.friendSession, isNull);
      c.dispose();
      await native.events.close();
    },
  );
}

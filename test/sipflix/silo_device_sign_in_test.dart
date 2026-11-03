import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/sipflix/silo_device_sign_in.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';
import 'package:server_core/server_core.dart';

/// Silo's native API as s.sipflix.net answered on 2026-11-03.
class _SiloAdapter implements HttpClientAdapter {
  final List<String> requests = [];
  final List<Map<String, dynamic>> headers = [];
  String pollStatus = 'pending';
  bool pinLocked = false;
  String lookupPurpose = 'jellyfin_quick_connect';

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add('${options.method} $path');
    headers.add(Map.of(options.headers));
    Object? body;
    var status = 200;
    switch (path) {
      case '/api/v2/auth/device/start':
        status = 201;
        body = {
          'device_code': 'dc-secret',
          'user_code': '3127-7276',
          'match_code': 'soft cart',
          'verification_uri': 'https://s.sipflix.net/activate',
          'verification_uri_complete':
              'https://s.sipflix.net/activate?code=31277276',
          'expires_at': '2026-11-03T02:15:48.140Z',
          'expires_in': 900,
          'interval': 3,
          'temporary': false,
        };
      case '/api/v2/auth/device/poll':
        body = pollStatus == 'approved'
            ? {
                'status': 'approved',
                'poll_after': 3,
                'tokens': {'access_token': 'native', 'refresh_token': 'r'},
                'profile_id': '',
                'profile_token': '',
              }
            : {
                'status': pollStatus,
                'poll_after': 3,
                'expires_at': '2026-11-03T02:20:00.000Z',
              };
      case '/api/v2/profiles':
        body = {
          'items': [
            {'id': 'kid', 'name': 'Kid', 'has_pin': false, 'is_primary': false},
            {
              'id': 'main',
              'name': 'SipflixTester',
              'has_pin': pinLocked,
              'is_primary': true,
            },
          ],
        };
      case '/api/v2/auth/device':
        body = {
          'status': 'pending',
          'user_code': options.uri.queryParameters['code'],
          'client_purpose': lookupPurpose,
        };
      case '/api/v2/auth/device/approve-handoff':
        body = {'status': 'approved'};
      case '/api/v2/auth/logout':
        status = 204;
      default:
        status = 404;
    }
    return ResponseBody.fromString(
      body == null ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late _SiloAdapter adapter;
  late SiloDeviceSignIn silo;

  setUp(() {
    adapter = _SiloAdapter();
    silo = SiloDeviceSignIn(
      'https://s.sipflix.net/',
      dio: Dio()..httpClientAdapter = adapter,
    );
  });

  test('only the Silo server uses the native device flow', () {
    Server server(String id, String address) => Server(
      id: id,
      name: 'x',
      address: address,
      version: '12.1.0',
      serverType: ServerType.jellyfin,
      dateAdded: DateTime(2026),
    );
    expect(SiloDeviceSignIn.isSilo(SipflixServers.dumb.toRecord()), isTrue);
    expect(
      SiloDeviceSignIn.isSilo(server('other', 'https://s.sipflix.net')),
      isTrue,
    );
    expect(SiloDeviceSignIn.isSilo(SipflixServers.delta.toRecord()), isFalse);
    expect(SiloDeviceSignIn.isSilo(SipflixServers.alphaV2.toRecord()), isFalse);
    expect(SiloDeviceSignIn.isSilo(null), isFalse);
  });

  test('codes are shown the way Silo shows them', () {
    expect(SiloDeviceSignIn.formatUserCode('48217730'), '4821 7730');
    expect(SiloDeviceSignIn.formatUserCode('4821-7730'), '4821 7730');
    expect(SiloDeviceSignIn.formatUserCode('164855'), '164855');
  });

  test('start: 8 digits, activate page, QR link, interval', () async {
    final code = await silo.start();
    expect(code.userCode, '31277276');
    expect(code.displayCode, '3127 7276');
    expect(code.verificationUri, 'https://s.sipflix.net/activate');
    expect(
      code.verificationUriComplete,
      'https://s.sipflix.net/activate?code=31277276',
    );
    expect(code.verificationUriComplete, isNot(contains(':8096')));
    expect(code.interval, const Duration(seconds: 3));
    expect(code.expiresAt, DateTime.parse('2026-11-03T02:15:48.140Z'));
    expect(adapter.requests.single, 'POST /api/v2/auth/device/start');
  });

  test(
    'poll: pending moves the deadline, approved carries the token',
    () async {
      final pending = await silo.poll('dc-secret');
      expect(pending, isA<SiloPollPending>());
      expect(
        (pending as SiloPollPending).expiresAt,
        DateTime.parse('2026-11-03T02:20:00.000Z'),
      );
      adapter.pollStatus = 'approved';
      final approved = await silo.poll('dc-secret');
      expect((approved as SiloPollApproved).accessToken, 'native');
    },
  );

  test('poll: expired, denied and used codes end the request', () async {
    for (final s in ['expired', 'denied', 'consumed', 'canceled']) {
      adapter.pollStatus = s;
      final r = await silo.poll('dc-secret');
      expect((r as SiloPollEnded).status, s);
    }
  });

  test(
    'approve: primary profile handoff, then the native session ends',
    () async {
      await silo.approveQuickConnect(
        nativeToken: 'native',
        quickConnectCode: '319213',
      );
      expect(adapter.requests, [
        'GET /api/v2/profiles',
        'GET /api/v2/auth/device',
        'POST /api/v2/auth/device/approve-handoff',
        'POST /api/v2/auth/logout',
      ]);
      expect(adapter.headers[2]['X-Profile-Id'], 'main');
      expect(adapter.headers[2]['Authorization'], 'Bearer native');
    },
  );

  test('approve: a PIN-locked profile fails but still logs out', () async {
    adapter.pinLocked = true;
    await expectLater(
      silo.approveQuickConnect(
        nativeToken: 'native',
        quickConnectCode: '319213',
      ),
      throwsA(isA<SiloSignInException>()),
    );
    expect(adapter.requests.last, 'POST /api/v2/auth/logout');
    expect(
      adapter.requests,
      isNot(contains('POST /api/v2/auth/device/approve-handoff')),
    );
  });

  test(
    'approve: never approves a code that is not a Quick Connect request',
    () async {
      adapter.lookupPurpose = 'device_login';
      await expectLater(
        silo.approveQuickConnect(
          nativeToken: 'native',
          quickConnectCode: '319213',
        ),
        throwsA(isA<SiloSignInException>()),
      );
      expect(
        adapter.requests,
        isNot(contains('POST /api/v2/auth/device/approve-handoff')),
      );
      expect(adapter.requests.last, 'POST /api/v2/auth/logout');
    },
  );
}

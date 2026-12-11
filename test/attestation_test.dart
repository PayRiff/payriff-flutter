// CONTRACT §21: device attestation, Play Integrity on Android and App Attest
// on iOS. `attestation.json` with a fake Client API, a fake clock, a fake
// WebView, fake platform views and a mocked `payriff/native` channel standing
// in for Play Integrity, App Attest and the Keychain. No network and no
// device.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:payriff/payriff.dart';
import 'package:payriff/src/card/payment_view.dart';
import 'package:payriff/src/internal/card/attestation.dart';
import 'package:payriff/src/internal/card/card_clock.dart';
import 'package:payriff/src/internal/card/client_api.dart';
import 'package:payriff/src/internal/http_log.dart';
import 'package:payriff/src/internal/logger.dart';
import 'package:payriff/src/internal/wallet/wallet_payment.dart';
import 'package:payriff/src/internal/wallet/wallet_rules.dart';
import 'package:payriff/src/payriff.dart' show retrieveOrderForPayment;

import 'support/card_support.dart';
import 'support/fake_webview.dart';
import 'support/wallet_support.dart';

final Map<String, Object?> _vectors =
    jsonDecode(File('test/vectors/attestation.json').readAsStringSync())
        as Map<String, Object?>;

List<Map<String, Object?>> _section(String key) =>
    (_vectors[key]! as List<Object?>).cast<Map<String, Object?>>();

const String _challenge = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8';

/// An order field that asks for attestation, as GET order sends it.
const Map<String, Object?> _field = <String, Object?>{
  'mode': 'enforce',
  'challenge': _challenge,
  'androidCloudProjectNumber': '123456789012',
};

const AttestationRequest _request = AttestationRequest(
  challenge: _challenge,
  androidCloudProjectNumber: 123456789012,
);

const String _sandboxHost = 'sb-api.payriff.com';

/// The SHA-256 of [testPublishableKey] (`pr_pk_live_TEST`), lowercase hex.
const String _testKeyHash =
    '5983ada8884f36888a27970103c33c25cc38335fab2ee71cec27ce35d49c6826';

/// The Keychain account of the test key's App Attest key on the sandbox
/// host (CONTRACT §21.5): `<API host>/<publishable key hash>`. A bare host
/// is a 1.1 item.
const String _sandboxAccount = '$_sandboxHost/$_testKeyHash';

/// The same key's account on the production host (`accountExamples`).
const String _productionAccount = 'api.payriff.com/$_testKeyHash';

/// The accounts of the native Keychain calls named [method], in order.
List<Object?> _accounts(NativeCalls native, String method) => native
    .named(method)
    .map((MethodCall c) => (c.arguments as Map<Object?, Object?>)['account'])
    .toList();

const String _cardHolderMessage =
    'Card payments are not available on this device.';

final TargetPlatformVariant _ios = TargetPlatformVariant.only(
  TargetPlatform.iOS,
);

final TargetPlatformVariant _android = TargetPlatformVariant.only(
  TargetPlatform.android,
);

const Set<String> _attestationHeaderNames = <String>{
  'x-integrity-platform',
  'x-integrity-token',
  'x-integrity-error',
  'x-app-attest-key-id',
  'x-app-attest-assertion',
  'x-app-attest-client-data',
};

String _b64(String text) => base64Encode(utf8.encode(text));

/// The attestation headers of [request], by lower-case name.
Map<String, String> _attestationHeaders(http.Request request) =>
    <String, String>{
      for (final MapEntry<String, String> e in request.headers.entries)
        if (_attestationHeaderNames.contains(e.key.toLowerCase()))
          e.key.toLowerCase(): e.value,
    };

/// None of the values that §21.8 keeps out of the logs appears in [logs].
void _expectNoAttestationSecrets(List<PayriffLogEntry> logs) {
  final List<String> secrets = <String>[
    _challenge,
    playIntegrityRequestHash(_challenge, testOrderId),
    'TOKEN-',
    'KEY1',
    'KEY2',
    'ATTESTATION-',
    'ASSERTION-',
    _b64('ATTESTATION-KEY1+/='),
    _b64('ATTESTATION-KEY2+/='),
    _b64('ASSERTION-1'),
    _b64('ASSERTION-2'),
    _b64('ASSERTION-3'),
    base64Encode(appAttestClientData(_challenge, testOrderId)),
    utf8.decode(appAttestClientData(_challenge, testOrderId)),
  ];
  expect(logs, isNotEmpty);
  for (final PayriffLogEntry entry in logs) {
    for (final String secret in secrets) {
      expect(entry.message, isNot(contains(secret)), reason: entry.message);
    }
  }
}

List<String> _messages(List<PayriffLogEntry> logs) =>
    logs.map((PayriffLogEntry e) => e.message).toList();

/// A `confirmCardPayment` against [backend], whose order carries [field].
class _Card {
  _Card(this.native, this.backend, this.logs, this.context, this.controller);

  final NativeCalls native;
  final FakeClientBackend backend;
  final List<PayriffLogEntry> logs;
  final BuildContext Function() context;
  final PayriffCardController controller;

  Future<PayriffResult> confirm() => Payriff.confirmCardPayment(
    context(),
    controller,
    orderId: testOrderId,
    clientSecret: testClientSecret,
  );

  List<String> get messages => _messages(logs);
}

List<PayriffLogEntry> _listenToLogs() {
  final List<PayriffLogEntry> logs = <PayriffLogEntry>[];
  final StreamSubscription<PayriffLogEntry> sub = Payriff.logStream.listen(
    logs.add,
  );
  addTearDown(sub.cancel);
  return logs;
}

const PayriffConfig _cardConfig = PayriffConfig(
  environment: PayriffEnvironment.sandbox,
  publishableKey: testPublishableKey,
  enableLogging: true,
);

Future<_Card> _card(
  WidgetTester tester, {
  Object? field = _field,
  NativeCalls? native,
  FakeClientBackend? backend,
}) async {
  final NativeCalls calls = (native ?? NativeCalls())..install();
  final FakeClientBackend api = (backend ?? FakeClientBackend())
    ..mobileAttestation = field
    ..install();
  final List<PayriffLogEntry> logs = _listenToLogs();
  Payriff.configure(_cardConfig);
  final PayriffCardController controller = PayriffCardController();
  addTearDown(controller.dispose);
  final BuildContext Function() context = await pumpCardApp(
    tester,
    controller,
    showHolder: false,
  );
  await fillCard(tester);
  return _Card(calls, api, logs, context, controller);
}

/// A [DeviceAttester] on [platform] against the fake backend, for the order
/// [testOrderId] and [request].
DeviceAttester _attester(
  AttestationPlatform platform, {
  AttestationRequest request = _request,
  List<PayriffLogEntry>? logs,
  ClientApi? api,
}) => DeviceAttester(
  request: request,
  orderId: testOrderId,
  platform: platform,
  api: api ?? testClientApi(FakeCardClock()),
  logger: logs == null
      ? null
      : SdkLogger(enabled: true, sink: (PayriffLogEntry e) => logs.add(e)),
);

/// Runs [step] while pumping, and completes with its value.
Future<T> _pumpStep<T>(WidgetTester tester, Future<T> step) =>
    pumpUntilDone(tester, step);

void main() {
  setUp(() {
    Payriff.debugReset();
    installFakeWebView();
    debugPayriffCardClock = FakeCardClock();
  });

  tearDown(() {
    debugPayriffCardClock = null;
    Payriff.debugReset();
  });

  group('attestation.json', () {
    test('timeLimitMs is the 10 s of one attestation step', () {
      expect(attestationTimeLimit.inMilliseconds, _vectors['timeLimitMs']);
      expect(attestationTimeLimit, const Duration(seconds: 10));
    });

    test('binding: requestHash, clientData bytes and both hashes', () {
      final List<Map<String, Object?>> cases = _section('binding');
      expect(cases, hasLength(3));
      for (final Map<String, Object?> c in cases) {
        final String challenge = c['challenge']! as String;
        final String orderId = c['orderId']! as String;
        final String hash = playIntegrityRequestHash(challenge, orderId);
        expect(hash, c['requestHash'], reason: orderId);
        expect(hash, hasLength(43));
        expect(hash, isNot(contains('=')));
        expect(
          base64Encode(appAttestKeyClientDataHash(challenge)),
          c['attestationClientDataHashBase64'],
        );
        final List<int> clientData = appAttestClientData(challenge, orderId);
        expect(clientData, utf8.encode(c['clientData']! as String));
        expect(base64Encode(clientData), c['clientDataBase64']);
        expect(base64Encode(sha256Of(clientData)), c['clientDataHashBase64']);
      }
    });

    test('clientData escapes values as JSON strings, byte-exact', () {
      expect(
        utf8.decode(appAttestClientData('a"b\\c\n\u0001/é', 'o 1')),
        '{"challenge":"a\\"b\\\\c\\u000a\\u0001/é","orderId":"o 1"}',
      );
    });

    test('orderField: attest or not, the challenge, the project number', () {
      final List<Map<String, Object?>> cases = _section('orderField');
      expect(cases.length, greaterThanOrEqualTo(17));
      for (final Map<String, Object?> c in cases) {
        // Decoded as GET order's JSON is, so a float stays a float.
        final Map<String, Object?> payload =
            jsonDecode(jsonEncode(c['payload'])) as Map<String, Object?>;
        final AttestationRequest? request = AttestationRequest.fromOrderPayload(
          payload,
        );
        expect(request != null, c['attest'], reason: c['name']! as String);
        if (request == null) continue;
        expect(request.challenge, c['challenge'], reason: c['name']! as String);
        expect(
          request.androidCloudProjectNumber,
          c['androidCloudProjectNumber'],
          reason: c['name']! as String,
        );
      }
    });

    test('a project number written as a float or with an exponent counts as '
        'missing, a string must be digits only and fit in 64 bits', () {
      int? project(String json) => AttestationRequest.fromOrderPayload(
        jsonDecode(
              '{"mobileAttestation":{"challenge":"c",'
              '"androidCloudProjectNumber":$json}}',
            )
            as Map<String, Object?>,
      )!.androidCloudProjectNumber;
      expect(project('123456789012'), 123456789012);
      expect(project('"123456789012"'), 123456789012);
      expect(project('123456789012.0'), isNull);
      expect(project('1.23456789012e11'), isNull);
      expect(project('" 123"'), isNull);
      expect(project('"+123"'), isNull);
      expect(project('"99999999999999999999"'), isNull);
      expect(project('true'), isNull);
      expect(project('null'), isNull);
    });

    test('headers: the exact attestation headers of each outcome', () {
      final List<Map<String, Object?>> cases = _section('headers');
      expect(cases, hasLength(6));
      for (final Map<String, Object?> c in cases) {
        final Object? outcome = c['outcome'];
        final Map<String, String> expected = (c['headers']! as Map)
            .cast<String, String>();
        final Map<String, String> headers;
        if (outcome == 'notRequested') {
          // No field, no attester: the request is unchanged.
          expect(
            AttestationRequest.fromOrderPayload(<String, Object?>{}),
            null,
          );
          headers = const <String, String>{};
        } else {
          final Map<String, Object?> o = outcome! as Map<String, Object?>;
          final AttestationPlatform platform = c['platform'] == 'ios'
              ? AttestationPlatform.ios
              : AttestationPlatform.android;
          headers = switch (o) {
            {'token': final String token} => PlayIntegrityTokenOutcome(
              token,
            ).headers,
            {'error': final String error} => AttestationFailure(
              platform,
              error,
            ).headers,
            _ => AppAttestAssertionOutcome(
              keyId: o['keyId']! as String,
              assertionBase64: o['assertionBase64']! as String,
              clientDataBase64: o['clientDataBase64']! as String,
            ).headers,
          };
        }
        expect(headers, expected, reason: c['name']! as String);
      }
    });

    test('androidErrors and iosErrors: the reasons Dart decides', () {
      final Map<String, String> android = <String, String>{
        for (final Map<String, Object?> c in _section('androidErrors'))
          c['errorCode']! as String: c['header']! as String,
      };
      expect(
        android['API_NOT_AVAILABLE'],
        AttestationErrors.playServicesUnavailable,
      );
      expect(android['timeout'], AttestationErrors.playIntegrityTimeout);
      expect(
        android['no valid androidCloudProjectNumber'],
        AttestationErrors.noCloudProject,
      );
      expect(
        android['any other exception'],
        AttestationErrors.playIntegrityUnknown,
      );
      final List<String> ios = <String>[
        for (final Map<String, Object?> c in _section('iosErrors'))
          c['header']! as String,
      ];
      expect(ios, <String>[
        AttestationErrors.appAttestUnsupported,
        'APP_ATTEST_ERROR:{DCError.Code rawValue}',
        AttestationErrors.registrationRejected,
        AttestationErrors.registrationFailed,
        AttestationErrors.appAttestTimeout,
        AttestationErrors.appAttestUnknown,
      ]);
      expect(AttestationErrors.appAttest(3), 'APP_ATTEST_ERROR:3');
    });

    test('registration: the plugin keeps the keyId as the vectors say', () {
      // The Keychain is the plugin's (no Swift tests run here): its item
      // must match `registration.keychain`.
      final Map<String, Object?> keychain =
          (_vectors['registration']! as Map<String, Object?>)['keychain']!
              as Map<String, Object?>;
      final String swift = File(
        'ios/payriff/Sources/payriff/PayriffAppAttest.swift',
      ).readAsStringSync();
      expect(swift, contains('"${keychain['service']}"'));
      expect(swift, contains('kSecClass as String: ${keychain['class']}'));
      expect(
        swift,
        contains('[kSecAttrAccessible as String] = ${keychain['accessible']}'),
      );
      expect(keychain['synchronizable'], isFalse);
      expect(
        swift,
        contains('kSecAttrSynchronizable as String: kCFBooleanFalse'),
      );
      // The plugin stores the account Dart sends, as it is.
      expect(swift, contains('kSecAttrAccount as String: account,'));
    });

    test('registration.keychain: the account is the API host and the '
        'SHA-256 of the publishable key (accountExamples)', () {
      final Map<String, Object?> keychain =
          (_vectors['registration']! as Map<String, Object?>)['keychain']!
              as Map<String, Object?>;
      expect(
        keychain['account'],
        '<API host>/<lowercase hex SHA-256 of the UTF-8 publishable key as '
        'sent in X-Public-Key>',
      );
      final List<Map<String, Object?>> examples =
          (keychain['accountExamples']! as List<Object?>)
              .cast<Map<String, Object?>>();
      expect(examples, hasLength(2));
      for (final Map<String, Object?> e in examples) {
        expect(
          appAttestKeychainAccount(
            e['host']! as String,
            e['publicKey']! as String,
          ),
          e['account'],
          reason: '${e['publicKey']}',
        );
      }
      // A session's account hashes the key exactly as X-Public-Key sends it.
      final ClientApi api = testClientApi(FakeCardClock());
      expect(appAttestAccount(api), _sandboxAccount);
      expect(api.publishableKey, testPublishableKey);
      expect(
        appAttestKeychainAccount('api.payriff.com', testPublishableKey),
        examples.first['account'],
      );
      // Two publishable keys on one host: two accounts.
      expect(
        appAttestKeychainAccount(_sandboxHost, 'pr_pk_live_OTHER'),
        examples.last['account'],
      );
      expect(
        appAttestKeychainAccount(_sandboxHost, 'pr_pk_live_OTHER'),
        isNot(_sandboxAccount),
      );
      // The 1.1 item is the bare host: deleted, never read or reused.
      final Map<String, Object?> legacy =
          keychain['legacyAccount']! as Map<String, Object?>;
      expect(legacy['account'], '<API host>');
      expect(legacy['rule'], contains('never read or reused'));
    });
  });

  group('the order field is not public', () {
    test('PayriffClientOrder does not show mobileAttestation', () {
      final PayriffClientOrder order = PayriffClientOrder.fromPayload(
        <String, Object?>{
          'orderId': testOrderId,
          'status': 'CREATED',
          'mobileAttestation': _field,
        },
        requestedOrderId: testOrderId,
      );
      expect(order.toJson().containsKey('mobileAttestation'), isFalse);
      expect(jsonEncode(order.toJson()), isNot(contains(_challenge)));
      expect(order.toString(), isNot(contains(_challenge)));
      expect(_request.toString(), isNot(contains(_challenge)));
    });
  });

  group('Android: Play Integrity (§21.4)', () {
    testWidgets('a token for the request hash of the challenge and the order '
        'id, from the provider of the project number', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      FakeClientBackend().install();
      final List<PayriffLogEntry> logs = <PayriffLogEntry>[];
      final Map<String, String> headers = await _pumpStep(
        tester,
        _attester(AttestationPlatform.android, logs: logs).headers(),
      );
      expect(headers, <String, String>{
        'X-Integrity-Platform': 'android',
        'X-Integrity-Token': 'TOKEN-1.1',
      });
      expect(native.attestationCalls.single.method, 'playIntegrityToken');
      expect(native.attestationCalls.single.arguments, <String, Object?>{
        'cloudProjectNumber': 123456789012,
        'requestHash': playIntegrityRequestHash(_challenge, testOrderId),
      });
      expect(_messages(logs), <String>[
        'Device attestation: Play Integrity token ready',
      ]);
    });

    testWidgets('the plugin\'s reasons go out as they are; anything else is '
        'UNKNOWN', (WidgetTester tester) async {
      final NativeCalls native = NativeCalls()..install();
      FakeClientBackend().install();
      final Map<Object?, String> cases = <Object?, String>{
        <String, Object?>{'error': 'PLAY_SERVICES_UNAVAILABLE'}:
            'PLAY_SERVICES_UNAVAILABLE',
        <String, Object?>{'error': 'PLAY_INTEGRITY_ERROR:-3'}:
            'PLAY_INTEGRITY_ERROR:-3',
        <String, Object?>{'error': 'PLAY_INTEGRITY_ERROR:-100'}:
            'PLAY_INTEGRITY_ERROR:-100',
        <String, Object?>{'error': 'PLAY_INTEGRITY_ERROR:UNKNOWN'}:
            'PLAY_INTEGRITY_ERROR:UNKNOWN',
        <String, Object?>{'error': 'PLAY_INTEGRITY_ERROR:TIMEOUT\r\nX: y'}:
            'PLAY_INTEGRITY_ERROR:UNKNOWN',
        <String, Object?>{'error': 'something else'}:
            'PLAY_INTEGRITY_ERROR:UNKNOWN',
        <String, Object?>{'token': ''}: 'PLAY_INTEGRITY_ERROR:UNKNOWN',
        <String, Object?>{'token': 'two words'}: 'PLAY_INTEGRITY_ERROR:UNKNOWN',
        <String, Object?>{'token': 'line\nbreak'}:
            'PLAY_INTEGRITY_ERROR:UNKNOWN',
        null: 'PLAY_INTEGRITY_ERROR:UNKNOWN',
        PlatformException(code: 'boom'): 'PLAY_INTEGRITY_ERROR:UNKNOWN',
        MissingPluginException(): 'PLAY_INTEGRITY_ERROR:UNKNOWN',
      };
      for (final MapEntry<Object?, String> c in cases.entries) {
        native.playIntegrityReplies.add(c.key);
        final Map<String, String> headers = await _pumpStep(
          tester,
          _attester(AttestationPlatform.android).headers(),
        );
        expect(headers, <String, String>{
          'X-Integrity-Platform': 'android',
          'X-Integrity-Error': c.value,
        }, reason: '${c.key}');
      }
    });

    testWidgets('without a valid project number: NO_CLOUD_PROJECT, and Play '
        'Integrity is not asked', (WidgetTester tester) async {
      final NativeCalls native = NativeCalls()..install();
      FakeClientBackend().install();
      final List<PayriffLogEntry> logs = <PayriffLogEntry>[];
      final Map<String, String> headers = await _pumpStep(
        tester,
        _attester(
          AttestationPlatform.android,
          request: const AttestationRequest(challenge: _challenge),
          logs: logs,
        ).headers(),
      );
      expect(headers, <String, String>{
        'X-Integrity-Platform': 'android',
        'X-Integrity-Error': 'PLAY_INTEGRITY_ERROR:NO_CLOUD_PROJECT',
      });
      expect(native.attestationCalls, isEmpty);
      expect(_messages(logs), <String>[
        'Device attestation failed: PLAY_INTEGRITY_ERROR:NO_CLOUD_PROJECT',
      ]);
    });

    testWidgets('no token within 10 s: TIMEOUT at 10 s, not before', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      FakeClientBackend().install();
      native.playIntegrityReplies.add(Completer<Object?>().future);
      AttestationOutcome? outcome;
      unawaited(
        _attester(
          AttestationPlatform.android,
        ).attest().then((AttestationOutcome o) => outcome = o),
      );
      await tester.pump(const Duration(milliseconds: 9990));
      expect(outcome, isNull);
      await tester.pump(const Duration(milliseconds: 20));
      expect(outcome?.headers, <String, String>{
        'X-Integrity-Platform': 'android',
        'X-Integrity-Error': 'PLAY_INTEGRITY_ERROR:TIMEOUT',
      });
    });
  });

  group('iOS: App Attest (§21.5)', () {
    testWidgets('no stored key: generateKey, attestKey with the hash of the '
        'challenge, the registration, the Keychain, then the assertion', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      final List<PayriffLogEntry> logs = <PayriffLogEntry>[];
      final Map<String, String> headers = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios, logs: logs).headers(),
      );
      final List<int> clientData = appAttestClientData(_challenge, testOrderId);
      expect(headers, <String, String>{
        'X-Integrity-Platform': 'ios',
        'X-App-Attest-Key-Id': 'KEY1+/=',
        'X-App-Attest-Assertion': _b64('ASSERTION-1'),
        'X-App-Attest-Client-Data': base64Encode(clientData),
      });
      expect(native.attestationCalls.map((MethodCall c) => c.method), <String>[
        'appAttestIsSupported',
        'appAttestDeleteKeyId',
        'appAttestReadKeyId',
        'appAttestGenerateKey',
        'appAttestAttestKey',
        'appAttestStoreKeyId',
        'appAttestGenerateAssertion',
      ]);
      // The 1.1 item of the host goes first, unread; then the account of
      // this host and publishable key.
      expect(
        native.named('appAttestDeleteKeyId').single.arguments,
        <String, Object?>{'account': _sandboxHost},
      );
      expect(_accounts(native, 'appAttestReadKeyId'), <String>[
        _sandboxAccount,
      ]);
      expect(_accounts(native, 'appAttestStoreKeyId'), <String>[
        _sandboxAccount,
      ]);
      final Map<Object?, Object?> attest =
          native.named('appAttestAttestKey').single.arguments
              as Map<Object?, Object?>;
      expect(attest['keyId'], 'KEY1+/=');
      expect(attest['clientDataHash'], appAttestKeyClientDataHash(_challenge));
      final Map<Object?, Object?> assertion =
          native.named('appAttestGenerateAssertion').single.arguments
              as Map<Object?, Object?>;
      expect(assertion['keyId'], 'KEY1+/=');
      expect(assertion['clientDataHash'], sha256Of(clientData));
      expect(native.keychain, <String, String>{_sandboxAccount: 'KEY1+/='});

      // The registration request (`attestation.json` → `registration`).
      final http.Request registration = backend.requests.single;
      expect(registration.method, 'POST');
      expect(
        registration.url.toString(),
        'https://sb-api.payriff.com/api/v3/client/orders/o1/app-attest-key',
      );
      expect(
        registration.body,
        '{"keyId":"KEY1+/=","attestation":"${_b64('ATTESTATION-KEY1+/=')}"}',
      );
      final Map<String, Object?> spec =
          _vectors['registration']! as Map<String, Object?>;
      expect(spec['path'], '/api/v3/client/orders/{orderId}/app-attest-key');
      expect(registration.headers['X-Public-Key'], testPublishableKey);
      expect(registration.headers['X-Client-Secret'], testClientSecret);
      expect(registration.headers['X-Client-App-Id'], testAppId);
      expect(registration.headers['Accept'], 'application/json');
      expect(registration.headers['Content-Type'], 'application/json');
      expect(registration.headers['X-Payriff-Sdk'], 'f.${Payriff.version}');
      expect(
        registration.headers.keys.map((String k) => k.toLowerCase()).toSet(),
        <String>{
          for (final Object? h in spec['headers']! as List<Object?>)
            (h! as String).split(':').first.toLowerCase(),
        },
      );
      for (final Object? name in spec['notSent']! as List<Object?>) {
        expect(
          registration.headers.containsKey(name),
          isFalse,
          reason: '$name',
        );
      }
      expect(_messages(logs), <String>[
        'Device attestation: App Attest key registered',
        'Device attestation: App Attest assertion ready',
      ]);
    });

    testWidgets('a stored key is used without a registration', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      native.keychain[_sandboxAccount] = 'STORED+/=';
      final Map<String, String> headers = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      );
      expect(headers['X-App-Attest-Key-Id'], 'STORED+/=');
      expect(native.named('appAttestGenerateKey'), isEmpty);
      expect(backend.requests, isEmpty);
    });

    testWidgets('the Keychain is per API host and publishable key', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      FakeClientBackend().install();
      native.keychain[_productionAccount] = 'PRODUCTION+/=';
      final Map<String, String> sandbox = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      );
      expect(sandbox['X-App-Attest-Key-Id'], 'KEY1+/=');
      final ClientApi production = ClientApi(
        baseUrl: const PayriffConfig().apiBaseUrl,
        publishableKey: testPublishableKey,
        clientSecret: testClientSecret,
        appId: testAppId,
        clock: FakeCardClock(),
      );
      final Map<String, String> live = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios, api: production).headers(),
      );
      expect(live['X-App-Attest-Key-Id'], 'PRODUCTION+/=');
      expect(native.keychain, <String, String>{
        _productionAccount: 'PRODUCTION+/=',
        _sandboxAccount: 'KEY1+/=',
      });
      expect(_accounts(native, 'appAttestReadKeyId'), <String>[
        _sandboxAccount,
        _productionAccount,
      ]);
      // Each host's 1.1 item, once.
      expect(_accounts(native, 'appAttestDeleteKeyId'), <String>[
        _sandboxHost,
        'api.payriff.com',
      ]);
    });

    testWidgets('iosErrors: unsupported, DCError codes, the registration, and '
        'anything else; a failed registration stores nothing', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      Future<String?> reason() async => (await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      ))['X-Integrity-Error'];

      native.appAttestSupported = false;
      expect(await reason(), 'APP_ATTEST_UNSUPPORTED');
      native.appAttestSupported = PlatformException(code: 'x');
      expect(await reason(), 'APP_ATTEST_ERROR:UNKNOWN');
      native.appAttestSupported = true;

      native.generateKeyReplies.add(<String, Object?>{'dcError': 1});
      expect(await reason(), 'APP_ATTEST_ERROR:1');
      native.generateKeyReplies.add(<String, Object?>{'error': 'unknown'});
      expect(await reason(), 'APP_ATTEST_ERROR:UNKNOWN');
      native.attestKeyReplies.add(<String, Object?>{'dcError': 4});
      expect(await reason(), 'APP_ATTEST_ERROR:4');
      native.attestKeyReplies.add(MissingPluginException());
      expect(await reason(), 'APP_ATTEST_ERROR:UNKNOWN');
      expect(backend.requests, isEmpty);

      backend.registrationAnswers.addAll(<(int, String)?>[
        (403, '14030'),
        (500, '01000'),
        (200, '01000'),
        (401, '00000'),
        null,
      ]);
      expect(await reason(), 'APP_ATTEST_ERROR:REGISTRATION_REJECTED');
      expect(await reason(), 'APP_ATTEST_ERROR:REGISTRATION_FAILED');
      expect(await reason(), 'APP_ATTEST_ERROR:REGISTRATION_FAILED');
      expect(await reason(), 'APP_ATTEST_ERROR:REGISTRATION_FAILED');
      expect(await reason(), 'APP_ATTEST_ERROR:REGISTRATION_FAILED');
      expect(backend.to('/app-attest-key'), hasLength(5));
      expect(native.keychain, isEmpty);
      expect(native.named('appAttestStoreKeyId'), isEmpty);
      expect(native.named('appAttestGenerateAssertion'), isEmpty);

      native.keychain[_sandboxAccount] = 'STORED+/=';
      native.assertionReplies.add(<String, Object?>{'dcError': 2});
      expect(await reason(), 'APP_ATTEST_ERROR:2');
      native.assertionReplies.add(<String, Object?>{'assertion': Uint8List(0)});
      expect(await reason(), 'APP_ATTEST_ERROR:UNKNOWN');
    });

    testWidgets('invalidKey: the stored keyId is deleted and one new key is '
        'registered, then the assertion is made again', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      native.keychain[_sandboxAccount] = 'GONE+/=';
      native.assertionReplies.add(<String, Object?>{
        'dcError': dcErrorInvalidKey,
      });
      final Map<String, String> headers = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      );
      expect(headers['X-App-Attest-Key-Id'], 'KEY1+/=');
      expect(headers['X-App-Attest-Assertion'], _b64('ASSERTION-2'));
      expect(native.attestationCalls.map((MethodCall c) => c.method), <String>[
        'appAttestIsSupported',
        'appAttestDeleteKeyId',
        'appAttestReadKeyId',
        'appAttestGenerateAssertion',
        'appAttestDeleteKeyId',
        'appAttestGenerateKey',
        'appAttestAttestKey',
        'appAttestStoreKeyId',
        'appAttestGenerateAssertion',
      ]);
      expect(
        native.named('appAttestDeleteKeyId').map((MethodCall c) => c.arguments),
        <Map<String, Object?>>[
          <String, Object?>{'account': _sandboxHost},
          <String, Object?>{'account': _sandboxAccount, 'keyId': 'GONE+/='},
        ],
      );
      expect(native.keychain, <String, String>{_sandboxAccount: 'KEY1+/='});
      expect(backend.to('/app-attest-key'), hasLength(1));

      // Only once: a second invalidKey is the answer.
      native.assertionReplies.addAll(<Object?>[
        <String, Object?>{'dcError': dcErrorInvalidKey},
        <String, Object?>{'dcError': dcErrorInvalidKey},
      ]);
      final Map<String, String> again = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      );
      expect(again['X-Integrity-Error'], 'APP_ATTEST_ERROR:3');
      expect(native.named('appAttestGenerateKey'), hasLength(2));
      expect(backend.to('/app-attest-key'), hasLength(2));
    });

    testWidgets('no assertion within 10 s: TIMEOUT; a registration that '
        'finishes later is still stored', (WidgetTester tester) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      final List<PayriffLogEntry> logs = <PayriffLogEntry>[];
      final Completer<Object?> attestKey = Completer<Object?>();
      native.attestKeyReplies.add(attestKey.future);
      AttestationOutcome? outcome;
      unawaited(
        _attester(
          AttestationPlatform.ios,
          logs: logs,
        ).attest().then((AttestationOutcome o) => outcome = o),
      );
      await tester.pump(const Duration(milliseconds: 9990));
      expect(outcome, isNull);
      await tester.pump(const Duration(milliseconds: 20));
      expect(outcome?.headers, <String, String>{
        'X-Integrity-Platform': 'ios',
        'X-Integrity-Error': 'APP_ATTEST_ERROR:TIMEOUT',
      });
      expect(native.keychain, isEmpty);

      attestKey.complete(<String, Object?>{
        'attestation': utf8.encode('ATTESTATION-KEY1+/='),
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(backend.to('/app-attest-key'), hasLength(1));
      expect(native.keychain, <String, String>{_sandboxAccount: 'KEY1+/='});
      expect(_messages(logs), <String>[
        'Device attestation: App Attest key registered',
      ]);
      // No late assertion: the step had given up.
      expect(native.named('appAttestGenerateAssertion'), isEmpty);
    });

    testWidgets('one registration at a time per account: a second step '
        'waits for the one in flight', (WidgetTester tester) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      final Completer<Object?> attestKey = Completer<Object?>();
      native.attestKeyReplies.add(attestKey.future);
      final Future<Map<String, String>> first = _attester(
        AttestationPlatform.ios,
      ).headers();
      await tester.pump(const Duration(milliseconds: 100));
      final Future<Map<String, String>> second = _attester(
        AttestationPlatform.ios,
      ).headers();
      await tester.pump(const Duration(milliseconds: 100));
      attestKey.complete(<String, Object?>{
        'attestation': utf8.encode('ATTESTATION-KEY1+/='),
      });
      final Map<String, String> a = await _pumpStep(tester, first);
      final Map<String, String> b = await _pumpStep(tester, second);
      expect(a['X-App-Attest-Key-Id'], 'KEY1+/=');
      expect(b['X-App-Attest-Key-Id'], 'KEY1+/=');
      expect(native.named('appAttestGenerateKey'), hasLength(1));
      expect(backend.to('/app-attest-key'), hasLength(1));
      expect(<String?>{
        a['X-App-Attest-Assertion'],
        b['X-App-Attest-Assertion'],
      }, hasLength(2));
    });

    testWidgets('the 1.1 item (account = the bare host) is deleted unread '
        'before the first lookup, once per process, and never used', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      native.keychain[_sandboxHost] = 'LEGACY+/=';
      final Map<String, String> headers = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      );
      // A new key for this publishable key: one registration per install.
      expect(headers['X-App-Attest-Key-Id'], 'KEY1+/=');
      expect(backend.to('/app-attest-key'), hasLength(1));
      expect(native.keychain, <String, String>{_sandboxAccount: 'KEY1+/='});
      // Deleted through the plugin's delete call without a keyId, so the
      // plugin never reads it, and before the first lookup.
      final List<String> methods = native.attestationCalls
          .map((MethodCall c) => c.method)
          .toList();
      expect(
        methods.indexOf('appAttestDeleteKeyId'),
        lessThan(methods.indexOf('appAttestReadKeyId')),
      );
      expect(
        native.named('appAttestDeleteKeyId').single.arguments,
        <String, Object?>{'account': _sandboxHost},
      );
      // Never read and never used.
      expect(
        _accounts(native, 'appAttestReadKeyId'),
        isNot(contains(_sandboxHost)),
      );
      for (final MethodCall c in native.attestationCalls) {
        final Object? arguments = c.arguments;
        if (arguments is Map) {
          expect(arguments['keyId'], isNot('LEGACY+/='), reason: c.method);
        }
      }
      for (final http.Request r in backend.requests) {
        expect(r.body, isNot(contains('LEGACY')));
      }

      // Once per process and host: a second payment's lookup does not
      // delete again.
      final Map<String, String> again = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      );
      expect(again['X-App-Attest-Key-Id'], 'KEY1+/=');
      expect(native.named('appAttestDeleteKeyId'), hasLength(1));
      expect(_accounts(native, 'appAttestReadKeyId'), <String>[
        _sandboxAccount,
        _sandboxAccount,
      ]);

      // A new process deletes it again, and keeps the 1.2 key.
      Payriff.debugReset();
      native.keychain[_sandboxHost] = 'LEGACY+/=';
      final Map<String, String> restarted = await _pumpStep(
        tester,
        _attester(AttestationPlatform.ios).headers(),
      );
      expect(restarted['X-App-Attest-Key-Id'], 'KEY1+/=');
      expect(_accounts(native, 'appAttestDeleteKeyId'), <String>[
        _sandboxHost,
        _sandboxHost,
      ]);
      expect(native.keychain, <String, String>{_sandboxAccount: 'KEY1+/='});
      expect(backend.to('/app-attest-key'), hasLength(1));
    });

    testWidgets('two publishable keys on one host: two accounts, two keys, '
        'two registrations, one deletion of the 1.1 item', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()..install();
      const String otherKey = 'pr_pk_live_OTHER';
      final String otherAccount = appAttestKeychainAccount(
        _sandboxHost,
        otherKey,
      );
      final ClientApi other = ClientApi(
        baseUrl: const PayriffConfig(
          environment: PayriffEnvironment.sandbox,
        ).apiBaseUrl,
        publishableKey: otherKey,
        clientSecret: testClientSecret,
        appId: testAppId,
        clock: FakeCardClock(),
      );
      // Both at once: a registration in flight is shared per account, not
      // per host.
      final Future<Map<String, String>> first = _attester(
        AttestationPlatform.ios,
      ).headers();
      final Future<Map<String, String>> second = _attester(
        AttestationPlatform.ios,
        api: other,
      ).headers();
      final Map<String, String> a = await _pumpStep(tester, first);
      final Map<String, String> b = await _pumpStep(tester, second);
      expect(native.named('appAttestGenerateKey'), hasLength(2));
      expect(a['X-App-Attest-Key-Id'], isNot(b['X-App-Attest-Key-Id']));
      expect(native.keychain, <String, String>{
        _sandboxAccount: a['X-App-Attest-Key-Id']!,
        otherAccount: b['X-App-Attest-Key-Id']!,
      });
      final List<http.Request> registrations = backend.to('/app-attest-key');
      expect(registrations, hasLength(2));
      expect(
        registrations
            .map((http.Request r) => r.headers['X-Public-Key'])
            .toSet(),
        <String>{testPublishableKey, otherKey},
      );
      expect(_accounts(native, 'appAttestDeleteKeyId'), <String>[_sandboxHost]);
      expect(_accounts(native, 'appAttestReadKeyId').toSet(), <String>{
        _sandboxAccount,
        otherAccount,
      });
    });
  });

  group('card payments', () {
    testWidgets('without the order field nothing changes: no attestation '
        'header and no attestation call', (WidgetTester tester) async {
      final _Card run = await _card(tester, field: null);
      final PayriffResult result = await pumpUntilDone(tester, run.confirm());
      expect(result, isA<PayriffResultSuccess>());
      final http.Request pay = run.backend.to('/pay').single;
      expect(
        pay.headers.keys.map((String k) => k.toLowerCase()).toSet(),
        <String>{
          'accept',
          'x-public-key',
          'x-client-secret',
          'x-client-app-id',
          'x-payriff-sdk',
          'content-type',
          'x-secret-key',
          'x-idempotency-key',
        },
      );
      expect(run.native.attestationCalls, isEmpty);
      expect(
        run.messages.where((String m) => m.startsWith('Device attestation')),
        <String>['Device attestation: not requested'],
      );
    });

    testWidgets('mode off is no field', (WidgetTester tester) async {
      final _Card run = await _card(
        tester,
        field: <String, Object?>{'mode': 'Off', 'challenge': _challenge},
      );
      await pumpUntilDone(tester, run.confirm());
      expect(_attestationHeaders(run.backend.to('/pay').single), isEmpty);
      expect(run.native.attestationCalls, isEmpty);
    });

    testWidgets('Android: every /pay attempt carries a fresh token, the 429 '
        'and the network retries too, with the same bytes and key', (
      WidgetTester tester,
    ) async {
      final FakeClientBackend backend = FakeClientBackend()
        ..payFailures.addAll(<int>[429, 0]);
      final _Card run = await _card(tester, backend: backend);
      final PayriffResult result = await pumpUntilDone(tester, run.confirm());
      expect(result, isA<PayriffResultSuccess>());
      final List<http.Request> pays = backend.to('/pay');
      expect(pays, hasLength(3));
      expect(pays.map(_attestationHeaders).toList(), <Map<String, String>>[
        for (int n = 1; n <= 3; n++)
          <String, String>{
            'x-integrity-platform': 'android',
            'x-integrity-token': 'TOKEN-$n.$n',
          },
      ]);
      expect(
        pays.map((http.Request r) => r.headers['X-Idempotency-Key']).toSet(),
        hasLength(1),
      );
      expect(pays.map((http.Request r) => r.body).toSet(), hasLength(1));
      expect(pays.first.headers['x-secret-key'], 'WRAPPED+/=');
      final List<MethodCall> tokens = run.native.named('playIntegrityToken');
      expect(tokens, hasLength(3));
      for (final MethodCall call in tokens) {
        expect(call.arguments, <String, Object?>{
          'cloudProjectNumber': 123456789012,
          'requestHash': playIntegrityRequestHash(_challenge, testOrderId),
        });
      }
      expect(
        run.messages.where((String m) => m.startsWith('Device attestation')),
        List<String>.filled(
          3,
          'Device attestation: Play Integrity token ready',
        ),
      );
      _expectNoAttestationSecrets(run.logs);
    }, variant: _android);

    testWidgets('Android: a failed attestation goes out as X-Integrity-Error '
        'and the payment goes on', (WidgetTester tester) async {
      final NativeCalls native = NativeCalls()
        ..playIntegrityReplies.add(<String, Object?>{
          'error': 'PLAY_SERVICES_UNAVAILABLE',
        });
      final _Card run = await _card(tester, native: native);
      final PayriffResult result = await pumpUntilDone(tester, run.confirm());
      expect(result, isA<PayriffResultSuccess>());
      expect(
        _attestationHeaders(run.backend.to('/pay').single),
        <String, String>{
          'x-integrity-platform': 'android',
          'x-integrity-error': 'PLAY_SERVICES_UNAVAILABLE',
        },
      );
      expect(
        run.messages,
        contains('Device attestation failed: PLAY_SERVICES_UNAVAILABLE'),
      );
    }, variant: _android);

    testWidgets('Android: a token that takes over 10 s does not hold the '
        'payment: TIMEOUT and /pay at 10 s', (WidgetTester tester) async {
      final NativeCalls native = NativeCalls()
        ..playIntegrityReplies.add(Completer<Object?>().future);
      final _Card run = await _card(tester, native: native);
      final PayriffResult result = await pumpUntilDone(tester, run.confirm());
      expect(result, isA<PayriffResultSuccess>());
      expect(
        _attestationHeaders(run.backend.to('/pay').single),
        <String, String>{
          'x-integrity-platform': 'android',
          'x-integrity-error': 'PLAY_INTEGRITY_ERROR:TIMEOUT',
        },
      );
    }, variant: _android);

    testWidgets('iOS: the first payment registers the key, then every attempt '
        'carries a fresh assertion', (WidgetTester tester) async {
      final FakeClientBackend backend = FakeClientBackend()
        ..payFailures.addAll(<int>[429, 0]);
      final _Card run = await _card(tester, backend: backend);
      final PayriffResult result = await pumpUntilDone(tester, run.confirm());
      expect(result, isA<PayriffResultSuccess>());
      expect(
        backend.requests.map((http.Request r) => '${r.method} ${r.url.path}'),
        <String>[
          'GET /api/v3/client/orders/o1',
          'POST /api/v3/client/orders/o1/app-attest-key',
          'POST /api/v3/client/orders/o1/pay',
          'POST /api/v3/client/orders/o1/pay',
          'POST /api/v3/client/orders/o1/pay',
          'GET /api/v3/client/orders/o1/status',
        ],
      );
      final List<http.Request> pays = backend.to('/pay');
      final String clientData = base64Encode(
        appAttestClientData(_challenge, testOrderId),
      );
      expect(pays.map(_attestationHeaders).toList(), <Map<String, String>>[
        for (int n = 1; n <= 3; n++)
          <String, String>{
            'x-integrity-platform': 'ios',
            'x-app-attest-key-id': 'KEY1+/=',
            'x-app-attest-assertion': _b64('ASSERTION-$n'),
            'x-app-attest-client-data': clientData,
          },
      ]);
      expect(
        pays.map((http.Request r) => r.headers['X-Idempotency-Key']).toSet(),
        hasLength(1),
      );
      expect(run.native.keychain, <String, String>{_sandboxAccount: 'KEY1+/='});
      expect(
        run.messages.where((String m) => m.startsWith('Device attestation')),
        <String>[
          'Device attestation: App Attest key registered',
          ...List<String>.filled(
            3,
            'Device attestation: App Attest assertion ready',
          ),
        ],
      );
      _expectNoAttestationSecrets(run.logs);
    }, variant: _ios);

    testWidgets('the debug HTTP lines show the attestation headers as '
        '<redacted> and the challenge as ***', (WidgetTester tester) async {
      final _Card run = await _card(tester);
      await pumpUntilDone(tester, run.confirm());
      final String payRequest = run.messages.firstWhere(
        (String m) => m.startsWith('HTTP request') && m.contains('/pay"'),
      );
      expect(payRequest, contains('"X-Integrity-Token": "<redacted>"'));
      expect(payRequest, contains('"X-Integrity-Platform": "android"'));
      final String order = run.messages.firstWhere(
        (String m) =>
            m.startsWith('HTTP response') && m.contains('mobileAttestation'),
      );
      expect(order, contains('"challenge": "***(43)"'));
      expect(order, contains('"androidCloudProjectNumber": "123456789012"'));
      _expectNoAttestationSecrets(run.logs);
    }, variant: _android);

    testWidgets('iOS: the debug HTTP lines hide the keyId, the assertion, the '
        'client data and the registration body', (WidgetTester tester) async {
      final _Card run = await _card(tester);
      await pumpUntilDone(tester, run.confirm());
      final String payRequest = run.messages.firstWhere(
        (String m) => m.startsWith('HTTP request') && m.contains('/pay"'),
      );
      for (final String header in <String>[
        'X-App-Attest-Key-Id',
        'X-App-Attest-Assertion',
        'X-App-Attest-Client-Data',
      ]) {
        expect(payRequest, contains('"$header": "<redacted>"'));
      }
      final String registration = run.messages.firstWhere(
        (String m) =>
            m.startsWith('HTTP request') && m.contains('app-attest-key'),
      );
      expect(registration, contains('"keyId": "***(7)"'));
      expect(registration, contains('"attestation": "***('));
      _expectNoAttestationSecrets(run.logs);
    }, variant: _ios);
  });

  group('payErrors (§21.6)', () {
    for (final Map<String, Object?> c in _section('payErrors')) {
      for (final String platform in <String>['android', 'ios']) {
        final Map<String, Object?>? expected =
            c[platform] as Map<String, Object?>?;
        if (expected == null) continue;
        testWidgets('${c['name']} on $platform', (WidgetTester tester) async {
          final Map<String, Object?> body = c['body']! as Map<String, Object?>;
          final int status = c['status']! as int;
          final FakeClientBackend backend = FakeClientBackend();
          backend.payRejections.add((status, body));
          if (c['name'] == '14031 again after the retry') {
            backend.payRejections.add((status, body));
          }
          final _Card run = await _card(tester, backend: backend);
          final PayriffResult result = await pumpUntilDone(
            tester,
            run.confirm(),
          );
          final List<http.Request> pays = backend.to('/pay');
          if (expected['result'] == null) {
            // 14031 once on iOS: a new key, one more /pay with the same bytes
            // and idempotency key, and a fresh assertion.
            expect(result, isA<PayriffResultSuccess>());
            expect(pays, hasLength(2));
            expect(
              pays.map((http.Request r) => r.headers['X-Idempotency-Key']),
              everyElement(pays.first.headers['X-Idempotency-Key']),
            );
            expect(pays.map((http.Request r) => r.body).toSet(), hasLength(1));
            expect(
              pays.map((http.Request r) => r.headers['X-App-Attest-Key-Id']),
              <String>['KEY1+/=', 'KEY2+/='],
            );
            expect(
              pays.map((http.Request r) => r.headers['X-App-Attest-Assertion']),
              <String>[_b64('ASSERTION-1'), _b64('ASSERTION-2')],
            );
            expect(
              run.native
                  .named('appAttestDeleteKeyId')
                  .map((MethodCall c) => c.arguments),
              <Map<String, Object?>>[
                <String, Object?>{'account': _sandboxHost},
                <String, Object?>{
                  'account': _sandboxAccount,
                  'keyId': 'KEY1+/=',
                },
              ],
            );
            expect(run.native.keychain, <String, String>{
              _sandboxAccount: 'KEY2+/=',
            });
            expect(backend.to('/app-attest-key'), hasLength(2));
            return;
          }
          final PayriffError error = result.error!;
          expect(result, isA<PayriffResultFailed>());
          expect(error.code.value, expected['error']);
          expect(error.httpStatus, status);
          expect(error.payriffCode, body['code']);
          expect(error.isFatal, isFalse);
          if (error.code == PayriffErrorCode.deviceCompromised) {
            expect(error.message, _cardHolderMessage);
            expect(error.isRetryable, isFalse);
          } else {
            // The §16.3 mapping, with the server's message.
            expect(error.message, body['message']);
            expect(error.isRetryable, isTrue);
          }
          expect(
            pays,
            hasLength(c['name'] == '14031 again after the retry' ? 2 : 1),
          );
          if (body['code'] == '14032') {
            expect(
              run.logs.where(
                (PayriffLogEntry e) =>
                    e.level == PayriffLogLevel.warning &&
                    e.message ==
                        'Payriff requires device attestation for this '
                            'payment (14032).',
              ),
              hasLength(1),
            );
          }
          // The card was sent: its values are cleared.
          expect(run.controller.isComplete, isFalse);
        }, variant: platform == 'ios' ? _ios : _android);
      }
    }

    testWidgets('14030 also without the order field', (
      WidgetTester tester,
    ) async {
      final FakeClientBackend backend = FakeClientBackend();
      backend.payRejections.add((
        403,
        <String, Object?>{'code': '14030', 'message': 'Device integrity'},
      ));
      final _Card run = await _card(tester, field: null, backend: backend);
      final PayriffResult result = await pumpUntilDone(tester, run.confirm());
      expect(result.error?.code, PayriffErrorCode.deviceCompromised);
      expect(run.native.attestationCalls, isEmpty);
    });

    testWidgets('14031 without attestation on iOS is the §16.3 mapping', (
      WidgetTester tester,
    ) async {
      final FakeClientBackend backend = FakeClientBackend();
      backend.payRejections.add((
        403,
        <String, Object?>{'code': '14031', 'message': 'App Attest key unknown'},
      ));
      final _Card run = await _card(tester, field: null, backend: backend);
      final PayriffResult result = await pumpUntilDone(tester, run.confirm());
      expect(result.error?.code, PayriffErrorCode.paymentFailed);
      expect(backend.to('/pay'), hasLength(1));
    }, variant: _ios);

    testWidgets('the payment view after 14030: deviceNotSupported, Pay stays '
        'disabled, one result', (WidgetTester tester) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend = FakeClientBackend()
        ..mobileAttestation = _field
        ..install();
      backend.payRejections.add((
        403,
        <String, Object?>{'code': '14030', 'message': 'Device integrity'},
      ));
      Payriff.configure(_cardConfig);
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final List<PayriffResult> results = <PayriffResult>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PayriffPaymentView(
              orderId: testOrderId,
              clientSecret: testClientSecret,
              language: PayriffLanguage.en,
              onResult: results.add,
            ),
          ),
        ),
      );
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await fillCard(tester, holder: 'ELLEN CARTER');
      await tester.tap(find.byKey(paymentViewPayButtonKey));
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(results, hasLength(1));
      expect(results.single.error?.code, PayriffErrorCode.deviceCompromised);
      expect(results.single.error?.message, _cardHolderMessage);
      expect(
        tester.widget<Text>(find.byKey(paymentViewErrorKey)).data,
        "Card payments aren't available on this device for security reasons",
      );
      await fillCard(tester, holder: 'ELLEN CARTER');
      await tester.tap(find.byKey(paymentViewPayButtonKey));
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(results, hasLength(1));
      expect(backend.to('/pay'), hasLength(1));
      expect(native.named('playIntegrityToken'), hasLength(1));
    }, variant: _android);
  });

  group('wallets', () {
    const PayriffConfig googleConfig = PayriffConfig(
      environment: PayriffEnvironment.sandbox,
      publishableKey: testPublishableKey,
      enableLogging: true,
      googlePay: PayriffGooglePayConfig(merchantName: 'Shop'),
    );
    const PayriffConfig appleConfig = PayriffConfig(
      environment: PayriffEnvironment.sandbox,
      publishableKey: testPublishableKey,
      enableLogging: true,
      applePay: PayriffApplePayConfig(
        merchantIdentifier: 'merchant.com.example.shop',
      ),
    );

    const Key body = ValueKey<String>('body');

    PayriffClientOrder order(WalletKind kind) => PayriffClientOrder.fromPayload(
      <String, Object?>{
        'orderId': testOrderId,
        'amount': 10.5,
        'currency': 'AZN',
        'status': 'CREATED',
        'paymentMethods': <String>['CARD', kind.method],
        'googlePay': kind == WalletKind.googlePay ? testGooglePayGateway : null,
      },
      requestedOrderId: testOrderId,
    );

    Future<(NativeCalls, FakeClientBackend, List<PayriffLogEntry>)> start(
      WidgetTester tester,
      PayriffConfig config, {
      FakeClientBackend? backend,
    }) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend api = (backend ?? FakeClientBackend())..install();
      final List<PayriffLogEntry> logs = _listenToLogs();
      Payriff.configure(config);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: SizedBox.expand(key: body)),
        ),
      );
      return (native, api, logs);
    }

    Future<PayriffResult?> pay(
      WidgetTester tester,
      WalletKind kind, {
      AttestationRequest? attestation,
    }) => pumpUntilDone(
      tester,
      payWithWallet(
        tester.element(find.byKey(body)),
        kind: kind,
        order: order(kind),
        attestation: attestation,
        orderId: testOrderId,
        clientSecret: testClientSecret,
      ),
    );

    testWidgets('Google Pay: the token request carries fresh tokens on the 429 '
        'retry, with the same wallet token and idempotency key', (
      WidgetTester tester,
    ) async {
      final FakeClientBackend backend = FakeClientBackend()
        ..payFailures.add(429);
      final (NativeCalls native, _, List<PayriffLogEntry> logs) = await start(
        tester,
        googleConfig,
        backend: backend,
      );
      final PayriffResult? result = await pay(
        tester,
        WalletKind.googlePay,
        attestation: _request,
      );
      expect(result, isA<PayriffResultSuccess>());
      final List<http.Request> pays = backend.to('/pay');
      expect(pays.map(_attestationHeaders).toList(), <Map<String, String>>[
        for (int n = 1; n <= 2; n++)
          <String, String>{
            'x-integrity-platform': 'android',
            'x-integrity-token': 'TOKEN-$n.$n',
          },
      ]);
      expect(pays.map((http.Request r) => r.body).toSet(), hasLength(1));
      expect(
        pays.map((http.Request r) => r.headers['X-Idempotency-Key']).toSet(),
        hasLength(1),
      );
      expect(pays.first.headers.containsKey('x-secret-key'), isFalse);
      expect(native.named('playIntegrityToken'), hasLength(2));
      _expectNoAttestationSecrets(logs);
    }, variant: _android);

    testWidgets('Google Pay without the order field: unchanged', (
      WidgetTester tester,
    ) async {
      final (
        NativeCalls native,
        FakeClientBackend backend,
        List<PayriffLogEntry> logs,
      ) = await start(
        tester,
        googleConfig,
      );
      await pay(tester, WalletKind.googlePay);
      expect(_attestationHeaders(backend.to('/pay').single), isEmpty);
      expect(native.attestationCalls, isEmpty);
      expect(_messages(logs), contains('Device attestation: not requested'));
    }, variant: _android);

    testWidgets('Google Pay: 14030 is DEVICE_COMPROMISED', (
      WidgetTester tester,
    ) async {
      final FakeClientBackend backend = FakeClientBackend();
      backend.payRejections.add((
        403,
        <String, Object?>{'code': '14030', 'message': 'Device integrity'},
      ));
      await start(tester, googleConfig, backend: backend);
      final PayriffResult? result = await pay(
        tester,
        WalletKind.googlePay,
        attestation: _request,
      );
      expect(result?.error?.code, PayriffErrorCode.deviceCompromised);
      expect(result?.error?.payriffCode, '14030');
    }, variant: _android);

    testWidgets('Apple Pay: the key is registered and /pay carries the '
        'assertion', (WidgetTester tester) async {
      final (
        NativeCalls native,
        FakeClientBackend backend,
        List<PayriffLogEntry> logs,
      ) = await start(
        tester,
        appleConfig,
      );
      final PayriffResult? result = await pay(
        tester,
        WalletKind.applePay,
        attestation: _request,
      );
      expect(result, isA<PayriffResultSuccess>());
      expect(_attestationHeaders(backend.to('/pay').single), <String, String>{
        'x-integrity-platform': 'ios',
        'x-app-attest-key-id': 'KEY1+/=',
        'x-app-attest-assertion': _b64('ASSERTION-1'),
        'x-app-attest-client-data': base64Encode(
          appAttestClientData(_challenge, testOrderId),
        ),
      });
      expect(backend.to('/app-attest-key'), hasLength(1));
      expect(native.named('applePayComplete'), hasLength(1));
      _expectNoAttestationSecrets(logs);
    }, variant: _ios);

    testWidgets('the payment view\'s order read prepares Play Integrity and '
        'gives its field to the Google Pay payment', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..install();
      final FakeClientBackend backend =
          FakeClientBackend(
              paymentMethods: const <String>['CARD', 'GOOGLE_PAY'],
              googlePay: testGooglePayGateway,
            )
            ..mobileAttestation = _field
            ..install();
      final FakePlatformViews views = FakePlatformViews()..install();
      Payriff.configure(googleConfig);
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final List<PayriffResult> results = <PayriffResult>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PayriffPaymentView(
              orderId: testOrderId,
              clientSecret: testClientSecret,
              language: PayriffLanguage.en,
              onResult: results.add,
            ),
          ),
        ),
      );
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(
        native.named('playIntegrityPrepare').single.arguments,
        <String, Object?>{'cloudProjectNumber': 123456789012},
      );
      await views.tap(views.live('payriff/google_pay_button').single);
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(results.single, isA<PayriffResultSuccess>());
      expect(_attestationHeaders(backend.to('/pay').single), <String, String>{
        'x-integrity-platform': 'android',
        'x-integrity-token': 'TOKEN-1.1',
      });
    }, variant: _android);

    testWidgets('PayriffGooglePayButton gives its read\'s field to the '
        'payment', (WidgetTester tester) async {
      NativeCalls().install();
      final FakeClientBackend backend =
          FakeClientBackend(
              paymentMethods: const <String>['CARD', 'GOOGLE_PAY'],
              googlePay: testGooglePayGateway,
            )
            ..mobileAttestation = _field
            ..install();
      final FakePlatformViews views = FakePlatformViews()..install();
      Payriff.configure(googleConfig);
      final List<PayriffResult> results = <PayriffResult>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PayriffGooglePayButton(
              orderId: testOrderId,
              clientSecret: testClientSecret,
              onResult: results.add,
            ),
          ),
        ),
      );
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await views.tap(views.live('payriff/google_pay_button').single);
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(results.single, isA<PayriffResultSuccess>());
      expect(
        _attestationHeaders(backend.to('/pay').single)['x-integrity-token'],
        'TOKEN-1.1',
      );
    }, variant: _android);
  });

  group('warm-up (§21.2)', () {
    Future<NativeCalls> read(
      WidgetTester tester, {
      Object? field = _field,
      String status = 'CREATED',
      bool internal = true,
      NativeCalls? native,
    }) async {
      final NativeCalls calls = (native ?? NativeCalls())..install();
      FakeClientBackend(orderStatus: status)
        ..mobileAttestation = field
        ..install();
      Payriff.configure(_cardConfig);
      if (internal) {
        final ({AttestationRequest? attestation, PayriffClientOrder order})
        read = await _pumpStep(
          tester,
          retrieveOrderForPayment(
            orderId: testOrderId,
            clientSecret: testClientSecret,
          ),
        );
        expect(read.attestation, field == null ? isNull : isNotNull);
      } else {
        await _pumpStep(
          tester,
          Payriff.retrieveOrder(
            orderId: testOrderId,
            clientSecret: testClientSecret,
          ),
        );
      }
      await tester.pump(const Duration(milliseconds: 500));
      return calls;
    }

    testWidgets('Android: the read of an open order that asks for it '
        'prepares the provider of its project number', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = await read(tester);
      expect(native.attestationCalls.single.method, 'playIntegrityPrepare');
      expect(native.attestationCalls.single.arguments, <String, Object?>{
        'cloudProjectNumber': 123456789012,
      });
    }, variant: _android);

    testWidgets('no warm-up without the field, without a project number, for '
        'a closed order, or for the public retrieveOrder', (
      WidgetTester tester,
    ) async {
      expect((await read(tester, field: null)).attestationCalls, isEmpty);
      expect(
        (await read(
          tester,
          field: <String, Object?>{'challenge': _challenge},
        )).attestationCalls,
        isEmpty,
      );
      expect(
        (await read(tester, status: 'APPROVED')).attestationCalls,
        isEmpty,
      );
      expect((await read(tester, internal: false)).attestationCalls, isEmpty);
    }, variant: _android);

    testWidgets('iOS: the read registers the key when none is stored, and a '
        'payment meanwhile waits for that registration', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls();
      // A 1.1 item: deleted before the warm-up's lookup, never used.
      native.keychain[_sandboxHost] = 'LEGACY+/=';
      final Completer<Object?> attestKey = Completer<Object?>();
      native.attestKeyReplies.add(attestKey.future);
      await read(tester, native: native);
      expect(native.named('appAttestGenerateKey'), hasLength(1));
      expect(native.keychain.containsKey(_sandboxHost), isFalse);
      expect(_accounts(native, 'appAttestReadKeyId'), <String>[
        _sandboxAccount,
      ]);
      // A payment's step joins the registration in flight.
      final Future<Map<String, String>> step = _attester(
        AttestationPlatform.ios,
      ).headers();
      await tester.pump(const Duration(milliseconds: 100));
      attestKey.complete(<String, Object?>{
        'attestation': utf8.encode('ATTESTATION-KEY1+/='),
      });
      final Map<String, String> headers = await _pumpStep(tester, step);
      expect(headers['X-App-Attest-Key-Id'], 'KEY1+/=');
      expect(native.named('appAttestGenerateKey'), hasLength(1));
      expect(native.keychain, <String, String>{_sandboxAccount: 'KEY1+/='});
      // The warm-up and the payment share one deletion of the 1.1 item.
      expect(_accounts(native, 'appAttestDeleteKeyId'), <String>[_sandboxHost]);

      // With a stored key, a read registers nothing.
      await read(tester, native: native);
      expect(native.named('appAttestGenerateKey'), hasLength(1));
    }, variant: _ios);

    testWidgets('iOS: no warm-up where App Attest is unsupported', (
      WidgetTester tester,
    ) async {
      final NativeCalls native = NativeCalls()..appAttestSupported = false;
      await read(tester, native: native);
      expect(native.attestationCalls.map((MethodCall c) => c.method), <String>[
        'appAttestIsSupported',
      ]);
    }, variant: _ios);
  });

  group('logging (§21.8)', () {
    test('the four attestation headers show as <redacted>', () {
      expect(
        redactHeaders(<String, String>{
          'X-Integrity-Platform': 'ios',
          'X-Integrity-Token': 'eyJhbGciOi.TOKEN',
          'X-Integrity-Error': 'PLAY_INTEGRITY_ERROR:-3',
          'X-App-Attest-Key-Id': 'S2V5SWQ=',
          'X-App-Attest-Assertion': 'QVNTRVJUSU9O',
          'X-App-Attest-Client-Data': 'eyJjaGFsbGVuZ2UiOiJB',
        }),
        <String, String>{
          'X-App-Attest-Assertion': '<redacted>',
          'X-App-Attest-Client-Data': '<redacted>',
          'X-App-Attest-Key-Id': '<redacted>',
          'X-Integrity-Error': 'PLAY_INTEGRITY_ERROR:-3',
          'X-Integrity-Platform': 'ios',
          'X-Integrity-Token': '<redacted>',
        },
      );
    });

    test('the challenge, keyId and attestation never show in bodies', () {
      expect(
        redactBody(
          jsonEncode(<String, Object?>{
            'payload': <String, Object?>{'mobileAttestation': _field},
            'keyId': 'S2V5SWQ=',
            'attestation': 'o2NmbXQ=',
          }),
        ),
        <String, Object?>{
          'payload': <String, Object?>{
            'mobileAttestation': <String, Object?>{
              'mode': 'enforce',
              'challenge': '***(43)',
              'androidCloudProjectNumber': '123456789012',
            },
          },
          'keyId': '***(8)',
          'attestation': '***(8)',
        },
      );
    });
  });
}

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:payriff/payriff.dart';
import 'package:payriff/src/card/card_form.dart';
import 'package:payriff/src/internal/card/card_clock.dart';
import 'package:payriff/src/internal/card/client_api.dart';

/// The card flow's test keys.
const String testPublishableKey = 'pr_pk_live_TEST';
const String testClientSecret = 'pr_cs_TEST';
const String testAppId = 'com.payriff.example.ios';
const String testOrderId = 'o1';

/// The wallet tokens of `wallet.json` → `payRequests` (CONTRACT §17.7).
const String testGooglePayToken =
    '{"signature":"MEQCIFakeSignature","intermediateSigningKey":{"signedKey":'
    r'"{\"keyValue\":\"MFkwEwYH\",\"keyExpiration\":\"1700000000000\"}",'
    '"signatures":["MEUCIFake"]},"protocolVersion":"ECv2","signedMessage":'
    r'"{\"encryptedMessage\":\"ZmFrZQ\",\"ephemeralPublicKey\":\"BOdo\",'
    r'\"tag\":\"dGFn\"}"}';
const String testApplePayToken =
    '{"version":"EC_v1","data":"3+f4oOTwPa6f1UZ6tG","signature":'
    '"MIAGCSqGSIb3DQEHAqCAMIACAQEx","header":{"ephemeralPublicKey":'
    '"MFkwEwYHKoZIzj0CAQ","publicKeyHash":'
    '"LbsUwAT6w1JV9tFXocU813TCHks+LSuFF0R/eBkrWnQ=","transactionId":"aaf5b7"}}';

/// The order's Google Pay part with gateway parameters.
const Map<String, Object?> testGooglePayGateway = <String, Object?>{
  'gateway': 'payriff',
  'gatewayMerchantId': 'BCR2DN4T',
};

/// A clock whose sleeps return at once (or after fake time, see
/// [realDelays]) and advance [now].
class FakeCardClock implements CardClock {
  FakeCardClock({this.realDelays = false});

  /// When true, sleeps also wait on the test's fake async time.
  final bool realDelays;

  DateTime _now = DateTime.utc(2026, 10, 15, 12);
  final List<Duration> sleeps = <Duration>[];

  @override
  DateTime now() => _now;

  @override
  Future<void> sleep(Duration duration) async {
    sleeps.add(duration);
    if (realDelays) await Future<void>.delayed(duration);
    _now = _now.add(duration);
  }
}

/// A Client API session against the sandbox with the test keys.
ClientApi testClientApi(CardClock clock, {String? appId = testAppId}) =>
    ClientApi(
      baseUrl: const PayriffConfig(
        environment: PayriffEnvironment.sandbox,
      ).apiBaseUrl,
      publishableKey: testPublishableKey,
      clientSecret: testClientSecret,
      appId: appId,
      clock: clock,
    );

/// A `/pay` request with fixed test values.
PayRequest testPayRequest() => PayRequest(
  body: payBody('ENC+/='),
  wrappedKey: 'WRAPPED+/=',
  idempotencyKey: newIdempotencyKey(),
);

/// A recorded call on the `payriff/native` channel.
class NativeCalls {
  final List<MethodCall> calls = <MethodCall>[];

  /// Replies of `encryptCard`; `null` makes it fail.
  Map<String, Object?>? encryptReply = <String, Object?>{
    'encryptedMessage': 'ENCRYPTED+/=',
    'wrappedKey': 'WRAPPED+/=',
  };

  String? appId = testAppId;
  bool openExternalReply = true;

  /// When true, `clearWebsiteData` fails with a [PlatformException].
  bool clearWebsiteDataFails = false;

  /// The reply of `deviceIntegrity` (CONTRACT §16.16): a clean device by
  /// default. An [Exception] is thrown instead.
  Object? integrityReply = clean;

  /// Replies of `deviceIntegrity` used before [integrityReply], one per
  /// call: for a tool that attaches during a payment.
  final List<Object?> integrityReplies = <Object?>[];

  /// The reply of `appName` (CONTRACT §17.4).
  String? appName = 'Example Shop';

  /// The reply of `applePayCanMakePayments` (CONTRACT §17.3 item 4).
  bool applePayCanPay = true;

  /// The reply of `applePayPresent`: an authorization with
  /// [testApplePayToken] by default. A [Future] replies when it completes;
  /// an [Exception] is thrown.
  Object? applePayPresentReply = <String, Object?>{
    'event': 'authorized',
    'paymentData': testApplePayToken,
  };

  /// When set, `applePayComplete` replies only once it completes: the time
  /// PassKit takes to dismiss the sheet.
  Completer<void>? applePayDismissed;

  /// The reply of `googlePayIsReady`.
  bool googlePayReady = true;

  /// How long `applePayCanMakePayments` and `googlePayIsReady` take to
  /// answer, on the test's fake clock (CONTRACT §20.3); `null` never
  /// answers. [Duration.zero] answers at once.
  Duration? deviceCheckDelay = Duration.zero;

  /// The reply of `observeThreeDsRequests` (CONTRACT §16.8); an [Exception]
  /// is thrown instead.
  Object? observeThreeDsRequestsReply = true;

  // CONTRACT §21: Play Integrity and App Attest. Every reply list below is
  // used one entry per call before its default; an entry that is a [Future]
  // replies when it completes, an [Exception] is thrown.

  /// Replies of `playIntegrityToken`; by default a fresh `TOKEN-<n>.<n>`.
  final List<Object?> playIntegrityReplies = <Object?>[];

  /// The Play Integrity tokens handed out so far.
  int playIntegrityTokens = 0;

  /// The reply of `appAttestIsSupported`.
  Object? appAttestSupported = true;

  /// The Keychain: the keyId stored per account,
  /// `<API host>/<publishable key hash>` (CONTRACT §21.5); a 1.1 item's
  /// account is the bare host.
  final Map<String, String> keychain = <String, String>{};

  /// Replies of `appAttestGenerateKey`; by default `{keyId: KEY<n>+/=}`.
  final List<Object?> generateKeyReplies = <Object?>[];

  /// The App Attest keys generated so far.
  int generatedKeys = 0;

  /// Replies of `appAttestAttestKey`; by default the bytes of
  /// `ATTESTATION-<keyId>`.
  final List<Object?> attestKeyReplies = <Object?>[];

  /// Replies of `appAttestGenerateAssertion`; by default the bytes of
  /// `ASSERTION-<n>`.
  final List<Object?> assertionReplies = <Object?>[];

  /// The assertions handed out so far.
  int assertions = 0;

  /// The native calls of device attestation, in order.
  List<MethodCall> get attestationCalls => calls
      .where(
        (MethodCall c) =>
            c.method.startsWith('playIntegrity') ||
            c.method.startsWith('appAttest'),
      )
      .toList();

  Future<Object?> _attestationReply(List<Object?> replies, Object? fallback) {
    final Object? reply = replies.isNotEmpty ? replies.removeAt(0) : fallback;
    if (reply is Exception) throw reply;
    if (reply is Future<Object?>) return reply;
    return Future<Object?>.value(reply);
  }

  Future<void> _deviceCheckAnswer() {
    final Duration? delay = deviceCheckDelay;
    if (delay == null) return Completer<void>().future;
    if (delay == Duration.zero) return Future<void>.value();
    return Future<void>.delayed(delay);
  }

  /// The reply of `googlePayLoad`: payment data with [testGooglePayToken] by
  /// default. A [Future] replies when it completes.
  Object? googlePayLoadReply = <String, Object?>{
    'status': 'ok',
    'token': testGooglePayToken,
  };

  /// A `deviceIntegrity` reply of a device without signals.
  static const Map<String, Object?> clean = <String, Object?>{
    'compromised': false,
    'signals': <String>[],
  };

  /// A `deviceIntegrity` reply of a compromised device.
  static Map<String, Object?> compromised([
    List<String> signals = const <String>['su binary', 'Frida'],
  ]) => <String, Object?>{'compromised': true, 'signals': signals};

  List<MethodCall> named(String method) =>
      calls.where((MethodCall c) => c.method == method).toList();

  /// The net screen-protection count: `true` adds one, `false` removes one.
  int get secureCount => named('setSecure').fold(
    0,
    (int n, MethodCall c) =>
        n + ((c.arguments as Map)['secure'] == true ? 1 : -1),
  );

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('payriff/native'), (
          MethodCall call,
        ) async {
          calls.add(call);
          switch (call.method) {
            case 'encryptCard':
              final Map<String, Object?>? reply = encryptReply;
              if (reply == null) {
                throw PlatformException(code: 'encryption_failed');
              }
              return reply;
            case 'appId':
              return appId;
            case 'setSecure':
              return null;
            case 'openExternal':
              return openExternalReply;
            case 'clearWebsiteData':
              if (clearWebsiteDataFails) {
                throw PlatformException(code: 'website_data_failed');
              }
              return null;
            case 'deviceIntegrity':
              final Object? reply = integrityReplies.isNotEmpty
                  ? integrityReplies.removeAt(0)
                  : integrityReply;
              if (reply is Exception) throw reply;
              return reply;
            case 'appName':
              return appName;
            case 'applePayCanMakePayments':
              await _deviceCheckAnswer();
              return applePayCanPay;
            case 'applePayPresent':
              final Object? reply = applePayPresentReply;
              if (reply is Exception) throw reply;
              return reply is Future<Object?> ? await reply : reply;
            case 'applePayComplete':
              await applePayDismissed?.future;
              return <String, Object?>{
                'status': (call.arguments as Map<Object?, Object?>)['status'],
              };
            case 'googlePayIsReady':
              await _deviceCheckAnswer();
              return googlePayReady;
            case 'googlePayLoad':
              final Object? reply = googlePayLoadReply;
              return reply is Future<Object?> ? await reply : reply;
            case 'observeThreeDsRequests':
              final Object? reply = observeThreeDsRequestsReply;
              if (reply is Exception) throw reply;
              return reply;
            case 'stopObservingThreeDsRequests':
              return null;
            case 'playIntegrityToken':
              final int n = ++playIntegrityTokens;
              return _attestationReply(playIntegrityReplies, <String, Object?>{
                'token': 'TOKEN-$n.$n',
              });
            case 'playIntegrityPrepare':
              return <String, Object?>{'prepared': true};
            case 'appAttestIsSupported':
              final Object? reply = appAttestSupported;
              if (reply is Exception) throw reply;
              return reply;
            case 'appAttestGenerateKey':
              final int n = ++generatedKeys;
              return _attestationReply(generateKeyReplies, <String, Object?>{
                'keyId': 'KEY$n+/=',
              });
            case 'appAttestAttestKey':
              final Object? keyId =
                  (call.arguments as Map<Object?, Object?>)['keyId'];
              return _attestationReply(attestKeyReplies, <String, Object?>{
                'attestation': utf8.encode('ATTESTATION-$keyId'),
              });
            case 'appAttestGenerateAssertion':
              final int n = ++assertions;
              return _attestationReply(assertionReplies, <String, Object?>{
                'assertion': utf8.encode('ASSERTION-$n'),
              });
            case 'appAttestReadKeyId':
              final Map<Object?, Object?> args =
                  call.arguments as Map<Object?, Object?>;
              return <String, Object?>{'keyId': keychain[args['account']]};
            case 'appAttestStoreKeyId':
              final Map<Object?, Object?> args =
                  call.arguments as Map<Object?, Object?>;
              keychain[args['account']! as String] = args['keyId']! as String;
              return <String, Object?>{'stored': true};
            case 'appAttestDeleteKeyId':
              final Map<Object?, Object?> args =
                  call.arguments as Map<Object?, Object?>;
              // As the plugin: without a keyId (the 1.1 item) the item goes
              // whatever it holds, unread.
              if (args['keyId'] == null) {
                keychain.remove(args['account']);
                return <String, Object?>{'deleted': true};
              }
              final bool current = keychain[args['account']] == args['keyId'];
              if (current) keychain.remove(args['account']);
              return <String, Object?>{'deleted': current};
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('payriff/native'),
            null,
          ),
    );
  }
}

String envelope(Map<String, Object?> payload) => jsonEncode(<String, Object?>{
  'code': '00000',
  'message': 'OK',
  'route': '/api/v3/client/orders',
  'responseId': 'r-1',
  'payload': payload,
});

/// A scripted Client API: the order, `/pay`, `/three-ds` and `/status`.
class FakeClientBackend {
  FakeClientBackend({
    this.orderStatus = 'CREATED',
    this.paymentMethods = const <String>['CARD'],
    this.googlePay,
    Map<String, Object?>? payPayload,
    List<Object>? threeDs,
    List<String>? statuses,
  }) : payPayload =
           payPayload ?? <String, Object?>{'nextAction': 'CHECK_STATUS'},
       threeDs =
           threeDs ??
           <Object>[
             <String, Object?>{'nextAction': 'WAIT'},
           ],
       statuses = statuses ?? <String>['APPROVED'];

  String orderStatus;
  List<String> paymentMethods;

  /// The order's `googlePay` part (CONTRACT §17.3); `null` sends `null`.
  Map<String, Object?>? googlePay;

  /// The order's `mobileAttestation` (CONTRACT §21.2); `null` leaves the
  /// field out, as before revision 14.
  Object? mobileAttestation;
  Map<String, Object?> payPayload;

  /// Successive `/pay` answers before anything else: an HTTP status with
  /// its JSON body (CONTRACT §21.6, `attestation.json` → `payErrors`).
  final List<(int, Map<String, Object?>)> payRejections =
      <(int, Map<String, Object?>)>[];

  /// Successive answers of the App Attest key registration (CONTRACT
  /// §21.5): an HTTP status with the envelope `code`, or `null` for no
  /// response. Afterwards 200 with `00000`.
  final List<(int, String)?> registrationAnswers = <(int, String)?>[];

  /// Successive `/three-ds` payloads (the last repeats). An `int` answers
  /// with that HTTP status instead.
  final List<Object> threeDs;

  /// Successive `/status` statuses (the last repeats). `!fail` answers 503,
  /// `!404` answers 404.
  final List<String> statuses;

  /// Successive `/pay` answers before [payPayload]: HTTP status codes, or
  /// `0` for no response.
  final List<int> payFailures = <int>[];

  /// How long the order read takes, on the test's fake clock (CONTRACT
  /// §20.3).
  Duration orderDelay = Duration.zero;

  /// When true, the order read gets no response (`NETWORK_ERROR`).
  bool orderFails = false;

  /// The order reads answered so far.
  int ordersAnswered = 0;

  final List<http.Request> requests = <http.Request>[];

  List<http.Request> to(String suffix) =>
      requests.where((http.Request r) => r.url.path.endsWith(suffix)).toList();

  int get statusChecks => to('/status').length;

  void install() {
    debugPayriffClientApiHttpClient = () => MockClient(_handle);
    addTearDown(() => debugPayriffClientApiHttpClient = null);
  }

  T _next<T>(List<T> list) => list.length > 1 ? list.removeAt(0) : list.first;

  Future<http.Response> _handle(http.Request request) async {
    requests.add(request);
    final String path = request.url.path;
    http.Response ok(Map<String, Object?> payload) =>
        http.Response.bytes(utf8.encode(envelope(payload)), 200);
    if (request.method == 'POST' && path.endsWith('/app-attest-key')) {
      final (int, String)? answer = registrationAnswers.isNotEmpty
          ? registrationAnswers.removeAt(0)
          : (200, '00000');
      if (answer == null) throw http.ClientException('offline');
      final (int status, String code) = answer;
      return http.Response(
        jsonEncode(<String, Object?>{'code': code, 'message': 'Key $code'}),
        status,
      );
    }
    if (request.method == 'POST' && path.endsWith('/pay')) {
      if (payRejections.isNotEmpty) {
        final (int status, Map<String, Object?> body) = payRejections.removeAt(
          0,
        );
        return http.Response(jsonEncode(body), status);
      }
      if (payFailures.isNotEmpty) {
        final int failure = payFailures.removeAt(0);
        if (failure == 0) throw http.ClientException('offline');
        return http.Response('{"code":"01000","message":"busy"}', failure);
      }
      return ok(payPayload);
    }
    if (path.endsWith('/three-ds')) {
      final Object next = _next(threeDs);
      if (next is int) return http.Response('', next);
      return ok(next as Map<String, Object?>);
    }
    if (path.endsWith('/status')) {
      final String status = _next(statuses);
      if (status == '!fail') return http.Response('Bad Gateway', 503);
      if (status == '!404') {
        return http.Response(
          '{"code":"01000","message":"Order not found"}',
          404,
        );
      }
      return ok(<String, Object?>{
        'orderId': testOrderId,
        'status': status,
        'amount': 10.5,
        'currency': 'AZN',
      });
    }
    if (orderDelay > Duration.zero) await Future<void>.delayed(orderDelay);
    ordersAnswered++;
    if (orderFails) throw http.ClientException('offline');
    return ok(<String, Object?>{
      'orderId': testOrderId,
      'amount': 10.5,
      'currency': 'AZN',
      'description': 'Order #42',
      'merchantName': 'Test Merchant',
      'status': orderStatus,
      'language': 'AZ',
      'paymentMethods': paymentMethods,
      'googlePay': googlePay,
      'applePay': null,
      'mobileAttestation': ?mobileAttestation,
    });
  }
}

/// Pumps an app with a card form for [controller]; returns a function that
/// gives a context below the Navigator. [showHolder] defaults to `true`, like
/// the form.
Future<BuildContext Function()> pumpCardApp(
  WidgetTester tester,
  PayriffCardController controller, {
  bool showHolder = true,
  PayriffLanguage? language = PayriffLanguage.en,
  ValueChanged<PayriffCardFormChange>? onChanged,
  PayriffCardFormStyle style = const PayriffCardFormStyle(),
  ThemeData? theme,
}) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  late BuildContext pageContext;
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) {
            pageContext = context;
            return ListView(
              padding: const EdgeInsets.all(16),
              children: <Widget>[
                PayriffCardForm(
                  controller: controller,
                  showHolder: showHolder,
                  language: language,
                  onChanged: onChanged,
                  style: style,
                ),
              ],
            );
          },
        ),
      ),
    ),
  );
  return () => pageContext;
}

/// Types a valid card into the form.
Future<void> fillCard(
  WidgetTester tester, {
  String number = '4111111111111111',
  String expiry = '1230',
  String cvv = '123',
  String? holder,
}) async {
  await tester.enterText(find.byKey(cardNumberFieldKey), number);
  await tester.enterText(find.byKey(cardExpiryFieldKey), expiry);
  await tester.enterText(find.byKey(cardCvvFieldKey), cvv);
  if (holder != null) {
    await tester.enterText(find.byKey(cardHolderFieldKey), holder);
  }
  await tester.pump();
}

/// Pumps until [future] completes.
Future<T> pumpUntilDone<T>(
  WidgetTester tester,
  Future<T> future, {
  Duration step = const Duration(milliseconds: 100),
  int maxSteps = 600,
}) async {
  T? value;
  bool done = false;
  unawaited(
    future.then((T v) {
      value = v;
      done = true;
    }),
  );
  for (int i = 0; i < maxSteps && !done; i++) {
    await tester.pump(step);
  }
  if (!done) fail('did not finish');
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pump(const Duration(milliseconds: 600));
  return value as T;
}

/// Pumps a few frames so a sheet route finishes animating.
Future<void> settleSheet(WidgetTester tester) async {
  for (int i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

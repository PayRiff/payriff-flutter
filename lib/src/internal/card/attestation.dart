/// CONTRACT §21: device attestation of `/pay`, Play Integrity on Android and
/// App Attest on iOS, verified on Payriff's server.
///
/// Payriff's backend decides. When the order asks for it (`GET order` →
/// `mobileAttestation`, §21.2), every `/pay` attempt, card or wallet and the
/// 429 and network retries included, carries a fresh Play Integrity token or
/// App Attest assertion, or the reason there is none (`X-Integrity-Error`).
/// The SDK never refuses or delays a payment on the device because
/// attestation failed: each attempt waits for it at most
/// [attestationTimeLimit]. Without the field the requests do not change.
///
/// Dart owns the logic (§21.7): which orders attest, the binding, the header
/// values, the time limit, the key registration request and the Keychain
/// account of the App Attest key (one per API host and publishable key,
/// [appAttestKeychainAccount]). The plugin only makes the platform calls
/// ([NativeBridge]) and stores the keyId under whatever account it is given.
///
/// Never logged (§21.8): the challenge, the request hash, the token, the
/// keyId, the attestation object, the assertion and the client data.
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';

import '../logger.dart';
import '../native_bridge.dart';
import 'client_api.dart';

/// How long one `/pay` attempt waits for its attestation (§21.4, §21.5),
/// counted from the start of that attempt's attestation step: the provider
/// or the key registration when needed, plus the token or the assertion.
/// The GET order, the card encryption and the wallet sheet before it do not
/// count.
const Duration attestationTimeLimit = Duration(seconds: 10);

/// `X-Integrity-Platform`: `android` or `ios`.
const String integrityPlatformHeader = 'X-Integrity-Platform';

/// `X-Integrity-Token`: the Play Integrity token.
const String integrityTokenHeader = 'X-Integrity-Token';

/// `X-Integrity-Error`: why there is no token or assertion.
const String integrityErrorHeader = 'X-Integrity-Error';

/// `X-App-Attest-Key-Id`: the App Attest keyId.
const String appAttestKeyIdHeader = 'X-App-Attest-Key-Id';

/// `X-App-Attest-Assertion`: the assertion, standard base64.
const String appAttestAssertionHeader = 'X-App-Attest-Assertion';

/// `X-App-Attest-Client-Data`: the client data, standard base64.
const String appAttestClientDataHeader = 'X-App-Attest-Client-Data';

/// The raw value of `DCError.Code.invalidKey`.
const int dcErrorInvalidKey = 3;

/// The `X-Integrity-Error` values (`attestation.json` → `androidErrors`,
/// `iosErrors`).
abstract final class AttestationErrors {
  /// Android without Google Play (for example Huawei).
  static const String playServicesUnavailable = 'PLAY_SERVICES_UNAVAILABLE';

  /// Android: no token within [attestationTimeLimit].
  static const String playIntegrityTimeout = 'PLAY_INTEGRITY_ERROR:TIMEOUT';

  /// Android: the order has no valid `androidCloudProjectNumber`.
  static const String noCloudProject = 'PLAY_INTEGRITY_ERROR:NO_CLOUD_PROJECT';

  /// Android: any other failure.
  static const String playIntegrityUnknown = 'PLAY_INTEGRITY_ERROR:UNKNOWN';

  /// iOS: `DCAppAttestService.isSupported` is false (the simulator).
  static const String appAttestUnsupported = 'APP_ATTEST_UNSUPPORTED';

  /// iOS: the key registration answered 403.
  static const String registrationRejected =
      'APP_ATTEST_ERROR:REGISTRATION_REJECTED';

  /// iOS: the key registration failed otherwise.
  static const String registrationFailed =
      'APP_ATTEST_ERROR:REGISTRATION_FAILED';

  /// iOS: no assertion within [attestationTimeLimit].
  static const String appAttestTimeout = 'APP_ATTEST_ERROR:TIMEOUT';

  /// iOS: any other failure.
  static const String appAttestUnknown = 'APP_ATTEST_ERROR:UNKNOWN';

  /// iOS: a `DCError` with the raw value [code].
  static String appAttest(int code) => 'APP_ATTEST_ERROR:$code';
}

/// The platforms that attest, with their `X-Integrity-Platform` values.
enum AttestationPlatform {
  /// Play Integrity (§21.4).
  android('android'),

  /// App Attest (§21.5).
  ios('ios');

  const AttestationPlatform(this.header);

  /// The `X-Integrity-Platform` value.
  final String header;

  /// The platform the SDK runs on; `null` on any other platform, which has
  /// no attestation.
  static AttestationPlatform? get current => switch (defaultTargetPlatform) {
    TargetPlatform.android => android,
    TargetPlatform.iOS => ios,
    _ => null,
  };
}

// ---------------------------------------------------------------------------
// §21.2 The order's `mobileAttestation`

final RegExp _digits = RegExp(r'^[0-9]+$');

/// What an order's `mobileAttestation` asks for (CONTRACT §21.2,
/// `attestation.json` → `orderField`). Internal: `PayriffClientOrder` does
/// not show it.
@immutable
final class AttestationRequest {
  /// Creates a request for [challenge].
  const AttestationRequest({
    required this.challenge,
    this.androidCloudProjectNumber,
  });

  /// The request of the `GET order` [payload], or `null` when it does not
  /// ask for attestation: `mobileAttestation` must be an object whose
  /// `challenge` is a non-blank string and whose `mode` is not `off` (in any
  /// case). A missing or unknown `mode` attests.
  static AttestationRequest? fromOrderPayload(Map<String, Object?> payload) {
    final Object? field = payload['mobileAttestation'];
    if (field is! Map) return null;
    final Object? challenge = field['challenge'];
    if (challenge is! String || challenge.trim().isEmpty) return null;
    final Object? mode = field['mode'];
    if (mode is String && mode.toLowerCase() == 'off') return null;
    return AttestationRequest(
      challenge: challenge,
      androidCloudProjectNumber: _projectNumber(
        field['androidCloudProjectNumber'],
      ),
    );
  }

  /// A positive whole number, sent as a string of ASCII digits or a JSON
  /// integer that fits in 64 bits. A JSON float (`123456789012.0`, `1e12`)
  /// and anything else count as missing.
  static int? _projectNumber(Object? value) {
    final int? number = switch (value) {
      final int n => n,
      final String s when _digits.hasMatch(s) => int.tryParse(s),
      _ => null,
    };
    return number != null && number > 0 ? number : null;
  }

  /// The order's challenge, used exactly as Payriff sent it. Never logged.
  final String challenge;

  /// The Google Cloud project number for Play Integrity; `null` when the
  /// order has none.
  final int? androidCloudProjectNumber;

  @override
  bool operator ==(Object other) =>
      other is AttestationRequest &&
      other.challenge == challenge &&
      other.androidCloudProjectNumber == androidCloudProjectNumber;

  @override
  int get hashCode => Object.hash(challenge, androidCloudProjectNumber);

  @override
  String toString() => 'AttestationRequest(<redacted>)';
}

// ---------------------------------------------------------------------------
// §21.3 Binding

/// SHA-256 of [bytes].
Uint8List sha256Of(List<int> bytes) =>
    Uint8List.fromList(crypto.sha256.convert(bytes).bytes);

/// Android: base64url without padding of SHA-256 over the UTF-8 bytes of
/// `challenge + "." + orderId` (43 characters). [orderId] is the trimmed id.
String playIntegrityRequestHash(String challenge, String orderId) => base64Url
    .encode(sha256Of(utf8.encode('$challenge.$orderId')))
    .replaceAll('=', '');

/// iOS key registration: SHA-256 over the UTF-8 bytes of [challenge].
Uint8List appAttestKeyClientDataHash(String challenge) =>
    sha256Of(utf8.encode(challenge));

/// iOS assertion: the UTF-8 bytes of
/// `{"challenge":"<challenge>","orderId":"<orderId>"}`, byte-exact: no white
/// space, this key order, values escaped as JSON strings (`"` and `\` with a
/// backslash, control characters as `\u00xx`, everything else as is).
/// [orderId] is the trimmed id. Its SHA-256 is the assertion's client data
/// hash.
Uint8List appAttestClientData(String challenge, String orderId) => utf8.encode(
  '{"challenge":${_jsonString(challenge)},'
  '"orderId":${_jsonString(orderId)}}',
);

String _jsonString(String value) {
  final StringBuffer out = StringBuffer('"');
  for (final int unit in value.codeUnits) {
    if (unit == 0x22) {
      out.write(r'\"');
    } else if (unit == 0x5C) {
      out.write(r'\\');
    } else if (unit < 0x20) {
      out
        ..write(r'\u00')
        ..write(unit.toRadixString(16).padLeft(2, '0'));
    } else {
      out.writeCharCode(unit);
    }
  }
  out.write('"');
  return out.toString();
}

// ---------------------------------------------------------------------------
// The outcome of one attestation step, and its headers

/// What one attestation step produced (`attestation.json` → `headers`).
sealed class AttestationOutcome {
  const AttestationOutcome();

  /// The platform that attested.
  AttestationPlatform get platform;

  /// The attestation headers of the `/pay` attempt.
  Map<String, String> get headers;
}

/// Android: a Play Integrity token.
final class PlayIntegrityTokenOutcome extends AttestationOutcome {
  /// Creates the outcome for [token].
  const PlayIntegrityTokenOutcome(this.token);

  /// The token. Never logged.
  final String token;

  @override
  AttestationPlatform get platform => AttestationPlatform.android;

  @override
  Map<String, String> get headers => <String, String>{
    integrityPlatformHeader: AttestationPlatform.android.header,
    integrityTokenHeader: token,
  };

  @override
  String toString() => 'PlayIntegrityTokenOutcome(<redacted>)';
}

/// iOS: an App Attest assertion.
final class AppAttestAssertionOutcome extends AttestationOutcome {
  /// Creates the outcome.
  const AppAttestAssertionOutcome({
    required this.keyId,
    required this.assertionBase64,
    required this.clientDataBase64,
  });

  /// The keyId that signed. Never logged: it identifies the device.
  final String keyId;

  /// The assertion, standard base64. Never logged.
  final String assertionBase64;

  /// The client data, standard base64. Never logged.
  final String clientDataBase64;

  @override
  AttestationPlatform get platform => AttestationPlatform.ios;

  @override
  Map<String, String> get headers => <String, String>{
    integrityPlatformHeader: AttestationPlatform.ios.header,
    appAttestKeyIdHeader: keyId,
    appAttestAssertionHeader: assertionBase64,
    appAttestClientDataHeader: clientDataBase64,
  };

  @override
  String toString() => 'AppAttestAssertionOutcome(<redacted>)';
}

/// No token or assertion: the `X-Integrity-Error` [reason].
final class AttestationFailure extends AttestationOutcome {
  /// Creates the outcome.
  const AttestationFailure(this.platform, this.reason);

  @override
  final AttestationPlatform platform;

  /// One of [AttestationErrors], or a reason of the plugin
  /// (`PLAY_INTEGRITY_ERROR:<code>`).
  final String reason;

  @override
  Map<String, String> get headers => <String, String>{
    integrityPlatformHeader: platform.header,
    integrityErrorHeader: reason,
  };

  @override
  String toString() => 'AttestationFailure(${platform.header}, $reason)';
}

// ---------------------------------------------------------------------------
// The App Attest key (§21.5): one per install, API host and publishable key

/// A key registration: the registered keyId, or why there is none.
typedef _KeyRegistration = ({String? keyId, String? failure});

/// The registrations in flight, per Keychain account (API host and
/// publishable key). A step or a warm-up that needs a key while one is being
/// registered for its account waits for that one instead of making another
/// key, and a step that stops waiting at its time limit leaves it running: a
/// late success is still stored.
final Map<String, Future<_KeyRegistration>> _registrations =
    <String, Future<_KeyRegistration>>{};

/// The deletions of the 1.1 items in this process, per API host: each host's
/// item is deleted once, before the first lookup of a key for that host.
final Map<String, Future<void>> _legacyKeyDeletions = <String, Future<void>>{};

/// Forgets the registrations in flight and which 1.1 items this process
/// deleted (`Payriff.debugReset`).
void resetAttestationState() {
  _registrations.clear();
  _legacyKeyDeletions.clear();
}

/// CONTRACT §21.5 (`attestation.json` → `registration.keychain`): the
/// Keychain account of the App Attest key for the API [host] and the
/// [publishableKey] exactly as sent in `X-Public-Key`:
/// `<host>/<lowercase hex SHA-256 of the key's UTF-8 bytes>`, for example
/// `api.payriff.com/5983ada8…6826` for `pr_pk_live_TEST`. Payriff binds a
/// key to the Payriff application of the publishable key that registered
/// it, so an app with two publishable keys needs a key for each.
String appAttestKeychainAccount(String host, String publishableKey) =>
    '$host/${crypto.sha256.convert(utf8.encode(publishableKey))}';

/// The Keychain account of the App Attest key for [api]'s host and
/// publishable key ([appAttestKeychainAccount]).
String appAttestAccount(ClientApi api) =>
    appAttestKeychainAccount(_hostOf(api.baseUrl), api.publishableKey);

/// The host of [apiBaseUrl] (`api.payriff.com`, `sb-api.payriff.com`,
/// `api.gccpay.sa`): the account of the 1.1 item.
String _hostOf(String apiBaseUrl) => Uri.parse(apiBaseUrl).host;

/// The keyId stored for [account], looked up only after the 1.1 item of
/// [host] is gone. `null` when there is none. Never throws.
Future<String?> _storedKeyId(String host, String account) async {
  await _deleteLegacyKey(host);
  return NativeBridge.appAttestStoredKeyId(account);
}

/// CONTRACT §21.5: the 1.1 item of [host], whose account is the bare host,
/// is deleted without being read, once per process and before the first
/// lookup of a key for that host. Its key may belong to another publishable
/// key, and nothing would tell the SDK, so it is never reused: each install
/// registers one new key instead. Never throws.
Future<void> _deleteLegacyKey(String host) => _legacyKeyDeletions.putIfAbsent(
  host,
  () => NativeBridge.appAttestDeleteLegacyKeyId(host),
);

/// Registers a new App Attest key for [api]'s account (its host and
/// publishable key) with the order [orderId] (trimmed) and its [challenge],
/// or waits for the registration in flight for that account. Never throws.
Future<_KeyRegistration> _registerKey(
  ClientApi api,
  String orderId,
  String challenge,
  SdkLogger logger,
) {
  final String account = appAttestAccount(api);
  final Future<_KeyRegistration>? running = _registrations[account];
  if (running != null) return running;
  late final Future<_KeyRegistration> registration;
  registration = _newKey(api, account, orderId, challenge, logger).whenComplete(
    () {
      if (identical(_registrations[account], registration)) {
        _registrations.remove(account);
      }
    },
  );
  _registrations[account] = registration;
  return registration;
}

/// `generateKey()`, `attestKey(keyId, clientDataHash:)` with the hash of
/// [challenge], then `POST …/app-attest-key`; the keyId is stored only after
/// HTTP 2xx with code `00000`.
Future<_KeyRegistration> _newKey(
  ClientApi api,
  String account,
  String orderId,
  String challenge,
  SdkLogger logger,
) async {
  try {
    final String keyId;
    switch (await NativeBridge.appAttestGenerateKey()) {
      case AppAttestOk<String>(:final String value):
        keyId = value;
      case AppAttestFailure<String>(:final int? dcErrorCode):
        return (keyId: null, failure: _appAttestReason(dcErrorCode));
    }
    final Uint8List attestation;
    switch (await NativeBridge.appAttestAttestKey(
      keyId: keyId,
      clientDataHash: appAttestKeyClientDataHash(challenge),
    )) {
      case AppAttestOk<Uint8List>(:final Uint8List value):
        attestation = value;
      case AppAttestFailure<Uint8List>(:final int? dcErrorCode):
        return (keyId: null, failure: _appAttestReason(dcErrorCode));
    }
    final (int status, String body) = await api.registerAppAttestKey(
      orderId,
      keyId: keyId,
      attestation: base64Encode(attestation),
    );
    if (status == 403) {
      return (keyId: null, failure: AttestationErrors.registrationRejected);
    }
    if (status < 200 || status >= 300 || envelopeCodeOf(body) != '00000') {
      return (keyId: null, failure: AttestationErrors.registrationFailed);
    }
    // A Keychain that cannot store it only means the next attempt
    // registers another key; this one is valid for Payriff.
    await NativeBridge.appAttestStoreKeyId(account, keyId);
    logger.info('Device attestation: App Attest key registered');
    return (keyId: keyId, failure: null);
  } on Object {
    // No response from Payriff, or anything unexpected.
    return (keyId: null, failure: AttestationErrors.registrationFailed);
  }
}

String _appAttestReason(int? dcErrorCode) => dcErrorCode == null
    ? AttestationErrors.appAttestUnknown
    : AttestationErrors.appAttest(dcErrorCode);

// ---------------------------------------------------------------------------
// One payment's attestation

/// One attestation step; [gaveUp] once its time limit passed.
final class _Step {
  bool gaveUp = false;
}

/// The device attestation of one payment's `/pay` attempts (CONTRACT §21.4,
/// §21.5): every [headers] call runs a fresh attestation step, at most
/// [timeLimit] long, and logs its outcome with the lines of §21.8.
final class DeviceAttester implements PayAttestation {
  /// Creates the attestation of the order [orderId] (trimmed) for
  /// [request] on [platform]. The iOS key registration goes through [api].
  DeviceAttester({
    required this.request,
    required this.orderId,
    required this.platform,
    required ClientApi api,
    SdkLogger? logger,
    this.timeLimit = attestationTimeLimit,
  }) : _api = api,
       _logger = logger ?? SdkLogger.silent;

  /// What the order asked for.
  final AttestationRequest request;

  /// The trimmed order id of the `/pay` path.
  final String orderId;

  /// The platform that attests.
  final AttestationPlatform platform;

  /// How long one step may take.
  final Duration timeLimit;

  final ClientApi _api;
  final SdkLogger _logger;

  /// The keyId of the last assertion, which a 403 `14031` refers to.
  String? _lastKeyId;

  /// The Keychain account of this payment's key: its API host and
  /// publishable key.
  String get _account => appAttestAccount(_api);

  @override
  bool get renewsUnknownKey => platform == AttestationPlatform.ios;

  @override
  Future<Map<String, String>> headers() async {
    final AttestationOutcome outcome = await attest();
    _lastKeyId = null;
    switch (outcome) {
      case PlayIntegrityTokenOutcome():
        _logger.info('Device attestation: Play Integrity token ready');
      case AppAttestAssertionOutcome(:final String keyId):
        _lastKeyId = keyId;
        _logger.info('Device attestation: App Attest assertion ready');
      case AttestationFailure(:final String reason):
        _logger.warning('Device attestation failed: $reason');
    }
    return outcome.headers;
  }

  /// One attestation step: a token or an assertion, or the reason there is
  /// none, within [timeLimit]. Never throws.
  Future<AttestationOutcome> attest() async {
    final AttestationFailure timeout = AttestationFailure(
      platform,
      switch (platform) {
        AttestationPlatform.android => AttestationErrors.playIntegrityTimeout,
        AttestationPlatform.ios => AttestationErrors.appAttestTimeout,
      },
    );
    final _Step step = _Step();
    try {
      final Future<AttestationOutcome> work = switch (platform) {
        AttestationPlatform.android => _playIntegrity(),
        AttestationPlatform.ios => _appAttest(step),
      };
      return await work.timeout(
        timeLimit,
        onTimeout: () {
          step.gaveUp = true;
          return timeout;
        },
      );
    } on Object {
      return AttestationFailure(platform, switch (platform) {
        AttestationPlatform.android => AttestationErrors.playIntegrityUnknown,
        AttestationPlatform.ios => AttestationErrors.appAttestUnknown,
      });
    }
  }

  @override
  Future<void> forgetKey() async {
    final String? keyId = _lastKeyId;
    if (keyId == null || platform != AttestationPlatform.ios) return;
    _lastKeyId = null;
    // Bounded like a step: a Keychain that does not answer never holds the
    // payment.
    await NativeBridge.appAttestDeleteKeyId(
      _account,
      keyId,
    ).timeout(timeLimit, onTimeout: () {});
  }

  /// §21.4: the provider (prepared by the plugin when needed) and a token
  /// for the request hash.
  Future<AttestationOutcome> _playIntegrity() async {
    final int? project = request.androidCloudProjectNumber;
    if (project == null) {
      return const AttestationFailure(
        AttestationPlatform.android,
        AttestationErrors.noCloudProject,
      );
    }
    return switch (await NativeBridge.playIntegrityToken(
      cloudProjectNumber: project,
      requestHash: playIntegrityRequestHash(request.challenge, orderId),
    )) {
      PlayIntegrityToken(:final String token) => PlayIntegrityTokenOutcome(
        token,
      ),
      PlayIntegrityFailure(:final String reason) => AttestationFailure(
        AttestationPlatform.android,
        reason,
      ),
    };
  }

  /// §21.5: the key stored for this API host and publishable key, or a new
  /// one, and an assertion over the client data. The 1.1 item of the host is
  /// deleted before the first lookup and never used. A key that is gone
  /// (`invalidKey`) is replaced once. Once [step] gave up, nothing more is
  /// asked of App Attest: a registration in flight still finishes and stores
  /// its key, but no assertion follows.
  Future<AttestationOutcome> _appAttest(_Step step) async {
    AttestationFailure failure(String reason) =>
        AttestationFailure(AttestationPlatform.ios, reason);
    final AttestationFailure late = failure(AttestationErrors.appAttestTimeout);
    final bool? supported = await NativeBridge.appAttestIsSupported();
    if (supported == null) return failure(AttestationErrors.appAttestUnknown);
    if (!supported) return failure(AttestationErrors.appAttestUnsupported);
    final String account = _account;
    final Uint8List clientData = appAttestClientData(
      request.challenge,
      orderId,
    );
    final Uint8List clientDataHash = sha256Of(clientData);

    Future<_KeyRegistration> newKey() =>
        _registerKey(_api, orderId, request.challenge, _logger);

    String? keyId = await _storedKeyId(_hostOf(_api.baseUrl), account);
    if (keyId == null) {
      final _KeyRegistration registered = await newKey();
      if (registered.failure != null) return failure(registered.failure!);
      keyId = registered.keyId!;
    }
    if (step.gaveUp) return late;
    AppAttestReply<Uint8List> assertion =
        await NativeBridge.appAttestGenerateAssertion(
          keyId: keyId,
          clientDataHash: clientDataHash,
        );
    if (assertion case AppAttestFailure<Uint8List>(
      dcErrorCode: dcErrorInvalidKey,
    )) {
      // The key is gone, for example after a restore: one new key.
      await NativeBridge.appAttestDeleteKeyId(account, keyId);
      if (step.gaveUp) return late;
      final _KeyRegistration registered = await newKey();
      if (registered.failure != null) return failure(registered.failure!);
      keyId = registered.keyId!;
      if (step.gaveUp) return late;
      assertion = await NativeBridge.appAttestGenerateAssertion(
        keyId: keyId,
        clientDataHash: clientDataHash,
      );
    }
    switch (assertion) {
      case AppAttestOk<Uint8List>(:final Uint8List value):
        return AppAttestAssertionOutcome(
          keyId: keyId,
          assertionBase64: base64Encode(value),
          clientDataBase64: base64Encode(clientData),
        );
      case AppAttestFailure<Uint8List>(:final int? dcErrorCode):
        return failure(_appAttestReason(dcErrorCode));
    }
  }
}

// ---------------------------------------------------------------------------
// §21.2 Warm-up

/// CONTRACT §21.2: when the payment view's or a wallet button's read of an
/// open order asks for attestation ([request]), the SDK prepares in the
/// background so that the tap on Pay waits less: on Android the plugin's
/// Play Integrity provider, on iOS the App Attest key of [apiBaseUrl]'s host
/// and [publishableKey] (exactly as `X-Public-Key` sends it) when none is
/// stored, registered with the order [orderId] (trimmed) through a client of
/// its own from [newClient], closed afterwards. The host's 1.1 item is
/// deleted before the lookup, as for a payment. A payment that needs the key
/// meanwhile waits for this registration. It never blocks, never throws and
/// logs only what a payment would (`App Attest key registered`).
void warmUpAttestation({
  required AttestationRequest request,
  required String apiBaseUrl,
  required String publishableKey,
  required String orderId,
  required SdkLogger logger,
  required ClientApi Function() newClient,
}) {
  switch (AttestationPlatform.current) {
    case AttestationPlatform.android:
      final int? project = request.androidCloudProjectNumber;
      if (project != null) {
        unawaited(NativeBridge.playIntegrityPrepare(project));
      }
    case AttestationPlatform.ios:
      unawaited(() async {
        try {
          if (await NativeBridge.appAttestIsSupported() != true) return;
          final String host = _hostOf(apiBaseUrl);
          final String account = appAttestKeychainAccount(host, publishableKey);
          if (_registrations.containsKey(account) ||
              await _storedKeyId(host, account) != null) {
            return;
          }
          final ClientApi api = newClient();
          try {
            await _registerKey(api, orderId, request.challenge, logger);
          } finally {
            api.close();
          }
        } on Object {
          // Preparing never shows an error; the payment registers again.
        }
      }());
    case null:
      break;
  }
}

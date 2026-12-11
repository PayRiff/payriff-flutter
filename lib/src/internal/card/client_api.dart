/// CONTRACT §16.3: the Client API of the native card flow, authenticated
/// with the publishable key and the order's client secret.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show TlsException;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../error.dart';
import '../http_log.dart';
import '../logger.dart';
import '../request.dart';
import '../version.dart';
import 'card_clock.dart';
import 'device_integrity.dart' show deviceCompromisedError;
import 'tls_pins.dart';

/// CONTRACT §16.3 (revision 17): the header with the SDK's platform and
/// version, [payriffSdkHeaderValue] (`f.<Payriff.version>`), on every Client
/// API request and nowhere else. Not secret: the debug HTTP lines show it as
/// is.
const String payriffSdkHeader = 'X-Payriff-Sdk';

/// Timeout of a Client API GET.
const Duration clientGetTimeout = Duration(seconds: 15);

/// Timeout of `POST …/pay`.
const Duration clientPostTimeout = Duration(seconds: 30);

/// The waits before the three retries of an HTTP 429.
const List<Duration> rateLimitBackoff = <Duration>[
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
];

/// The wait before the single retry of a `/pay` that got no response.
const Duration payNetworkRetryDelay = Duration(seconds: 1);

/// The largest response body the SDK reads. Payriff's answers are a few
/// kilobytes; anything larger is refused instead of filling memory.
const int maxResponseBytes = 1024 * 1024;

/// Replaces the HTTP client of new [ClientApi]s (CONTRACT §16.2: "a
/// test-only hook may inject a transport"). For tests only: ignored outside
/// debug builds, so a release build never hands the client secret and the
/// encrypted card to another client. An injected client is not pinned;
/// without one every client is [pinnedHttpClient].
@visibleForTesting
http.Client Function()? debugPayriffClientApiHttpClient;

final RegExp _keyShape = RegExp(r'^[\x21-\x7E]+$');

/// CONTRACT §16.2 (`card_api.json` → `keys`): the trimmed publishable key
/// when it starts with `pr_pk_live_` and is a plain header token; `null`
/// otherwise. A secret key never has that prefix, so it is always refused.
String? usablePublishableKey(String? key) {
  final String? trimmed = trimToNull(key);
  if (trimmed == null ||
      !trimmed.startsWith('pr_pk_live_') ||
      !_keyShape.hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

/// `card_api.json` → `clientSecrets`: the trimmed client secret when it
/// starts with `pr_cs_` and is a plain header token; `null` otherwise.
String? usableClientSecret(String? secret) {
  final String? trimmed = trimToNull(secret);
  if (trimmed == null ||
      !trimmed.startsWith('pr_cs_') ||
      !_keyShape.hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

/// CONTRACT §16.3: the order path, with the id trimmed and encoded as one
/// path segment. Throws `INVALID_ORDER` for an empty id and for `.` and
/// `..`, which `Uri` would turn into another endpoint.
String clientOrderPath(String orderId, [String suffix = '']) {
  final String id = orderId.trim();
  if (id.isEmpty || id == '.' || id == '..') {
    throw PayriffException(invalidOrder('orderId must be a Payriff order id.'));
  }
  return '/api/v3/client/orders/${encodePathSegment(id)}$suffix';
}

/// A prepared `/pay` request: the exact body bytes and the headers that are
/// resent unchanged on a retry.
final class PayRequest {
  /// Creates a request. A wallet payment (CONTRACT §17.7) has no
  /// [wrappedKey].
  PayRequest({
    required this.body,
    required this.wrappedKey,
    required this.idempotencyKey,
  });

  /// `{"method":"CARD","encryptedMessage":"…"}` as UTF-8, or the wallet body
  /// `{"method":"APPLE_PAY"|"GOOGLE_PAY","encryptedMessage":"<token>"}`.
  final Uint8List body;

  /// The RSA-wrapped AES key and IV of a card (`x-secret-key`); `null` for a
  /// wallet token, which is sent without the header.
  final String? wrappedKey;

  /// A new UUID per pay attempt, or per wallet token (`X-Idempotency-Key`).
  final String idempotencyKey;

  @override
  String toString() => 'PayRequest(<redacted>)';
}

/// The `/pay` body for [encryptedMessage], byte-exact.
Uint8List payBody(String encryptedMessage) => utf8.encode(
  jsonEncode(<String, Object?>{
    'method': 'CARD',
    'encryptedMessage': encryptedMessage,
  }),
);

/// What `/pay` needs from device attestation (CONTRACT §21): fresh headers
/// for every attempt and, on iOS, a new key when Payriff does not know the
/// one that signed.
abstract interface class PayAttestation {
  /// The attestation headers of one `/pay` attempt, fresh for every attempt
  /// (§21.1), the 429 and network retries included: a token or an assertion,
  /// or the reason there is none. Completes within the attestation time
  /// limit and never throws.
  Future<Map<String, String>> headers();

  /// Whether a 403 with code `14031` (an App Attest key Payriff does not
  /// know) is answered with a new key and one more attempt (§21.6): iOS
  /// only.
  bool get renewsUnknownKey;

  /// Forgets the stored key that signed the last attempt, so the next
  /// attempt registers a new one (§21.6). Never throws.
  Future<void> forgetKey();
}

/// CONTRACT §21.6: Payriff refused this device's attestation.
const String attestationRefusedCode = '14030';

/// CONTRACT §21.6: Payriff does not know the App Attest key.
const String unknownAttestKeyCode = '14031';

/// CONTRACT §21.6: Payriff requires attestation and the request had none.
const String attestationRequiredCode = '14032';

/// The envelope `code` of [body], or `null` when it has none.
String? envelopeCodeOf(String body) {
  if (body.trim().isEmpty) return null;
  try {
    final Object? decoded = jsonDecode(body);
    if (decoded is Map<String, Object?>) {
      final Object? code = decoded['code'];
      return code is String ? code : null;
    }
  } on FormatException {
    return null;
  }
  return null;
}

/// CONTRACT §21.6: `failed(DEVICE_COMPROMISED)` for a `/pay` answer
/// [httpStatus] with [code] (`14030`, or `14031` a second time on iOS),
/// with the message of §16.16. Not retryable and not fatal: the order can
/// still be paid on another device.
PayriffError attestationRefusedError(int httpStatus, String code, String body) {
  Object? message;
  try {
    final Object? decoded = jsonDecode(body);
    if (decoded is Map<String, Object?>) message = decoded['message'];
  } on FormatException {
    message = null;
  }
  return PayriffError(
    code: PayriffErrorCode.deviceCompromised,
    message: deviceCompromisedError.message,
    httpStatus: httpStatus,
    payriffCode: code,
    supportTicket: splitPayriffMessage(message).$2,
  );
}

/// A random version-4 UUID from the platform CSPRNG.
String newIdempotencyKey([math.Random? random]) {
  final math.Random rng = random ?? math.Random.secure();
  final List<int> b = List<int>.generate(16, (_) => rng.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final String h = b.map((int x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
      '${h.substring(16, 20)}-${h.substring(20)}';
}

/// One Client API session: the publishable key, one order's client secret
/// and the app id.
///
/// Every request goes through it and carries the headers of CONTRACT §16.3,
/// [payriffSdkHeader] included. Every call returns the envelope's `payload`
/// (an empty map when it has none) or throws a [PayriffException] mapped as
/// in §16.3.
final class ClientApi {
  /// Creates a client. It owns a pinned `dart:io` client
  /// ([pinnedHttpClient], CONTRACT §16.15; never `http.Client()`, so a zone
  /// client from `http.runWithClient` never sees the client secret) and
  /// closes it in [close].
  ClientApi({
    required this.baseUrl,
    required this.publishableKey,
    required String clientSecret,
    required String? appId,
    required CardClock clock,
    SdkLogger? logger,
  }) : _clientSecret = clientSecret,
       _appId = appId,
       _clock = clock,
       _logger = logger ?? SdkLogger.silent,
       _client =
           (kDebugMode ? debugPayriffClientApiHttpClient?.call() : null) ??
           IOClient(pinnedHttpClient());

  /// The API base URL without a trailing slash: `PayriffConfig.apiBaseUrl`.
  final String baseUrl;

  /// The publishable key exactly as sent in `X-Public-Key`. Not secret; the
  /// App Attest Keychain account hashes it (CONTRACT §21.5).
  final String publishableKey;

  final String _clientSecret;
  final String? _appId;
  final CardClock _clock;
  final SdkLogger _logger;
  final http.Client _client;

  /// `GET /api/v3/client/orders/{orderId}`.
  Future<Map<String, Object?>> retrieveOrder(String orderId) =>
      _call('GET', clientOrderPath(orderId), timeout: clientGetTimeout);

  /// `GET /api/v3/client/orders/{orderId}/three-ds`, with [timeout]: 60 s
  /// after the 3-D Secure Method (CONTRACT §19.1).
  Future<Map<String, Object?>> threeDs(
    String orderId, {
    Duration timeout = clientGetTimeout,
  }) => _call('GET', clientOrderPath(orderId, '/three-ds'), timeout: timeout);

  /// `GET /api/v3/client/orders/{orderId}/status`.
  Future<Map<String, Object?>> status(String orderId) => _call(
    'GET',
    clientOrderPath(orderId, '/status'),
    timeout: clientGetTimeout,
  );

  /// `POST /api/v3/client/orders/{orderId}/pay` with [request]. A 429 is
  /// retried with the same bytes and idempotency key, and so is one request
  /// that got no response. `x-secret-key` is sent only with a card's
  /// wrapped key, never with a wallet token (CONTRACT §17.7).
  ///
  /// With [attestation] (CONTRACT §21), every attempt carries fresh
  /// attestation headers. Before the §16.3 mapping (§21.6): a 403 with code
  /// `14030` is `DEVICE_COMPROMISED`; a 403 with `14031` gets, when
  /// [attestation] renews keys (iOS), a new key and one more attempt with
  /// the same bytes and idempotency key, and a second `14031` is
  /// `DEVICE_COMPROMISED`; `14032` logs a warning. Anything else is mapped as
  /// before.
  Future<Map<String, Object?>> pay(
    String orderId,
    PayRequest request, {
    PayAttestation? attestation,
  }) async {
    final Uri url = Uri.parse('$baseUrl${clientOrderPath(orderId, '/pay')}');
    final String target = 'POST ${redactUrl(url.toString())}';
    final Map<String, String> headers = <String, String>{
      'Content-Type': 'application/json',
      'x-secret-key': ?request.wrappedKey,
      'X-Idempotency-Key': request.idempotencyKey,
    };
    bool keyRenewed = false;
    while (true) {
      final (int status, String text) = await _exchange(
        'POST',
        url,
        target,
        body: request.body,
        extraHeaders: headers,
        timeout: clientPostTimeout,
        retryNoResponseOnce: true,
        attemptHeaders: attestation?.headers,
      );
      if (status == 403) {
        final String? code = envelopeCodeOf(text);
        if (code == attestationRefusedCode) {
          throw PayriffException(attestationRefusedError(status, code!, text));
        }
        if (code == unknownAttestKeyCode &&
            attestation != null &&
            attestation.renewsUnknownKey) {
          if (keyRenewed) {
            throw PayriffException(
              attestationRefusedError(status, code!, text),
            );
          }
          keyRenewed = true;
          _logger.info(
            '$target: HTTP 403 ($unknownAttestKeyCode), retrying once with '
            'a new App Attest key',
          );
          await attestation.forgetKey();
          continue;
        }
        if (code == attestationRequiredCode) {
          _logger.warning(
            'Payriff requires device attestation for this payment '
            '($attestationRequiredCode).',
          );
        }
      }
      return parseClientResponse(status, text);
    }
  }

  /// CONTRACT §21.5: `POST /api/v3/client/orders/{orderId}/app-attest-key`
  /// with `{"keyId":"…","attestation":"<standard base64>"}`: the headers of
  /// every request plus `Content-Type`, but no `x-secret-key` and no
  /// `X-Idempotency-Key`. Sent once, without retries. Returns the HTTP
  /// status and the body; throws a [PayriffException] when no response
  /// arrived.
  Future<(int, String)> registerAppAttestKey(
    String orderId, {
    required String keyId,
    required String attestation,
  }) {
    final Uri url = Uri.parse(
      '$baseUrl${clientOrderPath(orderId, '/app-attest-key')}',
    );
    return _send(
      'POST',
      url,
      'POST ${redactUrl(url.toString())}',
      utf8.encode(
        jsonEncode(<String, Object?>{
          'keyId': keyId,
          'attestation': attestation,
        }),
      ),
      const <String, String>{'Content-Type': 'application/json'},
      clientPostTimeout,
    );
  }

  /// Closes the HTTP client.
  void close() => _client.close();

  Future<Map<String, Object?>> _call(
    String method,
    String path, {
    required Duration timeout,
  }) async {
    final Uri url = Uri.parse('$baseUrl$path');
    // CONTRACT §11: logged like any URL, so a long order id is shortened.
    final String target = '$method ${redactUrl(url.toString())}';
    final (int status, String text) = await _exchange(
      method,
      url,
      target,
      timeout: timeout,
    );
    return parseClientResponse(status, text);
  }

  /// One call with its retries: a 429 is retried after [rateLimitBackoff],
  /// and with [retryNoResponseOnce] one request that got no response is
  /// sent again after [payNetworkRetryDelay]. [attemptHeaders] are asked
  /// for before every attempt (CONTRACT §21: a fresh attestation each time).
  /// Returns the last answer's status and body.
  Future<(int, String)> _exchange(
    String method,
    Uri url,
    String target, {
    Uint8List? body,
    Map<String, String> extraHeaders = const <String, String>{},
    required Duration timeout,
    bool retryNoResponseOnce = false,
    Future<Map<String, String>> Function()? attemptHeaders,
  }) async {
    int rateLimitRetries = 0;
    bool retriedNoResponse = false;
    while (true) {
      final Map<String, String> headers = attemptHeaders == null
          ? extraHeaders
          : <String, String>{...extraHeaders, ...await attemptHeaders()};
      final (int, String) response;
      try {
        response = await _send(method, url, target, body, headers, timeout);
      } on PayriffException catch (e) {
        // A pinning failure is not retried: nothing was sent, and the
        // same server would be refused again.
        if (retryNoResponseOnce &&
            !retriedNoResponse &&
            e.error.code == PayriffErrorCode.networkError &&
            e.error.isRetryable) {
          retriedNoResponse = true;
          _logger.info('$target: no response, retrying once');
          await _clock.sleep(payNetworkRetryDelay);
          continue;
        }
        rethrow;
      }
      final (int status, String text) = response;
      if (status == 429 && rateLimitRetries < rateLimitBackoff.length) {
        final Duration wait = rateLimitBackoff[rateLimitRetries++];
        _logger.info(
          '$target: HTTP 429, retry $rateLimitRetries in '
          '${wait.inSeconds} s',
        );
        await _clock.sleep(wait);
        continue;
      }
      return (status, text);
    }
  }

  Future<(int, String)> _send(
    String method,
    Uri url,
    String target,
    Uint8List? body,
    Map<String, String> extraHeaders,
    Duration timeout,
  ) async {
    final http.Request request = http.Request(method, url)
      // The API does not redirect; a redirect would carry the client secret
      // somewhere else, so it is taken as the (unsuccessful) answer.
      ..followRedirects = false
      ..headers['Accept'] = 'application/json'
      ..headers['X-Public-Key'] = publishableKey
      ..headers['X-Client-Secret'] = _clientSecret
      ..headers.addAll(extraHeaders);
    final String? appId = _appId;
    if (appId != null) request.headers['X-Client-App-Id'] = appId;
    // CONTRACT §16.3: every Client API request, and only these, goes through
    // here, so every one says which SDK and version sent it.
    request.headers[payriffSdkHeader] = payriffSdkHeaderValue;
    if (body != null) request.bodyBytes = body;
    _logger.debug(target);
    if (httpDetailsLogged) {
      _logger.debug(
        'HTTP request\n'
        '${describeRequest(method, url, request.headers, body == null ? null : utf8.decode(body, allowMalformed: true))}',
      );
    }
    try {
      final http.StreamedResponse streamed = await _client
          .send(request)
          .timeout(timeout);
      final (int status, Uint8List bytes) = await _readCapped(
        streamed,
      ).timeout(timeout);
      final String text = utf8.decode(bytes, allowMalformed: true);
      _logger.debug('$target -> HTTP $status');
      if (httpDetailsLogged) {
        _logger.debug(
          'HTTP response\n'
          '${describeResponse(status, method, url, streamed.headers, text)}',
        );
      }
      return (status, text);
    } on _TooLarge catch (e) {
      _logger.warning('$target: the response is too large');
      return (e.status, '');
    } on TimeoutException {
      _logger.warning('$target timed out');
      throw PayriffException(
        PayriffError(
          code: PayriffErrorCode.networkError,
          message: 'The request timed out after ${timeout.inSeconds} s.',
          isRetryable: true,
        ),
      );
    } on TlsException {
      // CONTRACT §16.15: the server's certificate failed the pinned
      // validation (a HandshakeException or CertificateException), so the
      // TLS handshake ended before the request was sent.
      _logger.warning('$target: the server certificate could not be verified');
      throw const PayriffException(pinningFailure);
    } on Object {
      // The exception text is not kept: an HTTP client may quote headers.
      _logger.warning('$target failed: no response');
      throw const PayriffException(
        PayriffError(
          code: PayriffErrorCode.networkError,
          message: 'The request failed before a response arrived.',
          isRetryable: true,
        ),
      );
    }
  }

  static Future<(int, Uint8List)> _readCapped(
    http.StreamedResponse response,
  ) async {
    final int status = response.statusCode;
    final int? declared = response.contentLength;
    if (declared != null && declared > maxResponseBytes) {
      unawaited(response.stream.listen(null).cancel());
      throw _TooLarge(status);
    }
    final BytesBuilder bytes = BytesBuilder(copy: false);
    await for (final List<int> chunk in response.stream) {
      bytes.add(chunk);
      if (bytes.length > maxResponseBytes) throw _TooLarge(status);
    }
    return (status, bytes.takeBytes());
  }
}

final class _TooLarge implements Exception {
  const _TooLarge(this.status);

  final int status;
}

/// CONTRACT §16.3: the envelope `payload` of a successful answer (HTTP 2xx
/// and `code` `00000`), or a [PayriffException] with the mapped error.
Map<String, Object?> parseClientResponse(int httpStatus, String body) {
  Map<String, Object?>? envelope;
  if (body.trim().isNotEmpty) {
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is Map<String, Object?>) envelope = decoded;
    } on FormatException {
      envelope = null;
    }
  }
  final Object? rawCode = envelope?['code'];
  final String? code = rawCode is String ? rawCode : null;
  if (httpStatus >= 200 && httpStatus < 300 && code == '00000') {
    final Object? payload = envelope!['payload'];
    return payload is Map<String, Object?> ? payload : <String, Object?>{};
  }
  throw PayriffException(
    mapClientError(httpStatus, code, envelope?['message']),
  );
}

/// Splits a Payriff message at its first newline: the trimmed first line and
/// the digits after `Support ticket:` in the rest, when present.
(String?, String?) splitPayriffMessage(Object? raw) {
  if (raw is! String) return (null, null);
  final int newline = raw.indexOf('\n');
  final String head = (newline < 0 ? raw : raw.substring(0, newline)).trim();
  final String rest = newline < 0 ? '' : raw.substring(newline + 1);
  final String? ticket = RegExp(
    r'Support ticket:\s*(\d+)',
  ).firstMatch(rest)?.group(1);
  return (head.isEmpty ? null : head, ticket);
}

/// CONTRACT §16.3 (`card_api.json` → `errors`): the error for an
/// unsuccessful answer. [message] is the envelope's `message`.
PayriffError mapClientError(int httpStatus, String? code, Object? message) {
  final (String? text, String? ticket) = splitPayriffMessage(message);
  PayriffError error(
    PayriffErrorCode kind,
    String fallback, {
    bool fatal = false,
    bool retryable = false,
  }) => PayriffError(
    code: kind,
    message: text ?? fallback,
    isRetryable: retryable,
    httpStatus: httpStatus,
    payriffCode: code,
    supportTicket: ticket,
    isFatal: fatal,
  );
  if (httpStatus == 401) {
    return error(
      PayriffErrorCode.unauthorized,
      'Payriff rejected the publishable key or this app (HTTP 401).',
      fatal: true,
    );
  }
  if (httpStatus == 404) {
    return error(
      PayriffErrorCode.sessionExpired,
      'The order was not found or its client secret expired.',
      fatal: true,
    );
  }
  if (httpStatus == 429) {
    return error(
      PayriffErrorCode.rateLimited,
      'Too many requests (HTTP 429).',
      fatal: true,
    );
  }
  if (httpStatus == 400 && code == '15400') {
    return error(
      PayriffErrorCode.invalidRequest,
      'Payriff rejected the request format.',
    );
  }
  if (httpStatus == 400) {
    return error(PayriffErrorCode.orderNotPayable, 'The order cannot be paid.');
  }
  return error(
    PayriffErrorCode.paymentFailed,
    'The payment failed (HTTP $httpStatus).',
    retryable: true,
  );
}

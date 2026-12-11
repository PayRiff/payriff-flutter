import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../error.dart';

/// What the native device integrity checks found (CONTRACT §16.16):
/// whether the device is compromised and the names of the signals that
/// matched, for example `su binary` or `Frida`.
typedef DeviceIntegrityReport = ({bool compromised, List<String> signals});

/// How the Apple Pay sheet of `applePayPresent` ended its first part
/// (CONTRACT §17.6).
sealed class ApplePaySheetEvent {
  const ApplePaySheetEvent();
}

/// The customer authorized the payment. The sheet waits, with its handler
/// open, until `applePayComplete`.
final class ApplePayAuthorized extends ApplePaySheetEvent {
  /// Creates the event for [paymentData].
  const ApplePayAuthorized(this.paymentData);

  /// `PKPaymentToken.paymentData` as UTF-8 text, unchanged; `null` when it
  /// is not UTF-8. The wallet token: never logged.
  final String? paymentData;

  @override
  String toString() => 'ApplePayAuthorized(<redacted>)';
}

/// The sheet closed without an authorization.
final class ApplePayClosed extends ApplePaySheetEvent {
  /// Creates the event.
  const ApplePayClosed();
}

/// The sheet could not be shown.
final class ApplePayNotPresented extends ApplePaySheetEvent {
  /// Creates the event.
  const ApplePayNotPresented();
}

/// The result of `googlePayLoad` (CONTRACT §17.5 step 3).
sealed class GooglePayLoadResult {
  const GooglePayLoadResult();
}

/// Google Pay returned payment data.
final class GooglePayOk extends GooglePayLoadResult {
  /// Creates the result for [token].
  const GooglePayOk(this.token);

  /// `paymentMethodData.tokenizationData.token`, exactly as Google Pay
  /// returned it; `null` when it was missing. The wallet token: never
  /// logged.
  final String? token;

  @override
  String toString() => 'GooglePayOk(<redacted>)';
}

/// The customer closed the Google Pay sheet.
final class GooglePayCancelled extends GooglePayLoadResult {
  /// Creates the result.
  const GooglePayCancelled();
}

/// Google Pay failed with the status [code].
final class GooglePayError extends GooglePayLoadResult {
  /// Creates the result for [code].
  const GooglePayError(this.code);

  /// The Google Play services status code, for example 10 (`DEVELOPER_ERROR`)
  /// or 8 (`INTERNAL_ERROR`).
  final int code;
}

/// The reply of `playIntegrityToken` (CONTRACT §21.4).
sealed class PlayIntegrityReply {
  const PlayIntegrityReply();
}

/// Play Integrity returned a token.
final class PlayIntegrityToken extends PlayIntegrityReply {
  /// Creates the reply for [token].
  const PlayIntegrityToken(this.token);

  /// The Standard API's integrity token, for `X-Integrity-Token`. Never
  /// logged.
  final String token;

  @override
  String toString() => 'PlayIntegrityToken(<redacted>)';
}

/// Play Integrity returned no token.
final class PlayIntegrityFailure extends PlayIntegrityReply {
  /// Creates the reply for [reason].
  const PlayIntegrityFailure(this.reason);

  /// The `X-Integrity-Error` value of CONTRACT §21.4:
  /// `PLAY_SERVICES_UNAVAILABLE`, `PLAY_INTEGRITY_ERROR:<code>` or
  /// `PLAY_INTEGRITY_ERROR:UNKNOWN`.
  final String reason;

  @override
  String toString() => 'PlayIntegrityFailure($reason)';
}

/// The reply of an App Attest call (CONTRACT §21.5): its value, or a
/// failure.
sealed class AppAttestReply<T> {
  const AppAttestReply();
}

/// The App Attest call returned [value].
final class AppAttestOk<T> extends AppAttestReply<T> {
  /// Creates the reply.
  const AppAttestOk(this.value);

  /// The keyId, the attestation object or the assertion. Never logged.
  final T value;

  @override
  String toString() => 'AppAttestOk(<redacted>)';
}

/// The App Attest call failed.
final class AppAttestFailure<T> extends AppAttestReply<T> {
  /// Creates the reply; [dcErrorCode] is `null` for anything but a
  /// `DCError`.
  const AppAttestFailure([this.dcErrorCode]);

  /// The raw value of the `DCError` code, for example 3 for `invalidKey`;
  /// `null` when the failure was something else.
  final int? dcErrorCode;

  @override
  String toString() => 'AppAttestFailure($dcErrorCode)';
}

/// The one wrapper around the plugin's `payriff/native` method channel
/// (CONTRACT §16.11): card encryption, the app id and name, screen
/// protection, hardened external launches, the removal of 3-D Secure website
/// data (§9.1a), the device integrity checks (§16.16), PassKit and the
/// Google Pay API (§17), the OS version check of `Payriff.isSupported`
/// (§18.8), the Android observer of the 3-D Secure WebView's requests
/// (§16.8), whose reports come back on the same channel, and the platform
/// calls of device attestation (§21.7: Play Integrity, App Attest and the
/// Keychain item of the App Attest key). Nothing else in the SDK touches
/// the channel; the wallet buttons have their own channels
/// (`payriff/apple_pay_button/<id>`, `payriff/google_pay_button/<id>`) for
/// their taps.
///
/// Arguments and replies are never logged: `encryptCard` carries card data,
/// the wallet replies carry the wallet tokens, and the attestation calls
/// carry the request hash, the token, the keyId, the attestation object and
/// the assertion (CONTRACT §21.8).
abstract final class NativeBridge {
  /// The channel. Tests mock it with
  /// `TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
  /// .setMockMethodCallHandler`.
  static const MethodChannel channel = MethodChannel('payriff/native');

  /// How long Dart waits for the Apple Pay sheet to go away after it was
  /// completed, before it goes on anyway. The plugin answers when PassKit
  /// has dismissed the sheet, normally within a second or two.
  static const Duration applePayDismissTimeout = Duration(seconds: 30);

  static Future<String?>? _appId;
  static Future<String?>? _appName;

  /// CONTRACT §16.6: encrypts the card JSON [card] (UTF-8) with a fresh
  /// AES-256-GCM key and IV, wrapped with RSA-OAEP-SHA-256 under [spki].
  ///
  /// Returns `encryptedMessage` (Base64 ciphertext‖tag) and `wrappedKey`
  /// (Base64 RSA ciphertext, sent as `x-secret-key`). Throws a
  /// [PayriffException] when the device cannot encrypt; the error never
  /// carries the platform's message or details.
  static Future<({String encryptedMessage, String wrappedKey})> encryptCard(
    Uint8List card,
    Uint8List spki,
  ) async {
    final Object? reply;
    try {
      reply = await channel.invokeMethod<Object?>(
        'encryptCard',
        <String, Object?>{'card': card, 'spki': spki},
      );
    } on PlatformException catch (e) {
      throw _encryptionFailed(e.code);
    } on MissingPluginException {
      throw _encryptionFailed('missing_plugin');
    }
    if (reply is Map) {
      final Object? message = reply['encryptedMessage'];
      final Object? key = reply['wrappedKey'];
      if (message is String &&
          message.isNotEmpty &&
          key is String &&
          key.isNotEmpty) {
        return (encryptedMessage: message, wrappedKey: key);
      }
    }
    throw _encryptionFailed('invalid_reply');
  }

  static PayriffException _encryptionFailed(String reason) => PayriffException(
    PayriffError(
      code: PayriffErrorCode.unknown,
      message: 'The card could not be encrypted on this device ($reason).',
    ),
  );

  /// The app's identity for `X-Client-App-Id`: the iOS bundle id or the
  /// Android package name. `null` when unknown (the header is then
  /// omitted). Asked once per process.
  static Future<String?> appId() => _appId ??= _readAppId();

  static final RegExp _appIdShape = RegExp(r'^[A-Za-z0-9._-]{1,255}$');

  static Future<String?> _readAppId() async {
    try {
      final String? id = await channel.invokeMethod<String>('appId');
      // Only a plain bundle id or package name becomes a header value.
      return id != null && _appIdShape.hasMatch(id) ? id : null;
    } on Object {
      return null;
    }
  }

  /// CONTRACT §16.0 item 4: screen protection, reference-counted by the
  /// native side (`true` adds one, `false` removes one). Never throws: a
  /// missing plugin must not break a payment.
  static Future<void> setSecure(bool secure) async {
    try {
      await channel.invokeMethod<void>('setSecure', <String, Object?>{
        'secure': secure,
      });
    } on Object {
      // Logged by nobody: the call has no payment data and no fallback.
    }
  }

  /// CONTRACT §7.5: opens [url] in another app through the native,
  /// hardened launcher (no `file:`/`content:`/`javascript:`/`data:`;
  /// Android `intent:` URLs without component, selector or URI grants).
  /// Returns whether an app handled it; `false` on any failure.
  static Future<bool> openExternal(String url) async {
    try {
      return await channel.invokeMethod<bool>('openExternal', <String, Object?>{
            'url': url,
          }) ??
          false;
    } on Object {
      return false;
    }
  }

  /// CONTRACT §9.1a: removes the website data that a payment's 3-D Secure
  /// WebViews left for the sites they loaded. iOS removes the default data
  /// store's records whose display name is one of [hosts] or a parent domain
  /// of one; Android deletes the web storage of [origins], expires the
  /// cookies of [urls] and clears the WebView cache. Completes when the
  /// native side is done.
  ///
  /// Throws when that fails (a [PlatformException], or a
  /// [MissingPluginException] without the plugin): the caller logs it and
  /// goes on.
  static Future<void> clearWebsiteData({
    required List<String> hosts,
    required List<String> origins,
    required List<String> urls,
  }) => channel.invokeMethod<void>('clearWebsiteData', <String, Object?>{
    'hosts': hosts,
    'origins': origins,
    'urls': urls,
  });

  // A signal name as the plugin reports it: a few words, never a path or
  // file contents.
  static final RegExp _signalShape = RegExp(r'^[A-Za-z0-9 _.\-]{1,40}$');

  /// CONTRACT §16.16: runs the plugin's root, jailbreak, hooking and
  /// debugger checks. The plugin may keep its root and jailbreak file
  /// results for the process; the hooking and debugger checks run at every
  /// call.
  ///
  /// `null` when the checks cannot complete (no plugin, a platform error, or
  /// a reply without a `compromised` flag); `deviceIntegrityReport` turns
  /// that into a compromised device (it fails closed). Signal names of
  /// another shape are dropped; a device with a signal counts as
  /// compromised. Never throws.
  static Future<DeviceIntegrityReport?> deviceIntegrity() async {
    final Object? reply;
    try {
      reply = await channel.invokeMethod<Object?>('deviceIntegrity');
    } on Object {
      return null;
    }
    if (reply is! Map) return null;
    final Object? compromised = reply['compromised'];
    if (compromised is! bool) return null;
    final Object? signals = reply['signals'];
    final List<String> names = <String>[
      if (signals is List)
        for (final Object? signal in signals)
          if (signal is String && _signalShape.hasMatch(signal)) signal,
    ];
    return (
      compromised: compromised || names.isNotEmpty,
      signals: List<String>.unmodifiable(names),
    );
  }

  /// The app's display name, the last fallback of the wallet sheets'
  /// merchant name (CONTRACT §17.4): iOS `CFBundleDisplayName`, then
  /// `CFBundleName`; Android the application label. `null` when unknown.
  /// Asked once per process.
  static Future<String?> appName() => _appName ??= _readAppName();

  static Future<String?> _readAppName() async {
    try {
      final String? name = await channel.invokeMethod<String>('appName');
      final String? trimmed = name?.trim();
      return trimmed == null || trimmed.isEmpty ? null : trimmed;
    } on Object {
      return null;
    }
  }

  // ---------------------------------------------------------------------
  // Apple Pay (CONTRACT §17.6), iOS

  /// `PKPaymentAuthorizationController.canMakePayments(usingNetworks:
  /// capabilities:)` with [networks] (`PKPaymentNetwork` names) and
  /// [capabilities] (`PKMerchantCapability` names). `false` on any failure.
  static Future<bool> applePayCanMakePayments({
    required List<String> networks,
    required List<String> capabilities,
  }) async {
    try {
      return await channel.invokeMethod<bool>(
            'applePayCanMakePayments',
            <String, Object?>{
              'networks': networks,
              'capabilities': capabilities,
            },
          ) ??
          false;
    } on Object {
      return false;
    }
  }

  /// Presents the Apple Pay sheet for [request] (see `applePayRequest`) and
  /// completes when the customer authorizes the payment
  /// ([ApplePayAuthorized]) or closes the sheet ([ApplePayClosed]), or with
  /// [ApplePayNotPresented] when it cannot be shown. After an authorization
  /// the sheet stays up until [applePayComplete]; if that does not arrive
  /// within 25 s, the plugin completes it with `.failure` itself. Never
  /// throws.
  static Future<ApplePaySheetEvent> applePayPresent(
    Map<String, Object?> request,
  ) async {
    final Object? reply;
    try {
      reply = await channel.invokeMethod<Object?>('applePayPresent', request);
    } on Object {
      return const ApplePayNotPresented();
    }
    if (reply is! Map) return const ApplePayNotPresented();
    switch (reply['event']) {
      case 'authorized':
        final Object? data = reply['paymentData'];
        return ApplePayAuthorized(data is String ? data : null);
      case 'closed':
        return const ApplePayClosed();
    }
    return const ApplePayNotPresented();
  }

  /// Completes the authorization of [applePayPresent] with [success] (the
  /// plugin calls PassKit's handler exactly once) and completes when the
  /// sheet is gone; after `.failure` the plugin dismisses it at once.
  /// Completes with the status the sheet got: `false` when the plugin had
  /// already completed it with `.failure` (no decision within 25 s). Goes
  /// on after [applePayDismissTimeout] at the latest. Never throws.
  static Future<bool> applePayComplete({required bool success}) async {
    try {
      final Object? reply = await channel
          .invokeMethod<Object?>('applePayComplete', <String, Object?>{
            'status': success ? 'success' : 'failure',
          })
          .timeout(applePayDismissTimeout);
      if (reply is Map && reply['status'] is String) {
        return reply['status'] == 'success';
      }
    } on Object {
      // A missing plugin or a lost reply: the sheet is taken as gone.
    }
    return success;
  }

  // ---------------------------------------------------------------------
  // Google Pay (CONTRACT §17.5), Android

  /// `PaymentsClient.isReadyToPay` in [environment] (`TEST` or
  /// `PRODUCTION`) with the `isReadyToPayRequest` JSON [request]. An error
  /// counts as `false`. Never throws.
  static Future<bool> googlePayIsReady({
    required String environment,
    required String request,
  }) async {
    try {
      return await channel.invokeMethod<bool>(
            'googlePayIsReady',
            <String, Object?>{'environment': environment, 'request': request},
          ) ??
          false;
    } on Object {
      return false;
    }
  }

  /// `PaymentsClient.loadPaymentData` in [environment] with the
  /// `paymentDataRequest` JSON [request]: shows the Google Pay sheet and
  /// completes with its result. A failure of the channel itself is
  /// [GooglePayError] 8 (`INTERNAL_ERROR`). Never throws.
  static Future<GooglePayLoadResult> googlePayLoad({
    required String environment,
    required String request,
  }) async {
    const GooglePayLoadResult internalError = GooglePayError(8);
    final Object? reply;
    try {
      reply = await channel.invokeMethod<Object?>(
        'googlePayLoad',
        <String, Object?>{'environment': environment, 'request': request},
      );
    } on Object {
      return internalError;
    }
    if (reply is! Map) return internalError;
    switch (reply['status']) {
      case 'ok':
        final Object? token = reply['token'];
        return GooglePayOk(token is String ? token : null);
      case 'cancelled':
        return const GooglePayCancelled();
      case 'error':
        final Object? code = reply['code'];
        return GooglePayError(code is int ? code : 8);
    }
    return internalError;
  }

  /// CONTRACT §18.8: whether the OS can run the SDK's payments, iOS 16 or
  /// later or Android 7.0 (API 24) or later, as the plugin reports it.
  /// `false` on any other platform, without the plugin, and on any failure.
  /// Never throws.
  static Future<bool> isSupported() async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.iOS:
      case TargetPlatform.android:
        break;
      case TargetPlatform.fuchsia:
      case TargetPlatform.linux:
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
        return false;
    }
    try {
      return await channel.invokeMethod<bool>('isSupported') ?? false;
    } on Object {
      return false;
    }
  }

  // ---------------------------------------------------------------------
  // Device attestation (CONTRACT §21.7). Dart decides what to attest, binds
  // it, builds the headers and keeps the time limit; these are the platform
  // calls only.

  // A header value: visible ASCII, no spaces, at most 64 KiB (a Play
  // Integrity token is a few kilobytes).
  static final RegExp _headerSafe = RegExp(r'^[\x21-\x7E]{1,65536}$');

  // A reason the plugin may give for a missing Play Integrity token
  // (CONTRACT §21.4); the timeout and a missing project number are Dart's.
  static final RegExp _playIntegrityReason = RegExp(
    r'^(?:PLAY_SERVICES_UNAVAILABLE|PLAY_INTEGRITY_ERROR:(?:-?\d{1,9}|UNKNOWN))$',
  );

  static const PlayIntegrityReply _playIntegrityUnknown = PlayIntegrityFailure(
    'PLAY_INTEGRITY_ERROR:UNKNOWN',
  );

  /// Android (CONTRACT §21.4): a Play Integrity token of the Standard API
  /// for [requestHash], from the plugin's provider for [cloudProjectNumber].
  /// The plugin prepares the provider when it has none (one per process and
  /// project number, never two prepares at once) and, when the request
  /// fails with `INTEGRITY_TOKEN_PROVIDER_INVALID`, prepares it again and
  /// requests again, once. A token that cannot be a header value, a missing
  /// plugin and any other failure give `PLAY_INTEGRITY_ERROR:UNKNOWN`. Never
  /// throws.
  static Future<PlayIntegrityReply> playIntegrityToken({
    required int cloudProjectNumber,
    required String requestHash,
  }) async {
    final Object? reply;
    try {
      reply = await channel.invokeMethod<Object?>(
        'playIntegrityToken',
        <String, Object?>{
          'cloudProjectNumber': cloudProjectNumber,
          'requestHash': requestHash,
        },
      );
    } on Object {
      return _playIntegrityUnknown;
    }
    if (reply is! Map) return _playIntegrityUnknown;
    final Object? token = reply['token'];
    if (token is String) {
      return _headerSafe.hasMatch(token)
          ? PlayIntegrityToken(token)
          : _playIntegrityUnknown;
    }
    final Object? error = reply['error'];
    if (error is String && _playIntegrityReason.hasMatch(error)) {
      return PlayIntegrityFailure(error);
    }
    return _playIntegrityUnknown;
  }

  /// Android (CONTRACT §21.2, warm-up): prepares the plugin's Play Integrity
  /// provider for [cloudProjectNumber] in the background, so that a later
  /// [playIntegrityToken] waits less. Completes when the plugin is done;
  /// never throws and reports nothing.
  static Future<void> playIntegrityPrepare(int cloudProjectNumber) async {
    try {
      await channel.invokeMethod<Object?>(
        'playIntegrityPrepare',
        <String, Object?>{'cloudProjectNumber': cloudProjectNumber},
      );
    } on Object {
      // Warming up never shows an error; the payment prepares again.
    }
  }

  /// iOS (CONTRACT §21.5): `DCAppAttestService.shared.isSupported`, `false`
  /// before iOS 14 and on the simulator. `null` when the plugin cannot
  /// answer. Never throws.
  static Future<bool?> appAttestIsSupported() async {
    try {
      return await channel.invokeMethod<bool>('appAttestIsSupported');
    } on Object {
      return null;
    }
  }

  /// iOS: `DCAppAttestService.generateKey()`: the new key's keyId. Never
  /// throws.
  static Future<AppAttestReply<String>> appAttestGenerateKey() async {
    final AppAttestReply<Object?> reply = await _appAttestCall(
      'appAttestGenerateKey',
      'keyId',
    );
    return switch (reply) {
      AppAttestOk<Object?>(:final Object? value)
          when value is String && _headerSafe.hasMatch(value) =>
        AppAttestOk<String>(value),
      AppAttestFailure<Object?>(:final int? dcErrorCode) =>
        AppAttestFailure<String>(dcErrorCode),
      _ => const AppAttestFailure<String>(),
    };
  }

  /// iOS: `DCAppAttestService.attestKey(_:clientDataHash:)` for [keyId]: the
  /// attestation object. Never throws.
  static Future<AppAttestReply<Uint8List>> appAttestAttestKey({
    required String keyId,
    required Uint8List clientDataHash,
  }) => _appAttestBytes('appAttestAttestKey', 'attestation', <String, Object?>{
    'keyId': keyId,
    'clientDataHash': clientDataHash,
  });

  /// iOS: `DCAppAttestService.generateAssertion(_:clientDataHash:)` for
  /// [keyId]: the assertion. Never throws.
  static Future<AppAttestReply<Uint8List>> appAttestGenerateAssertion({
    required String keyId,
    required Uint8List clientDataHash,
  }) => _appAttestBytes(
    'appAttestGenerateAssertion',
    'assertion',
    <String, Object?>{'keyId': keyId, 'clientDataHash': clientDataHash},
  );

  static Future<AppAttestReply<Uint8List>> _appAttestBytes(
    String method,
    String key,
    Map<String, Object?> arguments,
  ) async {
    final AppAttestReply<Object?> reply = await _appAttestCall(
      method,
      key,
      arguments,
    );
    return switch (reply) {
      AppAttestOk<Object?>(:final Object? value)
          when value is Uint8List && value.isNotEmpty =>
        AppAttestOk<Uint8List>(value),
      AppAttestFailure<Object?>(:final int? dcErrorCode) =>
        AppAttestFailure<Uint8List>(dcErrorCode),
      _ => const AppAttestFailure<Uint8List>(),
    };
  }

  // A reply `{<key>: value}`, `{dcError: <raw value>}` or anything else (a
  // failure that is not a `DCError`).
  static Future<AppAttestReply<Object?>> _appAttestCall(
    String method,
    String key, [
    Map<String, Object?>? arguments,
  ]) async {
    final Object? reply;
    try {
      reply = await channel.invokeMethod<Object?>(method, arguments);
    } on Object {
      return const AppAttestFailure<Object?>();
    }
    if (reply is! Map) return const AppAttestFailure<Object?>();
    if (reply.containsKey(key)) return AppAttestOk<Object?>(reply[key]);
    final Object? code = reply['dcError'];
    return AppAttestFailure<Object?>(
      code is int && code >= -99999 && code <= 99999 ? code : null,
    );
  }

  /// iOS: the keyId stored in the Keychain for [account]
  /// (`<API host>/<publishable key hash>`, CONTRACT §21.5), or `null` when
  /// there is none, it cannot be read or it is not a keyId. Never throws.
  static Future<String?> appAttestStoredKeyId(String account) async {
    try {
      final Object? reply = await channel.invokeMethod<Object?>(
        'appAttestReadKeyId',
        <String, Object?>{'account': account},
      );
      if (reply is Map) {
        final Object? keyId = reply['keyId'];
        if (keyId is String && _headerSafe.hasMatch(keyId)) return keyId;
      }
    } on Object {
      // Read as no key: a new one is registered.
    }
    return null;
  }

  /// iOS: stores [keyId] in the Keychain for [account] (generic password,
  /// service `com.payriff.sdk.app-attest`, this device only, after the first
  /// unlock, not synchronized). `false` when it could not be stored. Never
  /// throws.
  static Future<bool> appAttestStoreKeyId(String account, String keyId) async {
    try {
      final Object? reply = await channel.invokeMethod<Object?>(
        'appAttestStoreKeyId',
        <String, Object?>{'account': account, 'keyId': keyId},
      );
      return reply is Map && reply['stored'] == true;
    } on Object {
      return false;
    }
  }

  /// iOS: deletes the keyId stored for [account], only while it is still
  /// [keyId], so a newer key is never removed. Never throws.
  static Future<void> appAttestDeleteKeyId(String account, String keyId) async {
    try {
      await channel.invokeMethod<Object?>(
        'appAttestDeleteKeyId',
        <String, Object?>{'account': account, 'keyId': keyId},
      );
    } on Object {
      // Nothing to do: the next attempt finds the key and Payriff decides.
    }
  }

  /// iOS (CONTRACT §21.5): deletes the 1.1 item of the API [host], whose
  /// account is the bare host, whatever keyId it holds. The same
  /// `appAttestDeleteKeyId` call without a `keyId`, so the plugin deletes
  /// it without reading it. Never throws.
  static Future<void> appAttestDeleteLegacyKeyId(String host) async {
    try {
      await channel.invokeMethod<Object?>(
        'appAttestDeleteKeyId',
        <String, Object?>{'account': host},
      );
    } on Object {
      // Never read either way: the next process tries again.
    }
  }

  // ---------------------------------------------------------------------
  // The 3-D Secure request observer (CONTRACT §16.8, revision 13), Android

  static final Map<int, void Function(String url, {required bool isMainFrame})>
  _threeDsListeners =
      <int, void Function(String url, {required bool isMainFrame})>{};
  static bool _handlesCalls = false;

  /// Asks the plugin to observe the requests of webview_flutter_android's
  /// WebView [identifier] (`AndroidWebViewController.webViewIdentifier`):
  /// every main-frame request, and subframe requests to the gateway callback
  /// of the API on [apiHost], reach [onRequest]. Android reports neither the
  /// bank's POST to the callback nor its redirect as a navigation. Called
  /// again before each page load, so a WebView client that webview_flutter
  /// replaced is wrapped again. `false` when the observer cannot be
  /// installed: no plugin, an unknown WebView, or a WebView that cannot tell
  /// its client. Never throws.
  static Future<bool> observeThreeDsRequests(
    int identifier, {
    required String apiHost,
    required void Function(String url, {required bool isMainFrame}) onRequest,
  }) async {
    _threeDsListeners[identifier] = onRequest;
    if (!_handlesCalls) {
      _handlesCalls = true;
      channel.setMethodCallHandler(_handleCall);
    }
    bool installed = false;
    try {
      installed =
          await channel.invokeMethod<bool>(
            'observeThreeDsRequests',
            <String, Object?>{'id': identifier, 'apiHost': apiHost},
          ) ??
          false;
    } on Object {
      installed = false;
    }
    if (!installed) _threeDsListeners.remove(identifier);
    return installed;
  }

  /// Stops observing the WebView [identifier]; the plugin puts
  /// webview_flutter's own client back. Never throws.
  static Future<void> stopObservingThreeDsRequests(int identifier) async {
    _threeDsListeners.remove(identifier);
    try {
      await channel.invokeMethod<void>(
        'stopObservingThreeDsRequests',
        <String, Object?>{'id': identifier},
      );
    } on Object {
      // The WebView goes away with the sheet anyway.
    }
  }

  /// Calls from the plugin: `threeDsRequest` {id, url, mainFrame}.
  static Future<Object?> _handleCall(MethodCall call) async {
    if (call.method != 'threeDsRequest') {
      throw MissingPluginException('No handler for ${call.method}');
    }
    final Object? arguments = call.arguments;
    if (arguments is! Map) return null;
    final Object? id = arguments['id'];
    final Object? url = arguments['url'];
    final Object? mainFrame = arguments['mainFrame'];
    if (id is int && url is String && mainFrame is bool) {
      _threeDsListeners[id]?.call(url, isMainFrame: mainFrame);
    }
    return null;
  }

  /// Forgets the cached app id and name, and the 3-D Secure request
  /// listeners (`Payriff.debugReset`).
  static void resetCache() {
    _appId = null;
    _appName = null;
    _threeDsListeners.clear();
  }
}

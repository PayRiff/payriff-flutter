/// CONTRACT §16.8 (revision 13): the requests of the visible 3-D Secure
/// WebView that Android does not report as navigations. The bank POSTs its
/// `cres` to Payriff's gateway callback and gets a redirect; Android shows
/// neither as a navigation request, and its page start only names the page
/// the redirect leads to.
library;

import 'package:flutter/foundation.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../native_bridge.dart';

/// Gets a request of the visible 3-D Secure WebView.
typedef ThreeDsRequestCallback =
    void Function(String url, {required bool isMainFrame});

/// Sees the requests of the visible 3-D Secure WebView: every main-frame
/// request, and subframe requests to Payriff's gateway callback.
abstract interface class ThreeDsRequestObserver {
  /// Starts observing [web], or renews the observation before another page
  /// load, for the API at [apiBaseUrl]. [onRequest] gets each request.
  /// Completes with `false` when the observer cannot be installed; the sheet
  /// then polls the status while the bank page shows. Never throws.
  Future<bool> observe(
    WebViewController web, {
    required String apiBaseUrl,
    required ThreeDsRequestCallback onRequest,
  });

  /// Stops observing [web]. Never throws.
  Future<void> stop(WebViewController web);
}

/// The plugin's observer of webview_flutter_android's WebView: it wraps the
/// WebView's client in one that forwards every call unchanged and reports
/// requests from `shouldInterceptRequest`.
final class PluginThreeDsRequestObserver implements ThreeDsRequestObserver {
  /// Creates the observer.
  const PluginThreeDsRequestObserver();

  static int? _identifier(WebViewController web) {
    final Object platform = web.platform;
    if (platform is! AndroidWebViewController) return null;
    try {
      return platform.webViewIdentifier;
    } on Object {
      return null;
    }
  }

  @override
  Future<bool> observe(
    WebViewController web, {
    required String apiBaseUrl,
    required ThreeDsRequestCallback onRequest,
  }) async {
    final int? identifier = _identifier(web);
    final String host = Uri.tryParse(apiBaseUrl)?.host ?? '';
    if (identifier == null || host.isEmpty) return false;
    return NativeBridge.observeThreeDsRequests(
      identifier,
      apiHost: host,
      onRequest: onRequest,
    );
  }

  @override
  Future<void> stop(WebViewController web) async {
    final int? identifier = _identifier(web);
    if (identifier != null) {
      await NativeBridge.stopObservingThreeDsRequests(identifier);
    }
  }
}

/// Replaces [PluginThreeDsRequestObserver] in tests, which have no
/// webview_flutter_android WebView. For tests only.
@visibleForTesting
ThreeDsRequestObserver? debugPayriffThreeDsRequestObserver;

/// The observer of the 3-D Secure sheet on Android.
ThreeDsRequestObserver get threeDsRequestObserver =>
    debugPayriffThreeDsRequestObserver ?? const PluginThreeDsRequestObserver();

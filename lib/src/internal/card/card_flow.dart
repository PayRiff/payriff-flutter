/// CONTRACT §16.7 and §16.8: `confirmCardPayment` after validation (load
/// the order, encrypt, `/pay`, run `nextAction`, 3-D Secure, status
/// polling), and the state of the 3DS sheet. Wallet payments (§17.5–§17.7)
/// share everything from `/pay` on. No widgets: the sheet renders a
/// [ThreeDsSession].
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../card/client_order.dart';
import '../../error.dart';
import '../../result.dart';
import '../../status.dart';
import '../logger.dart';
import '../native_bridge.dart';
import '../status_resolution.dart';
import '../strings.dart';
import '../url_policy.dart';
import '../wallet/wallet_rules.dart';
import 'attestation.dart';
import 'card_clock.dart';
import 'card_crypto.dart';
import 'client_api.dart';
import 'next_action.dart';
import 'three_ds_policy.dart';
import 'three_ds_website_data.dart';

/// Status polling interval (CONTRACT §16.7 step 5).
const Duration cardPollInterval = Duration(milliseconds: 2500);

/// Status polling timeout.
const Duration cardPollTimeout = Duration(seconds: 120);

/// The status check interval while the bank page shows, when the Android
/// request observer could not be installed (CONTRACT §16.8, revision 13).
const Duration threeDsPagePollInterval = Duration(seconds: 3);

/// How long the hidden 3-D Secure Method WebViews may take to load their
/// first page before `/three-ds` is called (CONTRACT §19.1 step 2).
const Duration threeDsMethodLoadTimeout = Duration(seconds: 10);

/// The timeout of a `GET /three-ds` after the 3-D Secure Method (§19.1
/// step 3): the backend answers once the bank does.
const Duration threeDsRequestTimeout = Duration(seconds: 60);

/// How many times a `GET /three-ds` is retried after a network error or an
/// HTTP 5xx (§19.1 step 3).
const int threeDsRetries = 1;

/// The wait between `/three-ds` calls while it answers `wait` (§19.1
/// step 4).
const Duration threeDsWaitInterval = Duration(seconds: 2);

/// How long `wait` answers are followed, from the first answer (§19.1
/// step 4).
const Duration threeDsWaitLimit = Duration(seconds: 30);

/// The statuses that end status polling (`card_api.json`).
const Set<PayriffPaymentStatus> cardFinalStatuses = <PayriffPaymentStatus>{
  PayriffPaymentStatus.approved,
  PayriffPaymentStatus.preAuthApproved,
  PayriffPaymentStatus.declined,
  PayriffPaymentStatus.canceled,
  PayriffPaymentStatus.expired,
  PayriffPaymentStatus.preAuthExpired,
  PayriffPaymentStatus.refunded,
  PayriffPaymentStatus.partialRefund,
  PayriffPaymentStatus.reverse,
};

/// A `/status` payload as a [StatusReading].
StatusReading cardStatusReading(Map<String, Object?> payload) {
  final Object? raw = payload['status'];
  final Object? amount = payload['amount'];
  final Object? currency = payload['currency'];
  final String? rawStatus = raw is String ? raw : null;
  return StatusReading(
    status: PayriffPaymentStatus.parse(rawStatus),
    rawStatus: rawStatus,
    amount: switch (amount) {
      final num n => n,
      final String s => num.tryParse(s.trim()),
      _ => null,
    },
    currency: currency is String ? currency : null,
  );
}

/// CONTRACT §8.2 for the card flow: the result of a final [reading], or
/// `null` when it is not final. `transactionId` is `null`.
PayriffResult? cardResultFor(String orderId, StatusReading reading) {
  if (!cardFinalStatuses.contains(reading.status)) return null;
  return resultForFinalStatus(paymentFor(orderId, reading));
}

// ---------------------------------------------------------------------------
// 3DS sheet state

/// What the 3DS sheet shows.
enum ThreeDsView {
  /// The native loader (the 3-D Secure Method runs in hidden WebViews).
  loader,

  /// The bank page.
  page,

  /// The native loader while the status is resolved.
  verifying,
}

/// One load of a 3DS WebView: a GET, or a form POST of [body].
@immutable
final class ThreeDsRequest {
  /// A GET of [url].
  const ThreeDsRequest.get(this.url) : body = null;

  /// A POST of [body] (`application/x-www-form-urlencoded`) to [url].
  const ThreeDsRequest.post(this.url, Uint8List this.body);

  /// The URL.
  final Uri url;

  /// The form body of a POST; `null` for a GET. Never logged.
  final Uint8List? body;

  /// Whether this is a POST.
  bool get isPost => body != null;

  /// Loads this request into [controller] with a native POST or GET; the
  /// SDK never builds HTML.
  Future<void> loadInto(WebViewController controller) {
    final Uint8List? form = body;
    if (form == null) return controller.loadRequest(url);
    return controller.loadRequest(
      url,
      method: LoadRequestMethod.post,
      headers: const <String, String>{
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body: form,
    );
  }

  @override
  String toString() =>
      'ThreeDsRequest(${isPost ? 'POST' : 'GET'} ${redactUrl(url.toString())})';
}

/// Commands from a [ThreeDsSession] to the sheet that shows it.
abstract interface class ThreeDsHost {
  /// Loads [request] in the visible WebView.
  void load(ThreeDsRequest request);

  /// Stops the visible WebView (a page that ends the flow never renders).
  void stopLoading();

  /// Reloads the visible WebView's current page.
  void reload();

  /// Asks the customer to confirm closing. Completes with `true` when they
  /// confirm.
  Future<bool> confirmCancel();

  /// Removes any dialog the sheet opened.
  void dismissDialogs();
}

/// The state of the 3DS sheet (CONTRACT §16.8): its view, its WebView
/// requests and the navigation rules. The card flow drives it; the sheet
/// renders it and reports WebView signals and customer actions.
final class ThreeDsSession extends ChangeNotifier {
  /// Creates the state for the API at [apiBaseUrl].
  ThreeDsSession({
    required this.apiBaseUrl,
    required this.strings,
    SdkLogger? logger,
    Future<bool> Function(String url)? openExternal,
  }) : _logger = logger ?? SdkLogger.silent,
       _openExternal = openExternal ?? NativeBridge.openExternal,
       _policy = ThreeDsNavigationPolicy(apiBaseUrl);

  /// The card flow's API base URL (for the callback rule).
  final String apiBaseUrl;

  /// The UI strings.
  final PayriffSheetStrings strings;

  /// The sites this payment's WebViews loaded (CONTRACT §9.1a): the sheet
  /// records its pages here, the hidden 3-D Secure Method views theirs.
  final ThreeDsWebsiteData websiteData = ThreeDsWebsiteData();

  final SdkLogger _logger;
  final Future<bool> Function(String url) _openExternal;
  ThreeDsNavigationPolicy _policy;
  ThreeDsHost? _host;

  ThreeDsView _view = ThreeDsView.loader;
  ThreeDsRequest? _page;
  List<ThreeDsRequest> _hidden = const <ThreeDsRequest>[];
  int _hiddenGeneration = 0;
  Set<int> _hiddenPending = <int>{};
  Completer<void> _hiddenLoaded = Completer<void>()..complete();
  bool _pageLoadFailed = false;
  bool _pageLoaded = false;
  bool _finished = false;
  bool _closedBySdk = false;
  bool _disposed = false;

  /// The main frame requested or loaded the gateway callback on this page
  /// (CONTRACT §16.8, revision 13).
  bool _callbackSeen = false;

  /// The Android request observer could not be installed (CONTRACT §16.8,
  /// revision 13).
  bool _observerUnavailable = false;
  bool _pollWhilePageShowsAsked = false;
  final StreamController<void> _callbackLoaded =
      StreamController<void>.broadcast(sync: true);
  final StreamController<void> _finish = StreamController<void>.broadcast(
    sync: true,
  );
  final StreamController<void> _pollWhilePageShows =
      StreamController<void>.broadcast(sync: true);
  final Completer<void> _closeRequested = Completer<void>();

  /// What the sheet shows.
  ThreeDsView get view => _view;

  /// The bank page request, once one was shown.
  ThreeDsRequest? get page => _page;

  /// The hidden 3-D Secure Method requests; empty when none run.
  List<ThreeDsRequest> get hidden => _hidden;

  /// Changes whenever [hidden] is replaced, so the sheet rebuilds its hidden
  /// WebViews.
  int get hiddenGeneration => _hiddenGeneration;

  /// Whether the bank page failed to load.
  bool get pageLoadFailed => _pageLoadFailed;

  /// Whether the bank page has finished loading at least once.
  bool get pageLoaded => _pageLoaded;

  /// Fires when the gateway callback was requested or loaded, in the main
  /// frame or a subframe (or failed to load): status polling starts.
  Stream<void> get callbackLoaded => _callbackLoaded.stream;

  /// Fires when the first main-frame navigation after the callback ended the
  /// flow.
  Stream<void> get finished => _finish.stream;

  /// Whether the main frame requested or loaded the gateway callback on this
  /// page (CONTRACT §16.8, revision 13). The sheet then shows the verifying
  /// loader, and the WebView is not shown again in this step, so the page the
  /// callback redirects to never appears.
  bool get callbackSeen => _callbackSeen;

  /// Whether the customer sees the bank page: it is shown, the step has not
  /// ended and no gateway callback was seen yet.
  bool get showsBankPage =>
      _view == ThreeDsView.page &&
      !_finished &&
      !_callbackSeen &&
      !_closeRequested.isCompleted;

  /// Fires once per page, at its first load, when the Android request
  /// observer could not be installed: the status is then polled while the
  /// bank page shows, so a final status still ends the step (CONTRACT §16.8,
  /// revision 13).
  Stream<void> get pollWhilePageShows => _pollWhilePageShows.stream;

  /// Completes when the customer closed the sheet (confirmed), or the sheet
  /// disappeared without the SDK closing it.
  Future<void> get closeRequested => _closeRequested.future;

  /// Whether [closeRequested] has completed.
  bool get isCloseRequested => _closeRequested.isCompleted;

  /// Whether the customer may close the sheet now: not while the status is
  /// resolved behind the verifying loader.
  bool get canClose =>
      _view != ThreeDsView.verifying && !_callbackSeen && !_finished;

  /// The sheet attaches itself.
  void attach(ThreeDsHost host) {
    _host = host;
    final ThreeDsRequest? page = _page;
    if (page != null && _view == ThreeDsView.page) host.load(page);
  }

  /// The sheet detaches itself.
  void detach(ThreeDsHost host) {
    if (identical(_host, host)) _host = null;
  }

  // -------------------------------------------------------------------
  // Card flow -> sheet

  /// Shows the bank page [request] with fresh navigation rules.
  void showPage(ThreeDsRequest request) {
    _policy = ThreeDsNavigationPolicy(apiBaseUrl);
    _page = request;
    _view = ThreeDsView.page;
    _pageLoadFailed = false;
    _pageLoaded = false;
    _finished = false;
    _callbackSeen = false;
    _pollWhilePageShowsAsked = false;
    _logger.info('3-D Secure page: $request');
    _notify();
    _host?.load(request);
  }

  /// Runs [requests] in hidden WebViews (the 3-D Secure Method). The
  /// future completes once every one of them has finished loading its first
  /// page, or failed to (CONTRACT §19.1 step 2).
  Future<void> showHidden(List<ThreeDsRequest> requests) {
    _hidden = List<ThreeDsRequest>.unmodifiable(requests);
    _hiddenGeneration++;
    _hiddenPending = <int>{for (int i = 0; i < requests.length; i++) i};
    if (!_hiddenLoaded.isCompleted) _hiddenLoaded.complete();
    _hiddenLoaded = Completer<void>();
    if (_hiddenPending.isEmpty) _hiddenLoaded.complete();
    _notify();
    return _hiddenLoaded.future;
  }

  /// Hidden WebView [index] of [generation] finished its first page, or
  /// cannot load.
  void onHiddenPageDone(int generation, int index) {
    if (generation != _hiddenGeneration) return;
    if (_hiddenPending.remove(index) &&
        _hiddenPending.isEmpty &&
        !_hiddenLoaded.isCompleted) {
      _hiddenLoaded.complete();
    }
  }

  /// Destroys the hidden WebViews.
  void clearHidden() {
    if (_hidden.isEmpty) return;
    _hidden = const <ThreeDsRequest>[];
    _hiddenGeneration++;
    _hiddenPending = <int>{};
    if (!_hiddenLoaded.isCompleted) _hiddenLoaded.complete();
    _notify();
  }

  /// Shows the native loader while the status is resolved.
  void showVerifying() {
    if (_view == ThreeDsView.verifying) return;
    _view = ThreeDsView.verifying;
    _host?.dismissDialogs();
    _notify();
  }

  /// The SDK is about to close the sheet itself.
  void markClosedBySdk() => _closedBySdk = true;

  // -------------------------------------------------------------------
  // Sheet -> card flow

  /// The visible WebView's navigation request.
  NavigationDecision decideNavigation(String url, {required bool isMainFrame}) {
    if (_finished || _view != ThreeDsView.page) {
      return NavigationDecision.prevent;
    }
    final ThreeDsNavigationAction action = _policy.decide(
      url,
      isMainFrame: isMainFrame,
    );
    _logger.debug('3DS navigation ${redactUrl(url)}: ${action.name}');
    switch (action) {
      case ThreeDsNavigationAction.allow:
        websiteData.record(url);
        return NavigationDecision.navigate;
      case ThreeDsNavigationAction.allowCallback:
        websiteData.record(url);
        _onMainFrameCallback(url, 'requested');
        return NavigationDecision.navigate;
      case ThreeDsNavigationAction.finish:
        _onFinish();
        return NavigationDecision.prevent;
      case ThreeDsNavigationAction.external:
        unawaited(_launch(url));
        return NavigationDecision.prevent;
      case ThreeDsNavigationAction.block:
        return NavigationDecision.prevent;
    }
  }

  /// `onPageStarted` / `onUrlChange` of the visible WebView. Android does not
  /// report POST navigations (the bank's `cres` POST to the callback) as
  /// navigation requests, so main-frame URLs are classified here too.
  void onMainFrameUrl(String url) {
    // The WebView has requested this page, whatever the rules say now.
    websiteData.record(url);
    if (_finished || _view != ThreeDsView.page) return;
    final bool wasArmed = _policy.callbackSeen;
    final ThreeDsNavigationAction action = _policy.decide(
      url,
      isMainFrame: true,
    );
    if (action == ThreeDsNavigationAction.allowCallback) {
      _onMainFrameCallback(url, 'started');
    } else if (action == ThreeDsNavigationAction.finish && wasArmed) {
      _host?.stopLoading();
      _onFinish();
    } else if (action == ThreeDsNavigationAction.block) {
      // A non-https main frame that bypassed the navigation request (a form
      // POST on Android) never stays on screen (CONTRACT §16.8).
      _logger.warning('Blocked 3-D Secure page ${redactUrl(url)}');
      _host?.stopLoading();
      _pageLoadFailed = true;
      _notify();
    }
  }

  /// `onPageFinished` of the visible WebView.
  void onPageFinished(String url) {
    websiteData.record(url);
    if (_finished || _view != ThreeDsView.page) return;
    if (!isBlankPageUrl(url)) {
      _pageLoaded = true;
      _notify();
      _askToPollWhilePageShows();
    }
    if (_policy.isGatewayCallback(url)) _onMainFrameCallback(url, 'loaded');
  }

  /// A request of the visible WebView seen by the Android request observer
  /// (CONTRACT §16.8, revision 13): every main-frame request, and subframe
  /// requests to the gateway callback. Android reports neither the bank's
  /// POST to the callback nor its redirect as a navigation. A main-frame
  /// request to the callback arms the navigation rules, switches to the
  /// verifying loader and starts polling; a subframe one starts polling
  /// only. Main-frame URLs are recorded for the website data (§9.1a).
  void onObservedRequest(String url, {required bool isMainFrame}) {
    if (isMainFrame) websiteData.record(url);
    if (_finished || _view != ThreeDsView.page) return;
    if (!_policy.isGatewayCallback(url)) return;
    if (isMainFrame) {
      _onMainFrameCallback(url, 'requested');
    } else {
      _onCallbackLoaded('requested in a subframe');
    }
  }

  /// The sheet could not install the Android request observer (CONTRACT
  /// §16.8, revision 13): from the bank page's first load the status is
  /// polled while the page shows.
  void onRequestObserverUnavailable() {
    if (_observerUnavailable) return;
    _observerUnavailable = true;
    _logger.warning(
      'The 3-D Secure request observer is unavailable: the status is '
      'checked while the bank page shows',
    );
    _askToPollWhilePageShows();
  }

  void _askToPollWhilePageShows() {
    if (!_observerUnavailable || !_pageLoaded || _pollWhilePageShowsAsked) {
      return;
    }
    if (!showsBankPage) return;
    _pollWhilePageShowsAsked = true;
    if (!_pollWhilePageShows.isClosed) _pollWhilePageShows.add(null);
  }

  /// `onWebResourceError` of the visible WebView.
  void onWebResourceError(WebResourceError error) {
    if (_finished || _view != ThreeDsView.page) return;
    if (!(error.isForMainFrame ?? false)) return;
    final String? url = error.url;
    if (url != null && _policy.isGatewayCallback(url)) {
      // The request carrying the bank's answer was sent; the status says
      // whether it arrived.
      _onMainFrameCallback(url, 'load error ${error.errorCode}');
      return;
    }
    // Errors that follow a cancelled load do not count (CONTRACT §9.4).
    if (error.errorCode == -999 ||
        error.errorCode == 102 ||
        error.description.contains('ERR_ABORTED')) {
      return;
    }
    if (url != null && !isAbsoluteHttpUrl(url)) {
      // A scheme hand-off that bypassed the navigation request.
      if (_policy.decide(url, isMainFrame: true) ==
          ThreeDsNavigationAction.external) {
        unawaited(_launch(url));
      }
      return;
    }
    _logger.warning(
      'The 3-D Secure page failed to load (${error.errorCode}): '
      '${url == null ? 'unknown URL' : redactUrl(url)}',
    );
    _pageLoadFailed = true;
    _notify();
  }

  /// The sheet's WebView has no navigation rules, so it loads nothing: shown
  /// as the page-load error (closing checks the status).
  void onPageUnavailable() {
    if (_finished || _view != ThreeDsView.page) return;
    _pageLoadFailed = true;
    _notify();
  }

  /// "Try again" on the page-load error: reloads the page, or sends the
  /// first request again when no page has loaded yet.
  void retryPageLoad() {
    if (!_pageLoadFailed || _finished) return;
    _pageLoadFailed = false;
    _notify();
    final ThreeDsRequest? page = _page;
    if (!_pageLoaded && page != null) {
      _host?.load(page);
    } else {
      _host?.reload();
    }
  }

  /// The close button, the header drag or the back gesture: asks for
  /// confirmation, then ends the 3DS step (CONTRACT §16.8).
  Future<void> requestClose() async {
    if (!canClose || _closeRequested.isCompleted) return;
    final ThreeDsHost? host = _host;
    final bool confirmed = host == null || await host.confirmCancel();
    if (!confirmed || !canClose || _closeRequested.isCompleted) return;
    _logger.info('The customer closed the 3-D Secure sheet');
    showVerifying();
    _closeRequested.complete();
  }

  /// The sheet's route ended. Unless the SDK closed it, this is a close by
  /// the customer (for example the app replaced its Navigator).
  void onSheetDismissed() {
    if (_closedBySdk || _closeRequested.isCompleted) return;
    _closeRequested.complete();
  }

  void _onCallbackLoaded(String signal) {
    _logger.info('Payriff 3-D Secure callback $signal');
    if (!_callbackLoaded.isClosed) _callbackLoaded.add(null);
  }

  /// CONTRACT §16.8 (revision 13): the main frame requested or loaded the
  /// gateway callback [url], through the navigation decision, a page event
  /// or the Android request observer. The navigation rules are armed, the
  /// sheet switches to the verifying loader at once (the WebView is not
  /// shown again in this step), and status polling starts. The next
  /// main-frame navigation still ends the flow.
  void _onMainFrameCallback(String url, String signal) {
    _policy.decide(url, isMainFrame: true);
    if (!_callbackSeen) {
      _callbackSeen = true;
      _host?.dismissDialogs();
      _notify();
    }
    _onCallbackLoaded(signal);
  }

  void _onFinish() {
    if (_finished) return;
    _finished = true;
    _logger.info('3-D Secure finished');
    _notify();
    if (!_finish.isClosed) _finish.add(null);
  }

  Future<void> _launch(String url) async {
    if (!mayOpenExternally(url)) return;
    _logger.info('Opening outside the app: ${redactUrl(url)}');
    if (!await _openExternal(url)) {
      _logger.warning('No app opened ${redactUrl(url)}');
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_callbackLoaded.close());
    unawaited(_finish.close());
    unawaited(_pollWhilePageShows.close());
    super.dispose();
  }
}

/// The navigation rules of a hidden 3-D Secure Method WebView: it may load
/// pages (including the callback) but never ends the flow, opens apps or
/// leaves https.
NavigationDecision decideHiddenNavigation(
  ThreeDsNavigationPolicy policy,
  String url, {
  required bool isMainFrame,
}) => switch (policy.decide(url, isMainFrame: isMainFrame)) {
  ThreeDsNavigationAction.allow ||
  ThreeDsNavigationAction.allowCallback => NavigationDecision.navigate,
  _ => NavigationDecision.prevent,
};

/// CONTRACT §19.1 step 1 (`card_next_action.json` → `methodSteps`): the
/// hidden WebViews of [method]. The issuer's ACS runs only when both its URL
/// and its data are set, with a POST of `threeDSMethodData`; the 3DS
/// Server's runs when its URL is set, with an empty POST.
List<ThreeDsRequest> threeDsMethodRequests(MethodAction method) {
  final String? url = method.methodUrl;
  final String? data = method.methodData;
  final String? server = method.methodUrlServer;
  return <ThreeDsRequest>[
    if (url != null && data != null)
      ThreeDsRequest.post(
        Uri.parse(url),
        utf8.encode(
          formUrlEncode(<(String, String)>[('threeDSMethodData', data)]),
        ),
      ),
    if (server != null) ThreeDsRequest.post(Uri.parse(server), Uint8List(0)),
  ];
}

/// Whether a failed `GET /three-ds` after the 3-D Secure Method is retried
/// (CONTRACT §19.1 step 3): no response (but not a refused certificate,
/// which would be refused again), or an HTTP 5xx.
bool isThreeDsRetryable(PayriffError error) {
  final int? status = error.httpStatus;
  return (error.code == PayriffErrorCode.networkError && error.isRetryable) ||
      (status != null && status >= 500 && status < 600);
}

/// What follows the 3-D Secure Method (CONTRACT §19.1 step 5).
enum ThreeDsMethodOutcome {
  /// The bank's challenge page in the 3DS sheet.
  challenge,

  /// The redirect page in the 3DS sheet.
  redirect,

  /// Status polling.
  statusPolling,
}

/// CONTRACT §19.1 step 5 (`card_next_action.json` → `afterMethod`): what
/// follows the last `/three-ds` answer [next], or `null` for an error after
/// the retry. A challenge with `accessUrl` or a redirect runs in the sheet;
/// anything else, including another Method step (a challenge without
/// `accessUrl`), a `wait` after the 30 s and an invalid answer, goes to
/// status polling.
ThreeDsMethodOutcome afterThreeDsMethod(NextAction? next) => switch (next) {
  ChallengeAction() => ThreeDsMethodOutcome.challenge,
  RedirectAction() => ThreeDsMethodOutcome.redirect,
  _ => ThreeDsMethodOutcome.statusPolling,
};

/// A presented 3DS sheet.
abstract interface class ThreeDsSheet {
  /// Closes the sheet if it is still shown.
  void close();
}

/// Presents the 3DS sheet for [session]; `null` when it cannot be shown.
typedef ThreeDsSheetOpener = ThreeDsSheet? Function(ThreeDsSession session);

// ---------------------------------------------------------------------------
// The card payment

/// One `confirmCardPayment` after the form validated (CONTRACT §16.7 steps
/// 2–5), or one wallet payment once the wallet returned its token (§17.5
/// steps 4–5, §17.6 steps 2–3): `/pay`, `nextAction`, 3-D Secure and status
/// polling are the same for both.
final class CardPayment {
  /// Creates a payment of [orderId] through [api].
  ///
  /// [beforeSheet] runs once before the 3-D Secure sheet opens, and the
  /// sheet opens when it completes: Apple Pay completes its own sheet with
  /// `.success` there and waits until it is gone (§17.6).
  CardPayment({
    required this.api,
    required this.orderId,
    required this.clock,
    required this.strings,
    required ThreeDsSheetOpener openSheet,
    SdkLogger? logger,
    void Function()? onSubmitted,
    Future<PayriffError?> Function()? checkDevice,
    Future<void> Function()? beforeSheet,
  }) : _openSheet = openSheet,
       _logger = logger ?? SdkLogger.silent,
       _onSubmitted = onSubmitted,
       _checkDevice = checkDevice,
       _beforeSheet = beforeSheet;

  /// The Client API session.
  final ClientApi api;

  /// The trimmed order id.
  final String orderId;

  /// The clock for retries and polling.
  final CardClock clock;

  /// The UI strings of the 3DS sheet.
  final PayriffSheetStrings strings;

  final ThreeDsSheetOpener _openSheet;
  final SdkLogger _logger;
  final void Function()? _onSubmitted;

  /// CONTRACT §16.16: the device check right before the card is encrypted;
  /// an error stops the payment there.
  final Future<PayriffError?> Function()? _checkDevice;

  /// Runs before the 3-D Secure sheet opens; cleared once it ran.
  Future<void> Function()? _beforeSheet;

  ThreeDsSession? _session;
  ThreeDsSheet? _sheet;
  StatusReading? _last;
  bool _sheetUnavailable = false;

  /// Whether `/pay` was sent: from then on the payment may have gone
  /// through, whatever happens in the app.
  bool _sent = false;

  /// Runs the payment of [card]. Never throws.
  Future<PayriffResult> run(CardPlaintext card) => _guarded(() => _run(card));

  /// Pays with the [kind] wallet's [token] (CONTRACT §17.7): `/pay` with
  /// `{"method":"APPLE_PAY"|"GOOGLE_PAY","encryptedMessage":"<token>"}`, no
  /// `x-secret-key` and a new idempotency key, then `nextAction` and status
  /// polling as for a card. The order was checked when the wallet was
  /// offered, and the device right before this call. [attestation] is what
  /// that order read asked for (CONTRACT §21.2). Never throws.
  Future<PayriffResult> runWallet(
    WalletKind kind,
    String token, {
    AttestationRequest? attestation,
  }) => _guarded(
    () => _submit(
      PayRequest(
        body: walletPayBody(kind, token),
        wrappedKey: null,
        idempotencyKey: newIdempotencyKey(),
      ),
      attestation,
    ),
  );

  Future<PayriffResult> _guarded(Future<PayriffResult> Function() body) async {
    try {
      return await body();
    } on Object catch (e) {
      _logger.error('The payment failed unexpectedly: ${e.runtimeType}');
      if (_sent) {
        // The card or the wallet token was sent: as on a close, one status
        // check decides and anything else is pending, never a failure
        // (CONTRACT §16.0 item 3).
        try {
          return await _closePath();
        } on Object {
          return PayriffResultPending(
            payment: paymentFor(orderId, _last),
            reason: PayriffPendingReason.notFinal,
          );
        }
      }
      return const PayriffResultFailed(
        error: PayriffError(
          code: PayriffErrorCode.unknown,
          message: 'The payment failed unexpectedly.',
        ),
      );
    } finally {
      _closeSheet();
      final ThreeDsSession? session = _session;
      _session = null;
      if (session != null) {
        _removeWebsiteData(session.websiteData);
        session.dispose();
      }
    }
  }

  /// CONTRACT §9.1a: once the result is decided, removes the website data
  /// of the sites the payment's WebViews loaded. Fire-and-forget: it never
  /// delays or changes the result, and a failure is only logged. Nothing
  /// happens when no WebView loaded a page.
  void _removeWebsiteData(ThreeDsWebsiteData data) {
    if (data.isEmpty) return;
    final List<String> hosts = data.hosts;
    unawaited(() async {
      try {
        await NativeBridge.clearWebsiteData(
          hosts: hosts,
          origins: data.origins,
          urls: data.urls,
        );
        _logger.debug(
          'Removed the 3-D Secure website data of ${hosts.join(', ')}',
        );
      } on Object catch (e) {
        _logger.debug(
          'Could not remove the 3-D Secure website data: ${redactError(e)}',
        );
      }
    }());
  }

  Future<PayriffResult> _run(CardPlaintext card) async {
    // Step 2: the order must be payable by card.
    final Map<String, Object?> payload;
    try {
      payload = await api.retrieveOrder(orderId);
    } on PayriffException catch (e) {
      return PayriffResultFailed(error: e.error);
    }
    final PayriffClientOrder order = PayriffClientOrder.fromPayload(
      payload,
      requestedOrderId: orderId,
    );
    // CONTRACT §21.2: this read says whether /pay carries attestation.
    final AttestationRequest? attestation = AttestationRequest.fromOrderPayload(
      payload,
    );
    if (!order.isPayableByCard) {
      _logger.warning(
        'Order $orderId is not payable by card '
        '(${order.rawStatus ?? 'no status'}, methods ${order.paymentMethods})',
      );
      return PayriffResultFailed(
        error: PayriffError(
          code: PayriffErrorCode.orderNotPayable,
          message: order.paymentMethods.contains('CARD')
              ? 'The order cannot be paid any more '
                    '(${order.rawStatus ?? 'unknown status'}).'
              : 'The order does not accept card payments.',
        ),
      );
    }

    // CONTRACT §16.16: the device again, right before the card is
    // encrypted, because a hooking tool can attach while the order loads.
    final PayriffError? refused = await _checkDevice?.call();
    if (refused != null) return PayriffResultFailed(error: refused);

    // Step 3: encrypt natively and POST /pay.
    final Uint8List plaintext = buildCardJsonBytes(card);
    final ({String encryptedMessage, String wrappedKey}) sealed;
    try {
      sealed = await NativeBridge.encryptCard(plaintext, payriffPublicKeyDer());
    } on PayriffException catch (e) {
      _logger.error('Card encryption failed');
      return PayriffResultFailed(error: e.error);
    } finally {
      zeroBytes(plaintext);
    }
    return _submit(
      PayRequest(
        body: payBody(sealed.encryptedMessage),
        wrappedKey: sealed.wrappedKey,
        idempotencyKey: newIdempotencyKey(),
      ),
      attestation,
    );
  }

  /// Step 3's `/pay` and step 4. The body bytes are zeroed afterwards.
  ///
  /// CONTRACT §21: when the order asked for [attestation], every `/pay`
  /// attempt carries a fresh Play Integrity token or App Attest assertion,
  /// or the reason there is none, and Payriff's answer decides (§21.6).
  /// Without it the request is unchanged.
  Future<PayriffResult> _submit(
    PayRequest request,
    AttestationRequest? attestation,
  ) async {
    _sent = true;
    _onSubmitted?.call();
    final AttestationPlatform? platform = AttestationPlatform.current;
    final PayAttestation? attester = attestation == null || platform == null
        ? null
        : DeviceAttester(
            request: attestation,
            orderId: orderId,
            platform: platform,
            api: api,
            logger: _logger,
          );
    if (attestation == null) _logger.info('Device attestation: not requested');
    final Map<String, Object?> payload;
    try {
      payload = await api.pay(orderId, request, attestation: attester);
    } on PayriffException catch (e) {
      return PayriffResultFailed(error: e.error);
    } finally {
      zeroBytes(request.body);
    }

    // Step 4.
    final NextAction action = classifyNextAction(payload);
    _logger.info('Next action: ${action.runtimeType}');
    return _runAction(action);
  }

  Future<PayriffResult> _runAction(NextAction action) async {
    switch (action) {
      case ChallengeAction(
        :final String url,
        :final List<(String, String)> form,
      ):
        return _runPage(
          ThreeDsRequest.post(Uri.parse(url), utf8.encode(formUrlEncode(form))),
        );
      case RedirectAction(:final String url):
        return _runPage(ThreeDsRequest.get(Uri.parse(url)));
      case MethodAction():
        return _runThreeDsMethod(action);
      case WaitAction():
        // CONTRACT §19.1: a `wait` from `/pay` is followed like one from
        // `/three-ds` (steps 4 and 5).
        return _runThreeDsMethod(null);
      case CheckStatusAction():
        return _pollUntilDone();
      case InvalidAction():
        _logger.warning('The API returned a next step the SDK cannot run');
        return await _singleCheck() ??
            const PayriffResultFailed(
              error: PayriffError(
                code: PayriffErrorCode.unexpectedResponse,
                message: 'Payriff returned a next step the SDK cannot run.',
              ),
            );
    }
  }

  /// CONTRACT §19.1: the 3-D Secure Method of [method] (a `THREE_DS` step
  /// without `accessUrl`) in hidden WebViews, then `/three-ds`; or, when
  /// [method] is `null`, a `wait` from `/pay` (steps 4 and 5 only).
  Future<PayriffResult> _runThreeDsMethod(MethodAction? method) async {
    final List<ThreeDsRequest> hidden = method == null
        ? const <ThreeDsRequest>[]
        : threeDsMethodRequests(method);
    final ThreeDsSession? session = hidden.isEmpty
        ? _session
        : await _ensureSheetAfterGate();
    try {
      NextAction? next = const WaitAction();
      if (method != null) {
        // Steps 1 and 2: the hidden WebViews start back to back, and
        // `/three-ds` waits until their first pages have loaded (or failed),
        // at most 10 s: the bank needs the browser data first.
        if (session != null && hidden.isNotEmpty) {
          final Future<void> loaded = session.showHidden(hidden);
          if (await _waitUnlessClosed(loaded, threeDsMethodLoadTimeout)) {
            return await _closePath();
          }
        }
        // Step 3.
        final ({bool closed, NextAction? next}) first =
            await _threeDsStepUnlessClosed();
        if (first.closed) return await _closePath();
        next = first.next;
      }
      // Step 4: `wait` is followed every 2 s, for at most 30 s from the
      // first answer.
      final DateTime firstAnswer = clock.now();
      while (next is WaitAction &&
          clock.now().difference(firstAnswer) + threeDsWaitInterval <=
              threeDsWaitLimit) {
        if (await _sleepUnlessClosed(threeDsWaitInterval)) {
          return await _closePath();
        }
        final ({bool closed, NextAction? next}) answer =
            await _threeDsStepUnlessClosed();
        if (answer.closed) return await _closePath();
        next = answer.next;
      }
      // Step 5: the hidden WebViews go; a challenge or a redirect runs in the
      // sheet, anything else is decided by the status.
      session?.clearHidden();
      final NextAction? step = next;
      switch (afterThreeDsMethod(step)) {
        case ThreeDsMethodOutcome.challenge:
        case ThreeDsMethodOutcome.redirect:
          return await _runAction(step!);
        case ThreeDsMethodOutcome.statusPolling:
          _logger.info(
            '3-D Secure Method: status polling '
            '(${step == null ? 'no answer' : step.runtimeType})',
          );
          return await _pollUntilDone();
      }
    } finally {
      session?.clearHidden();
    }
  }

  /// CONTRACT §19.1 step 3: one `GET /three-ds` with the 60 s timeout; a
  /// network error or an HTTP 5xx is retried once. `next` is `null` after an
  /// error. `closed` when the customer closed the sheet meanwhile.
  Future<({bool closed, NextAction? next})> _threeDsStepUnlessClosed() async {
    final ThreeDsSession? session = _sheet == null ? null : _session;
    if (session == null) return (closed: false, next: await _threeDsStep());
    if (_closeWasRequested) return (closed: true, next: null);
    return Future.any(<Future<({bool closed, NextAction? next})>>[
      _threeDsStep().then(
        (NextAction? next) => (closed: _closeWasRequested, next: next),
      ),
      session.closeRequested.then((_) => (closed: true, next: null)),
    ]);
  }

  Future<NextAction?> _threeDsStep() async {
    for (int attempt = 0; ; attempt++) {
      try {
        return classifyNextAction(
          await api.threeDs(orderId, timeout: threeDsRequestTimeout),
        );
      } on PayriffException catch (e) {
        if (attempt < threeDsRetries && isThreeDsRetryable(e.error)) {
          _logger.info('/three-ds failed (${e.error.code.value}), retrying');
          continue;
        }
        _logger.warning('/three-ds failed (${e.error.code.value})');
        return null;
      }
    }
  }

  /// A bank page in the 3DS sheet (challenge or redirect).
  Future<PayriffResult> _runPage(ThreeDsRequest request) async {
    final ThreeDsSession? session = await _ensureSheetAfterGate();
    if (session == null) {
      _logger.error('The 3-D Secure sheet could not be shown');
      return _pollUntilDone();
    }
    session.showPage(request);
    final Completer<PayriffResult> done = Completer<PayriffResult>();
    _Poll? poll;
    // CONTRACT §16.8 (revision 13): without the Android request observer.
    bool pagePollStarted = false;
    bool pagePollStopped = false;
    void startPolling() {
      if (poll != null) return;
      pagePollStopped = true;
      final _Poll started = _startPoll();
      poll = started;
      unawaited(
        started.result.then((PayriffResult r) {
          if (!done.isCompleted) done.complete(r);
        }),
      );
    }

    void pollWhilePageShows() {
      if (poll != null || pagePollStarted) return;
      pagePollStarted = true;
      unawaited(
        _pollWhilePageShows(session, () => pagePollStopped).then((
          PayriffResult? r,
        ) {
          if (r != null && !done.isCompleted) done.complete(r);
        }),
      );
    }

    final List<StreamSubscription<void>> subscriptions =
        <StreamSubscription<void>>[
          // In parallel: a final status also ends the step.
          session.callbackLoaded.listen((_) => startPolling()),
          session.finished.listen((_) {
            _closeSheet();
            startPolling();
          }),
          session.pollWhilePageShows.listen((_) => pollWhilePageShows()),
        ];
    unawaited(
      session.closeRequested.then((_) {
        if (done.isCompleted) return;
        poll?.cancel();
        pagePollStopped = true;
        done.complete(_closePath());
      }),
    );
    try {
      return await done.future;
    } finally {
      for (final StreamSubscription<void> s in subscriptions) {
        unawaited(s.cancel());
      }
      poll?.cancel();
      pagePollStopped = true;
    }
  }

  /// CONTRACT §16.8 (revision 13): without the Android request observer, a
  /// status check every [threeDsPagePollInterval] while [session] shows the
  /// bank page. Completes with the result of a final status, or with `null`
  /// once the page no longer shows or [stopped] says so.
  Future<PayriffResult?> _pollWhilePageShows(
    ThreeDsSession session,
    bool Function() stopped,
  ) async {
    while (true) {
      await clock.sleep(threeDsPagePollInterval);
      if (stopped() || !session.showsBankPage) return null;
      final PayriffResult? result = await _singleCheck();
      if (result != null) return result;
    }
  }

  /// CONTRACT §16.7 step 5, racing a close of a sheet that is still shown.
  Future<PayriffResult> _pollUntilDone() async {
    final ThreeDsSession? session = _sheet == null ? null : _session;
    session?.showVerifying();
    final _Poll poll = _startPoll();
    if (session == null) return poll.result;
    final PayriffResult? result = await Future.any(<Future<PayriffResult?>>[
      poll.result,
      session.closeRequested.then((_) => null),
    ]);
    if (result != null) return result;
    poll.cancel();
    return _closePath();
  }

  _Poll _startPoll() {
    final _Poll poll = _Poll();
    poll.result = () async {
      final DateTime started = clock.now();
      while (true) {
        try {
          final StatusReading reading = cardStatusReading(
            await api.status(orderId),
          );
          _last = reading;
          final PayriffResult? done = cardResultFor(orderId, reading);
          if (done != null) return done;
        } on PayriffException catch (e) {
          // Network blips (and other passing failures) keep polling; a fatal
          // answer will not fix itself. The card was submitted, so the result
          // stays pending: verify it on the backend.
          if (e.error.isFatal) {
            _logger.warning('Status polling stopped: ${e.error.code.value}');
            return PayriffResultPending(
              payment: paymentFor(orderId, _last),
              reason: PayriffPendingReason.verificationFailed,
            );
          }
        } on Object catch (e) {
          _logger.warning('Status check failed: ${e.runtimeType}');
        }
        if (poll.cancelled) break;
        if (clock.now().difference(started) + cardPollInterval >
            cardPollTimeout) {
          break;
        }
        await clock.sleep(cardPollInterval);
        if (poll.cancelled) break;
      }
      return PayriffResultPending(
        payment: paymentFor(orderId, _last),
        reason: PayriffPendingReason.notFinal,
      );
    }();
    return poll;
  }

  /// One status check: the mapped result when final, else `null`.
  Future<PayriffResult?> _singleCheck() async {
    try {
      final StatusReading reading = cardStatusReading(
        await api.status(orderId),
      );
      _last = reading;
      return cardResultFor(orderId, reading);
    } on PayriffException catch (e) {
      _logger.warning('Status check failed (${e.error.code.value})');
      return null;
    }
  }

  /// CONTRACT §16.8 close by the customer: a single check; anything but a
  /// final status is `pending(notFinal)`, because the card was submitted.
  Future<PayriffResult> _closePath() async {
    _session?.showVerifying();
    return await _singleCheck() ??
        PayriffResultPending(
          payment: paymentFor(orderId, _last),
          reason: PayriffPendingReason.notFinal,
        );
  }

  bool get _closeWasRequested => _session?.isCloseRequested ?? false;

  /// Waits for [done], at most [timeout]; `true` when the customer closed
  /// the sheet first.
  Future<bool> _waitUnlessClosed(Future<void> done, Duration timeout) {
    final ThreeDsSession? session = _sheet == null ? null : _session;
    if (_closeWasRequested) return Future<bool>.value(true);
    return Future.any(<Future<bool>>[
      done.then((_) => _closeWasRequested),
      clock.sleep(timeout).then((_) => _closeWasRequested),
      ?session?.closeRequested.then((_) => true),
    ]);
  }

  /// Sleeps [duration]; `true` when the customer closed the sheet first.
  Future<bool> _sleepUnlessClosed(Duration duration) async {
    final ThreeDsSession? session = _session;
    if (session == null || _sheet == null) {
      await clock.sleep(duration);
      return false;
    }
    if (_closeWasRequested) return true;
    return Future.any(<Future<bool>>[
      clock.sleep(duration).then((_) => _closeWasRequested),
      session.closeRequested.then((_) => true),
    ]);
  }

  /// [_ensureSheet], after [_beforeSheet] when the sheet is not shown yet.
  Future<ThreeDsSession?> _ensureSheetAfterGate() async {
    final Future<void> Function()? gate = _beforeSheet;
    if (gate != null && _sheet == null && !_sheetUnavailable) {
      _beforeSheet = null;
      await gate();
    }
    return _ensureSheet();
  }

  ThreeDsSession? _ensureSheet() {
    if (_sheet != null) return _session;
    if (_sheetUnavailable) return null;
    final ThreeDsSession session =
        _session ??
        ThreeDsSession(
          apiBaseUrl: api.baseUrl,
          strings: strings,
          logger: _logger,
        );
    _session = session;
    final ThreeDsSheet? sheet = _openSheet(session);
    if (sheet == null) {
      _sheetUnavailable = true;
      return null;
    }
    _sheet = sheet;
    return session;
  }

  void _closeSheet() {
    final ThreeDsSheet? sheet = _sheet;
    if (sheet == null) return;
    _sheet = null;
    _session?.markClosedBySdk();
    sheet.close();
  }
}

final class _Poll {
  late final Future<PayriffResult> result;
  bool cancelled = false;

  void cancel() => cancelled = true;
}

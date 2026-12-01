// CONTRACT §16.8 (revision 13): the gateway callback is noticed whatever
// reports it (the navigation decision, a page start, or on Android the
// plugin's request observer), the sheet then shows only the verifying loader,
// and without the observer the status is checked while the bank page shows.
// A fake Client API, a fake WebView with a fake request observer and a mocked
// `payriff/native` channel. No network.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:payriff/payriff.dart';
import 'package:payriff/src/internal/card/card_clock.dart';
import 'package:payriff/src/internal/card/card_flow.dart';
import 'package:payriff/src/internal/native_bridge.dart';
import 'package:payriff/src/internal/ui/sheet.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'support/card_support.dart';
import 'support/fake_webview.dart';

const String _api = 'https://sb-api.payriff.com';
const String _callback = '$_api/api/v3/gateway/kapital/callback/o1';
const String _bankPage = 'https://acs.bank.example/challenge';

/// The merchant's return page the callback redirects to (LimitSim's report).
const String _merchant = 'https://limitsim.example/payment/success?order=o1';

/// The sheet's verifying loader text.
const String _checking = 'Checking payment…';

Map<String, Object?> _challenge() => <String, Object?>{
  'orderId': testOrderId,
  'nextAction': 'THREE_DS',
  'channel': 'KAPITAL',
  'accessUrl': _bankPage,
  'clientRequest': <Object?>[
    <String, Object?>{'key': 'creq', 'value': 'CREQ'},
  ],
};

/// A complete main-frame page load.
void _loadPage(FakeNavigationDelegate delegate, String url) {
  delegate
    ..pageStarted(url)
    ..urlChanged(url)
    ..pageFinished(url);
}

ThreeDsSession _session(WidgetTester tester) => tester
    .widget<PayriffThreeDsSheet>(find.byType(PayriffThreeDsSheet))
    .session;

/// A call from the plugin on `payriff/native`.
Future<void> _fromPlugin(String method, Object? arguments) {
  final Completer<void> answered = Completer<void>();
  unawaited(
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          NativeBridge.channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, arguments),
          ),
          (ByteData? reply) => answered.complete(),
        ),
  );
  return answered.future;
}

class _Run {
  _Run(this.native, this.backend, this.result);

  final NativeCalls native;
  final FakeClientBackend backend;
  final Future<PayriffResult> result;
}

/// Pays with a complete card up to the bank page in the 3-D Secure sheet.
Future<_Run> _pay(
  WidgetTester tester, {
  List<String> statuses = const <String>['PENDING', 'APPROVED'],
}) async {
  final NativeCalls native = NativeCalls()..install();
  final FakeClientBackend backend = FakeClientBackend(
    payPayload: _challenge(),
    statuses: statuses.toList(),
  )..install();
  Payriff.configure(
    const PayriffConfig(
      environment: PayriffEnvironment.sandbox,
      publishableKey: testPublishableKey,
    ),
  );
  final PayriffCardController controller = PayriffCardController();
  addTearDown(controller.dispose);
  final BuildContext Function() context = await pumpCardApp(
    tester,
    controller,
    showHolder: false,
  );
  await fillCard(tester);
  final Future<PayriffResult> result = Payriff.confirmCardPayment(
    context(),
    controller,
    orderId: testOrderId,
    clientSecret: testClientSecret,
  );
  await settleSheet(tester);
  expect(find.byType(PayriffThreeDsSheet), findsOneWidget);
  return _Run(native, backend, result);
}

void main() {
  late FakeWebViewPlatform web;

  setUp(() {
    Payriff.debugReset();
    web = installFakeWebView();
    debugPayriffCardClock = FakeCardClock();
  });

  tearDown(() {
    debugPayriffCardClock = null;
    Payriff.debugReset();
  });

  group('Android: the request observer (CONTRACT §16.8, revision 13)', () {
    testWidgets('the callback POST seen by the observer shows only the '
        'loader, starts polling and disables closing; the next page start '
        'ends the step', (WidgetTester tester) async {
      debugPayriffCardClock = FakeCardClock(realDelays: true);
      final _Run run = await _pay(tester);
      final FakeNavigationDelegate delegate = web.delegate;
      // Installed before the bank page loaded, for this API.
      expect(web.observer.observed, <String>[_api]);
      _loadPage(delegate, _bankPage);
      await tester.pump();
      expect(find.text(_checking), findsNothing);
      expect(_session(tester).canClose, isTrue);

      // The bank POSTs its answer to the callback, which redirects to the
      // merchant: Android reports neither as a navigation.
      web.observer.request(_callback);
      await tester.pump();
      expect(find.text(_checking), findsOneWidget);
      expect(_session(tester).callbackSeen, isTrue);
      expect(_session(tester).canClose, isFalse);
      expect(run.backend.statusChecks, 1);
      // The close button and swipe-down do nothing behind the loader.
      await tester.tap(find.byKey(closeButtonKey));
      await tester.pump();
      expect(_session(tester).isCloseRequested, isFalse);

      // The redirect: the observer records it, the page start ends the step
      // and the page never shows.
      web.observer.request('https://acs2.bank.example/return');
      web.observer.request(_merchant);
      delegate.pageStarted(_merchant);
      await tester.pump();
      expect(web.controller.requests.last.uri.toString(), 'about:blank');
      await settleSheet(tester);
      expect(find.byType(PayriffThreeDsSheet), findsNothing);

      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultSuccess>());
      expect(run.backend.statusChecks, 2);
      expect(web.observer.stops, 1);
      // CONTRACT §9.1a: the observer's main-frame URLs are cleaned up too.
      final Map<Object?, Object?> data =
          run.native.named('clearWebsiteData').single.arguments
              as Map<Object?, Object?>;
      expect(
        data['urls'],
        containsAll(<String>[
          _callback,
          'https://acs2.bank.example/return',
          'https://limitsim.example/payment/success',
        ]),
      );
    });

    testWidgets('a final status ends the step without another navigation', (
      WidgetTester tester,
    ) async {
      final _Run run = await _pay(tester);
      _loadPage(web.delegate, _bankPage);
      web.observer.request(_callback);
      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultSuccess>());
      expect(run.backend.statusChecks, 2);
      expect(find.byType(PayriffThreeDsSheet), findsNothing);
    });

    testWidgets('polling without a final status after the callback ends with '
        'pending(notFinal) and closes the sheet', (WidgetTester tester) async {
      final _Run run = await _pay(tester, statuses: const <String>['PENDING']);
      _loadPage(web.delegate, _bankPage);
      web.observer.request(_callback);
      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultPending>());
      expect(
        (result as PayriffResultPending).reason,
        PayriffPendingReason.notFinal,
      );
      expect(find.byType(PayriffThreeDsSheet), findsNothing);
      // Polled for the whole 120 s.
      expect(run.backend.statusChecks, greaterThan(40));
    });

    testWidgets('a subframe request to the callback starts polling only: '
        'the bank page stays and can be closed', (WidgetTester tester) async {
      debugPayriffCardClock = FakeCardClock(realDelays: true);
      final _Run run = await _pay(tester);
      _loadPage(web.delegate, _bankPage);
      web.observer.request(_callback, isMainFrame: false);
      await tester.pump();
      expect(run.backend.statusChecks, 1);
      expect(find.text(_checking), findsNothing);
      expect(_session(tester).callbackSeen, isFalse);
      expect(_session(tester).canClose, isTrue);
      // A subframe resource elsewhere is not the plugin's to report, and a
      // main-frame page is only recorded.
      web.observer.request('https://acs.bank.example/next');
      await tester.pump();
      expect(find.text(_checking), findsNothing);
      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultSuccess>());
      expect(run.backend.statusChecks, 2);
    });

    testWidgets('without the observer the status is checked every 3 s from '
        'the bank page\'s first load, and a final status closes the sheet', (
      WidgetTester tester,
    ) async {
      debugPayriffCardClock = FakeCardClock(realDelays: true);
      web.observer.installable = false;
      final _Run run = await _pay(tester);
      expect(web.observer.observed, hasLength(1));
      // Not before the page has loaded.
      await tester.pump(const Duration(seconds: 5));
      expect(run.backend.statusChecks, 0);
      _loadPage(web.delegate, _bankPage);
      await tester.pump(const Duration(milliseconds: 2999));
      expect(run.backend.statusChecks, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(run.backend.statusChecks, 1);
      // The page stays, and the customer can still close it.
      expect(find.text(_checking), findsNothing);
      expect(_session(tester).canClose, isTrue);
      await tester.pump(const Duration(seconds: 3));
      expect(run.backend.statusChecks, 2);
      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultSuccess>());
      expect(find.byType(PayriffThreeDsSheet), findsNothing);
      expect(run.backend.statusChecks, 2);
    });

    testWidgets('without the observer, a callback seen otherwise takes over '
        'from the page checks', (WidgetTester tester) async {
      debugPayriffCardClock = FakeCardClock(realDelays: true);
      web.observer.installable = false;
      final _Run run = await _pay(
        tester,
        statuses: const <String>['PENDING', 'PENDING', 'APPROVED'],
      );
      _loadPage(web.delegate, _bankPage);
      await tester.pump(const Duration(seconds: 3));
      expect(run.backend.statusChecks, 1);
      // A page start of the callback: the loader and regular polling.
      web.delegate.pageStarted(_callback);
      await tester.pump();
      expect(find.text(_checking), findsOneWidget);
      expect(run.backend.statusChecks, 2);
      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultSuccess>());
      expect(run.backend.statusChecks, 3);
    });
  });

  group('every platform: the loader once the callback is seen', () {
    testWidgets('Android: a page start of the callback', (
      WidgetTester tester,
    ) async {
      debugPayriffCardClock = FakeCardClock(realDelays: true);
      final _Run run = await _pay(tester);
      _loadPage(web.delegate, _bankPage);
      web.delegate.pageStarted(_callback);
      await tester.pump();
      expect(find.text(_checking), findsOneWidget);
      expect(_session(tester).canClose, isFalse);
      expect(run.backend.statusChecks, 1);
      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultSuccess>());
    });

    testWidgets('iOS: the navigation decision, without any observer', (
      WidgetTester tester,
    ) async {
      debugPayriffCardClock = FakeCardClock(realDelays: true);
      final _Run run = await _pay(tester);
      _loadPage(web.delegate, _bankPage);
      expect(
        await web.delegate.navigate(_callback),
        NavigationDecision.navigate,
      );
      await tester.pump();
      expect(find.text(_checking), findsOneWidget);
      expect(_session(tester).canClose, isFalse);
      expect(run.backend.statusChecks, 1);
      // The redirect after the callback ends the step.
      expect(
        await web.delegate.navigate(_merchant),
        NavigationDecision.prevent,
      );
      final PayriffResult result = await pumpUntilDone(tester, run.result);
      expect(result, isA<PayriffResultSuccess>());
      expect(web.observer.observed, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });

  testWidgets('NativeBridge: observeThreeDsRequests asks the plugin and '
      'passes its threeDsRequest calls on; stop forgets them', (
    WidgetTester tester,
  ) async {
    final NativeCalls native = NativeCalls()..install();
    final List<(String, bool)> seen = <(String, bool)>[];
    void onRequest(String url, {required bool isMainFrame}) =>
        seen.add((url, isMainFrame));

    expect(
      await NativeBridge.observeThreeDsRequests(
        7,
        apiHost: 'sb-api.payriff.com',
        onRequest: onRequest,
      ),
      isTrue,
    );
    expect(
      native.named('observeThreeDsRequests').single.arguments,
      <String, Object?>{'id': 7, 'apiHost': 'sb-api.payriff.com'},
    );
    await _fromPlugin('threeDsRequest', <String, Object?>{
      'id': 7,
      'url': _callback,
      'mainFrame': true,
    });
    await _fromPlugin('threeDsRequest', <String, Object?>{
      'id': 8,
      'url': _merchant,
      'mainFrame': true,
    });
    await _fromPlugin('threeDsRequest', <String, Object?>{'id': 7});
    expect(seen, <(String, bool)>[(_callback, true)]);

    await NativeBridge.stopObservingThreeDsRequests(7);
    expect(
      native.named('stopObservingThreeDsRequests').single.arguments,
      <String, Object?>{'id': 7},
    );
    await _fromPlugin('threeDsRequest', <String, Object?>{
      'id': 7,
      'url': _merchant,
      'mainFrame': true,
    });
    expect(seen, hasLength(1));

    // The plugin cannot observe: false, never an exception.
    native.observeThreeDsRequestsReply = false;
    expect(
      await NativeBridge.observeThreeDsRequests(
        9,
        apiHost: 'sb-api.payriff.com',
        onRequest: onRequest,
      ),
      isFalse,
    );
    native.observeThreeDsRequestsReply = PlatformException(code: 'error');
    expect(
      await NativeBridge.observeThreeDsRequests(
        9,
        apiHost: 'sb-api.payriff.com',
        onRequest: onRequest,
      ),
      isFalse,
    );
    await _fromPlugin('threeDsRequest', <String, Object?>{
      'id': 9,
      'url': _callback,
      'mainFrame': true,
    });
    expect(seen, hasLength(1));
  });
}

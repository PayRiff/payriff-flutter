# Payriff for Flutter

Accept [Payriff](https://payriff.com) card payments in Flutter apps. Your
server creates the order; the app shows `PayriffPaymentView`, a ready-made
payment screen that pays the order with your **publishable key**, runs 3-D
Secure in a native sheet and returns a verified, typed `PayriffResult`. For a
screen of your own, use the `PayriffCardForm` and `Payriff.confirmCardPayment`
it is built on.

- **The secret key never ships.** The app uses only the publishable key
  (`pr_pk_live_…`) and the order's `clientSecret`, like Payriff.js on the
  web. The SDK never creates orders.
- **Ready-made payment view**: looks like the card part of Payriff's hosted
  payment page (pay.payriff.com) by default and can be restyled; validation
  and formatting as the customer types, Visa, Mastercard and mada marks,
  Azerbaijani, English, Russian and Arabic copy, light and dark mode, and
  right-to-left layouts. Your own texts, corner smoothing and colours fit it
  to your app's design (see [Customising](#customising)).
- **Apple Pay and Google Pay**: the official wallet button above the card
  form (Apple Pay on iOS, Google Pay on Android), or on its own for a screen
  of yours (see [Apple Pay and Google Pay](#apple-pay-and-google-pay)).
- **Card data stays protected**: the card is encrypted on the device
  (AES-256-GCM, key wrapped with Payriff's pinned RSA key) and only the
  ciphertext leaves the SDK. WebViews appear only for 3-D Secure.
- **Verified results**: the SDK reads the order status from Payriff. The
  result drives your UI; your server fulfils the order (see
  [Fulfil on your server](#fulfil-on-your-server)).
- **Pinned connections and device checks**: the SDK's API calls trust only
  Payriff's certificate authorities, and card payments are refused on rooted
  or jailbroken devices and with hooking tools such as Frida (see
  [Security](#security)). When Payriff asks for it, payments also carry a
  Play Integrity or App Attest proof (see
  [Device attestation](#device-attestation)).
- A Flutter plugin on top of `webview_flutter`. Its small native part (card
  encryption, app id, screen protection, hardened app hand-offs, removing
  3-D Secure website data, device checks) needs no setup.

## Requirements

| | Minimum |
|---|---|
| Flutter | 3.38 (Dart 3.10) |
| iOS | 16.0 |
| Android | 7.0 (API 24) |

**iOS 16 or later is required** for the 3-D Secure pages, which need a
modern WebKit. The package can build for lower iOS versions (Flutter's own
minimum), but those versions are unsupported and untested.

## Installation

```sh
flutter pub add payriff
```

This adds `payriff: ^1.2.0`, which takes every 1.x release: features and
fixes, never a breaking change.

Then complete the [platform setup](#platform-setup).

## How it works

1. **Your server creates the order** with its secret key
   (`POST /api/v3/orders`) and returns the order's `orderId` and
   `clientSecret` to the app. The secret key stays on your server.
2. **The app shows `PayriffPaymentView`** with the `orderId` and the
   `clientSecret`. It shows the amount on its Pay button; when the customer
   taps Pay, it calls `Payriff.confirmCardPayment`.
3. **The SDK pays the order** through Payriff's Client API: it checks that
   the order can be paid by card, encrypts the card on the device, sends it,
   runs 3-D Secure in its sheet when the bank asks for it, and polls the
   status until it is final.
4. **Your server fulfils the order** after it has confirmed the payment with
   Payriff.

## Quick start

```dart
import 'package:flutter/material.dart';
import 'package:payriff/payriff.dart';

void main() {
  Payriff.configure(const PayriffConfig(publishableKey: 'pr_pk_live_…'));
  runApp(const MyApp());
}

/// Shows the payment view for an order your server created. Completes with
/// the result, or null when the customer goes back without paying.
Future<PayriffResult?> pay(BuildContext context, Order order) =>
    Navigator.of(context).push<PayriffResult>(
      MaterialPageRoute<PayriffResult>(
        builder: (BuildContext context) => Scaffold(
          appBar: AppBar(),
          body: PayriffPaymentView(
            orderId: order.orderId,
            clientSecret: order.clientSecret,
            onResult: (PayriffResult result) =>
                Navigator.of(context).pop(result),
          ),
        ),
      ),
    );

Future<void> checkout(BuildContext context, Cart cart) async {
  // Your server creates the order and returns orderId + clientSecret.
  final Order order = await myBackend.startCheckout(cart);
  if (!context.mounted) return;
  switch (await pay(context, order)) {
    case PayriffResultSuccess(:final payment):
      showReceipt(payment.orderId); // Fulfil on your server.
    case PayriffResultDeclined():
      showMessage('Card declined');
    case PayriffResultCancelled():
      showMessage('Payment cancelled');
    case PayriffResultPending(:final payment):
      checkOnServer(payment.orderId);
    case PayriffResultFailed(:final error):
      showMessage(error.message);
    case null:
      break; // Closed without paying.
  }
}
```

`Payriff.retrieveOrder(orderId:, clientSecret:)` returns a
`PayriffClientOrder` (amount, currency, description, merchant name, status
and payment methods), for example to show the amount next to the form. It
throws a `PayriffException`.

## The payment view

```dart
PayriffPaymentView(
  orderId: order.orderId,           // from your server
  clientSecret: order.clientSecret, // from your server (pr_cs_…)
  onResult: (PayriffResult result) {},
  language: null, // null: PayriffConfig.language, then the device
  style: const PayriffPaymentViewStyle(), // see "Customise the payment view"
)
```

- It shows the card form, a Pay button with the order's amount ("Pay
  1.00 AZN"), the accepted card badges, a "Proceed securely by PCI DSS" line
  and a "Powered by Payriff" footer, like the card part of pay.payriff.com.
- It reads the order with `Payriff.retrieveOrder` when it appears. The Pay
  button stays disabled while the order loads, when the order cannot be paid
  by card or did not load (an error line then says why: "This order cannot be
  paid by card" in the view's language, or the error's message), while the
  form is incomplete and while paying.
- Pay runs `Payriff.confirmCardPayment`. `onResult` gets the result of each
  payment attempt, and once a fatal error that ends the order (for example
  an expired client secret, `error.isFatal`). After a result with a status,
  the view does not pay the order again.
- A failure with `error.isRetryable` (no answer, or a server error) leaves
  the order payable: show the view again with the same `orderId` and
  `clientSecret`.
- On a compromised device (rooted or jailbroken, a hooking tool such as
  Frida, or a debugger on a release build) the view does not read the order.
  It says "Card payments aren't available on this device for security
  reasons" in its language, keeps Pay disabled and passes
  `failed(DEVICE_COMPROMISED)` to `onResult` once. See
  [Security](#security).
- With `PayriffConfig.applePay` (iOS) or `PayriffConfig.googlePay`
  (Android) it shows the wallet's button above the form when the order
  accepts it. See [Apple Pay and Google Pay](#apple-pay-and-google-pay).
- Call `Payriff.configure` before you show it.

### Page, bottom sheet or dialog

Give the view the whole screen, for example as a `Scaffold` body (see the
quick start): it scrolls when the keyboard is up and keeps the footer at the
bottom when there is room. Inside a parent that scrolls already, it takes
the height of its content, so it also fits a modal bottom sheet or a dialog:

```dart
// A bottom sheet that is as tall as the view.
showModalBottomSheet<PayriffResult>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (BuildContext context) => SingleChildScrollView(
    child: PayriffPaymentView(
      orderId: order.orderId,
      clientSecret: order.clientSecret,
      style: const PayriffPaymentViewStyle(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 20),
      ),
      onResult: (PayriffResult result) => Navigator.of(context).pop(result),
    ),
  ),
);

// A dialog. It does not touch the screen edges, so it removes the safe area
// that the view would otherwise add to its padding.
showDialog<PayriffResult>(
  context: context,
  builder: (BuildContext context) => Dialog(
    clipBehavior: Clip.antiAlias,
    child: MediaQuery.removePadding(
      context: context,
      removeTop: true,
      removeBottom: true,
      child: SingleChildScrollView(
        child: PayriffPaymentView(
          orderId: order.orderId,
          clientSecret: order.clientSecret,
          onResult: (PayriffResult result) =>
              Navigator.of(context).pop(result),
        ),
      ),
    ),
  ),
);
```

The view paints its own background (`#FCFCFD`, `#222224` in dark mode). Give
the sheet or the dialog the same `backgroundColor`, or set the view's
`backgroundColor` to `Colors.transparent` to show theirs. The example app
(`example/lib/src/presentations.dart`) shows all three.

### Customise the payment view

Pass a `PayriffPaymentViewStyle`. Every property is optional and keeps its
default when you leave it out; a colour you set applies in light and dark
mode.

```dart
PayriffPaymentView(
  orderId: order.orderId,
  clientSecret: order.clientSecret,
  onResult: handleResult,
  style: const PayriffPaymentViewStyle(
    buttonColor: Color(0xFF6D28D9),
    buttonCornerRadius: 26,
    buttonHeight: 52,
    showPoweredBy: false,
    formStyle: PayriffCardFormStyle(
      layout: PayriffCardFormLayout.stacked,
      focusedBorderColor: Color(0xFF6D28D9),
      cornerRadius: 14,
    ),
  ),
)
```

| Property | Default |
|---|---|
| `backgroundColor` | `#FCFCFD`, `#222224` in dark mode |
| `padding` | 20 on every side; the view adds the safe area, and the keyboard when its parent does not make room for it |
| `buttonColor` | Payriff's brand colour `#4DBDC6` |
| `buttonTextStyle` | 16 semibold, white; merged over the default |
| `buttonHeight`, `buttonCornerRadius` | 44, 16 |
| `payButtonLabel` | `null`: "Pay" in the view's language. Your word shows as it is in every language, and the amount and currency still follow it ("Pay now 1.00 AZN") |
| `secondaryTextColor` | `#76787F`: the secure line and the footer |
| `showBadges` | `true`: the Mastercard and Visa badges under the button |
| `showSecureNote` | `true`: the lock and "Proceed securely by PCI DSS" |
| `secureNoteText` | `null`: "Proceed securely by PCI DSS" in the view's language. Your text shows as it is in every language |
| `showPoweredBy` | `true`: the "Powered by Payriff" footer; in dark mode the logo's wordmark is light (`#E1E4E8`) |
| `formStyle` | `PayriffCardFormStyle()`, see [Customise the card form](#customise-the-card-form) |
| `payButtonTitle` | `null`. The whole Pay button text, see [Customising](#customising) |
| `cornerSmoothing` | `0` (circular corners), up to `1` |
| `buttonDisabledColor`, `buttonDisabledTextColor` | `null`: a disabled Pay button is the enabled one at 50% opacity |
| `badgeBorderColor` | `null`: `#ECEEF0` |

The view follows your app's theme brightness (`Theme`, or `CupertinoTheme`
in a `CupertinoApp`) for light and dark mode.

### Customising

Every option below is off by default; without them the view and the form
look exactly as above.

```dart
PayriffPaymentView(
  orderId: order.orderId,
  clientSecret: order.clientSecret,
  strings: PayriffStrings(pay: l10n.pay, sheetTitle: l10n.payment),
  onPaymentStarted: (PayriffPaymentMethod method) => analytics.log(method.value),
  onOrderLoaded: (PayriffClientOrder order) => showTotal(order.amount),
  onLoadFailed: (PayriffError error) => offerAnotherWayToPay(),
  onResult: handleResult,
  style: const PayriffPaymentViewStyle(
    payButtonTitle: 'Complete purchase',
    cornerSmoothing: 0.6,
    buttonDisabledColor: Color(0xFFE4E4E7),
    buttonDisabledTextColor: Color(0xFF71717A),
    badgeBorderColor: Color(0xFFE4E4E7),
  ),
)
```

- **`payButtonTitle`** is the Pay button's whole text, in every state and
  language; the amount and currency are not added (the spinner still shows
  while paying). It wins over `payButtonLabel`. **The Apple Pay and Google
  Pay sheets and the bank's 3-D Secure page show the real amount, but the
  Pay button no longer does: show the customer what will be charged on your
  screen.**
- **`cornerSmoothing`** (0 to 1) gives the fields, the card box, the brand
  mark, the Pay button and the badges Figma-style smooth corners, like iOS
  continuous corners. `PayriffCardFormStyle.cornerSmoothing` sets the form's
  own; `null` takes the view's. The Apple Pay and Google Pay buttons keep
  their own shape.
- **`buttonDisabledColor` and `buttonDisabledTextColor`** draw a disabled Pay
  button in these colours at full opacity instead of at 50%.
- **`badgeBorderColor`** colours the frames of the Mastercard and Visa
  badges and, in the view, the border of the brand mark in the number field.
  `PayriffCardFormStyle.brandMarkBorderColor` sets the mark's own (default
  `#D1D1D6`).
- **`PayriffStrings`** replaces any text of the card form, the payment view
  and the 3-D Secure sheet: labels, placeholders, field errors, the view's
  copy and the sheet's title, buttons and messages. Set it app-wide with
  `PayriffConfig.strings`, or per view with `PayriffPaymentView.strings`,
  which wins field by field. A `null` or blank field keeps the SDK's text in
  the current language. `errorMessages` maps a `PayriffErrorCode` to the
  text of an on-screen error line: the view's error line, and, when their
  own field is not set, the device line (`deviceCompromised`), the
  not-payable line (`orderNotPayable`) and the 3-D Secure page-load error
  (`networkError`). `PayriffError.message` in the result stays English. Use
  it for languages the SDK does not have.
- **Right to left:** in an app with a right-to-left `Directionality`, and
  in Arabic (`PayriffLanguage.ar`), the view, the form and the 3-D Secure
  sheet are laid out right to left: the rows mirror and the brand mark moves
  to the trailing side. The card number, expiry and CVC are always typed
  left to right.
- **Callbacks:** `onPaymentStarted` runs once per payment attempt, when Pay
  is tapped with a complete form (before anything is sent) or when the
  Apple Pay or Google Pay button is tapped (before its sheet opens).
  `onOrderLoaded` runs after every read of the order, also when it cannot
  be paid by card. `onLoadFailed` runs when the view gets no order: the
  order could not be read, or the device is compromised. Fatal errors still
  go to `onResult` once.
- **`Payriff.isSupported()`** completes with `true` on iOS 16+ and Android
  7.0+ and `false` elsewhere, so you can offer another way to pay early.

## Apple Pay and Google Pay

The payment view shows the wallet's official button above the card form,
with an "Or pay by card" divider, or under the Pay button
(`walletPlacement`): Apple Pay on iOS (PassKit) and Google Pay on Android
(the Google Pay API). The wallet's sheet returns an encrypted token, which
the SDK sends to Payriff like a card; 3-D Secure, status polling and the
`PayriffResult` are the same as for cards.

### Merchant setup

Approval is your job; the SDK only needs the configuration below.

- **Apple Pay**: create your own merchant ID (`merchant.…`) in your Apple
  Developer account. Ask Payriff for a certificate signing request (CSR),
  create the merchant ID's **Apple Pay Payment Processing Certificate** from
  it in the Apple Developer account, and give the certificate to Payriff.
  Then add the **Apple Pay** capability with that merchant ID to your app
  target in Xcode (Signing & Capabilities → + Capability → Apple Pay).
- **Google Pay**: request production access for your app in the
  [Google Pay & Wallet Console](https://pay.google.com/business/console),
  with the integration type **Gateway**. The plugin adds
  `play-services-wallet` and enables the Google Pay API in its manifest;
  there is nothing to add to your app.

The Payriff sandbox has no wallets: try Apple Pay and Google Pay in
production, with a real card. Region `az` with `PayriffEnvironment.sandbox`
uses Google Pay's `TEST` environment; everything else uses `PRODUCTION`.

### Configuration

```dart
Payriff.configure(const PayriffConfig(
  publishableKey: 'pr_pk_live_…',
  // iOS only; Android ignores it.
  applePay: PayriffApplePayConfig(
    merchantIdentifier: 'merchant.com.example.shop',
    merchantName: 'Example Shop', // optional
  ),
  // Android only; iOS ignores it.
  googlePay: PayriffGooglePayConfig(
    merchantId: 'BCR2DN4T…', // optional: from the Google Pay & Wallet Console
    merchantName: 'Example Shop', // optional
    // Payriff's merchant id for Google Pay, from Payriff. Needed when the
    // order carries no googlePay object; the order's wins when it has one.
    gatewayMerchantId: 'PRF…',
    gateway: 'payriff', // the default
  ),
));
```

- **The configuration decides, on the wallet's own platform.** A wallet
  appears whenever you configure it: the order's `paymentMethods` list is
  not checked. Apple Pay appears only on iOS and Google Pay only on Android,
  whatever you configure; the other platform's configuration is ignored.
  Without a configuration no wallet appears. Whether Payriff accepts the
  wallet's token for your account is decided when the payment is sent.
- **Google Pay needs `gatewayMerchantId`** in `PayriffGooglePayConfig` when
  Payriff's order has no `googlePay` object (the order's
  `gatewayMerchantId` and `gateway` win when it has one). Without either,
  Google Pay is not offered. `gateway` is the order's, else the
  configuration's, else `payriff`.

- `merchantIdentifier` must start with `merchant.`; an invalid one logs a
  warning (`Invalid Apple Pay configuration: …`) and leaves Apple Pay off.
  Card payments are never affected.
- The wallet sheet's merchant name is `merchantName`, else the order's
  merchant name, else your app's display name.
- The wallet is offered only when all of these hold: the app runs on the
  wallet's platform and its configuration is set, the device is not
  compromised, the order is `CREATED` or `PENDING` with an amount and a
  currency (Google Pay also needs a `gatewayMerchantId` from the order or
  the configuration), and the device can pay (Apple Pay with Visa or
  Mastercard, and mada in region `ksa`; Google Pay's `isReadyToPay`). With
  `enableLogging`, a `debug` line says why not:
  `Apple Pay offered: false (…)`.
- The view asks the device when it appears, while it reads the order. As
  soon as the device can pay, the wallet button shows in its place,
  without animation, disabled at 50% until the order arrives. The order
  shows the moment it arrives and enables the button, or hides it (and the
  divider) when the order cannot be paid with the wallet or does not load.
  A device answer up to 1 s after the order still shows the button; a
  later one is ignored, and the `debug` line says
  `the device check did not answer in time`.
- In the payment view, Google's button is set up with the base `CARD`
  method of the `isReadyToPayRequest`, so the order does not change it;
  the payment itself sends the order's gateway.
- Unless its style sets a `height`, the wallet button is exactly as high as
  the Pay button, at every text size. Pay's title stays one line; a long
  one is truncated.
- Closing the wallet's sheet without paying reports nothing: the customer
  can try again or pay by card. A wallet that fails returns
  `failed(WALLET_FAILED)`, and the order can still be paid by card.
- When the bank asks for 3-D Secure, the Apple Pay sheet closes with its
  check mark and the bank's page opens in the SDK's sheet. If the status
  is not final 20 s after the authorization, the Apple Pay sheet closes too,
  and the SDK keeps polling for the result.
- An order that accepts a wallet but not `CARD` shows "This order cannot be
  paid by card" under Pay; the wallet button stays usable.

### Button style

Only the platforms' official buttons draw the Apple Pay and Google Pay
marks, so the options are limited to these:

```dart
PayriffPaymentView(
  orderId: order.orderId,
  clientSecret: order.clientSecret,
  onResult: handleResult,
  style: const PayriffPaymentViewStyle(
    applePayButton: PayriffApplePayButtonStyle(
      type: PayriffApplePayButtonType.buy,
      theme: PayriffApplePayButtonTheme.whiteOutline,
    ),
    googlePayButton: PayriffGooglePayButtonStyle(
      type: PayriffGooglePayButtonType.pay,
      cornerRadius: 8,
    ),
    walletDividerText: 'Or pay with a card',
    // Or: the wallet button 12 below Pay, without the divider.
    // walletPlacement: PayriffWalletPlacement.belowPayButton,
  ),
)
```

| Option | Values and default |
|---|---|
| `type` | Apple: `plain` (default), `buy`, `checkout`, `book`, `donate`, `order`, `subscribe`. Google: `plain` (default), `buy`, `pay`, `checkout`, `book`, `donate`, `order`, `subscribe` |
| `theme` | Apple: `automatic` (default: black on a light page, white on a dark one), `black`, `white`, `whiteOutline`. Google: `automatic` (default: dark on a light page, light on a dark one), `dark`, `light` |
| `cornerRadius`, `height` | `null`: the view's `buttonCornerRadius` (16) and the Pay button's height as laid out (at least `buttonHeight`, 44, and taller at large text sizes), or 16 and 44 for a standalone button. A height below 40 is raised to 40 |
| `walletPlacement` (view) | `PayriffWalletPlacement.top` (default): above the card form, with the divider. `belowPayButton`: 12 below Pay, without the divider; the error line, the badges and the secure line follow under it |
| `walletDividerText` (view) | `null`: "Or pay by card" in the view's language. Only with `top` |
| `showWalletDivider` (view) | `true`; `false` puts the form 16 below the wallet button. Only with `top` |

### Standalone buttons

For a screen of your own, `PayriffApplePayButton` (iOS) and
`PayriffGooglePayButton` (Android) read the order, apply the same rules and
pay on tap. They take no space until the wallet is offered, and nothing on
the other platform.

```dart
PayriffGooglePayButton(
  orderId: order.orderId,
  clientSecret: order.clientSecret,
  style: const PayriffGooglePayButtonStyle(type: PayriffGooglePayButtonType.buy),
  onAvailabilityChange: (bool available) => setState(() => _wallet = available),
  onResult: handleResult, // closing the sheet: cancelled(userClosed)
)
```

## Fulfil on your server

The SDK's result is for the user interface only. Payment state that decides
whether you ship goods must come from your server:

1. **Fulfil only after your server confirms the order with Payriff**, from
   Payriff's server-to-server callback or from its own order lookup with the
   secret key. Never ship on `PayriffResultSuccess` alone: the app can be
   killed mid-payment, and a modified app can report anything.
2. **Check that it is your order:** the order id is one your server created
   for this cart, and the amount and currency Payriff reports are the ones
   you charged.

`PayriffResultPending` means the same: confirm on your server, then tell the
customer.

## Build your own screen

`PayriffPaymentView` is built from two public parts you can use on a screen
of your own: `PayriffCardForm` and `Payriff.confirmCardPayment`.

```dart
class _CheckoutPageState extends State<CheckoutPage> {
  final PayriffCardController _card = PayriffCardController();

  @override
  void dispose() {
    _card.dispose();
    super.dispose();
  }

  Future<void> _pay() async {
    final PayriffResult result = await Payriff.confirmCardPayment(
      context,
      _card,
      orderId: widget.order.orderId,
      clientSecret: widget.order.clientSecret,
    );
    if (mounted) handleResult(result);
  }

  @override
  Widget build(BuildContext context) => Column(
    children: <Widget>[
      PayriffCardForm(controller: _card),
      ListenableBuilder(
        listenable: _card,
        builder: (BuildContext context, _) => FilledButton(
          onPressed: _card.isProcessing ? null : _pay,
          child: _card.isProcessing
              ? const CircularProgressIndicator()
              : const Text('Pay'),
        ),
      ),
    ],
  );
}
```

### The card form

```dart
PayriffCardForm(
  controller: card,        // required; dispose() it with your State
  showHolder: true,        // cardholder name; false hides it and sends "Unknown"
  autoAdvance: true,       // number → expiry → CVV when a field is complete
  language: null,          // null: PayriffConfig.language, then the device
  style: const PayriffCardFormStyle(), // see "Customise the card form"
  onChanged: (PayriffCardFormChange change) {},
)
```

- By default the form looks like the card form of Payriff's hosted payment
  page (pay.payriff.com): "Card holder" first, then one "Card information"
  box with the card number and the brand mark on top and the expiry and the
  CVC side by side below it. Each section has one error line; under the box
  it shows the first error of the number, the expiry and the CVC.

- Validation and formatting follow Payriff.js: Visa, Mastercard and mada
  (Saudi debit: recognised once its 6- or 8-digit BIN is typed, so a card
  that is also Visa or Mastercard shows that brand until then), at most
  16 digits, Luhn, an expiry that is not in the past and at most 20 years
  ahead, a 3-digit CVV, and a holder name of at most 50 characters without
  control characters or `<` / `>`. The holder name is always shown and sent
  in upper case.
- Errors appear when they help: definite errors at once, an incomplete field
  after it loses focus or after Pay, an empty required field only after Pay.
- The brand shows as the Visa, Mastercard or mada mark inside the number field as
  soon as the first digits identify it.
- `onChanged` reports `{field, valid, empty, error, brand, complete}`. No
  event or API exposes the card number, expiry, CVV or holder name.
- `PayriffCardController` tells whether the form `isComplete`, the detected
  `brand` and whether a payment `isProcessing` (the form is locked
  meanwhile). It also has `clear()` and `focus(field)`.
- **Security**: copy and cut are off for the number and the CVV, the CVV is
  masked and never offered to autofill, the keyboard neither corrects,
  suggests nor learns, screenshots and app-switcher snapshots are blocked
  while the form or the 3-D Secure sheet is shown (Android `FLAG_SECURE`, an
  iOS cover while the app is inactive, except behind the SDK's own Apple Pay
  sheet, where it comes only if the app goes to the background), and the
  values are cleared after a final result and when the form is disposed.
- **3-D Secure website data**: when a payment that opened 3-D Secure pages
  ends, the SDK removes the cookies, storage and cache that those pages left
  in the app's WebView data, without delaying the result. Your app's own
  WebView data of the same sites goes with it, and on Android the whole
  WebView cache is cleared.

### Customise the card form

Pass a `PayriffCardFormStyle` to `PayriffCardForm`, or to the payment view
through `PayriffPaymentViewStyle.formStyle`. Every property is optional and
keeps its default when you leave it out.

```dart
PayriffCardForm(
  controller: card,
  style: PayriffCardFormStyle(
    layout: PayriffCardFormLayout.stacked, // default: grouped
    cornerRadius: 20,
    borderColor: Colors.teal.shade100,
    focusedBorderColor: Colors.teal,
    fieldBackgroundColor: Colors.teal.shade50,
    labelTextStyle: const TextStyle(fontSize: 12, letterSpacing: 0.8),
  ),
)
```

| Property | Default |
|---|---|
| `layout` | `grouped`: the holder, then one "Card information" box. `stacked`: every field on its own, with its label above it and its error below it |
| `labelTextStyle` | 14 semibold, `#34363A` (`#E1E4E8` in dark mode) |
| `inputTextStyle` | 14 regular, `#4D4F54` (`#8E8E93` in dark mode) |
| `placeholderColor` | `#76787F` (`#5F6167` in dark mode) |
| `errorTextStyle` | 13 regular, `errorColor` |
| `showLabels` | `true`; the fields keep their accessibility labels without them |
| `holderLabel`, `cardLabel` | "Card holder", "Card information" in the form's language |
| `fieldBackgroundColor` | transparent: the fields show the background behind the form |
| `borderColor` | `#ECEEF0` (`#3F4145` in dark mode) |
| `focusedBorderColor` | Payriff's brand colour `#4DBDC6` |
| `errorColor` | `#EC4D3D` (`#EC5545` in dark mode) |
| `borderWidth`, `cornerRadius` | 1, 12 |
| `holderHeight`, `rowHeight` | 46, 40; they grow with large text |
| `horizontalPadding`, `labelSpacing`, `sectionSpacing` | 14, 10, 16 |

Text styles are merged over the defaults, so set only what you change. A
colour you set applies in light and dark mode; take it from your theme to
follow both. A section's outline turns `errorColor` while it shows an error,
otherwise `focusedBorderColor` while one of its fields has the focus.

### `confirmCardPayment`

1. The form is validated. An invalid form shows its errors and returns
   `failed(VALIDATION_FAILED)` with `error.fields`; nothing is sent.
2. The device is checked (see [Security](#security)). On a compromised
   device the result is `failed(DEVICE_COMPROMISED)` and nothing is sent.
   The check runs again right before the card is encrypted.
3. The order must be `CREATED` or `PENDING` and accept `CARD`, otherwise
   the result is `failed(ORDER_NOT_PAYABLE)`.
4. The card is encrypted on the device and sent over a pinned connection
   with `X-Client-App-Id` (your bundle id or package name). A `429` is
   retried three times (1 s, 2 s, 4 s) and a request without an answer once,
   with the same idempotency key.
5. When the bank asks for 3-D Secure, its page opens in the SDK's sheet (a
   Cupertino-style sheet on iOS, a Material bottom sheet on Android) with a
   title, a close button and a native loader; bank pages get margins, so they
   do not run to the screen edges. The 3-D Secure Method runs invisibly
   behind the loader.
6. The status is polled every 2.5 s for up to 120 s.

Once the card was sent the result is never `cancelled(userClosed)`: closing
the 3-D Secure sheet (✕, a pull on the header, or the Android back gesture)
asks "Close this window?", checks the status once and returns the final
result, or `pending(notFinal)` while the payment may still complete. Closing
never cancels the order. Once the bank has sent its answer to Payriff, the
sheet shows only its "Checking payment…" loader, and cannot be closed, until
the status is known or polling ends.

Only one payment runs at a time; a second call returns
`failed(PAYMENT_IN_PROGRESS)`. The sheet is pushed on the root navigator, so
`confirmCardPayment` works from any `BuildContext` below your `MaterialApp`
or `CupertinoApp`. Links to bank apps open outside the app through the
plugin's hardened launcher; `file:` and `content:` URLs never leave the app.

## Configuration

`Payriff.configure(config)` never throws and may be called again; the new
configuration applies to later calls.

| `PayriffConfig` field | Default | Notes |
|---|---|---|
| `publishableKey` | `null` | Your application's publishable key (`pr_pk_live_…`), sent as `X-Public-Key`. Safe to ship: it only works with an order's `clientSecret`. A missing key, or any other kind of key (for example the secret key), makes the card calls fail with `invalidConfig`. |
| `environment` | `production` | `PayriffEnvironment.production` or `sandbox`. With `region`, it picks the API host (see [Regions](#regions)). `sandbox` is region `az`'s sandbox, `https://sb-api.payriff.com`; that host is provisional until Payriff confirms it. Region `ksa` has no sandbox. |
| `region` | `az` | `PayriffRegion.az` (`https://api.payriff.com`) or `PayriffRegion.ksa` (Saudi Arabia, GCC Pay, `https://api.gccpay.sa`). See [Regions](#regions). |
| `language` | `null` | `PayriffLanguage.az`, `en`, `ru` or `ar` for the form, the payment view and the 3-D Secure sheet; Arabic is laid out right to left. `null` uses the device language (Azerbaijani, Russian, Arabic or English; any other language gives English in region `az` and Arabic in region `ksa`). |
| `enableLogging` | `false` | See [Logging](#logging). |
| `allowCompromisedDevices` | `false` | In debug builds (`kDebugMode`), `true` lets card payments run on a rooted or jailbroken device or with a hooking tool, and only logs a warning that names what was found. Profile and release builds ignore it with a warning and refuse such devices, so a flag left on never reaches the app you ship. For development on test devices. See [Security](#security). |
| `applePay` | `null` | `PayriffApplePayConfig`: Apple Pay on iOS. See [Apple Pay and Google Pay](#apple-pay-and-google-pay). |
| `googlePay` | `null` | `PayriffGooglePayConfig`: Google Pay on Android. See [Apple Pay and Google Pay](#apple-pay-and-google-pay). |
| `strings` | `null` | `PayriffStrings`: your own texts for every screen of the SDK. See [Customising](#customising). |

### Regions

`region` and `environment` pick the Client API host, and
`PayriffConfig.apiBaseUrl` returns it. Every card call, the 3-D Secure
callback check, certificate pinning and log redaction use that host.
The region names match Payriff.js's AZ and KSA.
`PayriffRegion.sa` still works as a deprecated alias of `ksa` until 2.0.

| `region` | `environment` | API host |
|---|---|---|
| `az` (default) | `production` | `https://api.payriff.com` |
| `az` | `sandbox` | `https://sb-api.payriff.com` (provisional until Payriff confirms it) |
| `ksa` | `production` | `https://api.gccpay.sa` (Saudi Arabia, GCC Pay) |
| `ksa` | `sandbox` | `https://api.gccpay.sa`: there is no Saudi sandbox |

> **Warning: region `ksa` has no sandbox.** With
> `environment: PayriffEnvironment.sandbox`, region `ksa` still sends card
> payments to production (`https://api.gccpay.sa`), and they **charge real
> cards**. `Payriff.configure` logs a warning for this combination when
> `enableLogging` is on.

Everything else is the same in both regions: the endpoints and headers, the
publishable key rule, the card encryption key, 3-D Secure and the results.

## Handling `PayriffResult`

`confirmCardPayment` never throws. It completes with exactly one of:

| Variant | When | Payload |
|---|---|---|
| `PayriffResultSuccess` | Status `APPROVED` or `PREAUTH_APPROVED`. **The only result to show as paid** in the app; fulfil on your server. | `payment` |
| `PayriffResultDeclined` | Status `DECLINED`. | `payment` |
| `PayriffResultCancelled` | `reason`: `canceled` (`CANCELED`) or `expired` (`EXPIRED`, `PREAUTH_EXPIRED`). | `payment` |
| `PayriffResultPending` | `reason`: `notFinal` (not final after polling, or the sheet was closed with a non-final status), `verificationFailed` (the status could no longer be read), `unexpectedStatus` (for example `REFUNDED`). Verify on your server. | `payment` |
| `PayriffResultFailed` | The payment could not start or run: configuration, arguments, an invalid form, an order that cannot be paid, a compromised device or a Client API error. | `error` |

`PayriffPayment` carries `orderId`, `status` (`PayriffPaymentStatus`),
`rawStatus`, `amount` and `currency` (from the status check), and
`transactionId` and `originalOrderId`, which the card flow leaves `null`.

Every result also has these helpers:

- `result.isSuccess`: `true` only for `PayriffResultSuccess`.
- `result.payment`: the `PayriffPayment`, or `null` for failed results.
- `result.error`: the `PayriffError` of a failed result, otherwise `null`.
- `result.toJson()`: the JSON shape shared by all Payriff SDKs. Every key is
  present and unknown values are `null`.

Other helpers: `Payriff.version`, `Payriff.config`,
`Payriff.isPaymentInProgress` (a card or wallet payment is running),
`Payriff.isDeviceCompromised()` (see [Security](#security)) and
`PayriffPaymentStatus.parse(raw)`.

### Errors

`PayriffError` has `code`, `message`, `isRetryable`, `httpStatus`,
`payriffCode`, `supportTicket`, `isFatal` (`true`: this order can no longer
be paid from the app; create a new order) and, for `validationFailed`,
`fields`.

| `PayriffErrorCode` | Meaning |
|---|---|
| `notConfigured` | `Payriff.configure` was not called. |
| `invalidConfig` | `publishableKey` is missing or is not a `pr_pk_live_…` key. |
| `invalidOrder` | The `orderId` or `clientSecret` (`pr_cs_…`) argument cannot be used. |
| `paymentInProgress` | Another payment is running. |
| `presentationFailed` | No `Navigator` above the `BuildContext`. |
| `validationFailed` | The card form is not valid; `error.fields` lists the fields. Nothing was sent. |
| `orderNotPayable` | The order is not `CREATED`/`PENDING`, does not accept `CARD`, or the API answered HTTP 400. |
| `invalidRequest` | HTTP 400 with code `15400`: the request format was rejected. |
| `unauthorized` | HTTP 401: wrong or revoked publishable key, or this app is not in the key's Allowed app IDs. Fatal. |
| `sessionExpired` | HTTP 404: the order does not exist or its `clientSecret` expired. Fatal. |
| `rateLimited` | HTTP 429 after the SDK's retries. Fatal. |
| `paymentFailed` | Any other unsuccessful answer, with Payriff's message. The customer may try again. |
| `unexpectedResponse` | Payriff's next step could not be understood and the status was not final. |
| `deviceCompromised` | The device is rooted or jailbroken, a hooking tool or a debugger on a release build was found, or the check could not complete, and `allowCompromisedDevices` is off (it works only in debug builds). Nothing was sent. Not fatal: the order can be paid on another device. |
| `walletFailed` | Apple Pay or Google Pay failed: its sheet could not be shown ("Apple Pay could not be shown. Check the merchant identifier and the Apple Pay capability."), it reported an error ("Google Pay failed (status 10)."), or it returned no token. Nothing was sent. Not fatal: the order can still be paid by card. |
| `networkError` | Offline, DNS, TLS or timeout. When Payriff's server certificate fails the SDK's pinning, `isRetryable` is `false` and the message is "Payriff's server certificate could not be verified."; nothing was sent. |
| `unknown` | Anything else, for example a device that cannot encrypt. |
| `apiError` | Part of the code set shared by all Payriff SDKs; the card flow does not produce it. |

## Logging

```dart
Payriff.configure(const PayriffConfig(enableLogging: true /* ... */));
// In debug builds each entry is also printed to the console as
// entry.formatted, for example:
// [Payriff] [INFO] confirmCardPayment: order 7c9e6679-…
Payriff.logStream.listen((entry) => myLogger.log(entry.formatted));
```

`PayriffLogEntry` has `level`, `message`, `timestamp` and `formatted` (the
`[Payriff] [LEVEL] message` line). Logs never contain card data, and keys
and secrets show only as `***(<length>)`. Apple Pay and Google Pay tokens
never reach the logs either; the wallet lines are the availability decision
(`Google Pay offered: true`), `Apple Pay sheet: success|failure|closed` and
`Google Pay: ok|cancelled|error <code>`.

Every URL in the logs, including the HTTP details below and URLs inside
logged bodies, is redacted by one rule:

- `http(s)` URLs lose their user info (`user:password@`), query string and
  fragment.
- Only Payriff's API hosts (`api.payriff.com`, `sb-api.payriff.com` and
  `api.gccpay.sa`, of every [region](#regions)) keep the path, and every
  path segment of 16 or more characters is shortened to its first and last
  4 characters: `https://api.payriff.com/api/v3/client/orders/7c9e…0ae7/pay`.
- Any other host, such as a bank's 3-D Secure page, is logged as
  `scheme://host[:port]` only.
- Any other scheme is logged as `<scheme>:…`, so a `tel:` number or a
  `mailto:` address never reaches the logs.

In **debug builds**, each API request and response is also logged at `debug`
level as pretty-printed JSON (method, URL, headers, body). `X-Client-Secret`
and `x-secret-key` show as `***(<length>)`, `X-Public-Key` as
`pr_pk_live_***(<length>)`, and `clientSecret`, `encryptedMessage`, `creq`,
the card fields and other secrets are redacted at any depth. Release builds
never log HTTP details. Every Client API request also carries
`X-Payriff-Sdk: f.<version>` (for example `f.1.2.0`), the SDK's platform and
version and nothing else, so the logs show it as is.

Profile and release builds never print to the console, so the payment trail
does not reach the device log (logcat, Console); entries still reach
`logStream` while `enableLogging` is on. Leave logging off in production
unless you collect the entries yourself.

## Security

- **Certificate pinning.** Every Client API call of the SDK (order, pay,
  3-D Secure steps, status) to `api.payriff.com`, `sb-api.payriff.com` and
  `api.gccpay.sa` trusts only Payriff's certificate authorities: the current
  Sectigo roots (`*.payriff.com`), Google Trust Services' GTS Root R1 and
  R4 (`*.gccpay.sa`) and backup roots of other major CAs, never the device's
  trust store. A
  certificate that fails the check, for example from a proxy such as Charles
  or Burp, fails the call with `networkError` (`isRetryable: false`,
  "Payriff's server certificate could not be verified."); nothing is sent.
  No setting turns it off, in any build, and an app-wide `HttpOverrides`
  that accepts other certificates does not change it (release builds ignore
  app-wide `HttpOverrides` altogether). Debug builds log every request and
  response (see [Logging](#logging)), so you do not need a proxy to see the
  traffic.
- **Not pinned: the 3-D Secure pages.** They are the banks' pages and load
  in the SDK's WebView with the system's usual certificate checks.
- **Device integrity.** Card payments are refused on rooted (Android) and
  jailbroken (iOS) devices and when a hooking framework (Frida, Xposed or
  LSPosed, Substrate and the like) or a debugger attached to a release build
  is found. The SDK checks when the payment view appears, when
  `confirmCardPayment` starts and right before the card is encrypted: the
  result is `failed(DEVICE_COMPROMISED)` and nothing is sent, and the
  payment view says that card payments aren't available on this device.
  Apple Pay and Google Pay are checked when the view or the button appears,
  on tap and right before the token is sent.
  `Payriff.retrieveOrder` is never blocked. `Payriff.isDeviceCompromised()`
  lets you offer another payment method early. A debugger counts only on
  release builds (on iOS: App Store and TestFlight builds). On iOS,
  `DYLD_INSERT_LIBRARIES` also counts only in App Store and TestFlight
  builds, because Xcode sets it when it runs your app. Nothing is checked on
  the iOS simulator. If the check cannot complete (for example without the
  plugin's native part), the device counts as compromised with the signal
  `check failed`, so breaking the check does not skip it. The checks run on
  the device, so a determined attacker can get past them; they stop the
  common tools.
- **Opting out for development.** On a rooted or jailbroken test device,
  pass `allowCompromisedDevices: true` to `PayriffConfig`. It works only in
  debug builds (`kDebugMode`, as with `flutter run`): the SDK then only logs
  a warning that names what it found (such as `su binary`, `Magisk` or
  `Frida`). Profile and release builds ignore the flag: they refuse a
  compromised device as if it were `false`, and the log says that
  `allowCompromisedDevices` is ignored outside debug builds. So a flag left
  on can never reach the app you ship.

## Device attestation

When Payriff asks for it, the SDK proves to Payriff's server that a payment
comes from your genuine app on a genuine device: with Play Integrity on
Android and App Attest on iOS. Every card and wallet payment request then
carries a fresh token or assertion signed by Google or Apple, and Payriff
checks it before it decrypts the card. There is no API and no setting in the
app: you set it up yourself in Payriff's dashboard.

### Setup in Payriff's dashboard

1. **Allowed app IDs.** Open your publishable key and add your Android
   package name and your iOS bundle id, without the Team ID (for example
   `com.example.shop`). Payriff reads the Team ID from Apple's attestation
   itself. Without them Payriff cannot recognise your app, and ENFORCE
   cannot be turned on. Once the list has entries, an app that is not on it
   cannot use the key: Payriff answers HTTP 401 and the SDK returns
   `failed(unauthorized)`.
2. **Mode.** Open your application, then **Device attestation**, and choose
   OFF, MONITOR or ENFORCE. MONITOR never blocks a payment; it only records
   the results, and the statistics of the last 7 days (passes and failure
   reasons) show there.
3. **Android certificate (optional).** Without one, only builds installed
   from Google Play pass, internal and closed testing tracks included. With
   one, Payriff compares it with the certificate digest Google reports.
   Take it from Play Console → App integrity → App signing key certificate
   → SHA-256; with Play App Signing that is Google's signing key, not your
   upload key. Enter it as `AA:BB:…` hex or as base64url (43 characters), up
   to 5 certificates. **Allow installs outside Google Play** (only together
   with a certificate) also lets debug, Firebase App Distribution and
   directly installed builds signed with that certificate pass.
4. **Allow devices without Google Play**, for example Huawei, which cannot
   get a Play Integrity token. Their requests say so, and Payriff decides.

### Turning on ENFORCE

- Run MONITOR for 1–2 weeks and watch the statistics.
- Make sure all your active users run an app with a plugin version that
  attests (1.1.0 or later): ENFORCE blocks payments from older versions
  (`payriffCode` `14032`). Force an update if needed.
- Then choose ENFORCE. It cannot be turned on without a pass in the last 7
  days. Changing the certificate or the non-Play option sets the mode back
  to MONITOR.
- In ENFORCE, web payments of the same Payriff application (Payriff.js in a
  browser) are blocked. Do not turn on ENFORCE for an application a website
  also uses.

### How it behaves

- **iOS environments.** Payriff's production accepts only Apple's
  production App Attest environment: TestFlight and App Store builds.
  Builds you run from Xcode attest in the development environment, which
  Payriff accepts only in its sandbox. You do not need the App Attest
  entitlement. The simulator cannot attest.
- **Payments are never blocked on the device.** When attestation fails or
  takes longer than 10 s, the payment goes on with the reason, and Payriff's
  answer decides. When Payriff refuses the device, the result is
  `failed(deviceCompromised)`, as for a rooted device.
- On iOS the SDK creates one App Attest key per install, Payriff host and
  publishable key, and keeps its id in the Keychain, on this device only.
  The key of 1.1, kept per host only, is deleted and never reused, so each
  install registers one new key after updating to 1.2. The logs never show
  the token, the key id or the assertion.
- **iOS privacy manifest.** The plugin's `PrivacyInfo.xcprivacy` declares
  Payment Info, Purchase History and Device ID (the App Attest key id),
  collected for App Functionality, linked to the user, no tracking. Reflect
  this in your App Store privacy details.

## Platform setup

### Android

- `minSdk` 24 or higher.
- Flutter's template adds the `INTERNET` permission only to debug and
  profile builds. Add it to `android/app/src/main/AndroidManifest.xml` for
  release builds:

  ```xml
  <uses-permission android:name="android.permission.INTERNET" />
  ```

- The 3-D Secure WebView has third-party cookies on (bank pages need them)
  and file and content-provider access off. Its JavaScript dialogs use the
  WebView's own dialogs.
- The plugin's manifest lists known root manager and Xposed manager apps in
  `<queries>`, so the device check can see them on Android 11 and later.
  Nothing to add; no permission is needed.
- Google Pay: the plugin depends on `com.google.android.gms:play-services-wallet`
  and declares `com.google.android.gms.wallet.api.enabled` in its manifest.
  Nothing to add.
- Device attestation: the plugin depends on
  `com.google.android.play:integrity`. Nothing to add.

### iOS

Set the deployment target to iOS 16.0 or later. No other setup is needed,
except the Apple Pay capability with your merchant ID when you use Apple
Pay (see [Merchant setup](#merchant-setup)).
The SDK injects no JavaScript into bank pages and leaves the user agent
alone. A bank page's JavaScript `alert`, `confirm` and `prompt` dialogs show
as native alerts with localized OK and Cancel buttons, titled with the host
of the page that opened them; after three, later ones are answered without
showing them, so a page cannot lock the sheet.

## Example app

`example/` contains the integration to copy (application id and bundle id
`com.payriff.example.flutter`). Its one screen takes an order your server
created (`orderId` and `clientSecret`, or **Paste** for the JSON
`{"orderId", "clientSecret"}`) and opens `PayriffPaymentView` in a page, a
bottom sheet or a popup. The app has no secret key and never creates orders.

```sh
cd example
cp config.example.json config.json   # git-ignored; put your publishable key in it
flutter run --dart-define-from-file=config.json
```

See [example/README.md](example/README.md).

## Known limitations

- **Card values live in Dart strings.** Flutter keeps what the customer
  types in Dart `String`s (text fields, validation, the JSON before
  encryption), and the Dart heap cannot be wiped. The SDK clears the fields
  after a final result and on dispose, zeroes the byte buffers it owns, and
  encrypts in native code, but copies of the strings may stay in memory until
  the garbage collector reuses it.
- **iOS: `target="_blank"` links to app schemes are blocked** in the 3-D
  Secure sheet. `webview_flutter_wkwebview` reports new-window actions like
  subframe navigations. Same-window links and redirects to a bank app's
  scheme open the app normally.
- **Android: a page that ends the 3-D Secure step is stopped by loading
  `about:blank`.** `webview_flutter` has no `stopLoading`.
- **JavaScript `prompt()` on iOS:** Cancel answers with an empty string
  instead of `null`, because the plugin's prompt handler cannot return
  `null`.
- **Order ids `.` and `..` cannot be used.** Dart's `Uri` removes dot
  segments, so these ids are rejected with `invalidOrder` instead of
  reaching another endpoint. Payriff order ids never look like this.
- **Process death.** If the operating system ends the app process during a
  payment, the `Future` returned by `confirmCardPayment` ends with it.
  Nothing is restored when the app starts again: confirm the order on your
  server.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `notConfigured` | Call `Payriff.configure` first. |
| `invalidConfig` | Set `publishableKey` to your application's `pr_pk_live_…` key. The secret key is always refused. |
| `invalidOrder` | Pass the `orderId` and the `clientSecret` (`pr_cs_…`) your server got when it created the order. |
| `unauthorized` | The publishable key is wrong or revoked, or the key has Allowed app IDs in Payriff's dashboard and this app's bundle id / package name is not among them. Add it there (see [Device attestation](#device-attestation)). |
| `sessionExpired` | The order does not exist in the selected region and environment, or its `clientSecret` expired. Create a new order. |
| `orderNotPayable` | The order was already paid, expired, or does not accept cards. |
| Blank 3-D Secure page or `networkError` in Android release builds | Add the `INTERNET` permission to the main manifest. |
| `networkError`: "Payriff's server certificate could not be verified." | A proxy (Charles, Burp, mitmproxy) or a network that intercepts TLS sits between the app and Payriff. The SDK's connections are pinned: turn the proxy off and use the debug logs to see the traffic. |
| `deviceCompromised` on a test device | The device is rooted or jailbroken (Android emulator images with `su` count too), a hooking tool such as Frida runs, a debugger is attached to a release build, or the check could not complete (`check failed`, for example in widget tests, which have no native plugin). Turn on `enableLogging` to see which signal matched. For development and tests, set `allowCompromisedDevices: true` and run a debug build. |
| `deviceCompromised` with `payriffCode` `14030` | Payriff's server refused this device's Play Integrity or App Attest proof (see [Device attestation](#device-attestation)). The card was sent but not charged; the order can still be paid on another device. |
| `paymentFailed` with `payriffCode` `14032` | The application is in ENFORCE and the request carried no attestation: an app with a plugin older than 1.1.0. Have your users update (force an update if needed), or set the mode back to MONITOR. |
| `deviceCompromised` although `allowCompromisedDevices` is `true` | The app is a profile or release build (for example `flutter run --release`, or an app from TestFlight or a store). The flag works only in debug builds; the log says "PayriffConfig.allowCompromisedDevices is ignored outside debug builds". Run a debug build on the test device. |
| `presentationFailed` | The `BuildContext` has no `Navigator` above it (for example a context above `MaterialApp`). |
| No Apple Pay or Google Pay button | Turn on `enableLogging`: the `debug` line `Apple Pay offered: false (…)` names the first condition that failed, such as a missing configuration, the other platform's wallet, a Google Pay order without a `gatewayMerchantId` (set `PayriffGooglePayConfig.gatewayMerchantId`), or a device without a Visa or Mastercard card in its wallet. |
| `walletFailed`: "Apple Pay could not be shown." | The merchant ID in `PayriffApplePayConfig` is not in the app's Apple Pay capability (`com.apple.developer.in-app-payments`), or the app was signed without it. |
| Payment lost after the app was killed | The app process ended mid-payment. Reconcile the order on your server. |

Turn on `enableLogging` to see every request, 3-D Secure step and status
check.

## Support

- Documentation: [docs.payriff.com](https://docs.payriff.com)
- Issues: [github.com/PayRiff/payriff-flutter/issues](https://github.com/PayRiff/payriff-flutter/issues)
- Security: report vulnerabilities privately, see [SECURITY.md](SECURITY.md)

## License

The Payriff SDK License, the same terms as Payriff.js: you may include the SDK
unmodified in your app to accept payments through Payriff. See
[LICENSE](LICENSE) for the full text.

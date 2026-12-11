/// The package version, shared by `Payriff.version` and the Client API's
/// `X-Payriff-Sdk` header (CONTRACT §16.3), so neither imports the other.
library;

/// The version of this package, as in `pubspec.yaml`.
const String payriffVersion = '1.2.0';

/// `X-Payriff-Sdk`'s value (CONTRACT §16.3, `card_api.json` → `sdkHeader`):
/// `f`, the Flutter plugin on both platforms, and [payriffVersion].
const String payriffSdkHeaderValue = 'f.$payriffVersion';

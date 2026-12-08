import 'package:pigeon/pigeon.dart';

// To rebuild this pigeon's output after editing this file,
// run `tools/check pigeon --fix`.
@ConfigurePigeon(PigeonOptions(
  dartOut: 'lib/host/ios_native.g.dart',
  swiftOut: 'ios/Runner/IosNative.g.swift',
  swiftOptions: SwiftOptions(includeErrorClass: false),
))

@HostApi()
abstract class IosNativeHostApi {
  /// Sets UrlResourceValues.isExcludedFromBackup for the given path.
  ///
  /// The file or directory at this path must already exist.
  ///
  /// See doc:
  ///   https://developer.apple.com/documentation/foundation/urlresourcevalues/isexcludedfrombackup
  ///   https://developer.apple.com/documentation/foundation/optimizing-your-app-s-data-for-icloud-backup
  void setExcludedFromBackup(String path, {required bool isDirectory});
}

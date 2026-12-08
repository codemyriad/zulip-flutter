import Flutter
import UIKit

public class IosNativeHostApiImpl: IosNativeHostApi {
  func setExcludedFromBackup(path: String, isDirectory: Bool) throws {
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true

    var url = URL(fileURLWithPath: path, isDirectory: isDirectory)
    try url.setResourceValues(resourceValues)
  }
}

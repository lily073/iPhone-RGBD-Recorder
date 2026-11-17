import Foundation
import ImageIO
import UIKit

/// Pixel size of the encoded JPEG raster and its Exif orientation (nil when absent or outside 1...8).
struct JPEGInfo {
    let width: Int
    let height: Int
    let orientation: Int?
}

func jpegInfo(_ data: Data) -> JPEGInfo? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
          let height = properties[kCGImagePropertyPixelHeight as String] as? Int else { return nil }
    let orientation = (properties[kCGImagePropertyOrientation as String] as? Int).flatMap {
        (1...8).contains($0) ? $0 : nil
    }
    return JPEGInfo(width: width, height: height, orientation: orientation)
}

extension CaptureStore {
    func documents() -> URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
}

func utcString(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
}

func localFolderString(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return formatter.string(from: date)
}

func writeJSON(_ object: [String: Any], at url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: url, options: .atomic)
}

func deviceModelIdentifier() -> String {
    var info = utsname()
    uname(&info)
    let count = MemoryLayout.size(ofValue: info.machine)
    return withUnsafePointer(to: &info.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: count) {
            String(cString: $0)
        }
    }
}

import Foundation
import ImageIO
import CoreImage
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

/// Bakes the photo's Exif orientation into its pixels so the saved JPEG needs no display rotation.
func orientedJPEG(_ data: Data, orientation: Int) throws -> Data {
    guard let exifOrientation = CGImagePropertyOrientation(rawValue: UInt32(orientation)) else {
        throw RecorderError.message("JPEGのExif向きが不正です")
    }
    if orientation == 1 { return data }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let raster = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw RecorderError.message("JPEGの画素を読み取れません")
    }
    // Rotation only: turn off color management so the pixel values and the source color space
    // (Display P3 on iPhone) pass through unchanged instead of being converted to sRGB.
    let image = CIImage(cgImage: raster, options: [.colorSpace: NSNull()]).oriented(exifOrientation)
    let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(),
                                      .outputColorSpace: NSNull()])
    guard let colorSpace = raster.colorSpace,
          let rotated = context.createCGImage(image, from: image.extent, format: .RGBA8,
                                              colorSpace: colorSpace),
          let result = CFDataCreateMutable(nil, 0),
          let destination = CGImageDestinationCreateWithData(result, "public.jpeg" as CFString, 1, nil) else {
        throw RecorderError.message("向き補正後のJPEGを作成できません")
    }
    var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
    properties[kCGImagePropertyOrientation as String] = 1
    properties[kCGImagePropertyPixelWidth as String] = rotated.width
    properties[kCGImagePropertyPixelHeight as String] = rotated.height
    var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
    tiff[kCGImagePropertyTIFFOrientation as String] = 1
    properties[kCGImagePropertyTIFFDictionary as String] = tiff
    var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
    exif[kCGImagePropertyExifPixelXDimension as String] = rotated.width
    exif[kCGImagePropertyExifPixelYDimension as String] = rotated.height
    properties[kCGImagePropertyExifDictionary as String] = exif
    properties[kCGImageDestinationLossyCompressionQuality as String] = 1.0
    CGImageDestinationAddImage(destination, rotated, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination),
          let info = jpegInfo(result as Data), info.orientation == 1,
          info.width == ((5...8).contains(orientation) ? raster.height : raster.width),
          info.height == ((5...8).contains(orientation) ? raster.width : raster.height) else {
        throw RecorderError.message("向き補正後のJPEGを検証できません")
    }
    return result as Data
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

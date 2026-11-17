import Foundation
import AVFoundation
import CoreImage
import ImageIO

/// Develops an Apple ProRAW photo into an sRGB JPEG of at least 45MP with lens correction disabled.
/// The output raster is already oriented; the JPEG may have no Exif orientation tag.
func proRAWToJPEG(_ rawPhoto: AVCapturePhoto) throws -> (jpeg: Data, appliedExifOrientation: Int) {
    guard let dng = rawPhoto.fileDataRepresentation(),
          let source = CGImageSourceCreateWithData(dng as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let orientation = properties[kCGImagePropertyOrientation as String] as? Int,
          (1...8).contains(orientation),
          let rawFilter = CIRAWFilter(imageData: dng, identifierHint: AVFileType.dng.rawValue) else {
        throw RecorderError.message("ProRAW画像をRGBに変換できません")
    }
    rawFilter.isLensCorrectionEnabled = false
    guard let rawImage = rawFilter.outputImage else {
        throw RecorderError.message("ProRAW画像をRGBに変換できません")
    }
    // CIRAWFilter already applies the DNG orientation to its output image.
    let expectsPortrait = (5...8).contains(orientation)
    guard (rawImage.extent.height > rawImage.extent.width) == expectsPortrait,
          rawImage.extent.width * rawImage.extent.height >= CGFloat(CaptureResolution.minimum48MPPixels),
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let jpeg = CIContext(options: [.cacheIntermediates: false])
            .jpegRepresentation(of: rawImage, colorSpace: colorSpace, options: [:]) else {
        throw RecorderError.message("ProRAWから48MP JPEGを生成できません")
    }
    return (jpeg, orientation)
}

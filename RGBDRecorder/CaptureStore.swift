import Foundation
import AVFoundation
import ImageIO
import UIKit
import CoreImage

// Owns capture folders and transfer archives; called only from the recorder queue.
final class CaptureStore {
    func save(photo: AVCapturePhoto, context: CaptureContext, gravity: [String: Any],
              selectedDepthFormat: OSType?, capturedHostTime: TimeInterval?,
              deferZIP: Bool = false) throws -> String? {
        guard let jpeg = photo.fileDataRepresentation(),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let rgbWidth = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let rgbHeight = properties[kCGImagePropertyPixelHeight as String] as? Int,
              let orientation = properties[kCGImagePropertyOrientation as String] as? Int,
              (1...8).contains(orientation) else { throw RecorderError.message("JPEGまたはExif向きを読み取れません") }
        let processed = try processDepth(photo: photo, orientation: orientation)
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let staging = captures.appendingPathComponent(".pending-\(context.id)", isDirectory: true)
        let complete = captures.appendingPathComponent(context.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        try jpeg.write(to: staging.appendingPathComponent("rgb.jpg"), options: .atomic)
        try processed.hdis.write(to: staging.appendingPathComponent("depth_hdis.bin"), options: .atomic)
        try processed.hdep.write(to: staging.appendingPathComponent("depth_hdep.bin"), options: .atomic)
        try processed.png.write(to: staging.appendingPathComponent("depth.png"), options: .atomic)
        try writeJSON(["capture_id": context.id,
                       "source": "AVDepthData.cameraCalibrationData",
                       "native": processed.nativeCalibrationJSON,
                       "png_oriented": processed.pngCalibrationJSON],
                      at: staging.appendingPathComponent("depth_calibration.json"))
        let accuracy = processed.rawDepth.depthDataAccuracy == .absolute ? "absolute" : "relative"
        var metadata: [String: Any] = [
            "capture_id": context.id, "capture_folder": context.folderName,
            "captured_at_utc": utcString(context.date),
            "device_model": deviceModelIdentifier(), "ios_version": UIDevice.current.systemVersion,
            "camera_device_type": AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue,
            "rgb": ["file": "rgb.jpg", "width": rgbWidth, "height": rgbHeight,
                    "exif_orientation": orientation, "coordinate_system": "encoded_jpeg_raster",
                    "lens_correction": "system_processed"],
            "depth_hdis": ["file": "depth_hdis.bin", "width": processed.nativeWidth, "height": processed.nativeHeight,
                           "fourcc": "hdis", "unit": "inverse_meters", "sample_type": "float16",
                           "byte_order": "little_endian", "row_layout": "packed_no_padding",
                           "coordinate_system": "native_depth_map_unrotated",
                           "calibration_file": "depth_calibration.json", "calibration_section": "native"],
            "depth_hdep": ["file": "depth_hdep.bin", "width": processed.nativeWidth, "height": processed.nativeHeight,
                           "fourcc": "hdep", "unit": "meters", "sample_type": "float16",
                           "byte_order": "little_endian", "row_layout": "packed_no_padding",
                           "coordinate_system": "native_depth_map_unrotated",
                           "converted_from": "depth_hdis.bin",
                           "calibration_file": "depth_calibration.json", "calibration_section": "native"],
            "depth": ["file": "depth.png", "width": processed.width, "height": processed.height,
                      "selected_fourcc": selectedDepthFormat.map(fourCC) ?? "unknown",
                      "active_fourcc_at_capture": context.activeDepthFormatFourCC,
                      "source_fourcc": fourCC(processed.rawDepth.depthDataType), "converted_fourcc": fourCC(processed.metricDepth.depthDataType),
                      "encoding": "png_gray16", "unit": "mm",
                      "invalid_value": 0,
                      "source_invalid_count": processed.invalidCount, "out_of_range_count": processed.outOfRangeCount,
                      "accuracy": accuracy, "filtered": processed.rawDepth.isDepthDataFiltered,
                      "applied_exif_orientation": orientation,
                      "calibration_section": "png_oriented",
                      "coordinate_system": "depth_map_after_exif_orientation"],
            "depth_calibration_file": "depth_calibration.json",
            "gravity": gravity,
            "rgb_depth_alignment": "unverified"
        ]
        if let capturedHostTime { metadata["captured_host_time_seconds"] = capturedHostTime }
        // The manifest is written last. The readable folder appears only after all six files exist.
        try writeJSON(metadata, at: staging.appendingPathComponent("capture.json"))
        guard try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() ==
                CleanZIPWriter.captureFileNames.sorted() else {
            throw RecorderError.message("保存ファイルが揃っていません")
        }
        try FileManager.default.moveItem(at: staging, to: complete)
        if deferZIP { return nil }
        do { try rebuildZIP(folderName: context.folderName); return nil }
        catch { return error.localizedDescription }
    }

    func nextFolderName(for date: Date) -> String {
        let base = "capture_\(localFolderString(date))"
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        let exports = documents().appendingPathComponent("Exports", isDirectory: true)
        var candidate = base
        var suffix = 2
        while FileManager.default.fileExists(atPath: captures.appendingPathComponent(candidate).path) ||
                FileManager.default.fileExists(atPath: exports.appendingPathComponent("\(candidate).zip").path) ||
                FileManager.default.fileExists(atPath: followupMarker(candidate).path) {
            candidate = "\(base)_\(suffix)"
            suffix += 1
        }
        return candidate
    }

    func appendHighResolution(photo: AVCapturePhoto, captureID: String, folderName: String,
                              requestedAt: Date, capturedHostTime: TimeInterval?,
                              gravity: [String: Any], zoomFactor: Double?,
                              lensPosition: Float?) throws {
        guard let jpeg = photo.fileDataRepresentation() else {
            throw RecorderError.message("48MP JPEGを取得できません")
        }
        try appendHighResolutionJPEG(jpeg, captureID: captureID, folderName: folderName,
                                     requestedAt: requestedAt, capturedHostTime: capturedHostTime,
                                     gravity: gravity, sourceMethod: "processed_jpeg",
                                     orientationOverride: nil, lensCorrection: "system_processed",
                                     zoomFactor: zoomFactor, lensPosition: lensPosition)
    }

    func appendHighResolution(rawPhoto: AVCapturePhoto, captureID: String, folderName: String,
                              requestedAt: Date, capturedHostTime: TimeInterval?,
                              gravity: [String: Any], zoomFactor: Double?,
                              lensPosition: Float?) throws {
        let image = try highResolutionImage(rawPhoto: rawPhoto)
        try appendHighResolutionJPEG(image, captureID: captureID, folderName: folderName,
                                     requestedAt: requestedAt, capturedHostTime: capturedHostTime,
                                     gravity: gravity, sourceMethod: "proraw_derived_jpeg",
                                     orientationOverride: 1, lensCorrection: "disabled",
                                     zoomFactor: zoomFactor, lensPosition: lensPosition)
    }

    private func highResolutionImage(rawPhoto: AVCapturePhoto) throws -> Data {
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
        let oriented = rawImage
        let expectsPortrait = (5...8).contains(orientation)
        guard (oriented.extent.height > oriented.extent.width) == expectsPortrait,
              oriented.extent.width * oriented.extent.height >= CGFloat(CaptureResolution.minimum48MPPixels),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = CIContext(options: [.cacheIntermediates: false])
                .jpegRepresentation(of: oriented, colorSpace: colorSpace, options: [:]) else {
            throw RecorderError.message("ProRAWから48MP JPEGを生成できません")
        }
        return jpeg
    }

    private func appendHighResolutionJPEG(_ jpeg: Data, captureID: String, folderName: String,
                                          requestedAt: Date, capturedHostTime: TimeInterval?,
                                          gravity: [String: Any], sourceMethod: String,
                                          orientationOverride: Int?, lensCorrection: String,
                                          zoomFactor: Double?, lensPosition: Float?) throws {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              let orientation = orientationOverride ?? properties[kCGImagePropertyOrientation as String] as? Int,
              (1...8).contains(orientation) else {
            throw RecorderError.message("48MP JPEGまたはExif向きを読み取れません")
        }
        guard width * height >= CaptureResolution.minimum48MPPixels else {
            throw RecorderError.message("追加撮影の実解像度が48MPに達しません（\(width)×\(height)）")
        }
        let folder = documents().appendingPathComponent("Captures/\(folderName)", isDirectory: true)
        let manifestURL = folder.appendingPathComponent("capture.json")
        let data = try Data(contentsOf: manifestURL)
        guard var manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["capture_id"] as? String == captureID,
              manifest["capture_folder"] as? String == folderName else {
            throw RecorderError.message("追加先の撮影IDが一致しません")
        }
        let imageURL = folder.appendingPathComponent("rgb_48mp.jpg")
        guard !FileManager.default.fileExists(atPath: imageURL.path) else {
            throw RecorderError.message("48MP画像は既に保存されています")
        }
        var high: [String: Any] = [
            "file": "rgb_48mp.jpg", "width": width, "height": height,
            "exif_orientation": orientation,
            "requested_at_utc": utcString(requestedAt),
            "camera_device_type": AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue,
            "coordinate_system": "encoded_jpeg_raster",
            "source_method": sourceMethod,
            "lens_correction": lensCorrection,
            "gravity": gravity,
            "depth_alignment": "unverified_separate_capture"
        ]
        if let capturedHostTime {
            high["captured_host_time_seconds"] = capturedHostTime
            if let first = manifest["captured_host_time_seconds"] as? TimeInterval {
                high["seconds_after_rgb_capture"] = capturedHostTime - first
            }
        }
        if let zoomFactor { high["zoom_factor_at_request"] = zoomFactor }
        if let lensPosition { high["lens_position_at_request"] = Double(lensPosition) }
        manifest["rgb_48mp"] = high
        try jpeg.write(to: imageURL, options: .atomic)
        var manifestWritten = false
        defer { if !manifestWritten { try? FileManager.default.removeItem(at: imageURL) } }
        try writeJSON(manifest, at: manifestURL)
        manifestWritten = true
    }

    func beginFollowupCapture(folderName: String) throws {
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        try Data().write(to: followupMarker(folderName), options: .atomic)
    }

    func finishFollowupCapture(folderName: String) throws {
        try rebuildZIP(folderName: folderName)
        try FileManager.default.removeItem(at: followupMarker(folderName))
    }

    func retryZIP(folderName: String) throws {
        if FileManager.default.fileExists(atPath: followupMarker(folderName).path) {
            try finishFollowupCapture(folderName: folderName)
        } else {
            try rebuildZIP(folderName: folderName)
        }
    }

    func discardIncompleteCaptures() throws {
        let manager = FileManager.default
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        guard manager.fileExists(atPath: captures.path) else { return }
        let names = try manager.contentsOfDirectory(atPath: captures.path)
        for name in names where name.hasPrefix(".pending-followup-capture_") {
            let folderName = String(name.dropFirst(".pending-followup-".count))
            let folder = captures.appendingPathComponent(folderName, isDirectory: true)
            let zip = documents().appendingPathComponent("Exports/\(folderName).zip")
            for url in [folder, zip, followupMarker(folderName)] where manager.fileExists(atPath: url.path) {
                try manager.removeItem(at: url)
            }
        }
        for name in names where name.hasPrefix(".pending-") &&
            UUID(uuidString: String(name.dropFirst(".pending-".count))) != nil {
            try manager.removeItem(at: captures.appendingPathComponent(name))
        }
    }

    private func followupMarker(_ folderName: String) -> URL {
        documents().appendingPathComponent("Captures/.pending-followup-\(folderName)")
    }

    func rebuildZIP(folderName: String) throws {
        let folder = documents().appendingPathComponent("Captures/\(folderName)", isDirectory: true)
        let exports = documents().appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let destination = exports.appendingPathComponent("\(folderName).zip")
        try CleanZIPWriter.writeCapture(folder: folder, to: destination)
    }

    func discardIncompleteArchives() throws {
        let manager = FileManager.default
        for directoryName in ["Exports", "CalibrationExports"] {
            let directory = documents().appendingPathComponent(directoryName, isDirectory: true)
            guard manager.fileExists(atPath: directory.path) else { continue }
            for name in try manager.contentsOfDirectory(atPath: directory.path)
                where name.hasPrefix(".pending-zip-") {
                try manager.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    func folderNeedingZIP() -> String? {
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        let exports = documents().appendingPathComponent("Exports", isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(at: captures,
                                                                          includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        return folders.filter { !$0.lastPathComponent.hasPrefix(".") &&
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
            (FileManager.default.fileExists(atPath: followupMarker($0.lastPathComponent).path) ||
             !FileManager.default.fileExists(atPath:
                exports.appendingPathComponent("\($0.lastPathComponent).zip").path)) &&
            (try? CleanZIPWriter.captureFiles(in: $0)) != nil
        }.map(\.lastPathComponent).sorted().last
    }

    func newCalibrationFolder(resolution: Int) throws -> String {
        let base = "calibration_\(resolution)mp_\(localFolderString(Date()))"
        let calibration = documents().appendingPathComponent("Calibration", isDirectory: true)
        let exports = documents().appendingPathComponent("CalibrationExports", isDirectory: true)
        var name = base
        var suffix = 2
        while FileManager.default.fileExists(atPath: calibration.appendingPathComponent(name).path) ||
                FileManager.default.fileExists(atPath: exports.appendingPathComponent("\(name).zip").path) ||
                FileManager.default.fileExists(atPath: calibrationMarker(name).path) {
            name = "\(base)_\(suffix)"
            suffix += 1
        }
        let folder = calibration.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: calibration, withIntermediateDirectories: true)
        let marker = calibrationMarker(name)
        try Data().write(to: marker, options: .atomic)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        catch { try? FileManager.default.removeItem(at: marker); throw error }
        return name
    }

    // An unfinished session is disposable. Keep the marker until both the folder and ZIP exist.
    func discardIncompleteCalibrationSessions() throws {
        let calibration = documents().appendingPathComponent("Calibration", isDirectory: true)
        guard FileManager.default.fileExists(atPath: calibration.path) else { return }
        let names = try FileManager.default.contentsOfDirectory(atPath: calibration.path)
        for markerName in names where markerName.hasPrefix(".pending-calibration_") {
            let name = String(markerName.dropFirst(".pending-".count))
            try discardCalibrationFolder(folderName: name)
        }
    }

    func finishCalibrationFolder(folderName: String) throws -> Bool {
        let folder = documents().appendingPathComponent("Calibration/\(folderName)", isDirectory: true)
        let images = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".jpg") }
        if images.isEmpty {
            try discardCalibrationFolder(folderName: folderName)
            return false
        }
        try rebuildCalibrationZIP(folderName: folderName)
        try FileManager.default.removeItem(at: calibrationMarker(folderName))
        return true
    }

    func retryCalibrationZIP(folderName: String) throws -> Bool {
        if FileManager.default.fileExists(atPath: calibrationMarker(folderName).path) {
            return try finishCalibrationFolder(folderName: folderName)
        } else {
            try rebuildCalibrationZIP(folderName: folderName)
            return true
        }
    }

    private func discardCalibrationFolder(folderName: String) throws {
        let manager = FileManager.default
        let calibration = documents().appendingPathComponent("Calibration", isDirectory: true)
        let folder = calibration.appendingPathComponent(folderName, isDirectory: true)
        let zip = documents().appendingPathComponent("CalibrationExports/\(folderName).zip")
        for url in [folder, zip, calibrationMarker(folderName)] where manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
    }

    private func calibrationMarker(_ folderName: String) -> URL {
        documents().appendingPathComponent("Calibration/.pending-\(folderName)")
    }

    func rebuildCalibrationZIP(folderName: String) throws {
        let folder = documents().appendingPathComponent("Calibration/\(folderName)", isDirectory: true)
        let exports = documents().appendingPathComponent("CalibrationExports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let destination = exports.appendingPathComponent("\(folderName).zip")
        try CleanZIPWriter.writeCalibration(folder: folder, to: destination)
    }

    func calibrationFolderNeedingZIP() -> String? {
        let calibration = documents().appendingPathComponent("Calibration", isDirectory: true)
        let exports = documents().appendingPathComponent("CalibrationExports", isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(at: calibration,
                                                                          includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        return folders.filter {
            let name = $0.lastPathComponent
            let legacyName = name.range(
                of: #"^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(?:_[0-9A-Fa-f]{8})?$"#,
                options: .regularExpression
            ) != nil
            return (name.hasPrefix("calibration_") || legacyName) &&
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
            !FileManager.default.fileExists(atPath: calibrationMarker($0.lastPathComponent).path) &&
            !FileManager.default.fileExists(atPath:
                exports.appendingPathComponent("\($0.lastPathComponent).zip").path) &&
            (try? CleanZIPWriter.calibrationFiles(in: $0)) != nil
        }.map(\.lastPathComponent).sorted().last
    }

    func saveCalibration12Photo(_ photo: AVCapturePhoto, folderName: String,
                                index: Int, requestedAt: Date,
                                capturedHostTime: TimeInterval?) throws {
        guard let jpeg = photo.fileDataRepresentation(),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width * height == 4032 * 3024,
              let orientation = properties[kCGImagePropertyOrientation as String] as? Int,
              (1...8).contains(orientation) else {
            throw RecorderError.message("較正用写真が12MPでないか、向きが不明です")
        }
        var metadata: [String: Any] = [
            "file": String(format: "rgb_12mp_%04d.jpg", index),
            "width": width, "height": height,
            "exif_orientation": orientation,
            "requested_at_utc": utcString(requestedAt),
            "source_method": "processed_jpeg",
            "lens_correction": "system_processed",
            "camera_device_type": AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue,
            "device_model": deviceModelIdentifier(), "ios_version": UIDevice.current.systemVersion,
            "coordinate_system": "encoded_jpeg_raster"
        ]
        if let capturedHostTime { metadata["captured_host_time_seconds"] = capturedHostTime }
        try writeCalibrationPair(jpeg, metadata: metadata, folderName: folderName)
    }

    func saveCalibrationPhoto(_ photo: AVCapturePhoto, proRAW: Bool, folderName: String,
                              index: Int, requestedAt: Date, capturedHostTime: TimeInterval?,
                              zoomFactor: Double?, lensPosition: Float?) throws {
        let jpeg: Data
        let orientationOverride: Int?
        if proRAW {
            jpeg = try highResolutionImage(rawPhoto: photo)
            orientationOverride = 1
        } else {
            guard let data = photo.fileDataRepresentation() else {
                throw RecorderError.message("較正用JPEGを取得できません")
            }
            jpeg = data
            orientationOverride = nil
        }
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width * height >= CaptureResolution.minimum48MPPixels,
              let orientation = orientationOverride ?? properties[kCGImagePropertyOrientation as String] as? Int,
              (1...8).contains(orientation) else {
            throw RecorderError.message("較正用写真が48MPに達しないか、向きが不明です")
        }
        var metadata: [String: Any] = [
            "file": String(format: "rgb_48mp_%04d.jpg", index),
            "width": width, "height": height,
            "exif_orientation": orientation,
            "requested_at_utc": utcString(requestedAt),
            "source_method": proRAW ? "proraw_derived_jpeg" : "processed_jpeg",
            "lens_correction": proRAW ? "disabled" : "system_processed",
            "camera_device_type": AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue,
            "device_model": deviceModelIdentifier(), "ios_version": UIDevice.current.systemVersion,
            "coordinate_system": "encoded_jpeg_raster"
        ]
        if let capturedHostTime { metadata["captured_host_time_seconds"] = capturedHostTime }
        if let zoomFactor { metadata["zoom_factor_at_request"] = zoomFactor }
        if let lensPosition { metadata["lens_position_at_request"] = Double(lensPosition) }
        try writeCalibrationPair(jpeg, metadata: metadata, folderName: folderName)
    }

    private func writeCalibrationPair(_ jpeg: Data, metadata: [String: Any], folderName: String) throws {
        let folder = documents().appendingPathComponent("Calibration/\(folderName)", isDirectory: true)
        guard let imageName = metadata["file"] as? String else {
            throw RecorderError.message("較正用写真のファイル名がありません")
        }
        let imageURL = folder.appendingPathComponent(imageName)
        let metadataURL = imageURL.deletingPathExtension().appendingPathExtension("json")
        try jpeg.write(to: imageURL, options: .atomic)
        do { try writeJSON(metadata, at: metadataURL) }
        catch { try? FileManager.default.removeItem(at: imageURL); throw error }
    }

    private func documents() -> URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
}

private func utcString(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
}

private func localFolderString(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return formatter.string(from: date)
}

private func writeJSON(_ object: [String: Any], at url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: url, options: .atomic)
}

private func deviceModelIdentifier() -> String {
    var info = utsname()
    uname(&info)
    let count = MemoryLayout.size(ofValue: info.machine)
    return withUnsafePointer(to: &info.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: count) {
            String(cString: $0)
        }
    }
}

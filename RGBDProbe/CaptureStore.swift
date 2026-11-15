import Foundation
import AVFoundation
import ImageIO
import UIKit

// Owns capture folders and transfer archives; called only from the recorder queue.
final class CaptureStore {
    func save(photo: AVCapturePhoto, context: CaptureContext, selectedDepthFormat: OSType?) throws -> (Int, Int, Int, Int, String?) {
        guard let jpeg = photo.fileDataRepresentation(),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let rgbWidth = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let rgbHeight = properties[kCGImagePropertyPixelHeight as String] as? Int,
              let orientation = properties[kCGImagePropertyOrientation as String] as? Int,
              (1...8).contains(orientation) else { throw RecorderError.message("JPEGまたはExif向きを読み取れません") }
        let processed = try processDepth(photo: photo, orientation: orientation, id: context.id)
        let rawDepth = processed.rawDepth
        let metricDepth = processed.metricDepth
        let hdis = processed.hdis
        let hdep = processed.hdep
        let png = processed.png
        let nativeWidth = processed.nativeWidth
        let nativeHeight = processed.nativeHeight
        let width = processed.width
        let height = processed.height
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let staging = captures.appendingPathComponent(".pending-\(context.id)", isDirectory: true)
        let complete = captures.appendingPathComponent(context.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        try jpeg.write(to: staging.appendingPathComponent("rgb.jpg"), options: .atomic)
        try hdis.write(to: staging.appendingPathComponent("depth_hdis.bin"), options: .atomic)
        try hdep.write(to: staging.appendingPathComponent("depth_hdep.bin"), options: .atomic)
        try png.write(to: staging.appendingPathComponent("depth.png"), options: .atomic)
        try writeJSON(["capture_id": context.id,
                       "source": "AVDepthData.cameraCalibrationData",
                       "native": processed.nativeCalibrationJSON,
                       "png_oriented": processed.pngCalibrationJSON],
                      at: staging.appendingPathComponent("depth_calibration.json"))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let accuracy = rawDepth.depthDataAccuracy == .absolute ? "absolute" : "relative"
        let metadata: [String: Any] = [
            "capture_id": context.id, "capture_folder": context.folderName,
            "captured_at_utc": formatter.string(from: context.date),
            "device_model": deviceModelIdentifier(), "ios_version": UIDevice.current.systemVersion,
            "camera_device_type": AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue,
            "rgb": ["file": "rgb.jpg", "width": rgbWidth, "height": rgbHeight,
                    "exif_orientation": orientation, "coordinate_system": "encoded_jpeg_raster"],
            "depth_hdis": ["file": "depth_hdis.bin", "width": nativeWidth, "height": nativeHeight,
                           "fourcc": "hdis", "unit": "inverse_meters", "sample_type": "float16",
                           "byte_order": "little_endian", "row_layout": "packed_no_padding",
                           "coordinate_system": "native_depth_map_unrotated",
                           "calibration_file": "depth_calibration.json", "calibration_section": "native"],
            "depth_hdep": ["file": "depth_hdep.bin", "width": nativeWidth, "height": nativeHeight,
                           "fourcc": "hdep", "unit": "meters", "sample_type": "float16",
                           "byte_order": "little_endian", "row_layout": "packed_no_padding",
                           "coordinate_system": "native_depth_map_unrotated",
                           "converted_from": "depth_hdis.bin",
                           "calibration_file": "depth_calibration.json", "calibration_section": "native"],
            "depth": ["file": "depth.png", "width": width, "height": height,
                      "selected_fourcc": selectedDepthFormat.map(fourCC) ?? "unknown",
                      "active_fourcc_at_capture": context.activeDepthFormatFourCC,
                      "source_fourcc": fourCC(rawDepth.depthDataType), "converted_fourcc": fourCC(metricDepth.depthDataType),
                      "encoding": "png_gray16", "unit": "mm",
                      "invalid_value": 0,
                      "source_invalid_count": processed.invalidCount, "out_of_range_count": processed.outOfRangeCount,
                      "accuracy": accuracy, "filtered": rawDepth.isDepthDataFiltered,
                      "applied_exif_orientation": orientation,
                      "calibration_section": "png_oriented",
                      "coordinate_system": "depth_map_after_exif_orientation"],
            "depth_calibration_file": "depth_calibration.json",
            "rgb_depth_alignment": "unverified"
        ]
        // The manifest is written last. The readable folder appears only after all six files exist.
        try writeJSON(metadata, at: staging.appendingPathComponent("capture.json"))
        guard try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() ==
                ["capture.json", "depth.png", "depth_calibration.json", "depth_hdep.bin",
                 "depth_hdis.bin", "rgb.jpg"] else {
            throw RecorderError.message("保存ファイルが揃っていません")
        }
        try FileManager.default.moveItem(at: staging, to: complete)
        var zipError: String?
        do {
            let exports = documents().appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
            try CleanZIPWriter.writeCapture(folder: complete,
                                            to: exports.appendingPathComponent("\(context.folderName).zip"))
        } catch {
            zipError = error.localizedDescription
        }
        return (rgbWidth, rgbHeight, width, height, zipError)
    }

    func exportExistingCaptures() throws -> (Int, Int) {
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        let exports = documents().appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let folders = try FileManager.default.contentsOfDirectory(at: captures,
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
                      FileManager.default.fileExists(atPath: $0.appendingPathComponent("capture.json").path) }
        var created = 0, failed = 0
        for folder in folders {
            let destination = exports.appendingPathComponent("\(folder.lastPathComponent).zip")
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            do { try CleanZIPWriter.writeCapture(folder: folder, to: destination); created += 1 }
            catch { failed += 1 }
        }
        return (created, failed)
    }

    func nextFolderName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let base = formatter.string(from: date)
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        let exports = documents().appendingPathComponent("Exports", isDirectory: true)
        var candidate = base
        var suffix = 2
        while FileManager.default.fileExists(atPath: captures.appendingPathComponent(candidate).path) ||
                FileManager.default.fileExists(atPath: exports.appendingPathComponent("\(candidate).zip").path) {
            candidate = "\(base)_\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private func documents() -> URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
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

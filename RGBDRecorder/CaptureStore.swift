import Foundation
import AVFoundation
import UIKit

// Owns capture folders and transfer archives; called only from the recorder queue.
final class CaptureStore {
    func save(photo: AVCapturePhoto, context: CaptureContext, gravity: [String: Any],
              selectedDepthFormat: OSType?, capturedHostTime: TimeInterval?,
              deferZIP: Bool = false) throws -> String? {
        guard let jpeg = photo.fileDataRepresentation(), let info = jpegInfo(jpeg),
              let orientation = info.orientation else { throw RecorderError.message("JPEGまたはExif向きを読み取れません") }
        let savedJPEG = try orientedJPEG(jpeg, orientation: orientation)
        guard let savedInfo = jpegInfo(savedJPEG), savedInfo.orientation == 1 else {
            throw RecorderError.message("保存用RGB画像の向きを確認できません")
        }
        let rgbWidth = savedInfo.width, rgbHeight = savedInfo.height
        let processed = try processDepth(photo: photo, orientation: orientation)
        guard info.width * processed.nativeHeight == info.height * processed.nativeWidth,
              rgbWidth * processed.height == rgbHeight * processed.width else {
            throw RecorderError.message("RGBとDepthの画像寸法が対応しません")
        }
        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let staging = captures.appendingPathComponent(".pending-\(context.id)", isDirectory: true)
        let complete = captures.appendingPathComponent(context.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        try savedJPEG.write(to: staging.appendingPathComponent("rgb.jpg"), options: .atomic)
        try processed.hdis.write(to: staging.appendingPathComponent("depth_hdis.bin"), options: .atomic)
        try processed.hdep.write(to: staging.appendingPathComponent("depth_hdep.bin"), options: .atomic)
        try processed.png.write(to: staging.appendingPathComponent("depth.png"), options: .atomic)
        var nativeCalibration = processed.nativeCalibrationJSON
        nativeCalibration["coordinate_system"] = "sensor_native_raster_unrotated"
        nativeCalibration.removeValue(forKey: "reference_image")
        var orientedCalibration = processed.pngCalibrationJSON
        orientedCalibration["applies_to"] = ["rgb.jpg", "depth.png"]
        orientedCalibration["reference_image"] = "rgb.jpg"
        try writeJSON(["schema_version": 3, "capture_id": context.id,
                       "source": "AVDepthData.cameraCalibrationData",
                       "unrotated": nativeCalibration,
                       "exif_oriented": orientedCalibration],
                      at: staging.appendingPathComponent("depth_calibration.json"))
        let accuracy = processed.rawDepth.depthDataAccuracy == .absolute ? "absolute" : "relative"
        var primary: [String: Any] = [
            "camera_device_type": AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue,
            "requested_at_utc": utcString(context.date),
            "rgb": ["file": "rgb.jpg", "width": rgbWidth, "height": rgbHeight,
                    "exif_orientation": 1, "source_exif_orientation": orientation,
                    "applied_exif_orientation": orientation,
                    "coordinate_system": "exif_oriented_raster", "lens_correction": "system_processed",
                    "calibration_file": "depth_calibration.json", "calibration_section": "exif_oriented"],
            "depth": [
                "requested_format": selectedDepthFormat.map(fourCC) ?? "unknown",
                "active_format_at_capture": context.activeDepthFormatFourCC,
                "delivered_format": fourCC(processed.rawDepth.depthDataType),
                "accuracy": accuracy, "filtered": processed.rawDepth.isDepthDataFiltered,
                "calibration_file": "depth_calibration.json",
                "disparity": ["file": "depth_hdis.bin", "width": processed.nativeWidth, "height": processed.nativeHeight,
                              "coordinate_system": "native_depth_map_unrotated", "calibration_section": "unrotated",
                              "format": ["fourcc": "hdis", "unit": "inverse_meters", "sample_type": "float16",
                                         "byte_order": "little_endian", "row_layout": "packed_no_padding"]],
                "metric_depth": ["file": "depth_hdep.bin", "width": processed.nativeWidth, "height": processed.nativeHeight,
                                 "coordinate_system": "native_depth_map_unrotated", "calibration_section": "unrotated",
                                 "derived_from": "disparity",
                                 "format": ["fourcc": "hdep", "unit": "meters", "sample_type": "float16",
                                            "byte_order": "little_endian", "row_layout": "packed_no_padding"]],
                "png": ["file": "depth.png", "width": processed.width, "height": processed.height,
                        "coordinate_system": "depth_map_after_exif_orientation", "calibration_section": "exif_oriented",
                        "derived_from": "metric_depth", "applied_exif_orientation": orientation,
                        "format": ["encoding": "png_gray16", "unit": "mm", "invalid_value": 0],
                        "zero_pixel_counts": ["invalid_metric_depth": processed.invalidCount,
                                              "out_of_mm_range": processed.outOfRangeCount]]],
            "gravity": gravity
        ]
        primary["orientation_lock"] = context.orientationLock.rawValue
        primary["capture_rotation_angle_degrees"] = context.captureRotationAngle
        if let capturedHostTime { primary["captured_host_time_seconds"] = capturedHostTime }
        if let lensPosition = context.lensPositionAtRequest { primary["lens_position_at_request"] = Double(lensPosition) }
        let metadata: [String: Any] = [
            "schema_version": 3, "capture_id": context.id, "capture_folder": context.folderName,
            "device": ["model": deviceModelIdentifier(), "ios_version": UIDevice.current.systemVersion],
            "primary_capture": primary,
            "validation_status": ["intrinsics_on_rgb_jpeg": "unverified",
                                  "rgb_depth_pixel_alignment": "unverified",
                                  "gravity_camera_frame_alignment": "verified_exif_1_3_6"]
        ]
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
                              gravity: [String: Any], orientationLock: OrientationLock,
                              captureRotationAngle: Double?, zoomFactor: Double?,
                              lensPosition: Float?) throws {
        guard let jpeg = photo.fileDataRepresentation(), let orientation = jpegInfo(jpeg)?.orientation else {
            throw RecorderError.message("48MP JPEGまたはExif向きを取得できません")
        }
        // Match the 12MP RGB: bake the Exif orientation into the pixels (no re-encode for Exif 1).
        let oriented = try orientedJPEG(jpeg, orientation: orientation)
        try appendHighResolutionJPEG(oriented, captureID: captureID, folderName: folderName,
                                     requestedAt: requestedAt, capturedHostTime: capturedHostTime,
                                     gravity: gravity, sourceMethod: "processed_jpeg",
                                     appliedExifOrientation: orientation, lensCorrection: "system_processed",
                                     orientationLock: orientationLock, captureRotationAngle: captureRotationAngle,
                                     zoomFactor: zoomFactor, lensPosition: lensPosition)
    }

    func appendHighResolution(rawPhoto: AVCapturePhoto, captureID: String, folderName: String,
                              requestedAt: Date, capturedHostTime: TimeInterval?,
                              gravity: [String: Any], orientationLock: OrientationLock,
                              captureRotationAngle: Double?, zoomFactor: Double?,
                              lensPosition: Float?) throws {
        let image = try proRAWToJPEG(rawPhoto)
        try appendHighResolutionJPEG(image.jpeg, captureID: captureID, folderName: folderName,
                                     requestedAt: requestedAt, capturedHostTime: capturedHostTime,
                                     gravity: gravity, sourceMethod: "proraw_derived_jpeg",
                                     appliedExifOrientation: image.appliedExifOrientation, lensCorrection: "disabled",
                                     orientationLock: orientationLock, captureRotationAngle: captureRotationAngle,
                                     zoomFactor: zoomFactor, lensPosition: lensPosition)
    }

    private func appendHighResolutionJPEG(_ jpeg: Data, captureID: String, folderName: String,
                                          requestedAt: Date, capturedHostTime: TimeInterval?,
                                          gravity: [String: Any], sourceMethod: String,
                                          appliedExifOrientation: Int, lensCorrection: String,
                                          orientationLock: OrientationLock, captureRotationAngle: Double?,
                                          zoomFactor: Double?, lensPosition: Float?) throws {
        guard let info = jpegInfo(jpeg) else { throw RecorderError.message("48MP JPEGを読み取れません") }
        guard sourceMethod == "proraw_derived_jpeg" || info.orientation != nil else {
            throw RecorderError.message("48MP JPEGのExif向きを読み取れません")
        }
        let width = info.width, height = info.height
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
        let rgb: [String: Any] = [
            "file": "rgb_48mp.jpg", "width": width, "height": height,
            "exif_orientation": info.orientation.map { $0 as Any } ?? NSNull(),
            "applied_exif_orientation": appliedExifOrientation,
            "coordinate_system": "encoded_jpeg_raster", "source_method": sourceMethod,
            "lens_correction": lensCorrection
        ]
        var high: [String: Any] = [
            "requested_at_utc": utcString(requestedAt),
            "camera_device_type": AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue,
            "gravity": gravity,
            "calibration": "not_captured",
            "rgb": rgb
        ]
        if let capturedHostTime {
            high["captured_host_time_seconds"] = capturedHostTime
            if let primary = manifest["primary_capture"] as? [String: Any],
               let first = primary["captured_host_time_seconds"] as? TimeInterval {
                high["seconds_after_primary_capture"] = capturedHostTime - first
            }
        }
        high["orientation_lock"] = orientationLock.rawValue
        if let captureRotationAngle { high["capture_rotation_angle_degrees"] = captureRotationAngle }
        if let zoomFactor { high["zoom_factor_at_request"] = zoomFactor }
        if let lensPosition { high["lens_position_at_request"] = Double(lensPosition) }
        manifest["followup_capture"] = high
        if var validation = manifest["validation_status"] as? [String: Any] {
            validation["followup_rgb_depth_alignment"] = "unverified_separate_capture"
            manifest["validation_status"] = validation
        }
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

    /// Removes the marker when the 12MP capture failed before its folder was completed.
    /// A completed folder keeps its marker so that the next launch discards it as unfinished.
    func cancelFollowupCapture(folderName: String) {
        let folder = documents().appendingPathComponent("Captures/\(folderName)", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try? FileManager.default.removeItem(at: followupMarker(folderName))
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
}

import Foundation
import AVFoundation
import UIKit

// Calibration sessions: folders, unfinished-session markers, JPEG/JSON pairs and archives.
// Called only from the recorder queue.
extension CaptureStore {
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

    func saveCalibration12(_ photo: AVCapturePhoto, folderName: String,
                           index: Int, requestedAt: Date,
                           capturedHostTime: TimeInterval?, lensPosition: Float?) throws {
        // The comparison target for board-based calibration. Without it the image cannot be compared.
        guard let appleCalibration = photo.depthData?.cameraCalibrationData else {
            throw RecorderError.message("較正用写真にAppleの較正データがありません")
        }
        guard let jpeg = photo.fileDataRepresentation(), let info = jpegInfo(jpeg),
              info.width * info.height == CaptureResolution.photo12MPPixels,
              let orientation = info.orientation else {
            throw RecorderError.message("較正用写真が12MPでないか、向きが不明です")
        }
        let width = info.width, height = info.height
        let imageName = String(format: "rgb_12mp_%04d.jpg", index)
        var calibration = try calibrationJSON(appleCalibration, appliesTo: imageName)
        calibration["source"] = "AVDepthData.cameraCalibrationData"
        calibration["coordinate_system"] = "encoded_jpeg_raster_unrotated"
        var metadata: [String: Any] = [
            "file": imageName,
            "apple_calibration": calibration,
            "width": width, "height": height,
            "exif_orientation": orientation,
            // Processed JPEGs keep the sensor raster; apple_calibration applies without rotation.
            "applied_exif_orientation": 1,
            "requested_at_utc": utcString(requestedAt),
            "source_method": "processed_jpeg",
            "lens_correction": "system_processed",
            "camera_device_type": AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue,
            "device_model": deviceModelIdentifier(), "ios_version": UIDevice.current.systemVersion,
            "coordinate_system": "encoded_jpeg_raster"
        ]
        if let capturedHostTime { metadata["captured_host_time_seconds"] = capturedHostTime }
        if let lensPosition { metadata["lens_position_at_request"] = Double(lensPosition) }
        try writeCalibrationPair(jpeg, metadata: metadata, folderName: folderName)
    }

    func saveCalibration48(_ photo: AVCapturePhoto, proRAW: Bool, folderName: String,
                           index: Int, requestedAt: Date, capturedHostTime: TimeInterval?,
                           zoomFactor: Double?, lensPosition: Float?) throws {
        let jpeg: Data
        let appliedExifOrientation: Int
        if proRAW {
            let rendered = try proRAWToJPEG(photo)
            jpeg = rendered.jpeg
            appliedExifOrientation = rendered.appliedExifOrientation
        } else {
            guard let data = photo.fileDataRepresentation() else {
                throw RecorderError.message("較正用JPEGを取得できません")
            }
            jpeg = data
            appliedExifOrientation = 1
        }
        guard let info = jpegInfo(jpeg), info.width * info.height >= CaptureResolution.minimum48MPPixels,
              (proRAW || info.orientation != nil) else {
            throw RecorderError.message("較正用写真が48MPに達しないか、向きが不明です")
        }
        let width = info.width, height = info.height
        var metadata: [String: Any] = [
            "file": String(format: "rgb_48mp_%04d.jpg", index),
            "width": width, "height": height,
            "exif_orientation": info.orientation.map { $0 as Any } ?? NSNull(),
            "applied_exif_orientation": appliedExifOrientation,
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
}

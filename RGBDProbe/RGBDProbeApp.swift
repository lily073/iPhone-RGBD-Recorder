import SwiftUI
import AVFoundation
import ImageIO
import UIKit

@main struct RGBDProbeApp: App {
    @StateObject private var camera = RGBDRecorder()
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 18) {
                Text("RGB + LiDAR レコーダー").font(.title2)
                Text(camera.status).font(.footnote).multilineTextAlignment(.center).textSelection(.enabled)
                Button("撮影して保存") { camera.capture() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!camera.ready || camera.busy)
                Button("保存済み撮影をZIP化") { camera.exportExistingCaptures() }
                    .disabled(!camera.ready || camera.busy)
                Text("保存先: Files › このiPhone内 › RGBDProbe › Captures")
                    .font(.caption).multilineTextAlignment(.center)
                Text("転送用ZIP: RGBDProbe › Exports")
                    .font(.caption).multilineTextAlignment(.center)
            }
            .padding()
            .task { camera.start() }
        }
    }
}

private struct CaptureContext {
    let id: String
    let folderName: String
    let date: Date
    let requestID: Int64
    var photos: [AVCapturePhoto] = []
    var processingError: Error?
}

final class RGBDRecorder: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var status = "カメラ準備中"
    @Published var ready = false
    @Published var busy = false

    private let queue = DispatchQueue(label: "RGBDProbe.capture")
    private let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var context: CaptureContext?

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else { self.show("カメラ権限が必要です") ; return }
            self.queue.async { self.configure() }
        }
    }

    private func configure() {
        guard let camera = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) else {
            show("LiDARカメラが見つかりません"); return
        }
        var configurationOpen = false
        do {
            let input = try AVCaptureDeviceInput(device: camera)
            session.beginConfiguration(); configurationOpen = true
            session.sessionPreset = .photo
            guard session.canAddInput(input), session.canAddOutput(output) else { throw RecorderError.message("カメラ入力を構成できません") }
            session.addInput(input)
            session.addOutput(output)
            output.maxPhotoQualityPrioritization = .quality
            output.isContentAwareDistortionCorrectionEnabled = false

            // The device findings confirmed 12 MP JPEG + LiDAR depth with a video format
            // at or below 3 MP and an explicitly selected 16-bit disparity format.
            let candidates = camera.formats.compactMap { format -> (AVCaptureDevice.Format, CMVideoDimensions)? in
                let video = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                guard Int(video.width) * Int(video.height) <= 3_000_000,
                      format.supportedMaxPhotoDimensions.contains(where: { $0.width == 4032 && $0.height == 3024 }),
                      format.supportedDepthDataFormats.contains(where: {
                          CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat16
                      }) else { return nil }
                return (format, video)
            }
            guard let format = candidates.max(by: {
                Int($0.1.width) * Int($0.1.height) < Int($1.1.width) * Int($1.1.height)
            })?.0 else { throw RecorderError.message("12MPとLiDAR Depthの対応形式がありません") }
            let depthFormat = format.supportedDepthDataFormats
                .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat16 }
                .max {
                    let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                    let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
                    return Int(a.width) * Int(a.height) < Int(b.width) * Int(b.height)
                }
            try camera.lockForConfiguration()
            camera.activeFormat = format
            camera.activeDepthDataFormat = depthFormat
            if camera.isGeometricDistortionCorrectionSupported { camera.isGeometricDistortionCorrectionEnabled = false }
            camera.unlockForConfiguration()
            output.maxPhotoDimensions = CMVideoDimensions(width: 4032, height: 3024)
            guard output.isDepthDataDeliverySupported else { throw RecorderError.message("Depth配信が利用できません") }
            output.isDepthDataDeliveryEnabled = true
            session.commitConfiguration(); configurationOpen = false
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
            session.startRunning()
            // The successful device probe waited for the photo/depth pipeline to settle.
            queue.asyncAfter(deadline: .now() + 2) {
                DispatchQueue.main.async { self.ready = true; self.status = "撮影できます" }
            }
        } catch {
            if configurationOpen { session.commitConfiguration() }
            show("初期化失敗: \(error.localizedDescription)")
        }
    }

    func capture() {
        guard ready, !busy else { return }
        busy = true
        status = "撮影中"
        queue.async {
            guard self.context == nil, self.session.isRunning else { self.finish("カメラが準備できていません"); return }
            guard let coordinator = self.rotationCoordinator,
                  let connection = self.output.connection(with: .video) else {
                self.finish("撮影向きを取得できません"); return
            }
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            guard connection.isVideoRotationAngleSupported(angle) else {
                self.finish("撮影向き\(angle)°に対応していません"); return
            }
            connection.videoRotationAngle = angle
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            settings.maxPhotoDimensions = CMVideoDimensions(width: 4032, height: 3024)
            settings.photoQualityPrioritization = .quality
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = false
            settings.isDepthDataFiltered = false
            let date = Date()
            self.context = CaptureContext(id: UUID().uuidString, folderName: self.nextFolderName(for: date),
                                          date: date, requestID: settings.uniqueID)
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    func exportExistingCaptures() {
        guard ready, !busy else { return }
        busy = true
        status = "転送用ZIPを作成中"
        queue.async {
            do {
                let captures = self.documents().appendingPathComponent("Captures", isDirectory: true)
                let exports = self.documents().appendingPathComponent("Exports", isDirectory: true)
                try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
                let folders = try FileManager.default.contentsOfDirectory(at: captures,
                                                                          includingPropertiesForKeys: [.isDirectoryKey],
                                                                          options: [.skipsHiddenFiles])
                    .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
                              FileManager.default.fileExists(atPath: $0.appendingPathComponent("capture.json").path) }
                var created = 0, failed = 0
                for folder in folders {
                    let destination = exports.appendingPathComponent("\(folder.lastPathComponent).zip")
                    if FileManager.default.fileExists(atPath: destination.path) { continue }
                    do { try CleanZIPWriter.writeCapture(folder: folder, to: destination); created += 1 }
                    catch { failed += 1 }
                }
                self.finish("転送用ZIP: 新規\(created)件、失敗\(failed)件\nFiles › RGBDProbe › Exports")
            } catch {
                self.finish("転送用ZIPの作成失敗: \(error.localizedDescription)")
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            guard self.context != nil else { return }
            self.context?.photos.append(photo)
            if let error { self.context?.processingError = error }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        queue.async {
            guard let context = self.context else { return }
            self.context = nil
            do {
                if let error { throw error }
                if let error = context.processingError { throw error }
                guard context.photos.count == 1 else { throw RecorderError.message("写真コールバック数が\(context.photos.count)件です") }
                let photo = context.photos[0]
                guard resolvedSettings.uniqueID == context.requestID,
                      photo.resolvedSettings.uniqueID == context.requestID else {
                    throw RecorderError.message("撮影要求IDが一致しません")
                }
                let dimensions = try self.save(photo: photo, context: context)
                let zipStatus = dimensions.4.map { "\n転送用ZIPの作成失敗: \($0)" } ?? "\n転送用ZIP: Exports/\(context.folderName).zip"
                self.finish("保存完了: \(context.folderName)\nRGB \(dimensions.0)×\(dimensions.1)、Depth \(dimensions.2)×\(dimensions.3)\(zipStatus)")
            } catch {
                self.finish("保存失敗: \(error.localizedDescription)")
            }
        }
    }

    private func save(photo: AVCapturePhoto, context: CaptureContext) throws -> (Int, Int, Int, Int, String?) {
        guard let jpeg = photo.fileDataRepresentation(),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let rgbWidth = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let rgbHeight = properties[kCGImagePropertyPixelHeight as String] as? Int,
              let orientation = properties[kCGImagePropertyOrientation as String] as? Int,
              (1...8).contains(orientation) else { throw RecorderError.message("JPEGまたはExif向きを読み取れません") }
        guard let rawDepth = photo.depthData,
              CVPixelBufferGetWidth(rawDepth.depthDataMap) > 0,
              CVPixelBufferGetHeight(rawDepth.depthDataMap) > 0,
              rawDepth.cameraCalibrationData != nil else {
            throw RecorderError.message("有効なDepthまたはDepth較正がありません")
        }
        guard let exifOrientation = CGImagePropertyOrientation(rawValue: UInt32(orientation)) else {
            throw RecorderError.message("Exif向きをDepthへ適用できません")
        }
        // AVDepthData transforms both the map and its calibration. The JPEG bytes stay untouched;
        // its Exif tag was set by the photo connection at shutter time.
        let orientedDepth = rawDepth.applyingExifOrientation(exifOrientation)
        guard let calibration = orientedDepth.cameraCalibrationData else {
            throw RecorderError.message("向き変換後のDepth較正がありません")
        }
        let types = orientedDepth.availableDepthDataTypes
        let target: OSType
        if types.contains(kCVPixelFormatType_DepthFloat32) { target = kCVPixelFormatType_DepthFloat32 }
        else if types.contains(kCVPixelFormatType_DepthFloat16) { target = kCVPixelFormatType_DepthFloat16 }
        else { throw RecorderError.message("メートル単位のDepth形式へ変換できません") }
        let converted = orientedDepth.converting(toDepthDataType: target)
        guard converted.depthDataType == target else { throw RecorderError.message("Depth形式変換に失敗しました") }
        let pixels = try depthMillimeters(converted.depthDataMap, type: target)
        guard pixels.values.contains(where: { $0 != 0 }) else {
            throw RecorderError.message("有効なDepth画素がありません")
        }
        let width = CVPixelBufferGetWidth(converted.depthDataMap)
        let height = CVPixelBufferGetHeight(converted.depthDataMap)
        let png = try encodeGray16(pixels.values, width: width, height: height)
        try verifyGray16(png, expected: pixels.values, width: width, height: height)

        let captures = documents().appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let staging = captures.appendingPathComponent(".pending-\(context.id)", isDirectory: true)
        let complete = captures.appendingPathComponent(context.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        try jpeg.write(to: staging.appendingPathComponent("rgb.jpg"), options: .atomic)
        try png.write(to: staging.appendingPathComponent("depth.png"), options: .atomic)
        try writeJSON(calibrationJSON(calibration, id: context.id), at: staging.appendingPathComponent("depth_calibration.json"))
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
            "depth": ["file": "depth.png", "width": width, "height": height,
                      "source_fourcc": fourCC(rawDepth.depthDataType), "converted_fourcc": fourCC(converted.depthDataType),
                      "encoding": "png_gray16", "unit": "mm",
                      "invalid_value": 0,
                      "source_invalid_count": pixels.invalidCount, "out_of_range_count": pixels.outOfRangeCount,
                      "accuracy": accuracy, "filtered": rawDepth.isDepthDataFiltered,
                      "applied_exif_orientation": orientation,
                      "coordinate_system": "depth_map_after_exif_orientation"],
            "depth_calibration_file": "depth_calibration.json", "rgb_depth_alignment": "unverified"
        ]
        // The manifest is written last. The readable folder appears only after all four files exist.
        try writeJSON(metadata, at: staging.appendingPathComponent("capture.json"))
        guard try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() ==
                ["capture.json", "depth.png", "depth_calibration.json", "rgb.jpg"] else {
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

    private func nextFolderName(for date: Date) -> String {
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
    private func finish(_ message: String) {
        DispatchQueue.main.async { self.status = message; self.busy = false }
    }
    private func show(_ message: String) { DispatchQueue.main.async { self.status = message } }
}

private enum RecorderError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

private func fourCC(_ value: FourCharCode) -> String {
    String((0..<4).map { Character(UnicodeScalar((value >> (24 - $0 * 8)) & 0xff) ?? "?") })
}

private func depthMillimeters(_ map: CVPixelBuffer, type: OSType) throws -> (values: [UInt16], invalidCount: Int, outOfRangeCount: Int) {
    let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
    guard width > 0, height > 0 else { throw RecorderError.message("Depthが空です") }
    CVPixelBufferLockBaseAddress(map, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(map) else { throw RecorderError.message("Depth画素を読めません") }
    let stride = CVPixelBufferGetBytesPerRow(map)
    var values = [UInt16](repeating: 0, count: width * height)
    var invalid = 0, outOfRange = 0
    for y in 0..<height {
        let row = base.advanced(by: y * stride)
        for x in 0..<width {
            let z: Float = type == kCVPixelFormatType_DepthFloat32
                ? row.load(fromByteOffset: x * 4, as: Float.self)
                : Float(Float16(bitPattern: row.load(fromByteOffset: x * 2, as: UInt16.self)))
            guard z.isFinite, z > 0 else { invalid += 1; continue }
            let mm = (Double(z) * 1000).rounded()
            guard mm >= 1, mm <= 65535 else { outOfRange += 1; continue }
            values[y * width + x] = UInt16(mm)
        }
    }
    return (values, invalid, outOfRange)
}

private func encodeGray16(_ values: [UInt16], width: Int, height: Int) throws -> Data {
    var bytes = Data(capacity: values.count * 2)
    for value in values { bytes.append(UInt8(value >> 8)); bytes.append(UInt8(value & 0xff)) }
    guard let provider = CGDataProvider(data: bytes as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 16,
                              bytesPerRow: width * 2, space: CGColorSpaceCreateDeviceGray(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue).union(.byteOrder16Big),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let result = CFDataCreateMutable(nil, 0),
          let destination = CGImageDestinationCreateWithData(result, "public.png" as CFString, 1, nil) else {
        throw RecorderError.message("16-bit PNGを作成できません")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw RecorderError.message("PNGエンコードに失敗しました") }
    return result as Data
}

private func verifyGray16(_ png: Data, expected: [UInt16], width: Int, height: Int) throws {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          image.width == width, image.height == height,
          image.bitsPerComponent == 16, image.bitsPerPixel == 16,
          image.colorSpace?.model == .monochrome else {
        throw RecorderError.message("PNGの16-bit単チャンネル読み戻しに失敗しました")
    }
    var readback = [UInt16](repeating: 0, count: expected.count)
    let ok = readback.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                      bitsPerComponent: 16, bytesPerRow: width * 2,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue).union(.byteOrder16Big).rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard ok else { throw RecorderError.message("PNGを再読できません") }
    // The bitmap context uses big-endian storage; compare serialized bytes to avoid host-endian ambiguity.
    let actual = readback.withUnsafeBytes { Data($0) }
    var wanted = Data(capacity: expected.count * 2)
    for value in expected { wanted.append(UInt8(value >> 8)); wanted.append(UInt8(value & 0xff)) }
    guard actual == wanted else { throw RecorderError.message("PNGの画素値が読み戻しで変化しました") }
}

private func calibrationJSON(_ calibration: AVCameraCalibrationData, id: String) throws -> [String: Any] {
    func table(_ data: Data?) throws -> [Double] {
        guard let data, !data.isEmpty, data.count % MemoryLayout<Float>.size == 0 else {
            throw RecorderError.message("歪みLUTが欠けているか不正です")
        }
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard values.allSatisfy(\.isFinite) else { throw RecorderError.message("歪みLUTに非有限値があります") }
        return values.map(Double.init)
    }
    let k = calibration.intrinsicMatrix
    let matrix = [k.columns.0.x, k.columns.0.y, k.columns.0.z,
                  k.columns.1.x, k.columns.1.y, k.columns.1.z,
                  k.columns.2.x, k.columns.2.y, k.columns.2.z]
    guard matrix.allSatisfy(\.isFinite), calibration.lensDistortionCenter.x.isFinite,
          calibration.lensDistortionCenter.y.isFinite else { throw RecorderError.message("Depth較正に非有限値があります") }
    return ["capture_id": id, "applies_to": "depth.png",
            "source": "AVDepthData.cameraCalibrationData",
            "intrinsic_matrix_column_major": matrix.map(Double.init),
            "intrinsic_matrix_reference_dimensions": ["width": calibration.intrinsicMatrixReferenceDimensions.width,
                                                       "height": calibration.intrinsicMatrixReferenceDimensions.height],
            "lens_distortion_center": ["x": Double(calibration.lensDistortionCenter.x),
                                       "y": Double(calibration.lensDistortionCenter.y)],
            "lens_distortion_lookup_table": try table(calibration.lensDistortionLookupTable),
            "inverse_lens_distortion_lookup_table": try table(calibration.inverseLensDistortionLookupTable)]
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
